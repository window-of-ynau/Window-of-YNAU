package kb

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

type leaseAuditRecord struct {
	userID     string
	packID     string
	keyVersion int
	expiresAt  time.Time
}

type memoryRepo struct {
	mu      sync.Mutex
	packs   map[string]PackRecord
	entries map[string]map[string]Entry // packID -> entryID -> Entry
	leases  []leaseAuditRecord
}

func newMemoryRepo() *memoryRepo {
	return &memoryRepo{
		packs:   make(map[string]PackRecord),
		entries: make(map[string]map[string]Entry),
	}
}

func (m *memoryRepo) ListActivePacks(_ context.Context) ([]PackRecord, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]PackRecord, 0, len(m.packs))
	for _, p := range m.packs {
		if p.Active {
			out = append(out, p)
		}
	}
	return out, nil
}

func (m *memoryRepo) GetPack(_ context.Context, packID string) (*PackRecord, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.packs[packID]
	if !ok {
		return nil, ErrPackNotFound
	}
	cp := p
	cp.DEKWrapped = append([]byte(nil), p.DEKWrapped...)
	return &cp, nil
}

func (m *memoryRepo) UpsertPack(_ context.Context, pack PackRecord) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	cp := pack
	cp.DEKWrapped = append([]byte(nil), pack.DEKWrapped...)
	m.packs[pack.PackID] = cp
	return nil
}

func (m *memoryRepo) UpsertEntries(_ context.Context, packID string, entries []Entry) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.entries[packID] == nil {
		m.entries[packID] = make(map[string]Entry)
	}
	for _, e := range entries {
		m.entries[packID][e.EntryID] = e
	}
	return nil
}

func (m *memoryRepo) GetDiffEntries(_ context.Context, packID string, sinceVersion int64) ([]Entry, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	byID := m.entries[packID]
	var out []Entry
	for _, e := range byID {
		if e.Version > sinceVersion {
			out = append(out, e)
		}
	}
	return out, nil
}

func (m *memoryRepo) RecordLease(_ context.Context, userID, packID string, keyVersion int, expiresAt time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.leases = append(m.leases, leaseAuditRecord{
		userID:     userID,
		packID:     packID,
		keyVersion: keyVersion,
		expiresAt:  expiresAt,
	})
	return nil
}

type staticEntitlements struct {
	active map[string]bool
}

func (s staticEntitlements) HasActiveEntitlement(_ context.Context, userID string) (bool, error) {
	return s.active[userID], nil
}

func TestCanonicalDiffBytes_ExactSpecAndOrderIndependence(t *testing.T) {
	e1 := Entry{
		EntryID:   "rule-002",
		Version:   2,
		Category:  "rules",
		Title:     "学籍管理",
		Content:   "正文 B",
		SourceRef: "doc://2",
		Tags:      "学籍,教务",
		Deleted:   false,
	}
	e2 := Entry{
		EntryID:   "rule-001",
		Version:   2,
		Category:  "rules",
		Title:     "考勤规定",
		Content:   "正文 A",
		SourceRef: "doc://1",
		Tags:      "考勤",
		Deleted:   true,
	}
	e3 := Entry{
		EntryID:   "rule-000",
		Version:   1,
		Category:  "general",
		Title:     "简介",
		Content:   "内容",
		SourceRef: "",
		Tags:      "",
		Deleted:   false,
	}

	// Regardless of input slice order, CanonicalDiffBytes MUST sort by (Version ASC, EntryID ASC).
	c1 := CanonicalDiffBytes("ynau-core", 0, 2, 1, []Entry{e1, e2, e3})
	c2 := CanonicalDiffBytes("ynau-core", 0, 2, 1, []Entry{e3, e2, e1})
	if !bytes.Equal(c1, c2) {
		t.Fatalf("canonical bytes must be order-independent:\nc1=%s\nc2=%s", c1, c2)
	}

	lines := strings.Split(string(c1), "\n")
	if len(lines) != 5 {
		t.Fatalf("expected 5 lines (header + meta + 3 hashes), got %d: %q", len(lines), string(c1))
	}
	if lines[0] != "yunong-kb-diff-v1" {
		t.Fatalf("line 0 = %q, want yunong-kb-diff-v1", lines[0])
	}
	if lines[1] != "ynau-core|0|2|1|3" {
		t.Fatalf("line 1 = %q, want ynau-core|0|2|1|3", lines[1])
	}

	// Independently recompute expected SHA-256 for e2 (second sorted entry: version=2, entry_id=rule-001, deleted=true -> "1").
	rawE2 := "rule-001\x002\x00rules\x00考勤规定\x00正文 A\x00doc://1\x00考勤\x001"
	sumE2 := sha256.Sum256([]byte(rawE2))
	wantHexE2 := hex.EncodeToString(sumE2[:])
	if lines[3] != wantHexE2 {
		t.Fatalf("entry hash mismatch:\ngot  %s\nwant %s", lines[3], wantHexE2)
	}
}

func TestEd25519SignVerifyAndTamperRejection(t *testing.T) {
	pub, priv, err := GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("generate keypair: %v", err)
	}
	otherPub, _, err := GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("generate other keypair: %v", err)
	}

	entries := []Entry{{
		EntryID: "e1",
		Version: 1,
		Title:   "Title",
		Content: "Original content",
	}}
	msg := CanonicalDiffBytes("pack-a", 0, 1, 1, entries)
	sig := SignDiff(priv, msg)

	if !VerifyDiff(pub, msg, sig) {
		t.Fatal("valid signature failed verification")
	}

	// Tampering content must reject.
	tamperedEntries := slices.Clone(entries)
	tamperedEntries[0].Content = "Tampered content"
	tamperedMsg := CanonicalDiffBytes("pack-a", 0, 1, 1, tamperedEntries)
	if VerifyDiff(pub, tamperedMsg, sig) {
		t.Fatal("tampered content unexpectedly passed verification")
	}

	// Tampering key_version or latest_version must reject.
	if VerifyDiff(pub, CanonicalDiffBytes("pack-a", 0, 2, 1, entries), sig) {
		t.Fatal("tampered latestVersion unexpectedly passed verification")
	}
	if VerifyDiff(pub, CanonicalDiffBytes("pack-a", 0, 1, 2, entries), sig) {
		t.Fatal("tampered keyVersion unexpectedly passed verification")
	}

	// Wrong public key or corrupted base64 must reject.
	if VerifyDiff(otherPub, msg, sig) {
		t.Fatal("wrong public key unexpectedly passed verification")
	}
	if VerifyDiff(pub, msg, "not-valid-base64!!!") {
		t.Fatal("malformed base64 unexpectedly passed verification")
	}
	if VerifyDiff(ed25519.PublicKey("short"), msg, sig) {
		t.Fatal("short public key unexpectedly passed verification")
	}
}

func TestWrapUnwrapDEK(t *testing.T) {
	kek := bytes.Repeat([]byte{0x42}, KEKSize)
	wrongKEK := bytes.Repeat([]byte{0x43}, KEKSize)

	dek, err := GenerateDEK()
	if err != nil {
		t.Fatalf("GenerateDEK: %v", err)
	}
	if len(dek) != DEKSize {
		t.Fatalf("expected 32B DEK, got %d", len(dek))
	}

	wrapped1, err := WrapDEK(kek, dek)
	if err != nil {
		t.Fatalf("WrapDEK 1: %v", err)
	}
	wrapped2, err := WrapDEK(kek, dek)
	if err != nil {
		t.Fatalf("WrapDEK 2: %v", err)
	}
	// Fresh 12-byte random nonce means two wrappings of the same DEK must differ.
	if bytes.Equal(wrapped1, wrapped2) {
		t.Fatal("WrapDEK produced identical ciphertext twice; nonce must be random")
	}

	unwrapped, err := UnwrapDEK(kek, wrapped1)
	if err != nil {
		t.Fatalf("UnwrapDEK: %v", err)
	}
	if !bytes.Equal(unwrapped, dek) {
		t.Fatal("unwrapped DEK does not match original DEK")
	}

	// Wrong KEK fails GCM authentication.
	if _, err := UnwrapDEK(wrongKEK, wrapped1); !errors.Is(err, ErrInvalidWrappedDEK) {
		t.Fatalf("expected ErrInvalidWrappedDEK with wrong KEK, got %v", err)
	}

	// Tampered ciphertext fails GCM authentication.
	tampered := append([]byte(nil), wrapped1...)
	tampered[len(tampered)-1] ^= 0xff
	if _, err := UnwrapDEK(kek, tampered); !errors.Is(err, ErrInvalidWrappedDEK) {
		t.Fatalf("expected ErrInvalidWrappedDEK for tampered ciphertext, got %v", err)
	}

	// Invalid key lengths rejected.
	if _, err := WrapDEK([]byte("short"), dek); !errors.Is(err, ErrInvalidKEK) {
		t.Fatalf("expected ErrInvalidKEK, got %v", err)
	}
	if _, err := WrapDEK(kek, []byte("short")); !errors.Is(err, ErrInvalidDEK) {
		t.Fatalf("expected ErrInvalidDEK, got %v", err)
	}
}

func TestService_EndToEndPublishListDiffLeaseAndEntitlements(t *testing.T) {
	repo := newMemoryRepo()
	ent := staticEntitlements{active: map[string]bool{
		"user-paid":    true,
		"user-expired": false,
	}}
	kek := bytes.Repeat([]byte{0xA5}, KEKSize)
	pub, priv, err := GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("keygen: %v", err)
	}
	fixedNow := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	svc, err := NewService(repo, ent, Config{
		KEK:        kek,
		SigningKey: priv,
		LeaseTTL:   10 * time.Hour, // below 24h -> must clamp to 24h
		Now:        func() time.Time { return fixedNow },
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	if svc.LeaseTTL() != MinLeaseTTL {
		t.Fatalf("expected LeaseTTL clamped to 24h, got %v", svc.LeaseTTL())
	}

	// Check upper clamping (100h -> 72h) and default (0 -> 48h).
	svcHigh, err := NewService(repo, ent, Config{KEK: kek, SigningKey: priv, LeaseTTL: 100 * time.Hour})
	if err != nil || svcHigh.LeaseTTL() != MaxLeaseTTL {
		t.Fatalf("expected LeaseTTL clamped to 72h, got %v (err=%v)", svcHigh.LeaseTTL(), err)
	}
	svcDef, err := NewService(repo, ent, Config{KEK: kek, SigningKey: priv})
	if err != nil || svcDef.LeaseTTL() != DefaultLeaseTTL {
		t.Fatalf("expected default LeaseTTL 48h, got %v (err=%v)", svcDef.LeaseTTL(), err)
	}

	ctx := context.Background()

	// 1. Publish v1 of pack "ynau-campus".
	pubRes1, err := svc.PublishEntries(ctx, "ynau-campus", "云农校园百科", "校规与选课指南", "ynau", []PublishEntryInput{
		{EntryID: "e-1", Category: "policy", Title: "选课规则", Content: "第 1 周开放选课"},
		{EntryID: "e-2", Category: "policy", Title: "图书馆时间", Content: "08:00-22:00"},
	})
	if err != nil {
		t.Fatalf("PublishEntries v1: %v", err)
	}
	if pubRes1.Version != 1 || pubRes1.KeyVersion != 1 || pubRes1.EntriesCount != 2 {
		t.Fatalf("unexpected pubRes1: %+v", pubRes1)
	}

	// 2. Publish v2 with tombstone delete for e-2 + new entry e-3.
	pubRes2, err := svc.PublishEntries(ctx, "ynau-campus", "", "", "", []PublishEntryInput{
		{EntryID: "e-2", Deleted: true},
		{EntryID: "e-3", Category: "exam", Title: "缓考申请", Content: "需教务处审批"},
	})
	if err != nil {
		t.Fatalf("PublishEntries v2: %v", err)
	}
	if pubRes2.Version != 2 || pubRes2.EntriesCount != 2 {
		t.Fatalf("unexpected pubRes2: %+v", pubRes2)
	}

	// 3. ListPacks must return pack catalog WITHOUT any DEK material.
	packs, err := svc.ListPacks(ctx)
	if err != nil {
		t.Fatalf("ListPacks: %v", err)
	}
	if len(packs) != 1 || packs[0].CurrentVersion != 2 || packs[0].PackID != "ynau-campus" {
		t.Fatalf("unexpected ListPacks: %+v", packs)
	}
	rawJSON, _ := json.Marshal(packs)
	if strings.Contains(strings.ToLower(string(rawJSON)), "dek") {
		t.Fatalf("ListPacks JSON must never contain DEK fields: %s", rawJSON)
	}

	// 4. Entitlement enforcement: expired user gets ErrEntitlementExpired on GetDiff and IssueLease.
	if _, err := svc.GetDiff(ctx, "user-expired", "ynau-campus", 0); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("expected ErrEntitlementExpired on GetDiff, got %v", err)
	}
	if _, err := svc.IssueLease(ctx, "user-expired", "ynau-campus"); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("expected ErrEntitlementExpired on IssueLease, got %v", err)
	}

	// 5. Paid user gets signed incremental diff sinceVersion=1 (only v2 entries: e-2 tombstone, e-3).
	diff, err := svc.GetDiff(ctx, "user-paid", "ynau-campus", 1)
	if err != nil {
		t.Fatalf("GetDiff: %v", err)
	}
	if diff.FromVersion != 1 || diff.LatestVersion != 2 || len(diff.Entries) != 2 {
		t.Fatalf("unexpected diff metadata/count: %+v", diff)
	}
	if diff.Entries[0].EntryID != "e-2" || !diff.Entries[0].Deleted || diff.Entries[1].EntryID != "e-3" {
		t.Fatalf("unexpected diff entries order/tombstone: %+v", diff.Entries)
	}

	// Verify Ed25519 signature using the public key returned in DiffResponse.
	decodedPub, err := DecodePublicKey(diff.SigningPubKey)
	if err != nil {
		t.Fatalf("DecodePublicKey: %v", err)
	}
	if !bytes.Equal(decodedPub, pub) {
		t.Fatal("returned signing_pubkey does not match service public key")
	}
	canonical := CanonicalDiffBytes(diff.PackID, diff.FromVersion, diff.LatestVersion, diff.KeyVersion, diff.Entries)
	if !VerifyDiff(decodedPub, canonical, diff.Signature) {
		t.Fatal("GetDiff signature failed Ed25519 verification")
	}

	// 6. Paid user requests DEK lease -> valid 32B DEK, 24h TTL, recorded in kb_leases audit.
	lease, err := svc.IssueLease(ctx, "user-paid", "ynau-campus")
	if err != nil {
		t.Fatalf("IssueLease: %v", err)
	}
	if lease.PackID != "ynau-campus" || lease.KeyVersion != 1 || lease.TTLHours != 24 {
		t.Fatalf("unexpected lease response: %+v", lease)
	}
	if !lease.LeaseExpiresAt.Equal(fixedNow.Add(24 * time.Hour)) {
		t.Fatalf("lease_expires_at = %v, want %v", lease.LeaseExpiresAt, fixedNow.Add(24*time.Hour))
	}
	dekBytes, err := base64.StdEncoding.DecodeString(lease.DEKB64)
	if err != nil || len(dekBytes) != DEKSize {
		t.Fatalf("expected valid 32-byte base64 DEK, got len=%d err=%v", len(dekBytes), err)
	}
	if len(repo.leases) != 1 || repo.leases[0].userID != "user-paid" || repo.leases[0].packID != "ynau-campus" {
		t.Fatalf("expected 1 lease audit record, got %+v", repo.leases)
	}

	// 7. Missing pack and inactive pack handling.
	if _, err := svc.GetDiff(ctx, "user-paid", "nonexistent", 0); !errors.Is(err, ErrPackNotFound) {
		t.Fatalf("expected ErrPackNotFound, got %v", err)
	}
	if _, err := svc.IssueLease(ctx, "user-paid", "nonexistent"); !errors.Is(err, ErrPackNotFound) {
		t.Fatalf("expected ErrPackNotFound on IssueLease, got %v", err)
	}

	// Deactivate pack and verify both GetDiff and IssueLease reject with ErrPackInactive.
	recPack, _ := repo.GetPack(ctx, "ynau-campus")
	recPack.Active = false
	_ = repo.UpsertPack(ctx, *recPack)
	if _, err := svc.GetDiff(ctx, "user-paid", "ynau-campus", 0); !errors.Is(err, ErrPackInactive) {
		t.Fatalf("expected ErrPackInactive on GetDiff, got %v", err)
	}
	if _, err := svc.IssueLease(ctx, "user-paid", "ynau-campus"); !errors.Is(err, ErrPackInactive) {
		t.Fatalf("expected ErrPackInactive on IssueLease, got %v", err)
	}
	if activePacks, err := svc.ListPacks(ctx); err != nil || len(activePacks) != 0 {
		t.Fatalf("expected 0 active packs after deactivation, got %d (err=%v)", len(activePacks), err)
	}
}
