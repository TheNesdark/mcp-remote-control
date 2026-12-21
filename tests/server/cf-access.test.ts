import { expect, test } from "bun:test";
import {
  createCfAccessValidator,
  DEFAULT_CF_ACCESS_ALLOWED_EMAILS,
  DEFAULT_CF_ACCESS_AUD,
  DEFAULT_CF_ACCESS_TEAM_DOMAIN,
} from "../../server/src/cf-access.ts";
import { loadConfig } from "../../server/src/config.ts";

/**
 * Cloudflare Access JWT validation (Managed OAuth). Keys and tokens are
 * minted locally — the validator only ever sees the injected JWKS, never
 * the network — so these tests pin the checks that keep a stolen bearer
 * or a token minted for another Access app from being accepted.
 */

const TEAM = "team.example.com";
const AUD = "app-aud";
const NOW_MS = 1_700_000_000_000;
const NOW_SEC = Math.floor(NOW_MS / 1000);

async function makeKeypair(kid = "test-kid") {
  const pair = await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"],
  );
  const jwk = await crypto.subtle.exportKey("jwk", pair.publicKey);
  return { kid, privateKey: pair.privateKey, jwk: { kid, kty: "RSA", n: jwk.n, e: jwk.e, alg: "RS256", use: "sig" } };
}

type Keypair = Awaited<ReturnType<typeof makeKeypair>>;

function b64url(value: unknown): string {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

async function signJwt(
  kp: Keypair,
  claims: Record<string, unknown>,
  headerOverrides: Record<string, unknown> = {},
): Promise<string> {
  const header = b64url({ alg: "RS256", typ: "JWT", kid: kp.kid, ...headerOverrides });
  const payload = b64url(claims);
  const signature = await crypto.subtle.sign(
    { name: "RSASSA-PKCS1-v1_5" },
    kp.privateKey,
    new TextEncoder().encode(`${header}.${payload}`),
  );
  return `${header}.${payload}.${Buffer.from(new Uint8Array(signature)).toString("base64url")}`;
}

function baseClaims(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    iss: `https://${TEAM}`,
    aud: AUD,
    exp: NOW_SEC + 3600,
    iat: NOW_SEC,
    sub: "user-123",
    email: "user@example.com",
    ...overrides,
  };
}

function validatorFor(kp: Keypair) {
  return createCfAccessValidator(
    { teamDomain: TEAM, aud: AUD, allowedEmails: ["user@example.com"] },
    { fetchJwks: async () => ({ keys: [kp.jwk] }), now: () => NOW_MS },
  );
}

test("a well-formed Access JWT validates", async () => {
  const kp = await makeKeypair();
  const token = await signJwt(kp, baseClaims());
  expect(await validatorFor(kp).validate(token)).toBe(true);
});

test("aud arrays containing the app AUD validate", async () => {
  const kp = await makeKeypair();
  const token = await signJwt(kp, baseClaims({ aud: ["other-app", AUD] }));
  expect(await validatorFor(kp).validate(token)).toBe(true);
});

test("expired, wrong-aud, wrong-issuer and tampered tokens are rejected", async () => {
  const kp = await makeKeypair();
  const validate = validatorFor(kp).validate.bind(validatorFor(kp));

  expect(await validate(await signJwt(kp, baseClaims({ exp: NOW_SEC - 3600 })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ aud: "another-app" })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ iss: "https://evil.example.com" })))).toBe(false);

  // Valid claims, but signed with a different key than the JWKS advertises.
  const other = await makeKeypair();
  const forged = await signJwt(other, baseClaims());
  expect(await validate(forged)).toBe(false);
});

test("emails outside the allowlist and missing identity claims are rejected", async () => {
  const kp = await makeKeypair();
  const validate = validatorFor(kp).validate.bind(validatorFor(kp));

  expect(await validate(await signJwt(kp, baseClaims({ email: "other@example.com" })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ email: undefined })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ sub: undefined })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ sub: "   " })))).toBe(false);
  expect(await validate(await signJwt(kp, baseClaims({ email: "USER@EXAMPLE.COM" })))).toBe(true);
});

test("unknown kid, wrong alg and garbage are rejected", async () => {
  const kp = await makeKeypair();
  const token = await signJwt(kp, baseClaims(), { kid: "rotated-away" });
  expect(await validatorFor(kp).validate(token)).toBe(false);

  const hsToken = await signJwt(kp, baseClaims(), { alg: "HS256" });
  expect(await validatorFor(kp).validate(hsToken)).toBe(false);

  const validate = validatorFor(kp).validate.bind(validatorFor(kp));
  expect(await validate("not-a-jwt")).toBe(false);
  expect(await validate("")).toBe(false);
  expect(await validate("a.b.c")).toBe(false);
});

test("validateDetailed explains rejections with safe claims and no token", async () => {
  const kp = await makeKeypair();
  const validateDetailed = validatorFor(kp).validateDetailed.bind(validatorFor(kp));

  expect((await validateDetailed(await signJwt(kp, baseClaims({ aud: "other-app" })))).reason).toBe("audience");
  expect((await validateDetailed(await signJwt(kp, baseClaims({ iss: "https://evil.example.com" })))).reason).toBe("issuer");
  expect((await validateDetailed(await signJwt(kp, baseClaims({ exp: NOW_SEC - 3600 })))).reason).toBe("expired");
  expect((await validateDetailed(await signJwt(kp, baseClaims({ nbf: NOW_SEC + 3600 })))).reason).toBe("not_yet_valid");
  expect((await validateDetailed(await signJwt(kp, baseClaims({ sub: " " })))).reason).toBe("subject");
  expect((await validateDetailed(await signJwt(kp, baseClaims({ email: undefined })))).reason).toBe("email");

  const forged = await validateDetailed(await signJwt(await makeKeypair(), baseClaims()));
  expect(forged.reason).toBe("signature");
  expect(forged.claims?.kid).toBe(kp.kid);

  const good = await validateDetailed(await signJwt(kp, baseClaims()));
  expect(good.ok).toBe(true);
  expect(good.claims).toMatchObject({ aud: [AUD], email: "user@example.com", iss: `https://${TEAM}`, kid: kp.kid, sub: "user-123" });
  expect(JSON.stringify(good)).not.toContain("token");
  expect(JSON.stringify(good)).not.toContain("signature");
});

test("config defaults pin this deployment's Access app; env can override or disable", () => {
  const defaults = loadConfig({});
  expect(defaults.cfAccessTeamDomain).toBe(DEFAULT_CF_ACCESS_TEAM_DOMAIN);
  expect(defaults.cfAccessAud).toBe(DEFAULT_CF_ACCESS_AUD);
  expect(defaults.cfAccessAllowedEmails).toEqual([...DEFAULT_CF_ACCESS_ALLOWED_EMAILS]);

  const overridden = loadConfig({
    MRC_CF_ACCESS_TEAM_DOMAIN: "other.cloudflareaccess.com",
    MRC_CF_ACCESS_AUD: "other-aud",
    MRC_CF_ACCESS_ALLOWED_EMAILS: " One@Example.com , two@example.com, one@example.com ",
  });
  expect(overridden.cfAccessTeamDomain).toBe("other.cloudflareaccess.com");
  expect(overridden.cfAccessAud).toBe("other-aud");
  expect(overridden.cfAccessAllowedEmails).toEqual(["one@example.com", "two@example.com"]);

  const none = loadConfig({ MRC_CF_ACCESS_ALLOWED_EMAILS: "" });
  expect(none.cfAccessAllowedEmails).toEqual([]);

  const disabled = loadConfig({ MRC_CF_ACCESS_TEAM_DOMAIN: "", MRC_CF_ACCESS_AUD: "  " });
  expect(disabled.cfAccessTeamDomain).toBe("");
  expect(disabled.cfAccessAud).toBe("");
});
