package main

// Работа вместо podkop: настройки из /etc/config/podkop, правила nftables, DNS, проверка серверов.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

const (
	redirPort = 1602
	dnsAddr   = "127.0.0.42:53"
	apiAddr   = "127.0.0.1:9090"
	fakeFile  = "/tmp/tim-core.fake"
	nftTable  = "PodkopTable"
	maxConns  = 160
	fwmark    = 0x100000
	rtTable   = "105"
)

type app struct {
	sections []*section
	sources  []source
	listSec  *section // через неё качаем списки, если напрямую не вышло
	listsVia bool
	refresh  time.Duration
	secret   string
	ifaces   []string
	excluded []string

	dns      *resolver
	uci      map[*section]*uciSection
	rules    sync.RWMutex
	subnets  []subnet
	conns    table
	udp      udpTable
	noUDP    bool // ядро без tproxy
	confPath string
	kind     string
	server   string
	touchDNS bool
}

func duration(v string, def time.Duration) time.Duration {
	if d, ok := strings.CutSuffix(v, "d"); ok {
		if n, err := strconv.Atoi(d); err == nil && n > 0 {
			return time.Duration(n) * 24 * time.Hour
		}
	}
	if d, err := time.ParseDuration(v); err == nil && d >= 30*time.Second {
		return d
	}
	return def
}

func (a *app) node(tag string, o *outboundJSON) (*node, error) {
	srv, err := o.server()
	if err != nil {
		return nil, err
	}
	host, port, err := net.SplitHostPort(srv.addr)
	if err != nil {
		return nil, err
	}
	if d := o.Detour; d != "" {
		srv.via = func(dst M.Socksaddr) (net.Conn, error) {
			s, n := a.byTag(d)
			if s == nil {
				return nil, errors.New("нет секции " + strings.TrimSuffix(d, "-out"))
			}
			if n != nil && d != s.name+"-out" {
				return n.dial(dst)
			}
			c, _, err := s.connect(dst)
			return c, err
		}
		srv.viaUDP = func(dst M.Socksaddr) (net.Conn, error) {
			_, n := a.byTag(d)
			if n == nil {
				return nil, errors.New("нет секции " + strings.TrimSuffix(d, "-out"))
			}
			return n.udp(dst)
		}
	}
	kind := srv.proto
	if kind == "ss" {
		kind = "shadowsocks"
	}
	n := &node{tag: tag, kind: kind, host: host, port: port, dial: srv.dial, udp: srv.udp}
	pn, _ := strconv.Atoi(port)
	n.out = struct {
		Type   string `json:"type"`
		Tag    string `json:"tag"`
		Server string `json:"server"`
		Port   int    `json:"server_port"`
		Detour string `json:"detour,omitempty"`
		Link   string `json:"link,omitempty"`
	}{kind, tag, host, pn, o.Detour, o.Link}
	return n, nil
}

func (a *app) load(file string) error {
	secs, err := uciLoad(file)
	if err != nil {
		return err
	}
	set := &uciSection{opt: map[string][]string{}}
	a.uci = map[*section]*uciSection{}
	for _, u := range secs {
		if u.name == "settings" {
			set = u
		}
	}
	for _, u := range secs {
		if u.kind != "section" || u.name == "" {
			continue
		}
		s := &section{name: u.name, idx: len(a.sections), pinned: -1, every: duration(u.get("urltest_check_interval", ""), 3*time.Minute)}
		s.tolerance, _ = strconv.Atoi(u.get("urltest_tolerance", "50"))
		_, err := os.Stat(strictDir + "/" + u.name)
		s.strict = err == nil
		var links []string
		switch u.get("connection_type", "proxy") {
		case "block", "exclusion":
			s.mode = u.get("connection_type", "")
		case "vpn":
			s.mode = "proxy"
			if i := u.get("interface", ""); i != "" {
				s.nodes = []*node{{tag: s.name + "-out", kind: "direct", dial: ifaceDial("tcp", i), udp: ifaceDial("udp", i),
					out: obj{"type": "direct", "tag": s.name + "-out", "bind_interface": i}}}
			} else {
				s.why = "не выбран интерфейс VPN"
			}
		default:
			s.mode = "proxy"
			switch t := u.get("proxy_config_type", "url"); t {
			case "outbound":
				raw := u.get("outbound_json", "")
				var o outboundJSON
				if err := json.Unmarshal([]byte(raw), &o); err != nil {
					s.why = "неверные настройки сервера"
				} else if n, err := a.node(s.name+"-out", &o); err != nil {
					s.why = err.Error()
				} else {
					n.out = json.RawMessage(raw)
					s.nodes = []*node{n}
				}
			case "urltest", "selector":
				s.kind = t
				if t == "selector" {
					s.pinned = 0
				}
				links = u.list(t + "_proxy_links")
			default:
				links = u.list("proxy_string")
				if len(links) > 1 {
					links = links[:1]
				}
			}
		}
		for i, l := range links { // номер в имени по порядку ссылок, даже если какую-то пропустили
			tag := s.name + "-" + strconv.Itoa(i+1) + "-out"
			if s.kind == "" {
				tag = s.name + "-out"
			}
			n, err := a.node(tag, &outboundJSON{Link: l})
			if err != nil {
				s.why = err.Error()
				println("WARN", tag, s.why)
				continue
			}
			s.nodes = append(s.nodes, n)
		}
		if len(s.nodes) == 0 && s.why == "" {
			s.why = "нет ключа"
		}
		for _, v := range u.list("fully_routed_ips") {
			if p, ok := prefix(v); ok {
				s.sources = append(s.sources, p)
			}
		}
		a.sections, a.uci[s] = append(a.sections, s), u
		for _, v := range u.list("community_lists") {
			a.sources = append(a.sources, community(s, v)...)
		}
		for k, sub := range map[string]bool{"remote_domain_lists": false, "remote_subnet_lists": true} {
			for _, v := range u.list(k) {
				if strings.HasSuffix(v, ".srs") || strings.HasSuffix(v, ".json") {
					println("WARN", s.name+": списки .srs и .json не поддерживаются:", v)
					continue
				}
				a.sources = append(a.sources, source{s, v, sub})
			}
		}
	}
	if len(a.sections) == 0 {
		return errors.New("в настройках нет секций")
	}
	a.listsVia = set.get("download_lists_via_proxy", "0") == "1"
	want := set.get("download_lists_via_proxy_section", "")
	for _, s := range a.sections {
		if len(s.nodes) > 0 && (a.listSec == nil || (a.listsVia && s.name == want)) {
			a.listSec = s
		}
	}
	a.refresh = duration(set.get("update_interval", "1d"), 24*time.Hour)
	a.confPath = set.get("config_path", "/tmp/sing-box/config.json")
	a.kind, a.server = set.get("dns_type", "udp"), set.get("dns_server", "77.88.8.8")
	a.ifaces = set.list("source_network_interfaces")
	if len(a.ifaces) == 0 {
		a.ifaces = []string{"br-lan"}
	}
	a.excluded = set.list("routing_excluded_ips")
	a.touchDNS = set.get("dont_touch_dhcp", "0") != "1"
	boot := set.get("bootstrap_dns_server", "77.88.8.8")
	if _, _, err := net.SplitHostPort(boot); err != nil {
		boot = net.JoinHostPort(boot, "53")
	}
	useDNS(boot)
	a.dns = &resolver{byIP: map[uint16]fakeEntry{}, up: newUpstream(a.kind, a.server), bootstrap: boot, busy: make(chan struct{}, 32)}
	a.conns.m = map[string]*tracked{}
	a.udp.m = map[udpKey]chan []byte{}
	return nil
}

// Свои запросы шлём мимо dnsmasq: он сам спрашивает нас
func useDNS(addr string) {
	net.DefaultResolver = &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{Timeout: 4 * time.Second}).DialContext(ctx, "udp", addr)
	}}
}

// Собрать правила из настроек и файлов списков
func (a *app) build() {
	suffix, except := map[string]*section{}, map[string]*section{}
	var subs []subnet
	voice := false
	add := func(s *section, sub bool, w string) {
		if sub {
			if p, ok := prefix(w); ok {
				subs = append(subs, subnet{p, s, voice && s.mode == "proxy"})
			}
		} else if s.mode == "exclusion" {
			addDomain(except, s, w)
		} else {
			addDomain(suffix, s, w)
		}
	}
	for _, s := range a.sections {
		if s.empty() {
			continue
		}
		u := a.uci[s]
		for _, k := range []struct {
			name string
			sub  bool
		}{{"domain", false}, {"subnet", true}} {
			key := "user_" + k.name + "s"
			switch u.get("user_"+k.name+"_list_type", "") {
			case "dynamic":
			case "text":
				key += "_text"
			default:
				key = ""
			}
			for _, v := range u.opt[key] {
				words(strings.NewReader(v), func(w string) { add(s, k.sub, w) })
			}
			for _, f := range u.list("local_" + k.name + "_lists") {
				readList(f, func(w string) { add(s, k.sub, w) })
			}
		}
	}
	for _, x := range a.sources {
		if x.sec.empty() {
			continue
		}
		voice = strings.HasSuffix(x.url, "/IPv4/discord.lst") // адреса Cloudflare, берём с них только голос
		readList(x.file(), func(w string) { add(x.sec, x.subnets, w) })
	}
	a.dns.rules.Lock()
	a.dns.suffix, a.dns.except = suffix, except
	a.dns.rules.Unlock()
	a.rules.Lock()
	a.subnets = subs
	a.rules.Unlock()
	println("INFO доменов:", len(suffix)+len(except), "подсетей:", len(subs))
}

// Отметки «Никогда напрямую» ставит агент: по файлу на секцию
var strictDir = "/etc/tim-agent/strict"

// Ключ ещё не задан: пока его нет, сайты секции открываются напрямую. С отметкой «Никогда напрямую» не открываются
func (s *section) empty() bool { return s.mode == "proxy" && s.why == "нет ключа" && !s.strict }

func readList(file string, f func(string)) {
	if r, err := os.Open(file); err == nil {
		words(r, f)
		r.Close()
	}
}

// Убрать повторы и подсети, которые уже входят в другие: nft такие пересечения не принимает
func compact(items []string) []string {
	ps := make([]netip.Prefix, 0, len(items))
	for _, v := range items {
		if p, ok := prefix(v); ok {
			ps = append(ps, p)
		}
	}
	slices.SortFunc(ps, func(x, y netip.Prefix) int {
		if c := x.Addr().Compare(y.Addr()); c != 0 {
			return c
		}
		return x.Bits() - y.Bits()
	})
	var out []string
	var last netip.Prefix
	for _, p := range ps {
		if last.IsValid() && last.Contains(p.Addr()) {
			continue
		}
		last = p
		out = append(out, p.String())
	}
	return out
}

func (a *app) nft() string {
	var b strings.Builder
	set := func(name, typ string, items []string) {
		fmt.Fprintf(&b, "\tset %s {\n\t\ttype %s\n", name, typ)
		if typ == "ipv4_addr" {
			b.WriteString("\t\tflags interval\n")
		}
		if typ == "ipv4_addr" {
			items = compact(items)
		}
		if len(items) > 0 {
			b.WriteString("\t\telements = { " + strings.Join(items, ", ") + " }\n")
		}
		b.WriteString("\t}\n")
	}
	by := map[string][]string{}
	for _, x := range a.subnets {
		k := x.s.mode
		if x.voice {
			k = "voice"
		}
		by[k] = append(by[k], x.p.String())
	}
	var src, ex, ifs []string
	for _, s := range a.sections {
		if s.mode == "proxy" {
			for _, p := range s.sources {
				src = append(src, p.String())
			}
		}
	}
	for _, v := range a.excluded {
		if p, ok := prefix(v); ok {
			ex = append(ex, p.String())
		}
	}
	for _, i := range a.ifaces {
		if i != "" && !strings.ContainsAny(i, "\"\\ {}") {
			ifs = append(ifs, `"`+i+`"`)
		}
	}
	fmt.Fprintf(&b, "table inet %s\ndelete table inet %s\ntable inet %s {\n", nftTable, nftTable, nftTable)
	set("interfaces", "ifname", ifs)
	set("podkop_subnets", "ipv4_addr", by["proxy"])
	set("voice", "ipv4_addr", by["voice"])
	set("blocked", "ipv4_addr", by["block"])
	set("excluded", "ipv4_addr", by["exclusion"])
	set("sources", "ipv4_addr", src)
	set("skip_sources", "ipv4_addr", ex)
	set("localv4", "ipv4_addr", strings.Fields("0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3"))
	if !a.noUDP { // QUIC (порт 443) не берём: браузер сам перейдёт на TCP, а он на слабом роутере в разы быстрее
		tp := fmt.Sprintf("meta mark set %#x tproxy ip to 127.0.0.1:%d accept\n", fwmark, redirPort)
		fmt.Fprintf(&b, "\tchain tim_udp {\n\t\ttype filter hook prerouting priority mangle; policy accept;\n"+
			"\t\tiifname != @interfaces return\n\t\tmeta l4proto != udp return\n\t\tudp dport 443 return\n"+
			"\t\tip daddr %s meta l4proto udp %s"+
			"\t\tip daddr @localv4 return\n\t\tip saddr @skip_sources return\n\t\tip daddr @excluded return\n"+
			"\t\tip saddr @sources meta l4proto udp %s"+
			"\t\tip daddr @voice udp dport { 19000-20000, 50000-65535 } %s"+
			"\t\tip daddr @podkop_subnets meta l4proto udp %s\t}\n", fakeNet, tp, tp, tp, tp)
	}
	fmt.Fprintf(&b, `	chain tim_pre {
		type nat hook prerouting priority dstnat + 5; policy accept;
		iifname != @interfaces return
		ip daddr %[1]s meta l4proto tcp redirect to :%[2]d
		ip daddr @localv4 return
		ip saddr @skip_sources return
		ip daddr @excluded return
		ip saddr @sources meta l4proto tcp redirect to :%[2]d
		ip daddr @podkop_subnets meta l4proto tcp redirect to :%[2]d
	}
	chain tim_out {
		type nat hook output priority dstnat + 5; policy accept;
		ip daddr %[1]s meta l4proto tcp redirect to :%[2]d
	}
	chain tim_forward {
		type filter hook forward priority filter - 5; policy accept;
		ip daddr %[1]s reject
		iifname != @interfaces return
		ip daddr @localv4 return
		ip daddr @blocked reject
		ip saddr @skip_sources return
		ip daddr @excluded return
		ip saddr @sources meta l4proto udp reject
		ip daddr @podkop_subnets udp dport 443 reject
	}
}
`, fakeNet, redirPort)
	return b.String()
}

func (a *app) applyNft() error {
	if !a.noUDP {
		// Помеченные пакеты ядро отдаёт движку, а не отправляет дальше
		exec.Command("ip", "route", "replace", "local", "0.0.0.0/0", "dev", "lo", "table", rtTable).Run()
		mark := fmt.Sprintf("%#x/%#x", fwmark, fwmark)
		exec.Command("ip", "rule", "del", "fwmark", mark, "table", rtTable).Run()
		exec.Command("ip", "rule", "add", "fwmark", mark, "table", rtTable, "priority", rtTable).Run()
		err := a.loadNft()
		if err == nil {
			return nil
		}
		a.noUDP = true
		println("WARN UDP через сервер не работает, нужен пакет kmod-nft-tproxy:", strings.SplitN(err.Error(), "\n", 2)[0])
	}
	return a.loadNft()
}

func (a *app) loadNft() error {
	c := exec.Command("nft", "-f", "-")
	c.Stdin = strings.NewReader(a.nft())
	if out, err := c.CombinedOutput(); err != nil {
		return errors.New("nft: " + strings.TrimSpace(string(out)) + " " + err.Error())
	}
	return nil
}

// Файл в формате sing-box: по нему агент узнаёт адрес API и серверы
func (a *app) writeConfig() error {
	outs := []any{obj{"type": "direct", "tag": "direct-out"}}
	for _, s := range a.sections {
		var tags []string
		for _, n := range s.nodes {
			outs = append(outs, n.out)
			tags = append(tags, n.tag)
		}
		if len(tags) == 0 || s.kind == "" {
			continue
		}
		def := tags[0]
		if s.kind == "urltest" {
			def = s.name + "-urltest-out"
			outs = append(outs, obj{"type": "urltest", "tag": def, "outbounds": tags})
			tags = append(tags[:len(tags):len(tags)], def)
		}
		outs = append(outs, obj{"type": "selector", "tag": s.name + "-out", "outbounds": tags, "default": def})
	}
	b, err := json.Marshal(obj{"outbounds": outs,
		"experimental": obj{"clash_api": obj{"external_controller": apiAddr, "secret": a.secret}}})
	if err != nil {
		return err
	}
	os.MkdirAll(filepath.Dir(a.confPath), 0755)
	os.Remove(a.confPath + ".new")
	if err = os.WriteFile(a.confPath+".new", b, 0600); err != nil {
		return err
	}
	return os.Rename(a.confPath+".new", a.confPath)
}

// Куда отправить соединение, которое перенаправил nftables
func (a *app) target(c net.Conn) (M.Socksaddr, *section, error) {
	d, err := original(c)
	if err != nil {
		return d, nil, err
	}
	return a.route(M.SocksaddrFromNet(c.RemoteAddr()).Unwrap().Addr, d)
}

// Домен или адрес назначения и секция, через которую он должен идти
func (a *app) route(from netip.Addr, d M.Socksaddr) (M.Socksaddr, *section, error) {
	if fakeNet.Contains(d.Addr) {
		e, ok := a.dns.lookup(d.Addr)
		if !ok {
			return d, nil, errors.New("домен для " + d.String() + " неизвестен")
		}
		return M.ParseSocksaddrHostPort(e.domain, d.Port), e.sec, nil
	}
	var best *section
	for _, s := range a.sections {
		for _, p := range s.sources {
			if p.Contains(from) && !d.Addr.IsPrivate() && !d.Addr.IsLoopback() && best == nil {
				best = s
			}
		}
	}
	a.rules.RLock()
	defer a.rules.RUnlock()
	for _, x := range a.subnets {
		if x.s.mode == "proxy" && (best == nil || x.s.idx < best.idx) && x.p.Contains(d.Addr) {
			best = x.s
		}
	}
	if best == nil {
		return d, nil, errors.New("нет правила для " + d.String())
	}
	return d, best, nil
}

func fatal(err error) {
	println("FATAL", err.Error())
	os.Exit(1)
}

func daemon(conf string) {
	a := &app{}
	if err := a.load(conf); err != nil {
		fatal(err)
	}
	var k [16]byte
	rand.Read(k[:])
	a.secret = hex.EncodeToString(k[:])
	a.build()
	a.dns.restore(fakeFile)
	if err := a.dns.serve(dnsAddr); err != nil {
		fatal(err)
	}
	l, err := net.Listen("tcp", apiAddr)
	if err != nil {
		fatal(err)
	}
	go (&http.Server{Handler: a, ReadHeaderTimeout: 10 * time.Second}).Serve(l)
	sem := make(chan struct{}, maxConns)
	if err = a.listen("0.0.0.0:"+strconv.Itoa(redirPort), sem, a.target); err != nil {
		fatal(err)
	}
	if err = a.serveUDP(redirPort); err != nil {
		a.noUDP = true
		println("WARN UDP:", err.Error())
	}
	if err = a.writeConfig(); err != nil {
		fatal(err)
	}
	if err = a.applyNft(); err != nil {
		fatal(err)
	}
	if a.touchDNS { // DNS роутера переключаем, только когда уже готовы отвечать
		if out, err := exec.Command("/usr/bin/podkop", "dns_on").CombinedOutput(); err != nil {
			println("ERROR dnsmasq:", string(out), err.Error())
		}
	}
	println("INFO tim-core", version, "работает")
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	go a.background()
	s := <-sig
	a.dns.save(fakeFile)
	if s == syscall.SIGHUP { // новые настройки: запускаемся заново тем же процессом
		a.conns.close("")
		println("ERROR", syscall.Exec(os.Args[0], os.Args, os.Environ()).Error())
		os.Exit(1)
	}
}

func (a *app) background() {
	for _, s := range a.sections {
		if s.mode == "proxy" && s.kind != "selector" {
			go s.watch()
		}
	}
	missing := false
	for _, x := range a.sources {
		if _, err := os.Stat(x.file()); err != nil {
			missing = true
		}
	}
	wait := 2 * time.Minute // после включения роутеру есть чем заняться, списки уже есть с прошлого раза
	if missing {
		wait = 0
	}
	next := time.Now().Add(wait)
	pause := time.Minute
	for {
		if len(a.sources) > 0 && !time.Now().Before(next) {
			changed, failed := a.download()
			if changed {
				a.build()
				if err := a.applyNft(); err != nil {
					println("ERROR", err.Error())
				}
				exec.Command("/usr/bin/podkop", "dns_flush").Run()
			}
			next = time.Now().Add(a.refresh)
			if failed > 0 {
				next = time.Now().Add(pause)
				pause = min(pause*2, time.Hour)
			}
		}
		debug.FreeOSMemory()
		a.dns.save(fakeFile)
		time.Sleep(time.Minute)
	}
}

// Текущий сервер проверяем часто, остальные редко: каждая проверка занимает слабый процессор
func (s *section) watch() {
	if len(s.nodes) == 0 {
		return
	}
	for i := 0; ; i++ {
		if s.kind != "urltest" {
			s.test(s.nodes[0], 8*time.Second)
			return
		}
		s.mu.Lock()
		active := time.Since(s.used) < 30*time.Minute
		s.mu.Unlock()
		if i == 0 || (active && i%5 == 0) || i%20 == 0 {
			s.testAll(8 * time.Second)
		} else if _, err := s.test(s.current(), 8*time.Second); err != nil {
			s.testAll(8 * time.Second)
		}
		time.Sleep(s.every)
	}
}
