-- 企业版第一批事务自检。
-- 所有测试业务数据都位于异常子事务中，成功后用哨兵异常整体回滚。

do $$
declare
  v_license_id uuid := gen_random_uuid();
  v_result jsonb;
  v_period_end timestamptz;
  v_renewed_end timestamptz;
  v_count integer;
begin
  begin
    insert into public.enterprise_licenses (
      id, company_name, license_status
    ) values (
      v_license_id, '__BATCH1_TRANSACTION_SELF_TEST__', 'draft'
    );

    v_result := public.enterprise_start_subscription(
      v_license_id,
      '__BATCH1_INITIAL_ORDER__',
      19900,
      'manual',
      'automatic rollback self test',
      'batch1-self-test',
      '127.0.0.1'
    );
    if not coalesce((v_result->>'ok')::boolean, false) then
      raise exception 'start subscription self test failed: %', v_result;
    end if;

    v_result := public.enterprise_start_subscription(
      v_license_id,
      '__BATCH1_INITIAL_ORDER__',
      19900,
      'manual',
      'automatic rollback self test',
      'batch1-self-test',
      '127.0.0.1'
    );
    if not coalesce((v_result->>'duplicate')::boolean, false) then
      raise exception 'initial order idempotency self test failed: %', v_result;
    end if;

    select count(*) into v_count
      from public.enterprise_orders
      where license_id = v_license_id;
    if v_count <> 1 then
      raise exception 'initial order count expected 1, got %', v_count;
    end if;

    update public.enterprise_licenses
       set activation_code_hash = '__BATCH1_ACTIVATION_HASH__',
           activation_code_prefix = 'BATCH1',
           activation_status = 'unused',
           activation_code_expires_at = now() + interval '1 hour'
     where id = v_license_id;

    v_result := public.enterprise_activate_license(
      '__BATCH1_ACTIVATION_HASH__',
      '__BATCH1_DEVICE_HASH__',
      'batch1-device',
      '__BATCH1_DOUYIN_UID__',
      'batch1-account',
      'batch1-unique-id',
      'enterprise-1.0.0-self-test',
      '__BATCH1_TOKEN_HASH_1__'
    );
    if not coalesce((v_result->>'ok')::boolean, false) then
      raise exception 'activation self test failed: %', v_result;
    end if;

    select period_end into v_period_end
      from public.enterprise_licenses
      where id = v_license_id;
    if v_period_end is null then
      raise exception 'activation did not create subscription period';
    end if;

    v_result := public.enterprise_activate_license(
      '__BATCH1_ACTIVATION_HASH__',
      '__BATCH1_DEVICE_HASH__',
      'batch1-device',
      '__BATCH1_DOUYIN_UID__',
      'batch1-account',
      'batch1-unique-id',
      'enterprise-1.0.0-self-test',
      '__BATCH1_TOKEN_HASH_REPEAT__'
    );
    if v_result->>'code' <> 'ACTIVATION_CODE_USED' then
      raise exception 'activation reuse self test failed: %', v_result;
    end if;

    v_result := public.enterprise_renew_license(
      v_license_id,
      '__BATCH1_RENEWAL_ORDER__',
      19900,
      1,
      'manual',
      'automatic rollback self test',
      'batch1-self-test',
      '127.0.0.1'
    );
    if not coalesce((v_result->>'ok')::boolean, false) then
      raise exception 'renewal self test failed: %', v_result;
    end if;

    select period_end into v_renewed_end
      from public.enterprise_licenses
      where id = v_license_id;
    if v_renewed_end <= v_period_end then
      raise exception 'renewal did not extend period: old %, new %', v_period_end, v_renewed_end;
    end if;

    v_result := public.enterprise_renew_license(
      v_license_id,
      '__BATCH1_RENEWAL_ORDER__',
      19900,
      1,
      'manual',
      'automatic rollback self test',
      'batch1-self-test',
      '127.0.0.1'
    );
    if not coalesce((v_result->>'duplicate')::boolean, false) then
      raise exception 'renewal idempotency self test failed: %', v_result;
    end if;
    if (select period_end from public.enterprise_licenses where id = v_license_id) <> v_renewed_end then
      raise exception 'duplicate renewal changed subscription period';
    end if;

    select count(*) into v_count
      from public.enterprise_orders
      where license_id = v_license_id;
    if v_count <> 2 then
      raise exception 'total order count expected 2, got %', v_count;
    end if;

    v_result := public.enterprise_rotate_session(
      '__BATCH1_TOKEN_HASH_1__',
      '__BATCH1_TOKEN_HASH_2__'
    );
    if not coalesce((v_result->>'ok')::boolean, false) then
      raise exception 'token rotation self test failed: %', v_result;
    end if;
    if not exists (
      select 1 from public.enterprise_sessions
      where license_id = v_license_id
        and token_hash = '__BATCH1_TOKEN_HASH_2__'
        and revoked_at is null
    ) then
      raise exception 'new active token session not found';
    end if;
    if not exists (
      select 1 from public.enterprise_sessions
      where license_id = v_license_id
        and token_hash = '__BATCH1_TOKEN_HASH_1__'
        and revoked_at is not null
    ) then
      raise exception 'old token session was not revoked';
    end if;

    raise exception '__BATCH1_SELF_TEST_ROLLBACK__';
  exception
    when others then
      if sqlerrm <> '__BATCH1_SELF_TEST_ROLLBACK__' then
        raise;
      end if;
  end;

  if exists (
    select 1 from public.enterprise_licenses
    where id = v_license_id
  ) then
    raise exception 'batch1 self test rollback failed';
  end if;
end;
$$;
insert into public.enterprise_logs (
  event_category, event_action, result, operator, detail
) values (
  'system', 'batch1_transaction_self_test', 'success', 'deployment',
  '{"rolled_back":true,"business_rows_left":0,"checks":["initial_order","activation","renewal","idempotency","token_rotation"]}'::jsonb
);
