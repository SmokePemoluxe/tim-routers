package main

// Hysteria2: соединения и UDP внутри QUIC. Протокол берём из sing-quic, буферы уменьшаем под слабый роутер.

import (
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"net"
	"net/url"
	"reflect"
	"strings"
	"time"

	"github.com/sagernet/quic-go"
	"github.com/sagernet/sing-quic/hysteria2"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	aTLS "github.com/sagernet/sing/common/tls"
)

// Порты в ссылке бывают списком: адрес:443,5000-6000. Отделяем их, остальное разбирает url.Parse
func hy2Ports(link string) (string, []string) {
	_, rest, _ := strings.Cut(link, "://")
	end := strings.IndexAny(rest, "/?#")
	if end < 0 {
		end = len(rest)
	}
	host := rest[:end]
	at := strings.LastIndexByte(host, '@') + 1
	c := strings.LastIndexByte(host, ':')
	if c < at || c < strings.LastIndexByte(host, ']') {
		return "hysteria2://" + host + ":443" + rest[end:], nil
	}
	ports := host[c+1:]
	if !strings.ContainsAny(ports, ",-") {
		return "hysteria2://" + rest, nil
	}
	first := ports[:strings.IndexAny(ports, ",-")]
	return "hysteria2://" + host[:c+1] + first + rest[end:], portRanges(ports)
}

func portRanges(v string) (out []string) {
	for _, p := range strings.Split(v, ",") {
		if p = strings.TrimSpace(p); p == "" {
			continue
		}
		if !strings.Contains(p, "-") {
			p += "-" + p
		}
		out = append(out, strings.Replace(p, "-", ":", 1))
	}
	return
}

func (s *server) hysteria2(u *url.URL, q url.Values, ports []string) error {
	if m := q.Get("mport"); m != "" {
		ports = portRanges(m)
	}
	pw := u.User.Username()
	if p, ok := u.User.Password(); ok {
		pw += ":" + p
	}
	if o := q.Get("obfs"); o != "" && o != "salamander" {
		return errors.New("маскировка " + o + " не поддерживается")
	}
	conf := &aTLS.STDConfig{ServerName: s.sni, InsecureSkipVerify: s.insecure, NextProtos: []string{"h3"}, MinVersion: 0x0304}
	if pin := strings.ToLower(strings.ReplaceAll(q.Get("pinSHA256"), ":", "")); pin != "" {
		conf.InsecureSkipVerify = true
		conf.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) > 0 {
				if h := sha256.Sum256(raw[0]); hex.EncodeToString(h[:]) == pin {
					return nil
				}
			}
			return errors.New("сертификат сервера не совпал с pinSHA256")
		}
	}
	c, err := hysteria2.NewClient(hysteria2.ClientOptions{
		Context: context.Background(), Dialer: baseDialer{s}, Logger: logger.NOP(), ServerAddress: M.ParseSocksaddr(s.addr),
		ServerPorts: ports, HopInterval: 30 * time.Second, Password: pw, SalamanderPassword: q.Get("obfs-password"), TLSConfig: stdTLS{conf}})
	if err != nil {
		return err
	}
	// По умолчанию клиент готов держать в памяти до 20 МБ непрочитанного, столько у роутера нет
	qc := (*quic.Config)(reflect.ValueOf(c).Elem().FieldByName("quicConfig").UnsafePointer())
	qc.InitialStreamReceiveWindow, qc.MaxStreamReceiveWindow = 256<<10, 512<<10
	qc.InitialConnectionReceiveWindow, qc.MaxConnectionReceiveWindow = 512<<10, 1<<20
	s.hy2 = c
	return nil
}

// Как добраться до самого сервера: напрямую или через другую секцию
type baseDialer struct{ s *server }

func (d baseDialer) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	if network == "tcp" {
		return d.s.secure(ctx)
	}
	return d.s.dialUDP(ctx, dst)
}

func (d baseDialer) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("не поддерживается")
}

// Соединение UDP с самим сервером, напрямую или через другую секцию
func (s *server) dialUDP(ctx context.Context, dst M.Socksaddr) (net.Conn, error) {
	if s.viaUDP != nil {
		return s.viaUDP(dst)
	}
	return (&net.Dialer{}).DialContext(ctx, "udp", dst.String())
}

func bindPacket(c net.PacketConn, dst M.Socksaddr) net.Conn { return bufio.NewBindPacketConn(c, dst) }

type stdTLS struct{ c *aTLS.STDConfig }

func (t stdTLS) ServerName() string               { return t.c.ServerName }
func (t stdTLS) SetServerName(n string)           { t.c.ServerName = n }
func (t stdTLS) NextProtos() []string             { return t.c.NextProtos }
func (t stdTLS) SetNextProtos(p []string)         { t.c.NextProtos = p }
func (t stdTLS) Config() (*aTLS.STDConfig, error) { return t.c, nil }
func (t stdTLS) Client(net.Conn) (aTLS.Conn, error) {
	return nil, errors.New("не поддерживается")
}
func (t stdTLS) Clone() aTLS.Config { return stdTLS{t.c.Clone()} }
