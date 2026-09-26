-- 企业版数据库迁移记录，便于以后判断客户后台是否已升级。

insert into public.enterprise_admin_logs (
  action,
  target_type,
  operator,
  detail
) values (
  'database_migration',
  'system',
  'deployment',
  '{"version": "enterprise-1.0.0", "tables": 10, "plan": "ENTERPRISE_MONTHLY_199"}'::jsonb
);
