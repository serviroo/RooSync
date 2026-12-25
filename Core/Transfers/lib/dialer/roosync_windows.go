package dialer

import "golang.org/x/sys/windows"

func rooSetSendTimeout(fd uintptr) error {
	return windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_TCP, windows.TCP_MAXRT, int(rooDeadPeerTimeout.Seconds()))
}
