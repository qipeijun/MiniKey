package main

import (
	"crypto/subtle"
	"net"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// 只在 SSH 完成接收端身份验证和加密后传递申请。此用户名不能通过
// PublicKeyCallback，响应仅表示名单状态，永远不能建立会话或排队重启。
type invitation struct {
	token, pending string
	until          time.Time
}

func (r *receiver) pairingReply(user string, trusted map[string]bool) string {
	data, ok := strings.CutPrefix(user, bootUser(true)+"/pair/")
	if !ok {
		data, ok = strings.CutPrefix(user, bootUser(false)+"/pair/")
	}
	if !ok || (len(data) != 44 && len(data) != 88) || !validMarker(data[:44]) {
		return ""
	}
	key, err := pairedKey(data[:44])
	if err != nil {
		return ""
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.queued {
		return ""
	}
	if trusted[string(key.Marshal())] {
		return "MiniKey-Paired"
	}
	i := &r.invitation
	if len(data) == 88 && time.Now().Before(i.until) && subtle.ConstantTimeCompare([]byte(data[44:]), []byte(i.token)) == 1 && (i.pending == "" || i.pending == data[:44]) {
		i.pending = data[:44]
		return "MiniKey-Pending"
	}
	return "MiniKey-Unpaired"
}

// 空令牌关闭邀请。临时监听没有可信公钥，关闭邀请时一起释放。
func setInvitation(token string) bool {
	localReceiver.Lock()
	defer localReceiver.Unlock()
	r := localReceiver.current
	if r == nil || (token != "" && !validMarker(token)) {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.queued {
		return false
	}
	r.invitation = invitation{token: token, until: time.Now().Add(2 * time.Minute)}
	if token == "" && r.temporary {
		r.stopLocked()
		localReceiver.current = nil
	}
	return true
}

func pendingController() string {
	localReceiver.Lock()
	defer localReceiver.Unlock()
	r := localReceiver.current
	if r == nil {
		return ""
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.queued || !time.Now().Before(r.invitation.until) {
		return ""
	}
	return r.invitation.pending
}

func pairingAt(addr, peer, controller, token string, managed bool) int {
	key, err := pairedKey(peer)
	if err != nil || !validMarker(controller) || (token != "" && !validMarker(token)) {
		return 0
	}
	c, err := net.DialTimeout("tcp4", addr, 3*time.Second)
	if err != nil {
		return 0
	}
	defer c.Close()
	if c.SetDeadline(time.Now().Add(5*time.Second)) != nil {
		return 0
	}
	result := 0
	pinned := ssh.FixedHostKey(key)
	cfg := &ssh.ClientConfig{User: bootUser(managed) + "/pair/" + controller + token, HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(host string, remote net.Addr, k ssh.PublicKey) error {
			err := pinned(host, remote, k)
			if err != nil {
				result = 4
			}
			return err
		},
		BannerCallback: func(msg string) error {
			switch msg {
			case "MiniKey-Paired":
				result = 1
			case "MiniKey-Unpaired":
				result = 2
			case "MiniKey-Pending":
				result = 3
			}
			return verifiedStop
		}}
	conn, _, _, _ := ssh.NewClientConn(c, addr, cfg)
	if conn != nil {
		_ = conn.Close()
	}
	return result
}
