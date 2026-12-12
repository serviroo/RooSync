package model

import (
	"context"
	"sync"
	"time"
)

const (
	rooAdaptiveMinCapacity = 1
	rooAdaptiveMaxCapacity = 32
	rooAdaptiveWindow      = 2
	rooAdaptiveSlowRequest = 2 * time.Second
)

type rooAdaptivePressure struct {
	mut                           sync.Mutex
	ready                         chan struct{}
	capacity, inFlight, successes int
}

func newRooAdaptivePressure() *rooAdaptivePressure {
	return &rooAdaptivePressure{ready: make(chan struct{}, 1), capacity: rooAdaptiveMinCapacity}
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

func (a *rooAdaptivePressure) observe(elapsed time.Duration, err error) {
	a.mut.Lock()
	defer a.mut.Unlock()
	if err != nil || elapsed >= rooAdaptiveSlowRequest {
		a.successes = 0
		a.capacity = max(rooAdaptiveMinCapacity, a.capacity/2)
		return
	}
	a.successes++
	if a.successes >= rooAdaptiveWindow {
		a.successes = 0
		if a.capacity < rooAdaptiveMaxCapacity {
			a.capacity++
		}
	}
}
