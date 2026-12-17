package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"golang.org/x/crypto/ssh"
	"net"
	"testing"
	"time"
)

func fixtureKey(t *testing.T) (string, []byte, ssh.Signer) {
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	s, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(pub), key.Seed(), s
}
func TestReceiverPairing(t *testing.T) {
	pk, _, server := fixtureKey(t)
	ctrl, seed, client := fixtureKey(t)
	other, bad, _ := fixtureKey(t)
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := listenOnce(l, server, []ssh.PublicKey{client.PublicKey()}, false, ctrl)
	defer r.stop()
	addr := l.Addr().String()
	if contactAddress(addr, other, seed, false, ctrl) != receiverWrong || contactAddress(addr, pk, bad, false, ctrl) == receiverReady {
		t.Fatal("wrong identity")
	}
	if contactAddress(addr, pk, nil, false, ctrl) != receiverReady || r.state() != 1 {
		t.Fatal("check must not queue")
	}
	if contactAddress(addr, pk, seed, false, ctrl) != receiverReady || r.state() != 2 {
		t.Fatal("missing acknowledgement")
	}
	if contactAddress(addr, pk, seed, false, ctrl) == receiverReady {
		t.Fatal("replay")
	}
	r.stop()
	if r.state() != 0 || enableReceiver("8.8.8.8", ctrl, seed, false, ctrl) != 0 {
		t.Fatal("stop or address filter")
	}
}
func TestNoChannelsOrPayload(t *testing.T) {
	ctrl, _, server := fixtureKey(t)
	_, _, client := fixtureKey(t)
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := listenOnce(l, server, []ssh.PublicKey{client.PublicKey()}, false, ctrl)
	defer r.stop()
	for i := 0; i < 3; i++ {
		c, e := ssh.Dial("tcp4", l.Addr().String(), &ssh.ClientConfig{User: principal, Timeout: time.Second, HostKeyCallback: ssh.FixedHostKey(server.PublicKey()), Auth: []ssh.AuthMethod{ssh.PublicKeys(client)}})
		if e != nil {
			t.Fatal(e)
		}
		switch i {
		case 0:
			if _, err := c.NewSession(); err == nil {
				t.Fatal("session")
			}
		case 1:
			if ok, _, _ := c.SendRequest("other", true, nil); ok {
				t.Fatal("other action")
			}
		case 2:
			if ok, _, _ := c.SendRequest(restartAction, true, []byte("not empty")); ok {
				t.Fatal("payload")
			}
		}
		c.Close()
		if r.state() != 1 {
			t.Fatal("unexpected request")
		}
	}
}

func TestReceiverAcceptsCrossModeActions(t *testing.T) {
	for _, managed := range []bool{true, false} {
		pk, _, server := fixtureKey(t)
		_, seed, client := fixtureKey(t)
		l, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		r := listenOnce(l, server, []ssh.PublicKey{client.PublicKey()}, managed, pk)
		defer r.stop()
		addr := l.Addr().String()
		if contactAddress(addr, pk, seed, !managed, pk) != receiverReady || r.state() != 2 {
			t.Fatal("cross-mode paired action should be accepted")
		}
		r.stop()
	}
}

func TestLocalFilter(t *testing.T) {
	for _, a := range []string{"", "127.0.0.1", "0.0.0.0", "8.8.8.8", "::1", "localhost"} {
		if hasLocalIPv4(a) {
			t.Fatalf("accepted %q", a)
		}
	}
}

func TestBootProof(t *testing.T) {
	pk, _, server := fixtureKey(t)
	other, _, client := fixtureKey(t)
	for _, managed := range []bool{true, false} {
		l, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		r := listenOnce(l, server, []ssh.PublicKey{client.PublicKey()}, managed, other)
		defer r.stop()
		address := l.Addr().String()
		if bootMarkerAt(address, other, managed) != nil {
			t.Fatal("untrusted sender")
		}
		raw := bootMarkerAt(address, pk, managed)
		cross := bootMarkerAt(address, pk, !managed)
		if base64.StdEncoding.EncodeToString(raw) != other || base64.StdEncoding.EncodeToString(cross) != other || r.state() != 1 {
			t.Fatal("boot marker was not verified or check consumed a restart")
		}
		r.stop()
	}
}

func TestDurablePairingAndRevocation(t *testing.T) {
	pk, _, server := fixtureKey(t)
	first, a, _ := fixtureKey(t)
	second, b, _ := fixtureKey(t)
	for _, invalid := range []string{"", first + ",", pk, first + "," + first, "bad", first + "\n"} {
		if _, e := controllerList(invalid, server.PublicKey()); e == nil {
			t.Fatal("invalid pair accepted")
		}
	}
	for i, controllers := range []string{first + "," + second, first + "," + second, second} {
		peers, e := controllerList(controllers, server.PublicKey())
		if e != nil {
			t.Fatal(e)
		}
		l, e := net.Listen("tcp4", "127.0.0.1:0")
		if e != nil {
			t.Fatal(e)
		}
		current, _, _ := fixtureKey(t)
		r := listenOnce(l, server, peers, true, current)
		addr := l.Addr().String()
		if !r.expires.IsZero() || r.state() != 1 {
			t.Fatal("idle trust must have no deadline")
		}
		if contactAddress(addr, pk, b, true, pk) != requestDenied || r.state() != 1 {
			t.Fatal("stale boot")
		}
		key := a
		if i == 2 {
			if contactAddress(addr, pk, a, true, current) == receiverReady {
				t.Fatal("revoked controller")
			}
			key = b
		}
		if contactAddress(addr, pk, key, true, current) != receiverReady || r.state() != 2 {
			t.Fatal("no ACK")
		}
		r.mu.Lock()
		r.expires = time.Now().Add(-time.Second)
		r.mu.Unlock()
		if r.state() != 0 {
			t.Fatal("expired queue remains valid")
		}
		r.stop()
	}
}

func TestStopForUpdate(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := &receiver{listener: l, queued: true, expires: time.Now().Add(time.Minute)}
	localReceiver.current = r
	defer receiverState(true)
	if stopForUpdate() || receiverState(false) != 2 {
		t.Fatal("安装更新不能打断已经确认的请求")
	}
	r.queued = false
	if !stopForUpdate() || !r.closed || localReceiver.current != nil || !stopForUpdate() {
		t.Fatal("无待处理请求时应停止接收")
	}
}

func TestDirectRestartGuard(t *testing.T) {
	direct := &net.TCPAddr{IP: net.ParseIP("100.70.1.2")}
	lan := &net.TCPAddr{IP: net.ParseIP("192.168.1.4")}
	pub := &net.TCPAddr{IP: net.ParseIP("8.8.8.8")}
	if !allowsRestart(direct, false) || !allowsRestart(direct, true) || !allowsRestart(lan, false) || allowsRestart(pub, true) {
		t.Fatal("应允许局域网和 Tailscale 私网重启，同时始终拒绝公网地址")
	}
}
