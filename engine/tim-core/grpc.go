package main

// Транспорт gRPC («gun»).

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
)

func (s *server) grpcDial(ctx context.Context) (net.Conn, error) {
	cc, err := s.h2Conn(ctx)
	if err != nil {
		return nil, err
	}
	pr, pw := io.Pipe()
	rctx, cancel := context.WithCancel(context.Background())
	scheme := "https"
	if s.security == "" {
		scheme = "http"
	}
	req := (&http.Request{Method: "POST", URL: &url.URL{Scheme: scheme, Host: s.host, Path: "/" + s.path + "/Tun"}, Host: s.host, Body: pr,
		Header: http.Header{"Content-Type": {"application/grpc"}, "User-Agent": {"grpc-go/1.48.0"}, "Te": {"trailers"}}}).WithContext(rctx)
	c := &gunConn{pw: pw, cancel: cancel, ready: make(chan struct{})}
	go func() {
		resp, err := cc.RoundTrip(req)
		if err == nil && resp.StatusCode != 200 {
			resp.Body.Close()
			err = errors.New("gRPC: " + resp.Status)
		}
		if err != nil {
			c.err = err
			pr.CloseWithError(err)
		} else {
			c.body, c.r = resp.Body, bufio.NewReaderSize(resp.Body, 4096)
		}
		close(c.ready)
	}()
	return c, nil
}

type gunConn struct {
	noAddr
	pw     *io.PipeWriter
	cancel context.CancelFunc
	ready  chan struct{}
	err    error
	body   io.ReadCloser
	r      *bufio.Reader
	left   int
}

func (c *gunConn) Read(p []byte) (int, error) {
	<-c.ready
	if c.err != nil {
		return 0, c.err
	}
	for c.left == 0 { // 5 байт gRPC, 0x0A, длина varint
		if _, err := c.r.Discard(6); err != nil {
			return 0, err
		}
		n, err := binary.ReadUvarint(c.r)
		if err != nil {
			return 0, err
		}
		c.left = int(n)
	}
	if len(p) > c.left {
		p = p[:c.left]
	}
	n, err := c.r.Read(p)
	c.left -= n
	return n, err
}

func (c *gunConn) Write(p []byte) (int, error) {
	b := make([]byte, 6, len(p)+11)
	b[5] = 0x0A
	b = binary.AppendUvarint(b, uint64(len(p)))
	b = append(b, p...)
	binary.BigEndian.PutUint32(b[1:], uint32(len(b)-5))
	if _, err := c.pw.Write(b); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (c *gunConn) Close() error { c.cancel(); return c.pw.Close() }
