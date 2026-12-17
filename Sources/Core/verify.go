package main

import (
	"context"
	"errors"
	"net"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

// Separate from Outcome. Success only means the pinned host completed key exchange.
const (
	targetVerified = 10 + iota
	targetUnavailable
	targetMismatch
	targetInvalid
	targetIncompatible
	targetCancelled
)

var verifiedStop = errors.New("end of identity check")
var mismatchStop = errors.New("unexpected identity")

func checkKey(c net.Conn, pin string) int {
	defer c.Close()
	cfg := &ssh.ClientConfig{
		HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		// x/crypto verifies the key exchange signature before calling this.
		// Stop even on a match, before requesting user authentication.
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			if k.Type() != ssh.KeyAlgoED25519 || ssh.FingerprintSHA256(k) != pin {
				return mismatchStop
			}
			return verifiedStop
		},
	}
	conn, _, _, err := ssh.NewClientConn(c, c.RemoteAddr().String(), cfg)
	if conn != nil {
		_ = conn.Close()
	}
	switch {
	case errors.Is(err, verifiedStop):
		return targetVerified
	case errors.Is(err, mismatchStop):
		return targetMismatch
	default:
		var algo *ssh.AlgorithmNegotiationError
		if errors.As(err, &algo) {
			return targetIncompatible
		}
		return targetUnavailable
	}
}

func verifyTarget(ctx context.Context, host, pin string, index int) int {
	if !valid(host, "check", pin) {
		return targetInvalid
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addr := net.JoinHostPort(host, "22")
	c, err := dialerFor(index).DialContext(ctx, "tcp4", addr)
	if err != nil {
		return targetUnavailable
	}
	return checkWithContext(ctx, c, pin)
}

func checkWithContext(ctx context.Context, c net.Conn, pin string) int {
	stop := context.AfterFunc(ctx, func() { _ = c.Close() })
	defer stop()
	result := checkKey(c, pin)
	if errors.Is(ctx.Err(), context.Canceled) {
		return targetCancelled
	}
	if ctx.Err() != nil {
		return targetUnavailable
	}
	return result
}

// Create before dispatch so cancellation also covers a queued worker. The
// worker always consumes the handle, even if cancellation came first.
type probe struct {
	ctx    context.Context
	cancel context.CancelFunc
}

var probes = struct {
	sync.Mutex
	next int32
	live map[int32]probe
}{live: make(map[int32]probe)}

func newProbe() int32 {
	probes.Lock()
	defer probes.Unlock()
	probes.next++
	ctx, cancel := context.WithCancel(context.Background())
	probes.live[probes.next] = probe{ctx, cancel}
	return probes.next
}
func cancelProbe(id int32) {
	probes.Lock()
	defer probes.Unlock()
	if p, ok := probes.live[id]; ok {
		p.cancel()
	}
}
func runProbe(id int32, host, pin string, index int) int {
	probes.Lock()
	p, ok := probes.live[id]
	probes.Unlock()
	if !ok {
		return targetCancelled
	}
	defer func() {
		p.cancel()
		probes.Lock()
		delete(probes.live, id)
		probes.Unlock()
	}()
	if p.ctx.Err() != nil {
		return targetCancelled
	}
	return verifyTarget(p.ctx, host, pin, index)
}
