-- ============================================================
-- 数据看板统计（个人授权工作站）
-- 在 Supabase Dashboard → SQL Editor 中执行一次即可。
--
-- 作用：扩展原有的 admin_dashboard_stats()，在保留
-- 「今日 / 累计 / 近 7 日」的前提下，额外返回
--   · month      本月收入、成交、客单价、日均、环比（与上月同期对比）
--   · week       本周收入、成交、客单价、环比（与上周同期对比）
--   · daily      近 30 天逐日收入与单量
--   · monthly    近 6 个月逐月收入与单量
--   · platforms  按「首次联系平台」拆分的成交数量与金额
--
-- 所有日期边界按北京时间（Asia/Shanghai）计算；
-- 周三/周一等自然周以周一为起点。
-- Edge Function 不需要重新部署，前端会自动使用新增字段。
-- ============================================================

create or replace function public.admin_dashboard_stats()
returns jsonb
language sql
security definer
set search_path = public
as $$
  with bounds as (
    select
      (now() at time zone 'Asia/Shanghai') as local_now,
      (date_trunc('day', now() at time zone 'Asia/Shanghai') at time zone 'Asia/Shanghai') as today_start,
      (date_trunc('week', now() at time zone 'Asia/Shanghai') at time zone 'Asia/Shanghai') as week_start,
      (date_trunc('month', now() at time zone 'Asia/Shanghai') at time zone 'Asia/Shanghai') as month_start,
      (date_trunc('month', (now() at time zone 'Asia/Shanghai') - interval '1 month') at time zone 'Asia/Shanghai') as prev_month_start
  ),
  windows as (
    select
      b.*,
      b.prev_month_start + (b.local_now - (b.month_start at time zone 'Asia/Shanghai')) as prev_month_same_end,
      (b.week_start - interval '7 days') as prev_week_start,
      (b.week_start - interval '7 days') + (b.local_now - (b.week_start at time zone 'Asia/Shanghai')) as prev_week_same_end,
      greatest(1, extract(day from b.local_now)::int) as month_days
    from bounds b
  ),
  totals as (
    select
      count(*) filter (where k.created_at >= w.today_start) as today_orders,
      coalesce(sum(k.amount) filter (where k.created_at >= w.today_start), 0) as today_revenue,
      count(*) as total_orders,
      coalesce(sum(k.amount), 0) as total_revenue,
      count(*) filter (where k.created_at >= w.month_start) as month_orders,
      coalesce(sum(k.amount) filter (where k.created_at >= w.month_start), 0) as month_revenue,
      count(*) filter (where k.created_at >= w.week_start) as week_orders,
      coalesce(sum(k.amount) filter (where k.created_at >= w.week_start), 0) as week_revenue,
      count(*) filter (where k.created_at >= w.prev_month_start and k.created_at < w.prev_month_same_end) as prev_month_orders,
      coalesce(sum(k.amount) filter (where k.created_at >= w.prev_month_start and k.created_at < w.prev_month_same_end), 0) as prev_month_revenue,
      count(*) filter (where k.created_at >= w.prev_week_start and k.created_at < w.prev_week_same_end) as prev_week_orders,
      coalesce(sum(k.amount) filter (where k.created_at >= w.prev_week_start and k.created_at < w.prev_week_same_end), 0) as prev_week_revenue
    from public.license_keys k
    cross join windows w
  ),
  days as (
    select generate_series(
      (now() at time zone 'Asia/Shanghai')::date - 29,
      (now() at time zone 'Asia/Shanghai')::date,
      interval '1 day'
    )::date as day
  ),
  daily_totals as (
    select
      d.day,
      count(k.id) as orders,
      coalesce(sum(k.amount), 0) as revenue
    from days d
    left join public.license_keys k
      on (k.created_at at time zone 'Asia/Shanghai')::date = d.day
    group by d.day
  ),
  months as (
    select generate_series(
      date_trunc('month', (now() at time zone 'Asia/Shanghai')::date) - interval '5 months',
      date_trunc('month', (now() at time zone 'Asia/Shanghai')::date),
      interval '1 month'
    )::date as month
  ),
  monthly_totals as (
    select
      m.month,
      count(k.id) as orders,
      coalesce(sum(k.amount), 0) as revenue
    from months m
    left join public.license_keys k
      on date_trunc('month', k.created_at at time zone 'Asia/Shanghai')::date = m.month
    group by m.month
  ),
  platform_totals as (
    select
      coalesce(nullif(btrim(k.contact_platform), ''), '未填写') as platform,
      count(*) as orders,
      coalesce(sum(k.amount), 0) as revenue
    from public.license_keys k
    group by 1
  )
  select jsonb_build_object(
    'today_orders', t.today_orders,
    'today_revenue', t.today_revenue,
    'total_orders', t.total_orders,
    'total_revenue', t.total_revenue,
    'trend', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'date', to_char(day, 'MM-DD'),
        'orders', orders,
        'revenue', revenue
      ) order by day), '[]'::jsonb)
      from daily_totals
      where day >= (w.local_now::date - 6)
    ),
    'daily', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'date', to_char(day, 'MM-DD'),
        'orders', orders,
        'revenue', revenue
      ) order by day), '[]'::jsonb)
      from daily_totals
    ),
    'monthly', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'date', to_char(month, 'YYYY-MM'),
        'orders', orders,
        'revenue', revenue
      ) order by month), '[]'::jsonb)
      from monthly_totals
    ),
    'month', jsonb_build_object(
      'label', to_char(w.month_start at time zone 'Asia/Shanghai', 'YYYY-MM'),
      'revenue', t.month_revenue,
      'orders', t.month_orders,
      'avg', round(case when t.month_orders > 0 then t.month_revenue / t.month_orders else 0 end, 2),
      'prev_label', to_char(w.prev_month_start at time zone 'Asia/Shanghai', 'YYYY-MM'),
      'prev_revenue', t.prev_month_revenue,
      'prev_orders', t.prev_month_orders,
      'days', w.month_days,
      'daily_revenue', round(t.month_revenue / w.month_days, 2),
      'daily_orders', round(t.month_orders::numeric / w.month_days, 2)
    ),
    'week', jsonb_build_object(
      'label', to_char(w.week_start at time zone 'Asia/Shanghai', 'MM-DD'),
      'revenue', t.week_revenue,
      'orders', t.week_orders,
      'avg', round(case when t.week_orders > 0 then t.week_revenue / t.week_orders else 0 end, 2),
      'prev_revenue', t.prev_week_revenue,
      'prev_orders', t.prev_week_orders
    ),
    'platforms', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'platform', platform,
        'orders', orders,
        'revenue', revenue
      ) order by orders desc, revenue desc), '[]'::jsonb)
      from platform_totals
    )
  )
  from totals t
  cross join windows w;
$$;

comment on function public.admin_dashboard_stats() is 'Personal admin workstation analytics (Beijing time).';

revoke all on function public.admin_dashboard_stats() from public;
grant execute on function public.admin_dashboard_stats() to service_role;
