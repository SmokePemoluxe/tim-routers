// tim-core: маленький клиент прокси для слабых роутеров OpenWrt (от 64 МБ памяти).
// Заменяет пару podkop + sing-box: читает те же настройки и отвечает на те же запросы, что нужны агенту.
// Лицензия: GPL-3.0-or-later.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"runtime/debug"
	"strconv"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

const version = "0.5"

func main() {
	debug.SetGCPercent(40)
	debug.SetMemoryLimit(14 << 20)
	arg := func(i int) string {
		if i < len(os.Args) {
			return os.Args[i]
		}
		return ""
	}
	switch arg(1) {
	case "version": // третье слово первой строки агент показывает как версию движка
		os.Stdout.WriteString("sing-box version tim-core-" + version + "\n\nTags: tim-core,tools.decode-link\n")
	case "daemon":
		conf := arg(2)
		if conf == "" {
			conf = "/etc/config/podkop"
		}
		daemon(conf)
	case "check": // разобрать настройки и показать правила, ничего не меняя
		a := &app{}
		if err := a.load(arg(2)); err != nil {
			fatal(err)
		}
		a.build()
		os.Stdout.WriteString(a.nft())
	case "test": // одна ссылка из файла
		b, err := os.ReadFile(arg(2))
		if err != nil {
			fatal(err)
		}
		s, err := parse(string(b))
		if err != nil {
			fatal(err)
		}
		ms, err := probe(s.dial, 15*time.Second)
		if err != nil {
			fatal(err)
		}
		println("работает,", strconv.Itoa(ms), "мс")
	case "run": // маленький конфиг агента: один прокси через заданный сервер
		if arg(2) != "-c" {
			usage()
		}
		if err := runMini(arg(3)); err != nil {
			fatal(err)
		}
	case "tools": // tools fetch -c ФАЙЛ -o ТЕГ АДРЕС
		if arg(2) != "fetch" || arg(3) != "-c" || arg(5) != "-o" {
			usage()
		}
		_, a, err := loadMini(arg(4))
		if err != nil {
			fatal(err)
		}
		_, n := a.byTag(arg(6))
		if n == nil {
			fatal(errors.New("нет сервера " + arg(6)))
		}
		b, err := get(arg(7), func(_ context.Context, _, addr string) (net.Conn, error) { return n.dial(M.ParseSocksaddr(addr)) }, 20*time.Second)
		if err != nil {
			fatal(err)
		}
		os.Stdout.Write(b)
	default:
		usage()
	}
}

func usage() {
	println("tim-core daemon [НАСТРОЙКИ] | check НАСТРОЙКИ | test ФАЙЛ_СО_ССЫЛКОЙ | run -c ФАЙЛ | tools fetch -c ФАЙЛ -o ТЕГ АДРЕС | version")
	os.Exit(2)
}

type miniConfig struct {
	Inbounds []struct {
		Listen string `json:"listen"`
		Port   int    `json:"listen_port"`
	} `json:"inbounds"`
	Outbounds []json.RawMessage `json:"outbounds"`
	Route     struct {
		Final string `json:"final"`
	} `json:"route"`
}

func loadMini(file string) (*miniConfig, *app, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return nil, nil, err
	}
	var c miniConfig
	if err = json.Unmarshal(b, &c); err != nil {
		return nil, nil, err
	}
	boot := "77.88.8.8"
	if secs, err := uciLoad("/etc/config/podkop"); err == nil {
		for _, u := range secs {
			if u.name == "settings" {
				boot = u.get("bootstrap_dns_server", boot)
			}
		}
	}
	if _, _, err := net.SplitHostPort(boot); err != nil {
		boot = net.JoinHostPort(boot, "53")
	}
	useDNS(boot)
	a := &app{}
	a.conns.m = map[string]*tracked{}
	s := &section{pinned: 0}
	for _, r := range c.Outbounds {
		var o outboundJSON
		if err = json.Unmarshal(r, &o); err != nil {
			return nil, nil, err
		}
		if o.Type == "direct" {
			s.nodes = append(s.nodes, &node{tag: o.Tag, kind: "direct", dial: ifaceDial("tcp", o.Interface)})
			continue
		}
		n, err := a.node(o.Tag, &o)
		if err != nil {
			return nil, nil, err
		}
		s.nodes = append(s.nodes, n)
	}
	a.sections = []*section{s}
	return &c, a, nil
}

func runMini(file string) error {
	c, a, err := loadMini(file)
	if err != nil {
		return err
	}
	_, n := a.byTag(c.Route.Final)
	if n == nil || len(c.Inbounds) == 0 {
		return errors.New("нужны inbounds и route.final")
	}
	s := &section{name: "mini", nodes: []*node{n}, pinned: 0}
	sem := make(chan struct{}, 16)
	for _, i := range c.Inbounds {
		if err = a.listen(joinHostPort(i.Listen, i.Port), sem, func(x net.Conn) (M.Socksaddr, *section, error) {
			d, err := socksAccept(x)
			return d, s, err
		}); err != nil {
			return err
		}
	}
	select {}
}

func (a *app) listen(addr string, sem chan struct{}, target func(net.Conn) (M.Socksaddr, *section, error)) error {
	l, err := net.Listen("tcp4", addr)
	if err != nil {
		return err
	}
	go func() {
		for {
			sem <- struct{}{} // лишние соединения ждут в очереди ядра, память не растёт
			c, err := l.Accept()
			if err != nil {
				<-sem
				time.Sleep(100 * time.Millisecond)
				continue
			}
			go func() {
				defer func() { c.Close(); <-sem }()
				c.SetDeadline(time.Now().Add(20 * time.Second))
				dst, s, err := target(c)
				if err != nil {
					println("WARN", err.Error())
					return
				}
				r, n, err := s.connect(dst)
				if err != nil {
					return
				}
				defer r.Close()
				c.SetDeadline(time.Time{})
				from, _, _ := net.SplitHostPort(c.RemoteAddr().String())
				t := a.conns.add(s, n, "tcp", from, dst.String(), c, r)
				defer a.conns.del(t)
				done := make(chan struct{}, 2)
				go pipe(r, c, done, &t.up, &a.conns.up)
				go pipe(c, r, done, &t.down, &a.conns.down)
				<-done
				c.Close()
				r.Close()
				<-done
			}()
		}
	}()
	return nil
}
