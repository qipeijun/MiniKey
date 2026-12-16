package main

import (
	"golang.org/x/crypto/ssh"
	"net"
	"testing"
	"time"
)

func TestReadOnlyStage(t *testing.T) {
	for _, tc := range []struct {
		msg  string
		want int
	}{
		{lockedNotice, stageLocked}, {"System is locked.", stageUnknown}, {"Password:", stageUnknown}, {lockedNotice, stageChanged},
	} {
		key := signer(t)
		pin := ssh.FingerprintSHA256(key.PublicKey())
		if tc.want == stageChanged {
			pin = ssh.FingerprintSHA256(signer(t).PublicKey())
		}
		l, e := net.Listen("tcp4", "127.0.0.1:0")
		if e != nil {
			t.Fatal(e)
		}
		defer l.Close()
		done := make(chan bool, 1)
		go func() {
			c, e := l.Accept()
			if e != nil {
				done <- true
				return
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(2 * time.Second))
			sent := false
			cfg := &ssh.ServerConfig{KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, ask ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
				r, e := ask("", tc.msg, []string{"Password:"}, []bool{false})
				sent = len(r) > 0
				return nil, e
			}}
			cfg.AddHostKey(key)
			conn, _, _, _ := ssh.NewServerConn(c, cfg)
			if conn != nil {
				conn.Close()
			}
			done <- sent
		}()
		conn, e := net.Dial("tcp4", l.Addr().String())
		if e != nil {
			t.Fatal(e)
		}
		got := inspectStage(conn, "fixture", pin)
		if sent := <-done; sent || got != tc.want {
			t.Fatalf("sent=%v stage=%d want=%d", sent, got, tc.want)
		}
	}
}
