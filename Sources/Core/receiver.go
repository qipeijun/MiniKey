package main

// One accepted request per listener. The app owns the revocable trust list. It has no shell or forwarding
// channels, cannot execute commands and accepts only the paired public key.
// A successful acknowledgement means queued, never "the Mac rebooted".
import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"net"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

const receiverPort = "42462"
const restartAction = "request-graceful-restart-v6@minikey.local"

// Deliberately incompatible with ordinary arming. Both actions request the
// same graceful restart, but only the explicitly prepared receiver accepts this one.
const managedAction = "request-prepared-restart-v6@minikey.local"

func actionFor(managed bool) string {
	if managed {
		return managedAction
	}
	return restartAction
}

// 测试和重启使用不同的请求名。旧接收端不识别测试请求时会明确拒绝。
func testActionFor(managed bool) string {
	return "test-" + bootUser(managed) + "@minikey.local"
}

const principal = "minikey-controller"
const (
	receiverOffline  = 0
	receiverReady    = 1
	receiverWrong    = 2
	requestUncertain = 3
	requestDenied    = 4
)

func pairedKey(encoded string) (ssh.PublicKey, error) {
	key, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(key) != ed25519.PublicKeySize {
		return nil, errors.New("invalid pairing")
	}
	return ssh.NewPublicKey(ed25519.PublicKey(key))
}

type receiver struct {
	mu                      sync.Mutex
	listener                net.Listener
	cfg                     *ssh.ServerConfig
	queued, closed, managed bool
	expires                 time.Time
	marker                  string
	invitation              invitation
	temporary               bool
	testReceived            bool
}

// 允许来自本机回环、局域网或 Tailscale 私网的已配对设备请求重启，始终拒绝公网地址。
func allowsRestart(addr net.Addr, _ bool) bool {
	ip, ok := addr.(*net.TCPAddr)
	return ok && (ip.IP.IsLoopback() || internalAddress(ip.IP.String(), true))
}

func listenOnce(l net.Listener, signer ssh.Signer, peers []ssh.PublicKey, managed bool, marker string) *receiver {
	trusted := make(map[string]bool)
	for _, peer := range peers {
		trusted[string(peer.Marshal())] = true
	}
	cfg := &ssh.ServerConfig{MaxAuthTries: 2, PublicKeyAuthAlgorithms: []string{ssh.KeyAlgoED25519},
		PublicKeyCallback: func(c ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() != principal || !trusted[string(k.Marshal())] {
				return nil, errors.New("not paired")
			}
			return &ssh.Permissions{}, nil
		},
	}
	cfg.AddHostKey(signer)
	r := &receiver{managed: managed, listener: l, cfg: cfg, marker: marker}
	cfg.BannerCallback = func(conn ssh.ConnMetadata) string {
		if marker != "" && (conn.User() == bootUser(true) || conn.User() == bootUser(false)) {
			return "MiniKey-6 " + marker
		}
		return r.pairingReply(conn.User(), trusted)
	}
	go r.serve()
	return r
}
func (r *receiver) stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.stopLocked()
}

func (r *receiver) stopLocked() {
	r.closed = true
	r.queued = false
	_ = r.listener.Close()
}
func (r *receiver) serve() {
	slots := make(chan struct{}, 4)
	for {
		c, err := r.listener.Accept()
		if err != nil {
			return
		}
		select {
		case slots <- struct{}{}:
			go func() { defer func() { <-slots }(); r.handle(c) }()
		default:
			_ = c.Close()
		}
	}
}
func (r *receiver) handle(c net.Conn) {
	defer c.Close()
	if c.SetDeadline(time.Now().Add(8*time.Second)) != nil {
		return
	}
	conn, chans, requests, err := ssh.NewServerConn(c, r.cfg)
	if err != nil {
		return
	}
	defer conn.Close()
	select {
	case ch, ok := <-chans:
		if ok {
			_ = ch.Reject(ssh.Prohibited, "no channels")
		}
	case req, ok := <-requests:
		if !ok {
			return
		}
		r.mu.Lock()
		valid := !r.closed && !r.queued && req.WantReply &&
			len(r.marker) == 44 && string(req.Payload) == r.marker
		test := valid && (req.Type == testActionFor(true) || req.Type == testActionFor(false))
		restart := valid && (req.Type == restartAction || req.Type == managedAction) && allowsRestart(r.listener.Addr(), r.managed)
		if test {
			r.testReceived = true
		}
		if restart {
			r.queued = true
			r.expires = time.Now().Add(30 * time.Second)
			_ = r.listener.Close()
		}
		r.mu.Unlock()
		// 在已配对的加密测试连接中顺带提供本机局域网地址，方便同一 Wi-Fi 自动回退恢复。
		var reply []byte
		if test {
			reply = recoveryAddresses()
		}
		_ = req.Reply(test || restart, reply)
	}
}
func (r *receiver) state() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || (r.queued && !time.Now().Before(r.expires)) {
		return 0
	}
	if r.queued {
		return 2
	}
	return 1
}

var localReceiver struct {
	sync.Mutex
	current *receiver
}

func bootUser(managed bool) string {
	if managed {
		return "minikey-managed-v6"
	}
	return "minikey-gateway-v6"
}
func validMarker(marker string) bool {
	raw, err := base64.StdEncoding.Strict().DecodeString(marker)
	return err == nil && len(raw) == 32 && base64.StdEncoding.EncodeToString(raw) == marker
}
func controllerList(value string, server ssh.PublicKey) ([]ssh.PublicKey, error) {
	var peers []ssh.PublicKey
	seen := map[string]bool{}
	for _, s := range strings.Split(value, ",") {
		k, err := pairedKey(s)
		if err != nil || !validMarker(s) || len(peers) >= 8 || seen[s] || bytes.Equal(k.Marshal(), server.Marshal()) {
			return nil, errors.New("invalid controller list")
		}
		seen[s] = true
		peers = append(peers, k)
	}
	return peers, nil
}
func enableReceiver(host, controller string, seed []byte, managed bool, marker string) int {
	return startReceiver(host, controller, seed, managed, marker, false)
}
func startReceiver(host, controller string, seed []byte, managed bool, marker string, temporary bool) int {
	if !validMarker(marker) || !internalAddress(host, true) || len(seed) != ed25519.SeedSize {
		return 0
	}
	signer, err := ssh.NewSignerFromKey(ed25519.NewKeyFromSeed(seed))
	if err != nil {
		return 0
	}
	var peers []ssh.PublicKey
	if !temporary {
		peers, err = controllerList(controller, signer.PublicKey())
		if err != nil {
			return 0
		}
	}
	localReceiver.Lock()
	defer localReceiver.Unlock()
	if localReceiver.current != nil {
		return 0
	}
	l, err := net.Listen("tcp4", net.JoinHostPort(host, receiverPort))
	if err != nil {
		return 0
	}
	localReceiver.current = listenOnce(l, signer, peers, managed, marker)
	localReceiver.current.temporary = temporary
	return 1
}

// 更新前在接收请求的同一把锁下检查并关闭监听，避免丢掉刚确认的重启请求。
func stopForUpdate() bool {
	localReceiver.Lock()
	defer localReceiver.Unlock()
	r := localReceiver.current
	if r == nil {
		return true
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.queued && time.Now().Before(r.expires) {
		return false
	}
	r.stopLocked()
	localReceiver.current = nil
	return true
}

// 测试回执单独读取，不能触发原有的倒计时状态。
func takeConnectionTest() bool {
	localReceiver.Lock()
	defer localReceiver.Unlock()
	r := localReceiver.current
	if r == nil {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	received := r.testReceived
	r.testReceived = false
	return received
}

func receiverState(stop bool) int {
	localReceiver.Lock()
	defer localReceiver.Unlock()
	if localReceiver.current == nil {
		return 0
	}
	if stop {
		localReceiver.current.stop()
		localReceiver.current = nil
		return 0
	}
	return localReceiver.current.state()
}

func contactReceiver(host, server string, seed []byte, managed bool, marker string) int {
	if !internalAddress(host, true) {
		return receiverOffline
	}
	return contactAddress(net.JoinHostPort(host, receiverPort), server, seed, managed, marker)
}
func contactAddress(addr, server string, seed []byte, managed bool, marker string) int {
	return sendToReceiver(addr, server, seed, actionFor(managed), marker)
}

func sendToReceiver(addr, server string, seed []byte, action, marker string) int {
	return requestReply(addr, server, seed, action, marker, nil)
}

func requestReply(addr, server string, seed []byte, action, marker string, reply []byte) int {
	key, err := pairedKey(server)
	if err != nil {
		return receiverWrong
	}
	cfg := &ssh.ClientConfig{User: principal, HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			if !bytes.Equal(key.Marshal(), k.Marshal()) {
				return mismatchStop
			}
			if seed == nil {
				return verifiedStop
			}
			return nil
		},
	}
	if seed != nil {
		if len(seed) != ed25519.SeedSize || !validMarker(marker) {
			return requestDenied
		}
		signer, err := ssh.NewSignerFromKey(ed25519.NewKeyFromSeed(seed))
		if err != nil {
			return requestDenied
		}
		cfg.Auth = []ssh.AuthMethod{ssh.PublicKeys(signer)}
	}
	c, err := net.DialTimeout("tcp4", addr, 3*time.Second)
	if err != nil {
		return receiverOffline
	}
	defer c.Close()
	if c.SetDeadline(time.Now().Add(5*time.Second)) != nil {
		return receiverOffline
	}
	conn, _, _, err := ssh.NewClientConn(c, addr, cfg)
	if errors.Is(err, mismatchStop) {
		return receiverWrong
	}
	if errors.Is(err, verifiedStop) {
		return receiverReady
	}
	if err != nil {
		return requestDenied
	}
	defer conn.Close()
	if seed == nil {
		return requestDenied
	}
	ok, data, err := conn.SendRequest(action, true, []byte(marker))
	if err != nil {
		return requestUncertain
	}
	if !ok {
		return requestDenied
	}
	if len(data) > 0 && len(data) < len(reply) && (action == testActionFor(true) || action == testActionFor(false)) {
		copy(reply, data)
	}
	return receiverReady
}

// 最多返回 8 个物理网卡私网 IPv4。排除隧道、虚拟网桥和回环。
func recoveryAddresses() []byte {
	interfaces, _ := net.Interfaces()
	var ips []string
	for _, iface := range interfaces {
		if !strings.HasPrefix(iface.Name, "en") || iface.Flags&net.FlagUp == 0 ||
			iface.Flags&(net.FlagPointToPoint|net.FlagLoopback) != 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			ip, _, err := net.ParseCIDR(addr.String())
			if err == nil && internalAddress(ip.String(), false) && len(ips) < 8 {
				ips = append(ips, ip.String())
			}
		}
	}
	return []byte(strings.Join(ips, ","))
}

// Look only at local, active interfaces. A VPN address is not evidence that
// the tunnel will be available at the login window.
func hasLocalIPv4(host string) bool {
	if !internalAddress(host, true) {
		return false
	}
	interfaces, err := net.Interfaces()
	if err != nil {
		return false
	}
	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			if ip, _, err := net.ParseCIDR(addr.String()); err == nil && ip.String() == host {
				return true
			}
		}
	}
	return false
}

// Public, per-receiver boot digest. Read only after a successful server
// signature check. No client key, remote channel, session or action is used.
func bootMarkerAt(addr, peer string, managed bool) []byte {
	key, err := pairedKey(peer)
	if err != nil {
		return nil
	}
	c, err := net.DialTimeout("tcp4", addr, 3*time.Second)
	if err != nil {
		return nil
	}
	defer c.Close()
	if c.SetDeadline(time.Now().Add(5*time.Second)) != nil {
		return nil
	}
	var result []byte
	cfg := &ssh.ClientConfig{User: bootUser(managed), HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: ssh.FixedHostKey(key),
		BannerCallback: func(msg string) error {
			const prefix = "MiniKey-6 "
			if len(msg) == len(prefix)+44 && msg[:len(prefix)] == prefix {
				if raw, err := base64.StdEncoding.Strict().DecodeString(msg[len(prefix):]); err == nil && len(raw) == 32 {
					result = raw
				}
			}
			return verifiedStop
		}}
	conn, _, _, _ := ssh.NewClientConn(c, addr, cfg)
	if conn != nil {
		_ = conn.Close()
	}
	return result
}
func bootMarker(host, peer string, managed bool) []byte {
	if !internalAddress(host, true) {
		return nil
	}
	return bootMarkerAt(net.JoinHostPort(host, receiverPort), peer, managed)
}
