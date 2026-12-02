package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"encoding/xml"
	"errors"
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
	candidates := syncthingBinaryCandidates()
	if engine, err := engineBinary(); err == nil {
		candidates = append([]string{engine}, candidates...)
	}
	binary, err := findBinary(candidates)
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
	Address   string
	APIKey    string
	TLS       bool
	ConfigDir string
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
	config.ConfigDir = filepath.Dir(path)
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
	base      string
	apiKey    string
	http      *http.Client
	configDir string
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
			tlsConfig, err := localGUITLSConfig(config.ConfigDir)
			if err != nil {
				return nil, err
			}
			if tlsConfig != nil {
				client.Transport.(*http.Transport).TLSClientConfig = tlsConfig
			}
		}
		return &restClient{
			base:      scheme + "://localhost",
			apiKey:    config.APIKey,
			configDir: config.ConfigDir,
			http:      client,
		}, nil
	}
	host, port, err := net.SplitHostPort(config.Address)
	if err != nil {
		return nil, fmt.Errorf("the Syncthing GUI address %q is not a host and port: %w", config.Address, err)
	}
	if host == "" || host == "0.0.0.0" {
		host = "127.0.0.1"
	} else if host == "::" || host == "[::]" {
		host = "::1"
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return nil, fmt.Errorf("the Syncthing GUI listens on %q, not a numeric loopback or wildcard address; roosync-pair only manages a loopback GUI for safety", config.Address)
	}
	scheme := "http"
	client := loopbackOnlyClient()
	if config.TLS {
		scheme = "https"
		tlsConfig, err := localGUITLSConfig(config.ConfigDir)
		if err != nil {
			return nil, err
		}
		if tlsConfig != nil {
			transport, ok := client.Transport.(*http.Transport)
			if ok {
				transport.TLSClientConfig = tlsConfig
			}
		}
	}
	return &restClient{
		base:      scheme + "://" + net.JoinHostPort(host, port),
		apiKey:    config.APIKey,
		configDir: config.ConfigDir,
		http:      client,
	}, nil
}

func localGUITLSConfig(configDir string) (*tls.Config, error) {
	certPath := filepath.Join(configDir, "https-cert.pem")
	data, err := os.ReadFile(filepath.Clean(certPath))
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, fmt.Errorf("could not read the Syncthing GUI certificate: %w", err)
	}
	block, _ := pem.Decode(data)
	if block == nil {
		return nil, fmt.Errorf("the Syncthing GUI certificate %s is not valid PEM", certPath)
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("could not parse the Syncthing GUI certificate: %w", err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(leaf)
	serverName := leaf.Subject.CommonName
	if len(leaf.DNSNames) > 0 {
		serverName = leaf.DNSNames[0]
	}
	if serverName == "" && len(leaf.IPAddresses) > 0 {
		serverName = leaf.IPAddresses[0].String()
	}
	if serverName == "" {
		return nil, fmt.Errorf("the Syncthing GUI certificate has no DNS or IP SAN to verify against")
	}
	return &tls.Config{
		RootCAs:    pool,
		ServerName: serverName,
		MinVersion: tls.VersionTLS12,
		VerifyConnection: func(state tls.ConnectionState) error {
			if len(state.PeerCertificates) == 0 {
				return fmt.Errorf("the Syncthing GUI presented no certificate")
			}
			if !bytes.Equal(state.PeerCertificates[0].Raw, leaf.Raw) {
				return fmt.Errorf("the Syncthing GUI presented a different certificate than the one in its configuration directory")
			}
			return nil
		},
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
		return nil, &restStatusError{
			StatusCode: response.StatusCode,
			Status:     response.Status,
			Body:       strings.TrimSpace(string(data)),
		}
	}
	return data, nil
}

type restStatusError struct {
	StatusCode int
	Status     string
	Body       string
}

func (e *restStatusError) Error() string {
	return fmt.Sprintf("the Syncthing GUI answered %s: %s", e.Status, e.Body)
}

func restStatusOf(err error) (int, bool) {
	var statusErr *restStatusError
	if errors.As(err, &statusErr) {
		return statusErr.StatusCode, true
	}
	return 0, false
}

func requireRooSync(client *restClient) error {
	_, err := client.do("GET", "/rest/roosync/v1/folders", nil)
	if err == nil {
		return nil
	}
	if code, ok := restStatusOf(err); ok && code == http.StatusNotFound {
		return fmt.Errorf("this Syncthing daemon does not carry the RooSync profile extension; pairing and folder sharing need the RooSync desktop engine running the existing profile, not a stock syncthing")
	}
	return err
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
