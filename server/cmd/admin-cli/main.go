package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/auth"
	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/httpapi"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(2)
	}

	subcmd := os.Args[1]
	args := os.Args[2:]

	var err error
	switch subcmd {
	case "keygen":
		err = runKeygen(args)
	case "invite-create":
		err = runInviteCreate(args)
	case "redeem-create":
		err = runRedeemCreate(args)
	case "user-disable":
		err = runUserDisable(args)
	case "kb-publish":
		err = runKBPublish(args)
	case "-h", "--help", "help":
		printUsage()
		return
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %q\n\n", subcmd)
		printUsage()
		os.Exit(2)
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
}

func printUsage() {
	fmt.Fprintln(os.Stderr, `yunong admin-cli — 运维管理工具

用法:
  admin-cli keygen
  admin-cli invite-create --db <url> --batch <name> --count <n> --max-uses <m> --days <d>
  admin-cli redeem-create --db <url> --plan <plan_30d> --days <30> --count <n> --batch <name>
  admin-cli user-disable  --db <url> --user-id <uuid>
  admin-cli kb-publish    --db <url> --pack-id <id> --name <name> --file <entries.json>`)
}

func resolveDBURL(flagVal string) (string, error) {
	u := strings.TrimSpace(flagVal)
	if u == "" {
		u = strings.TrimSpace(os.Getenv("DATABASE_URL"))
	}
	if u == "" {
		return "", errors.New("--db or DATABASE_URL is required")
	}
	return u, nil
}

func openStore(dbURL string) (*pg.PGStore, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return pg.NewPGStore(ctx, dbURL)
}

func randomHex(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func runKeygen(args []string) error {
	fs := flag.NewFlagSet("keygen", flag.ContinueOnError)
	if err := fs.Parse(args); err != nil {
		return err
	}

	master := make([]byte, kb.KEKSize)
	if _, err := rand.Read(master); err != nil {
		return fmt.Errorf("generate KB_MASTER_KEY: %w", err)
	}
	pub, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		return fmt.Errorf("generate Ed25519 key pair: %w", err)
	}

	fmt.Printf("export KB_MASTER_KEY=%s\n", hex.EncodeToString(master))
	fmt.Printf("export KB_SIGNING_PRIVATE_KEY=%s\n", base64.StdEncoding.EncodeToString(priv.Seed()))
	fmt.Printf("# KB_SIGNING_PUBLIC_KEY=%s\n", kb.EncodePublicKey(pub))
	return nil
}

func runInviteCreate(args []string) error {
	fs := flag.NewFlagSet("invite-create", flag.ContinueOnError)
	dbFlag := fs.String("db", "", "PostgreSQL URL (defaults to DATABASE_URL)")
	batch := fs.String("batch", "cli", "Batch label")
	count := fs.Int("count", 1, "Number of invite codes to generate")
	maxUses := fs.Int("max-uses", 1, "Max redemptions per invite code")
	days := fs.Int("days", 30, "Expiration in days (0 = never)")
	issuedBy := fs.String("issued-by", "admin-cli", "Issuer identifier")
	note := fs.String("note", "", "Optional note")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *count < 1 || *count > 5000 {
		return errors.New("--count must be in 1..5000")
	}
	if *maxUses < 1 {
		return errors.New("--max-uses must be >= 1")
	}

	dbURL, err := resolveDBURL(*dbFlag)
	if err != nil {
		return err
	}
	store, err := openStore(dbURL)
	if err != nil {
		return err
	}
	defer store.Close()

	var exp *time.Time
	if *days > 0 {
		t := time.Now().UTC().Add(time.Duration(*days) * 24 * time.Hour)
		exp = &t
	}

	ctx := context.Background()
	for i := 0; i < *count; i++ {
		suffix, err := randomHex(8)
		if err != nil {
			return err
		}
		plain := "ynau-" + suffix
		if err := store.InsertInviteCode(ctx, auth.HashToken(plain), *batch, *issuedBy, exp, *maxUses, *note); err != nil {
			return fmt.Errorf("insert invite %d: %w", i+1, err)
		}
		fmt.Println(plain)
	}
	return nil
}

func runRedeemCreate(args []string) error {
	fs := flag.NewFlagSet("redeem-create", flag.ContinueOnError)
	dbFlag := fs.String("db", "", "PostgreSQL URL (defaults to DATABASE_URL)")
	plan := fs.String("plan", "plan_30d", "Plan code")
	days := fs.Int("days", 30, "Plan validity in days")
	count := fs.Int("count", 1, "Number of redeem codes to generate")
	batch := fs.String("batch", "cli", "Batch label")
	issuedBy := fs.String("issued-by", "admin-cli", "Issuer identifier")
	expDays := fs.Int("expires-days", 0, "Code redemption expiry in days (0 = never)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *count < 1 || *count > 5000 {
		return errors.New("--count must be in 1..5000")
	}
	if *days < 1 {
		return errors.New("--days must be >= 1")
	}

	dbURL, err := resolveDBURL(*dbFlag)
	if err != nil {
		return err
	}
	store, err := openStore(dbURL)
	if err != nil {
		return err
	}
	defer store.Close()

	var exp *time.Time
	if *expDays > 0 {
		t := time.Now().UTC().Add(time.Duration(*expDays) * 24 * time.Hour)
		exp = &t
	}

	ctx := context.Background()
	for i := 0; i < *count; i++ {
		rawHex, err := randomHex(6)
		if err != nil {
			return err
		}
		upper := strings.ToUpper(rawHex)
		plain := fmt.Sprintf("YN-%s-%s-%s", upper[0:4], upper[4:8], upper[8:12])
		if err := store.InsertRedeemCode(ctx, plain, auth.HashToken(plain), *plan, *days, *batch, *issuedBy, exp); err != nil {
			return fmt.Errorf("insert redeem code %d: %w", i+1, err)
		}
		fmt.Println(plain)
	}
	return nil
}

func runUserDisable(args []string) error {
	fs := flag.NewFlagSet("user-disable", flag.ContinueOnError)
	dbFlag := fs.String("db", "", "PostgreSQL URL (defaults to DATABASE_URL)")
	userID := fs.String("user-id", "", "User UUID to disable")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*userID) == "" {
		return errors.New("--user-id is required")
	}

	dbURL, err := resolveDBURL(*dbFlag)
	if err != nil {
		return err
	}
	store, err := openStore(dbURL)
	if err != nil {
		return err
	}
	defer store.Close()

	if err := store.DisableUser(context.Background(), strings.TrimSpace(*userID)); err != nil {
		return err
	}
	fmt.Printf("disabled user %s and revoked all tokens\n", strings.TrimSpace(*userID))
	return nil
}

func runKBPublish(args []string) error {
	fs := flag.NewFlagSet("kb-publish", flag.ContinueOnError)
	dbFlag := fs.String("db", "", "PostgreSQL URL (defaults to DATABASE_URL)")
	packID := fs.String("pack-id", "", "KB pack ID")
	name := fs.String("name", "", "KB pack display name")
	description := fs.String("description", "", "KB pack description")
	schoolScope := fs.String("school-scope", "all", "KB school scope")
	filePath := fs.String("file", "", "JSON file containing []kb.PublishEntryInput")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*packID) == "" {
		return errors.New("--pack-id is required")
	}
	if strings.TrimSpace(*filePath) == "" {
		return errors.New("--file is required")
	}

	raw, err := os.ReadFile(*filePath)
	if err != nil {
		return fmt.Errorf("read entries file: %w", err)
	}
	var entries []kb.PublishEntryInput
	if err := json.Unmarshal(raw, &entries); err != nil {
		return fmt.Errorf("parse entries JSON: %w", err)
	}

	cfg, err := config.LoadFromEnv(func(k string) string {
		if k == "DATABASE_URL" {
			return ""
		}
		return os.Getenv(k)
	})
	if err != nil {
		return fmt.Errorf("load KB crypto env: %w", err)
	}
	if cfg.KBMasterKeyEphemeral || len(cfg.KBMasterKey) != kb.KEKSize {
		return errors.New("KB_MASTER_KEY environment variable (32-byte hex or base64) is required")
	}
	if len(cfg.KBSigningPrivKey) == 0 {
		return errors.New("KB_SIGNING_PRIVATE_KEY environment variable is required")
	}

	dbURL, err := resolveDBURL(*dbFlag)
	if err != nil {
		return err
	}
	store, err := openStore(dbURL)
	if err != nil {
		return err
	}
	defer store.Close()

	kbSvc, err := kb.NewService(
		&httpapi.PGKBRepository{Store: store},
		nil,
		kb.Config{
			KEK:        cfg.KBMasterKey,
			SigningKey: cfg.KBSigningPrivKey,
			LeaseTTL:   cfg.KBLeaseTTL(),
		},
	)
	if err != nil {
		return err
	}

	res, err := kbSvc.PublishEntries(context.Background(), *packID, *name, *description, *schoolScope, entries)
	if err != nil {
		return err
	}
	out, _ := json.MarshalIndent(res, "", "  ")
	fmt.Println(string(out))
	return nil
}
