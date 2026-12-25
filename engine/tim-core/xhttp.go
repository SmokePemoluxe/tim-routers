package main

// Транспорт xhttp (splithttp) из Xray: режимы stream-one, stream-up и packet-up поверх HTTP/2.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/net/http2"
)

type xConn struct {
	noAddr
	s      *server
	cc     *http2.ClientConn
	ctx    context.Context
	cancel context.CancelFunc
	id     string
	up     *io.PipeWriter // stream-one и stream-up
	seq    int            // packet-up
	mu     sync.Mutex
	ready  chan struct{}
	body   io.ReadCloser
	err    error
}

func (s *server) xhttpDial(ctx context.Context) (net.Conn, error) {
	cc, err := s.h2Conn(ctx)
	if err != nil {
		return nil, err
	}
	c := &xConn{s: s, cc: cc, ready: make(chan struct{})}
	c.ctx, c.cancel = context.WithCancel(context.Background())
	var pr *io.PipeReader
	if s.x.mode != "packet-up" {
		pr, c.up = io.Pipe()
	}
	if s.x.mode == "stream-one" {
		go c.down(c.request("POST", "", pr))
		return c, nil
	}
	var b [16]byte
	rand.Read(b[:])
	h := hex.EncodeToString(b[:])
	c.id = h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
	go c.down(c.request("GET", c.id, nil))
	if s.x.mode == "stream-up" {
		req := c.request("POST", c.id, pr)
		go func() {
			err := c.do(req)
			if err == nil {
				err = io.ErrClosedPipe
			}
			pr.CloseWithError(err)
		}()
	}
	return c, nil
}

func (c *xConn) request(method, tail string, body io.Reader) *http.Request {
	path, query, _ := strings.Cut(c.s.path, "?")
	path = "/" + strings.Trim(path, "/") + "/"
	if path == "//" {
		path = "/"
	}
	u := &url.URL{Scheme: "https", Host: c.s.host, Path: path, RawQuery: query}
	h := http.Header{"User-Agent": {userAgent}, "Accept": {"*/*"}, "Cache-Control": {"no-cache"}, "Pragma": {"no-cache"},
		"Sec-Fetch-Mode": {"cors"}, "Sec-Fetch-Dest": {"empty"}, "Sec-Fetch-Site": {"same-origin"},
		"Referer": {"https://" + c.s.host + path + "?x_padding=" + c.s.x.pad()}}
	for k, v := range c.s.x.headers {
		h.Set(k, v)
	}
	u.Path += tail
	r := &http.Request{Method: method, URL: u, Host: c.s.host, Header: h}
	if body != nil {
		r.Body = io.NopCloser(body)
		r.ContentLength = -1
		if !c.s.x.noGRPC {
			h.Set("Content-Type", "application/grpc")
		}
	}
	return r.WithContext(c.ctx)
}

const userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"

func (c *xConn) down(r *http.Request) {
	resp, err := c.cc.RoundTrip(r)
	if err == nil && resp.StatusCode != 200 {
		resp.Body.Close()
		err = errors.New("xhttp: " + resp.Status)
	}
	if err != nil {
		c.err = err
		if c.up != nil {
			c.up.CloseWithError(err)
		}
	} else {
		c.body = resp.Body
	}
	close(c.ready)
}

func (c *xConn) do(r *http.Request) error {
	resp, err := c.cc.RoundTrip(r)
	if err != nil {
		return err
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 {
		return errors.New("xhttp: " + resp.Status)
	}
	return nil
}

func (c *xConn) Read(p []byte) (int, error) {
	<-c.ready
	if c.err != nil {
		return 0, c.err
	}
	return c.body.Read(p)
}

func (c *xConn) Write(p []byte) (int, error) {
	if c.up != nil {
		return c.up.Write(p)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for n := 0; n < len(p); {
		e := min(n+c.s.x.post, len(p))
		r := c.request("POST", c.id+"/"+strconv.Itoa(c.seq), nil)
		r.Body, r.ContentLength = io.NopCloser(bytes.NewReader(p[n:e])), int64(e-n)
		c.seq++
		if err := c.do(r); err != nil {
			return n, err
		}
		n = e
	}
	return len(p), nil
}

func (c *xConn) Close() error {
	if c.up != nil {
		c.up.Close()
	}
	c.cancel()
	return nil
}
