# 后台上线前安全配置

本目录中的代码已取消共享管理员密码。后台现在使用 Supabase Auth 登录，并由 Edge Function 校验登录邮箱是否在管理员白名单中。

## 必须完成的配置

1. 在 Supabase Auth 中创建一个仅供你本人使用的邮箱/密码账户，并确认邮箱。
2. 在 Supabase Edge Function Secrets 中设置：

   - `ADMIN_EMAILS`：`2778934515@qq.com`；多个邮箱时用英文逗号分隔。例如：`2778934515@qq.com,朋友的Supabase登录邮箱`。
   - `ALLOWED_ORIGINS`：`https://admin.panini-pigs.cn`
   - 保留已有的 `SERVICE_ROLE_KEY`；它只能保存在 Supabase Secrets，绝不能放入网页或 GitHub。

3. 在 Supabase SQL Editor 依次执行 `database/007_security_hardening.sql`、`database/008_dashboard_and_batch_management.sql` 与 `database/009_admin_profiles.sql`，并应用 `supabase/migrations/20260821000000_add_plan_entitlements.sql`（或在已关联项目中执行 `supabase db push`）。
4. 部署 `create-license`、`list-licenses`、`revoke-key`、`activate-key`、`validate-token`、`consume-export`、`consume-report`、`dashboard-stats`、`delete-licenses` 和 `current-admin` 十个函数。
5. 在 Cloudflare Zero Trust 为 `admin.panini-pigs.cn` 创建 Access 应用，并允许每位管理员使用各自的邮箱登录。

## 管理员姓名与共同管理

执行 `database/009_admin_profiles.sql` 后，在 `admin_profiles` 表中维护管理员资料：

- `email`：该管理员在 Supabase Auth 中实际用于登录的邮箱，必须同时出现在 `ADMIN_EMAILS` 白名单中。
- `display_name`：页面问候语中显示的姓名。例如你的记录填写 `2778934515@qq.com` 与 `顾健炜`；朋友的记录填写朋友自己的登录邮箱与 `汪显昊`。

朋友能够登录但看不到数据时，检查 `ADMIN_EMAILS` 是否已包含朋友的登录邮箱，并确认 Cloudflare Access 也允许该邮箱。

## 上线前验证

- 未登录时，生成、查询和注销接口必须返回 `401`。
- 使用不在 `ADMIN_EMAILS` 中的账户登录后，接口必须返回 `401`。
- 同一个导出 token 并发调用时，导出次数不得超过授权上限。
- `report` 可不提供抖音 UID 激活；同一 `dataset_fingerprint` 重复调用 `consume-report` 不得重复扣额度，并发调用也不得超额。
- `bundle` 必须提供抖音 UID 激活，且可分别消耗导出次数与聊天档案额度。
- 授权码列表只应显示掩码，例如 `DY-****-****-ABCD`。
- 工作台统计应正常显示今日成交、累计收入与近七日趋势。
- 批量删除只能删除 `status = unused` 且从未激活的个人版测试码；服务端会再次校验。

## 旧明文授权码清理

新授权码已不再写入 `key_plaintext`。确认新版本稳定、且不再需要在列表中查看旧授权码后，再手工执行：

```sql
update public.license_keys set key_plaintext = null where key_plaintext is not null;
```

此步骤不可逆；执行前请确认旧授权码已通过其他方式妥善记录。

## Agent 发码接口

`agent-issue-license` 是独立令牌认证的 Edge Function，只按固定套餐生成激活码，不依赖后台登录。部署它之前：

1. 执行迁移 `supabase/migrations/20261230000000_agent_license_issue_api.sql`；部署函数 `agent-issue-license`。`config.toml` 中它单独设置了 `verify_jwt = false`，不能改成 `true`。
2. 在 Supabase Edge Function Secrets 中设置 `AGENT_ISSUE_TOKEN_SHA256`（64 位小写 SHA-256 十六进制，不是 token 明文）。没有设置时接口返回 500 `server_not_configured`。
3. 完整接口文档见 [docs/agent-license-api.md](docs/agent-license-api.md)；给连接器的 OpenAPI 定义见 [docs/agent-license-api.openapi.yaml](docs/agent-license-api.openapi.yaml)。
4. `public.agent_license_issue_logs` 含完整激活码及对账记录，仅允许 `service_role` 访问；不要给它创建 anon/authenticated 策略。接口发出的码有关联日志（`on delete restrict`），需要作废时用后台注销而不是删除。
5. 对 Muse 连接器，对外地址是 `https://admin.panini-pigs.cn/api/agent-issue-license`，`api_hosts` 只填 `admin.panini-pigs.cn`。Muse 的安全卡片会先请求注册主机的根路径 `GET /` 做连通性检查；Supabase 项目域名的 `/` 是 404，会直接显示“连接失败，请检查你的 API 密钥并重试”，请求根本到不了 Edge Function。`admin` 域名根路径是管理页，返回 200，才能通过检查。
6. `admin` 仓库根目录的 `wrangler.jsonc` + `worker.js` 是显式的 Workers 静态资源配置：`/api/*` 先走 Worker，`POST /api/agent-issue-license` 转发 Authorization 和 JSON 到 Supabase，其余路径仍由静态页面响应。不要删除 `wrangler.jsonc`：没有它时 Workers Builds 自动探测到根目录的 `functions/` 会拒绝构建。
7. 如果以后给 `admin.panini-pigs.cn` 开启 Cloudflare Access，必须为 `/api/agent-issue-license` 加 Bypass（或允许 Muse 的调用），否则请求会被登录页拦截。当前管理页和根路径是公网可访问的。
8. `.assetsignore` 用于避免把 Supabase 函数源码与 docs 作为静态资源公开；不要把 `_headers` 或 `assets/` 加进去。
