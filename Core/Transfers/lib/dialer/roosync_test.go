//go:build linux || darwin

package dialer

import (
	"net"
	"runtime"
	"testing"

	"golang.org/x/sys/unix"
)

func TestRooDeadPeerOptions(t *testing.T) {
	type option struct {
		name    string
		id, val int
	}
	want := map[string][]option{
		"linux":  {{"TCP_KEEPIDLE", 4, 15}, {"TCP_KEEPINTVL", 5, 5}, {"TCP_KEEPCNT", 6, 3}, {"TCP_USER_TIMEOUT", 18, 30000}},
		"darwin": {{"TCP_KEEPALIVE", 0x10, 15}, {"TCP_KEEPINTVL", 0x101, 5}, {"TCP_KEEPCNT", 0x102, 3}, {"TCP_RXT_CONNDROPTIME", 0x80, 30}},
	}[runtime.GOOS]

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dialed, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer dialed.Close()
	accepted, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer accepted.Close()

	for side, conn := range map[string]net.Conn{"dialed": dialed, "accepted": accepted} {
		if err := SetTCPOptions(conn); err != nil {
			t.Fatal(side, err)
		}
		raw, err := conn.(*net.TCPConn).SyscallConn()
		if err != nil {
			t.Fatal(err)
		}
		if err := raw.Control(func(fd uintptr) {
			on, err := unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_KEEPALIVE)
			if err != nil || on == 0 {
				t.Errorf("%s SO_KEEPALIVE = %d, %v", side, on, err)
			}
			for _, o := range want {
				got, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_TCP, o.id)
				if err != nil || got != o.val {
					t.Errorf("%s %s = %d, %v, want %d", side, o.name, got, err, o.val)
				}
				t.Logf("%s %s = %d", side, o.name, got)
			}
		}); err != nil {
			t.Fatal(err)
		}
	}
}
