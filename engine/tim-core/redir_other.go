//go:build !linux

package main

import (
	"errors"
	"net"
	"syscall"

	M "github.com/sagernet/sing/common/metadata"
)

func original(net.Conn) (M.Socksaddr, error) { return M.Socksaddr{}, errors.New("только Linux") }

func (a *app) serveUDP(int) error { return errors.New("только Linux") }

func bindTo(name string) func(string, string, syscall.RawConn) error {
	return func(string, string, syscall.RawConn) error {
		if name == "" {
			return nil
		}
		return errors.New("только Linux")
	}
}
