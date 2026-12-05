const HEALTH_PATHS = new Set(["/health", "/health/ping", "/health/version"]);

function jsonResponse(request, value, status = 200) {
  return new Response(request.method === "HEAD" ? null : JSON.stringify(value), {
    status,
    headers: {
      "Allow": "GET, HEAD",
      "Cache-Control": "no-store, max-age=0",
      "Content-Type": "application/json; charset=utf-8",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    if (!HEALTH_PATHS.has(pathname)) return env.ASSETS.fetch(request);

    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonResponse(request, { error: "Method not allowed" }, 405);
    }

    const service = env.APP_NAME;
    if (pathname === "/health/version") {
      return jsonResponse(request, { service, version: env.APP_VERSION });
    }
    return jsonResponse(request, { service, status: "ok" });
  },
};
