-- 抖音聊天档案助手 企业版 V1.0.0
-- 将尚未投入使用的 10 表方案安全收缩为 4 表方案。
-- 保护原则：发现任何真实企业业务数据时立即中止，不执行 DROP。

do $$
declare
  business_rows bigint;
begin
  select
    (select count(*) from public.enterprise_companies) +
    (select count(*) from public.enterprise_subscriptions) +
    (select count(*) from public.enterprise_activation_codes) +
    (select count(*) from public.enterprise_devices) +
    (select count(*) from public.enterprise_douyin_accounts) +
    (select count(*) from public.enterprise_license_sessions) +
    (select count(*) from public.enterprise_usage_events) +
    (select count(*) from public.enterprise_orders)
  into business_rows;

  if business_rows > 0 then
    raise exception
      'Enterprise schema simplification aborted: % business rows exist',
      business_rows;
  end if;
end;
$$;
drop table if exists public.enterprise_usage_events cascade;
drop table if exists public.enterprise_license_sessions cascade;
drop table if exists public.enterprise_activation_codes cascade;
drop table if exists public.enterprise_devices cascade;
drop table if exists public.enterprise_douyin_accounts cascade;
drop table if exists public.enterprise_orders cascade;
drop table if exists public.enterprise_subscriptions cascade;
drop table if exists public.enterprise_plans cascade;
drop table if exists public.enterprise_companies cascade;
drop table if exists public.enterprise_admin_logs cascade;
create extension if not exists pgcrypto;
create or replace function public.set_enterprise_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;
-- 1. 企业授权：企业、订阅、激活码、设备和抖音账号合并为一行。
create table public.enterprise_licenses (
  id uuid primary key default gen_random_uuid(),
  company_name text not null,
  contact_name text,
  contact_phone text,
  remark text,

  activation_code_hash text unique,
  activation_code_prefix text,
  activation_status text not null default 'unused'
    check (activation_status in ('unused', 'used', 'revoked', 'expired')),
  activation_code_expires_at timestamptz,
  activation_code_used_at timestamptz,

  license_status text not null default 'draft'
    check (license_status in ('draft', 'pending', 'active', 'grace', 'expired', 'suspended', 'cancelled')),
  plan_code text not null default 'ENTERPRISE_MONTHLY_199',
  plan_name text not null default '企业版月度订阅',
  price_cents integer not null default 19900 check (price_cents >= 0),
  billing_months integer not null default 1 check (billing_months > 0),
  allowed_accounts integer not null default 1 check (allowed_accounts = 1),
  allowed_devices integer not null default 1 check (allowed_devices = 1),
  unlimited_scrape boolean not null default true,
  unlimited_export boolean not null default true,
  features jsonb not null default
    '{"viewer": true, "json": true, "jsonl": true, "excel": true, "html": true}'::jsonb,

  period_start timestamptz,
  period_end timestamptz,
  grace_until timestamptz,

  device_hash text,
  device_name text,
  device_status text not null default 'unbound'
    check (device_status in ('unbound', 'active', 'released', 'blocked')),
  device_activated_at timestamptz,
  device_released_at timestamptz,
  device_release_reason text,

  douyin_uid text,
  douyin_nickname text,
  douyin_unique_id text,
  douyin_account_status text not null default 'unbound'
    check (douyin_account_status in ('unbound', 'active', 'released', 'blocked')),
  douyin_bound_at timestamptz,
  douyin_released_at timestamptz,

  app_version text,
  activated_at timestamptz,
  last_seen_at timestamptz,
  last_validated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  check (period_end is null or period_start is null or period_end > period_start),
  check (grace_until is null or period_end is null or grace_until >= period_end),
  check (
    (device_status = 'unbound' and device_hash is null) or
    (device_status <> 'unbound' and device_hash is not null)
  ),
  check (
    (douyin_account_status = 'unbound' and douyin_uid is null) or
    (douyin_account_status <> 'unbound' and douyin_uid is not null)
  )
);
-- 2. 可轮换、可注销的客户端授权会话。
create table public.enterprise_sessions (
  id uuid primary key default gen_random_uuid(),
  license_id uuid not null references public.enterprise_licenses(id) on delete cascade,
  token_hash text not null unique,
  issued_at timestamptz not null default now(),
  expires_at timestamptz not null,
  last_verified_at timestamptz not null default now(),
  revoked_at timestamptz,
  revoke_reason text,
  created_at timestamptz not null default now(),
  check (expires_at > issued_at)
);
-- 3. 每次收款和续费独立留痕。
create table public.enterprise_orders (
  id uuid primary key default gen_random_uuid(),
  order_no text not null unique,
  license_id uuid not null references public.enterprise_licenses(id) on delete restrict,
  amount_cents integer not null check (amount_cents >= 0),
  months integer not null default 1 check (months > 0),
  payment_method text not null default 'manual'
    check (payment_method in ('manual', 'wechat', 'alipay', 'bank')),
  status text not null default 'pending'
    check (status in ('pending', 'paid', 'refunded', 'cancelled')),
  paid_at timestamptz,
  period_start timestamptz,
  period_end timestamptz,
  remark text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (period_end is null or period_start is null or period_end > period_start)
);
-- 4. 客户端使用记录与管理员操作统一记录；detail 禁止存聊天正文和隐私数据。
create table public.enterprise_logs (
  id bigint generated always as identity primary key,
  event_id uuid unique,
  license_id uuid references public.enterprise_licenses(id) on delete set null,
  event_category text not null check (event_category in ('client', 'admin', 'system')),
  event_action text not null,
  result text not null default 'success'
    check (result in ('success', 'failed', 'cancelled')),
  conversation_count integer check (conversation_count is null or conversation_count >= 0),
  message_count integer check (message_count is null or message_count >= 0),
  export_format text,
  app_version text,
  error_code text,
  operator text,
  detail jsonb not null default '{}'::jsonb,
  ip text,
  occurred_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create trigger trg_enterprise_licenses_updated_at
before update on public.enterprise_licenses
for each row execute function public.set_enterprise_updated_at();
create trigger trg_enterprise_orders_updated_at
before update on public.enterprise_orders
for each row execute function public.set_enterprise_updated_at();
create index idx_enterprise_licenses_status_end
  on public.enterprise_licenses(license_status, period_end);
create index idx_enterprise_licenses_company
  on public.enterprise_licenses(company_name);
create unique index uq_enterprise_licenses_active_device
  on public.enterprise_licenses(device_hash)
  where device_status = 'active';
create unique index uq_enterprise_licenses_active_douyin
  on public.enterprise_licenses(douyin_uid)
  where douyin_account_status = 'active';
create unique index uq_enterprise_one_active_session
  on public.enterprise_sessions(license_id)
  where revoked_at is null;
create index idx_enterprise_sessions_expiry
  on public.enterprise_sessions(expires_at)
  where revoked_at is null;
create index idx_enterprise_orders_license_time
  on public.enterprise_orders(license_id, created_at desc);
create index idx_enterprise_logs_license_time
  on public.enterprise_logs(license_id, occurred_at desc);
create index idx_enterprise_logs_category_time
  on public.enterprise_logs(event_category, occurred_at desc);
alter table public.enterprise_licenses enable row level security;
alter table public.enterprise_sessions enable row level security;
alter table public.enterprise_orders enable row level security;
alter table public.enterprise_logs enable row level security;
revoke all on table public.enterprise_licenses from anon, authenticated;
revoke all on table public.enterprise_sessions from anon, authenticated;
revoke all on table public.enterprise_orders from anon, authenticated;
revoke all on table public.enterprise_logs from anon, authenticated;
grant all on table public.enterprise_licenses to service_role;
grant all on table public.enterprise_sessions to service_role;
grant all on table public.enterprise_orders to service_role;
grant all on table public.enterprise_logs to service_role;
grant usage, select on all sequences in schema public to service_role;
insert into public.enterprise_logs (
  event_category,
  event_action,
  result,
  operator,
  detail
) values (
  'system',
  'database_migration',
  'success',
  'deployment',
  '{"version": "enterprise-1.0.0", "schema": "4-table", "price_cents": 19900}'::jsonb
);
select pg_notify('pgrst', 'reload schema');
