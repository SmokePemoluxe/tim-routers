package main

// UDP: звонки, игры, голосовые чаты. На каждую пару «устройство, адрес» свой поток к серверу.

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

const (
	udpMax    = 64   // потоков одновременно
	udpPacket = 2048 // больше из домашней сети не приходит
	udpIdle   = 60 * time.Second
)

// Поток UDP до dst через сервер: один Write равен одному пакету
func (s *server) udp(dst M.Socksaddr) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	switch s.proto {
	case "hysteria2":
		c, err := s.hy2.ListenPacket(ctx)
		if err != nil {
			return nil, err
		}
		return bindPacket(c, dst), nil
	case "socks":
		return s.socks.DialContext(ctx, "udp", dst)
	case "ss":
		c, err := s.dialUDP(ctx, M.ParseSocksaddr(s.addr))
		if err != nil {
			return nil, err
		}
		return bindPacket(s.ss.DialPacketConn(c), dst), nil
	}
	c, err := s.stream(ctx)
	if err != nil {
		return nil, err
	}
	if s.proto == "vless" {
		return s.vless.DialEarlyXUDPPacketConn(c, dst)
	}
	return &trojanUDP{Conn: &headConn{Conn: c, head: append([]byte(s.trojan+"\r\n\x03"), socksAddr(dst, "\r\n")...)}, dst: socksAddr(dst, "")}, nil
}

// Пакеты Trojan: адрес, длина, CRLF, данные
type trojanUDP struct {
	net.Conn
	dst []byte
}

func (t *trojanUDP) Write(p []byte) (int, error) {
	b := append(make([]byte, 0, len(t.dst)+4+len(p)), t.dst...)
	b = append(append(b, byte(len(p)>>8), byte(len(p)), '\r', '\n'), p...)
	if _, err := t.Conn.Write(b); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (t *trojanUDP) Read(p []byte) (int, error) {
	var h [264]byte
	if _, err := io.ReadFull(t.Conn, h[:2]); err != nil {
		return 0, err
	}
	n := map[byte]int{1: 4, 4: 16, 3: int(h[1]) + 1}[h[0]]
	if n == 0 {
		return 0, errors.New("trojan: неверный пакет")
	}
	if _, err := io.ReadFull(t.Conn, h[2:n+7]); err != nil { // остаток адреса, порт, длина, CRLF
		return 0, err
	}
	size := int(binary.BigEndian.Uint16(h[n+3:]))
	m := min(size, len(p))
	if _, err := io.ReadFull(t.Conn, p[:m]); err != nil {
		return 0, err
	}
	_, err := io.CopyN(io.Discard, t.Conn, int64(size-m))
	return m, err
}

type udpKey struct{ from, to netip.AddrPort }

type udpTable struct {
	mu sync.Mutex
	m  map[udpKey]chan []byte
}

// Пакет от устройства. reply отправляет ответ так, будто он пришёл с адреса to
func (a *app) packet(from, to netip.AddrPort, p []byte, reply func(from, to netip.AddrPort) (io.WriteCloser, error)) {
	k := udpKey{from, to}
	a.udp.mu.Lock()
	q := a.udp.m[k]
	if q == nil {
		if len(a.udp.m) >= udpMax {
			a.udp.mu.Unlock()
			return
		}
		q = make(chan []byte, 16)
		a.udp.m[k] = q
		go func() {
			if err := a.flow(k, q, reply); err != nil {
				println("WARN UDP", to.String(), err.Error())
			}
			a.udp.mu.Lock()
			delete(a.udp.m, k)
			a.udp.mu.Unlock()
		}()
	}
	a.udp.mu.Unlock()
	select {
	case q <- append([]byte(nil), p...):
	default: // сервер не успевает, лишнее теряем, как и положено UDP
	}
}

func (a *app) flow(k udpKey, q chan []byte, reply func(from, to netip.AddrPort) (io.WriteCloser, error)) error {
	dst, s, err := a.route(k.from.Addr(), M.SocksaddrFromNetIP(k.to))
	if err != nil {
		return err
	}
	n := s.current()
	if n == nil {
		return errors.New(s.why)
	}
	r, err := n.udp(dst)
	if err != nil {
		return err
	}
	defer r.Close()
	w, err := reply(k.from, k.to)
	if err != nil {
		return err
	}
	defer w.Close()
	t := a.conns.add(s, n, "udp", k.from.Addr().String(), dst.String(), r, r)
	defer a.conns.del(t)
	done := make(chan struct{})
	last := time.Now()
	var mu sync.Mutex
	touch := func() { mu.Lock(); last = time.Now(); mu.Unlock() }
	go func() {
		defer close(done)
		b := make([]byte, udpPacket)
		for {
			n, err := r.Read(b)
			if err != nil {
				return
			}
			touch()
			t.down.Add(int64(n))
			a.conns.down.Add(int64(n))
			w.Write(b[:n])
		}
	}()
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case p := <-q:
			if _, err := r.Write(p); err != nil {
				return err
			}
			touch()
			t.up.Add(int64(len(p)))
			a.conns.up.Add(int64(len(p)))
		case <-done:
			return nil
		case <-tick.C:
			mu.Lock()
			old := time.Since(last) > udpIdle
			mu.Unlock()
			if old {
				return nil
			}
		}
	}
}
