package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func captureStdout(t *testing.T, fn func() error) (string, error) {
	t.Helper()
	old := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	os.Stdout = w

	var buf bytes.Buffer
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(&buf, r)
		close(done)
	}()

	fnErr := fn()
	_ = w.Close()
	os.Stdout = old
	<-done
	_ = r.Close()
	return buf.String(), fnErr
}

func captureStderr(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stderr
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	os.Stderr = w

	var buf bytes.Buffer
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(&buf, r)
		close(done)
	}()

	fn()
	_ = w.Close()
	os.Stderr = old
	<-done
	_ = r.Close()
	return buf.String()
}

func TestPrintUsage(t *testing.T) {
	out := captureStderr(t, printUsage)
	for _, want := range []string{"keygen", "invite-create", "redeem-create", "user-disable", "kb-publish"} {
		if !strings.Contains(out, want) {
			t.Errorf("printUsage output missing %q: %s", want, out)
		}
	}
}

func TestResolveDBURL(t *testing.T) {
	t.Setenv("DATABASE_URL", "postgres://env:pw@localhost:5432/db")

	got, err := resolveDBURL("  postgres://flag:pw@localhost:5432/db  ")
	if err != nil || got != "postgres://flag:pw@localhost:5432/db" {
		t.Fatalf("explicit flag failed: got=(%q, %v)", got, err)
	}

	got, err = resolveDBURL("   ")
	if err != nil || got != "postgres://env:pw@localhost:5432/db" {
		t.Fatalf("env fallback failed: got=(%q, %v)", got, err)
	}

	t.Setenv("DATABASE_URL", "   ")
	if _, err := resolveDBURL(""); err == nil || !strings.Contains(err.Error(), "--db or DATABASE_URL is required") {
		t.Fatalf("expected missing db error, got %v", err)
	}
}

func TestRandomHex(t *testing.T) {
	zero, err := randomHex(0)
	if err != nil || zero != "" {
		t.Fatalf("randomHex(0) = (%q, %v), want (\"\", nil)", zero, err)
	}

	a, err := randomHex(8)
	if err != nil {
		t.Fatalf("randomHex(8): %v", err)
	}
	b, err := randomHex(8)
	if err != nil {
		t.Fatalf("randomHex(8) second: %v", err)
	}
	if len(a) != 16 || len(b) != 16 {
		t.Fatalf("unexpected hex lengths: %d, %d", len(a), len(b))
	}
	if _, err := hex.DecodeString(a); err != nil {
		t.Fatalf("invalid hex %q: %v", a, err)
	}
	if a == b {
		t.Fatalf("two 8-byte randomHex calls collided: %q", a)
	}
}

func TestRunKeygen(t *testing.T) {
	out, err := captureStdout(t, func() error {
		return runKeygen(nil)
	})
	if err != nil {
		t.Fatalf("runKeygen: %v", err)
	}

	var masterHex, privB64, pubB64 string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		line = strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(line, "export KB_MASTER_KEY="):
			masterHex = strings.TrimPrefix(line, "export KB_MASTER_KEY=")
		case strings.HasPrefix(line, "export KB_SIGNING_PRIVATE_KEY="):
			privB64 = strings.TrimPrefix(line, "export KB_SIGNING_PRIVATE_KEY=")
		case strings.HasPrefix(line, "# KB_SIGNING_PUBLIC_KEY="):
			pubB64 = strings.TrimPrefix(line, "# KB_SIGNING_PUBLIC_KEY=")
		}
	}

	master, err := hex.DecodeString(masterHex)
	if err != nil || len(master) != kb.KEKSize {
		t.Fatalf("invalid KB_MASTER_KEY %q: len=%d err=%v", masterHex, len(master), err)
	}
	seed, err := base64.StdEncoding.DecodeString(privB64)
	if err != nil || len(seed) != ed25519.SeedSize {
		t.Fatalf("invalid KB_SIGNING_PRIVATE_KEY %q: len=%d err=%v", privB64, len(seed), err)
	}
	pub, err := kb.DecodePublicKey(pubB64)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		t.Fatalf("invalid KB_SIGNING_PUBLIC_KEY %q: err=%v", pubB64, err)
	}
	derivedPub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	if !bytes.Equal(pub, derivedPub) {
		t.Fatal("generated public key does not match private seed")
	}

	if err := runKeygen([]string{"--unknown-flag"}); err == nil {
		t.Fatal("expected flag parse error for unknown flag")
	}
}

func TestRunInviteCreate_FlagValidation(t *testing.T) {
	t.Setenv("DATABASE_URL", "")

	cases := []struct {
		name    string
		args    []string
		wantErr string
	}{
		{"unknown flag", []string{"--nope"}, "flag provided but not defined"},
		{"count zero", []string{"--count=0"}, "--count must be in 1..5000"},
		{"count negative", []string{"--count=-2"}, "--count must be in 1..5000"},
		{"count over max", []string{"--count=5001"}, "--count must be in 1..5000"},
		{"max-uses zero", []string{"--count=1", "--max-uses=0"}, "--max-uses must be >= 1"},
		{"missing db", []string{"--count=1", "--max-uses=1"}, "--db or DATABASE_URL is required"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := runInviteCreate(tc.args)
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("runInviteCreate(%v) = %v, want substring %q", tc.args, err, tc.wantErr)
			}
		})
	}
}

func TestRunRedeemCreate_FlagValidation(t *testing.T) {
	t.Setenv("DATABASE_URL", "")

	cases := []struct {
		name    string
		args    []string
		wantErr string
	}{
		{"unknown flag", []string{"--nope"}, "flag provided but not defined"},
		{"count zero", []string{"--count=0"}, "--count must be in 1..5000"},
		{"count over max", []string{"--count=5001"}, "--count must be in 1..5000"},
		{"days zero", []string{"--count=1", "--days=0"}, "--days must be >= 1"},
		{"days negative", []string{"--count=1", "--days=-1"}, "--days must be >= 1"},
		{"missing db", []string{"--count=1", "--days=30"}, "--db or DATABASE_URL is required"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := runRedeemCreate(tc.args)
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("runRedeemCreate(%v) = %v, want substring %q", tc.args, err, tc.wantErr)
			}
		})
	}
}

func TestRunUserDisable_FlagValidation(t *testing.T) {
	t.Setenv("DATABASE_URL", "")

	cases := []struct {
		name    string
		args    []string
		wantErr string
	}{
		{"unknown flag", []string{"--nope"}, "flag provided but not defined"},
		{"missing user-id", []string{}, "--user-id is required"},
		{"whitespace user-id", []string{"--user-id=   "}, "--user-id is required"},
		{"missing db", []string{"--user-id=00000000-0000-0000-0000-000000000001"}, "--db or DATABASE_URL is required"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := runUserDisable(tc.args)
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("runUserDisable(%v) = %v, want substring %q", tc.args, err, tc.wantErr)
			}
		})
	}
}

func TestRunKBPublish_FlagAndEnvValidation(t *testing.T) {
	dir := t.TempDir()
	validFile := filepath.Join(dir, "entries.json")
	entries := []kb.PublishEntryInput{
		{EntryID: "e1", Category: "rules", Title: "Title", Content: "Body"},
	}
	raw, _ := json.Marshal(entries)
	if err := os.WriteFile(validFile, raw, 0o600); err != nil {
		t.Fatalf("write valid entries file: %v", err)
	}

	badJSONFile := filepath.Join(dir, "bad.json")
	if err := os.WriteFile(badJSONFile, []byte("{not-json"), 0o600); err != nil {
		t.Fatalf("write bad json file: %v", err)
	}

	validMasterHex := strings.Repeat("42", 32)
	_, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("GenerateSigningKeyPair: %v", err)
	}
	validPrivB64 := base64.StdEncoding.EncodeToString(priv.Seed())

	t.Run("flag and file errors", func(t *testing.T) {
		t.Setenv("DATABASE_URL", "")
		cases := []struct {
			name    string
			args    []string
			wantErr string
		}{
			{"unknown flag", []string{"--nope"}, "flag provided but not defined"},
			{"missing pack-id", []string{"--file=" + validFile}, "--pack-id is required"},
			{"missing file", []string{"--pack-id=p1"}, "--file is required"},
			{"file not found", []string{"--pack-id=p1", "--file=" + filepath.Join(dir, "missing.json")}, "read entries file"},
			{"invalid json", []string{"--pack-id=p1", "--file=" + badJSONFile}, "parse entries JSON"},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				err := runKBPublish(tc.args)
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("runKBPublish(%v) = %v, want %q", tc.args, err, tc.wantErr)
				}
			})
		}
	})

	t.Run("bad master key env", func(t *testing.T) {
		t.Setenv("KB_MASTER_KEY", "not-valid-hex")
		t.Setenv("KB_SIGNING_PRIVATE_KEY", "")
		err := runKBPublish([]string{"--pack-id=p1", "--file=" + validFile})
		if err == nil || !strings.Contains(err.Error(), "load KB crypto env") {
			t.Fatalf("expected load KB crypto env error, got %v", err)
		}
	})

	t.Run("missing master key", func(t *testing.T) {
		t.Setenv("KB_MASTER_KEY", "")
		t.Setenv("KB_SIGNING_PRIVATE_KEY", "")
		err := runKBPublish([]string{"--pack-id=p1", "--file=" + validFile})
		if err == nil || !strings.Contains(err.Error(), "KB_MASTER_KEY") {
			t.Fatalf("expected KB_MASTER_KEY required error, got %v", err)
		}
	})

	t.Run("missing signing key", func(t *testing.T) {
		t.Setenv("KB_MASTER_KEY", validMasterHex)
		t.Setenv("KB_SIGNING_PRIVATE_KEY", "")
		err := runKBPublish([]string{"--pack-id=p1", "--file=" + validFile})
		if err == nil || !strings.Contains(err.Error(), "KB_SIGNING_PRIVATE_KEY") {
			t.Fatalf("expected KB_SIGNING_PRIVATE_KEY required error, got %v", err)
		}
	})

	t.Run("missing db after env validation", func(t *testing.T) {
		t.Setenv("KB_MASTER_KEY", validMasterHex)
		t.Setenv("KB_SIGNING_PRIVATE_KEY", validPrivB64)
		t.Setenv("DATABASE_URL", "")
		err := runKBPublish([]string{"--pack-id=p1", "--file=" + validFile})
		if err == nil || !strings.Contains(err.Error(), "--db or DATABASE_URL is required") {
			t.Fatalf("expected missing db error, got %v", err)
		}
	})
}

func TestOpenStoreInvalidURL(t *testing.T) {
	if _, err := openStore("://invalid-dsn"); err == nil {
		t.Fatal("expected openStore to fail on invalid DSN")
	}
}

func TestAdminCLI_LivePG(t *testing.T) {
	dbURL := strings.TrimSpace(os.Getenv("DATABASE_URL"))
	if dbURL == "" {
		if os.Getenv("YUNONG_PG_TESTS_REQUIRED") == "1" {
			t.Fatal("YUNONG_PG_TESTS_REQUIRED=1 but DATABASE_URL is unset")
		}
		t.Skip("DATABASE_URL not set; skipping live PG admin-cli test")
	}

	tag, err := randomHex(6)
	if err != nil {
		t.Fatalf("randomHex: %v", err)
	}

	inviteOut, err := captureStdout(t, func() error {
		return runInviteCreate([]string{"--db=" + dbURL, "--batch=cli-" + tag, "--count=1", "--days=1"})
	})
	if err != nil {
		t.Fatalf("runInviteCreate: %v", err)
	}
	if !strings.HasPrefix(strings.TrimSpace(inviteOut), "ynau-") {
		t.Fatalf("unexpected invite output: %q", inviteOut)
	}

	redeemOut, err := captureStdout(t, func() error {
		return runRedeemCreate([]string{"--db=" + dbURL, "--batch=cli-" + tag, "--count=1", "--days=7", "--expires-days=3"})
	})
	if err != nil {
		t.Fatalf("runRedeemCreate: %v", err)
	}
	if !strings.HasPrefix(strings.TrimSpace(redeemOut), "YN-") {
		t.Fatalf("unexpected redeem output: %q", redeemOut)
	}

	store, err := openStore(dbURL)
	if err != nil {
		t.Fatalf("openStore: %v", err)
	}
	defer store.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	u, err := store.CreateUser(ctx, "cli-test-"+tag+"@ynau.edu.cn", "$argon2id$v=19$m=8192,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}

	disableOut, err := captureStdout(t, func() error {
		return runUserDisable([]string{"--db=" + dbURL, "--user-id=" + u.ID})
	})
	if err != nil {
		t.Fatalf("runUserDisable: %v", err)
	}
	if !strings.Contains(disableOut, "disabled user "+u.ID) {
		t.Fatalf("unexpected disable output: %q", disableOut)
	}

	dir := t.TempDir()
	entriesFile := filepath.Join(dir, "kb.json")
	rawEntries, _ := json.Marshal([]kb.PublishEntryInput{
		{EntryID: "e1", Category: "test", Title: "CLI KB", Content: "Body"},
	})
	if err := os.WriteFile(entriesFile, rawEntries, 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	_, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("GenerateSigningKeyPair: %v", err)
	}
	t.Setenv("KB_MASTER_KEY", strings.Repeat("5a", 32))
	t.Setenv("KB_SIGNING_PRIVATE_KEY", base64.StdEncoding.EncodeToString(priv.Seed()))

	kbOut, err := captureStdout(t, func() error {
		return runKBPublish([]string{"--db=" + dbURL, "--pack-id=cli-pack-" + tag, "--name=CLI Pack", "--file=" + entriesFile})
	})
	if err != nil {
		t.Fatalf("runKBPublish: %v", err)
	}
	var pubRes kb.PublishResult
	if err := json.Unmarshal([]byte(kbOut), &pubRes); err != nil {
		t.Fatalf("unmarshal kb-publish output %q: %v", kbOut, err)
	}
	if pubRes.PackID != "cli-pack-"+tag || pubRes.Version < 1 {
		t.Fatalf("unexpected kb-publish result: %+v", pubRes)
	}
	// Avoid unused import error if pg.User fields aren't touched directly.
	_ = pg.ErrNotFound
}
