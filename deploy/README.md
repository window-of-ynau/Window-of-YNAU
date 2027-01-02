# deploy · 部署与上线（v2 纯 Go 服务端）

这套文件负责把 **v2 纯 Go（`go-chi/chi/v5` + `pgx/v5`）服务端** 与 **PostgreSQL 16 (`pgvector`)** 跑起来，涵盖多阶段镜像、单机 Compose、环境变量模板、数据库迁移、生产反代与发布流水线。

相关文档：[docs/03-接口文档.md](../docs/03-接口文档.md)、[docs/v2-架构与迁移方案.md](../docs/v2-架构与迁移方案.md)、[docs/adr/0021-v2-dart-go-platform.md](../docs/adr/0021-v2-dart-go-platform.md)。

---

## 目录内容

| 文件 | 用途 |
|---|---|
| `Dockerfile.server` | 多阶段构建：`golang:1-bookworm` 静态编译 `yunong-server` → `debian:bookworm-slim` 运行，非 root（uid/gid `10001`），仅含二进制与 CA 证书 |
| `docker-compose.yml` | `db`（`pgvector/pgvector:pg16`，仅内网）+ `migrate`（一次性单事务迁移）+ `server`（`8080`，只读根文件系统 + `cap_drop: ALL`） |
| `docker-compose.magpie.yml` | Compose 叠加模板：挂载内网 headless/自定义 MagPie 统一上游网关（不暴露宿主机端口） |
| `migrate.sh` | 按 `schema_migrations` 幂等单事务执行 `server/migrations/*.sql` |
| `.env.example` | 环境变量模板；复制为 `deploy/.env` 后填写，`.env` 永不进 Git |

---

## 前置条件与首次启动

1. 安装 Docker Engine + Compose v2（`docker compose version` 可用）。
2. 生成商业加密知识包主密钥与 Ed25519 签名密钥对（可选，启用商业知识包时必填）：

```bash
cd server && go run ./cmd/admin-cli keygen
# 输出 KB_MASTER_KEY（32字节 hex）、KB_SIGNING_PRIVATE_KEY（base64 seed）与公钥
```

3. 准备 `deploy/.env` 并启动：

```bash
cp deploy/.env.example deploy/.env
# 填写 POSTGRES_PASSWORD、DATABASE_URL、YUNONG_SAMPLE_SALT（>=32字节）、ADMIN_TOKEN、KB_MASTER_KEY、KB_SIGNING_PRIVATE_KEY

docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --build
docker compose --env-file deploy/.env -f deploy/docker-compose.yml ps
docker compose --env-file deploy/.env -f deploy/docker-compose.yml logs -f server
```

默认只监听宿主机 `127.0.0.1:8080`；真机内网联调可临时设 `SERVER_BIND=0.0.0.0`，**生产公网务必走 HTTPS 反代**。

---

## 统一上游网关接入（MagPie 叠加模式）

需要通过 MagPie 等统一网关收敛多协议（Chat / Embedding / Rerank）、会话亲和与预响应头故障切换时，可叠加 `docker-compose.magpie.yml` 启动：

```bash
# 在 deploy/.env 中填写 MAGPIE_IMAGE 与 UPSTREAM_GATEWAY_KEY 后启动
docker compose --env-file deploy/.env -f deploy/docker-compose.yml -f deploy/docker-compose.magpie.yml up -d --build
```

关键环境变量：

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `UPSTREAM_GATEWAY_URL` | 空（直连模式） | 统一网关基地址，支持逗号分隔多个节点（如 `http://magpie-a:3425,http://magpie-b:3425`）；仅作为各能力未配置专用 URL 时的回退，专用 `UPSTREAM_*_URL` 与 `UPSTREAM_BASE_URL` 优先级更高 |
| `UPSTREAM_GATEWAY_KEY` | 空 | 统一网关鉴权密钥（仅服务端持有，日志中自动脱敏为 `[REDACTED]`） |
| `UPSTREAM_SEND_SESSION_HEADER` | 配置了网关 URL 时为 `true`，否则 `false` | 启用后向网关透传 `X-Magpie-Session` 与 `X-Request-ID`，用于同会话路由亲和 |
| `UPSTREAM_MAX_ATTEMPTS` | 单节点 `1`，多节点 `2`（范围 `[1, 4]`） | 写 SSE 响应头前（或 Search/Embedding/Rerank 建连/408/429/5xx）失败时的最大尝试次数；已写入 SSE `event: meta` 后绝不重试 |
| `YUNONG_ALLOW_PRIVATE_UPSTREAM` | `false` | 容器内网访问 `http://magpie:3425` 等私有地址时必须设为 `true` |

---

## 数据库迁移（`server/migrations/*.sql`）

`docker-compose.yml` 已内置 `migrate` 服务自动按序单事务应用 `server/migrations/0001..0010+.sql`。手动执行方式：

```bash
for f in server/migrations/*.sql; do
  docker compose --env-file deploy/.env -f deploy/docker-compose.yml exec -T db \
    psql -U yunong -d yunong -v ON_ERROR_STOP=1 -1 -f - < "$f"
done
```

> 关键约束：**文件级 `-1`（单事务）不可省略**（保护 `DROP CONSTRAINT → ADD CONSTRAINT` 原子性）；`CREATE DATABASE` 等不能在事务块里执行的语句不要带 `-1`。

---

## 常用运维命令（`admin-cli`）

`server/cmd/admin-cli` 提供零 Web 后台的最小运维能力（也可调用受 `ADMIN_TOKEN` 保护的 `/internal/admin/*` 接口）：

```bash
cd server
go run ./cmd/admin-cli keygen
go run ./cmd/admin-cli invite-create --db "$DATABASE_URL" --batch launch --count 20 --max-uses 1 --days 30
go run ./cmd/admin-cli redeem-create --db "$DATABASE_URL" --plan plan_30d --days 30 --count 10 --batch launch
go run ./cmd/admin-cli kb-publish    --db "$DATABASE_URL" --pack-id ynau-core --name "核心知识包" --file entries.json
go run ./cmd/admin-cli user-disable  --db "$DATABASE_URL" --user-id "<uuid>"
```

---

## 冒烟与受限容器边界验证

```bash
# 1. 镜像冒烟（检查非空二进制、40 位 GIT_SHA label、uid=10001、/healthz & /readyz）
docker build -f deploy/Dockerfile.server --build-arg GIT_SHA=$(git rev-parse HEAD) -t yunong-server:ci .
bash scripts/docker-smoke.sh yunong-server:ci

# 2. 对话端到端闭环（mock 上游 + PG16 + 服务端容器）
python3 scripts/e2e-chat.py --image yunong-server:ci

# 3. 资源受限容器边界与 SIGKILL 恢复测试（--cpus=1 --memory=256m --read-only --pids-limit=128）
python3 scripts/docker-boundary-test.py
```

实测基准（同宿 Docker 内网，关闭 swap，零错误零 OOM）：
- **极限 1C1G（Go 0.5C/512M + PG 0.5C/512M）**：80R/20W 混合 **~1,239 RPS**（P50 5.9ms），Go 峰值内存 **~36 MiB**；
- **常规 2C2G（Go 1.0C/1G + PG 1.0C/1G）**：80R/20W 混合 **~2,614 RPS**（P50 5.9ms），Go 峰值内存 **~17 MiB**。

---

## 生产反向代理 + TLS（必须关闭响应缓冲）

SSE 流式输出必须关闭反代缓冲，否则首字延迟（TTFT）会被攒成整块。

### Caddy（自动 HTTPS）

```caddyfile
api.yunong.example.com {
	encode zstd gzip
	reverse_proxy 127.0.0.1:8080 {
		flush_interval -1
	}
}
```

### Nginx

```nginx
server {
    listen 443 ssl http2;
    server_name api.yunong.example.com;
    ssl_certificate     /etc/letsencrypt/live/api.yunong.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/api.yunong.example.com/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_read_timeout 3600s;
    }
}
```

> 建议：保留 `X-Request-Id`；配置 `TRUSTED_PROXIES` 仅信任反代 IP，避免伪造 `X-Forwarded-For` 绕过限流；宿主机务必开启 NTP（UTC 时钟决定套餐与 DEK 租约边界）。

---

## CI 门禁与分支保护对齐（v2 精简版 · Issue #135）

`ci.yml` 采用**变更路径分流 + 统一汇总门禁**结构，GitHub `main` 分支保护只需锁定单一必过检查 **`CI 门禁汇总`**（兼容路径分流跳过，避免单 job 改名导致静默失效）：

| CI Job ID | 显示名（`ci.yml`） | 触发条件 | 说明 |
| :--- | :--- | :--- | :--- |
| `changes` | `变更路径分流` | 始终运行（~4s） | PR 按变更文件路由；`push main` 全量触发 |
| `hygiene` | `文档与密钥扫描` | 始终运行（~6s） | `scripts/check_docs.py docs` + `scripts/secret-scan.py --all` |
| `go` | `Go（fmt / vet / race / build / govulncheck）` | `server/**` | Go 格式化、vet、`-race` 单测、双二进制构建与 `govulncheck` |
| `server-pg` | `PostgreSQL（迁移 + 真实 SQL 集成测试）` | `server/**` | 单次 PG16 容器冷启，覆盖全量/升级/重入迁移与真实 SQL 集成测试 |
| `server-docker-e2e` | `服务端镜像（build + 冒烟 + 端到端闭环）` | `server/**` / `deploy/**` | 单次 `docker build`，串联 `docker-smoke.sh` 与 `e2e-chat.py` |
| `flutter` | `Flutter（analyze / 全量与零跳过测试）` | `app/**` | `flutter analyze` + 4 核并发全量测试 + 0 skip 防假绿断言 |
| `android-apk` | `Android APK（纯 Dart arm64-v8a）` | `app/android/**` / `app/pubspec.*` / `push main` | Gradle 分发包缓存 + 严格单 ABI `arm64-v8a` 校验 |
| `ci-gate` | **`CI 门禁汇总`**（分支保护必需项） | 始终运行 | 汇总全部受影响检查域结果，任一失败即阻断合并 |

---

## 发布流程（`release.yml`）

- 推送 `v*` 标签触发 `.github/workflows/release.yml`（需指向 `main` 且与 `app/pubspec.yaml` 版本对齐，支持 SemVer 预发布后缀如 `v2.0.0-alpha.1` / `v2.0.0-beta.1` / `v2.0.0-rc.1`）。
- **预发布 vs 正式版自动分流**：
  - **预发布标签**（含 `-`，如 `v2.0.0-alpha.1`）：GitHub Releases 自动标为 **Pre-release**（`make_latest=false`），GHCR 仅推 `:<tag>` 与 `:preview`，**绝不覆盖 `:latest`**。
  - **正式版标签**（纯 `vX.Y.Z`，不含 `-`）：GitHub Releases 标为 Latest 正式版，GHCR 同步推 `:<tag>` 与 `:latest`。
- **端/服产物分离（全部构建冒烟通过后才原子发 Release）**：
  - **GitHub Releases（仅客户端）**：Windows 安装包 `WindowOfYNAU-<version>-setup.exe` + `SHA256SUMS-windows.txt`（v2 纯 Dart，无 `yunong_core.dll`，卸载保留 `%LOCALAPPDATA%\yunong`）与 Android 单 ABI（`arm64-v8a`）APK `WindowOfYNAU-v<version>-android-arm64.apk` + `SHA256SUMS-android.txt`（正式 tag 强校验 4 个签名 Secrets）。
  - **GitHub Packages · GHCR（仅服务端）**：`ghcr.io/<owner>/yunong-server:<tag>`（冒烟通过才推送）。
