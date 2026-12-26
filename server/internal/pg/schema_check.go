package pg

import (
	"context"
	"fmt"
	"sort"
	"strings"
)

// RequiredSchema enumerates all tables and columns required by migrations 0001..0010.
var RequiredSchema = map[string][]string{
	"users": {
		"id", "email", "password_hash", "auth_method", "created_at", "disabled_at",
	},
	"access_tokens": {
		"id", "user_id", "token_hash", "expires_at", "revoked_at", "created_at",
	},
	"refresh_tokens": {
		"id", "user_id", "token_hash", "expires_at", "revoked_at", "created_at",
	},
	"invite_codes": {
		"code_hash", "batch", "issued_by", "issued_at", "expires_at", "max_uses", "used_count", "revoked_at", "note",
	},
	"invite_redemptions": {
		"id", "user_id", "code_hash", "redeemed_at", "ip_hash", "ua_hash",
	},
	"plans": {
		"code", "name", "valid_days", "price_cents", "active",
	},
	"entitlements": {
		"id", "user_id", "plan_code", "starts_at", "expires_at", "source", "created_at",
	},
	"redeem_codes": {
		"code", "plan_code", "valid_days", "used_by", "used_at", "created_at",
		"batch", "issued_by", "expires_at", "revoked_at", "code_hash",
	},
	"usage_samples": {
		"id", "user_id", "req_id", "turn_id", "model", "protocol", "channel",
		"round", "tokens_in", "tokens_out", "estimated", "created_at",
	},
	"audit_logs": {
		"id", "user_id", "action", "target", "decision", "reason", "req_id", "created_at",
	},
	"credits_ledger": {
		"id", "user_id", "delta_cents", "balance_after", "reason", "ref_id", "created_at",
	},
	"kb_packs": {
		"pack_id", "name", "description", "school_scope", "current_version",
		"key_version", "dek_wrapped", "signing_pubkey", "active", "created_at", "updated_at",
	},
	"kb_pack_entries": {
		"pack_id", "entry_id", "version", "category", "title", "content",
		"source_ref", "tags", "deleted", "updated_at",
	},
	"kb_leases": {
		"id", "user_id", "pack_id", "key_version", "expires_at", "issued_at",
	},
}

// ValidateSchemaColumns checks that every required table and column is present.
func ValidateSchemaColumns(present map[string]map[string]bool) error {
	var missing []string

	tables := make([]string, 0, len(RequiredSchema))
	for tbl := range RequiredSchema {
		tables = append(tables, tbl)
	}
	sort.Strings(tables)

	for _, tbl := range tables {
		cols, ok := present[tbl]
		if !ok {
			missing = append(missing, tbl+".*")
			continue
		}
		for _, col := range RequiredSchema[tbl] {
			if !cols[col] {
				missing = append(missing, tbl+"."+col)
			}
		}
	}

	if len(missing) > 0 {
		return fmt.Errorf("%w: missing %s", ErrSchemaIncomplete, strings.Join(missing, ", "))
	}
	return nil
}

// CheckSchema verifies that all required tables and columns from migrations 0001..0010 exist.
func (s *PGStore) CheckSchema(ctx context.Context) error {
	rows, err := s.pool.Query(ctx, `
		SELECT table_name, column_name
		  FROM information_schema.columns
		 WHERE table_schema = current_schema()
	`)
	if err != nil {
		return fmt.Errorf("pg: query information_schema.columns: %w", err)
	}
	defer rows.Close()

	present := make(map[string]map[string]bool)
	for rows.Next() {
		var tbl, col string
		if err := rows.Scan(&tbl, &col); err != nil {
			return fmt.Errorf("pg: scan schema column: %w", err)
		}
		if present[tbl] == nil {
			present[tbl] = make(map[string]bool)
		}
		present[tbl][col] = true
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("pg: iterate schema columns: %w", err)
	}
	return ValidateSchemaColumns(present)
}
