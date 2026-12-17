package main

import "C"
import (
	"net"
	"os"
	"unsafe"
)

//export MKValid
func MKValid(host, user, pin *C.char) C.int {
	if valid(C.GoString(host), C.GoString(user), C.GoString(pin)) {
		return 1
	}
	return 0
}

//export MKUnlock
func MKUnlock(host, user, pin, password *C.char, index C.int) C.int {
	return C.int(unlock(C.GoString(host), C.GoString(user), C.GoString(pin), C.GoString(password), int(index)))
}

//export MKAddress
func MKAddress(host *C.char, mapped C.int) C.int {
	if internalAddress(C.GoString(host), mapped == 1) {
		return 1
	}
	return 0
}

//export MKScreenReady
func MKScreenReady(host *C.char, index C.int) C.int {
	if screenReady(C.GoString(host), int(index)) {
		return 1
	}
	return 0
}
func main() {}

//export MKNewCheck
func MKNewCheck() C.int { return C.int(newProbe()) }

//export MKCancelCheck
func MKCancelCheck(id C.int) { cancelProbe(int32(id)) }

//export MKCheck
func MKCheck(id C.int, host, pin *C.char, index C.int) C.int {
	return C.int(runProbe(int32(id), C.GoString(host), C.GoString(pin), int(index)))
}

//export MKReceiverStart
func MKReceiverStart(managed C.int, marker, host, controller *C.char, seed *C.uchar, n C.int) C.int {
	if seed == nil || n != 32 {
		return 0
	}
	b := C.GoBytes(unsafe.Pointer(seed), n)
	defer clear(b)
	return C.int(enableReceiver(C.GoString(host), C.GoString(controller), b, managed == 1, C.GoString(marker)))
}

//export MKStopForUpdate
func MKStopForUpdate() C.int {
	if stopForUpdate() {
		return 1
	}
	return 0
}

//export MKReceiverState
func MKReceiverState(stop C.int) C.int { return C.int(receiverState(stop != 0)) }

//export MKReceiverCheck
func MKReceiverCheck(host, peer *C.char) C.int {
	return C.int(contactReceiver(C.GoString(host), C.GoString(peer), nil, false, ""))
}

//export MKRequestRestart
func MKRequestRestart(managed C.int, marker, host, peer *C.char, seed *C.uchar, n C.int) C.int {
	if seed == nil || n != 32 {
		return requestDenied
	}
	b := C.GoBytes(unsafe.Pointer(seed), n)
	defer clear(b)
	return C.int(contactReceiver(C.GoString(host), C.GoString(peer), b, managed == 1, C.GoString(marker)))
}

//export MKTestConnection
func MKTestConnection(managed C.int, marker, host, peer *C.char, seed *C.uchar, n C.int, out *C.uchar, capacity C.int) C.int {
	ip := C.GoString(host)
	if seed == nil || n != 32 || !internalAddress(ip, true) {
		return requestDenied
	}
	b := C.GoBytes(unsafe.Pointer(seed), n)
	defer clear(b)
	if out == nil || capacity != 128 {
		return requestDenied
	}
	reply := unsafe.Slice((*byte)(unsafe.Pointer(out)), 128)
	clear(reply)
	return C.int(requestReply(net.JoinHostPort(ip, receiverPort), C.GoString(peer), b, testActionFor(managed == 1), C.GoString(marker), reply))
}

//export MKTakeConnectionTest
func MKTakeConnectionTest() C.int {
	if takeConnectionTest() {
		return 1
	}
	return 0
}

//export MKBootStage
func MKBootStage(host, user, pin *C.char, index C.int) C.int {
	return C.int(bootStage(C.GoString(host), C.GoString(user), C.GoString(pin), int(index)))
}

//export MKLocalInterface
func MKLocalInterface(host *C.char) C.int {
	if hasLocalIPv4(C.GoString(host)) {
		return 1
	}
	return 0
}

//export MKReceiverMarker
func MKReceiverMarker(managed C.int, host, peer *C.char, out *C.uchar, n C.int) C.int {
	if out == nil || n != 32 {
		return 0
	}
	value := bootMarker(C.GoString(host), C.GoString(peer), managed == 1)
	if len(value) != 32 {
		return 0
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(out)), 32), value)
	return 1
}

//export MKStartPairing
func MKStartPairing(managed C.int, marker, host *C.char, seed *C.uchar, n C.int) C.int {
	if seed == nil || n != 32 {
		return 0
	}
	b := C.GoBytes(unsafe.Pointer(seed), n)
	defer clear(b)
	return C.int(startReceiver(C.GoString(host), "", b, managed == 1, C.GoString(marker), true))
}

//export MKSetInvitation
func MKSetInvitation(token *C.char) C.int {
	if setInvitation(C.GoString(token)) {
		return 1
	}
	return 0
}

//export MKPendingController
func MKPendingController(out *C.uchar, n C.int) C.int {
	key := pendingController()
	if out == nil || n != 44 || len(key) != 44 {
		return 0
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(out)), 44), key)
	return 1
}

//export MKPairingStatus
func MKPairingStatus(managed C.int, host, peer, controller, token *C.char) C.int {
	ip := C.GoString(host)
	if !internalAddress(ip, true) {
		return 0
	}
	return C.int(pairingAt(net.JoinHostPort(ip, receiverPort), C.GoString(peer), C.GoString(controller), C.GoString(token), managed == 1))
}

//export MKLocalHostFingerprint
func MKLocalHostFingerprint(out *C.uchar, n C.int) C.int {
	if out == nil || n != 50 {
		return 2
	}
	pin, status := localHostFingerprint(func() ([]byte, error) {
		return os.ReadFile("/etc/ssh/ssh_host_ed25519_key.pub")
	}, wakeLocalSSH)
	if status == 1 {
		copy(unsafe.Slice((*byte)(unsafe.Pointer(out)), 50), pin)
	}
	return C.int(status)
}
