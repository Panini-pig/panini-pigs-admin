// Public, root-200 API host for the Muse connector.
// Muse's security card runs a GET / connectivity check on the registered host
// before it sends a credential to the real endpoint. This Pages Function adds a
// same-host path for the already-secured Supabase issuance function without
// exposing any Supabase project URL or making the admin login page the API.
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

export async function onRequest(context) {
  const { request } = context;
  if (request.method !== "POST") {
    const response = jsonResponse({ error: "method_not_allowed" }, 405);
    response.headers.set("Allow", "POST");
    return response;
  }

  let body;
  try {
    body = await request.arrayBuffer();
  } catch {
    return jsonResponse({ error: "invalid_request" }, 400);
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
      body,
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
