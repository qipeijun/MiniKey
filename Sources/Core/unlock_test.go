package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"golang.org/x/crypto/ssh"
	"net"
	"testing"
	"time"
)

func signer(t *testing.T) ssh.Signer {
	t.Helper()
	_, key, e := ed25519.GenerateKey(rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	s, e := ssh.NewSignerFromKey(key)
	if e != nil {
		t.Fatal(e)
	}
	return s
}
func TestProfile(t *testing.T) {
	p := ssh.FingerprintSHA256(signer(t).PublicKey())
	if !valid("192.168.5.17", "mini_1", p) {
		t.Fatal("expected valid profile")
	}
	for _, h := range []string{"", "-o", "127.0.0.1", "8.8.8.8", "224.0.0.1", "hello.local", "100.128.0.1", "::1", "192.168.0.300", "192.168.0.2:22"} {
		if valid(h, "mini", p) {
			t.Error(h)
		}
	}
	if valid("10.2.3.4", "a b", p) || valid("10.2.3.4", "a", "SHA256:abcd") {
		t.Error("bad fields")
	}
}
func TestNeverInferSuccess(t *testing.T) {
	a := attempt{}
	a.notice("System successfully unlocked.")
	if a.accepted {
		t.Fatal("early message")
	}
	a.sent = true
	a.notice("Not System successfully unlocked.")
	if a.accepted {
		t.Fatal("partial match")
	}
}
func TestLocalProtocol(t *testing.T) {
	for _, tc := range []struct {
		name            string
		result, replies int
	}{
		{"success", Unlocked, 1}, {"refused", Rejected, 1}, {"disconnect", Uncertain, 1},
		{"login", NormalLogin, 1}, {"echo", Challenge, 0}, {"different", Challenge, 0},
		{"mismatch", WrongKey, 0}, {"repeat", Rejected, 1},
		{"wifi-normal", Challenge, 0}, {"wifi-locked", Unlocked, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := signer(t)
			pin := ssh.FingerprintSHA256(s.PublicKey())
			if tc.name == "mismatch" {
				pin = ssh.FingerprintSHA256(signer(t).PublicKey())
			}
			l, e := net.Listen("tcp4", "127.0.0.1:0")
			if e != nil {
				t.Fatal(e)
			}
			defer l.Close()
			done := make(chan int, 1)
			go func() {
				count := 0
				defer func() { done <- count }()
				c, e := l.Accept()
				if e != nil {
					return
				}
				defer c.Close()
				c.SetDeadline(time.Now().Add(4 * time.Second))
				cfg := &ssh.ServerConfig{MaxAuthTries: 4, KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, ask ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
					q := "Password: "
					if tc.name == "different" {
						q = "Other:"
					}
					instruction := ""
					if tc.name == "wifi-locked" {
						instruction = lockedNotice
					}
					r, e := ask("", instruction, []string{q}, []bool{tc.name == "echo"})
					if e != nil {
						return nil, e
					}
					if len(r) == 1 && r[0] == "demo-only" {
						count++
					}
					switch tc.name {
					case "success", "wifi-locked":
						_, _ = ask("", "System successfully unlocked.\nYou may now use SSH to authenticate normally.", nil, nil)
						c.Close()
					case "disconnect":
						c.Close()
					case "repeat":
						if r2, _ := ask("", "", []string{q}, []bool{false}); len(r2) > 0 {
							count++
						}
					case "login":
						return nil, nil
					}
					return nil, errors.New("declined")
				}}
				cfg.AddHostKey(s)
				server, _, _, _ := ssh.NewServerConn(c, cfg)
				if server != nil {
					server.Close()
				}
			}()
			c, e := net.DialTimeout("tcp4", l.Addr().String(), time.Second)
			if e != nil {
				t.Fatal(e)
			}
			got := authenticate(c, l.Addr().String(), "mini", pin, "demo-only", tc.name == "wifi-locked" || tc.name == "wifi-normal")
			if got != tc.result {
				t.Errorf("result %d wanted %d", got, tc.result)
			}
			if n := <-done; n != tc.replies {
				t.Errorf("got %d replies, expected %d", n, tc.replies)
			}
		})
	}
}

func TestExactMessageAndNoSecondReply(t *testing.T) {
	a := attempt{verified: true}
	if _, e := a.reply("", "", []string{"Password for mini:"}, []bool{false}, "demo-only"); e != nil {
		t.Fatal(e)
	}
	a.notice("\r\nSystem successfully unlocked. Booting macOS...\r\n")
	if !a.accepted {
		t.Error("expected explicit confirmation")
	}
	if r, e := a.reply("", "", []string{"Password:"}, []bool{false}, "demo-only"); e == nil || len(r) > 0 {
		t.Fatal("second response")
	}
}
