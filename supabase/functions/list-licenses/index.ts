import { fail, ok, preflight } from "../_shared/cors.ts";
import { requireAdmin, serviceClient } from "../_shared/supabase.ts";

type LicenseRow = Record<string, unknown> & {
  status?: string;
  activated_at?: string | null;
  exports_used?: number | null;
  reports_used?: number | null;
  export_deadline?: string | null;
  expires_at?: string | null;
};

function effectiveStatus(row: LicenseRow) {
  const now = new Date();
  if (row.status === "revoked") return "revoked";
  const activated = row.status === "activated" || Boolean(row.activated_at);
  const used = Number(row.exports_used || 0) > 0 || Number(row.reports_used || 0) > 0;
  const deadline = activated ? row.export_deadline : row.expires_at;
  const expired = row.status === "expired" || Boolean(deadline && new Date(deadline) <= now);

  if (!activated) return expired ? "inactive_unused_expired" : "inactive_unused_valid";
  if (!used) return expired ? "active_unused_expired" : "active_unused_valid";
  return expired ? "active_used_expired" : "active_used_valid";
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return preflight(req);
  if (!(await requireAdmin(req))) return fail("unauthorized", 401, req);

  const body = await req.json().catch(() => ({}));
  const requestedPage = Math.max(1, Math.floor(Number(body.page) || 1));
  const pageSize = 50;
  const search = String(body.search || "").trim().slice(0, 80).replace(/[,%()_]/g, "");
  const status = String(body.status || "all");
  const period = String(body.period || "all");
  const now = new Date().toISOString();
  const columns = "id, key_hint, order_no, amount, contact_platform, status, device_id, douyin_uid, douyin_nickname, douyin_unique_id, created_at, expires_at, activated_at, export_deadline, service_type, subscription_days, max_exports, exports_used, reports_used, export_sessions(douyin_uid)";
  const supabase = serviceClient();

  function buildQuery() {
    let query = supabase.from("license_keys").select(columns, { count: "exact" });
    if (search) {
      const pattern = `%${search}%`;
      query = query.or(`key_hint.ilike.${pattern},order_no.ilike.${pattern},contact_platform.ilike.${pattern},douyin_nickname.ilike.${pattern},douyin_uid.ilike.${pattern}`);
    }
    if (period === "today" || period === "week") {
      const days = period === "today" ? 1 : 7;
      query = query.gte("created_at", new Date(Date.now() - days * 864e5).toISOString());
    }
    if (status === "revoked") query = query.eq("status", "revoked");
    if (status === "inactive_unused_valid") query = query.neq("status", "revoked").is("activated_at", null).gt("expires_at", now).neq("status", "expired");
    if (status === "inactive_unused_expired") query = query.is("activated_at", null).or(`status.eq.expired,expires_at.lte.${now}`);
    if (status === "active_unused_valid") query = query.neq("status", "revoked").not("activated_at", "is", null).eq("exports_used", 0).eq("reports_used", 0).gt("export_deadline", now).neq("status", "expired");
    if (status === "active_unused_expired") query = query.not("activated_at", "is", null).eq("exports_used", 0).eq("reports_used", 0).or(`status.eq.expired,export_deadline.lte.${now}`);
    if (status === "active_used_valid") query = query.neq("status", "revoked").not("activated_at", "is", null).or("exports_used.gt.0,reports_used.gt.0").gt("export_deadline", now).neq("status", "expired");
    if (status === "active_used_expired") query = query.not("activated_at", "is", null).or(`and(exports_used.gt.0,status.eq.expired),and(exports_used.gt.0,export_deadline.lte.${now}),and(reports_used.gt.0,status.eq.expired),and(reports_used.gt.0,export_deadline.lte.${now})`);
    return query.order("created_at", { ascending: false }).order("id", { ascending: false });
  }

  let page = requestedPage;
  let from = (page - 1) * pageSize;
  let { data, error, count } = await buildQuery().range(from, from + pageSize - 1);
  const total = count || 0;
  const totalPages = Math.max(1, Math.ceil(total / pageSize));
  if (!error && page > totalPages) {
    page = totalPages;
    from = (page - 1) * pageSize;
    const retry = await buildQuery().range(from, from + pageSize - 1);
    data = retry.data;
    error = retry.error;
  }

  if (error) return fail("database error", 500, req);
  return ok({
    licenses: (data || []).map((row) => ({ ...row, stored_status: row.status, status: effectiveStatus(row) })),
    page,
    page_size: pageSize,
    total,
    total_pages: totalPages,
  }, req);
});
