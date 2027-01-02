package ssrf

import (
	"bytes"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"
)

func TestIsBlockedIP(t *testing.T) {
	blocked := []string{
		"0.0.0.0",
		"0.10.20.30",
		"127.0.0.1",
		"127.255.255.254",
		"10.0.0.1",
		"10.255.255.255",
		"172.16.0.1",
		"172.31.255.254",
		"192.168.0.1",
		"192.168.1.100",
		"169.254.169.254", // AWS/GCP/Azure metadata
		"169.254.0.1",
		"100.64.0.1",      // CGNAT
		"100.100.100.200", // Alibaba Cloud metadata
		"100.127.255.254",
		"224.0.0.1", // multicast
		"240.0.0.1",
		"255.255.255.255",
		"::",
		"::1",
		"::ffff:127.0.0.1",         // IPv4-mapped IPv6 loopback
		"::ffff:10.0.0.1",          // IPv4-mapped IPv6 RFC1918
		"::ffff:169.254.169.254",   // IPv4-mapped IPv6 metadata
		"::ffff:100.64.0.1",        // IPv4-mapped IPv6 CGNAT
		"::ffff:192.168.1.1",       // IPv4-mapped IPv6 private
		"::127.0.0.1",              // IPv4-compatible IPv6 loopback
		"fc00::1",                  // IPv6 ULA
		"fd00:ec2::254",            // AWS IMDSv2 IPv6
		"fe80::1",                  // IPv6 link-local
		"ff02::1",                  // IPv6 link-local multicast
		"64:ff9b::169.254.169.254", // NAT64 to metadata
		"2002:7f00:0001::1",        // 6to4 embedding 127.0.0.1
		"2002:a9fe:a9fe::1",        // 6to4 embedding 169.254.169.254
	}

	for _, raw := range blocked {
		ip := netip.MustParseAddr(raw)
		if !IsBlockedIP(ip) {
			t.Errorf("expected IP %s to be BLOCKED, but it was allowed", raw)
		}
	}

	// Invalid zero-value Addr must also be blocked.
	if !IsBlockedIP(netip.Addr{}) {
		t.Error("expected invalid netip.Addr{} to be blocked")
	}

	allowed := []string{
		"1.1.1.1",
		"8.8.8.8",
		"93.184.216.34",
		"172.15.255.255",
		"172.32.0.1",
		"100.63.255.255",
		"100.128.0.1",
		"2606:4700:4700::1111",
		"2001:4860:4860::8888",
		"::ffff:8.8.8.8", // IPv4-mapped public IPv4 unmaps to 8.8.8.8
	}

	for _, raw := range allowed {
		ip := netip.MustParseAddr(raw)
		if IsBlockedIP(ip) {
			t.Errorf("expected public IP %s to be ALLOWED, but it was blocked", raw)
		}
	}
}

func TestSafeHTTPClient_BlocksLoopbackAndPrivateByDefault(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("secret-internal"))
	}))
	defer srv.Close()

	client := NewSafeHTTPClient(Options{
		AllowPrivate:  false,
		ClientTimeout: 2 * time.Second,
	})

	resp, err := client.Get(srv.URL)
	if err == nil {
		_ = resp.Body.Close()
		t.Fatal("expected request to loopback httptest server to be blocked")
	}
	if !errors.Is(err, ErrBlockedAddress) {
		t.Fatalf("expected ErrBlockedAddress, got %v", err)
	}
}

func TestSafeHTTPClient_BlocksIPv4MappedIPv6Dial(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	client := NewSafeHTTPClient(Options{
		AllowPrivate:  false,
		ClientTimeout: 2 * time.Second,
	})

	// Construct URL targeting [::ffff:127.0.0.1]:port.
	u, err := ValidateURL(srv.URL, true)
	if err != nil {
		t.Fatalf("parse server url: %v", err)
	}
	mappedURL := "http://[::ffff:127.0.0.1]:" + u.Port() + "/"
	resp, err := client.Get(mappedURL)
	if err == nil {
		_ = resp.Body.Close()
		t.Fatal("expected request to IPv4-mapped IPv6 loopback to be blocked")
	}
	if !errors.Is(err, ErrBlockedAddress) {
		t.Fatalf("expected ErrBlockedAddress, got %v", err)
	}
}

func TestSafeHTTPClient_AllowsPrivateWhenExplicitlyEnabledAndStillBlocksRedirects(t *testing.T) {
	var targetHit atomic.Bool
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		targetHit.Store(true)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("redirected-secret"))
	}))
	defer target.Close()

	redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ok" {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("direct-ok"))
			return
		}
		http.Redirect(w, r, target.URL, http.StatusFound)
	}))
	defer redirector.Close()

	client := NewSafeHTTPClient(Options{
		AllowPrivate:  true,
		ClientTimeout: 2 * time.Second,
	})

	// Direct request to local mock succeeds when AllowPrivate=true.
	resp, err := client.Get(redirector.URL + "/ok")
	if err != nil {
		t.Fatalf("expected direct local request to succeed with AllowPrivate=true, got %v", err)
	}
	body, err := ReadBodyLimited(resp.Body, 1024)
	_ = resp.Body.Close()
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if string(body) != "direct-ok" {
		t.Fatalf("unexpected body: %q", string(body))
	}

	// Redirect MUST be blocked even when AllowPrivate=true.
	req, _ := http.NewRequest(http.MethodGet, redirector.URL+"/redirect", nil)
	req.Header.Set("Authorization", "Bearer top-secret-key")
	resp, err = client.Do(req)
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	if !errors.Is(err, ErrRedirectBlocked) {
		t.Fatalf("expected ErrRedirectBlocked, got %v", err)
	}
	if targetHit.Load() {
		t.Fatal("redirect target was contacted despite redirect blocking")
	}
}

func TestReadBodyLimited(t *testing.T) {
	payload := bytes.Repeat([]byte("a"), 1024)

	// Exact limit passes.
	got, err := ReadBodyLimited(bytes.NewReader(payload), 1024)
	if err != nil {
		t.Fatalf("expected exact limit to pass, got %v", err)
	}
	if len(got) != 1024 {
		t.Fatalf("expected 1024 bytes, got %d", len(got))
	}

	// Exceeding limit by 1 byte returns ErrBodyTooLarge.
	_, err = ReadBodyLimited(bytes.NewReader(payload), 1023)
	if !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("expected ErrBodyTooLarge, got %v", err)
	}

	// Negative limit returns ErrBodyTooLarge.
	_, err = ReadBodyLimited(bytes.NewReader(nil), -1)
	if !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("expected ErrBodyTooLarge for negative limit, got %v", err)
	}
}

func TestValidateURL(t *testing.T) {
	if _, err := ValidateURL("file:///etc/passwd", false); !errors.Is(err, ErrInvalidURL) {
		t.Fatalf("expected ErrInvalidURL for file scheme, got %v", err)
	}
	if _, err := ValidateURL("http://169.254.169.254/latest/meta-data/", false); !errors.Is(err, ErrBlockedAddress) {
		t.Fatalf("expected ErrBlockedAddress for metadata IP, got %v", err)
	}
	if _, err := ValidateURL("http://127.0.0.1:18765", true); err != nil {
		t.Fatalf("expected loopback allowed when allowPrivate=true, got %v", err)
	}
	if _, err := ValidateURL("https://api.openai.com/v1/chat/completions", false); err != nil {
		t.Fatalf("expected public HTTPS URL allowed, got %v", err)
	}
}
