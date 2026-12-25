package dialer

import (
	"log/slog"
	"net"
	"time"

	"github.com/syncthing/syncthing/internal/slogutil"
)

const rooDeadPeerTimeout = 30 * time.Second

func rooDropDeadPeer(conn *net.TCPConn) {
	if err := conn.SetKeepAliveConfig(net.KeepAliveConfig{Enable: true, Idle: 15 * time.Second, Interval: 5 * time.Second, Count: 3}); err != nil {
		slog.Debug("Failed to set keepalive", slogutil.Error(err))
	}
	raw, err := conn.SyscallConn()
	if err == nil {
		controlErr := raw.Control(func(fd uintptr) { err = rooSetSendTimeout(fd) })
		if controlErr != nil {
			err = controlErr
		}
	}
	if err != nil {
		slog.Debug("Failed to set send timeout", slogutil.Error(err))
	}
}
