package model

import (
	"context"
	"sync"
	"time"

	"github.com/syncthing/syncthing/lib/semaphore"
)

const (
	rooAdaptiveMinCapacity = 1
	rooAdaptiveMaxCapacity = 32
	rooAdaptiveWindow      = 8
	rooAdaptiveSlowRequest = 2 * time.Second
)

type rooAdaptivePressure struct {
	sem       *semaphore.Semaphore
	mut       sync.Mutex
	capacity  int
	successes int
}

func newRooAdaptivePressure() *rooAdaptivePressure {
	return &rooAdaptivePressure{
		sem:      semaphore.New(rooAdaptiveMinCapacity),
		capacity: rooAdaptiveMinCapacity,
	}
}

func (a *rooAdaptivePressure) take(ctx context.Context) error {
	return a.sem.TakeWithContext(ctx, 1)
}

func (a *rooAdaptivePressure) give() {
	a.sem.Give(1)
}

func (a *rooAdaptivePressure) observe(elapsed time.Duration, err error) {
	a.mut.Lock()
	defer a.mut.Unlock()
	if err != nil || elapsed >= rooAdaptiveSlowRequest {
		a.successes = 0
		capacity := max(rooAdaptiveMinCapacity, a.capacity/2)
		if capacity != a.capacity {
			a.capacity = capacity
			a.sem.SetCapacity(capacity)
		}
		return
	}
	a.successes++
	if a.successes >= rooAdaptiveWindow {
		a.successes = 0
		if a.capacity < rooAdaptiveMaxCapacity {
			a.capacity++
			a.sem.SetCapacity(a.capacity)
		}
	}
}
