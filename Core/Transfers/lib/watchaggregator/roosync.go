package watchaggregator

import (
	"maps"
	"time"
)

const rooLongestQuickDelay = 10 * time.Second

type rooWait struct {
	fullTick time.Time
	full     bool
	scanned  map[string]time.Time
}

func (a *aggregator) rooTick() time.Duration {
	if a.notifyDelay > rooLongestQuickDelay {
		return a.notifyDelay
	}
	return min(a.notifyDelay, time.Second)
}

func (a *aggregator) rooStartWait(now time.Time) bool {
	if now.Before(a.rooWait.fullTick) {
		return false
	}
	a.rooWait.fullTick = now.Add(a.notifyDelay)
	return true
}

func (a *aggregator) rooUntilTick(wait time.Duration) time.Duration {
	return min(wait, max(time.Until(a.rooWait.fullTick), time.Millisecond))
}

func (a *aggregator) rooStartTick(now time.Time) {
	if a.root.childCount() == 0 {
		a.counts = eventCounter{}
		return
	}
	a.rooWait.full = a.rooStartWait(now)
	if a.rooWait.scanned == nil {
		a.rooWait.scanned = make(map[string]time.Time)
	}
	maps.DeleteFunc(a.rooWait.scanned, func(_ string, last time.Time) bool {
		return now.Sub(last) > 4*a.notifyDelay+a.notifyTimeout
	})
}

func (a *aggregator) rooSettled(path string, ev *aggregatedEvent, now time.Time) bool {
	quiet := 2 * now.Sub(ev.lastModTime)
	if a.rooWait.full && quiet > a.notifyDelay {
		return true
	}
	last, scanned := a.rooWait.scanned[path]
	return a.counts.removes == 0 && quiet > a.rooTick() && (!scanned || ev.firstModTime.Sub(last) >= 2*a.notifyDelay)
}
