package main

import (
	"net"
	"syscall"
)

// Wi-Fi 恢复必须走已核实的物理网卡。即使 VPN 有重叠的私网路由也不允许改道。
// 索引 0 沿用普通配对连接的系统路由。
func dialerFor(index int) *net.Dialer {
	d := &net.Dialer{}
	if index != 0 {
		d.Control = func(_, _ string, c syscall.RawConn) error {
			var bindErr error
			if err := c.Control(func(fd uintptr) {
				bindErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, index)
			}); err != nil {
				return err
			}
			return bindErr
		}
	}
	return d
}
