package dialer

import (
	"testing"

	"golang.org/x/sys/unix"
)

func TestRooPeerGone(t *testing.T) {
	for name, c := range map[string]struct {
		info unix.TCPInfo
		want bool
	}{
		"no answer to resent data":   {unix.TCPInfo{Unacked: 3, Retransmits: 7, Last_ack_recv: 30001}, true},
		"short outage":               {unix.TCPInfo{Unacked: 3, Retransmits: 6, Last_ack_recv: 29000}, false},
		"busy peer with full buffer": {unix.TCPInfo{Probes: 8, Last_ack_recv: 50000}, false},
		"idle":                       {unix.TCPInfo{Last_ack_recv: 60000}, false},
	} {
		if got := rooPeerGone(&c.info); got != c.want {
			t.Errorf("%s: gone = %v, want %v", name, got, c.want)
		}
	}
}
