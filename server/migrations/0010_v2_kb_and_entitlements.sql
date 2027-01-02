-- v2 商业知识包、兑换码增强与按量积分账本预留（ADR-21 / Wave 2）
--
-- 设计原则：
--   1. 全量可重入（IF NOT EXISTS / 幂等 DDL），可安全在已有 0001..0009 库上升级；
--   2. 严禁存储用户明文会话或校方凭据；
--   3. 商业知识包 DEK 在数据库内仅存 KEK 加密后的密文（dek_wrapped），租约发放记入 kb_leases。

-- ============ 兑换码增强（批次、发放人、过期/吊销与哈希索引） ============

ALTER TABLE redeem_codes
    ADD COLUMN IF NOT EXISTS batch      text        NOT NULL DEFAULT 'default',
    ADD COLUMN IF NOT EXISTS issued_by  text        NOT NULL DEFAULT 'admin',
    ADD COLUMN IF NOT EXISTS expires_at timestamptz,
    ADD COLUMN IF NOT EXISTS revoked_at timestamptz,
    ADD COLUMN IF NOT EXISTS code_hash  text;

CREATE UNIQUE INDEX IF NOT EXISTS ux_redeem_codes_hash
    ON redeem_codes (code_hash)
    WHERE code_hash IS NOT NULL;

CREATE INDEX IF NOT EXISTS ix_redeem_codes_batch
    ON redeem_codes (batch, created_at DESC);

-- ============ 预留 v2.1 按量积分账本（仅建表，v2.0 套餐走 entitlements） ============

CREATE TABLE IF NOT EXISTS credits_ledger (
    id            bigserial   PRIMARY KEY,
    user_id       uuid        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    delta_cents   integer     NOT NULL,
    balance_after integer     NOT NULL CHECK (balance_after >= 0),
    reason        text        NOT NULL,
    ref_id        text,
    created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_credits_ledger_user
    ON credits_ledger (user_id, created_at DESC);

-- ============ 商业加密知识包（增量分发 + Ed25519 验签 + 24~72h DEK 租约） ============

CREATE TABLE IF NOT EXISTS kb_packs (
    pack_id         text        PRIMARY KEY,
    name            text        NOT NULL,
    description     text        NOT NULL DEFAULT '',
    school_scope    text        NOT NULL DEFAULT 'all',
    current_version bigint      NOT NULL DEFAULT 0 CHECK (current_version >= 0),
    key_version     integer     NOT NULL DEFAULT 1 CHECK (key_version >= 1),
    -- 服务端使用主密钥（KB_MASTER_KEY / KEK）经 AES-256-GCM 包裹后的 32B DEK 密文
    dek_wrapped     bytea       NOT NULL,
    signing_pubkey  text        NOT NULL DEFAULT '',
    active          boolean     NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS kb_pack_entries (
    pack_id    text        NOT NULL REFERENCES kb_packs (pack_id) ON DELETE CASCADE,
    entry_id   text        NOT NULL,
    version    bigint      NOT NULL CHECK (version >= 1),
    category   text        NOT NULL DEFAULT 'general',
    title      text        NOT NULL,
    content    text        NOT NULL,
    source_ref text        NOT NULL DEFAULT '',
    tags       text        NOT NULL DEFAULT '',
    deleted    boolean     NOT NULL DEFAULT false,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (pack_id, entry_id)
);

CREATE INDEX IF NOT EXISTS ix_kb_pack_entries_pack_ver
    ON kb_pack_entries (pack_id, version ASC);

CREATE TABLE IF NOT EXISTS kb_leases (
    id          bigserial   PRIMARY KEY,
    user_id     uuid        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    pack_id     text        NOT NULL REFERENCES kb_packs (pack_id) ON DELETE CASCADE,
    key_version integer     NOT NULL,
    expires_at  timestamptz NOT NULL,
    issued_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_kb_leases_user_pack
    ON kb_leases (user_id, pack_id, expires_at DESC);

COMMENT ON TABLE kb_packs IS 'v2 商业加密知识包元数据与 KEK 包裹 DEK（ADR-21）';
COMMENT ON TABLE kb_pack_entries IS 'v2 知识包条目及单调增量版本号（支持 tombstone 删除）';
COMMENT ON TABLE kb_leases IS 'v2 知识包 24~72h DEK 租约签发审计记录';
