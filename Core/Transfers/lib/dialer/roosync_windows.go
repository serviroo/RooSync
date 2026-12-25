package dialer

import (
	"net"
	"syscall"

	"golang.org/x/sys/windows"
)

func rooLimitUnansweredData(_ *net.TCPConn, raw syscall.RawConn) error {
	var err error
	if controlErr := raw.Control(func(fd uintptr) {
		err = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_TCP, windows.TCP_MAXRT, int(rooDeadPeerTimeout.Seconds()))
	}); controlErr != nil {
		return controlErr
	}
	return err
}
