# 贡献指南（Contributing Guide）

> **云农之窗（Window of YNAU）核心信条**：凭据不出端，隐私在本地，商业知识包加密分发。  
> 动手前请先通读 [docs/04-ADR.md](docs/04-ADR.md) 前三条以及 [ADR-21](docs/adr/0021-v2-dart-go-platform.md) / [ADR-22](docs/adr/0022-kb-hybrid-rag-and-mrl-distribution.md)。

---

## 1. 协作流程与分支策略（Issue-First 可审计规范）

1. **新功能 / 重大改动先提 Issue，再开 PR**：
   - 先创建结构化 GitHub Issue 明确背景、范围与验收标准，设计排期与落地解耦、全程可审计；
   - PR 描述使用 `Closes #<num>` 关联对应 Issue。
2. **分支规则**：
   - `main` 为受保护主干（强制线性历史 `required_linear_history`、10 项必过 CI 检查、仅接受 Squash Merge）；
   - 功能与修复分支统一从 `main` 切出，命名如 `feat/<短描述>`、`fix/<短描述>`、`chore/<短描述>`、`docs/<短描述>`，合并后立即删除；
   - `archive/v0.9-rust-era` 为旧 Rust 时代只读归档分支，禁止继续开发；
   - `EXP` 为纯 Python 实验分支（见第 8 节）。
3. **发版策略（默认 Pre-release）**：
   - 常规迭代通过 SemVer 预发布标签（`vX.Y.Z-alpha.N` / `vX.Y.Z-beta.N` / `vX.Y.Z-rc.N`）触发自动发布 → GitHub Releases 标记为 **Pre-release**（仅客户端安装包），GHCR 推送 `:<tag>` 与 `:preview`（**绝不覆盖 `:latest`**）；
   - 仅在明确批准正式发版时才打无后缀 `vX.Y.Z` 标签。

---

## 2. Commit 约定（Conventional Commits）

格式：`<type>(<scope>): <subject>`

- **type**：`feat` / `fix` / `docs` / `refactor` / `test` / `perf` / `bench` / `build` / `ci` / `chore`
- **scope**：`app` / `server` / `kb` / `campus` / `deploy` / `docs` / `ci` / `deps` / `bench` / `adr`
- **subject**：简洁祈使句、不带句号，中英文皆可；正文说明“为什么”而非复述 diff
- **破坏性变更**：type 后加 `!`（如 `feat(kb)!: ...`），并在正文注明 `BREAKING CHANGE:`

示例：

```text
feat(kb): 新增 YNKB2 LZ4 压缩与 Hadamard 8-bit 混合检索
fix(server): 修复 /api/v1/chat/stream 限流响应缺少 Retry-After 头
docs(adr): 落盘 ADR-22 商业知识库混合检索与 MRL 分发架构
chore(deps): 升级 github.com/jackc/pgx/v5 至 v5.14.1
```

---

## 3. 本地开发环境与检查（v2 纯 Go + 纯 Dart）

### 必跑检查清单

```powershell
# 1. Go 服务端（格式化 / 静态检查 / 竞态单测 / 双二进制构建）
cd server
gofmt -l .
go vet ./...
go test -race -count=1 ./...
go build ./cmd/server
go build ./cmd/admin-cli

# 2. Flutter 客户端（静态分析 + 全量单元/集成测试）
cd ../app
flutter pub get
flutter analyze
flutter test

# 3. 仓库卫生门禁（文档表格与链接 + 密钥扫描）
cd ..
python scripts/check_docs.py docs
python scripts/secret-scan.py --all
```

> [!TIP]
> **端侧中文文案硬门禁**：`app/test/t7_i18n_strings_test.dart` 会严格校验 `app/lib/src/**` 中的裸中文数量。新增任何界面或提示中文文案，请一律放入 `app/lib/src/l10n/*.dart` 对应文件，避免触发回归失败。

---

## 4. 构建 Windows 客户端与本地 Docker 服务端

### 构建 Windows 桌面客户端（纯 Flutter/Dart，零 Rust 依赖）

```powershell
pwsh scripts/build-windows-app.ps1          # Release 构建
pwsh scripts/build-windows-app.ps1 -Debug   # Debug 快速验证
pwsh scripts/build-windows-installer.ps1    # 打包 Inno Setup 安装程序（需 ISCC）
```

Windows 本地构建前置条件：

| 条件 | 缺失时的表现 | 解决方法 |
| :--- | :--- | :--- |
| **Windows 开发者模式** | Flutter 创建插件符号链接失败 | 设置 → 系统 → 开发者选项 → 开启开发人员模式 |
| **`nuget.exe` 在 PATH** | `MSB3073 … NUGET-NOTFOUND` | `winget install Microsoft.NuGet`（`flutter_inappwebview` Windows 依赖） |
| **VS2022 C++ 桌面工具链** | 链接器报缺 `kernel32.lib` / `crypt32.lib` | Visual Studio Installer 勾选「使用 C++ 的桌面开发」（**无需 ATL、无需 Rust**） |

### 使用 Docker Compose 运行服务端 + PostgreSQL 16

```bash
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build
curl http://127.0.0.1:8080/healthz
```

- 服务端容器默认绑定 `YUNONG_BIND=0.0.0.0:8080`；PostgreSQL 仅在 compose 内部网络可达，不直接暴露宿主机端口。
- 数据库迁移文件位于 `server/migrations/0001..NNNN_*.sql`：**只增不改**已合入迁移，且必须满足幂等（`IF NOT EXISTS`）与单事务可执行。

---

## 5. 密钥扫描与安全钩子（铁律）

**代码、测试、文档、示例与提交信息中严禁出现真实密钥、Token 或含密码 DSN。** 示例值统一使用 `sk-test-` 前缀（扫描器白名单放行）。

每台开发机建议一次性安装仓库 pre-commit 钩子：

```bash
bash scripts/install-hooks.sh                 # Linux / macOS / Git Bash
powershell -File scripts/install-hooks.ps1    # Windows PowerShell
```

| 阶段 | 工具 | 行为 |
| :--- | :--- | :--- |
| 本地 `git commit` | `.git/hooks/pre-commit` → `scripts/secret-scan.py --staged` | 命中即拒绝提交 |
| PR / `push` | CI `密钥扫描（secret scanning）` + GitHub Push Protection | 命中即阻断 |

如误报需临时放行（不建议常态使用），可通过 `ALLOW_SECRET=1 git commit ...` 并尽快改写示例值。若真实密钥不慎外泄，请立即按 [SECURITY.md](SECURITY.md) 第 2 节吊销轮换。

---

## 6. PR 审查与 CI 必过项

提交 PR 请完整填写 `.github/pull_request_template.md`，并确保 `main` 分支保护必需项 **`CI 门禁汇总`** 全绿（`ci.yml` 按变更路径分流并由汇总门禁收口）：

1. `文档与密钥扫描`（始终运行：`check_docs.py` + `secret-scan.py`）
2. `Go（fmt / vet / race / build / govulncheck）`（改动 `server/**`）
3. `PostgreSQL（迁移 + 真实 SQL 集成测试）`（改动 `server/**`）
4. `服务端镜像（build + 冒烟 + 端到端闭环）`（改动 `server/**` / `deploy/**`）
5. `Flutter（analyze / 全量与零跳过测试）`（改动 `app/**`）
6. `Android APK（纯 Dart arm64-v8a）`（改动 `app/android/**` / `app/pubspec.*` 或 `push main`）

---

## 7. ADR 先行原则与代码风格

**先定边界，再写代码。** 凡涉及信任域/凭据边界、商业知识包加解密或分发格式、协议契约、存储选型或并发口径的重大变更，必须先在 `docs/adr/` 落盘或修订 ADR 并同步 `docs/04-ADR.md`。

- **格式化**：遵循 `.editorconfig`（UTF-8 / LF）；Go 使用 `gofmt`，Dart 使用 `dart format`。
- **模块解耦**：通用教育底座代码不得直接 `import` 特定高校适配器（如 `adapters/campus_ynau/`），保持白标可插拔性。
- **测试导向**：优先补充边界条件测试与故障注入测试；新增服务端 SQL 行为须覆盖真实 PostgreSQL 16 集成测试。

---

## 8. Python / 实验分支（`EXP`）

对于纯 Python 工具、评测基准或前沿实验（如语料清洗、量化小基准、非对称查询蒸馏脚本）：

- 开发期辅助脚本（评测/构建/扫描）放在 `scripts/` 或 `bench/`，**不进入客户端安装包、不成为运行时硬依赖**；
- 独立实验代码可放在 `EXP` 分支的 `experiments/<特性名>/` 目录（不参与主线构建），自带 `README.md` 与 `requirements.txt`，严禁放入凭据或真实校务数据。详见 [experiments/README.md](experiments/README.md)。
