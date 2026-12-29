# 激活码发码接口

给已授权的 AI 连接器（如 Muse）使用。接口只做一件事：按固定套餐生成一个激活码。

## 请求

```http
POST https://admin.panini-pigs.cn/api/agent-issue-license
Authorization: Bearer <发码接口令牌>
Content-Type: application/json
```

请求体只能包含下面两个字段，不能多传其他字段：

```json
{
  "order_no": "4200001234567890123456789012",
  "package": "first_use"
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `order_no` | string | 付款交易号。去掉首尾空白后须为 1–128 位，仅允许英文字母、数字和 `.` `_` `:` `-`。同一个交易号只发一次码，重试请传同一个值。 |
| `package` | string | 固定套餐白名单，只能是 `first_use`（首次使用，¥14.90）或 `renewal`（后续使用，¥9.90）。 |

金额、次数和有效期由服务端按套餐固定：`first_use` = ¥14.90，`renewal` = ¥9.90；两者都按后台当前的“单次服务”发放（激活后 24 小时内最多 6 次导出）。接口不接受 `amount`、`days`、`max_exports` 等字段，传入会返回 400。

## 成功返回

HTTP 200。只返回两个字段：

```json
{
  "code": "DY-XXXX-XXXX-XXXX",
  "expires_at": "2026-12-30T16:00:00.000Z"
}
```

| 字段 | 说明 |
| --- | --- |
| `code` | 激活码。只在响应中返回，请立即交给客户。 |
| `expires_at` | 首次激活截止时间（UTC，ISO 8601）。生成后 12 小时内必须完成激活。它不是激活后的 24 小时使用期限。 |

### 重试和防重复

- 同一个 `order_no` + 同一个 `package` 重复请求，会返回**同一个 `code` 和同一个 `expires_at`**，不会再生成新码，也不占当日额度。
- 同一个 `order_no` 换了一个 `package`，返回 409 `order_conflict`，不会生成新码。
- 网络超时等不确定的情况，直接用**完全相同的请求体**重试即可。

### 每日限额

按北京时间（Asia/Shanghai）自然日计算，每天最多发放 **20 个新码**。第 21 个新订单返回 429 `daily_limit_reached`。重复查询已有订单不受限额影响，也不占额度。

## 错误返回

错误时只返回一个 `error` 字段，例如 `{"error":"unauthorized"}`。

| HTTP | `error` | 含义 |
| --- | --- | --- |
| 400 | `invalid_request` | JSON 格式错误、缺少字段，或传了多余字段 |
| 400 | `invalid_order_no` | 交易号为空、过长或包含不允许的字符 |
| 400 | `invalid_package` | 套餐不在白名单 |
| 401 | `unauthorized` | 缺少或错误的 Bearer token |
| 405 | `method_not_allowed` | 只接受 POST |
| 409 | `order_conflict` | 同一个交易号已用另一个套餐发过码 |
| 429 | `daily_limit_reached` | 今日 20 个新码额度已用完 |
| 500 | `server_error` | 服务端异常，可稍后用同一请求重试 |

## 给连接器的说明

- 建连接器时只保留一个动作：按 `order_no` + `package` 发码。
- token 放在连接器的 Bearer 认证里（Muse 走安全凭据入口），不要放进提示词、聊天或普通文档。
- 接口地址以本文档开头为准；这是 `admin.panini-pigs.cn` 的公网 HTTPS 地址，由 `admin` 仓库根目录 `worker.js` 的 Cloudflare Worker 路由转发到 Supabase Edge Function。
- `api_hosts` 必须填 `admin.panini-pigs.cn`（只填主机名，不带路径）。Muse 的安全卡片会先请求根路径 `GET /` 做连通性检查；这个域名根路径返回 200，能通过检查。不要填 Supabase 项目域名，那个域名的 `/` 是 404。
- token 只对这一个接口有效，不是后台登录密码，也不能用来调用其他后台接口。

## 留痕（对账）

每次通过鉴权的调用都会写一条 `public.agent_license_issue_logs` 记录，包含时间、`order_no`、`package`、`outcome`（`issued` / `replayed` / `rejected`）、`reason`、`amount`、`code`、`expires_at`、`license_key_id`。

后台“操作日志”页也能看到 `agent_issue_license`（“接口发码”）记录。

在 Supabase SQL Editor 里对账：

```sql
select created_at, order_no, package, outcome, reason, amount, code, expires_at
from public.agent_license_issue_logs
where outcome = 'issued'
order by created_at desc;
```

对应的人工创建/激活/使用记录仍然在原来的 `license_keys`、`audit_logs` 里。接口发出的码和手工发的码一样，可以激活、注销、被列表查询。

## 运维备注（不要交给连接器）

- 该 Edge Function 使用自己的令牌校验，`verify_jwt = false`；只有 `agent-issue-license` 关闭了平台的 Supabase 用户 JWT 校验。
- token 的 SHA-256 存在 Supabase Edge Function Secret `AGENT_ISSUE_TOKEN_SHA256`；不保存明文 token。明文只在本机安全卡片里。
- 更换 token：生成新的随机 token → 更新 Secret 为它的 SHA-256 → 更新安全卡片 → 在 Muse 重新填写凭据。
- `agent_license_issue_logs` 保存完整激活码，只允许 `service_role` 访问（已启用 RLS 并收回 anon/authenticated 权限）。不要把该表暴露给前端或其它接口。
- 因为对账记录关联了 `license_keys`，接口发出的码不能从后台直接删除（`on delete restrict`）；如需作废请在后台注销。
