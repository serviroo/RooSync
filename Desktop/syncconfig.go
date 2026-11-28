package main

import (
	"bytes"
	"context"
	"encoding/xml"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

func syncthingBinaryCandidates() []string {
	switch runtime.GOOS {
	case "darwin":
		return []string{
			"syncthing",
			"/Applications/Syncthing.app/Contents/Resources/syncthing",
			"/opt/homebrew/bin/syncthing",
			"/usr/local/bin/syncthing",
		}
	case "windows":
		return []string{
			`syncthing.exe`,
			`C:\Program Files\Syncthing\syncthing.exe`,
		}
	default:
		return []string{
			"syncthing",
			"/usr/bin/syncthing",
			"/usr/local/bin/syncthing",
			"/snap/bin/syncthing",
		}
	}
}

func syncthingConfigPath() (string, error) {
	binary, err := findBinary(syncthingBinaryCandidates())
	if err != nil {
		return "", fmt.Errorf("Syncthing is not installed or not on PATH: %w\nInstall it from https://syncthing.net/downloads/ first", err)
	}
	output, err := exec.Command(binary, "paths").Output()
	if err != nil {
		return "", fmt.Errorf("could not query Syncthing paths: %w", err)
	}
	lines := strings.Split(string(output), "\n")
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "Configuration file") {
			continue
		}
		rest := strings.TrimSpace(strings.TrimPrefix(trimmed, "Configuration file"))
		rest = strings.TrimSpace(strings.TrimPrefix(rest, ":"))
		if rest != "" {
			return rest, nil
		}
		for j := i + 1; j < len(lines); j++ {
			candidate := strings.TrimSpace(lines[j])
			if candidate != "" {
				return candidate, nil
			}
		}
	}
	return "", fmt.Errorf("could not find the configuration file path in `syncthing paths` output")
}

type guiConfig struct {
	Address string
	APIKey  string
	TLS     bool
}

func loadGUIConfig(path string) (guiConfig, error) {
	var config guiConfig
	data, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		return config, fmt.Errorf("could not read the Syncthing configuration: %w", err)
	}
	type xmlGUI struct {
		Address string `xml:"address"`
		APIKey  string `xml:"apikey"`
		TLS     bool   `xml:"tls,attr"`
	}
	type xmlConfig struct {
		GUI xmlGUI `xml:"gui"`
	}
	var parsed xmlConfig
	if err := xml.Unmarshal(data, &parsed); err != nil {
		return config, fmt.Errorf("could not parse the Syncthing configuration: %w", err)
	}
	config.Address = parsed.GUI.Address
	config.APIKey = parsed.GUI.APIKey
	config.TLS = parsed.GUI.TLS
	if config.Address == "" || config.APIKey == "" {
		return config, fmt.Errorf("the Syncthing configuration has no GUI address or API key yet; open Syncthing once to finish its setup")
	}
	return config, nil
}

func loopbackOnlyClient() *http.Client {
	return &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			Proxy: nil,
			DialContext: (&net.Dialer{
				Timeout: 5 * time.Second,
			}).DialContext,
		},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

type restClient struct {
	base   string
	apiKey string
	http   *http.Client
}

func newRESTClient(config guiConfig) (*restClient, error) {
	if strings.HasPrefix(config.Address, "/") || strings.HasPrefix(config.Address, "unix://") {
		socket := strings.TrimPrefix(config.Address, "unix://")
		if !filepath.IsAbs(socket) {
			return nil, fmt.Errorf("the Syncthing GUI socket %q is not an absolute path", socket)
		}
		client := loopbackOnlyClient()
		client.Transport = &http.Transport{
			Proxy: nil,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "unix", socket)
			},
		}
		scheme := "http"
		if config.TLS {
			scheme = "https"
		}
		return &restClient{
			base:   scheme + "://localhost",
			apiKey: config.APIKey,
			http:   client,
		}, nil
	}
	host, port, err := net.SplitHostPort(config.Address)
	if err != nil {
		return nil, fmt.Errorf("the Syncthing GUI address %q is not a host and port: %w", config.Address, err)
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return nil, fmt.Errorf("the Syncthing GUI listens on %q, not a numeric loopback address; roosync-pair only manages a loopback GUI for safety", config.Address)
	}
	scheme := "http"
	if config.TLS {
		scheme = "https"
	}
	return &restClient{
		base:   scheme + "://" + net.JoinHostPort(host, port),
		apiKey: config.APIKey,
		http:   loopbackOnlyClient(),
	}, nil
}

func (c *restClient) do(method, path string, body []byte) ([]byte, error) {
	var reader *bytes.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	} else {
		reader = bytes.NewReader(nil)
	}
	request, err := http.NewRequest(method, c.base+path, reader)
	if err != nil {
		return nil, err
	}
	request.Header.Set("X-API-Key", c.apiKey)
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := c.http.Do(request)
	if err != nil {
		return nil, fmt.Errorf("the Syncthing GUI did not answer on loopback: %w", err)
	}
	defer response.Body.Close()
	data := make([]byte, 0, 1<<20)
	buffer := make([]byte, 32*1024)
	for {
		n, readErr := response.Body.Read(buffer)
		data = append(data, buffer[:n]...)
		if len(data) > 8<<20 {
			return nil, fmt.Errorf("the Syncthing GUI response is unreasonably large")
		}
		if readErr != nil {
			if readErr.Error() == "EOF" {
				break
			}
			return nil, fmt.Errorf("could not read the Syncthing GUI response: %w", readErr)
		}
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil, fmt.Errorf("the Syncthing GUI answered %s: %s", response.Status, strings.TrimSpace(string(data)))
	}
	return data, nil
}

func openLocalSyncthing() (*restClient, error) {
	path, err := syncthingConfigPath()
	if err != nil {
		return nil, err
	}
	config, err := loadGUIConfig(path)
	if err != nil {
		return nil, err
	}
	return newRESTClient(config)
}
