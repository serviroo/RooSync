package dialer

import (
	"testing"

	"golang.org/x/sys/unix"
)

func TestRooMissedPolls(t *testing.T) {
	for name, c := range map[string]struct {
		info unix.TCPInfo
		want int
	}{
		"no answer to resent data":  {unix.TCPInfo{Retransmits: 7, Last_ack_recv: 30001}, 4},
		"no answer to probes":       {unix.TCPInfo{Probes: 3, Last_ack_recv: 5000}, 4},
		"answered since last check": {unix.TCPInfo{Retransmits: 2, Last_ack_recv: 4999}, 0},
		"idle":                      {unix.TCPInfo{Last_ack_recv: 60000}, 0},
	} {
		if got := rooMissedPolls(3, &c.info); got != c.want {
			t.Errorf("%s: missed = %d, want %d", name, got, c.want)
		}
	}
}
