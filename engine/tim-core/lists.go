package main

// Списки доменов и адресов: готовые (те же, что у podkop), свои из настроек и по ссылкам.
// Скачанное лежит на флеше, поэтому после перезагрузки роутер работает сразу. Пишем, только если список изменился.

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"hash/fnv"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

const listsURL = "https://raw.githubusercontent.com/itdoginfo/allow-domains/main/"

var listDir = "/etc/tim-core/lists"

var listDirs = map[string]string{
	"russia_inside": "Russia/inside-raw", "russia_outside": "Russia/outside-raw", "ukraine_inside": "Ukraine/inside-raw",
	"anime": "Categories/anime", "block": "Categories/block", "geoblock": "Categories/geoblock", "hodca": "Categories/hodca",
	"news": "Categories/news", "porn": "Categories/porn",
}

var withSubnets = " cloudflare cloudfront digitalocean discord hetzner meta ovh roblox telegram twitter "

type source struct {
	sec     *section
	url     string
	subnets bool
}

func community(s *section, name string) []source {
	p := listDirs[name]
	if p == "" {
		p = "Services/" + name
	}
	out := []source{{s, listsURL + p + ".lst", false}}
	if strings.Contains(withSubnets, " "+name+" ") {
		out = append(out, source{s, listsURL + "Subnets/IPv4/" + name + ".lst", true})
	}
	return out
}

func (s source) file() string {
	h := fnv.New32a()
	h.Write([]byte(s.url))
	return filepath.Join(listDir, strconv.FormatUint(uint64(h.Sum32()), 16)+".lst")
}

// Строки списка: пробелы и запятые разделяют, после // и # комментарий
func words(r io.Reader, f func(string)) {
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		l, _, _ := strings.Cut(sc.Text(), "#")
		l, _, _ = strings.Cut(l, "//")
		for _, w := range strings.FieldsFunc(l, func(c rune) bool { return c == ' ' || c == ',' || c == '\t' || c == '\r' }) {
			f(w)
		}
	}
}

func addDomain(m map[string]*section, s *section, d string) {
	d = strings.ToLower(strings.Trim(strings.TrimPrefix(d, "*"), "."))
	if d == "" || strings.ContainsAny(d, "/:*<>\"") {
		return
	}
	if o := m[d]; o == nil || s.idx < o.idx {
		m[strings.Clone(d)] = s
	}
}

type subnet struct {
	p     netip.Prefix
	s     *section
	voice bool
}

func prefix(v string) (netip.Prefix, bool) {
	if !strings.Contains(v, "/") {
		v += "/32"
	}
	p, err := netip.ParsePrefix(v)
	return p.Masked(), err == nil && p.Addr().Is4() && p.Bits() > 0
}

// Скачать всё заново. true, если что-то изменилось
func (a *app) download() (changed bool, failed int) {
	for _, src := range a.sources {
		b, err := a.fetch(src.url)
		if err != nil {
			println("WARN список", src.url, err.Error())
			failed++
			continue
		}
		f := src.file()
		if old, _ := os.ReadFile(f); bytes.Equal(old, b) {
			continue
		}
		os.MkdirAll(listDir, 0755)
		if err = os.WriteFile(f+".new", b, 0644); err == nil {
			err = os.Rename(f+".new", f)
		}
		if err != nil { // флеш заполнен: обойдёмся без копии
			println("ERROR", err.Error())
			os.Remove(f + ".new")
			failed++
			continue
		}
		changed = true
	}
	return
}

// Сначала тем путём, который выбран в настройках, потом другим
func (a *app) fetch(url string) ([]byte, error) {
	direct := func(ctx context.Context, _, addr string) (net.Conn, error) {
		return (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, "tcp", addr)
	}
	var paths []func(context.Context, string, string) (net.Conn, error)
	paths = append(paths, direct)
	if s := a.listSec; s != nil {
		via := func(_ context.Context, _, addr string) (net.Conn, error) {
			c, _, err := s.connect(M.ParseSocksaddr(addr))
			return c, err
		}
		if a.listsVia {
			paths = append([]func(context.Context, string, string) (net.Conn, error){via}, paths...)
		} else {
			paths = append(paths, via)
		}
	}
	var last error
	for _, d := range paths {
		b, err := get(url, d, 40*time.Second)
		if err == nil {
			return b, nil
		}
		last = err
	}
	return nil, last
}

func get(url string, dial func(context.Context, string, string) (net.Conn, error), limit time.Duration) ([]byte, error) {
	t := &http.Transport{DialContext: dial, DisableKeepAlives: true}
	r, err := (&http.Client{Transport: t, Timeout: limit}).Get(url)
	if err != nil {
		return nil, err
	}
	defer r.Body.Close()
	b, err := io.ReadAll(io.LimitReader(r.Body, 2<<20))
	if err == nil && r.StatusCode != 200 {
		err = errors.New(r.Status)
	}
	return b, err
}
