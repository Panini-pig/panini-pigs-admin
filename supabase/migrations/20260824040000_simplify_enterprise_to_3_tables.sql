-- Enterprise V1.0 minimal subscription model.
-- The existing personal-edition tables and Panini admin project are not touched.

begin;
-- This migration intentionally replaces the unused enterprise prototype.
-- Refuse to run if a real enterprise license/payment already exists.
do $$
declare
  v_licenses bigint := 0;
  v_orders bigint := 0;
  v_sessions bigint := 0;
  v_linked_logs bigint := 0;
begin
  if to_regclass('public.enterprise_licenses') is not null then
    execute 'select count(*) from public.enterprise_licenses' into v_licenses;
  end if;
  if to_regclass('public.enterprise_orders') is not null then
    execute 'select count(*) from public.enterprise_orders' into v_orders;
  end if;
  if to_regclass('public.enterprise_sessions') is not null then
    execute 'select count(*) from public.enterprise_sessions' into v_sessions;
  end if;
  if to_regclass('public.enterprise_logs') is not null then
    execute $sql$
      select count(*)
      from public.enterprise_logs
      where license_id is not null
    $sql$ into v_linked_logs;
  end if;
  if v_licenses > 0 or v_orders > 0 or v_sessions > 0 or v_linked_logs > 0 then
    raise exception
      'enterprise 3-table migration stopped: licenses=%, orders=%, sessions=%, linked_logs=%',
      v_licenses, v_orders, v_sessions, v_linked_logs;
  end if;
end
$$;
-- Preserve every unlinked prototype audit row while changing the log shape.
-- Linked logs are protected by the guard above together with their license.
create temporary table enterprise_logs_migration_backup
on commit drop
as
select *
from public.enterprise_logs;
drop function if exists public.enterprise_start_subscription(uuid, text, integer, text, text, text, text);
drop function if exists public.enterprise_activate_license(text, text, text, text, text, text, text, text);
drop function if exists public.enterprise_renew_license(uuid, text, integer, integer, text, text, text, text);
drop function if exists public.enterprise_rotate_session(text, text);
drop table if exists public.enterprise_sessions cascade;
drop table if exists public.enterprise_orders cascade;
drop table if exists public.enterprise_logs cascade;
drop table if exists public.enterprise_licenses cascade;
-- 1. One row is one enterprise activation code and its current subscription.
-- subscription_expires_at is an absolute timestamp entered by the service side.
-- Activation never calculates a month/quarter/year locally.
create table public.enterprise_activation_codes (
  id uuid primary key default gen_random_uuid(),
  key_hash text not null unique,
  key_hint text not null,
  status text not null default 'unused'
    check (status in ('unused', 'active', 'suspended', 'expired', 'revoked')),

  company_name text,
  contact_name text,
  contact_phone text,
  subscription_type text not null default 'custom',
  subscription_expires_at timestamptz not null,

  device_hash text,
  device_name text,
  douyin_uid text,
  douyin_nickname text,
  douyin_unique_id text,

  access_token_hash text unique,
  token_issued_at timestamptz,
  activated_at timestamptz,
  last_validated_at timestamptz,
  client_version text,
  remark text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  check (
    (status = 'unused' and device_hash is null and douyin_uid is null and access_token_hash is null)
    or status <> 'unused'
  )
);
-- 2. One row per first payment or renewal.
create table public.enterprise_payments (
  id uuid primary key default gen_random_uuid(),
  activation_code_id uuid not null
    references public.enterprise_activation_codes(id) on delete restrict,
  receipt_no text unique,
  subscription_type text not null default 'custom',
  amount_cents integer not null check (amount_cents >= 0),
  payment_method text not null default 'manual',
  paid_at timestamptz not null default now(),
  period_start timestamptz,
  period_end timestamptz not null,
  remark text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (period_start is null or period_end > period_start)
);
-- 3. Authorization and task metadata only. Never store chats or media URLs.
create table public.enterprise_logs (
  id bigint generated always as identity primary key,
  event_id text unique,
  activation_code_id uuid
    references public.enterprise_activation_codes(id) on delete set null,
  event_type text not null,
  result text not null default 'success'
    check (result in ('success', 'failed', 'cancelled')),
  conversation_count integer check (conversation_count is null or conversation_count >= 0),
  message_count integer check (message_count is null or message_count >= 0),
  export_format text,
  client_version text,
  error_code text,
  detail jsonb not null default '{}'::jsonb,
  occurred_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create trigger trg_enterprise_activation_codes_updated_at
before update on public.enterprise_activation_codes
for each row execute function public.set_enterprise_updated_at();
create trigger trg_enterprise_payments_updated_at
before update on public.enterprise_payments
for each row execute function public.set_enterprise_updated_at();
create index idx_enterprise_activation_status_expiry
  on public.enterprise_activation_codes(status, subscription_expires_at);
create unique index idx_enterprise_active_device
  on public.enterprise_activation_codes(device_hash)
  where status = 'active' and device_hash is not null;
create unique index idx_enterprise_active_douyin
  on public.enterprise_activation_codes(douyin_uid)
  where status = 'active' and douyin_uid is not null;
create index idx_enterprise_payments_code_time
  on public.enterprise_payments(activation_code_id, paid_at desc);
create index idx_enterprise_logs_code_time
  on public.enterprise_logs(activation_code_id, occurred_at desc);
create index idx_enterprise_logs_type_time
  on public.enterprise_logs(event_type, occurred_at desc);
alter table public.enterprise_activation_codes enable row level security;
alter table public.enterprise_payments enable row level security;
alter table public.enterprise_logs enable row level security;
revoke all on table public.enterprise_activation_codes from anon, authenticated;
revoke all on table public.enterprise_payments from anon, authenticated;
revoke all on table public.enterprise_logs from anon, authenticated;
grant all on table public.enterprise_activation_codes to service_role;
grant all on table public.enterprise_payments to service_role;
grant all on table public.enterprise_logs to service_role;
grant usage, select on sequence public.enterprise_logs_id_seq to service_role;
insert into public.enterprise_logs (
  event_id,
  event_type,
  result,
  conversation_count,
  message_count,
  export_format,
  client_version,
  error_code,
  detail,
  occurred_at,
  created_at
)
select
  event_id::text,
  event_action,
  result,
  conversation_count,
  message_count,
  export_format,
  app_version,
  error_code,
  coalesce(detail, '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object(
    'migrated_from', 'enterprise_4_table_prototype',
    'legacy_category', event_category,
    'legacy_operator', operator,
    'legacy_ip', ip
  )),
  occurred_at,
  created_at
from enterprise_logs_migration_backup;
-- Atomically activate or recover the same code on the same device/account.
create or replace function public.enterprise_activate_code(
  p_key_hash text,
  p_device_hash text,
  p_device_name text,
  p_douyin_uid text,
  p_douyin_nickname text,
  p_douyin_unique_id text,
  p_client_version text,
  p_token_hash text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code public.enterprise_activation_codes%rowtype;
  v_now timestamptz := now();
begin
  select * into v_code
  from public.enterprise_activation_codes
  where key_hash = p_key_hash
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'LICENSE_NOT_FOUND');
  end if;
  if v_code.status = 'suspended' then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_SUSPENDED');
  end if;
  if v_code.status = 'revoked' then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_REVOKED');
  end if;
  if v_code.status = 'expired' or v_code.subscription_expires_at <= v_now then
    update public.enterprise_activation_codes
       set status = 'expired'
     where id = v_code.id;
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_EXPIRED');
  end if;
  if v_code.status = 'active'
     and v_code.device_hash is distinct from p_device_hash then
    return jsonb_build_object('ok', false, 'code', 'DEVICE_MISMATCH');
  end if;
  if v_code.status = 'active'
     and v_code.douyin_uid is distinct from p_douyin_uid then
    return jsonb_build_object('ok', false, 'code', 'ACCOUNT_MISMATCH');
  end if;

  update public.enterprise_activation_codes
     set status = 'active',
         device_hash = p_device_hash,
         device_name = nullif(left(btrim(coalesce(p_device_name, '')), 200), ''),
         douyin_uid = p_douyin_uid,
         douyin_nickname = nullif(left(btrim(coalesce(p_douyin_nickname, '')), 200), ''),
         douyin_unique_id = nullif(left(btrim(coalesce(p_douyin_unique_id, '')), 200), ''),
         access_token_hash = p_token_hash,
         token_issued_at = v_now,
         activated_at = coalesce(activated_at, v_now),
         last_validated_at = v_now,
         client_version = nullif(left(btrim(coalesce(p_client_version, '')), 40), '')
   where id = v_code.id
   returning * into v_code;

  insert into public.enterprise_logs (
    activation_code_id, event_type, result, client_version, detail
  ) values (
    v_code.id, 'activate', 'success', p_client_version,
    jsonb_build_object('key_hint', v_code.key_hint)
  );

  return jsonb_build_object('ok', true, 'activation', to_jsonb(v_code));
end
$$;
revoke all on function public.enterprise_activate_code(
  text, text, text, text, text, text, text, text
) from public, anon, authenticated;
grant execute on function public.enterprise_activate_code(
  text, text, text, text, text, text, text, text
) to service_role;
insert into public.enterprise_logs (
  event_type, result, detail
) values (
  'system_migration', 'success',
  '{"version":"enterprise_minimal_3_tables","tables":3}'::jsonb
);
select pg_notify('pgrst', 'reload schema');
commit;
