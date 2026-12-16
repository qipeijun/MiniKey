package main

import (
	"strings"
	"testing"
)

func TestRoutes(t *testing.T) {
	for _, v := range []struct {
		h           string
		lan, mapped bool
	}{
		{"192.168.10.9", true, true}, {"10.1.0.1", true, true}, {"172.16.1.1", true, true},
		{"100.66.1.9", false, true}, {"100.63.255.255", false, false}, {"100.128.0.1", false, false},
		{"127.0.0.1", false, false}, {"192.168.1.3:80", false, false}, {"8.8.8.8", false, false},
		{"100.64.0.1", false, true}, {"100.127.255.254", false, true}, {"::1", false, false},
	} {
		if internalAddress(v.h, false) != v.lan || internalAddress(v.h, true) != v.mapped {
			t.Error(v.h)
		}
	}
}
func TestScreenGreeting(t *testing.T) {
	for _, s := range []string{"RFB 003.889\n", "RFB 003.008\n"} {
		if !greeting(strings.NewReader(s)) {
			t.Errorf("missing %q", s)
		}
	}
	for _, s := range []string{"", "RFB 003.", "SSH-2.0-OpenSSH", "RFB 003x889\n", "HTTP/1.1 200 OK"} {
		if greeting(strings.NewReader(s)) {
			t.Errorf("unexpected %q", s)
		}
	}
}
