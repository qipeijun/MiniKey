package main

import (
	"os"
	"testing"

	"golang.org/x/crypto/ssh"
)

func TestLocalHostFingerprint(t *testing.T) {
	_, _, signer := fixtureKey(t)
	pub := ssh.MarshalAuthorizedKey(signer.PublicKey())
	pin := ssh.FingerprintSHA256(signer.PublicKey())
	for _, tc := range []struct {
		name           string
		initial, after []byte
		err            error
		ready          bool
		want           string
		status, wakes  int
	}{
		{"首次连接生成公钥", nil, pub, os.ErrNotExist, true, pin, 1, 1},
		{"已有公钥", pub, nil, nil, false, pin, 1, 0},
		{"远程登录无响应", nil, nil, os.ErrNotExist, false, "", 0, 1},
		{"服务已响应但缺少公钥", nil, nil, os.ErrNotExist, true, "", 2, 1},
		{"公钥不可读", nil, nil, os.ErrPermission, true, "", 2, 0},
		{"公钥损坏", []byte("ssh-ed25519 AAAA"), nil, nil, true, "", 2, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			wakes := 0
			read := func() ([]byte, error) {
				if wakes == 0 {
					return tc.initial, tc.err
				}
				if tc.after == nil {
					return nil, os.ErrNotExist
				}
				return tc.after, nil
			}
			got, status := localHostFingerprint(read, func() bool { wakes++; return tc.ready })
			if got != tc.want || status != tc.status || wakes != tc.wakes {
				t.Fatalf("指纹匹配=%t 状态=%d 本机连接次数=%d", got == tc.want, status, wakes)
			}
		})
	}
}
