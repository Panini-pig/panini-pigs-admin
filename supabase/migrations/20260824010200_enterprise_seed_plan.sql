-- 当前唯一销售档位：199 元/月，1 个抖音企业号，1 台活动设备。

insert into public.enterprise_plans (
  plan_code,
  plan_name,
  price_cents,
  billing_months,
  allowed_accounts,
  allowed_devices,
  unlimited_scrape,
  unlimited_export,
  features,
  status
) values (
  'ENTERPRISE_MONTHLY_199',
  '企业版月度订阅',
  19900,
  1,
  1,
  1,
  true,
  true,
  '{"viewer": true, "json": true, "jsonl": true, "excel": true, "html": true}'::jsonb,
  'active'
)
on conflict (plan_code) do update set
  plan_name = excluded.plan_name,
  price_cents = excluded.price_cents,
  billing_months = excluded.billing_months,
  allowed_accounts = excluded.allowed_accounts,
  allowed_devices = excluded.allowed_devices,
  unlimited_scrape = excluded.unlimited_scrape,
  unlimited_export = excluded.unlimited_export,
  features = excluded.features,
  status = excluded.status,
  updated_at = now();
