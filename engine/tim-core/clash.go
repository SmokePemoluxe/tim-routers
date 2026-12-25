package main

// Clash API: столько, сколько нужно агенту. Слушает только сам роутер.

import (
	"encoding/json"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Порядок полей важен: агент ищет соединения по началу {"chains":[
type connInfo struct {
	Chains   []string          `json:"chains"`
	Download int64             `json:"download"`
	ID       string            `json:"id"`
	Metadata map[string]string `json:"metadata"`
	Start    time.Time         `json:"start"`
	Upload   int64             `json:"upload"`
}

type tracked struct {
	connInfo
	up, down atomic.Int64
	a, b     net.Conn
}

type table struct {
	mu   sync.Mutex
	next uint64
	m    map[string]*tracked
	up   atomic.Int64
	down atomic.Int64
}

func (t *table) add(sec *section, n *node, network, src, host string, a, b net.Conn) *tracked {
	c := &tracked{a: a, b: b}
	c.Chains = []string{n.tag}
	if sec.kind == "urltest" && sec.pinned < 0 {
		c.Chains = append(c.Chains, sec.name+"-urltest-out")
	}
	if sec.kind != "" {
		c.Chains = append(c.Chains, sec.name+"-out")
	}
	h, p, _ := net.SplitHostPort(host)
	c.Metadata = map[string]string{"destinationPort": p, "host": h, "network": network, "sourceIP": src}
	c.Start = time.Now()
	t.mu.Lock()
	t.next++
	c.ID = strconv.FormatUint(t.next, 10)
	t.m[c.ID] = c
	t.mu.Unlock()
	return c
}

func (t *table) del(c *tracked) {
	t.mu.Lock()
	delete(t.m, c.ID)
	t.mu.Unlock()
}

func (t *table) close(id string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	for k, c := range t.m {
		if id == "" || id == k {
			c.a.Close()
			c.b.Close()
		}
	}
}

type obj = map[string]any

func history(n *node) []obj {
	if n == nil || n.delay <= 0 { // не ответил: истории нет, как у sing-box
		return []obj{}
	}
	return []obj{{"time": n.at, "delay": n.delay}}
}

var kinds = map[string]string{"vless": "VLESS", "trojan": "Trojan", "shadowsocks": "Shadowsocks", "direct": "Direct", "hysteria2": "Hysteria2", "socks": "Socks"}

func (a *app) proxies() obj {
	out := obj{}
	for _, s := range a.sections {
		cur := s.current()
		s.mu.Lock()
		all := []string{}
		for _, n := range s.nodes {
			out[n.tag] = obj{"type": kinds[n.kind], "name": n.tag, "udp": true, "history": history(n)}
			all = append(all, n.tag)
		}
		if cur != nil && s.kind != "" {
			now := cur.tag
			if s.kind == "urltest" {
				ut := s.name + "-urltest-out"
				out[ut] = obj{"type": "URLTest", "name": ut, "now": s.nodes[s.auto].tag, "all": all, "history": history(s.nodes[s.auto])}
				if s.pinned < 0 {
					now = ut
				}
				all = append(all[:len(all):len(all)], ut)
			}
			out[s.name+"-out"] = obj{"type": "Selector", "name": s.name + "-out", "now": now, "all": all, "history": history(cur)}
		}
		s.mu.Unlock()
	}
	return out
}

// Состояние секций одним ответом, без адресов и ключей
func (a *app) summary() obj {
	list := []obj{}
	for _, s := range a.sections {
		cur := s.current()
		s.mu.Lock()
		o := obj{"name": s.name, "mode": s.mode, "why": s.why, "count": len(s.nodes), "now": 0, "delay": 0}
		for i, n := range s.nodes {
			if n == cur {
				o["now"], o["delay"] = i+1, n.delay
			}
		}
		s.mu.Unlock()
		list = append(list, o)
	}
	a.conns.mu.Lock()
	defer a.conns.mu.Unlock()
	return obj{"version": version, "connections": len(a.conns.m), "sections": list}
}

// Секция и сервер по тегу; для тега группы сервер текущий
func (a *app) byTag(tag string) (*section, *node) {
	for _, s := range a.sections {
		if tag == s.name+"-out" && s.kind != "" {
			return s, s.current()
		}
		if tag == s.name+"-urltest-out" && len(s.nodes) > 0 {
			return s, s.nodes[s.auto]
		}
		for _, n := range s.nodes {
			if n.tag == tag {
				return s, n
			}
		}
		if tag == s.name+"-out" {
			return s, nil
		}
	}
	return nil, nil
}

func reply(w http.ResponseWriter, code int, v any) {
	if v == nil {
		w.WriteHeader(code)
		return
	}
	b, _ := json.Marshal(v)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	w.Write(b)
}

func (a *app) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Страница в браузере не должна управлять роутером через этот адрес
	if h := r.Header; h.Get("Origin") != "" || h.Get("Sec-Fetch-Site") != "" || r.Header.Get("Authorization") != "Bearer "+a.secret {
		reply(w, 401, obj{"message": "Unauthorized"})
		return
	}
	var p []string
	for _, x := range strings.Split(strings.Trim(r.URL.EscapedPath(), "/"), "/") {
		x, _ = url.PathUnescape(x)
		p = append(p, x)
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("timeout"))
	timeout := time.Duration(min(max(limit, 1000), 15000)) * time.Millisecond
	switch {
	case p[0] == "version":
		reply(w, 200, obj{"version": "tim-core " + version, "premium": false})
	case p[0] == "sections": // для страницы LuCI
		reply(w, 200, a.summary())
	case p[0] == "connections" && r.Method == "DELETE":
		id := ""
		if len(p) > 1 {
			if id = p[1]; id == "" {
				id = "-"
			}
		}
		a.conns.close(id)
		reply(w, 204, nil)
	case p[0] == "connections":
		list := []*connInfo{}
		a.conns.mu.Lock()
		for _, c := range a.conns.m {
			i := c.connInfo
			i.Upload, i.Download = c.up.Load(), c.down.Load()
			list = append(list, &i)
		}
		a.conns.mu.Unlock()
		reply(w, 200, struct {
			C []*connInfo `json:"connections"`
			D int64       `json:"downloadTotal"`
			U int64       `json:"uploadTotal"`
		}{list, a.conns.down.Load(), a.conns.up.Load()})
	case p[0] == "proxies" && len(p) == 1:
		reply(w, 200, obj{"proxies": a.proxies()})
	case p[0] == "proxies" && len(p) == 2 && r.Method == "PUT":
		var b struct{ Name string }
		json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&b)
		s, _ := a.byTag(p[1])
		if s == nil || p[1] != s.name+"-out" || s.kind == "" {
			reply(w, 400, obj{"message": "Must be a Selector"})
			return
		}
		pin := -2
		if s.kind == "urltest" && b.Name == s.name+"-urltest-out" {
			pin = -1
		}
		for i, n := range s.nodes {
			if n.tag == b.Name {
				pin = i
			}
		}
		if pin == -2 {
			reply(w, 400, obj{"message": "Selector update error: not found"})
			return
		}
		s.mu.Lock()
		s.pinned = pin
		s.mu.Unlock()
		reply(w, 204, nil)
	case p[0] == "proxies" && len(p) == 2:
		if x, ok := a.proxies()[p[1]]; ok {
			reply(w, 200, x)
		} else {
			reply(w, 404, obj{"message": "Resource not found"})
		}
	case (p[0] == "proxies" || p[0] == "group") && len(p) == 3 && p[2] == "delay":
		s, n := a.byTag(p[1])
		switch {
		case s == nil:
			reply(w, 404, obj{"message": "Resource not found"})
		case n == nil:
			reply(w, 503, obj{"message": s.why})
		case p[0] == "group":
			reply(w, 200, s.testAll(timeout))
		default:
			if ms, err := s.test(n, timeout); err != nil {
				reply(w, 503, obj{"message": err.Error()})
			} else {
				reply(w, 200, obj{"delay": ms})
			}
		}
	default:
		reply(w, 404, obj{"message": "Resource not found"})
	}
}
