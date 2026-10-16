import { fail, ok, preflight } from "../_shared/cors.ts";
import { generateToken, sha256 } from "../_shared/crypto.ts";
import { serviceClient } from "../_shared/supabase.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return preflight(req);
  const body = await req.json().catch(() => ({}));
  const key = String(body.key || "").trim();
  const deviceId = String(body.device_id || "").trim();
  const douyinUid = String(body.douyin_uid || "").trim();
  const sessionHash = String(body.session_hash || "").trim();
  const douyinNickname = String(body.douyin_nickname || "").trim();
  const douyinUniqueId = String(body.douyin_unique_id || "").trim();
  if (!key || !deviceId || deviceId.length > 256 || douyinUid.length > 256) {
    return fail("invalid request", 400, req);
  }

  const supabase = serviceClient();
  const { data: license, error } = await supabase
    .from("license_keys")
    .select("*")
    .eq("key_hash", await sha256(key))
    .single();
  if (error || !license) return fail("activation failed", 404, req);

  const now = new Date();
  const expiresAt = new Date(license.expires_at);
  const planCode = license.plan_code || "export";
  const serviceType = license.service_type === "subscription" ? "subscription" : "single";
  const subscriptionDays = serviceType === "subscription"
    ? Number(license.subscription_days)
    : null;
  const requiresDouyin = planCode === "export" || planCode === "bundle";
  if (requiresDouyin && !douyinUid) return fail("douyin account is required", 400, req);
  const hasRemainingExport = license.exports_used < license.max_exports;
  const hasRemainingReport = license.reports_used < license.report_credits;
  const reusable = license.status === "activated" && license.device_id === deviceId &&
    (requiresDouyin
      ? license.export_deadline && new Date(license.export_deadline) > now && hasRemainingExport && (!license.douyin_uid || license.douyin_uid === douyinUid)
      : hasRemainingReport);
  const unusedAndValid = license.status === "unused" && expiresAt > now;
  if (!(unusedAndValid || reusable)) {
    if (license.status === "unused" && expiresAt <= now) await supabase.from("license_keys").update({ status: "expired" }).eq("id", license.id);
    return fail("activation unavailable", 403, req);
  }

  const accessDurationMs = serviceType === "subscription"
    ? subscriptionDays * 24 * 60 * 60 * 1000
    : 24 * 60 * 60 * 1000;
  const exportDeadline = license.export_deadline && new Date(license.export_deadline) > now
    ? license.export_deadline
    : new Date(now.getTime() + (requiresDouyin ? accessDurationMs : 10 * 365 * 24 * 60 * 60 * 1000)).toISOString();
  const { error: updateError } = await supabase.from("license_keys").update({
    status: "activated", device_id: deviceId, activated_at: license.activated_at || now.toISOString(),
    export_deadline: exportDeadline, douyin_uid: douyinUid || license.douyin_uid || null,
    session_hash: sessionHash || license.session_hash || null,
    douyin_nickname: douyinNickname || license.douyin_nickname || null,
    douyin_unique_id: douyinUniqueId || license.douyin_unique_id || null,
  }).eq("id", license.id);
  if (updateError) return fail("activation unavailable", 503, req);

  // Replacing a prior session keeps the one-open-session constraint intact.
  await supabase.from("export_sessions").update({ consumed_at: now.toISOString() })
    .eq("license_key_id", license.id).is("consumed_at", null);
  const token = generateToken();
  const { error: sessionError } = await supabase.from("export_sessions").insert({
    license_key_id: license.id, token_hash: await sha256(token), device_id: deviceId,
    douyin_uid: douyinUid || null, session_hash: sessionHash || null,
    expires_at: new Date(exportDeadline).toISOString(),
  });
  if (sessionError) return fail("activation unavailable", 503, req);

  await supabase.from("audit_logs").insert({ action: "activate_key", license_key_id: license.id, device_id: deviceId });
  return ok({ token, export_deadline: exportDeadline, max_exports: license.max_exports, exports_used: license.exports_used, plan_code: planCode, service_type: serviceType, subscription_days: subscriptionDays, report_credits: license.report_credits || 0, reports_used: license.reports_used || 0, douyin_uid: douyinUid || null, douyin_nickname: douyinNickname || null, douyin_unique_id: douyinUniqueId || null }, req);
});
