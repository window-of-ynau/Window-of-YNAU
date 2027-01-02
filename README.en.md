<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="design/icon/v3/icon-256.png" />
  <source media="(prefers-color-scheme: light)" srcset="design/icon/v1/icon-256.png" />
  <img src="design/icon/v1/icon-256.png" width="96" height="96" alt="Window of YNAU" />
</picture>

# Window of YNAU · 云农之窗

**Local-First Education & Academic AI Workbench · Pure Flutter/Dart Client + Pure Go Control Plane**

[![CI](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml/badge.svg)](https://github.com/window-of-ynau/Window-of-YNAU/actions/workflows/ci.yml)
[![Pre-release](https://img.shields.io/github/v/release/window-of-ynau/Window-of-YNAU?include_prereleases&label=Pre-release&color=A9583E)](https://github.com/window-of-ynau/Window-of-YNAU/releases)
[![GHCR](https://img.shields.io/badge/GHCR-yunong--server%3Apreview-1f6feb?logo=docker&logoColor=white)](https://github.com/orgs/window-of-ynau/packages)
[![Flutter](https://img.shields.io/badge/Client-Flutter%20%2F%20Pure%20Dart-02569B?logo=flutter&logoColor=white)](app/pubspec.yaml)
[![Go](https://img.shields.io/badge/Server-Go%201.27%20%2F%20chi%2Fv5-00ADD8?logo=go&logoColor=white)](server/go.mod)
[![License](https://img.shields.io/badge/License-AGPL--3.0%20%2B%20Commercial-2ea44f)](LICENSING.md)

[简体中文](README.md) · **English**

[Downloads](#-downloads--distribution) · [Features](#-features--platform-matrix) · [Architecture](#-architecture-v2) · [Quick Start](#-quick-start) · [Roadmap](#-roadmap) · [Docs](#-documentation)

</div>

> [!IMPORTANT]
> **Core Security Invariants**: **Credentials never leave the device** (campus cookies stay inside the local WebView profile; API keys & DEK leases live in Windows DPAPI / Android KeyStore), **personal study data stays local** (the cloud never stores chat transcripts or notes), and **commercial knowledge packs ship encrypted** with Ed25519-signed incremental diffs and 24–72h DEK leases.

> [!NOTE]
> Currently publishing on the **v2 Pre-release channel** ([`v2.0.0-alpha.2`](https://github.com/window-of-ynau/Window-of-YNAU/releases/tag/v2.0.0-alpha.2)). The legacy v0.9 Rust + Flutter snapshot is permanently archived on branch `archive/v0.9-rust-era`.

---

## 📦 Downloads & Distribution

Client binaries and server containers are strictly separated: **GitHub Releases** hosts desktop & mobile installers only; **GitHub Packages (GHCR)** exclusively hosts the Go control-plane container.

| Artifact | Platform | Channel | Notes |
| :--- | :--- | :--- | :--- |
| **Windows Installer** | Windows 10/11 (x64) | [GitHub Releases](https://github.com/window-of-ynau/Window-of-YNAU/releases) | `WindowOfYNAU-*-setup.exe` (full workbench + `SHA256SUMS-windows.txt`) |
| **Android APK** | Android (arm64-v8a) | [GitHub Releases](https://github.com/window-of-ynau/Window-of-YNAU/releases) | `WindowOfYNAU-*-android-arm64.apk` (lightweight companion + `SHA256SUMS-android.txt`) |
| **Go Server Image** | Linux (Docker) | [GitHub Packages](https://github.com/orgs/window-of-ynau/packages) | `ghcr.io/window-of-ynau/yunong-server:preview` (plus immutable `:vX.Y.Z-alpha.N`) |

---

## ✨ Features & Platform Matrix

Built around a **white-label education workbench core** (`AppBrandConfig` / `BrandRegistry`) with the YNAU campus adapter cleanly isolated in `app/lib/src/adapters/campus_ynau/` for easy multi-school or commercial education reuse.

| Capability | Windows PC (Full) | Android (Lightweight) | Highlights |
| :--- | :---: | :---: | :--- |
| **Streaming AI Chat & Tool Loop** | ✅ Full | ✅ Full | Pure-Dart OpenAI Completions / Responses / Anthropic Messages SSE clients + stateful `TurnEngine` |
| **DSH-DCP Deterministic Compaction** | ✅ Full | ✅ Full | Zero-LLM context compaction with `memory://` restore links and editable L1–L3 learner memory |
| **Encrypted Commercial KB Packs** | ✅ Full | ✅ Lightweight | Disk-encrypted `AES-256-GCM` + `Ed25519` incremental diffs + in-memory SQLite FTS5 (`YNKB2` hybrid RAG planned in [ADR-22](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md)) |
| **Interactive Reading & Socratic Tutor** | ✅ Split Workbench | ✅ Quick Review | Document reading notes, step-by-step guided problem solving, quizzes & error notebook |
| **Bilingual Paper Search & Writing** | ✅ Full Workbench | ⏸ Folded | OpenAlex / Crossref / arXiv search, strict citation-ID binding (**GB/T 7714** & **APA 7th**), pure-Dart Markdown / `.docx` export |
| **Campus Portal & Timetable / ICS** | ✅ Full | ✅ Full | Allowlisted local WebView, rowspan & odd/even week timetable parsing, one-click `.ics` calendar export |

### Commercial Dual-Channel Model

| Tier | Cloud Login | Local Features | LLM & Web Search | Commercial KB Packs | Cloud Cost |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **Free (BYOK)** | Optional (none required) | ✅ Forever | Direct from device with user's own keys | Public sample packs only | **≈ 0** |
| **Paid Plan** | Independent email account | ✅ Full | Hardened Go streaming & search proxy | Signed incremental sync + 24–72h DEK leases | Bounded by gates & quotas |

---

## 🏗 Architecture (v2)

```mermaid
flowchart LR
    subgraph Client["Pure Flutter / Dart Client (Zero Rust FFI)"]
        UI["Workbench UI\nChat / Reading / Tutor / Paper / Campus"]
        ENGINE["TurnEngine · DSH-DCP\nPure-Dart 3-Protocol SSE Client"]
        PDB[("personal.db\nSQLite + FTS5 WAL")]
        KDB[("kb_<id>.enc.db\nAES-256-GCM + Memory FTS5")]
        SEC["Native Secure Storage\nDPAPI / AndroidKeyStore"]
        WV["Allowlisted WebView\nCookies Stay On Device"]
        UI --> ENGINE
        ENGINE --> PDB
        ENGINE --> KDB
        ENGINE --> SEC
        UI --> WV
    end

    subgraph Cloud["Single-Binary Go Control Plane (go-chi/chi/v5)"]
        API["Argon2id Auth · Entitlements\nConcurrency Gate · SSRF Dialer"]
        PROXY["LLM Streaming Proxy\nHosted Search Proxy"]
        KBSVC["Ed25519 Signed KB Diffs\n24~72h DEK Leases"]
        PG[("PostgreSQL 16\n+ pgvector")]
        API --> PG
        KBSVC --> PG
    end

    UP["Upstream LLM / Search APIs\nOpenAlex · Crossref · arXiv"]

    ENGINE -. "BYOK Direct (Keys Stay On Device)" .-> UP
    ENGINE -- "Plan Proxy / KB Sync & Lease" --> API
    API --> PROXY --> UP
    API --> KBSVC
```

---

## 🚀 Quick Start

```bash
# 1. Run Go server + PostgreSQL 16 locally via Docker Compose
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build
curl http://127.0.0.1:8080/healthz

# 2. Run the Windows desktop client (pure Flutter/Dart — no Rust, no ATL)
cd app && flutter pub get && flutter run -d windows
```

<details>
<summary>🧪 Local verification & repository layout</summary>

```bash
# Go server checks (race detector)
cd server && go vet ./... && go test -race -count=1 ./...

# Flutter client analysis & 750+ tests
cd app && flutter analyze && flutter test

# Docs & secret hygiene checks
python scripts/check_docs.py docs
python scripts/secret-scan.py --all
```

```text
app/            Pure Flutter/Dart client (Windows full + Android lightweight)
server/         Pure Go server (cmd/server, cmd/admin-cli, internal/*, migrations/)
deploy/         Multi-stage Go Dockerfile, Docker Compose, Windows installer & release docs
docs/           PRD, system design, API contracts, ADRs (incl. ADR-21 & ADR-22)
scripts/        Build/installer scripts, E2E & Docker boundary runners, doc/secret checks
```

</details>

---

## 🗺 Roadmap

- [x] **v2.0.0-alpha.1 (Pre-release Live)** — Full pure-Dart + pure-Go rewrite, encrypted KB leases, bilingual academic workbench, 1C/256M & 1C1G/2C2G stress verification, atomic client/server split release pipeline.
- [x] **v2.0.0-alpha.2 (Current Pre-release)** — Allowlisted local WebView for all campus entries ([#126](https://github.com/window-of-ynau/Window-of-YNAU/issues/126)), `ReadingPage` local `.md`/`.txt` import ([#127](https://github.com/window-of-ynau/Window-of-YNAU/issues/127)), unified `UpstreamPool` + 4-protocol codecs incl. Google Gemini + `Embedder`/`Reranker` seams & shell split ([#140](https://github.com/window-of-ynau/Window-of-YNAU/issues/140), [#141](https://github.com/window-of-ynau/Window-of-YNAU/issues/141)), redeem plaintext column removal ([#128](https://github.com/window-of-ynau/Window-of-YNAU/issues/128)), and gate/CI/dependency hardening ([#123](https://github.com/window-of-ynau/Window-of-YNAU/issues/123)–[#125](https://github.com/window-of-ynau/Window-of-YNAU/issues/125)).
- [ ] **Hybrid Vector RAG & MRL Distribution ([ADR-22](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md))** — Quantization A/B benchmark ([#130](https://github.com/window-of-ynau/Window-of-YNAU/issues/130)) → PG16 `1024d halfvec` & MRL slicing ([#131](https://github.com/window-of-ynau/Window-of-YNAU/issues/131)) → Client `YNKB2` LZ4 + Hadamard 8-bit + Reranker ([#132](https://github.com/window-of-ynau/Window-of-YNAU/issues/132)) → Asymmetric `0.6B-Query` distillation & PC GPU local privacy sidecar ([#133](https://github.com/window-of-ynau/Window-of-YNAU/issues/133)).

---

## 📚 Documentation

| Document | Description |
| :--- | :--- |
| [docs/v2-架构与迁移方案.md](docs/v2-架构与迁移方案.md) | v2 pure-Dart + pure-Go architecture & commercialization blueprint |
| [docs/adr/0021-v2-dart-go-platform.md](docs/adr/0021-v2-dart-go-platform.md) | ADR-21: pure Dart/Go convergence, encrypted KB leases & white-label decoupling |
| [docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md) | ADR-22: Hybrid RAG, `Qwen3-Embedding-4B` MRL distribution & quantization compensation |
| [docs/04-ADR.md](docs/04-ADR.md) | Full index of all 22 Architecture Decision Records |
| [deploy/README.md](deploy/README.md) | Docker Compose, migrations, pre-release vs stable release automation |

---

## 🤝 Contributing, License & Security

- Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a PR (Issue-first workflow & Conventional Commits).
- Dual-licensed: **[AGPL-3.0](LICENSE)** for open & academic use, plus a commercial license for proprietary deployment — see [LICENSING.md](LICENSING.md).
- Report security issues privately via GitHub Security Advisory — see [SECURITY.md](SECURITY.md).
