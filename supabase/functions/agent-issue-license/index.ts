import { createClient } from "npm:@supabase/supabase-js@2";
import { generateLicenseKey, sha256 } from "../_shared/crypto.ts";

const PACKAGES = new Set(["first_use", "renewal"]);
const ORDER_NO_RE = /^[A-Za-z0-9._:-]{1,128}$/;

type IssueResult = {
  outcome?: string;
  code?: string;
  expires_at?: string;
};

function respond(body: Record<string, unknown>, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

function unauthorized(): Response {
  const response = respond({ error: "unauthorized" }, 401);
  response.headers.set("WWW-Authenticate", "Bearer");
  return response;
}

function safeEqual(left: string, right: string): boolean {
  if (left.length !== right.length) return false;
  let difference = 0;
  for (let i = 0; i < left.length; i++) {
    difference |= left.charCodeAt(i) ^ right.charCodeAt(i);
  }
  return difference === 0;
}

function serviceClient() {
  const url = Deno.env.get("SUPABASE_URL");
  const key =
    Deno.env.get("SERVICE_ROLE_KEY") ||
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("supabase env not configured");
  return createClient(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

async function recordRejected(
  db: ReturnType<typeof serviceClient>,
  reason: string,
  orderNo: unknown,
  packageName: unknown,
): Promise<void> {
  try {
    const { error } = await db.from("agent_license_issue_logs").insert({
      order_no: typeof orderNo === "string" ? orderNo.slice(0, 128) : null,
      package: typeof packageName === "string" && PACKAGES.has(packageName)
        ? packageName
        : null,
      outcome: "rejected",
      reason,
    });
    if (error) console.error("agent issue rejection log failed");
  } catch {
    console.error("agent issue rejection log failed");
  }
}

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    const response = respond({ error: "method_not_allowed" }, 405);
    response.headers.set("Allow", "POST");
    return response;
  }

  const configuredHash = (Deno.env.get("AGENT_ISSUE_TOKEN_SHA256") || "")
    .trim()
    .toLowerCase();
  if (!configuredHash) {
    console.error("AGENT_ISSUE_TOKEN_SHA256 is not configured");
    return respond({ error: "server_not_configured" }, 500);
  }

  const authorization = req.headers.get("authorization") || "";
  const match = /^Bearer[ \t]+(.+)$/i.exec(authorization.trim());
  const token = match ? match[1].trim() : "";
  if (!token) return unauthorized();

  const providedHash = await sha256(token);
  if (!safeEqual(providedHash, configuredHash)) return unauthorized();

  let db: ReturnType<typeof serviceClient>;
  try {
    db = serviceClient();
  } catch {
    return respond({ error: "server_error" }, 500);
  }

  let body: unknown;
  try {
    const raw = await req.text();
    if (raw.length > 4096) {
      await recordRejected(db, "invalid_request", null, null);
      return respond({ error: "invalid_request" }, 400);
    }
    body = JSON.parse(raw);
  } catch {
    await recordRejected(db, "invalid_request", null, null);
    return respond({ error: "invalid_request" }, 400);
  }

  if (!body || typeof body !== "object" || Array.isArray(body)) {
    await recordRejected(db, "invalid_request", null, null);
    return respond({ error: "invalid_request" }, 400);
  }

  const record = body as Record<string, unknown>;
  const keys = Object.keys(record);
  const orderNoRaw = record.order_no;
  const packageRaw = record.package;
  const allowedKeys = new Set(["order_no", "package"]);

  // Reject extra fields on purpose: e.g. amount, max_exports or subscription_days
  // must never look like they can influence this fixed-package endpoint.
  if (
    keys.length !== 2 ||
    !keys.every((key) => allowedKeys.has(key)) ||
    typeof orderNoRaw !== "string" ||
    typeof packageRaw !== "string"
  ) {
    await recordRejected(db, "invalid_request", orderNoRaw, packageRaw);
    return respond({ error: "invalid_request" }, 400);
  }

  const orderNo = orderNoRaw.trim();
  const packageName = packageRaw.trim();
  if (!ORDER_NO_RE.test(orderNo)) {
    await recordRejected(db, "invalid_order_no", orderNo, packageName);
    return respond({ error: "invalid_order_no" }, 400);
  }
  if (!PACKAGES.has(packageName)) {
    await recordRejected(db, "invalid_package", orderNo, packageName);
    return respond({ error: "invalid_package" }, 400);
  }

  let key = "";
  let result: IssueResult | null = null;
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      key = generateLicenseKey();
      const keyHash = await sha256(key);
      const { data, error } = await db.rpc("issue_agent_license", {
        p_order_no: orderNo,
        p_package: packageName,
        p_key: key,
        p_key_hash: keyHash,
        p_key_hint: key.slice(-4),
      });

      if (error) {
        // A key_hash collision is fantastically unlikely, but retrying with a
        // fresh code is safe because the database function is transactional.
        if (error.code === "23505" && attempt < 2) continue;
        console.error("agent issue database call failed", error.code || "unknown");
        return respond({ error: "server_error" }, 500);
      }

      result = (typeof data === "string" ? JSON.parse(data) : data) as IssueResult;
      break;
    }
  } catch {
    console.error("agent issue database call failed");
    return respond({ error: "server_error" }, 500);
  }

  if (!result) return respond({ error: "server_error" }, 500);

  switch (result.outcome) {
    case "issued":
    case "replayed": {
      if (typeof result.code !== "string" || typeof result.expires_at !== "string") {
        console.error("agent issue returned an incomplete result");
        return respond({ error: "server_error" }, 500);
      }
      const expiresAt = new Date(result.expires_at);
      if (Number.isNaN(expiresAt.getTime())) {
        console.error("agent issue returned an invalid expiry");
        return respond({ error: "server_error" }, 500);
      }
      // Success response intentionally has exactly these two fields.
      return respond({
        code: result.code,
        expires_at: expiresAt.toISOString(),
      }, 200);
    }
    case "order_conflict":
      return respond({ error: "order_conflict" }, 409);
    case "daily_limit_reached":
      return respond({ error: "daily_limit_reached" }, 429);
    case "invalid_request":
      return respond({ error: "invalid_request" }, 400);
    default:
      console.error("agent issue returned an unknown outcome");
      return respond({ error: "server_error" }, 500);
  }
});
