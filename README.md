# 授权管理后台

此目录包含后台网页、Supabase Edge Functions、数据库迁移与部署说明。后台不使用共享管理员密码；请先完成 [SECURITY_SETUP.md](SECURITY_SETUP.md) 中的身份、白名单和 Cloudflare Access 配置，再上线。

不要将任何 Supabase service role 密钥、管理员密码或 `.env` 文件提交到 GitHub。

给 AI 连接器使用的发码接口见 [docs/agent-license-api.md](docs/agent-license-api.md)（以及 [OpenAPI 定义](docs/agent-license-api.openapi.yaml)）。
