package connections

import (
	"context"
	"time"

	"github.com/syncthing/syncthing/lib/protocol"
)

const (
	rooRetryDebounce       = 500 * time.Millisecond
	rooRetryInitialBackoff = 10 * time.Second
	rooRetryMaxBackoff     = 5 * time.Minute
)

func (s *service) RooRetryOffline(usable bool) {
	s.rooRetryLatest.Store(usable)
	select {
	case s.rooRetryRequests <- struct{}{}:
	default:
	}
}

func (s *service) rooRetryLoop(ctx context.Context) error {
	backoff := rooRetryInitialBackoff
	var debounceTimer *time.Timer
	var debounceC <-chan time.Time
	var retryTimer *time.Timer
	var retryC <-chan time.Time
	stopDebounce := func() {
		if debounceTimer != nil {
			if !debounceTimer.Stop() {
				select {
				case <-debounceTimer.C:
				default:
				}
			}
			debounceTimer = nil
			debounceC = nil
		}
	}
	stopRetry := func() {
		if retryTimer != nil {
			if !retryTimer.Stop() {
				select {
				case <-retryTimer.C:
				default:
				}
			}
			retryTimer = nil
			retryC = nil
		}
	}
	defer stopDebounce()
	defer stopRetry()

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-s.rooRetryRequests:
			usable := s.rooRetryLatest.Load()
			if !usable {
				backoff = rooRetryInitialBackoff
				stopDebounce()
				stopRetry()
				continue
			}
			if retryTimer != nil {
				continue
			}
			if debounceTimer != nil {
				if !debounceTimer.Stop() {
					select {
					case <-debounceTimer.C:
					default:
					}
				}
			}
			debounceTimer = time.NewTimer(rooRetryDebounce)
			debounceC = debounceTimer.C
		case <-debounceC:
			debounceTimer = nil
			debounceC = nil
			if s.rooDialOfflineDevices() {
				stopRetry()
				retryTimer = time.NewTimer(backoff)
				retryC = retryTimer.C
			}
		case <-retryC:
			retryTimer = nil
			retryC = nil
			if s.rooDialOfflineDevices() {
				backoff = min(backoff*2, rooRetryMaxBackoff)
				retryTimer = time.NewTimer(backoff)
				retryC = retryTimer.C
			} else {
				backoff = rooRetryInitialBackoff
			}
		}
	}
}

func (s *service) rooDialOfflineDevices() bool {
	devices := s.rooOfflineDevices()
	if len(devices) == 0 {
		return false
	}
	s.dialNowDevicesMut.Lock()
	for _, device := range devices {
		s.rooImmediateDial[device] = struct{}{}
	}
	s.dialNowDevicesMut.Unlock()
	s.scheduleDialNow()
	return true
}

func (s *service) rooOfflineDevices() []protocol.DeviceID {
	devices := s.cfg.DeviceList()
	offline := make([]protocol.DeviceID, 0, len(devices))
	for _, device := range devices {
		if device.DeviceID == s.myID || device.Paused {
			continue
		}
		if s.numConnectionsForDevice(device.DeviceID) > 0 {
			continue
		}
		offline = append(offline, device.DeviceID)
	}
	return offline
}
