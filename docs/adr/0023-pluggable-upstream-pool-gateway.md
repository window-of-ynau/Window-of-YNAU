# ADR-23：控制面与可插拔上游号池分层架构（支持 Headless MagPie / New API / 混合路由）

| 项 | 内容 |
|---|---|
| 状态 | **已定稿（2027-01-02，云农控制面侧已落地 #140 / #146）** |
| 日期 | 2027-01-02 |
| 决策者 | 项目负责人（用户） |
| 补充 / 演进 | ADR-03（套餐走代理不发 Key）、ADR-13（薄协议适配）、ADR-21（纯 Go 控制面）、ADR-22（Embedding / Rerank 上游调用） |
| 已落地追踪 | [#140](https://github.com/window-of-ynau/Window-of-YNAU/issues/140)（`UpstreamPool` 接缝 + 4 协议 Codec + `Embedder`/`Reranker` + `pg.Store` 窄接口）、[#141](https://github.com/window-of-ynau/Window-of-YNAU/issues/141)（客户端 Gemini 原生协议与壳层拆分）、[#146](https://github.com/window-of-ynau/Window-of-YNAU/issues/146)（统一网关配置、定制头、`MultiTargetPool` 与首包前故障切换） |

---

## 1. 背景

在云农之窗 v2 商业化形态下，服务端需要同时承接四类高异构性的上游能力：

1. **多协议大语言模型对话**：OpenAI Chat Completions、OpenAI Responses、Anthropic Messages、Google Gemini 原生流式；
2. **托管联网搜索**：Tavily / Brave / Serper；
3. **路线 B 向量与重排**（[ADR-22](0022-kb-hybrid-rag-and-mrl-distribution.md)）：`Qwen3-Embedding-4B`（MRL 切片）与 `Qwen3-Reranker-0.6B`；
4. **多形态成本优化号源**：不仅有官方付费 API 与低价 Coding Plan，还有大量可合法聚合的**免费渠道 / 临期免费额度 / 社区插件号源**，用于显著压低商业运营的边际推理成本。

如果把复杂的多号源管理、社区免费渠道插件宿主、多协议互译、额度卡片和签到逻辑全部塞进 `yunong-server`，会导致商业控制面急剧膨胀、运维复杂度失控，也违背“云端保持极简纯 Go 控制面”的初衷；反之，如果强绑定某一家外部聚合网关，未来切换供应商（如换用 New API / One API / LiteLLM 或自研号池）会产生高额迁移成本。

---

## 2. 核心决策

### 决策 1：三段式严格解耦（端侧 / 云农商业控制面 / 可插拔上游号池层）

```text
[Flutter 客户端]
      │  仅持云农用户令牌（ADR-03 / ADR-15），绝不接触任何上游 Key
      ▼
[云农 Go 控制面 · yunong-server]
      │  专注商业边界：账号 / 邀请码 / 套餐授权 / 并发闸门 / 抽样审计 / 加密知识包租约 / 托管搜索
      │  统一出站接缝：UpstreamPool（Acquire -> UpstreamLease{Target, Report(UpstreamOutcome)}）
      ▼  标准 HTTP 协议契约（6 类能力 + 可选网关亲和头）
[可插拔上游号池层（内网部署，不暴露公网）]
  ├─ 默认推荐：精简 Headless MagPie（MIT，保留 plugin/pluginrt 生态吃免费渠道 + Coding Plan + 自动兜底）
  ├─ 随时平替：New API / One API / LiteLLM（仅改 .env，关闭 X-Magpie-Session 透传即可）
  └─ 混合路由：对话走 MagPie，Embedding / Rerank 通过单项环境变量直连专用供应商
```

### 决策 2：标准化 6 类上游出站契约（控制面零供应商锁定）

`server/internal/proxy` 定义统一 `UpstreamKind` 与 `ChatProtocolCodec` 注册表，与任何下游兼容标准协议的上游网关 1:1 对齐：

| `UpstreamKind` | 标准路径契约 | 用途与备注 |
|---|---|---|
| `openai_completions` | `POST /v1/chat/completions` | OpenAI 兼容流式对话（`stream_options.include_usage`） |
| `openai_responses` | `POST /v1/responses` | OpenAI Responses 流式协议 |
| `anthropic_messages` | `POST /v1/messages` | Anthropic Messages 流式协议（`x-api-key` + `anthropic-version`） |
| `gemini_generate` | `POST /v1beta/models/{model}:streamGenerateContent?alt=sse` | Google Gemini 原生流式协议（`x-goog-api-key`） |
| `embedding` | `POST /v1/embeddings` | OpenAI 兼容向量接口，透传 MRL `dimensions` |
| `rerank` | `POST /v1/rerank` | 兼容标准 `results` 与 DashScope `output.results` |
| `search` | 独立供应商适配 | Tavily / Brave / Serper，共用 `UpstreamPool` 与 `ssrf.NewSafeHTTPClient` |

**配置优先级**（高 → 低）：单项能力覆盖（`UPSTREAM_<KIND>_URL/KEY`） → 历史通用兜底（`UPSTREAM_BASE_URL/KEY`） → 统一网关多节点（`UPSTREAM_GATEWAY_URL` 逗号列表 + `UPSTREAM_GATEWAY_KEY`）。

### 决策 3：上下游定制契约与“首包前可重试”硬不变量

1. **会话亲和与流量归因（按开关启用，不污染直连厂商）**：
   - 当配置 `UPSTREAM_GATEWAY_URL`（或显式开启 `UPSTREAM_SEND_SESSION_HEADER=true`）时，出站请求自动附加 `X-Magpie-Session: <session_id>`（激活上游会话亲和，最大化 Prompt Cache 命中率）与 `X-Request-ID`，并统一发送 `User-Agent: Yunong-Server/<version>` 供上游用量面板归因。
   - 切换为 New API / 直连官方厂商时关闭 `UPSTREAM_SEND_SESSION_HEADER`，绝不向不兼容厂商乱传私有头。
   - 服务端仅在内部回执 `UpstreamOutcome` 采集上游返回的 `X-Magpie-Provider` / `X-Magpie-Model`，**严禁透出给终端客户端**。
2. **首包前故障切换（Pre-Header Failover）**：
   - `ChatProxy` 仅在**尚未向客户端写出 SSE 响应头与 `event: meta` 前**，遇可重试错误（`429` / `408` / `5xx` / 连接与首包打开超时）且 `attempt < UPSTREAM_MAX_ATTEMPTS` 时，先回报失败触发 `MultiTargetPool` 短暂冷却，再 `Acquire` 下一健康候选重试。
   - 一旦向客户端写出首帧（`WriteSSEHeaders`），**绝对禁止重试**，防止半截流拼接破坏语义。
3. **商业号源分层策略（上游网关内配置）**：
   - **第一梯队**：通过 Headless MagPie 插件生态接入的免费渠道 / 临期免费额度（使用 `free` / `expiring` 策略优先消耗，压低商业开支）；
   - **兜底梯队**：低价 Coding Plan 与官方付费 API Key（免费源触发风控 / `429` / 限流时首包前自动无感切走，保障付费套餐用户体验不断裂）。

### 决策 4：精简 Headless MagPie 的裁剪边界（独立仓库 / 镜像维护）

基于 MIT 许可的 `yetone/magpie` 源码，构建面向服务端内网运行的精简版 `magpie-gateway`：

| 类别 | 处理策略 | 包含模块 |
|---|---|---|
| **核心网关与插件生态** | **完整保留** | `gateway`、`upstream`、`routes`、`provider`、`catalog`、`plugin`、`pluginrt`（免费渠道插件宿主）、`access`、`budget`、`gwbudget`、`settings`、`usage`、`netguard`、`sqlitedb` |
| **桌面 GUI / 系统集成** | **构建期裁掉（`-tags nogui` 及精简入口）** | 原生桌面窗口（Wails / WebView2 / GTK）、托盘、字体、开机自启、WSL 桥接、更新器等 |
| **本地 Coding Agent 改写** | **不启用 / 裁剪** | Claude Code / Codex / Cursor 等本机配置文件改写器与本地 TUI |
| **与云农端侧重叠的能力** | **默认关闭 / 裁剪** | 本地长期记忆（`memory`）、文档库（`library`）、桌面浏览器扩展与本地 MCP 代理 |

---

## 3. 边界与越界防范

- **网络隔离**：上游号池网关容器**仅加入内部 Docker 网络**（`expose: 3425`，不绑定公网宿主机端口），见 [deploy/docker-compose.magpie.yml](../../deploy/docker-compose.magpie.yml)；`yunong-server` 在内网通过 `http://magpie:3425` 访问，并持有独立限模型/限预算的 Gateway Key。
- **密钥脱敏**：`UPSTREAM_GATEWAY_KEY`、`UPSTREAM_GEMINI_KEY`、`UPSTREAM_EMBEDDING_KEY`、`UPSTREAM_RERANK_KEY` 全部在 `Config.LogValue()` 经 `redactSecret` 脱敏；任何上游报错正文在返回客户端前强制清洗为固定中文提示。
- **开源许可合规**：精简衍生网关严格保留上游 MIT License 与 `THIRD_PARTY_NOTICES`，并与云农主仓库保持独立边界，避免依赖互相污染。

---

## 4. 失败模式与退化路径

| 故障场景 | 系统行为 |
|---|---|
| 上游某个免费插件渠道触发 `429` / 风控 / 过期 | 上游网关首包前自动冷却该号并切换到下一个免费号或付费 Coding Plan 兜底，用户无感 |
| 某台网关节点宕机（多节点 `UPSTREAM_GATEWAY_URL`） | `MultiTargetPool` 在首包前自动冷却故障节点并切换备节点；全部冷却时按最早解冻时间回退防死锁 |
| 整个上游号池不可用 | 套餐通道返回脱敏 `UPSTREAM_ERROR`（502），**免费 BYOK 用户与端侧本地功能（课表/伴读/辅导/记忆）完全不受影响** |
| 未来需彻底弃用 MagPie 改用 New API / 自研号池 | 仅修改 `deploy/.env` 中的 `UPSTREAM_GATEWAY_URL` / `UPSTREAM_GATEWAY_KEY` 与 `UPSTREAM_SEND_SESSION_HEADER=false`（或替换 `UpstreamPool` 实现），云农业务代码零改动 |
