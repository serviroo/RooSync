package dialer

import (
	"net"
	"syscall"

	"golang.org/x/sys/unix"
)

func rooLimitUnansweredData(_ *net.TCPConn, raw syscall.RawConn) error {
	var err error
	if controlErr := raw.Control(func(fd uintptr) {
		err = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_RXT_CONNDROPTIME, int(rooDeadPeerTimeout.Seconds()))
	}); controlErr != nil {
		return controlErr
	}
	return err
}
