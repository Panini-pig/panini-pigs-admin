// Cloudflare Worker for the admin static site.
//
// Muse's security card performs a GET / connectivity check on the host before
// it sends a credential to the target endpoint. The Supabase project domain
// returns 404 on /, so the connector uses https://admin.panini-pigs.cn, whose
// root is the existing admin page (200). This worker adds the same-host API path
// and proxies it to the already-authenticated Supabase Edge Function.
const UPSTREAM_URL =
  "https://zarulafajzgvxjxebwyt.supabase.co/functions/v1/agent-issue-license";

function jsonResponse(body, status) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

async function handleAgentIssue(request) {
  if (request.method !== "POST") {
    const response = jsonResponse({ error: "method_not_allowed" }, 405);
    response.headers.set("Allow", "POST");
    return response;
  }

  let upstream;
  try {
    const headers = new Headers();
    headers.set("Content-Type", "application/json");
    const authorization = request.headers.get("authorization");
    if (authorization) headers.set("Authorization", authorization);

    upstream = await fetch(UPSTREAM_URL, {
      method: "POST",
      headers,
      body: await request.arrayBuffer(),
      redirect: "manual",
    });
  } catch {
    return jsonResponse({ error: "server_error" }, 502);
  }

  const response = new Response(await upstream.text(), {
    status: upstream.status,
    headers: {
      "Content-Type":
        upstream.headers.get("content-type") ||
        "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
  if (upstream.status === 401) {
    response.headers.set("WWW-Authenticate", "Bearer");
  }
  if (upstream.status === 405) {
    response.headers.set("Allow", "POST");
  }
  return response;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/api/agent-issue-license") {
      return handleAgentIssue(request);
    }
    if (url.pathname.startsWith("/api/")) {
      return jsonResponse({ error: "not_found" }, 404);
    }
    return env.ASSETS.fetch(request);
  },
};
