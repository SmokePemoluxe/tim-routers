package main

// DNS роутера, пока движок работает. Домены из списков получают служебный адрес 198.19.x.x: по нему движок потом
// узнаёт домен, а настоящий адрес ищет уже сервер. Остальное уходит обычному DNS по DoH, DoT или UDP.

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"hash/fnv"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	utls "github.com/metacubex/utls"
)

var fakeNet = netip.MustParsePrefix("198.19.0.0/16")

const fakeMax = 8192 // адресов в памяти, старые вытесняются по кругу

type fakeEntry struct {
	domain string
	sec    *section
}

type resolver struct {
	rules  sync.RWMutex
	suffix map[string]*section
	except map[string]*section // секции «напрямую»: они важнее остальных

	mu    sync.Mutex
	byIP  map[uint16]fakeEntry
	order []uint16

	up        upstream
	bootstrap string
	busy      chan struct{}
	bad       atomic.Int64 // до какого времени основной DNS не спрашиваем: он не отвечал
}

// Секция домена. Подходит любой родительский домен, а из нескольких секций берём первую по порядку, как podkop
func match(m map[string]*section, d string) (best *section) {
	for len(m) > 0 {
		if s := m[d]; s != nil && (best == nil || s.idx < best.idx) {
			best = s
		}
		i := strings.IndexByte(d, '.')
		if i < 0 {
			break
		}
		d = d[i+1:]
	}
	return best
}

func (r *resolver) find(d string) *section {
	r.rules.RLock()
	defer r.rules.RUnlock()
	if match(r.except, d) != nil {
		return nil
	}
	return match(r.suffix, d)
}

// Адрес зависит от домена, поэтому после перезапуска он прежний
func (r *resolver) fake(d string, s *section) [4]byte {
	h := fnv.New32a()
	h.Write([]byte(d))
	r.mu.Lock()
	defer r.mu.Unlock()
	k := uint16(h.Sum32())
	for {
		e, ok := r.byIP[k]
		if k != 0 && k != 65535 && (!ok || e.domain == d) {
			if !ok {
				if len(r.order) >= fakeMax {
					delete(r.byIP, r.order[0])
					r.order = r.order[1:]
				}
				r.order = append(r.order, k)
			}
			r.byIP[k] = fakeEntry{d, s}
			return [4]byte{198, 19, byte(k >> 8), byte(k)}
		}
		k++
	}
}

// Адреса переживают перезапуск: устройства ещё помнят их из прошлых ответов
func (r *resolver) save(file string) {
	r.mu.Lock()
	var b strings.Builder
	for _, k := range r.order {
		b.WriteString(r.byIP[k].domain + "\n")
	}
	r.mu.Unlock()
	os.WriteFile(file, []byte(b.String()), 0600)
}

func (r *resolver) restore(file string) {
	b, _ := os.ReadFile(file)
	for _, d := range strings.Fields(string(b)) {
		if s := r.find(d); s != nil && s.mode == "proxy" {
			r.fake(d, s)
		}
	}
}

func (r *resolver) lookup(a netip.Addr) (fakeEntry, bool) {
	b := a.As4()
	r.mu.Lock()
	defer r.mu.Unlock()
	e, ok := r.byIP[uint16(b[2])<<8|uint16(b[3])]
	return e, ok
}

// Имя и место, где кончается вопрос
func question(q []byte) (string, int) {
	if len(q) < 17 || q[2]&0x80 != 0 || q[4] != 0 || q[5] != 1 {
		return "", 0
	}
	var name strings.Builder
	i := 12
	for i < len(q) && q[i] != 0 {
		n := int(q[i])
		if n > 63 || i+1+n >= len(q) || name.Len() > 253 {
			return "", 0
		}
		if name.Len() > 0 {
			name.WriteByte('.')
		}
		name.Write(q[i+1 : i+1+n])
		i += n + 1
	}
	if i+5 > len(q) {
		return "", 0
	}
	return strings.ToLower(name.String()), i + 5
}

func (r *resolver) answer(q []byte) []byte {
	d, end := question(q)
	if end == 0 {
		return nil
	}
	a := append(make([]byte, 0, end+16), q[:end]...)
	a[2], a[3] = 0x80|q[2]&0x79, 0x80
	copy(a[6:12], []byte{0, 0, 0, 0, 0, 0})
	s := r.find(d)
	switch {
	case s == nil:
		if x, err := r.forward(q); err == nil {
			return x
		}
		a[3] |= 2
	case s.mode == "block":
		a[3] |= 3
	case q[end-4] == 0 && q[end-3] == 1: // A; на AAAA и HTTPS ответ пустой, и клиент берёт IPv4
		ip := r.fake(d, s)
		a[7] = 1
		a = append(a, 0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, ip[0], ip[1], ip[2], ip[3])
	}
	return a
}

func (r *resolver) forward(q []byte) ([]byte, error) {
	r.busy <- struct{}{}
	defer func() { <-r.busy }()
	var a []byte
	err := errors.New("DNS не отвечает")
	if now := time.Now().Unix(); r.bootstrap == "" || r.bad.Load() < now {
		if a, err = r.up.exchange(q); err != nil {
			println("WARN DNS:", err.Error())
			r.bad.Store(now + 30)
		}
	}
	if err != nil && r.bootstrap != "" {
		a, err = udpDNS(r.bootstrap).exchange(q)
	}
	if err == nil && (len(a) < 12 || a[0] != q[0] || a[1] != q[1]) {
		err = errors.New("чужой ответ")
	}
	return a, err
}

func (r *resolver) serve(addr string) error {
	u, err := net.ListenPacket("udp", addr)
	if err != nil {
		return err
	}
	t, err := net.Listen("tcp", addr)
	if err != nil {
		return err
	}
	go func() {
		b := make([]byte, 1500)
		for {
			n, from, err := u.ReadFrom(b)
			if err != nil {
				continue
			}
			q := bytes.Clone(b[:n])
			go func() {
				a := r.answer(q)
				if len(a) > 1232 && a != nil { // не влезает: пусть спросит по TCP
					_, end := question(q)
					a = append([]byte(nil), a[:end]...)
					a[2] |= 2
					copy(a[6:12], []byte{0, 0, 0, 0, 0, 0})
				}
				if a != nil {
					u.WriteTo(a, from)
				}
			}()
		}
	}()
	go func() {
		for {
			c, err := t.Accept()
			if err != nil {
				time.Sleep(time.Second)
				continue
			}
			go func() {
				defer c.Close()
				for {
					c.SetDeadline(time.Now().Add(20 * time.Second))
					q, err := readDNS(c)
					if err != nil {
						return
					}
					a := r.answer(q)
					if a == nil || writeDNS(c, a) != nil {
						return
					}
				}
			}()
		}
	}()
	return nil
}

func readDNS(c io.Reader) ([]byte, error) {
	var l [2]byte
	if _, err := io.ReadFull(c, l[:]); err != nil {
		return nil, err
	}
	b := make([]byte, binary.BigEndian.Uint16(l[:]))
	_, err := io.ReadFull(c, b)
	return b, err
}

func writeDNS(c io.Writer, m []byte) error {
	_, err := c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(m))), m...))
	return err
}

type upstream interface{ exchange([]byte) ([]byte, error) }

type udpDNS string

func (d udpDNS) exchange(q []byte) ([]byte, error) {
	c, err := net.DialTimeout("udp", string(d), 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	b := make([]byte, 4096)
	for try := 0; try < 2; try++ {
		c.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err = c.Write(q); err != nil {
			return nil, err
		}
		var n int
		if n, err = c.Read(b); err == nil {
			return b[:n], nil
		}
	}
	return nil, err
}

type dotDNS struct {
	s    *server
	idle chan net.Conn
}

func (d *dotDNS) exchange(q []byte) ([]byte, error) {
	var err error
	for try := 0; try < 2; try++ {
		var c net.Conn
		select {
		case c = <-d.idle:
		default:
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			c, err = d.s.secure(ctx)
			cancel()
			if err != nil {
				return nil, err
			}
		}
		c.SetDeadline(time.Now().Add(5 * time.Second))
		if err = writeDNS(c, q); err == nil {
			var a []byte
			if a, err = readDNS(c); err == nil {
				select {
				case d.idle <- c:
				default:
					c.Close()
				}
				return a, nil
			}
		}
		c.Close()
	}
	return nil, err
}

type dohDNS struct {
	s    *server
	path string
}

func (d *dohDNS) exchange(q []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	cc, err := d.s.h2Conn(ctx)
	if err != nil {
		return nil, err
	}
	resp, err := cc.RoundTrip((&http.Request{Method: "POST", Host: d.s.host, URL: &url.URL{Scheme: "https", Host: d.s.host, Path: d.path},
		Header: http.Header{"Content-Type": {"application/dns-message"}, "Accept": {"application/dns-message"}},
		Body:   io.NopCloser(bytes.NewReader(q)), ContentLength: int64(len(q))}).WithContext(ctx))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New("DoH: " + resp.Status)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 65535))
}

func newUpstream(kind, addr string) upstream {
	addr = strings.TrimPrefix(strings.TrimPrefix(addr, "https://"), "tls://")
	host, path, _ := strings.Cut(addr, "/")
	port := map[string]string{"doh": "443", "dot": "853"}[kind]
	if port == "" {
		port = "53"
	}
	if h, p, err := net.SplitHostPort(host); err == nil {
		host, port = h, p
	}
	s := &server{addr: net.JoinHostPort(host, port), sni: host, host: host, security: "tls", fp: utls.HelloChrome_Auto}
	switch kind {
	case "doh":
		if path == "" {
			path = "dns-query"
		}
		s.alpn = []string{"h2"}
		return &dohDNS{s, "/" + path}
	case "dot":
		s.alpn = []string{"dot"}
		return &dotDNS{s, make(chan net.Conn, 4)}
	}
	return udpDNS(s.addr)
}
