begin;

create or replace function public.admin_revoke_personal_licenses(
  p_license_ids uuid[],
  p_admin_email text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_license public.license_keys%rowtype;
  v_requested integer;
  v_found integer;
  v_revoked integer := 0;
  v_already_revoked integer := 0;
begin
  select count(distinct id) into v_requested from unnest(p_license_ids) as requested(id);
  if v_requested < 1 or v_requested > 100 then raise exception 'invalid request'; end if;

  select count(*) into v_found
  from public.license_keys
  where id = any(p_license_ids);
  if v_found <> v_requested then raise exception 'one or more licenses not found'; end if;

  for v_license in
    select * from public.license_keys
    where id = any(p_license_ids)
    order by id
    for update
  loop
    if v_license.status = 'revoked' then
      v_already_revoked := v_already_revoked + 1;
      continue;
    end if;

    update public.license_keys
    set status = 'revoked', updated_at = now()
    where id = v_license.id;

    update public.export_sessions
    set consumed_at = coalesce(consumed_at, now())
    where license_key_id = v_license.id;

    insert into public.audit_logs(action, license_key_id, detail)
    values ('admin_revoke_license', v_license.id, jsonb_build_object(
      'key_hint', v_license.key_hint,
      'previous_status', v_license.status,
      'admin_email', nullif(left(lower(btrim(coalesce(p_admin_email, ''))), 320), '')
    )::text);

    v_revoked := v_revoked + 1;
  end loop;

  return jsonb_build_object(
    'revoked', v_revoked,
    'already_revoked', v_already_revoked,
    'requested', v_requested
  );
end
$$;

revoke all on function public.admin_revoke_personal_licenses(uuid[], text) from public, anon, authenticated;
grant execute on function public.admin_revoke_personal_licenses(uuid[], text) to service_role;

select pg_notify('pgrst', 'reload schema');
commit;