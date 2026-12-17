package main

import (
	"context"
	"errors"
	"golang.org/x/crypto/ssh"
	"net"
	"strings"
	"time"
)

// Only a complete FileVault notice is positive evidence. As in fv-ssh-unlock
// v0.3.0, a password prompt by itself is deliberately indeterminate.
const lockedNotice = "this system is locked. to unlock it, use a local account name and password. once successfully unlocked, you will be able to connect normally."
const (
	stageUnknown = 20 + iota
	stageLocked
	stageSystem
	stageChanged
	stageDown
)

func fileVaultNotice(s string) bool {
	return len(s) <= 16384 && strings.Contains(strings.ToLower(strings.Join(strings.Fields(s), " ")), lockedNotice)
}

func inspectStage(c net.Conn, user, pin string) int {
	defer c.Close()
	if c.SetDeadline(time.Now().Add(5*time.Second)) != nil {
		return stageDown
	}
	var verified, changed, locked bool
	stop := errors.New("status complete")
	notice := func(s string) error {
		if len(s) > 16384 {
			return stop
		}
		if fileVaultNotice(s) {
			locked = true
			return stop
		}
		return nil
	}
	config := &ssh.ClientConfig{
		User: user, HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			if k.Type() != ssh.KeyAlgoED25519 || ssh.FingerprintSHA256(k) != pin {
				changed = true
				return mismatchStop
			}
			verified = true
			return nil
		},
		BannerCallback: notice,
		Auth: []ssh.AuthMethod{ssh.KeyboardInteractive(func(name, instruction string, _ []string, _ []bool) ([]string, error) {
			_ = notice(instruction)
			_ = notice(name)
			return nil, stop
		})},
	}
	sc, _, _, _ := ssh.NewClientConn(c, c.RemoteAddr().String(), config)
	if sc != nil {
		_ = sc.Close()
	}
	switch {
	case changed:
		return stageChanged
	case !verified:
		return stageDown
	case locked:
		return stageLocked
	default:
		return stageUnknown
	}
}
func bootStage(host, user, pin string, index int) int {
	if !valid(host, user, pin) {
		return stageDown
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := dialerFor(index).DialContext(ctx, "tcp4", net.JoinHostPort(host, "22"))
	if err != nil {
		return stageDown
	}
	stop := context.AfterFunc(ctx, func() { _ = c.Close() })
	defer stop()
	return inspectStage(c, user, pin)
}
