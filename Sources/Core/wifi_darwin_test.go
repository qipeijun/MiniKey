package main

import (
	"net"
	"syscall"
	"testing"
	"time"
)

// 仅用回环接口验证真实 socket 的接口约束，不连接用户设备。
func TestBoundRecoveryInterface(t *testing.T) {
	loopback, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	d := dialerFor(loopback.Index)
	d.Timeout = time.Second
	c, err := d.Dial("tcp4", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	raw, err := c.(*net.TCPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var index int
	var readErr error
	err = raw.Control(func(fd uintptr) {
		index, readErr = syscall.GetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF)
	})
	if err != nil || readErr != nil || index != loopback.Index || dialerFor(0).Control != nil {
		t.Fatalf("局域网约束或普通配对线路异常 %d %v %v", index, err, readErr)
	}
}
