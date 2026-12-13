package model

import (
	"context"
	"testing"
	"testing/synctest"
	"time"
)

func TestRooPressureCompletionOrders(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for failed := 0; failed < 4; failed++ {
			for freshAt := 1; freshAt <= 4; freshAt++ {
				gate := newRooAdaptivePressure()
				take := func() time.Time {
					ctx, cancel := context.WithTimeout(t.Context(), time.Millisecond)
					defer cancel()
					if err := gate.take(ctx); err != nil {
						t.Fatalf("failure at %d, fresh at %d: pipeline stopped: %v", failed, freshAt, err)
					}
					return time.Now()
				}
				for range 3 {
					gate.observe(take(), nil)
					gate.give()
				}
				started := [4]time.Time{take(), take(), take(), take()}
				for _, start := range started {
					<-time.After(time.Second)
					gate.observe(start, nil)
					gate.give()
				}
				if gate.capacity != 8 {
					t.Fatalf("responses arriving every second reduced the pipeline to %d", gate.capacity)
				}
				pending := [4]time.Time{take(), take(), take(), take()}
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
				fresh := take()
				for i := 1; i <= len(pending); i++ {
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
