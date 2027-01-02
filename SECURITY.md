# 安全策略（Security Policy）

> 本项目同时涉及高校校务会话、用户自带的模型/搜索 API Key 以及商业加密知识包。请始终以「**泄露一个校务 Cookie = 泄露一个人的全部校务权限**」作为默认威胁前提。

---

## 1. 信任域与资产安全红线（v2）

| 资产 | 安全边界规则 | 依据 |
| :--- | :--- | :--- |
| **学校 Cookie / Session** | **凭据不出端**：所有校务请求仅在客户端受限 WebView 内执行（严格域名白名单），Cookie 留在 WebView profile，绝不入库、不上传、不打日志 | ADR-01 / ADR-11 / ADR-18 |
| **学校账号密码** | **一律不收集、不代登录、不落库**：客户端不提供代存或自动填写校方密码的功能 | ADR-11 |
| **BYOK 上游 API / 搜索 Key** | **Key 不上云**：通过原生 `yunong/secure_storage`（Windows `crypt32.lib` DPAPI / Android `AndroidKeyStore` AES-256-GCM）加密保存，端侧直连上游 | ADR-04 / ADR-21 |
| **用户对话正文 / 学习记忆 / 论文草稿** | **隐私在本地**：仅存于端侧 `personal.db`（SQLite + FTS5）；Go 服务端只做控制面与过路代理，永不持久化消息正文，日志仅留长度与哈希 | ADR-02 / ADR-08 |
| **平台账号令牌与套餐授权** | 独立邮箱账号采用 **Argon2id** 哈希；访问令牌为 64 位随机不透明串（服务端仅存 SHA-256），刷新令牌一次一换并具备复用家族吊销；**绝不下发我方上游 Key** | ADR-03 / ADR-15 / ADR-21 |
| **商业加密知识包（`kb_*.enc.db`）** | 服务端 `DEK` 经 `KB_MASTER_KEY`（KEK）AES-256-GCM 包裹入库；增量下发带 **Ed25519** 签名；客户端租约有效期 **24–72h**（存安全存储），过期立即自动锁定、清空内存 FTS5 并归零 DEK | ADR-21 / ADR-22 |
| **出站代理安全（SSRF 防护）** | Go 流式代理与搜索代理内置安全拨号器，阻断私网/回环/链路本地/云元数据 IP 与非法重定向 | ADR-21 |

以下四类改动属于**直接拒绝项**（不接受“调试方便”等例外）：
- 将校务 Cookie、Session 或 BYOK Key 上传至云端或写入日志；
- 在服务端数据库或日志中持久化用户会话正文、个人记忆或私有文档内容；
- 在客户端收集、缓存或代理提交学校账号密码；
- 绕过 Ed25519 验签或向客户端下发未受保护的我方上游 API Key。

---

## 2. 禁止提交任何真实密钥与敏感材料

**这是开源项目最容易触发高危事故的环节。** 本仓库已同时启用 **GitHub Secret Scanning + Push Protection** 与本地/CI 双重扫描：

- 本地开发统一使用 `.env`（已被 `.gitignore` 忽略），仓库只提交占位符形式的 `deploy/.env.example`。
- 严禁把真实 Key、Token、含密码 DSN、真实校务数据写入源码、测试夹具、`bench/`、文档示例或截图；测试示例统一使用 `sk-test-` 前缀。
- Android 发布签名材料（`*.jks`、`*.keystore`、`app/android/key.properties`）一律不入库，仅在 GitHub Actions Release 工作流通过 `secrets` 注入。
- 强烈建议在每台开发机安装 pre-commit 密钥钩子：`powershell -File scripts/install-hooks.ps1` 或 `bash scripts/install-hooks.sh`。
- **若不慎提交了真实凭据**：① 立刻前往对应厂商控制台**吊销并轮换**（单纯 `git revert` 不等于安全）；② 通知维护者清理历史并在 `deploy/README.md` 留档复盘。

---

## 3. 报告安全漏洞

请通过 **GitHub Security Advisory（私有漏洞报告）** 提交：仓库顶部 **`Security`** 标签页 → **`Report a vulnerability`**。

- **请勿**通过公开 Issue、PR 或公开讨论区披露未修复的安全细节。
- 报告请尽量包含：受影响版本或 commit、最小复现步骤、涉及的信任域与影响面、建议修复思路。
- 请勿在报告中附带真实他人的校务数据或真实用户账号。
- **响应 SLA**：48 小时内确认收到，7 天内给出评估结论与修复计划；修复发布后与报告者协商公开致谢与披露时间。

---

## 4. 供应链、构建与发布安全

- **依赖锁定与漏洞扫描**：`server/go.sum` 与 `app/pubspec.lock` 必须入库；CI 对每次 PR 强制运行 `govulncheck` 与 `scripts/secret-scan.py --all`，依赖更新统一走 Dependabot PR 审查合入。
- **最小权限原子发版**：Release 工作流中 `android` 与 `windows-installer` 仅构建产物、无仓库写权限；由独立的 `publish-release` 任务汇总并一次性原子发布到 GitHub Releases（附独立的 `SHA256SUMS-windows.txt` 与 `SHA256SUMS-android.txt`）。
- **预发布通道隔离**：默认采用 SemVer Pre-release 标签（`vX.Y.Z-alpha.N` / `-beta.N`），仅推送 GHCR `:preview` 且不覆盖 `:latest` 或正式 Latest Release。
- **签名保护**：Android 正式发布构建缺少签名 secrets 时直接失败，禁止把 debug 签名产物发布到 Release。

---

## 5. 支持的版本

| 版本 / 分支 | 安全更新支持 | 说明 |
| :--- | :---: | :--- |
| `main`（当前 v2 主干 / `v2.0.0-alpha.*`） | ✅ 支持 | 活跃维护与安全修复主线 |
| `archive/v0.9-rust-era`（旧 Rust 时代快照） | ❌ 已归档 | 只读历史留档，不再提供安全修复 |
| 更早历史版本 / `v0` 演示代码 | ❌ 不再维护 | 请升级至 v2 |
