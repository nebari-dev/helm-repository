// Single sign-on proxy for Umami. Runs as a sidecar in the Umami pod, on the
// Node.js of the Umami image, with no dependencies.
//
// The gateway signs people in with Keycloak and forwards their access token as
// `Authorization: Bearer`. Umami reads the same header for its own token, so
// the gateway's token always replaces the dashboard's. This proxy verifies the
// Keycloak token, finds or creates the person's Umami account, and puts that
// account's Umami token in the header. The browser never holds a Umami token.
//
// It uses only Umami's public HTTP API, as `admin`. It never reads APP_SECRET.
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const CLOCK_SKEW_S = 30;
const JWKS_MAX_AGE_MS = 60 * 60 * 1000;
const JWKS_MIN_INTERVAL_MS = 10 * 1000;
const SESSION_TTL_MS = 5 * 60 * 1000;
const MAX_SESSIONS = 10000;
const CALL_TIMEOUT_MS = 10 * 1000;

const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'proxy-connection', 'te', 'trailer', 'transfer-encoding', 'upgrade',
]);

/** An error whose message may be shown to the person. */
export class Refusal extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

const unauthorized = why => new Refusal(401, 'unauthorized', why);

// ---------------------------------------------------------------- Keycloak

/** Realm signing keys, refetched when a token names one we do not have. */
export function createKeySet({ url, fetch = globalThis.fetch, now = Date.now }) {
  let keys = new Map();
  let fetchedAt = -Infinity;
  let triedAt = -Infinity;
  let pending;

  async function refresh() {
    triedAt = now();
    const res = await fetch(url(), { signal: AbortSignal.timeout(CALL_TIMEOUT_MS) });
    if (!res.ok) throw new Error(`signing keys: HTTP ${res.status}`);
    const next = new Map();
    for (const jwk of (await res.json()).keys ?? []) {
      if (jwk.kty !== 'RSA' || !jwk.kid || (jwk.use && jwk.use !== 'sig')) continue;
      next.set(jwk.kid, crypto.createPublicKey({ key: jwk, format: 'jwk' }));
    }
    keys = next;
    fetchedAt = now();
  }

  return async kid => {
    const stale = now() - fetchedAt > JWKS_MAX_AGE_MS;
    if ((stale || !keys.has(kid)) && (pending || now() - triedAt > JWKS_MIN_INTERVAL_MS)) {
      pending ??= refresh().finally(() => { pending = undefined; });
      try {
        await pending;
      } catch (e) {
        // A known key stays good while Keycloak is briefly unreachable.
        if (!keys.has(kid)) throw e;
      }
    }
    return keys.get(kid);
  };
}

const decodePart = part => JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));

/** Returns the claims of a valid access token of this app, or throws a Refusal. */
export async function verifyToken(token, { getKey, issuer, clientId, now = Date.now }) {
  const parts = token.split('.');
  if (parts.length !== 3) throw unauthorized('The access token is malformed.');
  let header;
  let claims;
  try {
    header = decodePart(parts[0]);
    claims = decodePart(parts[1]);
  } catch {
    throw unauthorized('The access token is malformed.');
  }
  // The algorithm is fixed here, never taken from the token.
  if (header?.alg !== 'RS256' || typeof header.kid !== 'string') {
    throw unauthorized('The access token is not signed with RS256.');
  }
  const key = await getKey(header.kid);
  const signed = Buffer.from(`${parts[0]}.${parts[1]}`);
  if (!key || !crypto.verify('RSA-SHA256', signed, key, Buffer.from(parts[2], 'base64url'))) {
    throw unauthorized('The access token signature is not valid.');
  }
  const t = now() / 1000;
  if (typeof claims.exp !== 'number' || claims.exp + CLOCK_SKEW_S < t) {
    throw unauthorized('The access token has expired.');
  }
  if (claims.nbf !== undefined && !(claims.nbf - CLOCK_SKEW_S <= t)) {
    throw unauthorized('The access token is not valid yet.');
  }
  // `azp` ties the token to this app: another app in the realm has the same
  // issuer and keys. `typ` keeps ID and refresh tokens out.
  if (!issuer || claims.iss !== issuer) throw unauthorized('The access token has another issuer.');
  if (!clientId || claims.azp !== clientId) throw unauthorized('The access token is for another app.');
  if (claims.typ !== 'Bearer') throw unauthorized('This is not an access token.');
  if (typeof claims.sub !== 'string' || !claims.sub) throw unauthorized('The access token has no subject.');
  return claims;
}

// ------------------------------------------------------------------- Umami

const groupPath = g => `/${String(g).trim().replace(/^\/+/, '')}`;

/** The Umami role of a person, or null if they get none. */
export function roleFor(claims, { adminGroups, defaultRole }) {
  const mine = new Set((Array.isArray(claims.groups) ? claims.groups : []).map(groupPath));
  if (adminGroups.some(g => mine.has(groupPath(g)))) return 'admin';
  return defaultRole === 'none' ? null : defaultRole;
}

/**
 * The account id of a person. It comes from the Keycloak subject, never the
 * username: a username can change hands, and may match a local Umami account.
 */
export function accountId({ iss, sub }) {
  const h = crypto.createHash('sha256').update(JSON.stringify([iss, sub])).digest('hex');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-5${h.slice(13, 16)}-8${h.slice(17, 20)}-${h.slice(20, 32)}`;
}

export function createAccounts({ upstream, adminPassword, teamId = () => '', policy, fetch = globalThis.fetch, now = Date.now, log = console.log }) {
  const sessions = new Map();
  const pending = new Map();
  let adminToken;

  async function call(method, route, { token, body } = {}) {
    const res = await fetch(`${upstream}/api${route}`, {
      method,
      headers: { 'content-type': 'application/json', ...(token && { authorization: `Bearer ${token}` }) },
      body: body && JSON.stringify(body),
      signal: AbortSignal.timeout(CALL_TIMEOUT_MS),
    });
    return { status: res.status, ok: res.ok, data: await res.json().catch(() => null) };
  }

  async function login(username, password) {
    const { ok, data } = await call('POST', '/auth/login', { body: { username, password } });
    if (ok && data?.requiresTwoFactor) {
      throw new Refusal(403, 'two-factor', `Two-factor sign-in is on for the Umami account "${username}". Single sign-on cannot use it.`);
    }
    return ok ? data?.token : undefined;
  }

  async function asAdmin(method, route, body) {
    for (let attempt = 0; ; attempt++) {
      if (!adminToken) {
        adminToken = await login('admin', adminPassword());
        if (!adminToken) throw new Error('Umami refused the stored admin password');
      }
      const res = await call(method, route, { token: adminToken, body });
      if (res.status !== 401 || attempt) return res;
      adminToken = undefined;
    }
  }

  // Nobody types this password. Deriving it lets every replica, and every
  // restart, sign in to the account without storing or resetting anything.
  const passwordOf = id => crypto.createHmac('sha256', adminPassword()).update(`sso:${id}`).digest('base64url');

  async function getAccount(id) {
    const { ok, status, data } = await asAdmin('GET', `/users/${id}`);
    if (!ok) throw new Error(`Umami could not look up an account: HTTP ${status}`);
    return data?.id === id ? data : undefined;
  }

  async function createAccount(id, claims, role) {
    const name = String(claims.preferred_username || claims.email || claims.sub).toLowerCase().slice(0, 200);
    const suffixed = `${name}-${id.slice(0, 8)}`;
    // A taken name belongs to somebody else's account, so never adopt it.
    for (const username of name === 'admin' ? [suffixed] : [name, suffixed]) {
      const { ok } = await asAdmin('POST', '/users', { id, username, password: passwordOf(id), role });
      const account = await getAccount(id); // also covers another replica creating it first
      if (account) {
        if (ok) log(`created account ${id} with role ${role}`);
        return account;
      }
    }
    throw new Refusal(403, 'no-account', 'Umami would not create an account for you.');
  }

  // Umami lists only the websites a person owns, or those of a team they are
  // in, even for admins. The bootstrap Job keeps the chart's websites in one
  // team. Returns its id, or '' when the person is not in it: a missing team
  // must not keep anybody out.
  async function joinTeam(id, role) {
    const team = teamId();
    if (!team) return '';
    try {
      const found = await asAdmin('GET', `/teams/${team}`);
      if (!found.ok || found.data?.id !== team) throw new Error('the shared team does not exist');
      const wanted = role === 'admin' ? 'team-manager' : 'team-view-only';
      const member = await asAdmin('GET', `/teams/${team}/users/${id}`);
      if (!member.ok) throw new Error(`HTTP ${member.status} looking up a team member`);
      if (member.data?.role === wanted) return team;
      const { ok, status } = member.data
        ? await asAdmin('POST', `/teams/${team}/users/${id}`, { role: wanted })
        : await asAdmin('POST', `/teams/${team}/users`, { userId: id, role: wanted });
      if (!ok) throw new Error(`HTTP ${status} setting a team member`);
      return team;
    } catch (e) {
      log(`could not add ${id} to the shared team: ${e.message}`);
      return '';
    }
  }

  async function signIn(id, claims, role) {
    const account = (await getAccount(id)) ?? (await createAccount(id, claims, role));
    if (account.role !== role) {
      const { ok, status } = await asAdmin('POST', `/users/${id}`, { role });
      if (!ok) throw new Error(`Umami could not set a role: HTTP ${status}`);
      log(`changed account ${id} from ${account.role} to ${role}`);
    }
    let token = await login(account.username, passwordOf(id));
    if (!token) {
      // The admin password, which the account's derives from, was changed.
      const { ok, status } = await asAdmin('POST', `/users/${id}`, { password: passwordOf(id) });
      if (!ok) throw new Error(`Umami could not reset an account: HTTP ${status}`);
      token = await login(account.username, passwordOf(id));
    }
    if (!token) throw new Error('Umami refused a sign-in');
    const session = { token, role, team: await joinTeam(id, role), expires: now() + SESSION_TTL_MS };
    if (sessions.size >= MAX_SESSIONS) sessions.delete(sessions.keys().next().value);
    sessions.set(id, session);
    return session;
  }

  return {
    /** The person's `token`, and the `team` to show them first, if any. */
    async sessionFor(claims) {
      const role = roleFor(claims, policy);
      if (!role) throw new Refusal(403, 'no-role', 'Your account has no access to analytics. Ask an admin to add you to a group that does.');
      const id = accountId(claims);
      const session = sessions.get(id);
      if (session && session.role === role && session.expires > now()) return session;
      const key = `${id} ${role}`;
      if (!pending.has(key)) {
        pending.set(key, signIn(id, claims, role).finally(() => pending.delete(key)));
      }
      return pending.get(key);
    },
    forget(claims) {
      sessions.delete(accountId(claims));
    },
  };
}

// ------------------------------------------------------------------- Proxy

export function isPublic(pathname, routes) {
  return routes.some(({ pathPrefix, pathType = 'Exact' }) => {
    if (pathType === 'Exact') return pathname === pathPrefix;
    const base = pathPrefix.replace(/\/+$/, '');
    return pathname === base || pathname.startsWith(`${base}/`);
  });
}

/**
 * Whether the browser sent this from the dashboard itself. Sign-in rides on
 * the gateway's cookie, which a browser also attaches to requests that other
 * sites make, and SameSite does not stop another app on a sibling host.
 */
export function isSameOrigin({ method, headers }) {
  const reads = method === 'GET' || method === 'HEAD';
  const site = headers['sec-fetch-site'];
  if (site) return site === 'same-origin' || (site === 'none' && reads);
  if (headers.origin) {
    try {
      return new URL(headers.origin).host === headers.host;
    } catch {
      return false;
    }
  }
  return reads;
}

/**
 * Umami's home lists only the websites a person owns. This makes that list
 * include those of the shared team, which Umami offers to a team's managers;
 * view-only people, who cannot own any, get the team's list instead.
 */
export function listUrl(url, id, { role, team }) {
  const { pathname, searchParams } = new URL(url, 'http://umami');
  if (!team || pathname !== `/api/users/${id}/websites`) return url;
  if (role === 'view-only') return `/api/teams/${team}/websites?${searchParams}`;
  if (role !== 'admin') return url;
  searchParams.set('includeTeams', 'true');
  return `${pathname}?${searchParams}`;
}

function forwardHeaders(headers, drop = []) {
  const skip = new Set([...HOP_BY_HOP, ...drop]);
  for (const name of String(headers.connection ?? '').split(',')) skip.add(name.trim().toLowerCase());
  return Object.fromEntries(Object.entries(headers).filter(([name]) => !skip.has(name)));
}

const escapeHtml = s => s.replace(/[&<>"]/g, c => `&#${c.charCodeAt(0)};`);

function refuse(req, res, error, log) {
  const known = error instanceof Refusal;
  if (!known) log(`error: ${error.message}`);
  const status = known ? error.status : 502;
  const message = known ? error.message : 'Single sign-on is not working right now. Try again in a minute.';
  if (res.headersSent) return res.destroy();
  const api = req.url.startsWith('/api/');
  res.writeHead(status, {
    'content-type': api ? 'application/json' : 'text/html; charset=utf-8',
    'cache-control': 'no-store',
    'content-security-policy': "default-src 'none'; frame-ancestors 'none'",
  });
  res.end(api
    ? JSON.stringify({ error: { message, code: known ? error.code : 'sso-error', status } })
    : `<!doctype html><html lang="en"><title>Analytics</title><h1>Analytics</h1><p>${escapeHtml(message)}</p></html>`);
}

export function createProxy({ upstream, publicRoutes, verify, accounts, log = console.log }) {
  const target = new URL(upstream);
  const agent = new http.Agent({ keepAlive: true });

  function forward(req, res, headers, { url = req.url, onStatus } = {}) {
    // Keep the body's framing: without this Node sends a GET body unframed.
    if (req.headers['transfer-encoding']) headers['transfer-encoding'] = 'chunked';
    const out = http.request(
      { host: target.hostname, port: target.port, method: req.method, path: url, headers, agent },
      upstreamRes => {
        onStatus?.(upstreamRes.statusCode);
        res.writeHead(upstreamRes.statusCode, forwardHeaders(upstreamRes.headers));
        upstreamRes.on('error', () => res.destroy());
        upstreamRes.pipe(res);
      },
    );
    out.on('error', e => refuse(req, res, new Error(`Umami: ${e.message}`), log));
    res.on('close', () => out.destroy());
    req.pipe(out);
  }

  async function handle(req, res) {
    const pathname = req.url.split('?', 1)[0];

    // No identity is added on these, so they get exactly what the gateway's
    // public route gave them before. /mcp and API keys keep their header.
    if (pathname === '/api/heartbeat' || isPublic(pathname, publicRoutes)) {
      return forward(req, res, forwardHeaders(req.headers));
    }

    const bearer = /^Bearer (\S+)$/i.exec(req.headers.authorization ?? '')?.[1];
    if (!bearer) throw unauthorized('Sign in to see analytics.');
    const claims = await verify(bearer);

    if (pathname === '/login' || pathname.startsWith('/login/')) {
      // Umami sends people here when it has no user. Signing in again shows
      // the reason if it fails, and otherwise there is nothing to do here.
      await accounts.sessionFor(claims);
      res.writeHead(302, { location: '/', 'cache-control': 'no-store' });
      return res.end();
    }

    // Umami opens on the person's own websites, which are usually none. Only a
    // page load is redirected: Umami goes to / by itself when a team fails to
    // load, and must be able to leave it.
    if (pathname === '/' && req.headers['sec-fetch-dest'] === 'document') {
      const { team } = await accounts.sessionFor(claims);
      if (team) {
        res.writeHead(302, { location: `/teams/${team}/websites`, 'cache-control': 'no-store' });
        return res.end();
      }
    }

    const headers = forwardHeaders(req.headers, ['authorization']);
    if (!pathname.startsWith('/api/')) return forward(req, res, headers);

    if (!isSameOrigin(req)) throw new Refusal(403, 'cross-origin', 'This request came from another site.');
    const session = await accounts.sessionFor(claims);
    headers.authorization = `Bearer ${session.token}`;
    forward(req, res, headers, {
      url: req.method === 'GET' ? listUrl(req.url, accountId(claims), session) : req.url,
      onStatus: status => {
        if (status === 401) accounts.forget(claims);
      },
    });
  }

  return http.createServer((req, res) => {
    handle(req, res).catch(e => refuse(req, res, e, log));
  });
}

// -------------------------------------------------------------------- Main

function main(env) {
  const readSecret = (dir, key) => {
    try {
      return fs.readFileSync(path.join(dir, key), 'utf8').trim();
    } catch {
      return '';
    }
  };
  // Read on use: both Secrets can appear after the pod starts.
  const issuer = () => env.SSO_ISSUER || readSecret(env.OIDC_DIR, 'issuer-url');
  const clientId = () => readSecret(env.OIDC_DIR, 'client-id');
  const adminPassword = () => {
    const password = readSecret(env.ADMIN_DIR, 'admin-password');
    if (!password) throw new Error('admin-password is not in the Secret yet');
    return password;
  };
  const getKey = createKeySet({
    url: () => env.SSO_JWKS_URL || `${issuer().replace(/\/+$/, '')}/protocol/openid-connect/certs`,
  });
  const server = createProxy({
    upstream: env.UPSTREAM,
    publicRoutes: JSON.parse(env.PUBLIC_ROUTES),
    verify: token => {
      if (!issuer() || !clientId()) throw new Error('the OIDC client Secret is not ready yet');
      return verifyToken(token, { getKey, issuer: issuer(), clientId: clientId() });
    },
    accounts: createAccounts({
      upstream: env.UPSTREAM,
      adminPassword,
      teamId: () => readSecret(env.ADMIN_DIR, 'team-id'),
      policy: { adminGroups: JSON.parse(env.ADMIN_GROUPS), defaultRole: env.DEFAULT_ROLE },
    }),
  });
  server.listen(Number(env.PORT), () => console.log(`sso-proxy listening on ${env.PORT}`));
  process.on('SIGTERM', () => {
    server.close(() => process.exit(0));
    server.closeIdleConnections();
  });
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) {
  main(process.env);
}
