package model

import (
	"context"
	"sync"
	"time"

	"github.com/syncthing/syncthing/lib/protocol"
)

const (
	rooAdaptiveMinCapacity = 1
	rooAdaptiveMaxCapacity = defaultPullerPendingKiB * 1024 / protocol.MinBlockSize
	rooAdaptiveStall       = 2 * time.Second
)

type rooAdaptivePressure struct {
	mut                        sync.Mutex
	ready                      chan struct{}
	capacity, inFlight         int
	lastProgress, lastDecrease time.Time
}

func newRooAdaptivePressure() *rooAdaptivePressure {
	return &rooAdaptivePressure{ready: make(chan struct{}, 1), capacity: rooAdaptiveMaxCapacity}
}

func (a *rooAdaptivePressure) take(ctx context.Context) error {
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		a.mut.Lock()
		if a.inFlight < a.capacity {
			a.inFlight++
			a.mut.Unlock()
			return nil
		}
		a.mut.Unlock()
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-a.ready:
		}
	}
}

func (a *rooAdaptivePressure) give() {
	a.mut.Lock()
	a.inFlight--
	available := a.inFlight < a.capacity
	a.mut.Unlock()
	if available {
		select {
		case a.ready <- struct{}{}:
		default:
		}
	}
}

func (a *rooAdaptivePressure) observe(started time.Time, err error) {
	a.mut.Lock()
	defer a.mut.Unlock()
	now := time.Now()
	stalled := now.Sub(started) >= rooAdaptiveStall && now.Sub(a.lastProgress) >= rooAdaptiveStall
	if err == nil {
		a.lastProgress = now
	}
	if started.Before(a.lastDecrease) {
		return
	}
	if err != nil || stalled {
		a.lastDecrease = now
		a.capacity = max(rooAdaptiveMinCapacity, min(a.capacity, a.inFlight)/2)
		return
	}
	a.capacity = min(rooAdaptiveMaxCapacity, a.capacity+1)
}
