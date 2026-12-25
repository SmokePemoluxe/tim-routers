package main

// Сервер из настроек sing-box (outbound). Так приходят цепочки «секция через секцию» и маленькие конфиги агента.

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
)

type outboundJSON struct {
	Type       string `json:"type"`
	Tag        string `json:"tag"`
	Link       string `json:"link"` // ссылка целиком: её пишет сам tim-core
	Interface  string `json:"bind_interface"`
	Detour     string `json:"detour"`
	Server     string `json:"server"`
	ServerPort int    `json:"server_port"`
	UUID       string `json:"uuid"`
	Flow       string `json:"flow"`
	Password   string `json:"password"`
	Method     string `json:"method"`
	Username   string `json:"username"`
	Version    string `json:"version"`
	Obfs       struct {
		Type     string `json:"type"`
		Password string `json:"password"`
	} `json:"obfs"`
	TLS struct {
		Enabled  bool     `json:"enabled"`
		SNI      string   `json:"server_name"`
		Insecure bool     `json:"insecure"`
		ALPN     []string `json:"alpn"`
		UTLS     struct {
			FP string `json:"fingerprint"`
		} `json:"utls"`
		Reality struct {
			Enabled bool   `json:"enabled"`
			PBK     string `json:"public_key"`
			SID     string `json:"short_id"`
		} `json:"reality"`
	} `json:"tls"`
	Transport struct {
		Type    string          `json:"type"`
		Path    string          `json:"path"`
		Host    any             `json:"host"`
		Mode    string          `json:"mode"`
		Service string          `json:"service_name"`
		Extra   json.RawMessage `json:"extra"`
		Headers map[string]any  `json:"headers"`
	} `json:"transport"`
}

// Переводим в ссылку: разбор ссылок уже есть, второй такой же не нужен
func (o *outboundJSON) server() (*server, error) {
	if o.Link != "" {
		return parse(o.Link)
	}
	q := url.Values{}
	u := url.URL{Host: joinHostPort(o.Server, o.ServerPort)}
	switch o.Type {
	case "vless":
		u.Scheme, u.User = "vless", url.User(o.UUID)
		q.Set("flow", o.Flow)
	case "trojan":
		u.Scheme, u.User = "trojan", url.User(o.Password)
		if !o.TLS.Enabled {
			q.Set("security", "none")
		}
	case "shadowsocks":
		u.Scheme, u.User = "ss", url.User(base64.RawURLEncoding.EncodeToString([]byte(o.Method+":"+o.Password)))
	case "hysteria2":
		u.Scheme, u.User = "hysteria2", url.User(o.Password)
		q.Set("obfs", o.Obfs.Type)
		q.Set("obfs-password", o.Obfs.Password)
	case "socks":
		u.Scheme = "socks5"
		if strings.HasPrefix(o.Version, "4") {
			u.Scheme = "socks4"
		}
		if o.Username != "" {
			u.User = url.UserPassword(o.Username, o.Password)
		}
	default:
		return nil, errors.New("тип " + o.Type + " не поддерживается")
	}
	if o.TLS.Enabled {
		q.Set("security", "tls")
		q.Set("sni", o.TLS.SNI)
		q.Set("fp", o.TLS.UTLS.FP)
		q.Set("alpn", strings.Join(o.TLS.ALPN, ","))
		if o.TLS.Insecure {
			q.Set("insecure", "1")
		}
		if o.TLS.Reality.Enabled {
			q.Set("security", "reality")
			q.Set("pbk", o.TLS.Reality.PBK)
			q.Set("sid", o.TLS.Reality.SID)
		}
	}
	if t := o.Transport; t.Type != "" {
		q.Set("type", t.Type)
		q.Set("path", t.Path)
		q.Set("serviceName", t.Service)
		q.Set("mode", t.Mode)
		q.Set("extra", string(t.Extra))
		h := fmt.Sprint(t.Headers["Host"])
		if s, ok := t.Host.(string); ok {
			h = s
		}
		if h != "<nil>" {
			q.Set("host", h)
		}
	}
	for k, v := range q {
		if v[0] == "" {
			q.Del(k)
		}
	}
	u.RawQuery = q.Encode()
	return parse(u.String())
}

func joinHostPort(h string, p int) string {
	if strings.Contains(h, ":") {
		h = "[" + h + "]"
	}
	return h + ":" + strconv.Itoa(p)
}
