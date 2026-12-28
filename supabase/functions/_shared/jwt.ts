// Supabase session JWT verification using only Web Crypto, so the same code
// runs on Deno and under `node --test`.
//
// Signing-key compatibility (current Supabase platform):
// - Asymmetric signing keys (default): user JWTs are signed ES256 and the
//   platform exposes the matching public keys to Edge Functions as the
//   `SUPABASE_JWKS` environment variable (a JWKS, keyed by `kid`).
// - Legacy JWT secret: older projects still sign user JWTs HS256 with the
//   project's shared secret (`SUPABASE_JWT_SECRET`). Supported when
//   configured, but it is optional — the function never hard-depends on it.
// Tokens signed with any other algorithm (including "none") are rejected.
//
// The function requires a valid session for BOTH anonymous and email users:
// GoTrue issues both the `authenticated` role with a real `sub`, so one
// check covers the guest UX. The `anon` role (no session) and the
// `service_role` are rejected — clients must hold a session. Platform-level
// verification (verify_jwt = true) stays enabled; this is defense in depth.

/** JWK as published in `SUPABASE_JWKS` (EC public keys) or an oct key. */
export interface JsonWebKeyLike {
  kty: string; // "EC" | "oct"
  kid?: string;
  crv?: string; // "P-256"
  x?: string;
  y?: string;
  k?: string; // base64url secret (oct)
  alg?: string;
  use?: string;
}

export interface JwtKeySource {
  /** Public (or oct) keys from the platform JWKS. */
  jwks: JsonWebKeyLike[];
  /** Legacy HS256 project secret; optional. */
  legacySecret?: string;
}

export interface SessionClaims {
  uid: string;
  role: string;
  anonymous: boolean;
  expiresAt: number; // seconds
}

/** Parse the `SUPABASE_JWKS` env value: a bare JSON array of JWKs or a
 *  JWKS object `{ "keys": [...] }`. Malformed input yields no keys (the
 *  caller still gets a clean 401/500, never a crash at boot). */
export function parseJwks(raw: string | undefined | null): JsonWebKeyLike[] {
  if (!raw || raw.trim().length === 0) return [];
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return [];
  }
  const list = Array.isArray(parsed)
    ? parsed
    : typeof parsed === "object" && parsed !== null && Array.isArray((parsed as { keys?: unknown }).keys)
      ? (parsed as { keys: unknown[] }).keys
      : [];
  return list.filter(
    (k): k is JsonWebKeyLike =>
      typeof k === "object" && k !== null && typeof (k as JsonWebKeyLike).kty === "string",
  );
}

/** Builds the verification key set from the platform-provisioned
 *  environment: `SUPABASE_JWKS` (asymmetric signing keys) plus the optional
 *  legacy `SUPABASE_JWT_SECRET`. Neither is individually required — exactly
 *  one of them is always present on a real project. */
export function keySourceFromEnv(env: {
  get(name: string): string | undefined;
}): JwtKeySource {
  return {
    jwks: parseJwks(env.get("SUPABASE_JWKS")),
    legacySecret: env.get("SUPABASE_JWT_SECRET") || undefined,
  };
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

/** EC P-256 public JWK → Web Crypto key, stripped of fields Web Crypto
 *  would reject (use/alg/kid are metadata, not key material). */
async function importEcPublicKey(jwk: JsonWebKeyLike): Promise<CryptoKey | null> {
  if (jwk.crv !== "P-256" || typeof jwk.x !== "string" || typeof jwk.y !== "string") return null;
  try {
    return await crypto.subtle.importKey(
      "jwk",
      { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y, ext: false },
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["verify"],
    );
  } catch {
    return null;
  }
}

async function importHmacKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["verify"],
  );
}

/** Keys to try for a token's declared algorithm + kid. */
type Candidate =
  | { kind: "jwk"; jwk: JsonWebKeyLike }
  | { kind: "legacy-secret"; secret: string };

function candidateKeys(header: { alg?: string; kid?: string }, keys: JwtKeySource): Candidate[] {
  if (header.alg === "ES256") {
    let pool = keys.jwks.filter((k) => k.kty === "EC");
    if (header.kid) pool = pool.filter((k) => k.kid === header.kid);
    return pool.map((jwk) => ({ kind: "jwk", jwk }));
  }
  if (header.alg === "HS256") {
    let pool = keys.jwks.filter((k) => k.kty === "oct" && typeof k.k === "string");
    if (header.kid) pool = pool.filter((k) => k.kid === header.kid);
    const candidates: Candidate[] = pool.map((jwk) => ({ kind: "jwk", jwk }));
    // The legacy secret carries no kid: only kid-less tokens may use it.
    if (keys.legacySecret && keys.legacySecret.length > 0 && !header.kid) {
      candidates.push({ kind: "legacy-secret", secret: keys.legacySecret });
    }
    return candidates;
  }
  return [];
}

/** Verify signature, algorithm, expiry and role. Returns null on any
 *  failure; the caller converts that to a normalized 401. */
export async function verifySessionJwt(
  token: string,
  keys: JwtKeySource,
  nowMs: number,
  log: (message: string) => void = () => {},
): Promise<SessionClaims | null> {
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const [headerB64, payloadB64, signatureB64] = parts;

  let header: { alg?: string; typ?: string; kid?: string };
  let payload: Record<string, unknown>;
  try {
    header = JSON.parse(new TextDecoder().decode(base64UrlDecode(headerB64)));
    payload = JSON.parse(new TextDecoder().decode(base64UrlDecode(payloadB64)));
  } catch {
    return null;
  }
  if (header.alg !== "ES256" && header.alg !== "HS256") {
    log(`rejected token alg=${String(header.alg)}`);
    return null;
  }

  const candidates = candidateKeys(header, keys);
  if (candidates.length === 0) {
    log(
      `no configured ${header.alg} key for ${header.kid ? `kid=${header.kid}` : "token"}; ` +
        `set SUPABASE_JWKS${header.alg === "HS256" ? " or SUPABASE_JWT_SECRET" : ""}`,
    );
    return null;
  }

  const signed = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
  let signature: Uint8Array;
  try {
    signature = base64UrlDecode(signatureB64);
  } catch {
    return null;
  }

  let verified = false;
  for (const candidate of candidates) {
    if (candidate.kind === "jwk" && header.alg === "ES256") {
      const webKey = await importEcPublicKey(candidate.jwk);
      if (webKey === null) continue;
      verified = await crypto.subtle
        .verify({ name: "ECDSA", hash: "SHA-256" }, webKey, signature, signed)
        .catch(() => false);
    } else if (candidate.kind === "jwk" && header.alg === "HS256") {
      const secret = new TextDecoder().decode(base64UrlDecode(candidate.jwk.k as string));
      const webKey = await importHmacKey(secret);
      verified = await crypto.subtle.verify("HMAC", webKey, signature, signed).catch(() => false);
    } else if (candidate.kind === "legacy-secret") {
      const webKey = await importHmacKey(candidate.secret);
      verified = await crypto.subtle.verify("HMAC", webKey, signature, signed).catch(() => false);
    }
    if (verified) break;
  }
  if (!verified) return null;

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
