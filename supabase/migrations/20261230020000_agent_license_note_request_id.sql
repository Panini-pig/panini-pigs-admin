-- Screenshot-driven agent issuance.
--
-- The operator sends a payment screenshot; Muse reads its amount and remark.
--   * note      -> the remark text, stored in license_keys.order_no so the
--                  existing admin "订单备注" column shows it unchanged
--   * package   -> first_use (14.90) or renewal (9.90)
--   * request_id-> stable idempotency key for this screenshot (recommended:
--                  SHA-256 of the screenshot file). It replaces the old
--                  payment-transaction-number requirement.

do $$
begin
  if exists (
    select 1
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'agent_license_issue_logs'
       and column_name = 'order_no'
  ) then
    alter table public.agent_license_issue_logs rename column order_no to note;
  end if;
end
$$;

alter table public.agent_license_issue_logs
  add column if not exists request_id text;

-- No real orders existed on the old contract at migration time, but keep any
-- legacy rows valid and distinct if they do exist.
update public.agent_license_issue_logs
   set request_id = 'legacy:' || lpad(id::text, 12, '0')
 where outcome in ('issued', 'replayed')
   and request_id is null;

drop index if exists public.uq_agent_license_issue_logs_one_issued_per_order;
drop index if exists public.uq_agent_license_issue_logs_one_issued_per_request;

create unique index uq_agent_license_issue_logs_one_issued_per_request
  on public.agent_license_issue_logs (request_id)
  where outcome = 'issued';

create index if not exists idx_agent_license_issue_logs_request_id
  on public.agent_license_issue_logs (request_id);

alter table public.agent_license_issue_logs
  drop constraint if exists agent_license_issue_logs_request_id_check;
alter table public.agent_license_issue_logs
  add constraint agent_license_issue_logs_request_id_check
  check (
    outcome = 'rejected'
    or (request_id is not null and char_length(request_id) between 16 and 128)
  );

alter table public.agent_license_issue_logs
  drop constraint if exists agent_license_issue_logs_note_length_check;
alter table public.agent_license_issue_logs
  add constraint agent_license_issue_logs_note_length_check
  check (
    outcome = 'rejected'
    or (note is not null and char_length(note) between 1 and 128)
  );

drop function if exists public.issue_agent_license(text, text, text, text, text);

create function public.issue_agent_license(
  p_request_id text,
  p_note text,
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
  if p_request_id is null
     or char_length(p_request_id) not between 16 and 128
     or p_request_id !~ '^[A-Za-z0-9._:-]+$' then
    return jsonb_build_object('outcome', 'invalid_request');
  end if;

  if p_note is null
     or char_length(p_note) not between 1 and 128
     or p_note ~ '[[:cntrl:]]' then
    return jsonb_build_object('outcome', 'invalid_request');
  end if;

  if p_package is null or p_package not in ('first_use', 'renewal') then
    return jsonb_build_object('outcome', 'invalid_request');
  end if;

  -- Serialize requests for the same screenshot. This makes the read-then-insert
  -- idempotency check safe even when two callers arrive at the same time.
  perform pg_advisory_xact_lock(hashtextextended('agent_issue_request:' || p_request_id, 0));

  select *
    into v_existing
    from public.agent_license_issue_logs
   where request_id = p_request_id
     and outcome = 'issued'
   limit 1;

  if found then
    if v_existing.package <> p_package or v_existing.note is distinct from p_note then
      insert into public.agent_license_issue_logs
        (request_id, note, package, outcome, reason)
      values (p_request_id, p_note, p_package, 'rejected', 'request_conflict');
      return jsonb_build_object('outcome', 'request_conflict');
    end if;

    -- A retry with the same screenshot data returns the original code,
    -- creation time and expiry. It does not consume the daily allowance.
    insert into public.agent_license_issue_logs
      (request_id, note, package, amount, outcome, code, expires_at, license_key_id)
    values
      (p_request_id, p_note, p_package, v_existing.amount, 'replayed',
       v_existing.code, v_existing.expires_at, v_existing.license_key_id);

    insert into public.audit_logs
      (action, license_key_id, detail)
    values
      ('agent_issue_license', v_existing.license_key_id,
       jsonb_build_object(
         'request_id', p_request_id,
         'note', p_note,
         'package', p_package,
         'amount', v_existing.amount,
         'outcome', 'replayed',
         'code', v_existing.code,
         'expires_at', v_existing.expires_at
       )::text);

    return jsonb_build_object(
      'outcome', 'replayed',
      'code', v_existing.code,
      'expires_at', v_existing.expires_at,
      'created_at', v_existing.created_at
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
      (request_id, note, package, outcome, reason)
    values (p_request_id, p_note, p_package, 'rejected', 'daily_limit_reached');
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
    (p_key_hash, p_key_hint, p_note, v_amount, 'export', 'single',
     null, c_max_exports, 0, v_expires_at)
  returning id into v_license_id;

  insert into public.agent_license_issue_logs
    (request_id, note, package, amount, outcome, code, expires_at, license_key_id)
  values
    (p_request_id, p_note, p_package, v_amount, 'issued', p_key, v_expires_at, v_license_id);

  insert into public.audit_logs
    (action, license_key_id, detail)
  values
    ('agent_issue_license', v_license_id,
     jsonb_build_object(
       'request_id', p_request_id,
       'note', p_note,
       'package', p_package,
       'amount', v_amount,
       'outcome', 'issued',
       'code', p_key,
       'expires_at', v_expires_at
     )::text);

  return jsonb_build_object(
    'outcome', 'issued',
    'code', p_key,
    'expires_at', v_expires_at,
    'created_at', v_now
  );
end;
$$;

revoke all on function public.issue_agent_license(text, text, text, text, text, text) from public;
revoke all on function public.issue_agent_license(text, text, text, text, text, text) from anon;
revoke all on function public.issue_agent_license(text, text, text, text, text, text) from authenticated;
grant execute on function public.issue_agent_license(text, text, text, text, text, text) to service_role;

select pg_notify('pgrst', 'reload schema');
