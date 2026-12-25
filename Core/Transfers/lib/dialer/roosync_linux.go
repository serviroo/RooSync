package dialer

import (
	"net"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

func rooLimitUnansweredData(conn *net.TCPConn, raw syscall.RawConn) error {
	go func() {
		for range time.Tick(5 * time.Second) {
			var info *unix.TCPInfo
			var err error
			if raw.Control(func(fd uintptr) {
				info, err = unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
			}) != nil || err != nil {
				return
			}
			if rooPeerGone(info) {
				conn.Close()
				return
			}
		}
	}()
	return nil
}

func rooPeerGone(info *unix.TCPInfo) bool {
	return info.Retransmits > 0 && int64(info.Last_ack_recv) > rooDeadPeerTimeout.Milliseconds()
}
