// insforge-mp agent: the only process with the Docker socket.
//
// It is reachable only from the console, on the internal `insforge-mp-ctl`
// network, and only with AGENT_TOKEN. It does NOT run arbitrary commands: every
// route maps to one fixed insforge-mp action, arguments are validated against
// strict patterns, and processes are started with execFile (argv array, no
// shell), so nothing a user types can become a command.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';

const MP_HOME = must('MP_HOME');
const MP_REPO = must('MP_REPO');
const TOKEN = must('AGENT_TOKEN');
const CLI = path.join(MP_REPO, 'deploy/multiproject/insforge-mp');
const PORT = 9100;

const SLUG_RE = /^[a-z][a-z0-9-]{1,30}$/;
const BACKUP_RE = /^\d{8}-\d{6}$/;
const RESERVED = new Set(['panel', 'www', 'api', 'admin', 'console', 'mail', 'app', 'status', 'web']);
const APPS_HOME = process.env.APPS_HOME || '/srv/insforge-apps';
const MP_DOMAIN = process.env.MP_DOMAIN || '';
const HTTP_PORT = process.env.HTTP_PORT || '80';

function must(name) {
  const v = process.env[name];
  if (!v) {
    console.error(`missing ${name}`);
    process.exit(1);
  }
  return v;
}

function run(cmd, args, { timeout = 60_000, env = {} } = {}) {
  return new Promise((resolve) => {
    execFile(
      cmd,
      args,
      { timeout, maxBuffer: 8 * 1024 * 1024, env: { ...process.env, MP_HOME, ...env } },
      (error, stdout, stderr) =>
        resolve({ ok: !error, code: error?.code ?? 0, stdout: String(stdout), stderr: String(stderr) })
    );
  });
}

const cli = (args, opts) => run(CLI, args, { ...opts, env: { MP_ASSUME_YES: '1', ...(opts?.env ?? {}) } });

function projectDir(slug) {
  return path.join(MP_HOME, 'projects', slug);
}

function readEnv(slug) {
  const file = path.join(projectDir(slug), '.env');
  if (!fs.existsSync(file)) return null;
  const env = {};
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    const m = line.match(/^([A-Z0-9_]+)=(.*)$/);
    if (m) env[m[1]] = m[2];
  }
  return env;
}

function listSlugs() {
  const dir = path.join(MP_HOME, 'projects');
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((s) => SLUG_RE.test(s) && fs.existsSync(path.join(dir, s, '.env')))
    .sort();
}

// Containers that belong to insforge-mp, found by label.
async function containers() {
  const r = await run('docker', [
    'ps', '-a', '--filter', 'label=com.insforge.mp.managed=true', '--format', '{{json .}}',
  ]);
  if (!r.ok) return [];
  return r.stdout
    .split('\n')
    .filter(Boolean)
    .map((l) => JSON.parse(l))
    .map((c) => {
      const labels = Object.fromEntries(
        String(c.Labels || '')
          .split(',')
          .map((kv) => kv.split('='))
          .filter((kv) => kv.length === 2)
      );
      return {
        name: c.Names,
        state: c.State,
        status: c.Status,
        project: labels['com.insforge.mp.project'],
        component: labels['com.insforge.mp.component'],
      };
    });
}

async function memoryByContainer() {
  const r = await run('docker', ['stats', '--no-stream', '--format', '{{json .}}'], { timeout: 30_000 });
  const out = {};
  if (!r.ok) return out;
  for (const line of r.stdout.split('\n').filter(Boolean)) {
    const s = JSON.parse(line);
    out[s.Name] = { mem: s.MemUsage.split(' / ')[0], cpu: s.CPUPerc };
  }
  return out;
}

function projectSummary(slug, env, cs, mem) {
  const mine = cs.filter((c) => c.project === slug);
  const api = mine.find((c) => c.component === 'api');
  const rest = mine.find((c) => c.component === 'rest');
  const state = api?.state === 'running' && rest?.state === 'running' ? 'running' : api ? api.state : 'missing';
  let createdAt = null;
  try {
    createdAt = fs.statSync(path.join(projectDir(slug), '.env')).birthtime.toISOString();
  } catch {}
  return {
    slug,
    name: env.NAME || slug,
    url: env.API_BASE_URL,
    database: env.DB_NAME,
    createdAt,
    state,
    containers: mine.map((c) => ({ ...c, ...(mem?.[c.name] ?? {}) })),
  };
}

function listBackups(slug) {
  const dir = path.join(MP_HOME, 'backups');
  if (!fs.existsSync(dir)) return [];
  const re = new RegExp(`^${slug}-(\\d{8}-\\d{6})\\.dump$`);
  return fs
    .readdirSync(dir)
    .map((f) => f.match(re))
    .filter(Boolean)
    .map((m) => {
      const id = m[1];
      const st = fs.statSync(path.join(dir, m[0]));
      const storage = path.join(dir, `${slug}-${id}-storage.tgz`);
      const size = st.size + (fs.existsSync(storage) ? fs.statSync(storage).size : 0);
      const iso = `${id.slice(0, 4)}-${id.slice(4, 6)}-${id.slice(6, 8)}T${id.slice(9, 11)}:${id.slice(11, 13)}:${id.slice(13, 15)}`;
      return { id, sizeBytes: size, createdAt: new Date(st.mtime).toISOString(), label: iso };
    })
    .sort((a, b) => b.id.localeCompare(a.id));
}

// One operation per project at a time; `new` is serialized globally.
const locks = new Set();
async function withLock(key, fn) {
  if (locks.has(key)) throw httpError(409, 'Hay otra operación en curso para este proyecto');
  locks.add(key);
  try {
    return await fn();
  } finally {
    locks.delete(key);
  }
}

function httpError(status, message) {
  return Object.assign(new Error(message), { status });
}

function requireProject(slug) {
  if (!SLUG_RE.test(slug || '') || !readEnv(slug)) throw httpError(404, 'Proyecto no encontrado');
  return readEnv(slug);
}

function tailOf(text, n = 40) {
  return text.split('\n').slice(-n).join('\n');
}

async function readBody(req) {
  let size = 0;
  const chunks = [];
  for await (const c of req) {
    size += c.length;
    if (size > 64 * 1024) throw httpError(413, 'Cuerpo demasiado grande');
    chunks.push(c);
  }
  if (!chunks.length) return {};
  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    throw httpError(400, 'JSON inválido');
  }
}

const routes = [];
const route = (method, pattern, handler) => routes.push({ method, pattern, handler });

route('GET', /^\/projects$/, async () => {
  const [cs, mem] = await Promise.all([containers(), memoryByContainer()]);
  return listSlugs().map((s) => projectSummary(s, readEnv(s), cs, mem));
});

route('GET', /^\/core$/, async () => {
  const [cs, mem] = await Promise.all([containers(), memoryByContainer()]);
  return cs.filter((c) => c.project === '_core').map((c) => ({ ...c, ...(mem[c.name] ?? {}) }));
});

route('POST', /^\/projects$/, async (_m, body) => {
  const slug = String(body.slug || '');
  if (!SLUG_RE.test(slug)) throw httpError(400, 'Nombre inválido: minúsculas, números y guiones (2-31)');
  if (RESERVED.has(slug)) throw httpError(400, `"${slug}" está reservado`);
  if (readEnv(slug)) throw httpError(409, 'Ya existe un proyecto con ese nombre');
  return withLock('__new__', async () => {
    const r = await cli(['new', slug], { timeout: 6 * 60_000 });
    if (!r.ok) throw httpError(500, `No se pudo crear: ${tailOf(r.stderr || r.stdout, 15)}`);
    const name = typeof body.name === 'string' ? body.name : '';
    if (name) setName(slug, name);
    const [cs, mem] = await Promise.all([containers(), memoryByContainer()]);
    return projectSummary(slug, readEnv(slug), cs, mem);
  });
});

route('GET', /^\/projects\/([^/]+)$/, async ([slug]) => {
  const env = requireProject(slug);
  const [cs, mem] = await Promise.all([containers(), memoryByContainer()]);
  return projectSummary(slug, env, cs, mem);
});

route('GET', /^\/projects\/([^/]+)\/keys$/, async ([slug]) => {
  const env = requireProject(slug);
  return {
    url: env.API_BASE_URL,
    dashboard: `${env.API_BASE_URL}/dashboard`,
    adminEmail: env.ADMIN_EMAIL,
    adminPassword: env.ADMIN_PASSWORD,
    apiKey: env.ACCESS_API_KEY,
    anonKey: env.ACCESS_ANON_KEY,
  };
});

function setName(slug, raw) {
  const name = String(raw).replace(/[^\p{L}\p{N} ._()-]/gu, '').trim().slice(0, 60);
  if (!name) throw httpError(400, 'Nombre inválido');
  const file = path.join(projectDir(slug), '.env');
  const lines = fs.readFileSync(file, 'utf8').split('\n').filter((l) => !l.startsWith('NAME='));
  lines.splice(1, 0, `NAME=${name}`);
  fs.writeFileSync(file, lines.join('\n'), { mode: 0o600 });
  return name;
}

route('PUT', /^\/projects\/([^/]+)\/name$/, async ([slug], body) => {
  requireProject(slug);
  return { name: setName(slug, body.name) };
});

const ACTIONS = { start: 'up', stop: 'down', restart: 'restart' };
route('POST', /^\/projects\/([^/]+)\/(start|stop|restart)$/, async ([slug, action]) => {
  requireProject(slug);
  return withLock(slug, async () => {
    const r = await cli([ACTIONS[action], slug], { timeout: 5 * 60_000 });
    if (!r.ok) throw httpError(500, tailOf(r.stderr || r.stdout, 15));
    return { ok: true };
  });
});

route('DELETE', /^\/projects\/([^/]+)$/, async ([slug], body) => {
  requireProject(slug);
  if (body.confirm !== slug) throw httpError(400, 'Confirma escribiendo el nombre del proyecto');
  return withLock(slug, async () => {
    const r = await cli(['destroy', slug], { timeout: 5 * 60_000 });
    if (!r.ok) throw httpError(500, tailOf(r.stderr || r.stdout, 15));
    const removedApps = [];
    const failedApps = [];
    if (body.removeApps === true) {
      for (const [name, m] of listApps()) {
        if (m.PROJECT !== slug) continue;
        const res = await appRequest('remove', name).catch((e) => ({ ok: false, output: e.message }));
        (res.ok ? removedApps : failedApps).push(name);
      }
    }
    let removedBackups = 0;
    if (body.removeBackups === true) {
      for (const b of listBackups(slug)) {
        const f = backupFiles(slug, b.id);
        fs.rmSync(f.dump, { force: true });
        fs.rmSync(f.storage, { force: true });
        removedBackups++;
      }
    }
    return { ok: true, removedApps, failedApps, removedBackups };
  });
});

route('GET', /^\/projects\/([^/]+)\/logs\/(api|rest)$/, async ([slug, component], _b, url) => {
  requireProject(slug);
  const tail = Math.min(Math.max(parseInt(url.searchParams.get('tail') || '300', 10) || 300, 10), 2000);
  const c = (await containers()).find((x) => x.project === slug && x.component === component);
  if (!c) throw httpError(404, 'Contenedor no encontrado');
  const r = await run('docker', ['logs', '--tail', String(tail), '--timestamps', c.name]);
  return { logs: (r.stdout + r.stderr).slice(-400_000) };
});

route('GET', /^\/projects\/([^/]+)\/backups$/, async ([slug]) => {
  requireProject(slug);
  return listBackups(slug);
});

route('POST', /^\/projects\/([^/]+)\/backups$/, async ([slug]) => {
  requireProject(slug);
  return withLock(slug, async () => {
    const r = await cli(['backup', slug], { timeout: 30 * 60_000 });
    if (!r.ok) throw httpError(500, tailOf(r.stderr || r.stdout, 15));
    return listBackups(slug)[0] ?? null;
  });
});

function backupFiles(slug, id) {
  if (!BACKUP_RE.test(id || '')) throw httpError(400, 'Respaldo inválido');
  const dir = path.join(MP_HOME, 'backups');
  const dump = path.join(dir, `${slug}-${id}.dump`);
  if (!fs.existsSync(dump)) throw httpError(404, 'Respaldo no encontrado');
  return { dump, storage: path.join(dir, `${slug}-${id}-storage.tgz`) };
}

route('DELETE', /^\/projects\/([^/]+)\/backups\/([^/]+)$/, async ([slug, id]) => {
  requireProject(slug);
  const f = backupFiles(slug, id);
  fs.rmSync(f.dump, { force: true });
  fs.rmSync(f.storage, { force: true });
  return { ok: true };
});

route('POST', /^\/projects\/([^/]+)\/backups\/([^/]+)\/restore$/, async ([slug, id]) => {
  requireProject(slug);
  const f = backupFiles(slug, id);
  return withLock(slug, async () => {
    const r = await cli(['restore', slug, f.dump], { timeout: 30 * 60_000 });
    if (!r.ok) throw httpError(500, tailOf(r.stderr || r.stdout, 15));
    return { ok: true };
  });
});

route('GET', /^\/projects\/([^/]+)\/backups\/([^/]+)\/download$/, async ([slug, id]) => {
  requireProject(slug);
  const f = backupFiles(slug, id);
  return { __file: f.dump, __name: `${slug}-${id}.dump` };
});

// ------------------------------------------------------------ web apps
// Read-only view of `insforge-mp app` (deploys go over SSH, not the panel).
function readKv(file) {
  const out = {};
  try {
    for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
      const m = line.match(/^([A-Z0-9_]+)=(.*)$/);
      if (m) out[m[1]] = m[2];
    }
  } catch {
    return null;
  }
  return out;
}

function appUrl(name) {
  return MP_DOMAIN ? `https://${name}.web.${MP_DOMAIN}` : `http://${name}.web.localhost:${HTTP_PORT}`;
}

function listApps() {
  if (!fs.existsSync(APPS_HOME)) return [];
  return fs
    .readdirSync(APPS_HOME)
    .filter((n) => SLUG_RE.test(n))
    .map((n) => [n, readKv(path.join(APPS_HOME, n, 'app.env'))])
    .filter(([, meta]) => meta)
    .sort(([a], [b]) => a.localeCompare(b));
}

// Node apps listen on the host; only the proxy can reach them.
async function probe(port) {
  if (!/^\d{4}$/.test(String(port))) return false;
  const r = await run('docker', ['exec', 'insforge-mp-proxy-1', 'wget', '-q', '-S', '-O', '/dev/null', '-T', '3',
    `http://host.docker.internal:${port}/`], { timeout: 8000 });
  return /HTTP\/\d/.test(r.stdout + r.stderr);
}

async function appSummary(name, m) {
  let release = null;
  try {
    release = path.basename(fs.readlinkSync(path.join(APPS_HOME, name, 'current')));
  } catch {}
  let state = release ? 'running' : 'missing';
  if (release && m.KIND === 'node') state = (await probe(m.PORT)) ? 'running' : 'exited';
  return {
    name, kind: m.KIND, url: appUrl(name), port: m.PORT || null, project: m.PROJECT || null,
    release, deployedAt: m.DEPLOYED || null, createdAt: m.CREATED || null, state,
  };
}

// The agent cannot touch pm2 or APPS_HOME (read-only here). It asks the host:
// insforge-mp-apps.path runs `insforge-mp app process-requests` as the admin
// user, which accepts only remove|restart|stop and a valid name.
const REQ_DIR = path.join(MP_HOME, 'app-requests');
const REQ_TMP = path.join(MP_HOME, 'app-requests.tmp');
const RES_DIR = path.join(MP_HOME, 'app-results');
async function appRequest(action, name) {
  if (!['remove', 'restart', 'stop'].includes(action) || !SLUG_RE.test(name)) throw httpError(400, 'Acción inválida');
  if (!fs.existsSync(REQ_DIR)) throw httpError(503, 'El servidor no tiene activadas las acciones del panel (corre apps-setup.sh)');
  const id = crypto.randomBytes(16).toString('hex');
  fs.mkdirSync(REQ_TMP, { recursive: true });
  const tmp = path.join(REQ_TMP, id);
  fs.writeFileSync(tmp, `${action} ${name}\n`, { mode: 0o600 });
  fs.renameSync(tmp, path.join(REQ_DIR, `${id}.req`));
  const res = path.join(RES_DIR, `${id}.json`);
  for (let i = 0; i < 240; i++) {
    await new Promise((r) => setTimeout(r, 500));
    if (fs.existsSync(res)) {
      const out = JSON.parse(fs.readFileSync(res, 'utf8'));
      fs.rmSync(res, { force: true });
      return out;
    }
  }
  throw httpError(504, 'El servidor no respondió a la solicitud (revisa insforge-mp-apps.path)');
}

function requireApp(name) {
  const m = SLUG_RE.test(name || '') ? readKv(path.join(APPS_HOME, name, 'app.env')) : null;
  if (!m) throw httpError(404, 'Web no encontrada');
  return m;
}

route('POST', /^\/apps\/([^/]+)\/(restart|stop)$/, async ([name, action]) => {
  requireApp(name);
  return withLock(`app:${name}`, async () => {
    const r = await appRequest(action, name);
    if (!r.ok) throw httpError(500, tailOf(r.output, 15));
    return { ok: true };
  });
});

route('DELETE', /^\/apps\/([^/]+)$/, async ([name], body) => {
  requireApp(name);
  if (body.confirm !== name) throw httpError(400, 'Confirma escribiendo el nombre de la web');
  return withLock(`app:${name}`, async () => {
    const r = await appRequest('remove', name);
    if (!r.ok) throw httpError(500, tailOf(r.output, 15));
    return { ok: true };
  });
});

route('GET', /^\/apps$/, async () => Promise.all(listApps().map(([n, m]) => appSummary(n, m))));

route('GET', /^\/apps\/([^/]+)\/logs$/, async ([name], _b, url) => {
  const m = SLUG_RE.test(name || '') ? readKv(path.join(APPS_HOME, name, 'app.env')) : null;
  if (!m) throw httpError(404, 'Web no encontrada');
  if (m.KIND !== 'node') return { logs: 'Web estática: no tiene logs de proceso.' };
  const n = Math.min(Math.max(parseInt(url.searchParams.get('tail') || '300', 10) || 300, 10), 2000);
  const tail = (f) => {
    try {
      return fs.readFileSync(path.join(APPS_HOME, name, 'logs', f), 'utf8').split('\n').slice(-n).join('\n');
    } catch {
      return '';
    }
  };
  return { logs: `==> salida\n${tail('out.log')}\n==> errores\n${tail('err.log')}`.slice(-400_000) };
});

function authorized(req) {
  const h = req.headers.authorization || '';
  const given = Buffer.from(h.startsWith('Bearer ') ? h.slice(7) : '');
  const want = Buffer.from(TOKEN);
  return given.length === want.length && crypto.timingSafeEqual(given, want);
}

http
  .createServer(async (req, res) => {
    const send = (status, data) => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(data));
    };
    try {
      if (!authorized(req)) return send(401, { error: 'unauthorized' });
      const url = new URL(req.url, 'http://agent');
      for (const r of routes) {
        if (r.method !== req.method) continue;
        const m = url.pathname.match(r.pattern);
        if (!m) continue;
        const body = req.method === 'GET' ? {} : await readBody(req);
        const out = await r.handler(m.slice(1).map(decodeURIComponent), body, url);
        if (out && out.__file) {
          res.writeHead(200, {
            'Content-Type': 'application/octet-stream',
            'Content-Disposition': `attachment; filename="${out.__name}"`,
            'Content-Length': fs.statSync(out.__file).size,
          });
          return fs.createReadStream(out.__file).pipe(res);
        }
        return send(200, out);
      }
      send(404, { error: 'not found' });
    } catch (e) {
      send(e.status || 500, { error: e.message || 'error' });
    }
  })
  .listen(PORT, () => console.log(`insforge-mp agent on :${PORT}`));
