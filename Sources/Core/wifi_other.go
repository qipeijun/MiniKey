//go:build !darwin

package main

import (
	"errors"
	"net"
	"syscall"
)

// 非 Apple 平台只运行通用核心测试，不能降级成未绑定的 Wi-Fi 连接。
func dialerFor(index int) *net.Dialer {
	d := &net.Dialer{}
	if index != 0 {
		d.Control = func(_, _ string, _ syscall.RawConn) error { return errors.ErrUnsupported }
	}
	return d
}
