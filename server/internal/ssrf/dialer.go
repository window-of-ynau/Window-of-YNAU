package ssrf

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"syscall"
	"time"
)

var (
	// ErrBlockedAddress is returned when a target resolves to a private, loopback,
	// link-local, CGNAT, multicast, metadata, or otherwise disallowed IP address.
	ErrBlockedAddress = errors.New("ssrf: target address is blocked")
	// ErrRedirectBlocked is returned by CheckRedirect so upstream redirects can
	// neither bypass SSRF checks nor leak Authorization headers.
	ErrRedirectBlocked = errors.New("ssrf: HTTP redirects are blocked")
	// ErrBodyTooLarge is returned by ReadBodyLimited when a body exceeds maxBytes.
	ErrBodyTooLarge = errors.New("ssrf: response body exceeds maximum allowed size")
	// ErrInvalidURL is returned when a target URL is malformed or uses a disallowed scheme.
	ErrInvalidURL = errors.New("ssrf: invalid target URL")
)

var blockedPrefixes = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),       // RFC 1122 "this network"
	netip.MustParsePrefix("10.0.0.0/8"),      // RFC 1918 private
	netip.MustParsePrefix("100.64.0.0/10"),   // RFC 6598 CGNAT & Alibaba Cloud metadata (100.100.100.200)
	netip.MustParsePrefix("127.0.0.0/8"),     // RFC 1122 loopback
	netip.MustParsePrefix("169.254.0.0/16"),  // RFC 3927 link-local & AWS/GCP/Azure IMDS (169.254.169.254)
	netip.MustParsePrefix("172.16.0.0/12"),   // RFC 1918 private
	netip.MustParsePrefix("192.0.0.0/24"),    // RFC 6890 IETF protocol assignments
	netip.MustParsePrefix("192.0.2.0/24"),    // RFC 5737 TEST-NET-1
	netip.MustParsePrefix("192.168.0.0/16"),  // RFC 1918 private
	netip.MustParsePrefix("198.18.0.0/15"),   // RFC 2544 benchmarking
	netip.MustParsePrefix("198.51.100.0/24"), // RFC 5737 TEST-NET-2
	netip.MustParsePrefix("203.0.113.0/24"),  // RFC 5737 TEST-NET-3
	netip.MustParsePrefix("224.0.0.0/4"),     // Multicast
	netip.MustParsePrefix("240.0.0.0/4"),     // Reserved (Class E, includes 255.255.255.255/32 broadcast)
	netip.MustParsePrefix("255.255.255.255/32"),
	netip.MustParsePrefix("::/96"),          // Unspecified, ::1 loopback, and deprecated IPv4-compatible IPv6
	netip.MustParsePrefix("64:ff9b::/96"),   // RFC 6052 NAT64 well-known prefix
	netip.MustParsePrefix("64:ff9b:1::/48"), // RFC 8215 NAT64 local-use prefix
	netip.MustParsePrefix("100::/64"),       // RFC 6666 discard-only
	netip.MustParsePrefix("2001::/32"),      // RFC 4380 Teredo tunneling
	netip.MustParsePrefix("2001:db8::/32"),  // RFC 3849 documentation
	netip.MustParsePrefix("fc00::/7"),       // RFC 4193 IPv6 ULA (includes fd00:ec2::254 AWS IMDSv2 IPv6)
	netip.MustParsePrefix("fe80::/10"),      // RFC 4291 IPv6 link-local
	netip.MustParsePrefix("fec0::/10"),      // Deprecated IPv6 site-local
	netip.MustParsePrefix("ff00::/8"),       // IPv6 multicast
}

// IsBlockedIP reports whether ip is disallowed for outbound server requests.
// IPv4-mapped IPv6 addresses (e.g. ::ffff:127.0.0.1, ::ffff:169.254.169.254)
// are unmapped to IPv4 before checking.
func IsBlockedIP(ip netip.Addr) bool {
	if !ip.IsValid() {
		return true
	}
	// Strip zone and unmap IPv4-mapped IPv6 before evaluating any rule.
	ip = ip.WithZone("").Unmap()

	if ip.IsUnspecified() ||
		ip.IsLoopback() ||
		ip.IsPrivate() ||
		ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() ||
		ip.IsMulticast() ||
		ip.IsInterfaceLocalMulticast() {
		return true
	}

	for _, prefix := range blockedPrefixes {
		if prefix.Contains(ip) {
			return true
		}
	}

	// Inspect 6to4 (2002::/16) embedded IPv4 address.
	if ip.Is6() {
		b := ip.As16()
		if b[0] == 0x20 && b[1] == 0x02 {
			embedded := netip.AddrFrom4([4]byte{b[2], b[3], b[4], b[5]})
			if IsBlockedIP(embedded) {
				return true
			}
		}
	}

	return false
}

// Options configures SafeHTTPClient and SafeTransport.
type Options struct {
	// AllowPrivate disables private/loopback IP blocking. Intended ONLY for
	// local E2E testing against mock upstreams; keep false in production.
	AllowPrivate bool

	DialTimeout           time.Duration // default 10s
	TLSHandshakeTimeout   time.Duration // default 10s
	ResponseHeaderTimeout time.Duration // optional; 0 leaves header wait to request context
	IdleConnTimeout       time.Duration // default 90s
	ClientTimeout         time.Duration // optional overall http.Client.Timeout (keep 0 for SSE streams)
	MaxIdleConns          int           // default 100
	MaxIdleConnsPerHost   int           // default 20
	Resolver              *net.Resolver // optional custom resolver
}

func (o Options) withDefaults() Options {
	if o.DialTimeout <= 0 {
		o.DialTimeout = 10 * time.Second
	}
	if o.TLSHandshakeTimeout <= 0 {
		o.TLSHandshakeTimeout = 10 * time.Second
	}
	if o.IdleConnTimeout <= 0 {
		o.IdleConnTimeout = 90 * time.Second
	}
	if o.MaxIdleConns <= 0 {
		o.MaxIdleConns = 100
	}
	if o.MaxIdleConnsPerHost <= 0 {
		o.MaxIdleConnsPerHost = 20
	}
	return o
}

// ValidateURL verifies that rawURL is a valid http/https URL and, unless
// allowPrivate is true, rejects IP literal hosts that are blocked by IsBlockedIP.
func ValidateURL(rawURL string, allowPrivate bool) (*url.URL, error) {
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || parsed == nil {
		return nil, ErrInvalidURL
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return nil, ErrInvalidURL
	}
	host := parsed.Hostname()
	if host == "" {
		return nil, ErrInvalidURL
	}
	if !allowPrivate {
		if ip, err := parseAddrRelaxed(host); err == nil {
			if IsBlockedIP(ip) {
				return nil, ErrBlockedAddress
			}
		}
	}
	return parsed, nil
}

// NewSafeTransport creates an *http.Transport with dialer-level SSRF protection.
func NewSafeTransport(opts Options) *http.Transport {
	cfg := opts.withDefaults()
	resolver := cfg.Resolver
	if resolver == nil {
		resolver = net.DefaultResolver
	}

	dialer := &net.Dialer{
		Timeout:   cfg.DialTimeout,
		KeepAlive: 30 * time.Second,
	}

	if !cfg.AllowPrivate {
		// Socket-level enforcement right before connect() closes DNS rebinding TOCTOU windows.
		dialer.Control = func(network, address string, _ syscall.RawConn) error {
			ip, err := parseHostPortAddr(address)
			if err != nil {
				return ErrBlockedAddress
			}
			if IsBlockedIP(ip) {
				return ErrBlockedAddress
			}
			return nil
		}
	}

	dialContext := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if cfg.AllowPrivate {
			return dialer.DialContext(ctx, network, addr)
		}

		host, port, err := net.SplitHostPort(addr)
		if err != nil {
			return nil, ErrBlockedAddress
		}

		// Direct IP literal check before dialing.
		if ip, parseErr := parseAddrRelaxed(host); parseErr == nil {
			if IsBlockedIP(ip) {
				return nil, ErrBlockedAddress
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(ip.Unmap().String(), port))
		}

		// Pre-dial DNS resolution: verify every resolved address is public, then
		// dial resolved IP literals directly so a second DNS lookup cannot rebind.
		ips, err := resolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, err
		}
		if len(ips) == 0 {
			return nil, ErrBlockedAddress
		}
		for _, ip := range ips {
			if IsBlockedIP(ip) {
				return nil, ErrBlockedAddress
			}
		}

		var lastErr error
		for _, ip := range ips {
			target := net.JoinHostPort(ip.Unmap().String(), port)
			conn, dialErr := dialer.DialContext(ctx, network, target)
			if dialErr == nil {
				return conn, nil
			}
			lastErr = dialErr
			if ctx.Err() != nil {
				break
			}
		}
		if lastErr == nil {
			lastErr = ErrBlockedAddress
		}
		return nil, lastErr
	}

	return &http.Transport{
		Proxy:                 nil, // Never allow env proxy to bypass SSRF dialer controls.
		DialContext:           dialContext,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          cfg.MaxIdleConns,
		MaxIdleConnsPerHost:   cfg.MaxIdleConnsPerHost,
		IdleConnTimeout:       cfg.IdleConnTimeout,
		TLSHandshakeTimeout:   cfg.TLSHandshakeTimeout,
		ResponseHeaderTimeout: cfg.ResponseHeaderTimeout,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

// NewSafeHTTPClient creates an *http.Client backed by NewSafeTransport that
// ALWAYS blocks HTTP redirects (preventing SSRF redirect bypasses and
// Authorization header leakage).
func NewSafeHTTPClient(opts Options) *http.Client {
	return &http.Client{
		Transport: NewSafeTransport(opts),
		Timeout:   opts.ClientTimeout,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return ErrRedirectBlocked
		},
	}
}

// ReadBodyLimited reads at most maxBytes from r using io.LimitReader(r, maxBytes+1).
// If the underlying stream produces more than maxBytes, ErrBodyTooLarge is returned.
func ReadBodyLimited(r io.Reader, maxBytes int64) ([]byte, error) {
	if maxBytes < 0 {
		return nil, ErrBodyTooLarge
	}
	if r == nil {
		return nil, nil
	}
	limited := io.LimitReader(r, maxBytes+1)
	data, err := io.ReadAll(limited)
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, ErrBodyTooLarge
	}
	return data, nil
}

func parseHostPortAddr(address string) (netip.Addr, error) {
	if ap, err := netip.ParseAddrPort(address); err == nil {
		return ap.Addr(), nil
	}
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return netip.Addr{}, err
	}
	return parseAddrRelaxed(host)
}

func parseAddrRelaxed(host string) (netip.Addr, error) {
	h := strings.TrimPrefix(strings.TrimSuffix(host, "]"), "[")
	if idx := strings.IndexByte(h, '%'); idx >= 0 {
		h = h[:idx]
	}
	return netip.ParseAddr(h)
}
