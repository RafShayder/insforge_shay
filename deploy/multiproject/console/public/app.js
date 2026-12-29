// insforge-mp panel UI. Plain JS, no build step. All user data goes through
// textContent (never innerHTML), and every change sends the CSRF header.
const $ = (sel) => document.querySelector(sel);
const el = (tag, props = {}, ...children) => {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === 'class') n.className = v;
    else if (k === 'dataset') Object.assign(n.dataset, v);
    else if (k.startsWith('on')) n.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null) n.setAttribute(k, v);
  }
  for (const c of children.flat()) n.append(c instanceof Node ? c : document.createTextNode(String(c ?? '')));
  return n;
};

let me = null;
let current = null; // { slug, name, origin, url, state }

// ------------------------------------------------------------------ api
async function api(method, path, body) {
  const res = await fetch(path, {
    method,
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json', ...(method === 'GET' ? {} : { 'x-mp-csrf': '1' }) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (res.status === 401 && path !== '/api/login') {
    me = null;
    show('login');
    throw new Error('Sesión expirada');
  }
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Error ${res.status}`);
  return data;
}

function toast(msg, isErr = false) {
  const t = $('#toast');
  t.textContent = msg;
  t.className = `toast${isErr ? ' err' : ''}`;
  t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => (t.hidden = true), isErr ? 7000 : 3500);
}

async function busy(text, fn) {
  $('#busy-text').textContent = text;
  $('#busy').hidden = false;
  try {
    return await fn();
  } finally {
    $('#busy').hidden = true;
  }
}

function confirmDialog({ title, text, expected, okLabel = 'Confirmar', options = [] }) {
  return new Promise((resolve) => {
    const dlg = $('#dlg-confirm');
    $('#confirm-title').textContent = title;
    $('#confirm-text').textContent = text;
    $('#confirm-ok').textContent = okLabel;
    $('#confirm-type-label').hidden = !expected;
    $('#confirm-expected').textContent = expected || '';
    $('#confirm-input').value = '';
    const boxes = options.map((o) => {
      const input = el('input', { type: 'checkbox' });
      input.checked = !!o.checked;
      return [o.id, input, el('label', {}, input, o.label)];
    });
    $('#confirm-options').replaceChildren(...boxes.map((b) => b[2]));
    const values = () => Object.fromEntries(boxes.map(([id, input]) => [id, input.checked]));
    const done = (v) => {
      dlg.close();
      $('#confirm-form').onsubmit = null;
      $('#confirm-cancel').onclick = null;
      dlg.oncancel = null;
      resolve(v);
    };
    $('#confirm-form').onsubmit = (e) => {
      e.preventDefault();
      if (expected && $('#confirm-input').value.trim() !== expected) {
        $('#confirm-input').focus();
        return;
      }
      done(values());
    };
    $('#confirm-cancel').onclick = () => done(false);
    dlg.oncancel = (e) => { e.preventDefault(); done(false); };
    dlg.showModal();
  });
}

// Two steps: 1) what will be deleted (+ options), 2) type the exact name.
async function doubleConfirm({ title, summary, options, expected, finalText, okLabel }) {
  const first = await confirmDialog({ title: `${title} · paso 1 de 2`, text: summary, options, okLabel: 'Continuar' });
  if (!first) return false;
  const second = await confirmDialog({ title: `${title} · paso 2 de 2`, text: finalText, expected, okLabel });
  return second ? first : false;
}

const fmtBytes = (n) =>
  n == null ? '—' : n < 1024 ? `${n} B` : n < 1048576 ? `${(n / 1024).toFixed(1)} KB` : `${(n / 1048576).toFixed(1)} MB`;
const fmtDate = (s) => (s ? new Date(s).toLocaleString() : '—');
const memMiB = (s) => {
  const m = /([\d.]+)\s*(KiB|MiB|GiB|B)/.exec(s || '');
  if (!m) return 0;
  return parseFloat(m[1]) * { B: 1 / 1048576, KiB: 1 / 1024, MiB: 1, GiB: 1024 }[m[2]];
};
const STATE_LABEL = { running: 'activo', exited: 'detenido', missing: 'sin contenedores', created: 'creado', restarting: 'reiniciando' };

// ------------------------------------------------------------------ views
function show(view) {
  for (const v of ['login', 'projects', 'project']) $(`#view-${v}`).hidden = v !== view;
  $('#topbar').hidden = view === 'login';
  if (view !== 'project') {
    $('#dash').removeAttribute('src');
    current = null;
  }
}

async function route() {
  if (!me) {
    try {
      me = await api('GET', '/api/me');
      $('#me').textContent = me.email;
    } catch {
      return show('login');
    }
  }
  const m = location.hash.match(/^#\/p\/([a-z][a-z0-9-]{1,30})(?:\/(\w+))?$/);
  if (m) return openProject(m[1], m[2] || 'dashboard');
  show('projects');
  loadProjects();
}

async function loadProjects() {
  const grid = $('#project-grid');
  let list;
  try {
    list = await api('GET', '/api/projects');
  } catch (e) {
    return toast(e.message, true);
  }
  grid.replaceChildren(
    ...list.map((p) => {
      const ram = p.containers.reduce((a, c) => a + memMiB(c.mem), 0);
      return el(
        'a',
        { class: 'pcard', href: `#/p/${p.slug}` },
        el('div', { class: 'top' }, el('span', { class: 'name' }, p.name), el('span', { class: `badge ${p.state}` }, STATE_LABEL[p.state] || p.state)),
        el('div', { class: 'url' }, p.url),
        el('div', { class: 'meta' }, el('span', {}, p.slug), el('span', {}, ram ? `${ram.toFixed(0)} MB RAM` : ''), el('span', {}, p.createdAt ? new Date(p.createdAt).toLocaleDateString() : ''))
      );
    })
  );
  $('#projects-empty').hidden = list.length > 0;
  loadApps();
  api('GET', '/api/core')
    .then((core) => {
      $('#core-table').replaceChildren(
        el('tr', {}, el('th', {}, 'Servicio'), el('th', {}, 'Estado'), el('th', {}, 'RAM')),
        ...core.map((c) => el('tr', {}, el('td', {}, c.component), el('td', {}, c.status), el('td', {}, c.mem || '—')))
      );
    })
    .catch(() => {});
}

const APP_STATE = { running: 'activa', exited: 'caída', missing: 'sin deploy' };
async function loadApps() {
  let list;
  try {
    list = await api('GET', '/api/apps');
  } catch (e) {
    return toast(e.message, true);
  }
  $('#apps-empty').hidden = list.length > 0;
  $('#apps-table').hidden = list.length === 0;
  $('#apps-table').replaceChildren(
    el('tr', {}, ...['Web', 'Link', 'Tipo', 'Proyecto', 'Estado', 'Último deploy', ''].map((h) => el('th', {}, h))),
    ...list.map((a) =>
      el(
        'tr',
        {},
        el('td', {}, a.name),
        el('td', {}, el('a', { href: a.url, target: '_blank', rel: 'noopener', class: 'link' }, a.url.replace(/^https?:\/\//, ''), ' ↗')),
        el('td', {}, a.kind === 'node' ? `node :${a.port}` : 'estática'),
        el('td', {}, a.project ? el('a', { href: `#/p/${a.project}`, class: 'link' }, a.project) : '—'),
        el('td', {}, el('span', { class: `badge ${a.state}` }, APP_STATE[a.state] || a.state)),
        el('td', {}, fmtDate(a.deployedAt)),
        el(
          'td',
          { class: 'actions' },
          a.kind === 'node' ? el('button', { class: 'ghost', onclick: () => showAppLogs(a.name) }, 'Logs') : '',
          a.kind === 'node' ? el('button', { class: 'ghost', onclick: () => appAction(a, 'restart') }, 'Reiniciar') : '',
          a.kind === 'node' && a.state === 'running' ? el('button', { class: 'ghost', onclick: () => appAction(a, 'stop') }, 'Detener') : '',
          el('button', { class: 'danger', onclick: () => deleteApp(a).catch((e) => toast(e.message, true)) }, 'Eliminar')
        )
      )
    )
  );
}

async function appAction(a, action) {
  const label = action === 'restart' ? 'Reiniciando' : 'Deteniendo';
  try {
    await busy(`${label} ${a.name}…`, () => api('POST', `/api/apps/${a.name}/${action}`));
    toast(action === 'restart' ? `${a.name} reiniciada` : `${a.name} detenida`);
  } catch (e) {
    toast(e.message, true);
  }
  loadApps();
}

async function deleteApp(a) {
  const host = a.url.replace(/^https?:\/\//, '');
  const ok = await doubleConfirm({
    title: `Eliminar web "${a.name}"`,
    summary:
      `Se borrará del servidor:\n` +
      `• el link ${host} (dejará de responder)\n` +
      `• su código y sus versiones anteriores\n` +
      (a.kind === 'node' ? `• el proceso pm2 (puerto ${a.port}) y sus logs\n` : '') +
      `• sus variables de entorno\n\n` +
      (a.project ? `El proyecto "${a.project}" y sus datos NO se tocan.` : 'No está ligada a ningún proyecto.'),
    finalText: 'Esto no se puede deshacer. Para volver a publicarla tendrás que desplegarla de nuevo.',
    expected: a.name,
    okLabel: 'Eliminar web',
  });
  if (!ok) return;
  await busy(`Eliminando ${a.name}…`, () => api('DELETE', `/api/apps/${a.name}`, { confirm: a.name }));
  toast(`Web ${a.name} eliminada`);
  loadApps();
}

async function showAppLogs(name) {
  $('#applogs-title').textContent = `Logs de ${name}`;
  $('#applogs').textContent = 'Cargando…';
  $('#dlg-applogs').showModal();
  try {
    $('#applogs').textContent = (await api('GET', `/api/apps/${name}/logs?tail=400`)).logs || '(vacío)';
    $('#applogs').scrollTop = $('#applogs').scrollHeight;
  } catch (e) {
    $('#applogs').textContent = e.message;
  }
}
$('#applogs-close').addEventListener('click', () => $('#dlg-applogs').close());

// ------------------------------------------------------------------ project
async function openProject(slug, tab) {
  if (!current || current.slug !== slug) {
    let p;
    try {
      p = await api('GET', `/api/projects/${slug}`);
    } catch (e) {
      toast(e.message, true);
      location.hash = '#/';
      return;
    }
    current = { slug, name: p.name, url: p.url, state: p.state, origin: new URL(p.url).origin };
    show('project');
    $('#p-name').textContent = p.name;
    $('#p-state').textContent = STATE_LABEL[p.state] || p.state;
    $('#p-state').className = `badge ${p.state}`;
    $('#p-open').href = `${p.url}/dashboard`;
    $('#rename-input').value = p.name;
    $('#dash').removeAttribute('src');
  }
  show('project');
  for (const a of document.querySelectorAll('#tabs a')) {
    a.classList.toggle('active', a.dataset.tab === tab);
    a.href = `#/p/${slug}/${a.dataset.tab}`;
  }
  for (const t of ['dashboard', 'connect', 'backups', 'logs', 'settings']) $(`#tab-${t}`).hidden = t !== tab;
  if (tab === 'dashboard' && !$('#dash').getAttribute('src')) $('#dash').src = `${current.url}/dashboard`;
  if (tab === 'connect') loadKeys();
  if (tab === 'backups') loadBackups();
  if (tab === 'logs') loadLogs();
}

async function loadKeys() {
  const k = await api('GET', `/api/projects/${current.slug}/keys`);
  const row = (label, value, secret) => {
    const code = el('code', {}, secret ? '•'.repeat(24) : value);
    const btns = [];
    if (secret) {
      const b = el('button', { class: 'ghost', onclick: () => {
        const hidden = code.textContent.startsWith('•');
        code.textContent = hidden ? value : '•'.repeat(24);
        b.textContent = hidden ? 'Ocultar' : 'Ver';
      } }, 'Ver');
      btns.push(b);
    }
    btns.push(el('button', { class: 'ghost', onclick: () => navigator.clipboard.writeText(value).then(() => toast('Copiado')) }, 'Copiar'));
    return [el('dt', {}, label), el('dd', {}, code, ...btns)];
  };
  $('#keys').replaceChildren(
    ...row('URL del proyecto', k.url),
    ...row('Anon key (pública)', k.anonKey),
    ...row('API key (secreta)', k.apiKey, true),
    ...row('Admin (pestaña)', k.adminEmail),
    ...row('Contraseña admin', k.adminPassword, true)
  );
  $('#cli-cmd').textContent = `npx -y @insforge/cli link --api-base-url ${k.url} --api-key <API key> -y`;
}

async function loadBackups() {
  const list = await api('GET', `/api/projects/${current.slug}/backups`);
  const slug = current.slug;
  $('#backup-table').replaceChildren(
    el('tr', {}, el('th', {}, 'Fecha'), el('th', {}, 'Tamaño'), el('th', {})),
    ...(list.length
      ? list.map((b) =>
          el(
            'tr',
            {},
            el('td', {}, fmtDate(b.createdAt)),
            el('td', {}, fmtBytes(b.sizeBytes)),
            el(
              'td',
              { class: 'actions' },
              el('a', { class: 'ghost', href: `/api/projects/${slug}/backups/${b.id}/download` }, 'Descargar'),
              el('button', { class: 'ghost', onclick: () => restoreBackup(b.id) }, 'Restaurar'),
              el('button', { class: 'danger', onclick: () => deleteBackup(b.id) }, 'Borrar')
            )
          )
        )
      : [el('tr', {}, el('td', { colspan: '3', class: 'muted' }, 'Sin respaldos todavía'))])
  );
}

async function createBackup() {
  await busy('Creando respaldo…', () => api('POST', `/api/projects/${current.slug}/backups`));
}
async function restoreBackup(id, ask = true) {
  if (ask && !(await confirmDialog({ title: 'Restaurar respaldo', text: `La base de datos de "${current.name}" se reemplazará por la del respaldo. El proyecto se detiene unos segundos.`, expected: current.slug, okLabel: 'Restaurar' }))) return false;
  await busy('Restaurando…', () => api('POST', `/api/projects/${current.slug}/backups/${id}/restore`));
  return true;
}
async function deleteBackup(id, ask = true) {
  if (ask && !(await confirmDialog({ title: 'Borrar respaldo', text: 'El archivo del respaldo se elimina del servidor.', okLabel: 'Borrar' }))) return false;
  await api('DELETE', `/api/projects/${current.slug}/backups/${id}`);
  if (!$('#tab-backups').hidden) loadBackups();
  return true;
}

async function loadLogs() {
  const comp = $('#log-component').value;
  $('#logs').textContent = 'Cargando…';
  try {
    const r = await api('GET', `/api/projects/${current.slug}/logs/${comp}?tail=400`);
    $('#logs').textContent = r.logs || '(vacío)';
    $('#logs').scrollTop = $('#logs').scrollHeight;
  } catch (e) {
    $('#logs').textContent = e.message;
  }
}

async function renameProject(name) {
  const r = await api('PUT', `/api/projects/${current.slug}/name`, { name });
  current.name = r.name;
  $('#p-name').textContent = r.name;
  return r.name;
}

async function deleteProject() {
  const slug = current.slug;
  const [apps, backups] = await Promise.all([
    api('GET', '/api/apps').catch(() => []),
    api('GET', `/api/projects/${slug}/backups`).catch(() => []),
  ]);
  const linked = apps.filter((a) => a.project === slug);
  const options = [];
  if (linked.length) {
    options.push({ id: 'removeApps', checked: true, label: `Eliminar también sus webs: ${linked.map((a) => a.name).join(', ')}` });
  }
  if (backups.length) {
    options.push({ id: 'removeBackups', checked: false, label: `Borrar también sus ${backups.length} respaldo(s) (si no, se borran solos a los 14 días)` });
  }
  const ok = await doubleConfirm({
    title: `Eliminar proyecto "${current.name}"`,
    summary:
      `Se borrará de forma permanente:\n` +
      `• la base de datos (tablas, usuarios, RLS)\n` +
      `• los archivos de storage y las funciones\n` +
      `• las keys, los secretos y los schedules\n` +
      `• sus contenedores y su URL ${current.url.replace(/^https?:\/\//, '')}\n` +
      (linked.length ? `\nTiene ${linked.length} web(s) conectadas; sin el proyecto dejarán de funcionar.` : '') +
      (backups.length ? '' : '\nNo tiene respaldos: después no habrá forma de recuperarlo.'),
    options,
    finalText: 'Esto no se puede deshacer.',
    expected: slug,
    okLabel: 'Eliminar proyecto',
  });
  if (!ok) return false;
  const r = await busy('Eliminando proyecto…', () =>
    api('DELETE', `/api/projects/${slug}`, { confirm: slug, removeApps: !!ok.removeApps, removeBackups: !!ok.removeBackups })
  );
  const extra = [];
  if (r.removedApps?.length) extra.push(`${r.removedApps.length} web(s)`);
  if (r.removedBackups) extra.push(`${r.removedBackups} respaldo(s)`);
  toast(`Proyecto eliminado${extra.length ? ` junto con ${extra.join(' y ')}` : ''}`);
  if (r.failedApps?.length) toast(`No se pudieron borrar: ${r.failedApps.join(', ')}`, true);
  location.hash = '#/';
  return true;
}

// ------------------------------------------------------------------ dashboard bridge
// The embedded dashboard (cloud-hosting mode) asks its parent window for an
// SSO code, project info, backups, rename and delete, like it does inside
// InsForge Cloud. Only messages from the project's own iframe and origin count.
const locale = () => localStorage.getItem('mp-locale');
window.addEventListener('message', async (ev) => {
  const frame = $('#dash');
  if (!current || ev.source !== frame.contentWindow || ev.origin !== current.origin) return;
  const msg = ev.data;
  if (!msg || typeof msg.type !== 'string') return;
  const reply = (m) => frame.contentWindow.postMessage(m, current.origin);
  const fail = (type, e) => reply({ type, success: false, error: e?.message || String(e) });
  const slug = current.slug;
  try {
    switch (msg.type) {
      case 'REQUEST_PROJECT_INFO':
        return reply({ type: 'PROJECT_INFO', id: slug, name: current.name, region: 'self-hosted', instanceType: 'shared', status: 'active', latestVersion: null, currentVersion: null, isBranch: false });
      case 'REQUEST_AUTHORIZATION_CODE':
        try {
          const r = await api('POST', `/api/projects/${slug}/auth-code`);
          return reply({ type: 'AUTHORIZATION_CODE', code: r.code });
        } catch (e) {
          return reply({ type: 'AUTHORIZATION_CODE_ERROR', error: e.message });
        }
      case 'REQUEST_BACKUP_INFO':
        try {
          const list = await api('GET', `/api/projects/${slug}/backups`);
          return reply({
            type: 'BACKUP_INFO',
            manualBackups: list.map((b) => ({ id: b.id, name: b.label, triggerSource: 'manual', status: 'completed', sizeBytes: b.sizeBytes, expiresAt: null, createdAt: b.createdAt, createdBy: null })),
            scheduledBackups: [],
          });
        } catch (e) {
          return reply({ type: 'BACKUP_INFO_ERROR', error: e.message });
        }
      case 'CREATE_BACKUP':
        try { await createBackup(); return reply({ type: 'BACKUP_CREATE_RESULT', success: true }); } catch (e) { return fail('BACKUP_CREATE_RESULT', e); }
      case 'DELETE_BACKUP':
        try { await deleteBackup(String(msg.backupId), false); return reply({ type: 'BACKUP_DELETE_RESULT', success: true }); } catch (e) { return fail('BACKUP_DELETE_RESULT', e); }
      case 'RENAME_BACKUP':
        return fail('BACKUP_RENAME_RESULT', 'Renombrar respaldos no está disponible en self-hosted');
      case 'RESTORE_BACKUP':
        try {
          const done = await restoreBackup(String(msg.backupId), true);
          return done ? reply({ type: 'BACKUP_RESTORE_RESULT', success: true }) : fail('BACKUP_RESTORE_RESULT', 'Cancelado');
        } catch (e) { return fail('BACKUP_RESTORE_RESULT', e); }
      case 'UPDATE_PROJECT_NAME':
        try { const name = await renameProject(String(msg.name || '')); return reply({ type: 'PROJECT_NAME_UPDATE_RESULT', success: true, name }); } catch (e) { return fail('PROJECT_NAME_UPDATE_RESULT', e); }
      case 'DELETE_PROJECT':
        try {
          const done = await deleteProject();
          return done ? reply({ type: 'DELETE_PROJECT_RESULT', success: true }) : fail('DELETE_PROJECT_RESULT', 'Cancelado');
        } catch (e) { return fail('DELETE_PROJECT_RESULT', e); }
      case 'REQUEST_USER_INFO':
        return reply({ type: 'USER_INFO', userId: `owner:${me.email}`, email: me.email, name: 'Owner', preferredLocale: locale() });
      case 'UPDATE_PREFERRED_LOCALE':
        if (typeof msg.locale === 'string') localStorage.setItem('mp-locale', msg.locale);
        return;
      case 'REQUEST_INSTANCE_INFO':
        return reply({ type: 'INSTANCE_INFO', currentInstanceType: 'shared', planName: 'Self-hosted', isPartnerOrg: false, computeCredits: 0, currentOrgComputeCost: 0, instanceTypes: [], projects: [] });
      case 'REQUEST_INSTANCE_TYPE_CHANGE':
        return reply({ type: 'INSTANCE_TYPE_CHANGE_RESULT', success: false, error: 'No disponible en self-hosted' });
      case 'UPDATE_PROJECT_VERSION':
        return reply({ type: 'VERSION_UPDATE_RESULT', success: false, error: 'Actualiza con: insforge-mp upgrade' });
      case 'REQUEST_USER_API_KEY':
        return reply({ type: 'USER_API_KEY_ERROR', error: 'Usa la API key de la pestaña Conexión' });
      case 'REQUEST_MODEL_CREDITS':
        return reply({ type: 'MODEL_CREDITS_ERROR', error: 'No disponible en self-hosted' });
      case 'REQUEST_PROJECT_METRICS':
        return reply({ type: 'PROJECT_METRICS_ERROR', error: 'No disponible en self-hosted' });
      default:
        return; // route changes, upgrade dialogs, etc.: nothing to do
    }
  } catch (e) {
    console.warn('bridge error', msg.type, e);
  }
});

// ------------------------------------------------------------------ events
$('#login-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const f = new FormData(e.target);
  $('#login-error').hidden = true;
  try {
    const r = await api('POST', '/api/login', { email: f.get('email'), password: f.get('password') });
    me = { email: r.email };
    $('#me').textContent = r.email;
    me = await api('GET', '/api/me');
    e.target.reset();
    route();
  } catch (err) {
    $('#login-error').textContent = err.message;
    $('#login-error').hidden = false;
  }
});

$('#logout').addEventListener('click', async () => {
  await api('POST', '/api/logout').catch(() => {});
  me = null;
  location.hash = '#/';
  show('login');
});

const slugify = (s) =>
  s.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').replace(/^[^a-z]+/, '').slice(0, 31);
let slugTouched = false;
function updateNewUrl() {
  $('#new-url').textContent = me ? `${me.scheme}://${$('#new-slug').value || '…'}.${me.baseHost}` : '';
}
$('#new-project').addEventListener('click', () => {
  slugTouched = false;
  $('#new-form').reset();
  $('#new-error').hidden = true;
  updateNewUrl();
  $('#dlg-new').showModal();
});
$('#new-name').addEventListener('input', () => {
  if (!slugTouched) $('#new-slug').value = slugify($('#new-name').value);
  updateNewUrl();
});
$('#new-slug').addEventListener('input', () => {
  slugTouched = true;
  updateNewUrl();
});
$('#new-cancel').addEventListener('click', () => $('#dlg-new').close());
$('#new-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const slug = $('#new-slug').value.trim();
  const name = $('#new-name').value.trim();
  $('#new-error').hidden = true;
  $('#new-submit').disabled = true;
  try {
    $('#dlg-new').close();
    await busy('Creando proyecto… (base de datos, keys y migraciones, ~20 s)', () => api('POST', '/api/projects', { slug, name }));
    toast('Proyecto creado');
    location.hash = `#/p/${slug}`;
  } catch (err) {
    $('#new-error').textContent = err.message;
    $('#new-error').hidden = false;
    $('#dlg-new').showModal();
  } finally {
    $('#new-submit').disabled = false;
  }
});

$('#backup-create').addEventListener('click', async () => {
  try {
    await createBackup();
    toast('Respaldo creado');
    loadBackups();
  } catch (e) {
    toast(e.message, true);
  }
});
$('#log-refresh').addEventListener('click', loadLogs);
$('#log-component').addEventListener('change', loadLogs);
$('#rename-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  try {
    await renameProject($('#rename-input').value);
    toast('Nombre actualizado');
  } catch (err) {
    toast(err.message, true);
  }
});
for (const b of document.querySelectorAll('[data-action]')) {
  b.addEventListener('click', async () => {
    const action = b.dataset.action;
    if (action === 'stop' && !(await confirmDialog({ title: 'Detener proyecto', text: 'La API y el dashboard dejarán de responder hasta que lo inicies.', okLabel: 'Detener' }))) return;
    try {
      await busy({ start: 'Iniciando…', stop: 'Deteniendo…', restart: 'Reiniciando…' }[action], () => api('POST', `/api/projects/${current.slug}/${action}`));
      toast('Listo');
      const slug = current.slug;
      current = null;
      openProject(slug, 'settings');
    } catch (e) {
      toast(e.message, true);
    }
  });
}
$('#delete-project').addEventListener('click', () => deleteProject().catch((e) => toast(e.message, true)));

window.addEventListener('hashchange', route);
route();
