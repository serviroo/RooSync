package main

import (
	"context"
	"encoding/json"
	"errors"
	"sync/atomic"
	"fmt"
	"net/netip"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"github.com/ncruces/zenity"

	"github.com/rooindustries/roosync/core/pairing"
)

func tailscaleBinaryCandidates() []string {
	switch runtime.GOOS {
	case "darwin":
		return []string{
			"tailscale",
			"/Applications/Tailscale.app/Contents/MacOS/Tailscale",
		}
	case "windows":
		return []string{
			`tailscale.exe`,
			`C:\Program Files\Tailscale\tailscale.exe`,
			`C:\Program Files (x86)\Tailscale\tailscale.exe`,
		}
	default:
		return []string{
			"tailscale",
			"/usr/bin/tailscale",
			"/usr/sbin/tailscale",
			"/usr/local/bin/tailscale",
		}
	}
}

func findBinary(candidates []string) (string, error) {
	var tried []string
	for _, candidate := range candidates {
		path, err := exec.LookPath(candidate)
		if err == nil {
			return path, nil
		}
		tried = append(tried, candidate)
	}
	return "", fmt.Errorf("no executable found (tried %s)", strings.Join(tried, ", "))
}

type tailscalePeer struct {
	HostName     string   `json:"HostName"`
	DNSName      string   `json:"DNSName"`
	TailscaleIPs []string `json:"TailscaleIPs"`
	Online       bool     `json:"Online"`
}

type tailscaleStatus struct {
	BackendState string `json:"BackendState"`
	Self         struct {
		TailscaleIPs []string `json:"TailscaleIPs"`
	} `json:"Self"`
	Peers map[string]tailscalePeer `json:"Peer"`
}

type tailscaleMissingError struct{ inner error }

func (e *tailscaleMissingError) Error() string { return e.inner.Error() }

func tailscaleState() (tailscaleStatus, error) {
	var status tailscaleStatus
	binary, err := findBinary(tailscaleBinaryCandidates())
	if err != nil {
		return status, &tailscaleMissingError{inner: fmt.Errorf("Tailscale is not installed or not on PATH: %w", err)}
	}
	output, err := exec.Command(binary, "status", "--json").Output()
	if err != nil {
		return status, fmt.Errorf("could not query the Tailscale client: %w", err)
	}
	if err := json.Unmarshal(output, &status); err != nil {
		return status, fmt.Errorf("the Tailscale client returned an unexpected status: %w", err)
	}
	return status, nil
}

func ownTailscaleAddrs(status tailscaleStatus) ([]netip.Addr, error) {
	if status.BackendState != "Running" {
		return nil, fmt.Errorf("Tailscale is not connected (state %q); open the Tailscale app and connect to your tailnet first", status.BackendState)
	}
	var v4, v6 netip.Addr
	for _, raw := range status.Self.TailscaleIPs {
		addr, err := netip.ParseAddr(raw)
		if err != nil || !pairing.ValidNodeAddr(addr) {
			continue
		}
		if addr.Is4() && !v4.IsValid() {
			v4 = addr
		}
		if addr.Is6() && !v6.IsValid() {
			v6 = addr
		}
	}
	var out []netip.Addr
	if v4.IsValid() {
		out = append(out, v4)
	}
	if v6.IsValid() {
		out = append(out, v6)
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("Tailscale did not report a usable tailnet address (got %s)", strings.Join(status.Self.TailscaleIPs, ", "))
	}
	return out, nil
}

func ownTailscaleAddr(status tailscaleStatus) (netip.Addr, error) {
	addrs, err := ownTailscaleAddrs(status)
	if err != nil {
		return netip.Addr{}, err
	}
	return addrs[0], nil
}

func tailscaleDownloadURL() string {
	switch runtime.GOOS {
	case "darwin":
		return "https://tailscale.com/download/mac"
	case "windows":
		return "https://tailscale.com/download/windows"
	default:
		return "https://tailscale.com/download/linux"
	}
}

func tailscaleReady() bool {
	status, err := tailscaleState()
	if err != nil {
		return false
	}
	return status.BackendState == "Running"
}

func pollTailscaleReady(text string) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var ready atomic.Bool
	go func() {
		deadline := time.Now().Add(10 * time.Minute)
		for {
			select {
			case <-ctx.Done():
				return
			default:
			}
			if tailscaleReady() {
				ready.Store(true)
				cancel()
				return
			}
			if time.Now().After(deadline) {
				cancel()
				return
			}
			time.Sleep(2 * time.Second)
		}
	}()
	err := zenity.Info(
		text,
		zenity.Title("RooSync Pairing"),
		zenity.OKLabel("Stop waiting"),
		zenity.Width(480),
		zenity.Context(ctx),
	)
	if ready.Load() {
		return nil
	}
	if err != nil && ctx.Err() != nil {
		return fmt.Errorf("Tailscale was not connected after 10 minutes")
	}
	if err == nil {
		return fmt.Errorf("cancelled")
	}
	if errors.Is(err, context.Canceled) {
		return fmt.Errorf("Tailscale was not connected after 10 minutes")
	}
	return err
}
