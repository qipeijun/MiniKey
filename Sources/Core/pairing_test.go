package main

import (
	"bytes"
	"net"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// 仅使用本机回环和随机测试身份，模拟首次申请、过期、拒绝、信任和撤权。
func TestPairingInvitation(t *testing.T) {
	peer, _, server := fixtureKey(t)
	key, seed, controller := fixtureKey(t)
	other, _, _ := fixtureKey(t)
	token, _, _ := fixtureKey(t)
	open := func(peers []ssh.PublicKey) (*receiver, string) {
		l, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		r := listenOnce(l, server, peers, true, other)
		r.temporary = len(peers) == 0
		localReceiver.Lock()
		localReceiver.current = r
		localReceiver.Unlock()
		return r, l.Addr().String()
	}
	defer receiverState(true)
	r, addr := open(nil)
	if !setInvitation(token) {
		t.Fatal("open")
	}
	if pairingAt(addr, other, key, token, true) != 4 ||
		pairingAt(addr, peer, key, other, true) != 2 || pendingController() != "" {
		t.Fatal("wrong identity or invitation")
	}
	if pairingAt(addr, peer, key, token, false) != 3 || pendingController() != key {
		t.Fatal("cross-mode pairing compatibility")
	}
	if pairingAt(addr, peer, key, token, true) != 3 || pairingAt(addr, peer, key, token, true) != 3 ||
		pairingAt(addr, peer, other, token, true) != 2 || pendingController() != key {
		t.Fatal("one pending controller")
	}
	if contactAddress(addr, peer, seed, true, other) == receiverReady || r.state() != 1 {
		t.Fatal("pending granted access")
	}
	r.mu.Lock()
	r.invitation.until = time.Now().Add(-time.Second)
	r.mu.Unlock()
	if pairingAt(addr, peer, key, token, true) != 2 || pendingController() != "" {
		t.Fatal("expired")
	}
	if !setInvitation("") || r.state() != 0 {
		t.Fatal("temporary listener remains")
	}
	r, addr = open([]ssh.PublicKey{controller.PublicKey()})
	if pairingAt(addr, peer, key, "", true) != 1 || pairingAt(addr, peer, other, token, true) != 2 ||
		!setInvitation(token) || pairingAt(addr, peer, other, token, true) != 3 || !setInvitation("") ||
		pairingAt(addr, peer, key, "", true) != 1 || r.state() != 1 {
		t.Fatal("existing trust")
	}
	// 复用现场申请并确认的同一对测试身份。测试指令不能关闭监听或占用重启队列。
	var reply [128]byte
	if requestReply(addr, peer, seed, testActionFor(true), other, reply[:]) != receiverReady ||
		!bytes.Equal(bytes.TrimRight(reply[:], "\x00"), recoveryAddresses()) ||
		!takeConnectionTest() || takeConnectionTest() || r.state() != 1 {
		t.Fatal("测试应只返回一次回执，且不排队重启")
	}
	clear(reply[:])
	if requestReply(addr, peer, seed, testActionFor(false), other, reply[:]) != receiverReady ||
		!bytes.Equal(bytes.TrimRight(reply[:], "\x00"), recoveryAddresses()) ||
		!takeConnectionTest() {
		t.Fatal("跨模式测试应返回回执和局域网恢复地址")
	}
	clear(reply[:])
	if requestReply(addr, peer, seed, testActionFor(true), token, reply[:]) == receiverReady ||
		reply != [128]byte{} ||
		takeConnectionTest() || r.state() != 1 {
		t.Fatal("启动标识不符时不得回执")
	}
	if contactAddress(addr, peer, seed, true, other) != receiverReady || setInvitation(token) || stopForUpdate() {
		t.Fatal("queued restart must win")
	}
	receiverState(true)
	_, addr = open(nil)
	if pairingAt(addr, peer, key, "", true) != 2 {
		t.Fatal("revoked")
	}
}
