package main

import (
	"encoding/binary"
	"net"
	"net/netip"
	"syscall"

	M "github.com/sagernet/sing/common/metadata"
)

// Куда шло соединение до перенаправления nftables (SO_ORIGINAL_DST, IPv4)
func original(c net.Conn) (M.Socksaddr, error) {
	rc, err := c.(*net.TCPConn).SyscallConn()
	if err != nil {
		return M.Socksaddr{}, err
	}
	var a *syscall.IPv6Mreq
	if e := rc.Control(func(fd uintptr) { a, err = syscall.GetsockoptIPv6Mreq(int(fd), syscall.IPPROTO_IP, 80) }); e != nil {
		err = e
	}
	if err != nil {
		return M.Socksaddr{}, err
	}
	m := a.Multiaddr
	return M.SocksaddrFromNetIP(netip.AddrPortFrom(netip.AddrFrom4([4]byte(m[4:8])), binary.BigEndian.Uint16(m[2:4]))), nil
}
