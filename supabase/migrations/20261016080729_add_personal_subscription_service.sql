-- Extend personal license keys with a minimal service model.
-- Existing rows stay as single-use licenses and keep their historical limits.
alter table public.license_keys
  add column if not exists service_type text not null default 'single',
  add column if not exists subscription_days integer;

-- New direct inserts should follow the new single-service allowance.
-- Existing rows are intentionally not rewritten.
alter table public.license_keys
  alter column max_exports set default 6;

alter table public.license_keys
  drop constraint if exists license_keys_service_type_check,
  add constraint license_keys_service_type_check
    check (service_type in ('single', 'subscription')),
  drop constraint if exists license_keys_subscription_days_check,
  add constraint license_keys_subscription_days_check
    check (subscription_days is null or subscription_days between 1 and 3650),
  drop constraint if exists license_keys_service_configuration_check,
  add constraint license_keys_service_configuration_check
    check (
      (service_type = 'single' and subscription_days is null)
      or
      (service_type = 'subscription' and subscription_days is not null)
    );

comment on column public.license_keys.service_type is
  'Personal service mode: single for 24-hour access, subscription for multi-day access.';
comment on column public.license_keys.subscription_days is
  'Subscription duration in days. Null for single-use service.';
