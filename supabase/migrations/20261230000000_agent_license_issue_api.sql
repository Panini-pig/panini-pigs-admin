-- Agent-facing activation-code issue API.
-- One log row is written for every authenticated call handled by issue_agent_license().
-- The "issued" row for an order_no is also the idempotency record and stores the
-- plaintext code so a retry can receive the same code. Only service_role can read
-- this table. The fixed plans mirror the admin page's single-service defaults.

create table if not exists public.agent_license_issue_logs (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  order_no text,
  package text,
  amount numeric(10, 2),
  outcome text not null,
  reason text,
  code text,
  expires_at timestamptz,
  license_key_id uuid references public.license_keys(id) on delete restrict,
  constraint agent_license_issue_logs_outcome_check
    check (outcome in ('issued', 'replayed', 'rejected')),
  constraint agent_license_issue_logs_package_check
    check (package is null or package in ('first_use', 'renewal')),
  constraint agent_license_issue_logs_issued_check
    check (
      outcome <> 'issued' or (
        order_no is not null and amount is not null and code is not null
        and expires_at is not null and license_key_id is not null
      )
    ),
  constraint agent_license_issue_logs_replayed_check
    check (
      outcome <> 'replayed' or (
        order_no is not null and amount is not null and code is not null
        and expires_at is not null and license_key_id is not null
      )
    ),
  constraint agent_license_issue_logs_rejected_check
    check (outcome <> 'rejected' or reason is not null)
);

-- Exactly one "issued" row per order_no. Replays append "replayed" rows.
create unique index if not exists uq_agent_license_issue_logs_one_issued_per_order
  on public.agent_license_issue_logs (order_no)
  where outcome = 'issued';

create index if not exists idx_agent_license_issue_logs_created_at
  on public.agent_license_issue_logs (created_at desc);

create index if not exists idx_agent_license_issue_logs_order_no
  on public.agent_license_issue_logs (order_no);

alter table public.agent_license_issue_logs enable row level security;
revoke all on table public.agent_license_issue_logs from public, anon, authenticated;
revoke all on table public.agent_license_issue_logs from service_role;
grant select, insert on table public.agent_license_issue_logs to service_role;
grant usage, select on sequence public.agent_license_issue_logs_id_seq to service_role;

-- There is deliberately no arbitrary amount, entitlement, or expiry parameter here.
-- first_use: ¥14.90, personal single service (24h after activation, 6 exports)
-- renewal:   ¥9.90, personal single service (24h after activation, 6 exports)
-- A new code is valid for activation for 12 hours after creation.
create or replace function public.issue_agent_license(
  p_order_no text,
  p_package text,
  p_key text,
  p_key_hash text,
  p_key_hint text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c_daily_limit constant integer := 20;
  c_max_exports constant integer := 6;
  c_activation_hours constant integer := 12;
  v_now timestamptz := now();
  v_day_start timestamptz;
  v_existing public.agent_license_issue_logs%rowtype;
  v_count integer;
  v_license_id uuid;
  v_amount numeric(10, 2);
  v_expires_at timestamptz;
begin
  if p_order_no is null
     or char_length(p_order_no) > 128
     or p_order_no !~ '^[A-Za-z0-9._:-]+$' then
    return jsonb_build_object('outcome', 'invalid_request');
  end if;

  if p_package is null or p_package not in ('first_use', 'renewal') then
    return jsonb_build_object('outcome', 'invalid_request');
  end if;

  -- Serialize requests for the same order. This makes the read-then-insert
  -- idempotency check safe even when two callers arrive at the same time.
  perform pg_advisory_xact_lock(hashtextextended('agent_issue_order:' || p_order_no, 0));

  select *
    into v_existing
    from public.agent_license_issue_logs
   where order_no = p_order_no
     and outcome = 'issued'
   limit 1;

  if found then
    if v_existing.package <> p_package then
      insert into public.agent_license_issue_logs
        (order_no, package, outcome, reason)
      values (p_order_no, p_package, 'rejected', 'order_conflict');
      return jsonb_build_object('outcome', 'order_conflict');
    end if;

    -- A retry returns the original code and expiry. It does not allocate a new
    -- code and does not consume the daily issuance allowance.
    insert into public.agent_license_issue_logs
      (order_no, package, amount, outcome, code, expires_at, license_key_id)
    values
      (p_order_no, p_package, v_existing.amount, 'replayed',
       v_existing.code, v_existing.expires_at, v_existing.license_key_id);

    insert into public.audit_logs
      (action, license_key_id, detail)
    values
      ('agent_issue_license', v_existing.license_key_id,
       jsonb_build_object(
         'order_no', p_order_no,
         'package', p_package,
         'amount', v_existing.amount,
         'outcome', 'replayed',
         'code', v_existing.code,
         'expires_at', v_existing.expires_at
       )::text);

    return jsonb_build_object(
      'outcome', 'replayed',
      'code', v_existing.code,
      'expires_at', v_existing.expires_at
    );
  end if;

  v_day_start := date_trunc('day', now() at time zone 'Asia/Shanghai') at time zone 'Asia/Shanghai';

  -- Serialize new issuances for the day so the count cannot race past the cap.
  perform pg_advisory_xact_lock(
    hashtextextended('agent_issue_day:' || to_char(v_day_start at time zone 'Asia/Shanghai', 'YYYY-MM-DD'), 0)
  );

  select count(*)
    into v_count
    from public.agent_license_issue_logs
   where outcome = 'issued'
     and created_at >= v_day_start
     and created_at < v_day_start + interval '1 day';

  if v_count >= c_daily_limit then
    insert into public.agent_license_issue_logs
      (order_no, package, outcome, reason)
    values (p_order_no, p_package, 'rejected', 'daily_limit_reached');
    return jsonb_build_object('outcome', 'daily_limit_reached');
  end if;

  v_amount := case p_package
    when 'first_use' then 14.90
    when 'renewal' then 9.90
  end;
  v_expires_at := v_now + make_interval(hours => c_activation_hours);

  insert into public.license_keys
    (key_hash, key_hint, order_no, amount, plan_code, service_type,
     subscription_days, max_exports, report_credits, expires_at)
  values
    (p_key_hash, p_key_hint, p_order_no, v_amount, 'export', 'single',
     null, c_max_exports, 0, v_expires_at)
  returning id into v_license_id;

  insert into public.agent_license_issue_logs
    (order_no, package, amount, outcome, code, expires_at, license_key_id)
  values
    (p_order_no, p_package, v_amount, 'issued', p_key, v_expires_at, v_license_id);

  insert into public.audit_logs
    (action, license_key_id, detail)
  values
    ('agent_issue_license', v_license_id,
     jsonb_build_object(
       'order_no', p_order_no,
       'package', p_package,
       'amount', v_amount,
       'outcome', 'issued',
       'code', p_key,
       'expires_at', v_expires_at
     )::text);

  return jsonb_build_object(
    'outcome', 'issued',
    'code', p_key,
    'expires_at', v_expires_at
  );
end;
$$;

revoke all on function public.issue_agent_license(text, text, text, text, text) from public;
revoke all on function public.issue_agent_license(text, text, text, text, text) from anon;
revoke all on function public.issue_agent_license(text, text, text, text, text) from authenticated;
grant execute on function public.issue_agent_license(text, text, text, text, text) to service_role;

select pg_notify('pgrst', 'reload schema');
