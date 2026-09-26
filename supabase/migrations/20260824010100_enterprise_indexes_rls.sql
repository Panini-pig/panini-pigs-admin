-- 企业版索引、并发约束和行级安全。

create index if not exists idx_enterprise_companies_status
  on public.enterprise_companies(status);
create index if not exists idx_enterprise_subscriptions_company
  on public.enterprise_subscriptions(company_id);
create index if not exists idx_enterprise_subscriptions_status_end
  on public.enterprise_subscriptions(status, period_end);
create index if not exists idx_enterprise_activation_codes_subscription
  on public.enterprise_activation_codes(subscription_id);
create index if not exists idx_enterprise_devices_subscription_status
  on public.enterprise_devices(subscription_id, status);
create index if not exists idx_enterprise_douyin_accounts_subscription_status
  on public.enterprise_douyin_accounts(subscription_id, status);
create index if not exists idx_enterprise_license_sessions_subscription
  on public.enterprise_license_sessions(subscription_id);
create index if not exists idx_enterprise_license_sessions_expiry
  on public.enterprise_license_sessions(expires_at)
  where revoked_at is null;
create index if not exists idx_enterprise_usage_events_subscription_time
  on public.enterprise_usage_events(subscription_id, occurred_at desc);
create index if not exists idx_enterprise_orders_company_time
  on public.enterprise_orders(company_id, created_at desc);
create index if not exists idx_enterprise_admin_logs_time
  on public.enterprise_admin_logs(created_at desc);
-- V1.0.0 的单账号、单设备规则使用部分唯一索引在数据库层兜底。
create unique index if not exists uq_enterprise_one_active_device
  on public.enterprise_devices(subscription_id)
  where status = 'active';
create unique index if not exists uq_enterprise_one_active_douyin_account
  on public.enterprise_douyin_accounts(subscription_id)
  where status = 'active';
create unique index if not exists uq_enterprise_one_active_session
  on public.enterprise_license_sessions(subscription_id)
  where revoked_at is null;
alter table public.enterprise_companies enable row level security;
alter table public.enterprise_plans enable row level security;
alter table public.enterprise_subscriptions enable row level security;
alter table public.enterprise_activation_codes enable row level security;
alter table public.enterprise_devices enable row level security;
alter table public.enterprise_douyin_accounts enable row level security;
alter table public.enterprise_license_sessions enable row level security;
alter table public.enterprise_usage_events enable row level security;
alter table public.enterprise_orders enable row level security;
alter table public.enterprise_admin_logs enable row level security;
-- 不创建 anon/authenticated 策略：客户端只能通过 Edge Functions 访问。
revoke all on table public.enterprise_companies from anon, authenticated;
revoke all on table public.enterprise_plans from anon, authenticated;
revoke all on table public.enterprise_subscriptions from anon, authenticated;
revoke all on table public.enterprise_activation_codes from anon, authenticated;
revoke all on table public.enterprise_devices from anon, authenticated;
revoke all on table public.enterprise_douyin_accounts from anon, authenticated;
revoke all on table public.enterprise_license_sessions from anon, authenticated;
revoke all on table public.enterprise_usage_events from anon, authenticated;
revoke all on table public.enterprise_orders from anon, authenticated;
revoke all on table public.enterprise_admin_logs from anon, authenticated;
grant all on table public.enterprise_companies to service_role;
grant all on table public.enterprise_plans to service_role;
grant all on table public.enterprise_subscriptions to service_role;
grant all on table public.enterprise_activation_codes to service_role;
grant all on table public.enterprise_devices to service_role;
grant all on table public.enterprise_douyin_accounts to service_role;
grant all on table public.enterprise_license_sessions to service_role;
grant all on table public.enterprise_usage_events to service_role;
grant all on table public.enterprise_orders to service_role;
grant all on table public.enterprise_admin_logs to service_role;
grant usage, select on all sequences in schema public to service_role;
select pg_notify('pgrst', 'reload schema');
