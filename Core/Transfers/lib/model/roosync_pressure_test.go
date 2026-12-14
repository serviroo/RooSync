package model

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooPressureCompletionOrders(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for failed := 0; failed < 8; failed++ {
			for freshAt := 5; freshAt <= 8; freshAt++ {
				gate := newRooAdaptivePressure()
				take := func() time.Time {
					ctx, cancel := context.WithTimeout(t.Context(), time.Millisecond)
					defer cancel()
					if err := gate.take(ctx); err != nil {
						t.Fatalf("failure at %d, fresh at %d: pipeline stopped: %v", failed, freshAt, err)
					}
					return time.Now()
				}
				started := make([]time.Time, defaultPullerPendingKiB*1024/protocol.MinBlockSize)
				for i := range started {
					started[i] = take()
				}
				for _, start := range started {
					<-time.After(time.Second)
					gate.observe(start, nil)
					gate.give()
				}
				if gate.capacity != len(started) {
					t.Fatalf("responses arriving every second reduced the pipeline to %d", gate.capacity)
				}
				var pending [8]time.Time
				for i := range pending {
					pending[i] = take()
				}
				<-time.After(3 * time.Second)
				finish := func(index int) {
					var err error
					if index == failed {
						err = context.DeadlineExceeded
					}
					gate.observe(pending[index], err)
					gate.give()
				}
				finish(0)
				if gate.capacity != 4 {
					t.Fatalf("no backoff after stall: %d", gate.capacity)
				}
				for i := 1; i < 5; i++ {
					finish(i)
				}
				fresh := take()
				for i := 5; i <= len(pending); i++ {
					if i == freshAt {
						gate.observe(fresh, nil)
						gate.give()
					}
					if i < len(pending) {
						finish(i)
					}
				}
				if gate.capacity != 5 {
					t.Fatalf("failure at %d, fresh at %d: recovery left %d slots", failed, freshAt, gate.capacity)
				}
			}
		}
	})
}
