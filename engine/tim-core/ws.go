package main

// Клиент WebSocket: только двоичные кадры, этого хватает для прокси.

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"
)

type wsConn struct {
	net.Conn
	r    *bufio.Reader
	left uint64
	mu   sync.Mutex
}

func wsClient(ctx context.Context, c net.Conn, host, path string) (net.Conn, error) {
	if d, ok := ctx.Deadline(); ok {
		c.SetDeadline(d)
	}
	var k [16]byte
	rand.Read(k[:])
	req := "GET " + path + " HTTP/1.1\r\nHost: " + host + "\r\nUser-Agent: Mozilla/5.0\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " +
		base64.StdEncoding.EncodeToString(k[:]) + "\r\n\r\n"
	w := &wsConn{Conn: c, r: bufio.NewReaderSize(c, 4096)}
	_, err := io.WriteString(c, req)
	for first := true; err == nil; first = false {
		var l string
		if l, err = w.r.ReadString('\n'); err != nil {
			break
		}
		if first && !strings.Contains(l, " 101") {
			err = errors.New("WebSocket: " + strings.TrimSpace(l))
		} else if l == "\r\n" {
			c.SetDeadline(time.Time{})
			return w, nil
		}
	}
	c.Close()
	return nil, err
}

func (w *wsConn) frame(op byte, p []byte) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	b := make([]byte, 0, len(p)+14)
	b = append(b, 0x80|op)
	switch {
	case len(p) < 126:
		b = append(b, 0x80|byte(len(p)))
	case len(p) < 65536:
		b = binary.BigEndian.AppendUint16(append(b, 0x80|126), uint16(len(p)))
	default:
		b = binary.BigEndian.AppendUint64(append(b, 0x80|127), uint64(len(p)))
	}
	var m [4]byte
	rand.Read(m[:])
	b = append(b, m[:]...)
	n := len(b)
	b = append(b, p...)
	for i := range b[n:] {
		b[n+i] ^= m[i&3]
	}
	_, err := w.Conn.Write(b)
	return err
}

func (w *wsConn) Write(p []byte) (int, error) {
	if err := w.frame(2, p); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (w *wsConn) Read(p []byte) (int, error) {
	for w.left == 0 {
		var h [8]byte
		if _, err := io.ReadFull(w.r, h[:2]); err != nil {
			return 0, err
		}
		op, n := h[0]&15, uint64(h[1]&127)
		if h[1]&0x80 != 0 {
			return 0, errors.New("WebSocket: кадр сервера с маской")
		}
		if n == 126 {
			if _, err := io.ReadFull(w.r, h[:2]); err != nil {
				return 0, err
			}
			n = uint64(binary.BigEndian.Uint16(h[:2]))
		} else if n == 127 {
			if _, err := io.ReadFull(w.r, h[:]); err != nil {
				return 0, err
			}
			n = binary.BigEndian.Uint64(h[:])
		}
		if op < 8 {
			w.left = n
			continue
		}
		if op == 8 || n > 125 {
			return 0, io.EOF
		}
		d := make([]byte, n)
		if _, err := io.ReadFull(w.r, d); err != nil {
			return 0, err
		}
		if op == 9 {
			w.frame(10, d)
		}
	}
	if uint64(len(p)) > w.left {
		p = p[:w.left]
	}
	n, err := w.r.Read(p)
	w.left -= uint64(n)
	return n, err
}
