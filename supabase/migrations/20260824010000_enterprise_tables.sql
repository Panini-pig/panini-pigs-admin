-- 抖音聊天档案助手 企业版 V1.0.0
-- 10 张企业订阅独立业务表。全部使用 enterprise_ 前缀，绝不复用旧版次数卡表。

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
create table if not exists public.enterprise_companies (
  id uuid primary key default gen_random_uuid(),
  company_name text not null,
  contact_name text,
  contact_phone text,
  remark text,
  status text not null default 'active'
    check (status in ('active', 'suspended', 'closed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.enterprise_plans (
  id uuid primary key default gen_random_uuid(),
  plan_code text not null unique,
  plan_name text not null,
  price_cents integer not null check (price_cents >= 0),
  billing_months integer not null default 1 check (billing_months > 0),
  allowed_accounts integer not null default 1 check (allowed_accounts > 0),
  allowed_devices integer not null default 1 check (allowed_devices > 0),
  unlimited_scrape boolean not null default true,
  unlimited_export boolean not null default true,
  features jsonb not null default '{}'::jsonb,
  status text not null default 'active'
    check (status in ('active', 'inactive')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.enterprise_subscriptions (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.enterprise_companies(id) on delete restrict,
  plan_id uuid not null references public.enterprise_plans(id) on delete restrict,
  status text not null default 'pending'
    check (status in ('pending', 'active', 'grace', 'expired', 'suspended', 'cancelled')),
  period_start timestamptz,
  period_end timestamptz,
  grace_until timestamptz,
  allowed_accounts integer not null default 1 check (allowed_accounts > 0),
  allowed_devices integer not null default 1 check (allowed_devices > 0),
  actual_price_cents integer not null default 19900 check (actual_price_cents >= 0),
  auto_renew boolean not null default false,
  last_validated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (period_end is null or period_start is null or period_end > period_start),
  check (grace_until is null or period_end is null or grace_until >= period_end)
);
create table if not exists public.enterprise_activation_codes (
  id uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references public.enterprise_subscriptions(id) on delete cascade,
  code_hash text not null unique,
  code_prefix text not null,
  status text not null default 'unused'
    check (status in ('unused', 'used', 'revoked', 'expired')),
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.enterprise_devices (
  id uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references public.enterprise_subscriptions(id) on delete cascade,
  device_hash text not null,
  device_name text,
  status text not null default 'active'
    check (status in ('active', 'released', 'blocked')),
  app_version text,
  activated_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  released_at timestamptz,
  release_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (subscription_id, device_hash)
);
create table if not exists public.enterprise_douyin_accounts (
  id uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references public.enterprise_subscriptions(id) on delete cascade,
  douyin_uid text not null,
  douyin_nickname text,
  douyin_unique_id text,
  status text not null default 'active'
    check (status in ('active', 'released', 'blocked')),
  bound_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  released_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (subscription_id, douyin_uid)
);
create table if not exists public.enterprise_license_sessions (
  id uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references public.enterprise_subscriptions(id) on delete cascade,
  device_id uuid not null references public.enterprise_devices(id) on delete cascade,
  douyin_account_id uuid not null references public.enterprise_douyin_accounts(id) on delete cascade,
  token_hash text not null unique,
  issued_at timestamptz not null default now(),
  expires_at timestamptz not null,
  last_verified_at timestamptz not null default now(),
  revoked_at timestamptz,
  revoke_reason text,
  created_at timestamptz not null default now(),
  check (expires_at > issued_at)
);
create table if not exists public.enterprise_usage_events (
  id bigint generated always as identity primary key,
  event_id uuid not null unique,
  company_id uuid not null references public.enterprise_companies(id) on delete restrict,
  subscription_id uuid not null references public.enterprise_subscriptions(id) on delete cascade,
  device_id uuid references public.enterprise_devices(id) on delete set null,
  douyin_account_id uuid references public.enterprise_douyin_accounts(id) on delete set null,
  event_type text not null check (event_type in ('refresh', 'scrape', 'export')),
  result text not null check (result in ('success', 'failed', 'cancelled')),
  conversation_count integer check (conversation_count is null or conversation_count >= 0),
  message_count integer check (message_count is null or message_count >= 0),
  export_format text,
  app_version text,
  error_code text,
  occurred_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create table if not exists public.enterprise_orders (
  id uuid primary key default gen_random_uuid(),
  order_no text not null unique,
  company_id uuid not null references public.enterprise_companies(id) on delete restrict,
  subscription_id uuid references public.enterprise_subscriptions(id) on delete set null,
  plan_id uuid not null references public.enterprise_plans(id) on delete restrict,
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
create table if not exists public.enterprise_admin_logs (
  id bigint generated always as identity primary key,
  action text not null,
  target_type text not null,
  target_id uuid,
  operator text not null,
  detail jsonb not null default '{}'::jsonb,
  ip text,
  created_at timestamptz not null default now()
);
drop trigger if exists trg_enterprise_companies_updated_at on public.enterprise_companies;
create trigger trg_enterprise_companies_updated_at
before update on public.enterprise_companies
for each row execute function public.set_enterprise_updated_at();
drop trigger if exists trg_enterprise_plans_updated_at on public.enterprise_plans;
create trigger trg_enterprise_plans_updated_at
before update on public.enterprise_plans
for each row execute function public.set_enterprise_updated_at();
drop trigger if exists trg_enterprise_subscriptions_updated_at on public.enterprise_subscriptions;
create trigger trg_enterprise_subscriptions_updated_at
before update on public.enterprise_subscriptions
for each row execute function public.set_enterprise_updated_at();
drop trigger if exists trg_enterprise_devices_updated_at on public.enterprise_devices;
create trigger trg_enterprise_devices_updated_at
before update on public.enterprise_devices
for each row execute function public.set_enterprise_updated_at();
drop trigger if exists trg_enterprise_douyin_accounts_updated_at on public.enterprise_douyin_accounts;
create trigger trg_enterprise_douyin_accounts_updated_at
before update on public.enterprise_douyin_accounts
for each row execute function public.set_enterprise_updated_at();
drop trigger if exists trg_enterprise_orders_updated_at on public.enterprise_orders;
create trigger trg_enterprise_orders_updated_at
before update on public.enterprise_orders
for each row execute function public.set_enterprise_updated_at();
