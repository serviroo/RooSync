package discover

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

type waitingFinder struct{ Finder }

func (waitingFinder) Lookup(ctx context.Context, _ protocol.DeviceID) ([]string, error) {
	<-ctx.Done()
	return nil, ctx.Err()
}

func (waitingFinder) String() string { return "waiting" }

func (waitingFinder) Cache() map[protocol.DeviceID]CacheEntry { return nil }

func TestRooLookupLeavesManagerUnlocked(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		m := &manager{finders: map[string]cachedFinder{"waiting": {Finder: waitingFinder{}, cache: newCache()}}}
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		defer cancel()
		go m.Lookup(ctx, protocol.EmptyDeviceID)
		synctest.Wait()

		if !m.mut.TryLock() {
			t.Fatal("a lookup in progress blocks config changes")
		}
		m.mut.Unlock()
		m.Cache()
		m.CommitConfiguration(config.Configuration{}, config.Configuration{})
		if len(m.finders) != 0 {
			t.Fatal("the removed finder is still in use")
		}
	})
}
