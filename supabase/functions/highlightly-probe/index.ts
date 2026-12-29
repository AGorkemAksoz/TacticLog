// Temporary evaluation spike: read-only probe relay for the Highlightly
// Football API (https://soccer.highlightly.net).
//
// Deploy name: `highlightly-probe` (POST with {path, params}).
// Purpose: let the integration evaluation call Highlightly with the real
// HIGHLIGHTLY_API_KEY while the key stays entirely server-side — it is
// never returned, echoed or logged. Nothing in the app uses this function;
// it can be undeployed once the evaluation is reviewed.
//
// Unlike the football proxy this has no cache, no rate limiter and no
// response reshaping: it answers exactly what Highlightly answers, so the
// spike measures the upstream (including plan/coverage behaviour) directly.

// deno-lint-ignore-file no-explicit-any
import { keySourceFromEnv, verifySessionJwt } from "../_shared/jwt.ts";

const PROVIDER_BASE = "https://soccer.highlightly.net";
const API_KEY = Deno.env.get("HIGHLIGHTLY_API_KEY") ?? "";
const jwtKeys = keySourceFromEnv(Deno.env);

// Only documented read-only endpoints, as exact patterns.
const ALLOWED_PATHS: RegExp[] = [
  /^\/leagues$/,
  /^\/leagues\/\d+$/,
  /^\/matches$/,
  /^\/matches\/\d+$/,
  /^\/lineups\/\d+$/,
  /^\/events\/\d+$/,
  /^\/statistics\/\d+$/,
  /^\/box-score\/\d+$/,
  /^\/standings$/,
  /^\/countries$/,
];

function json(obj: unknown, status = 200): Response {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "content-type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: {
        "access-control-allow-origin": req.headers.get("origin") ?? "*",
        "access-control-allow-methods": "POST, OPTIONS",
        "access-control-allow-headers": "authorization, apikey, content-type",
        "access-control-max-age": "86400",
      },
    });
  }
  if (!API_KEY) return json({ error: "HIGHLIGHTLY_API_KEY secret not set" }, 500);

  // Same session check as the football proxy (defense in depth; the
  // platform-level verify_jwt flag is off for this function).
  const auth = req.headers.get("authorization") ?? "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7) : "";
  if (!token) return json({ error: "missing session token" }, 401);
  const claims = await verifySessionJwt(token, jwtKeys, Date.now(), (m) => console.log(`[hl-probe] ${m}`));
  if (claims === null) return json({ error: "invalid session" }, 401);

  if (req.method !== "POST") return json({ error: "use POST" }, 400);
  let body: { path?: unknown; params?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "body must be JSON" }, 400);
  }
  const path = typeof body.path === "string" ? body.path : "";
  if (!ALLOWED_PATHS.some((re) => re.test(path))) {
    return json({ error: `path not allowed for probe: ${path}` }, 400);
  }
  const url = new URL(path, PROVIDER_BASE);
  if (body.params && typeof body.params === "object") {
    for (const [k, v] of Object.entries(body.params as Record<string, unknown>)) {
      if (!/^[A-Za-z0-9_]+$/.test(k)) return json({ error: `bad param name ${k}` }, 400);
      if (v === undefined || v === null) continue;
      url.searchParams.set(k, String(v));
    }
  }

  const started = Date.now();
  let upstream: Response;
  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 10_000);
    upstream = await fetch(url.toString(), {
      headers: { "x-rapidapi-key": API_KEY },
      signal: controller.signal,
    });
    clearTimeout(timer);
  } catch (err) {
    console.log(`[hl-probe] ${path} ${[...url.searchParams].map(([k, v]) => `${k}=${v}`).join(" ")} -> fetch failed: ${String(err)}`);
    return json({ error: "upstream fetch failed", detail: String(err) }, 502);
  }
  // Quota-ish headers only; nothing credential-shaped passes through.
  const echoedHeaders: Record<string, string> = {};
  for (const [k, v] of upstream.headers) {
    if (/rate|limit|plan|tier|quota|remaining/i.test(k)) echoedHeaders[k] = v;
  }
  const text = await upstream.text();
  console.log(
    `[hl-probe] ${path} ${[...url.searchParams].map(([k, v]) => `${k}=${v}`).join(" ")} -> ${upstream.status} ${text.length}B ${Date.now() - started}ms`,
  );
  let parsed: unknown = text;
  try {
    parsed = JSON.parse(text);
  } catch { /* keep raw text */ }
  return json({
    upstreamStatus: upstream.status,
    headers: echoedHeaders,
    body: parsed,
  });
});
