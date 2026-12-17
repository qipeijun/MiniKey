package main

import (
	"errors"
	"io"
	"net"
	"os"
	"time"

	"golang.org/x/crypto/ssh"
)

// 首次开启远程登录后，macOS 可能在第一次连接时才生成主机密钥。
// 只读本机回环服务的协议前缀，不登录，指纹始终来自本机公钥文件。
func wakeLocalSSH() bool {
	c, err := net.DialTimeout("tcp4", "127.0.0.1:22", time.Second)
	if err != nil {
		return false
	}
	defer c.Close()
	if c.SetReadDeadline(time.Now().Add(4*time.Second)) != nil {
		return false
	}
	var prefix [8]byte
	_, err = io.ReadFull(c, prefix[:])
	return err == nil && string(prefix[:]) == "SSH-2.0-"
}

func localHostFingerprint(read func() ([]byte, error), wake func() bool) (string, int) {
	data, err := read()
	if errors.Is(err, os.ErrNotExist) {
		ready := wake()
		data, err = read()
		if !ready && errors.Is(err, os.ErrNotExist) {
			return "", 0
		}
	}
	if err != nil {
		return "", 2
	}
	key, _, _, _, err := ssh.ParseAuthorizedKey(data)
	if err != nil || key.Type() != ssh.KeyAlgoED25519 {
		return "", 2
	}
	return ssh.FingerprintSHA256(key), 1
}
