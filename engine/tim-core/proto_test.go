package main

// Проверка протоколов на настоящем сервере: каталог со ссылками в TIM_LINKS (NN.txt, NN.bad, NN.n).
// Всё идёт внутри 127.0.0.1. Без переменной тест пропускается.

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

func TestProtocols(t *testing.T) {
	dir := os.Getenv("TIM_LINKS")
	if dir == "" {
		t.Skip("нет TIM_LINKS")
	}
	u, _ := net.ListenPacket("udp", "127.0.0.1:0")
	go func() {
		b := make([]byte, 4096)
		for {
			n, from, err := u.ReadFrom(b)
			if err != nil {
				return
			}
			u.WriteTo(b[:n], from)
		}
	}()
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() { io.Copy(c, c); c.Close() }()
		}
	}()
	files, _ := filepath.Glob(filepath.Join(dir, "*.txt"))
	for _, f := range files {
		name, _ := os.ReadFile(strings.TrimSuffix(f, ".txt") + ".n")
		link, _ := os.ReadFile(f)
		bad, _ := os.ReadFile(strings.TrimSuffix(f, ".txt") + ".bad")
		t.Run(string(name), func(t *testing.T) {
			s, err := parse(string(link))
			if err != nil {
				t.Fatal(err)
			}
			c, err := s.dial(M.ParseSocksaddr(l.Addr().String()))
			if err != nil {
				t.Fatal("tcp:", err)
			}
			defer c.Close()
			data := make([]byte, 5<<20)
			rand.Read(data)
			go func() { // кусками, как в relay.go
				for i := 0; i < len(data); i += 16384 {
					c.Write(data[i:min(i+16384, len(data))])
				}
			}()
			got := make([]byte, len(data))
			c.SetReadDeadline(time.Now().Add(30 * time.Second))
			if _, err = io.ReadFull(c, got); err != nil || !bytes.Equal(got, data) {
				t.Error("tcp: данные не совпали", err)
			}
			if err = echoUDP(s, u.LocalAddr().String()); err != nil {
				t.Error("udp:", err)
			}
			b, err := parse(string(bad))
			if err == nil {
				if err = echoUDP(b, u.LocalAddr().String()); err == nil {
					t.Error("сервер принял неверный ключ")
				}
			}
		})
	}
}

func echoUDP(s *server, addr string) error {
	c, err := s.udp(M.ParseSocksaddr(addr))
	if err != nil {
		return err
	}
	defer c.Close()
	good := 0
	b := make([]byte, 2048)
	for i := 0; i < 40; i++ {
		p := make([]byte, 1+i*36)
		rand.Read(p)
		if _, err = c.Write(p); err != nil {
			return err
		}
		ch := make(chan error, 1)
		var n int
		go func() { var e error; n, e = c.Read(b); ch <- e }()
		select {
		case err = <-ch:
			if err != nil {
				return err
			}
			if bytes.Equal(b[:n], p) {
				good++
			}
		case <-time.After(4 * time.Second):
			return io.ErrNoProgress
		}
	}
	if good < 40 {
		return io.ErrUnexpectedEOF
	}
	return nil
}

// Цепочка: SOCKS5 через VLESS, как «секция через секцию»
func TestChain(t *testing.T) {
	dir := os.Getenv("TIM_LINKS")
	if dir == "" {
		t.Skip("нет TIM_LINKS")
	}
	u, _ := net.ListenPacket("udp", "127.0.0.1:0")
	go func() {
		b := make([]byte, 4096)
		for {
			n, from, err := u.ReadFrom(b)
			if err != nil {
				return
			}
			u.WriteTo(b[:n], from)
		}
	}()
	first, _ := os.ReadFile(filepath.Join(dir, "00.txt"))
	a, err := parse(string(first))
	if err != nil {
		t.Fatal(err)
	}
	for _, raw := range []string{
		`{"type":"socks","server":"127.0.0.1","server_port":19016,"version":"5","username":"u@1","password":"p:w","detour":"x"}`,
		`{"type":"hysteria2","server":"127.0.0.1","server_port":19015,"password":"pw","obfs":{"type":"salamander","password":"ob"},"tls":{"enabled":true,"server_name":"t.example","insecure":true}}`,
	} {
		var o outboundJSON
		if err := json.Unmarshal([]byte(raw), &o); err != nil {
			t.Fatal(err)
		}
		s, err := o.server()
		if err != nil {
			t.Fatal(err)
		}
		n := 0
		s.via = func(d M.Socksaddr) (net.Conn, error) { n++; return a.dial(d) }
		s.viaUDP = func(d M.Socksaddr) (net.Conn, error) { n++; return a.udp(d) }
		if err := echoUDP(s, u.LocalAddr().String()); err != nil {
			t.Error(o.Type, "udp:", err)
		}
		if n == 0 {
			t.Error(o.Type, "пошёл мимо цепочки")
		}
	}
}
