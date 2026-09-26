-- Transactional acceptance test for the Enterprise V1.0 three-table model.
-- All generated rows are rolled back before this migration completes.

do $$
declare
  v_code_id uuid;
  v_key_hash text := md5(random()::text || clock_timestamp()::text);
  v_device_hash text := md5(random()::text || 'device');
  v_other_device_hash text := md5(random()::text || 'other-device');
  v_douyin_uid text := 'self-test-' || md5(random()::text);
  v_expiry timestamptz := clock_timestamp() + interval '37 days';
  v_result jsonb;
  v_count integer;
begin
  if to_regclass('public.enterprise_activation_codes') is null
     or to_regclass('public.enterprise_payments') is null
     or to_regclass('public.enterprise_logs') is null then
    raise exception 'enterprise self-test failed: one of the required tables is missing';
  end if;

  select count(*) into v_count
  from pg_catalog.pg_tables
  where schemaname = 'public'
    and tablename like 'enterprise_%';
  if v_count <> 3 then
    raise exception 'enterprise self-test failed: expected 3 enterprise tables, found %', v_count;
  end if;

  begin
    insert into public.enterprise_activation_codes (
      key_hash,
      key_hint,
      subscription_type,
      subscription_expires_at
    ) values (
      v_key_hash,
      'TEST',
      'monthly',
      v_expiry
    )
    returning id into v_code_id;

    v_result := public.enterprise_activate_code(
      v_key_hash,
      v_device_hash,
      'transaction-self-test',
      v_douyin_uid,
      '企业订阅自测账号',
      'enterprise-self-test',
      'enterprise-self-test',
      md5(random()::text || 'token-1')
    );
    if coalesce((v_result ->> 'ok')::boolean, false) is not true then
      raise exception 'enterprise self-test failed: first activation returned %', v_result;
    end if;

    if not exists (
      select 1
      from public.enterprise_activation_codes
      where id = v_code_id
        and status = 'active'
        and device_hash = v_device_hash
        and douyin_uid = v_douyin_uid
        and subscription_expires_at = v_expiry
    ) then
      raise exception 'enterprise self-test failed: binding or exact expiry changed';
    end if;

    -- The same device/account may recover the activation and rotate its token.
    v_result := public.enterprise_activate_code(
      v_key_hash,
      v_device_hash,
      'transaction-self-test',
      v_douyin_uid,
      '企业订阅自测账号',
      'enterprise-self-test',
      'enterprise-self-test',
      md5(random()::text || 'token-2')
    );
    if coalesce((v_result ->> 'ok')::boolean, false) is not true then
      raise exception 'enterprise self-test failed: same-binding recovery returned %', v_result;
    end if;

    v_result := public.enterprise_activate_code(
      v_key_hash,
      v_other_device_hash,
      'other-device',
      v_douyin_uid,
      '企业订阅自测账号',
      'enterprise-self-test',
      'enterprise-self-test',
      md5(random()::text || 'token-3')
    );
    if v_result ->> 'code' <> 'DEVICE_MISMATCH' then
      raise exception 'enterprise self-test failed: different device returned %', v_result;
    end if;

    v_result := public.enterprise_activate_code(
      v_key_hash,
      v_device_hash,
      'transaction-self-test',
      v_douyin_uid || '-other',
      '另一个企业号',
      'enterprise-self-test-other',
      'enterprise-self-test',
      md5(random()::text || 'token-4')
    );
    if v_result ->> 'code' <> 'ACCOUNT_MISMATCH' then
      raise exception 'enterprise self-test failed: different account returned %', v_result;
    end if;

    insert into public.enterprise_payments (
      activation_code_id,
      subscription_type,
      amount_cents,
      payment_method,
      period_start,
      period_end,
      remark
    ) values (
      v_code_id,
      'monthly',
      19900,
      'self_test',
      clock_timestamp(),
      v_expiry,
      'transactional self-test; must not persist'
    );

    if not exists (
      select 1 from public.enterprise_logs
      where activation_code_id = v_code_id and event_type = 'activate'
    ) then
      raise exception 'enterprise self-test failed: activation log was not created';
    end if;

    -- Force rollback of every row above, then swallow only this sentinel.
    raise exception 'ENTERPRISE_3_TABLE_SELF_TEST_ROLLBACK';
  exception
    when others then
      if sqlerrm <> 'ENTERPRISE_3_TABLE_SELF_TEST_ROLLBACK' then
        raise;
      end if;
  end;

  if exists (
    select 1 from public.enterprise_activation_codes where id = v_code_id
  ) then
    raise exception 'enterprise self-test failed: temporary data was not rolled back';
  end if;
end
$$;
