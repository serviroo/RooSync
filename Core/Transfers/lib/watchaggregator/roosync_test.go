package watchaggregator

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"github.com/syncthing/syncthing/lib/events"
	"github.com/syncthing/syncthing/lib/fs"
)

func TestRooFirstChangeIsQuick(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		folder := defaultFolderCfg.Copy()
		folder.FSWatcherDelayS = 10
		in, out := make(chan fs.Event), make(chan []string)
		Aggregate(ctx, in, out, folder, defaultCfg, events.NoopLogger)
		time.Sleep(20 * time.Second)

		start := time.Now()
		in <- fs.Event{Name: "note", Type: fs.NonRemove}
		<-out
		if waited := time.Since(start); waited != time.Second {
			t.Fatalf("first change waited %v", waited)
		}

		for range 15 {
			select {
			case <-out:
				t.Fatalf("busy file scanned again after %v", time.Since(start))
			case <-time.After(3 * time.Second):
			}
			in <- fs.Event{Name: "note", Type: fs.NonRemove}
		}
		<-out
	})
}
