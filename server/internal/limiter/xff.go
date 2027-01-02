package limiter

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
)

// ExtractClientIP determines the real client IP from r.
// X-Forwarded-For is ONLY inspected when r.RemoteAddr falls inside trusted CIDRs,
// and is walked rightmost-to-leftmost to return the rightmost untrusted valid IP
// (closes audit P0 leftmost-XFF spoofing).
func ExtractClientIP(r *http.Request, trusted []netip.Prefix) netip.Addr {
	if r == nil {
		return netip.Addr{}
	}
	peer := parseRemoteAddr(r.RemoteAddr)
	if !peer.IsValid() {
		return netip.Addr{}
	}
	if !isTrustedAddr(peer, trusted) {
		return peer
	}

	headers := r.Header.Values("X-Forwarded-For")
	if len(headers) == 0 {
		return peer
	}

	var hops []string
	for _, h := range headers {
		for _, part := range strings.Split(h, ",") {
			hops = append(hops, strings.TrimSpace(part))
		}
	}

	var leftmostTrusted netip.Addr
	for i := len(hops) - 1; i >= 0; i-- {
		raw := hops[i]
		if raw == "" {
			continue
		}
		addr, err := netip.ParseAddr(raw)
		if err != nil {
			// Stop at malformed hop; never trust entries to the left of garbage.
			if leftmostTrusted.IsValid() {
				return leftmostTrusted
			}
			return peer
		}
		addr = addr.Unmap()
		if !isTrustedAddr(addr, trusted) {
			return addr
		}
		leftmostTrusted = addr
	}

	if leftmostTrusted.IsValid() {
		return leftmostTrusted
	}
	return peer
}

func parseRemoteAddr(remoteAddr string) netip.Addr {
	s := strings.TrimSpace(remoteAddr)
	if s == "" {
		return netip.Addr{}
	}
	if host, _, err := net.SplitHostPort(s); err == nil {
		s = host
	}
	addr, err := netip.ParseAddr(s)
	if err != nil {
		return netip.Addr{}
	}
	return addr.Unmap()
}

func isTrustedAddr(addr netip.Addr, trusted []netip.Prefix) bool {
	if !addr.IsValid() || len(trusted) == 0 {
		return false
	}
	unmapped := addr.Unmap()
	for _, pfx := range trusted {
		if pfx.Contains(unmapped) || pfx.Contains(addr) {
			return true
		}
	}
	return false
}
