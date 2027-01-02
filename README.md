<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="design/icon/v3/icon-256.png" />
  <source media="(prefers-color-scheme: light)" srcset="design/icon/v1/icon-256.png" />
  <img src="design/icon/v1/icon-256.png" width="96" height="96" alt="云农之窗 Window of YNAU" />
</picture>

# 云农之窗 · Window of YNAU

**本地优先的教育与学术 AI 工作台 · 纯 Flutter/Dart 端侧 + 纯 Go 云原生控制面**

[![CI](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml/badge.svg)](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml)
[![Pre-release](https://img.shields.io/github/v/release/window-of-ynau/Window-of-YNAU?include_prereleases&label=Pre-release&color=A9583E)](https://github.com/window-of-ynau/Window-of-YNAU/releases)
[![GHCR](https://img.shields.io/badge/GHCR-yunong--server%3Apreview-1f6feb?logo=docker&logoColor=white)](https://github.com/orgs/window-of-ynau/packages)
[![Flutter](https://img.shields.io/badge/Client-Flutter%20%2F%20Pure%20Dart-02569B?logo=flutter&logoColor=white)](app/pubspec.yaml)
[![Go](https://img.shields.io/badge/Server-Go%201.27%20%2F%20chi%2Fv5-00ADD8?logo=go&logoColor=white)](server/go.mod)
[![License](https://img.shields.io/badge/License-AGPL--3.0%20%2B%20Commercial-2ea44f)](LICENSING.md)

**简体中文** · [English](README.en.md)

[快速下载](#-安装与分发) · [核心能力](#-核心能力与双端矩阵) · [架构全景](#-架构全景v2) · [快速开始](#-快速开始) · [路线图](#-路线图) · [文档中心](#-文档导航)

</div>

> [!IMPORTANT]
> **三项不可妥协的设计原则**：**凭据不出端**（校务 Cookie 留在本地 WebView，API Key 仅存系统安全存储）、**隐私在本地**（云端永不落库会话正文与学习笔记）、**商业知识包加密分发**（Ed25519 增量验签 + AES-256-GCM 磁盘零明文 + 24–72h 租约 DEK）。

> [!NOTE]
> 当前处于 **v2 预发布测试通道**（[`v2.0.0-alpha.2`](https://github.com/window-of-ynau/Window-of-YNAU/releases/tag/v2.0.0-alpha.2)）。v0.9 历史 Rust + Flutter 架构快照已永久归档于分支 `archive/v0.9-rust-era`。

---

## 📦 安装与分发

本项目实行**客户端与服务端严格分流**：客户端安装包发布在 **GitHub Releases**，Go 服务端镜像独占 **GitHub Packages（GHCR）**。

| 产物 | 目标平台 | 获取通道 | 说明 |
| :--- | :--- | :--- | :--- |
| **Windows 安装包** | Windows 10/11 (x64) | [GitHub Releases](https://github.com/window-of-ynau/Window-of-YNAU/releases) | `WindowOfYNAU-*-setup.exe`（全功能工作台，附 `SHA256SUMS-windows.txt`） |
| **Android 安装包** | Android (arm64-v8a) | [GitHub Releases](https://github.com/window-of-ynau/Window-of-YNAU/releases) | `WindowOfYNAU-*-android-arm64.apk`（轻量随身版，附 `SHA256SUMS-android.txt`） |
| **Go 控制面镜像** | Linux (amd64 / Docker) | [GitHub Packages](https://github.com/orgs/window-of-ynau/packages) | `ghcr.io/window-of-ynau/yunong-server:preview`（附 `:vX.Y.Z-alpha.N` 版本标签） |

---

## ✨ 核心能力与双端矩阵

核心采用**通用白标教育底座**（`AppBrandConfig` / `BrandRegistry`），默认内置云南农业大学校务 Profile（`adapters/campus_ynau/`），可按需替换或关闭校务适配器复用到其他高校与学科教育场景。

### 1. 设备能力分层（PC 全功能 vs Android 轻量）

| 模块 | Windows PC（全功能） | Android（轻量） | 关键特性 |
| :--- | :---: | :---: | :--- |
| **流式 AI 对话 & 工具闭环** | ✅ 完整 | ✅ 完整 | OpenAI Completions / Responses / Anthropic Messages 三协议纯 Dart 直连或代理，支持 `TurnEngine` 多轮工具调用 |
| **DSH-DCP 确定性压缩** | ✅ 完整 | ✅ 完整 | 零额外 LLM 调用压缩超长上下文，支持 `memory://` 精确溯源恢复与 L1–L3 可编辑学习画像 |
| **商业加密知识包（`kb_search`）** | ✅ 完整 | ✅ 轻量 | 磁盘零明文 `AES-256-GCM` + `Ed25519` 增量同步 + 内存 FTS5 毫秒检索（[ADR-22](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md) 规划演进至 `YNKB2` 混合语义检索） |
| **交互式伴读 & 苏格拉底辅导** | ✅ 分屏工作台 | ✅ 轻伴读 / 速记 | 伴读笔记沉淀、分步引导解题、测验生成与错题掌握路径 |
| **中英文论文查找与协作写作** | ✅ 完整工作台 | ⏸ 自动折叠 | 接入 OpenAlex / Crossref / arXiv；支持 **GB/T 7714** 与 **APA 7th** 强制文献 ID 绑定（防幻觉引用），纯 Dart 导出 Markdown / `.docx` |
| **校务入口 & 课表 / ICS** | ✅ 完整 | ✅ 完整 | 严格域名白名单内嵌 WebView、课表跨节/单双周解析、一键导出 `.ics` 系统日历 |

### 2. 双通道商业模式（免费 BYOK vs 付费套餐）

| 通道 | 账号要求 | 本地全功能 | 模型与搜索 | 商业加密知识包 | 对云端成本 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **免费（BYOK）** | 无需登录云端 | ✅ 永久可用 | 用户自填 Provider & Search Key，端侧直连 | 公开示例包 / 不含商业包 | **≈ 0** |
| **付费套餐** | 独立邮箱账号 + 兑换码/有效期 | ✅ 全部可用 | Go 流式代理（白名单+并发闸门）+ 托管搜索代理 | 实时增量同步 + 24–72h 租约 DEK | 严格受配额与闸门保护 |

---

## 🏗 架构全景（v2）

```mermaid
flowchart LR
    subgraph Client["端侧 · 纯 Flutter / Dart（Windows 全功能 / Android 轻量）"]
        UI["三套主题工作台 UI\n对话 / 伴读 / 辅导 / 论文 / 课表"]
        ENGINE["TurnEngine · DSH-DCP 压缩\n纯 Dart 三协议 SSE 客户端"]
        PDB[("personal.db\nSQLite + FTS5 WAL")]
        KDB[("kb_<id>.enc.db\nAES-256-GCM + 内存 FTS5")]
        SEC["原生安全存储\nDPAPI / AndroidKeyStore"]
        WV["受限 WebView 沙箱\n校务 Cookie 不出端"]
        UI --> ENGINE
        ENGINE --> PDB
        ENGINE --> KDB
        ENGINE --> SEC
        UI --> WV
    end

    subgraph Cloud["云端 · 单二进制 Go 控制面（go-chi/chi/v5）"]
        API["鉴权 Argon2id · 套餐 / 兑换码\n并发闸门 · SSRF 防护 · 抽样审计"]
        PROXY["LLM 流式代理\n托管搜索代理"]
        KBSVC["知识包增量签名（Ed25519）\n24~72h DEK 租约签发"]
        PG[("PostgreSQL 16\n+ pgvector")]
        API --> PG
        KBSVC --> PG
    end

    UP["上游模型厂商 / 搜索 API\nOpenAlex · Crossref · arXiv"]

    ENGINE -. "BYOK 端侧直连（Key 不出端）" .-> UP
    ENGINE -- "套餐代理 / 知识包同步与续租" --> API
    API --> PROXY --> UP
    API --> KBSVC
```

### 技术栈亮点

- **零 Rust FFI 端侧**：彻底移除端侧 `.dll`/`.so` 与手写 C ABI；使用 `sqlite3`（Native Assets + FTS5）、`cryptography`（Ed25519 + AES-256-GCM）、自研零 ATL 依赖的 `yunong/secure_storage` MethodChannel（Windows `crypt32.lib` DPAPI / Android `AndroidKeyStore`）与纯 Dart `.docx` 导出器。
- **极简 Go 控制面**：单二进制无外部中间件依赖（`go-chi/chi/v5` + `pgx/v5` + `PostgreSQL 16`），已通过 **1C / 256MB** 边界极限测试与 **1C1G / 2C2G** 多读写比例压力矩阵验证。
- **工程质量门禁**：`main` 强制启用 10 项 CI 必过检查（Go `-race`、`govulncheck`、PG16 真 SQL 集成、迁移升级重入、Docker 冒烟、12 场景 E2E、Flutter、纯 Dart 全链路 E2E、文档与密钥扫描）与 GitHub Secret Scanning / Push Protection。

---

## 🚀 快速开始

### 1. 运行客户端（Windows）

前置要求：Flutter `3.47.x`、Visual Studio 2022（勾选「使用 C++ 的桌面开发」，**无需 Rust、无需 ATL**）、开启 Windows 开发者模式、`nuget.exe`。

```powershell
cd app
flutter pub get
flutter run -d windows
```

构建发行包 / 安装程序：

```powershell
pwsh scripts/build-windows-app.ps1
pwsh scripts/build-windows-installer.ps1
```

### 2. 部署 Go 服务端（Docker Compose）

```bash
cp deploy/.env.example deploy/.env
# 按需填入 POSTGRES_PASSWORD / DATABASE_URL / KB_MASTER_KEY / UPSTREAM_* 等配置
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build
curl http://127.0.0.1:8080/healthz
```

<details>
<summary>📂 展开查看仓库目录结构与本地测试命令</summary>

```text
app/                  纯 Flutter / Dart 客户端（Windows 全功能 / Android 轻量）
  lib/src/
    brand/            AppBrandConfig 白标配置与学校 Profile 注册
    core/             personal.db、三协议流式客户端、Turn/Tool/DCP、加密知识包、安全存储、课表/ICS
    capabilities/     能力分级注册表、伴读（reading）、辅导测验（tutor）、论文写作（paper）
    adapters/         可插拔校务适配器（campus_ynau）
    chat/ memory/ campus/ settings/ theme/ l10n/
server/               纯 Go 单二进制服务端与运维 CLI
  cmd/server/         HTTP API 服务入口
  cmd/admin-cli/      邀请码 / 兑换码 / 加密知识包签名发布 CLI
  internal/           config / pg / auth / limiter / entitlement / accounting / gate / ssrf / proxy / kb / httpapi
  migrations/         0001..0010.sql（幂等、单事务）
deploy/               Dockerfile.server、docker-compose.yml、Windows 安装包配置与部署文档
docs/                 ADR（含 ADR-21 / ADR-22）、v2 架构蓝图、需求、设计、接口与待办
scripts/              构建、冒烟、E2E、文档体检与密钥扫描脚本
```

```powershell
# Go 服务端（静态检查 + 竞态检测）
cd server; go vet ./...; go test -race -count=1 ./...

# Flutter 客户端（静态分析 + 全量 750+ 单元与集成测试）
cd app; flutter analyze; flutter test

# 仓库卫生门禁
python scripts/check_docs.py docs
python scripts/secret-scan.py --all
```

</details>

---

## 🗺 路线图

- [x] **v2.0.0-alpha.1（已发布预发布版）**
  - Wave 1–3 全量落地（纯 Dart 端侧 + 纯 Go 控制面 + 加密知识包租约 + 伴读/辅导/中英文论文工作台）
  - UI 重构与响应式布局、全栈边界/覆盖率测试（Go PG16 `78.6%` / Flutter `85.2%`）、1C/256M 与 1C1G/2C2G 容器压测、发版红队加固
  - 原子化 Pre-release 流水线上线（Releases 仅客户端，GHCR 仅服务端 `:preview`）
- [x] **v2.0.0-alpha.2（当前预发布版）**
  - 校务非课表入口（教务门户 / 成绩 / 图书馆内网 / 正版软件）接入本地受限 WebView（[#126](https://github.com/window-of-ynau/Window-of-YNAU/issues/126)）、伴读工作台支持本地 `.md` / `.txt` 导入（[#127](https://github.com/window-of-ynau/Window-of-YNAU/issues/127)）
  - 服务端统一上游号池接缝 `UpstreamPool`、4 协议 `ChatProtocolCodec`（补齐 Google Gemini 原生流式）、`Embedder` / `Reranker` 通用接口与 `pg.Store` 窄接口拆分（[#140](https://github.com/window-of-ynau/Window-of-YNAU/issues/140)）；客户端同步补齐 Gemini 并拆分 `main.dart` 壳层（[#141](https://github.com/window-of-ynau/Window-of-YNAU/issues/141)）
  - 移除 `redeem_codes` 冗余明文列（[#128](https://github.com/window-of-ynau/Window-of-YNAU/issues/128)）、修复并发闸门释放竞态（[#123](https://github.com/window-of-ynau/Window-of-YNAU/issues/123)）、CI 提速与依赖例行更新（[#124](https://github.com/window-of-ynau/Window-of-YNAU/issues/124) / [#125](https://github.com/window-of-ynau/Window-of-YNAU/issues/125)）
- [ ] **下一阶段核心演进：混合语义 RAG 与分级分发（[ADR-22](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md)）**
  - **Phase 0**：`Qwen3-Embedding-4B` 真实语料 A/B 量化实测（Hadamard+INT8 vs FP8-LUT，[#130](https://github.com/window-of-ynau/Window-of-YNAU/issues/130)）
  - **Phase 1**：PG16 `1024d halfvec` 热库 + MRL 动态切片下发 + `embed-query` / `rerank` 缓存接口（[#131](https://github.com/window-of-ynau/Window-of-YNAU/issues/131)）
  - **Phase 2**：端侧 `YNKB2`（`LZ4` + Hadamard 8-bit 向量 + 预分词 FTS5 RRF + 按需 `Qwen3-Reranker-0.6B`，[#132](https://github.com/window-of-ynau/Window-of-YNAU/issues/132)）
  - **Phase 3**：非对称查询蒸馏（`yunong-query-0.6B` 对齐 `4B` 空间）与 PC 独显探测本地隐私侧车（[#133](https://github.com/window-of-ynau/Window-of-YNAU/issues/133)）

---

## 📚 文档导航

| 文档 | 内容 |
| :--- | :--- |
| [v2 架构与迁移方案](docs/v2-架构与迁移方案.md) | 纯 Dart 端侧 + 纯 Go 后端总体拓扑、数据模型与三波次交付记录 |
| [ADR-21：v2 纯 Dart + Go 平台架构](docs/adr/0021-v2-dart-go-platform.md) | 去 Rust、加密知识包租约与白标底座解耦的核心决策 |
| [ADR-22：商业知识库混合 RAG 与 MRL 分发](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md) | `Qwen3-Embedding-4B` 母本、分级维度、`LZ4+YNKB2`、量化误差补偿与蒸馏路线 |
| [架构决策总览（ADR）](docs/04-ADR.md) | 全部 22 条架构决策与边界索引 |
| [部署与发布指南](deploy/README.md) | Docker Compose、数据库迁移、Pre-release / 正式版自动路由与安装验证 |
| [系统设计](docs/02-系统设计文档.md) · [接口契约](docs/03-接口文档.md) | 详细模块设计、HTTP / SSE 与 WebView 桥接规范 |

---

## 🤝 贡献、许可与安全

- **贡献规范**：请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)（遵循 Issue-first 审计工作流与 Conventional Commits）。
- **双许可协议**：个人学习、校内使用与开源衍生遵循 [AGPL-3.0](LICENSE)；闭源商用或企业内部私有部署见 [LICENSING.md](LICENSING.md)。
- **安全边界与漏洞上报**：严禁提交任何 `.env`、Cookie、API Key 或商业知识包明文；发现安全问题请按 [SECURITY.md](SECURITY.md) 通过 GitHub Security Advisory 私有上报。
