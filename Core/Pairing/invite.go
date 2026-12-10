package pairing

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
)

const (
	Scheme    = "roosync"
	Authority = "pair"
	Path      = "/v1"
)

type Invite struct {
	ID       string
	Endpoint netip.AddrPort
}

var (
	tailscaleIPv4Range = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleIPv6Range = netip.MustParsePrefix("fd7a:115c:a1e0::/48")

	reservedRanges = []netip.Prefix{
		netip.MustParsePrefix("100.100.0.0/24"),
		netip.MustParsePrefix("100.100.100.0/24"),
		netip.MustParsePrefix("100.115.92.0/23"),
	}
	reservedAddrs = []netip.Addr{
		netip.MustParseAddr("100.101.102.103"),
		netip.MustParseAddr("fd7a:115c:a1e0::53"),
	}
)

func Parse(raw string) (Invite, error) {
	var zero Invite
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return zero, errors.New("the invite is empty")
	}
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return zero, fmt.Errorf("the invite is not a valid URL: %w", err)
	}
	if parsed.Scheme != Scheme {
		return zero, fmt.Errorf("the invite must use the %s:// scheme", Scheme)
	}
	if parsed.Host != Authority {
		return zero, fmt.Errorf("the invite authority must be %q", Authority)
	}
	if parsed.User != nil {
		return zero, errors.New("the invite must not contain credentials")
	}
	if parsed.Path != Path {
		return zero, fmt.Errorf("the invite version path must be %q", Path)
	}
	if parsed.Fragment != "" || parsed.RawFragment != "" {
		return zero, errors.New("the invite must not contain a fragment")
	}
	if parsed.Opaque != "" || parsed.RawPath != "" {
		return zero, errors.New("the invite URL form is not supported")
	}
	query, err := url.ParseQuery(parsed.RawQuery)
	if err != nil {
		return zero, fmt.Errorf("the invite query is malformed: %w", err)
	}
	if len(query) != 2 {
		return zero, errors.New("the invite must contain exactly an id and an endpoint")
	}
	for key, values := range query {
		if len(values) != 1 {
			return zero, fmt.Errorf("the invite key %q must appear exactly once", key)
		}
		if key != "id" && key != "endpoint" {
			return zero, fmt.Errorf("the invite key %q is not part of the v1 schema", key)
		}
	}
	id, err := CanonicalDeviceID(query.Get("id"))
	if err != nil {
		return zero, err
	}
	endpoint, err := parseEndpoint(query.Get("endpoint"))
	if err != nil {
		return zero, err
	}
	return Invite{ID: id, Endpoint: endpoint}, nil
}

func parseEndpoint(raw string) (netip.AddrPort, error) {
	var zero netip.AddrPort
	if raw == "" {
		return zero, errors.New("the invite endpoint is empty")
	}
	if strings.ContainsAny(raw, "% ") {
		return zero, errors.New("the invite endpoint must be numeric and unescaped")
	}
	endpoint, err := netip.ParseAddrPort(raw)
	if err != nil {
		return zero, fmt.Errorf("the invite endpoint is not a numeric address and port: %w", err)
	}
	addr := endpoint.Addr()
	if addr.Zone() != "" {
		return zero, errors.New("the invite endpoint must not carry a zone")
	}
	if addr.Is4In6() {
		return zero, errors.New("the invite endpoint must not be an IPv4-mapped IPv6 address")
	}
	if endpoint.Port() == 0 {
		return zero, errors.New("the invite port must be between 1 and 65535")
	}
	if err := validNodeAddrErr(addr); err != nil {
		return zero, err
	}
	return endpoint, nil
}

func ValidNodeAddr(addr netip.Addr) bool {
	return validNodeAddrErr(addr) == nil
}

func validNodeAddrErr(addr netip.Addr) error {
	if addr.Is4In6() || addr.Zone() != "" {
		return fmt.Errorf("%s is not a plain tailnet device address", addr)
	}
	switch {
	case addr.Is4():
		if !tailscaleIPv4Range.Contains(addr) {
			return fmt.Errorf("%s is not inside the Tailscale IPv4 range 100.64.0.0/10", addr)
		}
	case addr.Is6():
		if !tailscaleIPv6Range.Contains(addr) {
			return fmt.Errorf("%s is not inside the Tailscale IPv6 range fd7a:115c:a1e0::/48", addr)
		}
	default:
		return fmt.Errorf("%s is not a valid Tailscale address", addr)
	}
	if addr.IsLoopback() || addr.IsMulticast() || addr.IsUnspecified() || addr.IsLinkLocalUnicast() {
		return fmt.Errorf("%s is not a routable tailnet device address", addr)
	}
	for _, reserved := range reservedRanges {
		if reserved.Contains(addr) {
			return fmt.Errorf("%s is inside the Tailscale service range %s, not a device", addr, reserved)
		}
	}
	for _, reserved := range reservedAddrs {
		if reserved == addr {
			return fmt.Errorf("%s is a Tailscale service address, not a device", addr)
		}
	}
	return nil
}

func CanonicalDeviceID(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	for i := 0; i < len(trimmed); i++ {
		if trimmed[i] > 127 {
			return "", errors.New("the device ID must be plain ASCII base32")
		}
	}
	compacted := strings.Map(func(r rune) rune {
		if r == '-' || r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			return -1
		}
		return r
	}, trimmed)
	if len(compacted) != 56 {
		return "", errors.New("the device ID must be 56 base32 characters")
	}
	upper := strings.ToUpper(compacted)
	for i := 0; i < len(upper); i++ {
		c := upper[i]
		if !(c >= 'A' && c <= 'Z' || c >= '2' && c <= '7') {
			return "", errors.New("the device ID contains characters outside the base32 alphabet")
		}
	}
	var canonical strings.Builder
	for i := 0; i < 8; i++ {
		if i > 0 {
			canonical.WriteByte('-')
		}
		canonical.WriteString(upper[i*7 : (i+1)*7])
	}
	return canonical.String(), nil
}

func IsCanonicalDeviceID(id string) bool {
	if len(id) != 63 {
		return false
	}
	for block := 0; block < 8; block++ {
		for i := 0; i < 7; i++ {
			c := id[block*8+i]
			if !(c >= 'A' && c <= 'Z' || c >= '2' && c <= '7') {
				return false
			}
		}
		if block < 7 && id[block*8+7] != '-' {
			return false
		}
	}
	return true
}

func (i Invite) URL() string {
	return Scheme + "://" + Authority + Path + "?id=" + i.ID + "&endpoint=" + url.QueryEscape(i.Endpoint.String())
}

func (i Invite) Address() string {
	return "tcp://" + i.Endpoint.String()
}

func (i Invite) Network() string {
	a := i.Endpoint.Addr()
	return netip.PrefixFrom(a, a.BitLen()).String()
}

func (i Invite) Fingerprint() string {
	compact := strings.ReplaceAll(i.ID, "-", "")
	if len(compact) < 14 {
		return compact
	}
	return compact[:14]
}

func RuleAllows(rules []string, addr netip.Addr) bool {
	if !addr.IsValid() {
		return false
	}
	addr = addr.Unmap()
	for _, rule := range rules {
		raw, deny := strings.CutPrefix(rule, "!")
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			continue
		}
		if prefix.Addr().Is4In6() && prefix.Bits() >= 96 {
			prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96)
		}
		if prefix.Contains(addr) {
			return !deny
		}
	}
	return len(rules) == 0
}

var lanOnlyRanges = []string{
	"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "127.0.0.0/8",
	"fc00::/7", "fe80::/10", "::1/128",
}

var lanOnlyPrefixes = []netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"),
	netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.168.0.0/16"),
	netip.MustParsePrefix("169.254.0.0/16"),
	netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("fc00::/7"),
	netip.MustParsePrefix("fe80::/10"),
	netip.MustParsePrefix("::1/128"),
}

const tailscaleULADeny = "!fd7a:115c:a1e0::/48"

func LANOnlyRanges() []string {
	return append([]string(nil), lanOnlyRanges...)
}

func IntersectForLANOnly(rules []string) ([]string, error) {
	return intersectWithPrefixes(rules, lanOnlyPrefixes, tailscaleULADeny)
}

func IntersectWithRanges(rules []string, ranges []string, extraDeny ...string) ([]string, error) {
	prefixes := make([]netip.Prefix, 0, len(ranges))
	for _, lan := range ranges {
		lanPrefix, err := netip.ParsePrefix(lan)
		if err != nil {
			return nil, fmt.Errorf("the LAN range %q is not a valid prefix: %w", lan, err)
		}
		prefixes = append(prefixes, lanPrefix)
	}
	return intersectWithPrefixes(rules, prefixes, extraDeny...)
}

func intersectWithPrefixes(rules []string, ranges []netip.Prefix, extraDeny ...string) ([]string, error) {
	positive := rules
	if len(positive) == 0 {
		positive = []string{"0.0.0.0/0", "::/0"}
	}
	var out []string
	out = append(out, extraDeny...)
	anyPositive := false
	for _, rule := range positive {
		raw, deny := strings.CutPrefix(rule, "!")
		rulePrefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return nil, fmt.Errorf("the network rule %q is not a valid prefix: %w", rule, err)
		}
		if rulePrefix.Addr().Is4In6() && rulePrefix.Bits() >= 96 {
			rulePrefix = netip.PrefixFrom(rulePrefix.Addr().Unmap(), rulePrefix.Bits()-96)
		}
		if deny {
			out = append(out, rule)
			continue
		}
		for _, lanPrefix := range ranges {
			if lanPrefix.Addr().Is4() != rulePrefix.Addr().Is4() {
				continue
			}
			if narrower, ok := narrowerIfOverlapping(rulePrefix, lanPrefix); ok {
				text := narrower.String()
				if !contains(out, text) {
					out = append(out, text)
				}
				anyPositive = true
			}
		}
	}
	if !anyPositive {
		return []string{"!0.0.0.0/0", "!::/0"}, nil
	}
	return out, nil
}

func narrowerIfOverlapping(a, b netip.Prefix) (netip.Prefix, bool) {
	if a.Addr().Is4() != b.Addr().Is4() {
		return netip.Prefix{}, false
	}
	if a.Bits() >= b.Bits() {
		if b.Contains(a.Addr()) {
			return a, true
		}
		return netip.Prefix{}, false
	}
	if a.Contains(b.Addr()) {
		return b, true
	}
	return netip.Prefix{}, false
}

func contains(list []string, value string) bool {
	for _, entry := range list {
		if entry == value {
			return true
		}
	}
	return false
}

type ListenerStatus struct {
	Error        *string  `json:"error"`
	LANAddresses []string `json:"lanAddresses"`
}

func BoundEndpoint(hosts []netip.Addr, services map[string]ListenerStatus) (netip.AddrPort, error) {
	var zero netip.AddrPort
	if len(hosts) == 0 {
		return zero, errors.New("no tailnet addresses to match a listener against")
	}
	type candidate struct {
		port  uint16
		exact bool
		key   string
	}
	for _, host := range hosts {
		var candidates []candidate
		for listen, status := range services {
			if status.Error != nil && *status.Error != "" {
				continue
			}
			scheme, rest, ok := strings.Cut(listen, "://")
			if !ok {
				continue
			}
			if scheme != "tcp" && scheme != "tcp4" && scheme != "tcp6" {
				continue
			}
			if scheme == "tcp4" && !host.Is4() {
				continue
			}
			if scheme == "tcp6" && !host.Is6() {
				continue
			}
			bindHost := rest
			if h, _, err := net.SplitHostPort(rest); err == nil {
				bindHost = h
			} else if strings.HasPrefix(rest, "[") {
				if end := strings.Index(rest, "]"); end >= 0 {
					bindHost = rest[1:end]
				}
			} else if strings.HasPrefix(rest, ":") {
				bindHost = ""
			}
			var exact, wildcard bool
			if bindHost == "" {
				wildcard = true
			} else if addr, err := netip.ParseAddr(bindHost); err == nil {
				exact = addr == host
				wildcard = addr.IsUnspecified() && addr.Is4() == host.Is4()
				if addr.IsUnspecified() && addr.Is6() && host.Is6() {
					wildcard = true
				}
			} else {
				continue
			}
			if !exact && !wildcard {
				continue
			}
			port := boundPort(status.LANAddresses, host)
			if port == 0 {
				continue
			}
			candidates = append(candidates, candidate{port: port, exact: exact, key: listen})
		}
		if len(candidates) == 0 {
			continue
		}
		sort.Slice(candidates, func(i, j int) bool {
			if candidates[i].exact != candidates[j].exact {
				return candidates[i].exact
			}
			return candidates[i].key < candidates[j].key
		})
		return netip.AddrPortFrom(host, candidates[0].port), nil
	}
	return zero, fmt.Errorf("Syncthing has no healthy TCP listener on a wildcard or exact address compatible with the tailnet addresses; enable a TCP listener in the Syncthing connection settings first")
}

func boundPort(lanAddresses []string, host netip.Addr) uint16 {
	var port uint16
	for _, entry := range lanAddresses {
		_, rest, ok := strings.Cut(entry, "://")
		if !ok {
			rest = entry
		}
		_, portText, err := net.SplitHostPort(rest)
		if err != nil {
			continue
		}
		parsed, err := strconv.Atoi(portText)
		if err != nil || parsed < 1 || parsed > 65535 {
			continue
		}
		if port == 0 {
			port = uint16(parsed)
			continue
		}
		if port != uint16(parsed) {
			return 0
		}
	}
	return port
}
