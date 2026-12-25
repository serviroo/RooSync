package dialer

import "golang.org/x/sys/unix"

func rooSetSendTimeout(fd uintptr) error {
	return unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_USER_TIMEOUT, int(rooDeadPeerTimeout.Milliseconds()))
}
