package main

// Секция podkop и её серверы. Имена выходов такие же, как у podkop, поэтому агент работает с движком без переделки:
//   main-1-out, main-2-out…  серверы,  main-urltest-out  автовыбор,  main-out  сама секция.

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

type node struct {
	tag   string
	kind  string // как в sing-box: vless, trojan, shadowsocks, direct
	host  string
	port  string
	dial  func(M.Socksaddr) (net.Conn, error)
	udp   func(M.Socksaddr) (net.Conn, error)
	out   any // запись для config.json
	delay int // мс; 0 ещё не проверен, -1 не отвечает
	at    time.Time
}

type section struct {
	name, mode string // proxy, block, exclusion
	idx        int    // порядок в настройках: при совпадении главнее первая
	kind       string // urltest, selector или пусто
	nodes      []*node
	tolerance  int
	strict     bool           // «Никогда напрямую»
	why        string         // почему серверов нет
	sources    []netip.Prefix // устройства, которые ходят в секцию целиком
	every      time.Duration
	used       time.Time

	mu      sync.Mutex
	auto    int
	pinned  int // -1 = автовыбор
	testing sync.Mutex
}

func (s *section) current() *node {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.nodes) == 0 {
		return nil
	}
	if s.pinned >= 0 {
		return s.nodes[s.pinned]
	}
	return s.nodes[s.auto]
}

func (s *section) set(n *node, delay int) {
	s.mu.Lock()
	n.delay, n.at = delay, time.Now()
	s.mu.Unlock()
}

// Лучший сервер. Текущий меняем, только если он не отвечает или заметно медленнее
func (s *section) choose() {
	s.mu.Lock()
	defer s.mu.Unlock()
	best := -1
	for i, n := range s.nodes {
		if n.delay > 0 && (best < 0 || n.delay < s.nodes[best].delay) {
			best = i
		}
	}
	if best < 0 || best == s.auto {
		return
	}
	if c := s.nodes[s.auto]; c.delay <= 0 || c.delay > s.nodes[best].delay+s.tolerance {
		println("INFO", s.name+": сервер", s.nodes[best].tag, "вместо", c.tag)
		s.auto = best
	}
}

func (s *section) connect(dst M.Socksaddr) (net.Conn, *node, error) {
	s.mu.Lock()
	s.used = time.Now()
	s.mu.Unlock()
	err := errors.New(s.name + ": " + s.why)
	for try := 0; try < 3; try++ {
		n := s.current()
		if n == nil {
			break
		}
		var c net.Conn
		if c, err = n.dial(dst); err == nil {
			return c, n, nil
		}
		println("ERROR", n.tag, err.Error())
		if s.kind != "urltest" || s.pinned >= 0 {
			break
		}
		s.set(n, -1)
		s.choose()
		if s.current() == n { // проверенных нет, берём следующий по списку
			s.mu.Lock()
			s.auto = (s.auto + 1) % len(s.nodes)
			s.mu.Unlock()
		}
	}
	return nil, nil, err
}

// Настоящий запрос через сервер: рукопожатие само по себе не значит, что интернет за ним есть
func probe(dial func(M.Socksaddr) (net.Conn, error), timeout time.Duration) (int, error) {
	type res struct {
		ms  int
		err error
	}
	ch := make(chan res, 1)
	var mu sync.Mutex
	var conn net.Conn
	dead := false
	go func() {
		t := time.Now()
		c, err := dial(M.ParseSocksaddrHostPort("www.gstatic.com", 80))
		if err != nil {
			ch <- res{0, err}
			return
		}
		defer c.Close()
		mu.Lock()
		conn = c
		stop := dead
		mu.Unlock()
		if stop {
			return
		}
		b := make([]byte, 12)
		if _, err = io.WriteString(c, "GET /generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n"); err == nil {
			_, err = io.ReadFull(c, b)
		}
		if err == nil && !strings.HasPrefix(string(b), "HTTP/1.") {
			err = errors.New("неожиданный ответ")
		}
		ch <- res{max(int(time.Since(t).Milliseconds()), 1), err}
	}()
	select {
	case r := <-ch:
		return r.ms, r.err
	case <-time.After(timeout):
		mu.Lock()
		if dead = true; conn != nil {
			conn.Close()
		}
		mu.Unlock()
		return 0, errors.New("нет ответа")
	}
}

func (s *section) test(n *node, timeout time.Duration) (int, error) {
	ms, err := probe(n.dial, timeout)
	if err != nil {
		s.set(n, -1)
		return 0, err
	}
	s.set(n, ms)
	return ms, nil
}

// Проверить все серверы. По два сразу: рукопожатие на слабом процессоре дорогое
func (s *section) testAll(timeout time.Duration) map[string]int {
	s.testing.Lock()
	defer s.testing.Unlock()
	out := map[string]int{}
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, 2)
	for _, n := range s.nodes {
		sem <- struct{}{}
		wg.Add(1)
		go func() {
			defer func() { <-sem; wg.Done() }()
			if ms, err := s.test(n, timeout); err == nil {
				mu.Lock()
				out[n.tag] = ms
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if s.kind == "urltest" {
		s.choose()
	}
	return out
}

// Напрямую через интерфейс роутера (секция с VPN)
func ifaceDial(network, name string) func(M.Socksaddr) (net.Conn, error) {
	return func(d M.Socksaddr) (net.Conn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
		defer cancel()
		return (&net.Dialer{Control: bindTo(name)}).DialContext(ctx, network, d.String())
	}
}
