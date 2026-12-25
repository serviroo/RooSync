package watchaggregator

import (
	"maps"
	"time"
)

func (a *aggregator) rooTick() time.Duration {
	return min(a.notifyDelay, time.Second)
}

func (a *aggregator) rooSettled(path string, ev *aggregatedEvent, now time.Time) bool {
	quiet := 2 * now.Sub(ev.lastModTime)
	last, scanned := a.rooLastScans[path]
	if !scanned || ev.firstModTime.Sub(last) >= a.notifyDelay {
		return quiet > a.rooTick()
	}
	return quiet > a.notifyDelay && now.Sub(last) >= a.notifyDelay
}

func (a *aggregator) rooForgetScans(now time.Time) {
	maps.DeleteFunc(a.rooLastScans, func(_ string, last time.Time) bool {
		return now.Sub(last) > a.notifyDelay+a.notifyTimeout
	})
}
