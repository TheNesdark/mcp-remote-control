/**
 * Cloudflare Access JWT validation for the MCP HTTP face.
 *
 * When the MCP hostname sits behind a Cloudflare Access application with
 * Managed OAuth enabled, MCP clients (e.g. Gemini as a Custom App) get a
 * `401` with OAuth discovery metadata, the user authorizes in the browser
 * against the configured identity provider, and subsequent requests carry
 * the resulting Access JWT as `Authorization: Bearer …` (Access also
 * forwards it as `Cf-Access-Jwt-Assertion`). This validator pins that JWT:
 * RS256 signature against the team's JWKS, exact issuer, exact audience
 * (the Access application's AUD tag), expiry, user subject and an explicit
 * email allowlist (so an Access policy misconfiguration cannot grant tool
 * access to an arbitrary identity).
 *
 * The defaults below are this deployment's Access application
 * (`mcp.hospitalmontelibano.me`, team `hospitalmontelibano…`). The AUD tag
 * is a public identifier embedded in every issued JWT, not a secret; these
 * values are overridable via `MRC_CF_ACCESS_TEAM_DOMAIN` /
 * `MRC_CF_ACCESS_AUD` / `MRC_CF_ACCESS_ALLOWED_EMAILS`, and setting the
 * first two to empty disables the check (e.g. local/LAN-only deployments
 * that never face the edge).
 */

export const DEFAULT_CF_ACCESS_TEAM_DOMAIN = "hospitalmontelibano.cloudflareaccess.com";
export const DEFAULT_CF_ACCESS_AUD = "4abea2b122ae3d086a59e6b7a48a32764c7ac2ace7f1aea04f4cd5a37dcaaaf0";
export const DEFAULT_CF_ACCESS_ALLOWED_EMAILS = [
  "thenezdark@gmail.com",
  "hospitallocalmontelibano@gmail.com",
] as const;

export interface CfAccessConfig {
  teamDomain: string;
  aud: string;
  /** Emails accepted as the Access JWT identity (case-insensitive). Empty rejects every JWT. */
  allowedEmails: readonly string[];
}

export interface AccessJwtValidator {
  validate(token: string): Promise<boolean>;
}

interface Jwk {
  kid?: string;
  kty?: string;
  n?: string;
  e?: string;
  alg?: string;
  use?: string;
}

export interface CfAccessValidatorDeps {
  /** Fetches the team JWKS document. Defaults to the Cloudflare certs endpoint. */
  fetchJwks?: (teamDomain: string) => Promise<{ keys: Jwk[] }>;
  now?: () => number;
}

const CLOCK_SKEW_SEC = 30;
const MAX_TOKEN_LENGTH = 8192;

function b64urlJson(part: string): Record<string, unknown> {
  const parsed = JSON.parse(Buffer.from(part, "base64url").toString("utf8")) as unknown;
  if (typeof parsed !== "object" || parsed === null) throw new Error("not an object");
  return parsed as Record<string, unknown>;
}

async function importRsaKey(jwk: Jwk): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "jwk",
    { kty: "RSA", n: jwk.n, e: jwk.e, alg: "RS256", use: "sig" },
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["verify"],
  );
}

export function createCfAccessValidator(
  config: CfAccessConfig,
  deps: CfAccessValidatorDeps = {},
): AccessJwtValidator {
  const fetchJwks =
    deps.fetchJwks ??
    (async (teamDomain: string) => {
      const res = await fetch(`https://${teamDomain}/cdn-cgi/access/certs`, {
        signal: AbortSignal.timeout(5_000),
      });
      if (!res.ok) throw new Error(`JWKS fetch failed: HTTP ${res.status}`);
      return (await res.json()) as { keys: Jwk[] };
    });
  const now = deps.now ?? Date.now;
  const issuer = `https://${config.teamDomain}`;
  const allowedEmails = new Set(
    config.allowedEmails.map((email) => email.trim().toLowerCase()).filter((email) => email !== ""),
  );
  const keyCache = new Map<string, CryptoKey>();

  async function loadKeys(force: boolean): Promise<void> {
    if (!force && keyCache.size > 0) return;
    const jwks = await fetchJwks(config.teamDomain);
    for (const jwk of jwks.keys ?? []) {
      if (!jwk.kid || jwk.kty !== "RSA" || !jwk.n || !jwk.e) continue;
      try {
        keyCache.set(jwk.kid, await importRsaKey(jwk));
      } catch {
        // Skip unusable keys; a token naming one simply fails validation.
      }
    }
  }

  async function keyFor(kid: string): Promise<CryptoKey | undefined> {
    await loadKeys(false);
    const cached = keyCache.get(kid);
    if (cached) return cached;
    // Unknown kid: keys rotate, so refresh once before giving up.
    await loadKeys(true);
    return keyCache.get(kid);
  }

  return {
    async validate(token: string): Promise<boolean> {
      try {
        if (!token || token.length > MAX_TOKEN_LENGTH) return false;
        const parts = token.split(".");
        if (parts.length !== 3) return false;
        const header = b64urlJson(parts[0]!);
        if (header.alg !== "RS256" || typeof header.kid !== "string") return false;

        const claims = b64urlJson(parts[1]!);
        if (claims.iss !== issuer) return false;
        const aud = claims.aud;
        const audOk = aud === config.aud || (Array.isArray(aud) && aud.includes(config.aud));
        if (!audOk) return false;
        const nowSec = Math.floor(now() / 1000);
        if (typeof claims.exp !== "number" || nowSec > claims.exp + CLOCK_SKEW_SEC) return false;
        if (typeof claims.nbf === "number" && nowSec + CLOCK_SKEW_SEC < claims.nbf) return false;
        if (typeof claims.sub !== "string" || claims.sub.trim() === "") return false;
        const email = typeof claims.email === "string" ? claims.email.trim().toLowerCase() : "";
        if (email === "" || !allowedEmails.has(email)) return false;

        const key = await keyFor(header.kid);
        if (!key) return false;
        const signature = new Uint8Array(Buffer.from(parts[2]!, "base64url"));
        const signingInput = new TextEncoder().encode(`${parts[0]}.${parts[1]}`);
        return await crypto.subtle.verify(
          { name: "RSASSA-PKCS1-v1_5" },
          key,
          signature,
          signingInput,
        );
      } catch {
        return false;
      }
    },
  };
}
