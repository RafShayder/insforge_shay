// insforge-mp console: the web panel at https://panel.<domain>.
//
// - Owner login (CONSOLE_ADMIN_EMAIL / CONSOLE_ADMIN_PASSWORD), signed HttpOnly
//   cookie, brute-force lockout, CSRF header + Origin check on every change.
// - Project list, create/delete, keys, backups, logs: forwarded to the agent
//   over the internal network. This process has no Docker access.
// - SSO into each project's official dashboard (embedded, cloud-hosting mode):
//   signs 60-second `project_authorization` tokens with its own RSA key and
//   publishes the public key at /.well-known/jwks.json, which each project's
//   backend uses as CLOUD_API_HOST — the same flow InsForge Cloud uses.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const PORT = 8080;
const DOMAIN = process.env.MP_DOMAIN || '';
const HTTP_PORT = process.env.HTTP_PORT || '80';
const ADMIN_EMAIL = must('CONSOLE_ADMIN_EMAIL').toLowerCase();
const ADMIN_PASSWORD = must('CONSOLE_ADMIN_PASSWORD');
const SESSION_SECRET = must('CONSOLE_SESSION_SECRET');
const AGENT_URL = must('AGENT_URL');
const AGENT_TOKEN = must('AGENT_TOKEN');
const SECURE = Boolean(DOMAIN);
const SESSION_HOURS = 12;
const COOKIE = SECURE ? '__Host-mp_session' : 'mp_session';

// Where the panel and the projects live (projects are siblings of the panel).
const SCHEME = SECURE ? 'https' : 'http';
const BASE_HOST = DOMAIN || `localhost${HTTP_PORT === '80' ? '' : `:${HTTP_PORT}`}`;
const PANEL_ORIGIN = `${SCHEME}://panel.${BASE_HOST}`;
const projectOrigin = (slug) => `${SCHEME}://${slug}.${BASE_HOST}`;

function must(name) {
  const v = process.env[name];
  if (!v) {
    console.error(`missing ${name}`);
    process.exit(1);
  }
  return v;
}

// ---------------------------------------------------------------- SSO keys
const KEY_FILE = '/data/sso-private.pem';
let privateKey;
if (fs.existsSync(KEY_FILE)) {
  privateKey = crypto.createPrivateKey(fs.readFileSync(KEY_FILE));
} else {
  ({ privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 }));
  fs.writeFileSync(KEY_FILE, privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
}
const publicJwk = crypto.createPublicKey(privateKey).export({ format: 'jwk' });
const KID = crypto.createHash('sha256').update(publicJwk.n).digest('base64url').slice(0, 16);
const JWKS = JSON.stringify({ keys: [{ ...publicJwk, kid: KID, alg: 'RS256', use: 'sig' }] });

const b64u = (v) => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v)).toString('base64url');
function signProjectAuthorization(slug, userId) {
  const now = Math.floor(Date.now() / 1000);
  const data = `${b64u({ alg: 'RS256', typ: 'JWT', kid: KID })}.${b64u({
    type: 'project_authorization',
    userId,
    projectId: slug,
    iss: PANEL_ORIGIN,
    iat: now,
    exp: now + 60,
  })}`;
  return `${data}.${crypto.sign('RSA-SHA256', Buffer.from(data), privateKey).toString('base64url')}`;
}

// ---------------------------------------------------------------- sessions
function hmac(v) {
  return crypto.createHmac('sha256', SESSION_SECRET).update(v).digest('base64url');
}
function makeSession(email) {
  const payload = b64u({ email, exp: Date.now() + SESSION_HOURS * 3600_000 });
  return `${payload}.${hmac(payload)}`;
}
function readSession(req) {
  const raw = (req.headers.cookie || '')
    .split(';')
    .map((c) => c.trim())
    .find((c) => c.startsWith(`${COOKIE}=`));
  if (!raw) return null;
  const [payload, sig] = raw.slice(COOKIE.length + 1).split('.');
  if (!payload || !sig) return null;
  const want = Buffer.from(hmac(payload));
  const got = Buffer.from(sig);
  if (want.length !== got.length || !crypto.timingSafeEqual(want, got)) return null;
  try {
    const s = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
    return s.exp > Date.now() ? s : null;
  } catch {
    return null;
  }
}
function cookieHeader(value, maxAge) {
  return [
    `${COOKIE}=${value}`,
    'Path=/',
    'HttpOnly',
    'SameSite=Strict',
    `Max-Age=${maxAge}`,
    ...(SECURE ? ['Secure'] : []),
  ].join('; ');
}

// ---------------------------------------------------------------- brute force
const failures = new Map(); // ip -> { count, until }
function clientIp(req) {
  // Caddy is the only way in; it appends the real client IP last.
  const xff = String(req.headers['x-forwarded-for'] || '').split(',').map((s) => s.trim()).filter(Boolean);
  return xff[xff.length - 1] || req.socket.remoteAddress || '?';
}
function lockedFor(ip) {
  const f = failures.get(ip);
  return f && f.until > Date.now() ? Math.ceil((f.until - Date.now()) / 1000) : 0;
}
function recordFailure(ip) {
  const f = failures.get(ip) ?? { count: 0, until: 0 };
  f.count += 1;
  if (f.count >= 5) {
    f.until = Date.now() + 15 * 60_000;
    f.count = 0;
  }
  failures.set(ip, f);
}
function safeEqual(a, b) {
  const ha = crypto.createHash('sha256').update(String(a)).digest();
  const hb = crypto.createHash('sha256').update(String(b)).digest();
  return crypto.timingSafeEqual(ha, hb);
}

// ---------------------------------------------------------------- agent
async function agent(method, p, body) {
  const res = await fetch(`${AGENT_URL}${p}`, {
    method,
    headers: { Authorization: `Bearer ${AGENT_TOKEN}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(35 * 60_000),
  });
  return res;
}

// ---------------------------------------------------------------- http
const SLUG = '[a-z][a-z0-9-]{1,30}';
const BACKUP = '\\d{8}-\\d{6}';
// The ONLY calls the panel can make. Anything else is a 404.
const PROXY = [
  ['GET', new RegExp(`^/api/projects$`)],
  ['POST', new RegExp(`^/api/projects$`)],
  ['GET', new RegExp(`^/api/core$`)],
  ['GET', new RegExp(`^/api/apps$`)],
  ['GET', new RegExp(`^/api/apps/${SLUG}/logs$`)],
  ['POST', new RegExp(`^/api/apps/${SLUG}/(restart|stop)$`)],
  ['DELETE', new RegExp(`^/api/apps/${SLUG}$`)],
  ['GET', new RegExp(`^/api/projects/${SLUG}$`)],
  ['DELETE', new RegExp(`^/api/projects/${SLUG}$`)],
  ['GET', new RegExp(`^/api/projects/${SLUG}/keys$`)],
  ['PUT', new RegExp(`^/api/projects/${SLUG}/name$`)],
  ['POST', new RegExp(`^/api/projects/${SLUG}/(start|stop|restart)$`)],
  ['GET', new RegExp(`^/api/projects/${SLUG}/logs/(api|rest)$`)],
  ['GET', new RegExp(`^/api/projects/${SLUG}/backups$`)],
  ['POST', new RegExp(`^/api/projects/${SLUG}/backups$`)],
  ['DELETE', new RegExp(`^/api/projects/${SLUG}/backups/${BACKUP}$`)],
  ['POST', new RegExp(`^/api/projects/${SLUG}/backups/${BACKUP}/restore$`)],
  ['GET', new RegExp(`^/api/projects/${SLUG}/backups/${BACKUP}/download$`)],
];

const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  // Projects need the panel's origin in document.referrer to trust it.
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'Content-Security-Policy': [
    "default-src 'self'",
    "img-src 'self' data:",
    "style-src 'self'",
    "script-src 'self'",
    `frame-src ${SCHEME}://*.${BASE_HOST}`,
    "frame-ancestors 'none'",
    "base-uri 'none'",
    "form-action 'self'",
  ].join('; '),
  ...(SECURE ? { 'Strict-Transport-Security': 'max-age=31536000' } : {}),
};

const STATIC = {
  '/': ['index.html', 'text/html; charset=utf-8'],
  '/app.js': ['app.js', 'text/javascript; charset=utf-8'],
  '/styles.css': ['styles.css', 'text/css; charset=utf-8'],
};

async function readBody(req) {
  let size = 0;
  const chunks = [];
  for await (const c of req) {
    size += c.length;
    if (size > 64 * 1024) throw Object.assign(new Error('too large'), { status: 413 });
    chunks.push(c);
  }
  if (!chunks.length) return undefined;
  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    throw Object.assign(new Error('JSON inválido'), { status: 400 });
  }
}

http
  .createServer(async (req, res) => {
    const send = (status, data, headers = {}) => {
      res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...SECURITY_HEADERS, ...headers });
      res.end(JSON.stringify(data));
    };
    try {
      const url = new URL(req.url, PANEL_ORIGIN);
      const p = url.pathname;

      // Public: the key project backends use to verify SSO codes.
      if (p === '/.well-known/jwks.json' && req.method === 'GET') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'max-age=300' });
        return res.end(JWKS);
      }
      if (p === '/healthz') return send(200, { ok: true });

      if (req.method === 'GET' && STATIC[p]) {
        const [file, type] = STATIC[p];
        res.writeHead(200, { 'Content-Type': type, 'Cache-Control': 'no-cache', ...SECURITY_HEADERS });
        return res.end(fs.readFileSync(path.join(here, 'public', file)));
      }

      if (!p.startsWith('/api/')) return send(404, { error: 'not found' });

      // CSRF: every state change needs our header and, when sent, our Origin.
      if (req.method !== 'GET') {
        const origin = req.headers.origin;
        if (req.headers['x-mp-csrf'] !== '1' || (origin && origin !== PANEL_ORIGIN)) {
          return send(403, { error: 'Solicitud rechazada (CSRF)' });
        }
      }

      if (p === '/api/login' && req.method === 'POST') {
        const ip = clientIp(req);
        const wait = lockedFor(ip);
        if (wait) return send(429, { error: `Demasiados intentos. Espera ${Math.ceil(wait / 60)} min.` });
        const body = (await readBody(req)) || {};
        const okEmail = safeEqual(String(body.email || '').toLowerCase(), ADMIN_EMAIL);
        const okPass = safeEqual(String(body.password || ''), ADMIN_PASSWORD);
        if (!(okEmail && okPass)) {
          recordFailure(ip);
          await new Promise((r) => setTimeout(r, 600));
          console.warn(`login failed from ${ip}`);
          return send(401, { error: 'Email o contraseña incorrectos' });
        }
        failures.delete(ip);
        console.log(`login ok from ${ip}`);
        return send(200, { email: ADMIN_EMAIL }, { 'Set-Cookie': cookieHeader(makeSession(ADMIN_EMAIL), SESSION_HOURS * 3600) });
      }
      if (p === '/api/logout' && req.method === 'POST') {
        return send(200, { ok: true }, { 'Set-Cookie': cookieHeader('', 0) });
      }

      const session = readSession(req);
      if (!session) return send(401, { error: 'Inicia sesión' });

      if (p === '/api/me' && req.method === 'GET') {
        return send(200, { email: session.email, panelOrigin: PANEL_ORIGIN, baseHost: BASE_HOST, scheme: SCHEME });
      }

      // SSO code for the embedded dashboard of one project.
      const sso = p.match(new RegExp(`^/api/projects/(${SLUG})/auth-code$`));
      if (sso && req.method === 'POST') {
        const r = await agent('GET', `/projects/${sso[1]}`);
        if (!r.ok) return send(404, { error: 'Proyecto no encontrado' });
        return send(200, { code: signProjectAuthorization(sso[1], `owner:${session.email}`), origin: projectOrigin(sso[1]) });
      }

      if (!PROXY.some(([m, re]) => m === req.method && re.test(p))) return send(404, { error: 'not found' });

      const body = req.method === 'GET' ? undefined : (await readBody(req)) ?? {};
      const r = await agent(req.method, p.slice(4) + url.search, body);
      if (r.headers.get('content-type') === 'application/octet-stream') {
        res.writeHead(200, {
          'Content-Type': 'application/octet-stream',
          'Content-Disposition': r.headers.get('content-disposition') || 'attachment',
          ...SECURITY_HEADERS,
        });
        for await (const chunk of r.body) res.write(chunk);
        return res.end();
      }
      const data = await r.json().catch(() => ({ error: 'respuesta inválida del agente' }));
      if (req.method !== 'GET') console.log(`${session.email} ${req.method} ${p} → ${r.status}`);
      return send(r.status, data);
    } catch (e) {
      console.error(e);
      send(e.status || 500, { error: e.status ? e.message : 'Error interno' });
    }
  })
  .listen(PORT, () => console.log(`insforge-mp console on :${PORT} (${PANEL_ORIGIN})`));
