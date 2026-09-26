-- Make the database deadline the single time-based renewal source of truth.
-- Extending subscription_expires_at to the future re-enables an expired code;
-- suspended/revoked codes remain blocked until explicitly changed by service staff.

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
  if v_code.subscription_expires_at <= v_now then
    update public.enterprise_activation_codes
       set status = 'expired'
     where id = v_code.id;
    return jsonb_build_object('ok', false, 'code', 'SUBSCRIPTION_EXPIRED');
  end if;
  if v_code.device_hash is not null
     and v_code.device_hash is distinct from p_device_hash then
    return jsonb_build_object('ok', false, 'code', 'DEVICE_MISMATCH');
  end if;
  if v_code.douyin_uid is not null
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
do $$
declare
  v_code_id uuid;
  v_key_hash text := md5(random()::text || clock_timestamp()::text);
  v_device_hash text := md5(random()::text || 'renew-device');
  v_douyin_uid text := 'renew-self-test-' || md5(random()::text);
  v_result jsonb;
begin
  begin
    insert into public.enterprise_activation_codes (
      key_hash,
      key_hint,
      status,
      subscription_type,
      subscription_expires_at,
      device_hash,
      device_name,
      douyin_uid,
      access_token_hash,
      activated_at
    ) values (
      v_key_hash,
      'TEST',
      'expired',
      'monthly',
      clock_timestamp() + interval '31 days',
      v_device_hash,
      'deadline-renewal-self-test',
      v_douyin_uid,
      md5(random()::text || 'old-token'),
      clock_timestamp() - interval '31 days'
    ) returning id into v_code_id;

    v_result := public.enterprise_activate_code(
      v_key_hash,
      v_device_hash,
      'deadline-renewal-self-test',
      v_douyin_uid,
      '续费自测账号',
      'renew-self-test',
      'enterprise-self-test',
      md5(random()::text || 'new-token')
    );
    if coalesce((v_result ->> 'ok')::boolean, false) is not true then
      raise exception 'deadline renewal self-test failed: %', v_result;
    end if;
    if not exists (
      select 1 from public.enterprise_activation_codes
      where id = v_code_id and status = 'active'
    ) then
      raise exception 'deadline renewal self-test failed: status was not restored';
    end if;

    raise exception 'ENTERPRISE_DEADLINE_RENEWAL_SELF_TEST_ROLLBACK';
  exception
    when others then
      if sqlerrm <> 'ENTERPRISE_DEADLINE_RENEWAL_SELF_TEST_ROLLBACK' then
        raise;
      end if;
  end;

  if exists (
    select 1 from public.enterprise_activation_codes where id = v_code_id
  ) then
    raise exception 'deadline renewal self-test failed: temporary row persisted';
  end if;
end
$$;
select pg_notify('pgrst', 'reload schema');
