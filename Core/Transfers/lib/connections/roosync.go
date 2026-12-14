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
	timer := time.NewTimer(rooRetryDebounce)
	timer.Stop()
	defer timer.Stop()
	var ready <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-s.rooRetryRequests:
			if s.rooRetryLatest.Load() {
				timer.Reset(rooRetryDebounce)
				ready = timer.C
			} else {
				timer.Stop()
				ready = nil
			}
		case <-ready:
			ready = nil
			if s.rooRetryLatest.Load() {
				s.rooDialOfflineDevices()
			}
		}
	}
}

func (s *service) rooDialOfflineDevices() {
	devices := s.rooOfflineDevices()
	if len(devices) == 0 {
		return
	}
	s.dialNowDevicesMut.Lock()
	for _, device := range devices {
		s.rooImmediateDial[device] = struct{}{}
	}
	s.dialNowDevicesMut.Unlock()
	s.scheduleDialNow()
}

func (r nextDialRegistry) rooRetryDevice(id protocol.DeviceID) {
	dev := r[id]
	dev.nextDial = make(map[string]time.Time)
	dev.rooRetryDelay = rooRetryInitialBackoff
	r[id] = dev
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
