// Package main implements one user-initiated login to a pinned personal Mac.
// It never opens a session, forwards ports, or asks the server to run a command.
package main

import (
	"encoding/base64"
	"errors"
	"golang.org/x/crypto/ssh"
	"net"
	"net/netip"
	"regexp"
	"strings"
	"time"
)

const (
	Invalid     = 1
	Offline     = 2
	WrongKey    = 3
	Challenge   = 4
	Uncertain   = 5
	NormalLogin = 6
	Unlocked    = 7
	Rejected    = 8
)

var shortName = regexp.MustCompile("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}$")

func internalAddress(host string, mapped bool) bool {
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.Is4() {
		return false
	}
	return ip.IsPrivate() || (mapped && netip.MustParsePrefix("100.64.0.0/10").Contains(ip))
}
func valid(host, user, pin string) bool {
	if !internalAddress(host, true) || !shortName.MatchString(user) || !strings.HasPrefix(pin, "SHA256:") {
		return false
	}
	b, err := base64.RawStdEncoding.Strict().DecodeString(strings.TrimPrefix(pin, "SHA256:"))
	return err == nil && len(b) == 32 && len(pin) == 50
}

func unlock(host, user, pin, pw string) int {
	if !valid(host, user, pin) || pw == "" || len(pw) > 1024 {
		return Invalid
	}
	addr := net.JoinHostPort(host, "22")
	conn, err := net.DialTimeout("tcp4", addr, 7*time.Second)
	if err != nil {
		return Offline
	}
	return authenticate(conn, addr, user, pin, pw)
}

type attempt struct {
	verified, sent, wrong, unexpected, accepted, repeated bool
}

func (a *attempt) notice(s string) {
	if !a.sent {
		return
	}
	switch strings.Join(strings.Fields(s), " ") {
	case "System successfully unlocked.", "System successfully unlocked. You may now use SSH to authenticate normally.":
		a.accepted = true
	}
}
func (a *attempt) reply(name, instruction string, q []string, echo []bool, pw string) ([]string, error) {
	if len(q) == 0 {
		a.notice(instruction)
		a.notice(name)
		return []string{}, nil
	}
	if a.sent {
		a.repeated = true
		return nil, errors.New("no second attempt")
	}
	if !a.verified || len(q) != 1 || len(echo) != 1 || echo[0] || strings.TrimSpace(q[0]) != "Password:" {
		a.unexpected = true
		return nil, errors.New("unexpected challenge")
	}
	a.sent = true
	return []string{pw}, nil
}
func authenticate(c net.Conn, addr, user, pin, pw string) int {
	defer c.Close()
	if c.SetDeadline(time.Now().Add(14*time.Second)) != nil {
		return Offline
	}
	a := attempt{}
	cfg := &ssh.ClientConfig{
		User: user, HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			if k.Type() != ssh.KeyAlgoED25519 || ssh.FingerprintSHA256(k) != pin {
				a.wrong = true
				return errors.New("host identity mismatch")
			}
			a.verified = true
			return nil
		},
		BannerCallback: func(s string) error { a.notice(s); return nil },
		Auth: []ssh.AuthMethod{ssh.KeyboardInteractive(func(name, i string, q []string, e []bool) ([]string, error) {
			return a.reply(name, i, q, e, pw)
		})},
	}
	sc, _, _, err := ssh.NewClientConn(c, addr, cfg)
	if sc != nil {
		_ = sc.Close()
	}
	switch {
	case a.wrong:
		return WrongKey
	case a.repeated:
		return Rejected
	case a.unexpected:
		return Challenge
	case a.verified && a.sent && a.accepted:
		return Unlocked
	case err == nil && a.sent:
		return NormalLogin
	case a.sent && strings.Contains(err.Error(), "unable to authenticate, attempted methods"):
		return Rejected
	case a.sent:
		return Uncertain
	case a.verified:
		return Challenge
	default:
		return Offline
	}
}
