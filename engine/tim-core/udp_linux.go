package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"syscall"
)

const (
	ipTransparent     = 19
	ipRecvOrigDstAddr = 20
)

func transparent(port int, more func(fd int) error) (*net.UDPConn, error) {
	return transparentAt(netip.AddrPortFrom(netip.IPv4Unspecified(), uint16(port)), more)
}

func transparentAt(at netip.AddrPort, more func(fd int) error) (*net.UDPConn, error) {
	lc := net.ListenConfig{Control: func(_, _ string, c syscall.RawConn) error {
		var err error
		if e := c.Control(func(fd uintptr) {
			if err = syscall.SetsockoptInt(int(fd), syscall.SOL_IP, ipTransparent, 1); err == nil && more != nil {
				err = more(int(fd))
			}
			if err == nil {
				err = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
			}
		}); e != nil {
			return e
		}
		return err
	}}
	c, err := lc.ListenPacket(context.Background(), "udp4", at.String())
	if err != nil {
		return nil, err
	}
	return c.(*net.UDPConn), nil
}

type replier struct {
	*net.UDPConn
	to netip.AddrPort
}

func (r replier) Write(p []byte) (int, error) { return r.WriteToUDPAddrPort(p, r.to) }

// Приём пакетов, которые nftables отдал через tproxy: адрес назначения приходит рядом с данными
func (a *app) serveUDP(port int) error {
	c, err := transparent(port, func(fd int) error {
		return syscall.SetsockoptInt(fd, syscall.SOL_IP, ipRecvOrigDstAddr, 1)
	})
	if err != nil {
		return err
	}
	reply := func(from, to netip.AddrPort) (io.WriteCloser, error) {
		w, err := transparentAt(to, nil)
		if err != nil {
			return nil, err
		}
		return replier{w, from}, nil
	}
	go func() {
		b, oob := make([]byte, udpPacket), make([]byte, 128)
		for {
			n, on, _, from, err := c.ReadMsgUDPAddrPort(b, oob)
			if err != nil {
				continue
			}
			ms, _ := syscall.ParseSocketControlMessage(oob[:on])
			for _, m := range ms {
				if m.Header.Level == syscall.SOL_IP && m.Header.Type == ipRecvOrigDstAddr && len(m.Data) >= 8 {
					to := netip.AddrPortFrom(netip.AddrFrom4([4]byte(m.Data[4:8])), binary.BigEndian.Uint16(m.Data[2:4]))
					a.packet(netip.AddrPortFrom(from.Addr().Unmap(), from.Port()), to, b[:n], reply)
				}
			}
		}
	}()
	return nil
}
