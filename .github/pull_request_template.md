## 变更说明

<!-- 做了什么、为什么这么做？一句话说清动机，细节列在下方。 -->

- 
- 

## 关联 Issue / ADR

<!-- 新功能与架构变更请遵循 Issue-first 与 ADR 先行规范（docs/04-ADR.md） -->

- Issue：Closes #
- ADR（如涉及边界/契约/存储变更）：

## 本地验证

<!-- 勾选并补充实际运行的命令或手动验证路径 -->

- [ ] Go 服务端：`cd server && go vet ./... && go test -race -count=1 ./...`
- [ ] Flutter 客户端：`cd app && flutter analyze && flutter test`
- [ ] 文档与密钥扫描：`python scripts/check_docs.py docs && python scripts/secret-scan.py --all`
- [ ] 手动验证路径 / 截图说明：

## 数据库与契约影响

- [ ] 不涉及数据库 schema 或对外 API 契约变更
- [ ] 涉及数据库 schema：已新增幂等迁移 `server/migrations/NNNN_*.sql`（只增不改旧迁移）
- [ ] 涉及 HTTP / SSE / 知识包契约：已同步更新 `docs/03-接口文档.md` 或对应 ADR

## 安全与规范自检

- [ ] 改动范围聚焦，未混入无关重构或格式化噪音
- [ ] 未提交任何密钥、`.env`、keystore、`key.properties`、真实校务数据或商业知识包明文
- [ ] 凭据（校务 Cookie / BYOK Key / DEK 租约）未越界，服务端未落库用户会话正文
- [ ] 新增端侧中文文案已放入 `app/lib/src/l10n/*.dart`（通过 `t7_i18n_strings_test.dart`）
- [ ] 目标分支为 `main`（Squash Merge，标题符合 Conventional Commits）
