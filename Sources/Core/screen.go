package main

import (
	"io"
	"net"
	"regexp"
	"time"
)

// Only the configured Mac's screen sharing service. Read its greeting and close.
// No login, requests, or password reuse.
func screenReady(host string, index int) bool {
	if !internalAddress(host, true) {
		return false
	}
	d := dialerFor(index)
	d.Timeout = 2400 * time.Millisecond
	c, err := d.Dial("tcp4", net.JoinHostPort(host, "5900"))
	if err != nil {
		return false
	}
	defer c.Close()
	if c.SetReadDeadline(time.Now().Add(1600*time.Millisecond)) != nil {
		return false
	}
	return greeting(c)
}

var rfb = regexp.MustCompile("^RFB [0-9]{3}\\.[0-9]{3}\\n$")

func greeting(r io.Reader) bool {
	b := make([]byte, 12)
	_, err := io.ReadFull(r, b)
	return err == nil && rfb.Match(b)
}
