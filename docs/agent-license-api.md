# 激活码发码接口（收款截图版）

给已授权的 AI 连接器（如 Muse）使用。Muse 先识别收款截图里的**金额**和**备注**，向操作者确认后，再按固定套餐生成激活码，并把截图备注写入后台的“订单备注”列。

> 2026-12-30 起，旧版“付款交易号 `order_no`”字段已停用，不要再传 `order_no`。

## 请求

```http
POST https://admin.panini-pigs.cn/api/agent-issue-license
Authorization: Bearer <发码接口令牌>
Content-Type: application/json
```

请求体必须**恰好**包含下面三个字段，不能多传其他字段：

```json
{
  "request_id": "5a3d0a6e8fa4e6a1bb9c0b1c1189e5f1119e3c2f729e314a8d4b8f7d2c109a7b",
  "note": "17783",
  "package": "first_use"
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `request_id` | string | 防重键，16–128 位，仅允许英文字母、数字和 `.` `_` `:` `-`。**不是交易号，不用向客户索要。** 对 Muse 来说，直接计算这张收款截图文件内容的 SHA-256（64 位小写十六进制）填进来即可。同一张截图重试必须一直用同一个值。 |
| `note` | string | 收款截图里的“备注”原文（去掉首尾空白后 1–128 个字符，不能有控制字符）。会写进后台的“订单备注”列。截图里没有备注或被遮挡时，先问操作者，不要编一个。 |
| `package` | string | 固定套餐白名单，只能是 `first_use`（首次使用，¥14.90）或 `renewal`（后续使用，¥9.90）。 |

金额和权益由服务端固定，不接受 `amount`、`days`、`max_exports` 等字段，传了会返回 400：

- `first_use` → 金额 ¥14.90
- `renewal` → 金额 ¥9.90
- 两者都按“单次服务”发放：激活后 24 小时内最多 6 次导出

### 识别、确认、再发码

Muse 对收款截图必须按这个顺序做：

1. 读取截图里的**收款金额**和**备注**。
2. 只按金额选套餐：14.90 → `first_use`；9.90 → `renewal`。金额不是这两个数、或者看不清时，**停下来问操作者**，不要猜。
3. **先不要调用接口。** 把识别结果发给操作者确认，例如：

   ```text
   我识别到：
   金额：¥14.90（首次使用）
   备注：17783
   对吗？回复“确认”我就发码。
   ```

4. 只有操作者明确回复确认（如“确认”“对”“可以”）后，才调用发码接口。
5. 成功后按下面的固定文案输出。

### 给客户的固定文案

`created_at` 是接口返回的激活码创建时间（UTC），展示时转换成北京时间（Asia/Shanghai），格式 `YYYY-MM-DD HH:mm`。

```text
这个是激活码：
<code>
激活后24小时内可以使用6次
此激活码创建于 <YYYY-MM-DD HH:mm>（北京时间）
有任何问题可以联系我，支持售后和退款
```

金额、备注或套餐没有确认前不要调用接口；接口报错时不要套用这段文案。

## 成功返回

HTTP 200，返回 `code`、`expires_at`、`created_at` 三个字段：

```json
{
  "code": "DY-XXXX-XXXX-XXXX",
  "expires_at": "2026-12-30T16:00:00.000Z",
  "created_at": "2026-12-30T04:00:00.000Z"
}
```

| 字段 | 说明 |
| --- | --- |
| `code` | 激活码，只在成功响应里返回。 |
| `expires_at` | 首次激活截止时间（UTC，ISO 8601）。生成后 12 小时内必须完成激活；不是激活后的 24 小时使用期限。 |
| `created_at` | 激活码创建时间（UTC，ISO 8601），用来填“此激活码创建于……”。同一张截图重复取码时保持不变。 |

### 重试和防重复

- 同一个 `request_id` + 同一个 `note` + 同一个 `package` 重复请求，会返回**同一个 `code`、`expires_at`、`created_at`**，不会生成新码，也不占当日额度。
- 同一个 `request_id` 但 `note` 或 `package` 变了，返回 409 `request_conflict`，不会生成新码；请重新核对识别结果。
- 不同的截图（即不同的 `request_id`）即使备注文字相同，也各自生成新码。
- 网络超时等不确定的情况，直接用**完全相同的请求体**重试即可。

### 每日限额

按北京时间（Asia/Shanghai）自然日计算，每天最多发放 **20 个新码**。第 21 个新单返回 429 `daily_limit_reached`。重复查询已有的码不受限额影响，也不占额度。

## 错误返回

错误时只返回一个 `error` 字段，例如 `{"error":"unauthorized"}`。

| HTTP | `error` | 含义 |
| --- | --- | --- |
| 400 | `invalid_request` | JSON 格式错误、缺少字段，或传了多余字段 |
| 400 | `invalid_request_id` | `request_id` 为空、过短/过长或包含不允许的字符 |
| 400 | `invalid_note` | 备注为空、超过 128 个字符或含控制字符 |
| 400 | `invalid_package` | 套餐不在白名单 |
| 401 | `unauthorized` | 缺少或错误的 Bearer token |
| 405 | `method_not_allowed` | 只接受 POST |
| 409 | `request_conflict` | 同一个 `request_id` 已使用不同的备注或套餐发过码 |
| 429 | `daily_limit_reached` | 今日 20 个新码额度已用完 |
| 500 | `server_error` | 服务端异常，可稍后用同一请求重试 |

## 给连接器的说明

- 只保留“按确认后的截图信息发码”这一个动作，不要添加查列表、注销、删除或改金额的功能。
- token 放在连接器的 Bearer 认证里（Muse 走安全凭据入口），不要放进提示词、聊天或普通文档。
- 接口地址以本文档开头为准；这是 `admin.panini-pigs.cn` 的公网 HTTPS 地址，由 `admin` 仓库根目录 `worker.js` 的 Cloudflare Worker 路由转发到 Supabase Edge Function。
- `api_hosts` 必须填 `admin.panini-pigs.cn`（只填主机名，不带路径）。Muse 的安全卡片会先请求根路径 `GET /` 做连通性检查；这个域名根路径返回 200，能通过检查。不要填 Supabase 项目域名，那个域名的 `/` 是 404。
- token 只对这一个接口有效，不是后台登录密码，也不能用来调用其他后台接口。
- **请求要带正常的浏览器 User-Agent**（例如 `Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36`）。Cloudflare 的 Browser Integrity Check 会拦截 `Python-urllib/3.12` 这类默认 UA 并返回 403（`error code: 1010`），请求到不了本接口，也到不了 Supabase。

## 留痕（对账）

每次通过鉴权的调用都会写一条 `public.agent_license_issue_logs` 记录，包含时间、`request_id`、`note`、`package`、`outcome`（`issued` / `replayed` / `rejected`）、`reason`、`amount`、`code`、`expires_at`、`license_key_id`。其中 `license_keys.order_no` 保存的就是 `note`，所以后台列表的“订单备注”列直接显示截图备注。

后台“操作日志”页也能看到 `agent_issue_license`（“接口发码”）记录。

在 Supabase SQL Editor 里对账：

```sql
select created_at, request_id, note, package, outcome, reason, amount, code, expires_at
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
