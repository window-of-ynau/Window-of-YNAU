package ssrf

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"
)

type errReader struct {
	err error
}

func (e errReader) Read(_ []byte) (int, error) {
	return 0, e.err
}

// startFakeDNSServer launches a minimal in-process UDP DNS responder that answers
// A (type 1) or AAAA (type 28) queries with the supplied IP address.
func startFakeDNSServer(t *testing.T, answerIP netip.Addr) *net.Resolver {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	t.Cleanup(func() { _ = pc.Close() })

	go func() {
		buf := make([]byte, 512)
		for {
			n, addr, readErr := pc.ReadFrom(buf)
			if readErr != nil {
				return
			}
			if n < 12 {
				continue
			}
			// Walk the QNAME starting at byte 12.
			idx := 12
			for idx < n && buf[idx] != 0 {
				idx += int(buf[idx]) + 1
			}
			if idx+5 > n {
				continue
			}
			qEnd := idx + 5 // includes 0x00 + QTYPE(2) + QCLASS(2)
			qType := binary.BigEndian.Uint16(buf[idx+1 : idx+3])

			resp := make([]byte, 0, qEnd+32)
			resp = append(resp, buf[0], buf[1], 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
			resp = append(resp, buf[12:qEnd]...)

			var rdata []byte
			if qType == 1 && answerIP.Is4() {
				a4 := answerIP.As4()
				rdata = a4[:]
			} else if qType == 28 && answerIP.Is6() {
				a16 := answerIP.As16()
				rdata = a16[:]
			}

			if len(rdata) > 0 {
				resp[7] = 1 // ANCOUNT = 1
				resp = append(resp, 0xC0, 0x0C)
				resp = binary.BigEndian.AppendUint16(resp, qType)
				resp = binary.BigEndian.AppendUint16(resp, 1) // IN
				resp = binary.BigEndian.AppendUint32(resp, 60)
				resp = binary.BigEndian.AppendUint16(resp, uint16(len(rdata)))
				resp = append(resp, rdata...)
			}
			_, _ = pc.WriteTo(resp, addr)
		}
	}()

	dnsAddr := pc.LocalAddr().String()
	return &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "udp", dnsAddr)
		},
	}
}

func TestSafeTransport_BlocksDirectPrivateRanges(t *testing.T) {
	tr := NewSafeTransport(Options{
		AllowPrivate: false,
		DialTimeout:  200 * time.Millisecond,
	})
	defer tr.CloseIdleConnections()

	targets := []string{
		"127.0.0.1:80",
		"[::1]:80",
		"[::ffff:127.0.0.1]:80",
		"100.64.0.1:80",
		"100.100.100.200:80",
		"169.254.169.254:80",
		"10.0.0.1:443",
		"172.16.0.1:443",
		"192.168.1.1:443",
		"0.0.0.0:80",
		"[fd00:ec2::254]:80",
	}

	for _, addr := range targets {
		conn, err := tr.DialContext(context.Background(), "tcp", addr)
		if conn != nil {
			_ = conn.Close()
		}
		if !errors.Is(err, ErrBlockedAddress) {
			t.Errorf("DialContext(%q) = %v, want ErrBlockedAddress", addr, err)
		}
	}

	// Malformed host:port also returns ErrBlockedAddress.
	if _, err := tr.DialContext(context.Background(), "tcp", "no-port"); !errors.Is(err, ErrBlockedAddress) {
		t.Fatalf("DialContext(no-port) = %v, want ErrBlockedAddress", err)
	}
}

func TestSafeTransport_BlocksDNSResolvedPrivateAndRedirect(t *testing.T) {
	cases := []struct {
		name string
		ip   string
	}{
		{"loopback", "127.0.0.1"},
		{"cgnat", "100.64.0.1"},
		{"link-local-imds", "169.254.169.254"},
		{"ipv4-mapped-v6", "::ffff:127.0.0.1"},
		{"ula-v6", "fc00::1"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			resolver := startFakeDNSServer(t, netip.MustParseAddr(tc.ip))
			client := NewSafeHTTPClient(Options{
				AllowPrivate:  false,
				DialTimeout:   time.Second,
				ClientTimeout: time.Second,
				Resolver:      resolver,
			})
			resp, err := client.Get("http://rebind.internal.test/secret")
			if resp != nil && resp.Body != nil {
				_ = resp.Body.Close()
			}
			if !errors.Is(err, ErrBlockedAddress) {
				t.Fatalf("DNS->%s expected ErrBlockedAddress, got %v", tc.ip, err)
			}
		})
	}

	// Redirect to private IP is blocked by NewSafeHTTPClient before dialing redirect target.
	var imdsHit atomic.Bool
	fakeIMDS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		imdsHit.Store(true)
		w.WriteHeader(http.StatusOK)
	}))
	defer fakeIMDS.Close()

	redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Redirect(w, &http.Request{}, fakeIMDS.URL+"/latest/meta-data", http.StatusFound)
	}))
	defer redirector.Close()

	client := NewSafeHTTPClient(Options{AllowPrivate: true, ClientTimeout: time.Second})
	resp, err := client.Get(redirector.URL)
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	if !errors.Is(err, ErrRedirectBlocked) {
		t.Fatalf("redirect expected ErrRedirectBlocked, got %v", err)
	}
	if imdsHit.Load() {
		t.Fatal("redirect target must never be hit")
	}
}

func TestReadBodyLimited_Boundaries(t *testing.T) {
	// nil reader -> (nil, nil)
	data, err := ReadBodyLimited(nil, 10)
	if err != nil || data != nil {
		t.Fatalf("ReadBodyLimited(nil, 10) = (%v, %v), want (nil, nil)", data, err)
	}

	// maxBytes == 0 with empty reader succeeds; 1 byte overflows.
	data, err = ReadBodyLimited(bytes.NewReader(nil), 0)
	if err != nil || len(data) != 0 {
		t.Fatalf("ReadBodyLimited(empty, 0) = (%v, %v), want ([], nil)", data, err)
	}
	if _, err := ReadBodyLimited(bytes.NewReader([]byte("x")), 0); !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("ReadBodyLimited(1B, 0) = %v, want ErrBodyTooLarge", err)
	}

	// Exact boundary passes; +1 overflows.
	payload := []byte("exact-10-b")
	got, err := ReadBodyLimited(bytes.NewReader(payload), int64(len(payload)))
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("exact ReadBodyLimited failed: got=%q err=%v", got, err)
	}
	if _, err := ReadBodyLimited(bytes.NewReader(append(payload, '!')), int64(len(payload))); !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("overflow ReadBodyLimited = %v, want ErrBodyTooLarge", err)
	}

	// Underlying reader error propagates.
	boom := errors.New("read failed")
	if _, err := ReadBodyLimited(errReader{err: boom}, 100); !errors.Is(err, boom) {
		t.Fatalf("errReader expected %v, got %v", boom, err)
	}
}

func TestParseHostPortAddrAndParseAddrRelaxed(t *testing.T) {
	addr, err := parseHostPortAddr("127.0.0.1:8080")
	if err != nil || addr != netip.MustParseAddr("127.0.0.1") {
		t.Fatalf("parseHostPortAddr IPv4 = (%v, %v)", addr, err)
	}

	addr, err = parseHostPortAddr("[::ffff:127.0.0.1]:443")
	if err != nil || !IsBlockedIP(addr) {
		t.Fatalf("parseHostPortAddr mapped IPv6 = (%v, %v)", addr, err)
	}

	addr, err = parseHostPortAddr("[fe80::1%eth0]:80")
	if err != nil || !IsBlockedIP(addr) || addr.Unmap().WithZone("") != netip.MustParseAddr("fe80::1") {
		t.Fatalf("parseHostPortAddr zoned IPv6 = (%v, %v)", addr, err)
	}

	if _, err := parseHostPortAddr("missing-port"); err == nil {
		t.Fatal("expected parseHostPortAddr error for missing port")
	}
	if _, err := parseHostPortAddr("not-an-ip:80"); err == nil {
		t.Fatal("expected parseHostPortAddr error for non-IP host")
	}

	if got, err := parseAddrRelaxed("[::1%lo0]"); err != nil || got != netip.MustParseAddr("::1") {
		t.Fatalf("parseAddrRelaxed zoned = (%v, %v)", got, err)
	}
	if _, err := parseAddrRelaxed("example.com"); err == nil {
		t.Fatal("expected parseAddrRelaxed to reject hostname")
	}
}

func TestValidateURL_InvalidSchemesAndHosts(t *testing.T) {
	invalid := []string{
		"",
		"   ",
		"://missing-scheme",
		"ftp://1.1.1.1/file",
		"gopher://127.0.0.1:70/_",
		"javascript:alert(1)",
		"http:///no-host",
		"https://",
	}
	for _, raw := range invalid {
		if _, err := ValidateURL(raw, false); !errors.Is(err, ErrInvalidURL) {
			t.Errorf("ValidateURL(%q) = %v, want ErrInvalidURL", raw, err)
		}
	}

	blocked := []string{
		"http://[::ffff:127.0.0.1]/admin",
		"http://100.64.0.1/status",
		"http://10.0.0.5/internal",
		"http://172.16.1.1/internal",
		"http://192.168.0.1/internal",
		"http://[fd00:ec2::254]/latest",
	}
	for _, raw := range blocked {
		if _, err := ValidateURL(raw, false); !errors.Is(err, ErrBlockedAddress) {
			t.Errorf("ValidateURL(%q, false) = %v, want ErrBlockedAddress", raw, err)
		}
	}

	if u, err := ValidateURL("  HTTP://1.1.1.1/v1  ", false); err != nil || u.Scheme != "http" {
		t.Fatalf("ValidateURL uppercase scheme failed: (%v, %v)", u, err)
	}
}
