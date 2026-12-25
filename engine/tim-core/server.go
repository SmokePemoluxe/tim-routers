package main

// Разбор ссылок и подключение к серверу: VLESS, Trojan, Shadowsocks; TCP, WebSocket, gRPC, xhttp; REALITY, TLS.

import (
	"context"
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net"
	"net/url"
	"strings"
	"time"

	utls "github.com/metacubex/utls"
	"github.com/sagernet/sing-quic/hysteria2"
	shadowsocks "github.com/sagernet/sing-shadowsocks2"
	"github.com/sagernet/sing-vmess/vless"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/protocol/socks"
)

type server struct {
	proto, addr, name     string
	security, sni         string
	transport, host, path string
	insecure              bool
	alpn                  []string
	pub                   *ecdh.PublicKey
	sid                   [8]byte
	fp                    utls.ClientHelloID
	vless                 *vless.Client
	trojan                string
	ss                    shadowsocks.Method
	x                     xhttpOpts
	h2                    h2State
	via                   func(M.Socksaddr) (net.Conn, error) // цепочка: соединение идёт через другую секцию
	viaUDP                func(M.Socksaddr) (net.Conn, error)
	hy2                   *hysteria2.Client
	socks                 *socks.Client
}

func b64(s string) ([]byte, error) {
	s = strings.TrimRight(strings.NewReplacer("-", "+", "_", "/").Replace(s), "=")
	return base64.RawStdEncoding.DecodeString(s)
}

func parse(link string) (*server, error) {
	link = strings.TrimSpace(link)
	// Старый вид ss://base64(метод:пароль@адрес:порт)#имя
	if rest, ok := strings.CutPrefix(link, "ss://"); ok && !strings.Contains(rest, "@") {
		body, frag, _ := strings.Cut(rest, "#")
		if d, err := b64(body); err == nil {
			d := string(d)
			if i := strings.LastIndex(d, "@"); i > 0 {
				link = "ss://" + base64.RawURLEncoding.EncodeToString([]byte(d[:i])) + d[i:] + "#" + frag
			}
		}
	}
	var ports []string
	if strings.HasPrefix(link, "hy2://") || strings.HasPrefix(link, "hysteria2://") {
		link, ports = hy2Ports(link)
	}
	u, err := url.Parse(link)
	if err != nil || (u.User == nil && !strings.HasPrefix(u.Scheme, "socks")) || u.Hostname() == "" || u.Port() == "" {
		return nil, errors.New("неверная ссылка")
	}
	q := u.Query()
	s := &server{proto: u.Scheme, addr: u.Host, name: u.Fragment, sni: q.Get("sni"), security: q.Get("security"),
		transport: q.Get("type"), host: q.Get("host"), path: q.Get("path"), fp: utls.HelloChrome_Auto,
		insecure: q.Get("allowInsecure") == "1" || q.Get("insecure") == "1"}
	if a := q.Get("alpn"); a != "" {
		s.alpn = strings.Split(a, ",")
	}
	if q.Get("fp") == "firefox" {
		s.fp = utls.HelloFirefox_Auto
	}
	if s.sni == "" {
		s.sni = q.Get("peer")
	}
	if s.sni == "" {
		if s.sni = s.host; s.sni == "" {
			s.sni = u.Hostname()
		}
	}
	if s.host == "" {
		s.host = s.sni
	}
	switch s.proto {
	case "vless":
		if s.vless, err = vless.NewClient(u.User.Username(), q.Get("flow"), logger.NOP()); err != nil {
			return nil, err
		}
	case "trojan":
		h := sha256.Sum224([]byte(u.User.Username()))
		s.trojan = hex.EncodeToString(h[:])
		if s.security == "" {
			s.security = "tls"
		}
	case "hysteria2":
		s.transport, s.security = "", ""
		if err = s.hysteria2(u, q, ports); err != nil {
			return nil, err
		}
		return s, nil
	case "socks", "socks4", "socks4a", "socks5", "socks5h":
		v := socks.Version5
		if strings.HasPrefix(s.proto, "socks4") {
			v = socks.Version4A
		}
		user, pw := "", ""
		if u.User != nil {
			user = u.User.Username()
			pw, _ = u.User.Password()
			// Бывает socks://base64(логин:пароль)@…
			if d, e := b64(user); pw == "" && e == nil && strings.Contains(string(d), ":") {
				user, pw, _ = strings.Cut(string(d), ":")
			}
		}
		s.proto, s.transport, s.security = "socks", "", ""
		s.socks = socks.NewClient(baseDialer{s}, M.ParseSocksaddr(s.addr), v, user, pw)
		return s, nil
	case "ss":
		if q.Get("plugin") != "" {
			return nil, errors.New("Shadowsocks с плагином не поддерживается")
		}
		method, pw := u.User.Username(), ""
		if p, ok := u.User.Password(); ok {
			pw = p
		} else if d, e := b64(method); e == nil {
			method, pw, _ = strings.Cut(string(d), ":")
		}
		s.security, s.transport = "", ""
		if s.ss, err = shadowsocks.CreateMethod(context.Background(), method, shadowsocks.MethodOptions{Password: pw}); err != nil {
			return nil, err
		}
	default:
		return nil, errors.New("тип " + s.proto + " не поддерживается")
	}
	switch s.transport {
	case "", "tcp", "raw":
		s.transport = ""
	case "ws":
		s.path, _, _ = strings.Cut(s.path, "?ed=")
		if !strings.HasPrefix(s.path, "/") {
			s.path = "/" + s.path
		}
		s.alpn = []string{"http/1.1"}
	case "grpc":
		if s.path = q.Get("serviceName"); s.path == "" {
			s.path = "GunService"
		}
		s.alpn = []string{"h2"}
	case "xhttp", "splithttp":
		s.transport, s.alpn = "xhttp", []string{"h2"}
		if err = s.x.parse(q.Get("extra"), q.Get("mode"), s.security); err != nil {
			return nil, err
		}
	default:
		return nil, errors.New("транспорт " + s.transport + " не поддерживается")
	}
	switch s.security {
	case "", "none":
		s.security = ""
	case "tls":
	case "reality":
		pk, err := b64(q.Get("pbk"))
		if err != nil {
			return nil, err
		}
		if s.pub, err = ecdh.X25519().NewPublicKey(pk); err != nil {
			return nil, err
		}
		sid := q.Get("sid")
		if len(sid) > 16 {
			return nil, errors.New("неверный sid")
		}
		if _, err = hex.Decode(s.sid[:], []byte(sid)); err != nil {
			return nil, err
		}
	default:
		return nil, errors.New("шифрование " + s.security + " не поддерживается")
	}
	if q.Get("flow") != "" && (s.security == "" || s.transport != "") {
		return nil, errors.New("Vision работает только с TLS или REALITY поверх TCP")
	}
	return s, nil
}

func (s *server) tls(ctx context.Context, c net.Conn) (net.Conn, error) {
	uc := utls.UClient(c, &utls.Config{ServerName: s.sni, InsecureSkipVerify: s.insecure}, s.fp)
	if len(s.alpn) > 0 {
		if err := uc.BuildHandshakeState(); err != nil {
			return nil, err
		}
		for _, e := range uc.Extensions {
			if a, ok := e.(*utls.ALPNExtension); ok {
				a.AlpnProtocols = s.alpn
			}
		}
		if err := uc.BuildHandshakeState(); err != nil {
			return nil, err
		}
	}
	return uc, uc.HandshakeContext(ctx)
}

// Соединение с сервером до протокола: TCP и шифрование
func (s *server) secure(ctx context.Context) (net.Conn, error) {
	var c net.Conn
	var err error
	if s.via != nil {
		c, err = s.via(M.ParseSocksaddr(s.addr))
	} else {
		c, err = (&net.Dialer{}).DialContext(ctx, "tcp", s.addr)
	}
	if err != nil {
		return nil, err
	}
	t := c
	switch s.security {
	case "tls":
		t, err = s.tls(ctx, c)
	case "reality":
		t, err = s.reality(ctx, c)
	}
	if err != nil {
		c.Close()
		return nil, err
	}
	return t, nil
}

func (s *server) dial(dst M.Socksaddr) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	if s.hy2 != nil {
		return s.hy2.DialConn(ctx, dst)
	} else if s.socks != nil {
		return s.socks.DialContext(ctx, "tcp", dst)
	}
	c, err := s.stream(ctx)
	if err != nil {
		return nil, err
	}
	switch s.proto {
	case "vless":
		return s.vless.DialEarlyConn(c, dst)
	case "trojan":
		return &headConn{Conn: c, head: append([]byte(s.trojan+"\r\n\x01"), socksAddr(dst, "\r\n")...)}, nil
	}
	return s.ss.DialEarlyConn(c, dst), nil
}

// Поток до сервера вместе с транспортом, протокол поверх него добавит вызывающий
func (s *server) stream(ctx context.Context) (c net.Conn, err error) {
	if s.transport == "grpc" {
		c, err = s.grpcDial(ctx)
	} else if s.transport == "xhttp" {
		c, err = s.xhttpDial(ctx)
	} else if c, err = s.secure(ctx); err == nil && s.transport == "ws" {
		c, err = wsClient(ctx, c, s.host, s.path)
	}
	return c, err
}

func socksAddr(d M.Socksaddr, tail string) []byte {
	var b []byte
	switch {
	case d.IsFqdn():
		b = append([]byte{3, byte(len(d.Fqdn))}, d.Fqdn...)
	case d.Addr.Is4():
		b = append([]byte{1}, d.Addr.AsSlice()...)
	default:
		b = append([]byte{4}, d.Addr.AsSlice()...)
	}
	return append(append(b, byte(d.Port>>8), byte(d.Port)), tail...)
}

// Заголовок уходит вместе с первыми данными
type headConn struct {
	net.Conn
	head []byte
}

func (h *headConn) Write(p []byte) (int, error) {
	if h.head == nil {
		return h.Conn.Write(p)
	}
	b := append(h.head, p...)
	h.head = nil
	if _, err := h.Conn.Write(b); err != nil {
		return 0, err
	}
	return len(p), nil
}
