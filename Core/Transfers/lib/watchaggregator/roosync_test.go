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

		send := func(name string, kind fs.EventType) time.Time {
			in <- fs.Event{Name: name, Type: kind}
			return time.Now()
		}
		change := func(name string) time.Time { return send(name, fs.NonRemove) }
		mustWait := func(start time.Time) {
			t.Helper()
			if <-out; time.Since(start) < 5*time.Second {
				t.Fatalf("scanned after %v", time.Since(start))
			}
		}
		for _, name := range []string{"first", "second", "busy"} {
			start := change(name)
			if <-out; time.Since(start) > 2*time.Second {
				t.Fatalf("%s waited %v", name, time.Since(start))
			}
		}

		mustWait(change("busy"))
		time.Sleep(3 * time.Second)
		start := change("busy")
		if <-out; time.Since(start) > 9*time.Second {
			t.Fatalf("a later repeated change waited %v", time.Since(start))
		}

		start = send("replaced", fs.Remove)
		time.Sleep(2 * time.Second)
		change("replaced")
		mustWait(start)

		change("folder/file")
		mustWait(send("folder", fs.Remove))
		time.Sleep(20 * time.Second)
		start = change("after the folder")
		if <-out; time.Since(start) > 2*time.Second {
			t.Fatalf("waited %v after a deleted folder", time.Since(start))
		}

		change("busy")
		<-out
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

func TestRooRepeatedChangesKeepOldPace(t *testing.T) {
	for _, pace := range []struct {
		every, burst, pause time.Duration
		scans               int
	}{
		{10400 * time.Millisecond, 0, 0, 207},
		{3 * time.Second, 70 * time.Second, 11 * time.Second, 45},
	} {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			folder := defaultFolderCfg.Copy()
			folder.FSWatcherDelayS = 10
			in, out := make(chan fs.Event), make(chan []string)
			Aggregate(ctx, in, out, folder, defaultCfg, events.NoopLogger)

			scans := 0
			burst := time.Now()
			change := time.NewTimer(pace.every)
			for hour := time.After(time.Hour); ; {
				select {
				case <-change.C:
					in <- fs.Event{Name: "log", Type: fs.NonRemove}
					if next := pace.every; pace.burst == 0 || time.Since(burst)+next <= pace.burst {
						change.Reset(next)
					} else {
						change.Reset(pace.pause)
						burst = time.Now().Add(pace.pause)
					}
				case <-out:
					scans++
				case <-hour:
					if scans > pace.scans*105/100 {
						t.Fatalf("scanned %d times an hour, the old schedule scans %d times", scans, pace.scans)
					}
					return
				}
			}
		})
	}
}
