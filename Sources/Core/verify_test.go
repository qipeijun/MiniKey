package main

import (
	"context"
	"golang.org/x/crypto/ssh"
	"net"
	"testing"
	"time"
)

func TestNoUserAuthDuringCheck(t *testing.T) {
	for _, match := range []bool{true, false} {
		key := signer(t)
		pin := ssh.FingerprintSHA256(key.PublicKey())
		want := targetVerified
		if !match {
			pin = ssh.FingerprintSHA256(signer(t).PublicKey())
			want = targetMismatch
		}
		l, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close()
		done := make(chan int, 1)
		go func() {
			c, err := l.Accept()
			if err != nil {
				done <- -1
				return
			}
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(2 * time.Second))
			calls := 0
			cfg := &ssh.ServerConfig{NoClientAuth: true, AuthLogCallback: func(ssh.ConnMetadata, string, error) { calls++ }}
			cfg.AddHostKey(key)
			s, _, _, _ := ssh.NewServerConn(c, cfg)
			if s != nil {
				s.Close()
			}
			done <- calls
		}()
		c, e := net.Dial("tcp4", l.Addr().String())
		if e != nil {
			t.Fatal(e)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		got := checkWithContext(ctx, c, pin)
		cancel()
		if calls := <-done; got != want || calls != 0 {
			t.Fatalf("got %d expected %d, auth attempts %d", got, want, calls)
		}
	}
}
func TestStopCheck(t *testing.T) {
	id := newProbe()
	cancelProbe(id)
	if runProbe(id, "", "", 0) != targetCancelled || runProbe(id, "", "", 0) != targetCancelled {
		t.Fatal("cancel")
	}
	if runProbe(newProbe(), "8.8.8.8", "invalid", 0) != targetInvalid {
		t.Fatal("guard")
	}
	for _, timeout := range []bool{true, false} {
		c, b := net.Pipe()
		defer b.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
		want := targetUnavailable
		if !timeout {
			want = targetCancelled
			time.AfterFunc(5*time.Millisecond, cancel)
		}
		got := checkWithContext(ctx, c, "")
		cancel()
		if got != want {
			t.Fatalf("got %d want %d", got, want)
		}
	}
}
