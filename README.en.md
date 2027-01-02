# Window of YNAU · 云农之窗 (v2)

[中文](README.md) | **English**

> A local-first education & academic workbench — **pure Flutter/Dart client + pure Go (`chi/v5`) control-plane server**.
> Credentials and personal study data stay on device; commercial knowledge packs run encrypted locally with time-limited DEK leases.

---

## What it is

A desktop (Windows full workbench) and mobile (Android lightweight) study & academic client built around a white-label core (`AppBrandConfig` / `BrandRegistry`) with the YNAU campus adapter cleanly isolated:

1. **AI Workbench** — multi-session chat, interactive document reading (`ReadingPage`), step-by-step Socratic tutor (`TutorPage`), bilingual academic paper search & `.docx` writing workbench (`PaperWorkbenchPage`), and L1/L2/L3 learner memory;
2. **Commercial Encrypted Knowledge Packs** — AES-256-GCM encrypted local packs (`kb_<pack_id>.enc.db`), Ed25519-signed incremental diffs, 24–72h DEK leases, in-memory SQLite FTS5 search, and built-in `kb_search` chat tool;
3. **Optional Campus Adapter** — isolated YNAU timetable & portal adapter where campus cookies never leave the local WebView.

### Design principles

| Principle | Consequence |
|---|---|
| **Credentials never leave the device** | Campus session cookies stay in the local WebView profile; API keys and DEK leases use Windows DPAPI / Android KeyStore. |
| **Decoupled dual-track auth** | Local features and BYOK work with zero login. Own email accounts govern cloud plans, hosted search, and encrypted KB leases independently of campus SSO. |
| **The cloud is a thin control plane** | The single-binary Go server handles auth, entitlements, KB leases/diffs, and streaming proxy — it **never stores user chat transcripts or personal notes**. |
| **Zero-LLM deterministic compaction** | Long conversations use DSH-DCP deterministic compaction with `memory://` restore references instead of burning extra LLM calls. |

## Architecture (v2 · ADR-21)

```
Flutter / Dart Client (Windows full workbench + Android lightweight; zero Rust FFI)
  ├─ Unified personal.db (SQLite + FTS5 WAL, sessions, messages, L1/L2/L3 memory, timetable)
  ├─ Pure-Dart ModelClient (OpenAI Completions / Responses / Anthropic Messages SSE)
  ├─ TurnEngine + ToolRegistry (memory_search/save/restore, kb_search, timetable_query, web_search)
  ├─ Commercial Encrypted KB Engine (AES-256-GCM, Ed25519 diff verify, in-memory FTS5)
  ├─ Native MethodChannel('yunong/secure_storage') (Windows DPAPI / Android KeyStore)
  └─ Isolated Campus Adapter (app/lib/src/adapters/campus_ynau/)
          │
          ▼ (optional: own account for cloud plan / hosted search / KB packs)
Go Server (single binary: go-chi/chi/v5 + pgx/v5 + PostgreSQL 16 pgvector)
  ├─ Auth: Argon2id, opaque tokens, refresh rotation + reuse family revocation, invite codes
  ├─ Entitlements: redeem codes, time-based plans, server-side model allowlist
  ├─ Commercial KB: KEK-wrapped DEKs, Ed25519 signed incremental diffs, 24–72h DEK leases
  └─ Hardened Streaming Proxy: SSRF dialer, concurrency gate, usage sampling, audit log
```

## Repository layout

```
app/            Pure Flutter/Dart client (Windows + Android)
server/         Pure Go server (cmd/server, cmd/admin-cli, internal/*, migrations/)
deploy/         Multi-stage Go Dockerfile, Docker Compose, env template
docs/           PRD, system design, API contracts, ADRs (incl. ADR-21)
scripts/        Build/installer scripts, E2E & Docker boundary runners, secret scan
```

## Quick start

```bash
# Go server tests (with race detector)
cd server && go vet ./... && go test -race ./...

# Flutter client static analysis & full test suite
cd app && flutter analyze && flutter test

# Run the Go server + PostgreSQL 16 locally via Docker Compose
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build

# Build the Windows desktop app (pure Flutter/Dart, no Rust DLL)
pwsh scripts/build-windows-app.ps1
```

## Quality gates

CI runs nine required checks on every PR and push:
- **Go** (`gofmt`, `go vet`, `go test -race`, `server` & `admin-cli` build)
- **Flutter** (`flutter analyze`, full `flutter test`)
- **Pure-Dart E2E** (zero-skip SSE, TurnEngine/DCP, KB crypto, UI & fault-injection suites)
- **Docs** (table & relative-link verification)
- **Migrations** (PG16 + `pgvector` single-transaction fresh & upgrade paths)
- **PostgreSQL** (`go test -race` real SQL integration tests)
- **Docker** (`deploy/Dockerfile.server` build + `scripts/docker-smoke.sh`)
- **E2E Chat Loop** (`scripts/e2e-chat.py` against mock upstream + PG16)
- **Security** (`govulncheck` + `scripts/secret-scan.py`) plus Android `arm64-v8a` APK build.

## Documentation

| Document | Contents |
|---|---|
| [docs/01-产品需求文档.md](docs/01-产品需求文档.md) | Requirements, milestones, acceptance criteria |
| [docs/02-系统设计文档.md](docs/02-系统设计文档.md) | System architecture, data model, key flows |
| [docs/03-接口文档.md](docs/03-接口文档.md) | HTTP API, SSE wire contract, WebView bridge |
| [docs/04-ADR.md](docs/04-ADR.md) | Architecture decision records (incl. [ADR-21](docs/adr/0021-v2-dart-go-platform.md)) |
| [docs/v2-架构与迁移方案.md](docs/v2-架构与迁移方案.md) | v2 pure Go + pure Dart migration & commercialization blueprint |

## License

Dual-licensed: **AGPL-3.0-or-later** for open use, plus a commercial license for proprietary integration. See `LICENSE` and ADR-14.
