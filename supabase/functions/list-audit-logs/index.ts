import { fail, ok, preflight } from "../_shared/cors.ts";
import { requireAdmin, serviceClient } from "../_shared/supabase.ts";

const visibleActions = ["create_license", "activate_key", "consume_export", "consume_report", "admin_revoke_license", "agent_issue_license"];
function parseDetail(value: unknown): Record<string, unknown> { if (!value) return {}; if (typeof value === "object") return value as Record<string, unknown>; try { return JSON.parse(String(value)); } catch { return {}; } }

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return preflight(req);
  if (!(await requireAdmin(req))) return fail("unauthorized", 401, req);

  const body = await req.json().catch(() => ({}));
  const requestedPage = Math.max(1, Math.floor(Number(body.page) || 1));
  const pageSize = 50;
  const action = String(body.action || "all");
  const search = String(body.search || "").trim().slice(0, 80).replace(/[,%()_]/g, "");
  const supabase = serviceClient();
  let matchingLicenseIds: string[] | null = null;

  if (search) {
    matchingLicenseIds = [];
    const pattern = `%${search}%`;
    for (let from = 0;; from += 1000) {
      const { data, error } = await supabase.from("license_keys").select("id")
        .or(`key_hint.ilike.${pattern},order_no.ilike.${pattern}`)
        .order("id", { ascending: true }).range(from, from + 999);
      if (error) return fail("database error", 500, req);
      matchingLicenseIds.push(...(data || []).map((row) => row.id));
      if ((data || []).length < 1000) break;
    }
    if (matchingLicenseIds.length === 0) {
      return ok({ logs: [], page: 1, page_size: pageSize, total: 0, total_pages: 1 }, req);
    }
  }

  function buildQuery() {
    let query = supabase.from("audit_logs")
      .select("id, action, license_key_id, device_id, detail, created_at", { count: "exact" })
      .in("action", action !== "all" && visibleActions.includes(action) ? [action] : visibleActions);
    if (matchingLicenseIds) query = query.in("license_key_id", matchingLicenseIds);
    return query.order("created_at", { ascending: false }).order("id", { ascending: false });
  }

  let page = requestedPage;
  let from = (page - 1) * pageSize;
  let { data: logs, error, count } = await buildQuery().range(from, from + pageSize - 1);
  const total = count || 0;
  const totalPages = Math.max(1, Math.ceil(total / pageSize));
  if (!error && page > totalPages) {
    page = totalPages;
    from = (page - 1) * pageSize;
    const retry = await buildQuery().range(from, from + pageSize - 1);
    logs = retry.data;
    error = retry.error;
  }
  if (error) return fail("database error", 500, req);

  const licenseIds = [...new Set((logs || []).map((row) => row.license_key_id).filter(Boolean))];
  const licenseMap = new Map();
  if (licenseIds.length) {
    const { data: licenses, error: licenseError } = await supabase.from("license_keys")
      .select("id, key_hint, order_no, amount, contact_platform, douyin_nickname, douyin_uid")
      .in("id", licenseIds);
    if (licenseError) return fail("database error", 500, req);
    for (const license of licenses || []) licenseMap.set(license.id, license);
  }

  const entries = (logs || []).map((row) => {
    const detail = parseDetail(row.detail);
    const license = licenseMap.get(row.license_key_id) || {};
    return {
      id: row.id,
      action: row.action,
      created_at: row.created_at,
      key_hint: license.key_hint || detail.key_hint || null,
      order_no: license.order_no || detail.order_no || null,
      amount: license.amount ?? detail.amount ?? null,
      package: detail.package ?? null,
      contact_platform: license.contact_platform || detail.contact_platform || null,
      douyin_nickname: license.douyin_nickname || null,
      douyin_uid: license.douyin_uid || null,
      remaining: detail.remaining ?? null,
    };
  });
  return ok({ logs: entries, page, page_size: pageSize, total, total_pages: totalPages }, req);
});
