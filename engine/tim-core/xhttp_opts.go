package main

import (
	"encoding/json"
	"errors"
	"math/rand/v2"
	"net"
	"strconv"
	"strings"
	"time"
)

// Настройки xhttp из параметра extra. Те, что меняют разметку запросов, не поддерживаются: лучше отказаться сразу.
type xhttpOpts struct {
	mode           string
	padMin, padMax int
	post           int // байт в одном запросе режима packet-up
	noGRPC         bool
	headers        map[string]string
}

// «100-1000», "100" или 100
func numRange(v any, lo, hi int) (int, int) {
	switch v := v.(type) {
	case float64:
		return int(v), int(v)
	case string:
		a, b, two := strings.Cut(v, "-")
		x, e1 := strconv.Atoi(a)
		y, e2 := x, error(nil)
		if two {
			y, e2 = strconv.Atoi(b)
		}
		if e1 == nil && e2 == nil && x > 0 && y >= x {
			return x, y
		}
	}
	return lo, hi
}

func (x *xhttpOpts) parse(extra, mode, security string) error {
	x.mode, x.padMin, x.padMax, x.post = mode, 100, 1000, 32<<10
	if security == "" {
		return errors.New("xhttp без TLS или REALITY не поддерживается")
	}
	var e map[string]any
	if extra != "" {
		if err := json.Unmarshal([]byte(extra), &e); err != nil {
			return errors.New("xhttp: не разобрать extra")
		}
	}
	for k, v := range e {
		if v == nil || v == "" || v == false || v == 0.0 {
			continue
		}
		switch k {
		case "xPaddingBytes":
			x.padMin, x.padMax = numRange(v, 100, 1000)
		case "scMaxEachPostBytes":
			if lo, _ := numRange(v, x.post, 0); lo < x.post {
				x.post = lo
			}
		case "noGRPCHeader":
			x.noGRPC = v == true
		case "headers":
			x.headers = map[string]string{}
			if m, ok := v.(map[string]any); ok {
				for hk, hv := range m {
					if hs, ok := hv.(string); ok {
						x.headers[hk] = hs
					}
				}
			}
		case "xmux", "scMinPostsIntervalMs", "noSSEHeader", "scMaxBufferedPosts", "scStreamUpServerSecs":
		default:
			return errors.New("xhttp: настройка " + k + " не поддерживается")
		}
	}
	switch mode {
	case "", "auto":
		if x.mode = "packet-up"; security == "reality" {
			x.mode = "stream-one"
		}
	case "stream-one", "stream-up", "packet-up":
	default:
		return errors.New("xhttp: режим " + mode + " не поддерживается")
	}
	return nil
}

func (x *xhttpOpts) pad() string {
	return strings.Repeat("X", x.padMin+rand.IntN(x.padMax-x.padMin+1))
}

// Поток внутри HTTP/2 своих адресов и таймеров не имеет
type noAddr struct{}

func (noAddr) LocalAddr() net.Addr              { return &net.TCPAddr{} }
func (noAddr) RemoteAddr() net.Addr             { return &net.TCPAddr{} }
func (noAddr) SetDeadline(time.Time) error      { return nil }
func (noAddr) SetReadDeadline(time.Time) error  { return nil }
func (noAddr) SetWriteDeadline(time.Time) error { return nil }
