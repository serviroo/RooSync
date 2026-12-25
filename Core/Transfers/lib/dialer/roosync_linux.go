package dialer

import (
	"net"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const rooPollInterval = 5 * time.Second

func rooLimitUnansweredData(conn *net.TCPConn, raw syscall.RawConn) error {
	go func() {
		missed := 0
		for range time.Tick(rooPollInterval) {
			var info *unix.TCPInfo
			var err error
			if raw.Control(func(fd uintptr) {
				info, err = unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
			}) != nil || err != nil {
				return
			}
			missed = rooMissedPolls(missed, info)
			if time.Duration(missed)*rooPollInterval >= rooDeadPeerTimeout {
				conn.Close()
				return
			}
		}
	}()
	return nil
}

func rooMissedPolls(missed int, info *unix.TCPInfo) int {
	if (info.Retransmits > 0 || info.Probes > 0) && int64(info.Last_ack_recv) >= rooPollInterval.Milliseconds() {
		return missed + 1
	}
	return 0
}
