package watchaggregator

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"github.com/syncthing/syncthing/lib/events"
	"github.com/syncthing/syncthing/lib/fs"
)

func TestRooOnlyRepeatedChangesWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		folder := defaultFolderCfg.Copy()
		folder.FSWatcherDelayS = 10
		in, out := make(chan fs.Event), make(chan []string)
		Aggregate(ctx, in, out, folder, defaultCfg, events.NoopLogger)
		time.Sleep(20 * time.Second)

		change := func(name string) time.Time {
			in <- fs.Event{Name: name, Type: fs.NonRemove}
			return time.Now()
		}
		for _, name := range []string{"first", "second", "busy"} {
			start := change(name)
			if <-out; time.Since(start) > 2*time.Second {
				t.Fatalf("%s waited %v", name, time.Since(start))
			}
		}

		start := change("busy")
		if <-out; time.Since(start) < 9*time.Second {
			t.Fatalf("a repeated change was scanned after %v", time.Since(start))
		}

		start = change("busy")
		for time.Since(start) < 55*time.Second {
			select {
			case <-out:
				t.Fatalf("a file that keeps changing was scanned after %v", time.Since(start))
			case <-time.After(3 * time.Second):
				change("busy")
			}
		}
		<-out
	})
}
