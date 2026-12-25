package main

// Общее соединение HTTP/2 для транспортов gRPC и xhttp: рукопожатие с сервером одно, потоков внутри много.

import (
	"context"
	"net/http"
	"sync"
	"time"

	"golang.org/x/net/http2"
)

type h2State struct {
	mu sync.Mutex
	cc *http2.ClientConn
}

// Буферы маленькие: по умолчанию HTTP/2 держит до 4 МБ на поток, роутеру с 64 МБ памяти это не по силам
var h2 = func() *http2.Transport {
	t, _ := http2.ConfigureTransports(&http.Transport{HTTP2: &http.HTTP2Config{
		MaxReceiveBufferPerStream: 256 << 10, MaxReceiveBufferPerConnection: 1 << 20, MaxReadFrameSize: 16384}})
	t.AllowHTTP, t.DisableCompression = true, true
	t.ReadIdleTimeout, t.PingTimeout = 40*time.Second, 15*time.Second
	return t
}()

func (s *server) h2Conn(ctx context.Context) (*http2.ClientConn, error) {
	g := &s.h2
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.cc != nil && g.cc.CanTakeNewRequest() {
		return g.cc, nil
	}
	g.cc = nil
	c, err := s.secure(ctx)
	if err != nil {
		return nil, err
	}
	if g.cc, err = h2.NewClientConn(c); err != nil {
		c.Close()
	}
	return g.cc, err
}
