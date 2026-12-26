# 云农之窗（Yunong）

**中文** | [English](README.en.md)

[![CI](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml/badge.svg)](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml)

纯 **Flutter/Dart** 端侧 + 纯 **Go (`chi/v5`)** 云原生后端的教育与学术 AI 工作台（默认内置云南农业大学校务 Profile，核心支持白标复用）。

- **PC 端（Windows）**：完整工作台——流式 AI 对话、DSH-DCP 零 LLM 上下文压缩、伴读笔记、苏格拉底分步辅导与测验/错题本、中英文论文检索（OpenAlex / Crossref / arXiv）与 GB/T 7714 / APA 7th 防幻觉引用写作（导出 Markdown / `.docx`）、加密商业知识包、校务与课表/ICS 日历。
- **移动端（Android）**：轻量形态——自动折叠重型论文写作工作台，保留对话、课表、轻量伴读、错题速记复习与加密知识包检索。
- **双通道模式**：免费 **BYOK**（自带模型与搜索 Key，端侧直连，零云端成本）与**套餐代理**（兑换码/有效期授权、LLM 流式代理、托管搜索代理、签名增量加密知识包同步与 24–72h DEK 租约）。

**设计原则**：凭据不出端，隐私在本地，商业知识包加密分发。

---

## 技术栈（v2）

- **客户端**：纯 Flutter / Dart（零 Rust FFI / 零 `.dll` `.so` 胶水）
  - 统一本地库 `personal.db`：`sqlite3`（Dart Native Assets + FTS5 + WAL）
  - 商业加密知识包：`cryptography`（Ed25519 验签 + AES-256-GCM 磁盘零明文 + 内存 SQLite FTS5）
  - 安全凭据：原生 `yunong/secure_storage` MethodChannel（Windows `crypt32.lib` DPAPI / Android `AndroidKeyStore` AES-256-GCM，零 ATL 依赖）
  - 校务内嵌浏览：`flutter_inappwebview`（严格域名白名单 + 来源校验）
- **服务端**：纯 Go 单二进制（`go-chi/chi/v5`、`pgx/v5`、`golang.org/x/crypto`、`PostgreSQL 16 + pgvector`）
- **部署与 CI**：Docker 多阶段构建、Docker Compose、GitHub Actions（Go `-race`、`govulncheck`、PG16 真 SQL 集成、迁移升级重入、Docker + 12 场景 E2E、Flutter、纯 Dart `dll-e2e`、Android arm64 APK、文档与密钥扫描）

---

## 仓库结构

```text
app/                  纯 Flutter / Dart 客户端（Windows 全功能 / Android 轻量）
  lib/src/
    brand/            AppBrandConfig 白标配置与学校 Profile 注册
    core/             personal.db、三协议流式客户端、Turn/Tool/DCP 压缩、加密知识包、安全存储、课表/ICS
    capabilities/     能力分级注册表、伴读（reading）、辅导测验（tutor）、论文写作（paper）
    adapters/         可插拔校务适配器（campus_ynau）
    chat/ memory/ campus/ settings/ theme/ l10n/
server/               纯 Go 单二进制服务端与运维 CLI
  cmd/server/         HTTP API 服务入口
  cmd/admin-cli/      邀请码 / 兑换码 / 加密知识包签名发布 CLI
  internal/           config / pg / auth / limiter / entitlement / accounting / gate / ssrf / proxy / kb / httpapi
  migrations/         0001..0010.sql（幂等、单事务）
deploy/               Dockerfile.server、docker-compose.yml、migrate.sh、Windows 安装包脚本
docs/                 ADR（含 ADR-21）、v2 架构蓝图、需求、设计、接口与待办
scripts/              构建、冒烟、E2E、文档检查与密钥扫描脚本
```

---

## 架构文档

| 文档 | 说明 |
|---|---|
| [v2 架构与迁移方案](docs/v2-架构与迁移方案.md) | 当前 v2 纯 Go + 纯 Dart 架构拓扑、数据模型、路由与三波次交付 |
| [ADR-21：v2 纯 Dart + Go 平台架构](docs/adr/0021-v2-dart-go-platform.md) | 放弃端侧/云端 Rust、确立商业知识包加密与白标解耦的核心决策 |
| [架构决策汇总（ADR）](docs/04-ADR.md) | 历史与演进决策索引（旧 v0.9 Rust 时代快照见分支 `archive/v0.9-rust-era`） |
| [系统设计](docs/02-系统设计文档.md) / [接口文档](docs/03-接口文档.md) | v1 基线设计及向 v2 演进索引 |
| [部署与发布指南](deploy/README.md) | Docker Compose、数据库迁移、Windows 安装包与 Android APK 发布说明 |

---

## 快速开始

### 1. 本地运行客户端（Windows）

前置：Flutter `3.47.x`、Visual Studio 2022（使用 C++ 的桌面开发，无需 ATL、无需 Rust）、Windows 开发者模式、`nuget.exe`。

```powershell
cd app
flutter pub get
flutter run -d windows
```

或构建发行/调试包：

```powershell
pwsh scripts/build-windows-app.ps1 -Debug
pwsh scripts/build-windows-app.ps1
```

### 2. 本地运行 Go 服务端

```powershell
cd server
go run ./cmd/server            # 未配置 DATABASE_URL 时仅开放 /healthz 与 /readyz
```

完整 Docker Compose（PostgreSQL 16 + 自动单事务迁移 + Go 服务端）：

```bash
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build
curl http://127.0.0.1:8080/healthz
```

---

## 测试与质量门禁

```powershell
# Go 服务端
cd server; go vet ./...; go test -count=1 ./...

# Flutter 客户端（静态分析 + 全部 744+ 单元测试与集成测试）
cd app; flutter analyze; flutter test

# 仓库卫生（文档与密钥扫描）
python scripts/check_docs.py docs
python scripts/secret-scan.py --all
```

---

## 里程碑状态（v2）

| 波次 | 范围 | 状态 |
|---|---|---|
| **Wave 1** | 客户端 100% 纯 Dart 化、统一 `personal.db`、原生安全存储、白标与校务适配器隔离、客户端 P0 清零 | 已完成 |
| **Wave 2** | 纯 Go (`chi/v5`) 云原生后端、套餐/兑换码、搜索代理、Ed25519+AES-256-GCM 商业知识包租约、CI/CD 切换与移除 Rust | 已完成 |
| **Wave 3** | DSH-DCP 零 LLM 确定性压缩、L1–L3 学习画像、伴读/辅导/错题本、中英文论文检索与防幻觉引用 `.docx` 写作、PC/移动能力分级 | 已完成 |

---

## 贡献、许可与安全

- 开发与协作规范见 [CONTRIBUTING.md](CONTRIBUTING.md)。
- 双许可：个人与校内使用遵循 [AGPL-3.0](LICENSE)，闭源商用授权见 [LICENSING.md](LICENSING.md)。
- 请勿提交 `.env`、Cookie、商业知识包内容或 API Key；安全报告见 [SECURITY.md](SECURITY.md)。
