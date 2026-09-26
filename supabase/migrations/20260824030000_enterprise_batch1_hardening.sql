-- 企业版 V1.0.0 第一批：订单、激活、续费和令牌轮换事务加固。
-- 不新增业务表；只扩展订单类型并增加仅 service_role 可执行的事务函数。

alter table public.enterprise_orders
  add column if not exists order_type text not null default 'renewal';
alter table public.enterprise_orders
  drop constraint if exists enterprise_orders_order_type_check;
alter table public.enterprise_orders
  add constraint enterprise_orders_order_type_check
  check (order_type in ('initial', 'renewal'));
create index if not exists idx_enterprise_orders_type_time
  on public.enterprise_orders(license_id, order_type, created_at desc);
create unique index if not exists uq_enterprise_one_initial_order
  on public.enterprise_orders(license_id)
  where order_type = 'initial';
create or replace function public.enterprise_start_subscription(
  p_license_id uuid,
  p_order_no text,
  p_amount_cents integer,
  p_payment_method text,
  p_remark text default null,
  p_operator text default 'admin',
  p_ip text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_license public.enterprise_licenses%rowtype;
  v_order public.enterprise_orders%rowtype;
begin
  p_order_no := btrim(coalesce(p_order_no, ''));
  p_payment_method := btrim(coalesce(p_payment_method, 'manual'));
  if p_order_no = '' then
    return jsonb_build_object('ok', false, 'code', 'ORDER_NO_REQUIRED');
  end if;
  if p_amount_cents is null or p_amount_cents < 0 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_AMOUNT');
  end if;
  if p_payment_method not in ('manual', 'wechat', 'alipay', 'bank') then
    return jsonb_build_object('ok', false, 'code', 'INVALID_PAYMENT_METHOD');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_order_no, 0));
  select * into v_order
    from public.enterprise_orders
    where order_no = p_order_no
    for update;
  if found then
    if v_order.license_id = p_license_id
       and v_order.order_type = 'initial'
       and v_order.amount_cents = p_amount_cents
       and v_order.payment_method = p_payment_method then
      select * into v_license from public.enterprise_licenses where id = p_license_id;
      return jsonb_build_object(
        'ok', true,
        'duplicate', true,
        'license', to_jsonb(v_license),
        'order', to_jsonb(v_order)
      );
    end if;
    return jsonb_build_object('ok', false, 'code', 'ORDER_NO_CONFLICT');
  end if;

  select * into v_license
    from public.enterprise_licenses
    where id = p_license_id
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'LICENSE_NOT_FOUND');
  end if;
  if v_license.license_status not in ('draft', 'pending') then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_ALREADY_STARTED');
  end if;

  select * into v_order
    from public.enterprise_orders
    where license_id = p_license_id
      and order_type = 'initial'
    limit 1
    for update;
  if found then
    return jsonb_build_object('ok', false, 'code', 'INITIAL_ORDER_EXISTS');
  end if;

  update public.enterprise_licenses
     set license_status = 'pending',
         plan_code = 'ENTERPRISE_MONTHLY_199',
         plan_name = '企业版月度订阅',
         price_cents = p_amount_cents,
         billing_months = 1,
         allowed_accounts = 1,
         allowed_devices = 1,
         unlimited_scrape = true,
         unlimited_export = true
   where id = p_license_id
   returning * into v_license;

  insert into public.enterprise_orders (
    order_no, license_id, order_type, amount_cents, months,
    payment_method, status, paid_at, remark
  ) values (
    p_order_no, p_license_id, 'initial', p_amount_cents, 1,
    p_payment_method, 'paid', now(), nullif(btrim(coalesce(p_remark, '')), '')
  ) returning * into v_order;

  insert into public.enterprise_logs (
    license_id, event_category, event_action, result, operator, detail, ip
  ) values (
    p_license_id, 'admin', 'create-subscription', 'success',
    left(coalesce(p_operator, 'admin'), 100),
    jsonb_build_object(
      'order_no', p_order_no,
      'amount_cents', p_amount_cents,
      'plan_code', 'ENTERPRISE_MONTHLY_199'
    ),
    nullif(left(coalesce(p_ip, ''), 200), '')
  );

  return jsonb_build_object(
    'ok', true,
    'duplicate', false,
    'license', to_jsonb(v_license),
    'order', to_jsonb(v_order)
  );
end;
$$;
create or replace function public.enterprise_activate_license(
  p_activation_code_hash text,
  p_device_hash text,
  p_device_name text,
  p_douyin_uid text,
  p_douyin_nickname text,
  p_douyin_unique_id text,
  p_app_version text,
  p_token_hash text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_license public.enterprise_licenses%rowtype;
  v_session public.enterprise_sessions%rowtype;
  v_initial_order public.enterprise_orders%rowtype;
  v_now timestamptz := now();
  v_period_start timestamptz;
  v_period_end timestamptz;
  v_grace_until timestamptz;
  v_session_end timestamptz;
begin
  if nullif(btrim(coalesce(p_activation_code_hash, '')), '') is null
     or nullif(btrim(coalesce(p_device_hash, '')), '') is null
     or nullif(btrim(coalesce(p_douyin_uid, '')), '') is null
     or nullif(btrim(coalesce(p_token_hash, '')), '') is null then
    return jsonb_build_object('ok', false, 'code', 'REQUIRED_FIELDS_MISSING');
  end if;

  select * into v_license
    from public.enterprise_licenses
    where activation_code_hash = p_activation_code_hash
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'LICENSE_NOT_FOUND');
  end if;
  if v_license.activation_status <> 'unused' then
    return jsonb_build_object('ok', false, 'code', 'ACTIVATION_CODE_USED');
  end if;
  if v_license.activation_code_expires_at is null
     or v_license.activation_code_expires_at <= v_now then
    update public.enterprise_licenses
       set activation_status = 'expired'
     where id = v_license.id;
    return jsonb_build_object('ok', false, 'code', 'ACTIVATION_CODE_EXPIRED');
  end if;
  if v_license.license_status in ('suspended', 'cancelled', 'expired') then
    return jsonb_build_object('ok', false, 'code',
      case v_license.license_status
        when 'suspended' then 'SUBSCRIPTION_SUSPENDED'
        when 'cancelled' then 'SUBSCRIPTION_CANCELLED'
        else 'SUBSCRIPTION_EXPIRED'
      end
    );
  end if;
  if v_license.license_status = 'draft' then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_NOT_READY');
  end if;
  if v_license.device_status = 'active' and v_license.device_hash <> p_device_hash then
    return jsonb_build_object('ok', false, 'code', 'DEVICE_MISMATCH');
  end if;
  if v_license.douyin_account_status = 'active' and v_license.douyin_uid <> p_douyin_uid then
    return jsonb_build_object('ok', false, 'code', 'ACCOUNT_MISMATCH');
  end if;

  select * into v_initial_order
    from public.enterprise_orders
    where license_id = v_license.id
      and order_type = 'initial'
      and status = 'paid'
    order by created_at desc
    limit 1
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'INITIAL_ORDER_REQUIRED');
  end if;

  if v_license.period_start is null
     or v_license.period_end is null
     or v_license.license_status = 'pending' then
    v_period_start := v_now;
    v_period_end := v_now + make_interval(months => greatest(1, v_license.billing_months));
    v_grace_until := v_period_end + interval '72 hours';
  else
    v_period_start := v_license.period_start;
    v_period_end := v_license.period_end;
    v_grace_until := coalesce(v_license.grace_until, v_period_end + interval '72 hours');
  end if;
  v_session_end := least(v_grace_until, v_now + interval '7 days');
  if v_session_end <= v_now then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_EXPIRED');
  end if;

  update public.enterprise_sessions
     set revoked_at = v_now,
         revoke_reason = 'reactivated'
   where license_id = v_license.id
     and revoked_at is null;

  update public.enterprise_licenses
     set activation_status = 'used',
         activation_code_used_at = v_now,
         license_status = 'active',
         period_start = v_period_start,
         period_end = v_period_end,
         grace_until = v_grace_until,
         device_hash = p_device_hash,
         device_name = nullif(left(btrim(coalesce(p_device_name, '')), 200), ''),
         device_status = 'active',
         device_activated_at = coalesce(device_activated_at, v_now),
         device_released_at = null,
         device_release_reason = null,
         douyin_uid = p_douyin_uid,
         douyin_nickname = nullif(left(btrim(coalesce(p_douyin_nickname, '')), 200), ''),
         douyin_unique_id = nullif(left(btrim(coalesce(p_douyin_unique_id, '')), 200), ''),
         douyin_account_status = 'active',
         douyin_bound_at = coalesce(douyin_bound_at, v_now),
         douyin_released_at = null,
         app_version = nullif(left(btrim(coalesce(p_app_version, '')), 40), ''),
         activated_at = coalesce(activated_at, v_now),
         last_seen_at = v_now,
         last_validated_at = v_now
   where id = v_license.id
   returning * into v_license;

  insert into public.enterprise_sessions (
    license_id, token_hash, issued_at, expires_at, last_verified_at
  ) values (
    v_license.id, p_token_hash, v_now, v_session_end, v_now
  ) returning * into v_session;

  update public.enterprise_orders
     set period_start = coalesce(period_start, v_period_start),
         period_end = coalesce(period_end, v_period_end)
   where id = v_initial_order.id;

  insert into public.enterprise_logs (
    license_id, event_category, event_action, result, app_version, detail
  ) values (
    v_license.id, 'client', 'activate', 'success',
    nullif(left(btrim(coalesce(p_app_version, '')), 40), ''),
    jsonb_build_object('activation_code_prefix', v_license.activation_code_prefix)
  );

  return jsonb_build_object(
    'ok', true,
    'license', to_jsonb(v_license),
    'session', to_jsonb(v_session)
  );
end;
$$;
create or replace function public.enterprise_renew_license(
  p_license_id uuid,
  p_order_no text,
  p_amount_cents integer,
  p_months integer,
  p_payment_method text,
  p_remark text default null,
  p_operator text default 'admin',
  p_ip text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_license public.enterprise_licenses%rowtype;
  v_order public.enterprise_orders%rowtype;
  v_now timestamptz := now();
  v_base timestamptz;
  v_period_end timestamptz;
begin
  p_order_no := btrim(coalesce(p_order_no, ''));
  p_payment_method := btrim(coalesce(p_payment_method, 'manual'));
  if p_order_no = '' then
    return jsonb_build_object('ok', false, 'code', 'ORDER_NO_REQUIRED');
  end if;
  if p_amount_cents is null or p_amount_cents < 0 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_AMOUNT');
  end if;
  if p_months is null or p_months < 1 or p_months > 36 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_MONTHS');
  end if;
  if p_payment_method not in ('manual', 'wechat', 'alipay', 'bank') then
    return jsonb_build_object('ok', false, 'code', 'INVALID_PAYMENT_METHOD');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_order_no, 0));
  select * into v_order
    from public.enterprise_orders
    where order_no = p_order_no
    for update;
  if found then
    if v_order.license_id = p_license_id
       and v_order.order_type = 'renewal'
       and v_order.amount_cents = p_amount_cents
       and v_order.months = p_months
       and v_order.payment_method = p_payment_method then
      select * into v_license from public.enterprise_licenses where id = p_license_id;
      return jsonb_build_object(
        'ok', true,
        'duplicate', true,
        'license', to_jsonb(v_license),
        'order', to_jsonb(v_order)
      );
    end if;
    return jsonb_build_object('ok', false, 'code', 'ORDER_NO_CONFLICT');
  end if;

  select * into v_license
    from public.enterprise_licenses
    where id = p_license_id
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'LICENSE_NOT_FOUND');
  end if;
  if v_license.license_status = 'cancelled' then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_CANCELLED');
  end if;

  v_base := case
    when v_license.period_end is not null and v_license.period_end > v_now
      then v_license.period_end
    else v_now
  end;
  v_period_end := v_base + make_interval(months => p_months);

  insert into public.enterprise_orders (
    order_no, license_id, order_type, amount_cents, months,
    payment_method, status, paid_at, period_start, period_end, remark
  ) values (
    p_order_no, p_license_id, 'renewal', p_amount_cents, p_months,
    p_payment_method, 'paid', v_now, v_base, v_period_end,
    nullif(btrim(coalesce(p_remark, '')), '')
  ) returning * into v_order;

  update public.enterprise_licenses
     set license_status = 'active',
         period_start = coalesce(period_start, v_now),
         period_end = v_period_end,
         grace_until = v_period_end + interval '72 hours'
   where id = p_license_id
   returning * into v_license;

  insert into public.enterprise_logs (
    license_id, event_category, event_action, result, operator, detail, ip
  ) values (
    p_license_id, 'admin', 'renew-subscription', 'success',
    left(coalesce(p_operator, 'admin'), 100),
    jsonb_build_object(
      'months', p_months,
      'amount_cents', p_amount_cents,
      'order_no', p_order_no,
      'period_end', v_period_end
    ),
    nullif(left(coalesce(p_ip, ''), 200), '')
  );

  return jsonb_build_object(
    'ok', true,
    'duplicate', false,
    'license', to_jsonb(v_license),
    'order', to_jsonb(v_order)
  );
end;
$$;
create or replace function public.enterprise_rotate_session(
  p_old_token_hash text,
  p_new_token_hash text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_old_session public.enterprise_sessions%rowtype;
  v_new_session public.enterprise_sessions%rowtype;
  v_license public.enterprise_licenses%rowtype;
  v_now timestamptz := now();
  v_session_end timestamptz;
begin
  select * into v_old_session
    from public.enterprise_sessions
    where token_hash = p_old_token_hash
    for update;
  if not found or v_old_session.revoked_at is not null then
    return jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND');
  end if;
  if v_old_session.expires_at + interval '72 hours' <= v_now then
    return jsonb_build_object('ok', false, 'code', 'SESSION_EXPIRED');
  end if;

  select * into v_license
    from public.enterprise_licenses
    where id = v_old_session.license_id
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'LICENSE_NOT_FOUND');
  end if;
  if v_license.license_status not in ('active', 'grace')
     or coalesce(v_license.grace_until, v_license.period_end) <= v_now then
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_EXPIRED');
  end if;

  v_session_end := least(
    coalesce(v_license.grace_until, v_license.period_end),
    v_now + interval '7 days'
  );
  update public.enterprise_sessions
     set revoked_at = v_now,
         revoke_reason = 'token_refreshed'
   where id = v_old_session.id;

  insert into public.enterprise_sessions (
    license_id, token_hash, issued_at, expires_at, last_verified_at
  ) values (
    v_license.id, p_new_token_hash, v_now, v_session_end, v_now
  ) returning * into v_new_session;

  return jsonb_build_object(
    'ok', true,
    'license', to_jsonb(v_license),
    'session', to_jsonb(v_new_session)
  );
end;
$$;
revoke all on function public.enterprise_start_subscription(uuid, text, integer, text, text, text, text) from public, anon, authenticated;
revoke all on function public.enterprise_activate_license(text, text, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.enterprise_renew_license(uuid, text, integer, integer, text, text, text, text) from public, anon, authenticated;
revoke all on function public.enterprise_rotate_session(text, text) from public, anon, authenticated;
grant execute on function public.enterprise_start_subscription(uuid, text, integer, text, text, text, text) to service_role;
grant execute on function public.enterprise_activate_license(text, text, text, text, text, text, text, text) to service_role;
grant execute on function public.enterprise_renew_license(uuid, text, integer, integer, text, text, text, text) to service_role;
grant execute on function public.enterprise_rotate_session(text, text) to service_role;
insert into public.enterprise_logs (
  event_category, event_action, result, operator, detail
) values (
  'system', 'batch1_hardening', 'success', 'deployment',
  '{"version":"enterprise-1.0.0","batch":1,"transactions":["subscription","activation","renewal","token_rotation"]}'::jsonb
);
select pg_notify('pgrst', 'reload schema');
