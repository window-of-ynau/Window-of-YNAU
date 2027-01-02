-- 安全加固遗留 Low 项（Issue #128）：移除 redeem_codes 表冗余明文 code 列。
--
-- 设计原则：
--   1. 与 invite_codes 保持一致，redeem_codes 只存 SHA-256 小写十六进制摘要（code_hash），
--      明文仅在生成时返回给管理员一次；
--   2. 全量可重入（幂等 DDL）：在 DO $$ ... END $$; 中检查 information_schema.columns
--      确认 code 列存在后，再执行回填、NOT NULL、主键切换与删列，重复应用 0001..0011 零报错；
--   3. 保留 ix_redeem_codes_batch 索引不变。

DO $$
BEGIN
    IF EXISTS (
        SELECT 1
          FROM information_schema.columns
         WHERE table_schema = current_schema()
           AND table_name = 'redeem_codes'
           AND column_name = 'code'
    ) THEN
        UPDATE redeem_codes
           SET code_hash = encode(sha256(convert_to(code, 'UTF8')), 'hex')
         WHERE code_hash IS NULL;

        ALTER TABLE redeem_codes ALTER COLUMN code_hash SET NOT NULL;
        ALTER TABLE redeem_codes DROP CONSTRAINT IF EXISTS redeem_codes_pkey;
        DROP INDEX IF EXISTS ux_redeem_codes_hash;
        ALTER TABLE redeem_codes ADD CONSTRAINT redeem_codes_pkey PRIMARY KEY (code_hash);
        ALTER TABLE redeem_codes DROP COLUMN code;
    END IF;
END
$$;

-- 若先升级到 0011 后重放 0010，0010 会重建 ux_redeem_codes_hash；此处再次清理保持终态一致。
DROP INDEX IF EXISTS ux_redeem_codes_hash;

COMMENT ON COLUMN redeem_codes.code_hash IS
    '兑换码的 SHA-256 十六进制小写摘要（主键，Issue #128：不存明文）';
