package main

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

var pool = sync.Pool{New: func() any { b := make([]byte, 16384); return &b }}

func pipe(dst, src net.Conn, done chan<- struct{}, count ...*atomic.Int64) {
	b := pool.Get().(*[]byte)
	for {
		src.SetReadDeadline(time.Now().Add(5 * time.Minute))
		n, err := src.Read(*b)
		if n > 0 {
			if _, e := dst.Write((*b)[:n]); e != nil {
				break
			}
			for _, x := range count {
				x.Add(int64(n))
			}
		}
		if err != nil {
			break
		}
	}
	pool.Put(b)
	done <- struct{}{}
}

// SOCKS5 без пароля, только TCP: для проверки и для агента
func socksAccept(c net.Conn) (M.Socksaddr, error) {
	var b [262]byte
	bad := errors.New("socks")
	if _, err := io.ReadFull(c, b[:2]); err != nil || b[0] != 5 {
		return M.Socksaddr{}, bad
	}
	if _, err := io.ReadFull(c, b[:b[1]]); err != nil {
		return M.Socksaddr{}, bad
	}
	c.Write([]byte{5, 0})
	if _, err := io.ReadFull(c, b[:5]); err != nil || b[1] != 1 {
		return M.Socksaddr{}, bad
	}
	n, off := 0, 0
	switch b[3] {
	case 1:
		n, off = 4, 4
	case 4:
		n, off = 16, 4
	case 3:
		n, off = int(b[4]), 5
	default:
		return M.Socksaddr{}, bad
	}
	if _, err := io.ReadFull(c, b[5:off+n+2]); err != nil {
		return M.Socksaddr{}, bad
	}
	port := binary.BigEndian.Uint16(b[off+n:])
	h := string(b[off : off+n])
	if b[3] != 3 {
		h = net.IP(b[off : off+n]).String()
	}
	c.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
	return M.ParseSocksaddrHostPort(h, port), nil
}
