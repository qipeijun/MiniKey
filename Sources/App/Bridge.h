#pragma once
int MKValid(const char *host, const char *user, const char *pin);
// wifiIndex 为 0 时使用原配对线路，正值时绑定该 Wi-Fi 接口，解锁须验证锁盘提示。
int MKUnlock(const char *host, const char *user, const char *pin, const char *password, int wifiIndex);
int MKAddress(const char *host, int mapped);
int MKScreenReady(const char *host, int wifiIndex);
int MKNewCheck(void);
void MKCancelCheck(int id);
int MKCheck(int id, const char *host, const char *pin, int wifiIndex);
int MKReceiverStart(int managed, const char *marker, const char *host,const char *controller, const unsigned char *seed,int n);
int MKReceiverState(int stop);
// 1 表示已停止接收，0 表示已有待处理的重启请求，必须中止更新。
int MKStopForUpdate(void);
int MKReceiverCheck(const char *host,const char *peer);
int MKRequestRestart(int managed, const char *marker, const char *host,const char *peer,const unsigned char *seed,int n);
// 验证配对身份和本次启动标识，仅回执，不进入重启队列。
// out 为 128 字节缓冲区，旧接收端返回空串。
int MKTestConnection(int managed, const char *marker, const char *host, const char *peer, const unsigned char *seed, int n, unsigned char *out, int capacity);
int MKTakeConnectionTest(void);
int MKBootStage(const char *host, const char *user, const char *pin, int wifiIndex);
int MKLocalInterface(const char *host);
int MKReceiverMarker(int managed, const char *host, const char *peer, unsigned char *out, int n);
int MKStartPairing(int managed, const char *marker, const char *host, const unsigned char *seed, int n);
int MKSetInvitation(const char *token);
int MKPendingController(unsigned char *out, int n);
int MKPairingStatus(int managed, const char *host, const char *peer, const char *controller, const char *token);
// 0 本机 SSH 未响应，1 已写入 50 字节指纹，2 本机公钥不可用。
int MKLocalHostFingerprint(unsigned char *out, int n);
