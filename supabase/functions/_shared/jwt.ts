// Supabase session JWT verification (HS256) using only Web Crypto, so the
// same code runs on Deno and under `node --test`.
//
// The function requires a valid session for BOTH anonymous and email users:
// GoTrue issues both the `authenticated` role with a real `sub`, so one
// check covers the guest UX. The `anon` role (no session) and the
// `service_role` are rejected — clients must hold a session.

export interface SessionClaims {
  uid: string;
  role: string;
  anonymous: boolean;
  expiresAt: number; // seconds
}

function base64UrlDecode(segment: string): Uint8Array {
  const padded = segment.replace(/-/g, "+").replace(/_/g, "/");
  const withPad = padded + "=".repeat((4 - (padded.length % 4)) % 4);
  const binary = atob(withPad);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function timingSafeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

/** Verify signature, algorithm, expiry and role. Returns null on any
 *  failure; the caller converts that to a normalized 401. */
export async function verifySessionJwt(
  token: string,
  secret: string,
  nowMs: number,
): Promise<SessionClaims | null> {
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const [headerB64, payloadB64, signatureB64] = parts;

  let header: { alg?: string; typ?: string };
  let payload: Record<string, unknown>;
  try {
    header = JSON.parse(new TextDecoder().decode(base64UrlDecode(headerB64)));
    payload = JSON.parse(new TextDecoder().decode(base64UrlDecode(payloadB64)));
  } catch {
    return null;
  }
  if (header.alg !== "HS256") return null;

  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign(
    "HMAC",
    key,
    new TextEncoder().encode(`${headerB64}.${payloadB64}`),
  );
  if (!timingSafeEqual(new Uint8Array(signature), base64UrlDecode(signatureB64))) {
    return null;
  }

  const exp = typeof payload.exp === "number" ? payload.exp : null;
  if (exp === null || exp * 1000 <= nowMs) return null;

  const role = typeof payload.role === "string" ? payload.role : "";
  if (role !== "authenticated") return null;
  const uid = typeof payload.sub === "string" ? payload.sub : "";
  if (uid.length === 0) return null;

  return {
    uid,
    role,
    anonymous: payload.is_anonymous === true,
    expiresAt: exp,
  };
}
