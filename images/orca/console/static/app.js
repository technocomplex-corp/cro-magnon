'use strict';
// Orca Console. Every value from the server is put in the page with textContent,
// never as HTML.

const $ = (sel) => document.querySelector(sel);

function h(tag, attrs, ...children) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v == null || v === false) continue;
    if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'class') el.className = v;
    else el.setAttribute(k, v === true ? '' : v);
  }
  for (const c of children.flat()) {
    if (c == null || c === false) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}

async function api(path, body) {
  const opts = body === undefined ? {} : {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
  };
  try {
    const r = await fetch(path, opts);
    const data = await r.json().catch(() => ({ ok: false, error: `Invalid answer (HTTP ${r.status})` }));
    if (!r.ok && data.ok !== false) return { ok: false, error: `HTTP ${r.status}` };
    return data;
  } catch (e) {
    return { ok: false, error: 'Console unreachable. Check the connection.' };
  }
}

let toastTimer;
function toast(msg) {
  const t = $('#toast');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove('show'), 1800);
}

async function copy(text) {
  try {
    await navigator.clipboard.writeText(text);
    toast('Copied');
  } catch {
    toast('Cannot copy: select the text');
  }
}

const fmtDate = new Intl.DateTimeFormat('en-GB', { dateStyle: 'medium', timeStyle: 'short' });
function ago(ms) {
  const s = Math.round((Date.now() - ms) / 1000);
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.round(s / 60)} min ago`;
  if (s < 86400) return `${Math.round(s / 3600)} h ago`;
  if (s < 30 * 86400) return `${Math.round(s / 86400)} d ago`;
  return `on ${fmtDate.format(ms)}`;
}

// --- pairing -------------------------------------------------------------------

let target = 'desktop';
let lastLink = null;

for (const btn of document.querySelectorAll('.target')) {
  btn.addEventListener('click', () => {
    target = btn.dataset.target;
    for (const b of document.querySelectorAll('.target')) b.setAttribute('aria-checked', String(b === btn));
    const box = $('#link');
    box.hidden = true;
    box.replaceChildren();
  });
}

$('#create').addEventListener('click', () => createLink(false));

async function createLink(rotate) {
  const btn = $('#create');
  btn.disabled = true;
  btn.textContent = 'Creating…';
  const d = await api('/api/pair', { target, rotate });
  btn.disabled = false;
  btn.textContent = 'Create the link';
  const box = $('#link');
  box.hidden = false;
  if (!d.ok) {
    box.replaceChildren(h('div', { class: 'result' }, h('div', { class: 'error' }, d.error || 'Failed.')));
    return;
  }
  lastLink = d.link;
  renderLink(d.link);
  loadDevices();
}

function renderLink(link) {
  const steps = {
    desktop: [
      "In the Orca app: Settings → Remote Orca Servers → Add Server.",
      'Paste the link below, name the server, confirm.',
    ],
    browser: [
      h('span', {}, 'Open ', h('a', { href: link.openUrl, target: '_blank', rel: 'noopener noreferrer' }, link.openUrl), '.'),
      'Paste the link below into the field “Pairing URL or code”, then Connect.',
    ],
    mobile: [
      "In Orca Mobile: Pair, then scan the QR code (or paste the link).",
      'The phone must be on the local network or the VPN.',
    ],
  }[link.target];

  const children = [
    h('ol', { class: 'steps' }, steps.map((s) => h('li', {}, s))),
  ];
  if (link.qrSvg) {
    const src = 'data:image/svg+xml;base64,' + btoa(link.qrSvg);
    children.push(h('div', { class: 'qr' }, h('img', { src, alt: "Pairing QR code for Orca Mobile" })));
  }
  children.push(
    h('div', { class: 'linkbox' },
      h('output', { class: 'mono', 'aria-label': 'Pairing link' }, link.pairingUrl),
      h('button', { class: 'primary', onclick: () => copy(link.pairingUrl) }, 'Copy')),
    h('p', { class: 'note' },
      `Endpoint: ${link.endpoint || '?'}. `,
      'This link gives full access to the server: treat it as a password. ',
      "It stays valid until used; “New link” invalidates it."),
    h('div', { class: 'actions' },
      h('button', { class: 'small', onclick: () => createLink(true) }, 'New link'),
      h('button', { class: 'ghost small', onclick: hideLink }, 'Hide')),
  );
  $('#link').replaceChildren(h('div', { class: 'result' }, children));
}

function hideLink() {
  lastLink = null;
  const box = $('#link');
  box.hidden = true;
  box.replaceChildren();
}

// --- devices -------------------------------------------------------------------

const SCOPES = { runtime: 'App / browser', mobile: 'Orca Mobile' };

async function loadDevices(state) {
  const d = state || await api('/api/state').then((s) => (s.ok ? s.devices : s));
  renderDevices(d);
}

function renderDevices(d) {
  const box = $('#devices');
  if (!d.ok) {
    box.replaceChildren(h('div', { class: 'error' }, d.error || 'List unavailable.'));
    return;
  }
  if (!d.devices.length) {
    box.replaceChildren(h('p', { class: 'muted' }, 'No paired device.'));
    return;
  }
  box.replaceChildren(h('ul', { class: 'devices' }, d.devices.map(deviceRow)));
}

function deviceRow(dev) {
  const pending = !dev.lastSeenAt;
  const label = dev.name || dev.deviceId;
  const li = h('li', {});
  const who = h('div', { class: 'who' },
    h('div', { class: 'name' }, label, ' ',
      pending ? h('span', { class: 'pill off' }, 'link not used') : null),
    h('div', { class: 'sub' },
      SCOPES[dev.scope] || dev.scope || '—',
      ' · ', pending ? 'never connected' : `seen ${ago(dev.lastSeenAt)}`,
      dev.pairedAt ? ` · created on ${fmtDate.format(dev.pairedAt)}` : ''),
    h('div', { class: 'sub mono' }, dev.deviceId));

  const showButton = () => li.replaceChildren(who,
    h('button', { class: 'small', onclick: showConfirm }, 'Revoke'));
  const showConfirm = () => li.replaceChildren(who,
    h('div', { class: 'confirm' },
      h('span', {}, pending ? 'Invalidate this link?' : 'Disconnect this device? It will have to be paired again.'),
      h('button', { class: 'small', onclick: showButton }, 'Cancel'),
      h('button', { class: 'small danger', onclick: doRevoke }, 'Revoke')));
  async function doRevoke(ev) {
    ev.target.disabled = true;
    const r = await api('/api/devices/revoke', { deviceId: dev.deviceId });
    if (!r.ok) {
      li.replaceChildren(who, h('div', { class: 'error' }, r.error || 'Revocation failed.'));
      return;
    }
    toast(`${label} revoked`);
    if (lastLink && pending) hideLink();
    loadDevices();
  }
  showButton();
  return li;
}

$('#refresh').addEventListener('click', () => loadAll());

// --- GitHub ----------------------------------------------------------------------

let ghPoll;

function renderGithub(g, flow) {
  const box = $('#github');
  if (!g.installed) {
    box.replaceChildren(h('div', { class: 'error' }, 'gh is not available in this image.'));
    return;
  }
  if (flow && (flow.status === 'starting' || flow.status === 'waiting')) {
    box.replaceChildren(renderFlow(flow));
    return;
  }
  const parts = [];
  if (g.authenticated) {
    parts.push(h('div', { class: 'status' },
      h('span', { class: 'pill ok' }, 'connected'),
      h('span', { class: 'grow' }, h('strong', {}, g.login || '?'),
        g.scopes ? h('span', { class: 'muted' }, ` · ${g.scopes}`) : null),
      g.fromEnv ? null : h('button', { class: 'small', onclick: logout }, 'Disconnect')));
  } else if (g.login) {
    parts.push(h('div', { class: 'status' },
      h('span', { class: 'pill bad' }, 'error'),
      h('span', { class: 'grow' }, `The token of ${g.login} no longer works.`)));
  } else {
    parts.push(h('div', { class: 'status' },
      h('span', { class: 'pill off' }, 'not connected'),
      h('span', { class: 'grow muted' }, 'The agents can use public repositories only.')));
  }
  if (g.fromEnv) {
    parts.push(h('p', { class: 'warn' },
      "This account comes from the GH_TOKEN variable of the environment: it takes precedence over anything ",
      "the console would store. To change it, change GH_TOKEN in the deployment's environment."));
  } else {
    if (flow && flow.status === 'error') parts.push(h('div', { class: 'error' }, flow.error || 'Failed.'));
    if (!g.authenticated || !g.login) {
      parts.push(h('div', { class: 'actions' },
        h('button', { class: 'primary', onclick: startLogin }, 'Sign in with GitHub')));
    }
    parts.push(h('details', {},
      h('summary', {}, 'Use a token instead (fine-grained, narrower)'),
      h('form', { class: 'tokenrow', onsubmit: saveToken },
        h('input', { id: 'tok', type: 'password', placeholder: 'github_pat_…', autocomplete: 'off', 'aria-label': 'GitHub token' }),
        h('button', { type: 'submit' }, 'Save'))));
  }
  box.replaceChildren(...parts);
}

function renderFlow(flow) {
  if (flow.status === 'starting') {
    return h('div', { class: 'status' }, h('span', { class: 'muted grow' }, 'Starting…'),
      h('button', { class: 'small ghost', onclick: cancelLogin }, 'Cancel'));
  }
  return h('div', { class: 'result', style: null },
    h('ol', { class: 'steps' },
      h('li', {}, 'Open ', h('a', { href: flow.url, target: '_blank', rel: 'noopener noreferrer' }, flow.url), '.'),
      h('li', {}, 'Enter this code and authorize GitHub CLI:')),
    h('div', { class: 'status' },
      h('span', { class: 'code-big mono grow' }, flow.code),
      h('button', { onclick: () => copy(flow.code) }, 'Copy')),
    h('div', { class: 'status' },
      h('span', { class: 'muted grow' }, 'Waiting for your authorization…'),
      h('button', { class: 'small ghost', onclick: cancelLogin }, 'Cancel')));
}

async function startLogin() {
  const d = await api('/api/github/login', {});
  if (!d.ok) return toast(d.error || 'Failed');
  pollLogin();
}

async function pollLogin() {
  clearTimeout(ghPoll);
  const flow = await api('/api/github/login');
  if (flow.status === 'starting' || flow.status === 'waiting') {
    renderGithub({ installed: true }, flow);
    ghPoll = setTimeout(pollLogin, 2000);
    return;
  }
  if (flow.status === 'done') toast('GitHub connected');
  loadAll(flow);
}

async function cancelLogin() {
  clearTimeout(ghPoll);
  await api('/api/github/login/cancel', {});
  loadAll();
}

async function saveToken(ev) {
  ev.preventDefault();
  const input = $('#tok');
  const token = input.value.trim();
  if (!token) return;
  input.value = '';
  const d = await api('/api/github/token', { token });
  toast(d.ok ? 'Token saved' : (d.error || 'Token refused'));
  loadAll();
}

async function logout() {
  if (!confirm('Disconnect GitHub? The token will be revoked and the agents will lose access to private repositories.')) return;
  const d = await api('/api/github/logout', {});
  toast(d.ok ? 'GitHub disconnected' : (d.error || 'Failed'));
  loadAll();
}

// --- SSH -------------------------------------------------------------------------

function renderSsh(s) {
  const box = $('#ssh');
  if (!s.present) {
    box.replaceChildren(h('p', { class: 'warn' }, "No key found. It is created when the runtime starts."));
    return;
  }
  box.replaceChildren(
    h('div', { class: 'linkbox' },
      h('output', { class: 'mono', 'aria-label': 'SSH public key' }, s.publicKey),
      h('button', { onclick: () => copy(s.publicKey) }, 'Copy')),
    h('p', { class: 'note' },
      s.fingerprint ? `Empreinte ${s.fingerprint}. ` : '',
      'GitHub: ', h('a', { href: 'https://github.com/settings/ssh/new', target: '_blank', rel: 'noopener noreferrer' }, 'Settings → SSH keys'),
      ', or a deploy key per repository.'));
}

// --- Claude Code -----------------------------------------------------------------

function renderClaude(c) {
  const box = $('#claude');
  const v = (x) => x || 'unknown version';
  if (!c.installed) {
    box.replaceChildren(h('div', { class: 'status' },
      h('span', { class: 'pill off' }, 'not found'),
      h('span', { class: 'grow muted' }, "No executable claude on the agents' PATH. ",
        c.pinnedPresent
          ? ['The image\'s binary (', h('code', {}, c.pinnedPath), ') exists but is not executable.']
          : "The image was probably built without Claude Code (empty CLAUDE_CODE_VERSION).")));
    return;
  }
  if (!c.override) {
    box.replaceChildren(h('div', { class: 'status' },
      h('span', { class: 'pill ok' }, "image's version"),
      h('span', { class: 'grow' }, h('strong', {}, v(c.version)),
        h('span', { class: 'muted' }, ` · ${c.path}`))));
    return;
  }
  box.replaceChildren(
    h('div', { class: 'status' },
      h('span', { class: 'pill warn' }, 'overridden'),
      h('span', { class: 'grow' }, h('strong', {}, v(c.version)),
        h('span', { class: 'muted' }, ` · ${c.path}`))),
    h('p', { class: 'note' },
      c.pinnedVersion
        ? `This binary takes precedence over the image's (${c.pinnedVersion}, ${c.pinnedPath}), which is pinned and verified. `
        : "This binary is not the image's. ",
      'To go back to the image\'s version, delete ', h('code', {}, c.path), '.'));
}

// --- agents ----------------------------------------------------------------------

const ACTION_WORDS = { install: 'Installing', update: 'Updating', remove: 'Removing' };
let agentsPoll;
let agentsState = null;

async function loadAgents(refresh) {
  const d = await api(refresh ? '/api/agents?refresh=1' : '/api/agents');
  if (!d.ok) {
    $('#agents').replaceChildren(h('div', { class: 'error' }, d.error || 'Agents unavailable.'));
    return;
  }
  agentsState = d;
  renderAgents();
  renderJob(d.job);
}

function jobRunning() {
  return agentsState && agentsState.job && agentsState.job.status === 'running';
}

function renderAgents() {
  const d = agentsState;
  const rows = d.agents.map(agentRow);
  const node = d.node.installed
    ? h('p', { class: 'note' }, `Node.js ${d.node.version || ''} in ~/.local/share/node (installed with Gemini CLI).`)
    : null;
  $('#agents').replaceChildren(h('ul', { class: 'agents' }, rows), node);
}

function agentRow(a) {
  const busy = jobRunning();
  const au = a.autoUpdate || {};
  const auPill = { off: 'ok', on: 'bad' }[au.state] || 'warn';
  const li = h('li', {});
  const info = [
    h('div', { class: 'status' },
      h('span', { class: 'name grow' }, a.name),
      a.installed
        ? h('span', { class: 'pill ok' }, `installed ${a.version || '(unknown version)'}`)
        : h('span', { class: 'pill off' }, 'not installed'),
      a.signedIn ? h('span', { class: 'pill ok' }, 'signed in') : h('span', { class: 'pill off' }, 'not signed in')),
    h('div', { class: 'sub' },
      'Latest: ', a.latest ? h('strong', {}, a.latest) : `unknown (${a.latestError || '?'})`,
      a.installed && a.latest && a.version && a.version !== a.latest ? ' · an update is available' : '',
      ' · automatic update ', h('span', { class: `pill ${auPill}` }, au.state || '?'),
      au.detail ? ` ${au.detail}` : ''),
    a.installed && !a.signedIn ? h('div', { class: 'sub' }, `Sign in: ${a.signIn}`) : null,
  ];
  const version = h('input', {
    type: 'text', placeholder: a.latest ? `latest (${a.latest})` : 'latest', autocomplete: 'off',
    'aria-label': `${a.name} version`, spellcheck: 'false',
  });
  const run = (action) => runAgent(a, action, version.value.trim());
  const showButtons = () => li.replaceChildren(...info, h('div', { class: 'run' },
    version,
    a.installed
      ? h('button', { class: 'small primary', disabled: busy, onclick: () => run('update') }, 'Update')
      : h('button', { class: 'small primary', disabled: busy, onclick: () => run('install') }, 'Install'),
    a.installed ? h('button', { class: 'small', disabled: busy, onclick: showConfirm }, 'Remove') : null));
  const showConfirm = () => {
    const purge = h('input', { type: 'checkbox', id: `purge-${a.id}` });
    li.replaceChildren(...info, h('div', { class: 'confirm' },
      h('span', {}, `Remove ${a.name}'s program?`),
      h('label', { for: `purge-${a.id}` }, purge, ` also delete its login and history (${a.data.join(', ')})`),
      h('button', { class: 'small', onclick: showButtons }, 'Cancel'),
      h('button', { class: 'small danger', onclick: () => runAgent(a, 'remove', '', purge.checked) }, 'Remove')));
  };
  showButtons();
  return li;
}

async function runAgent(a, action, version, purge) {
  const d = await api('/api/agents/run', { agent: a.id, action, version, purge: !!purge });
  if (!d.ok) return toast(d.error || 'Failed');
  agentsState.job = d;
  renderAgents();
  renderJob(d);
}

function renderJob(job) {
  clearTimeout(agentsPoll);
  const box = $('#agents-job');
  if (!job || job.status === 'idle') {
    box.hidden = true;
    box.replaceChildren();
    return;
  }
  const name = (agentsState.agents.find((a) => a.id === job.agent) || {}).name || job.agent;
  const what = `${ACTION_WORDS[job.action] || job.action} ${name}${job.version ? ` ${job.version}` : ''}`;
  const head = {
    running: h('div', { class: 'status' }, h('span', { class: 'pill warn' }, 'running'), h('span', { class: 'grow' }, `${what}…`)),
    done: h('div', { class: 'status' }, h('span', { class: 'pill ok' }, 'done'), h('span', { class: 'grow' }, what)),
    error: h('div', { class: 'error' }, `${what}: ${job.error || 'failed'}`),
  }[job.status];
  box.hidden = false;
  const log = h('pre', { class: 'joblog mono' }, (job.log || []).join('\n'));
  box.replaceChildren(h('div', { class: 'result' }, head, log));
  log.scrollTop = log.scrollHeight;
  if (job.status === 'running') agentsPoll = setTimeout(pollJob, 2000);
}

async function pollJob() {
  const job = await api('/api/agents/job');
  if (!job.ok) return renderJob(agentsState.job);
  const was = agentsState.job && agentsState.job.status;
  agentsState.job = job;
  if (job.status !== 'running' && was === 'running') {
    toast(job.status === 'done' ? 'Done' : 'Failed');
    loadAgents();
    loadAll();
    return;
  }
  renderJob(job);
}

$('#agents-refresh').addEventListener('click', () => loadAgents(true));

// --- load ------------------------------------------------------------------------

async function loadAll(flow) {
  const s = await api('/api/state');
  if (!s.ok) {
    const err = h('div', { class: 'error' }, s.error || 'Console unavailable.');
    for (const id of ['#devices', '#github', '#ssh', '#claude']) $(id).replaceChildren(err.cloneNode(true));
    return;
  }
  $('#meta').textContent = [s.orcaVersion ? `Orca ${s.orcaVersion}` : null, s.user].filter(Boolean).join(' · ');
  if (s.pairingAddress) $('#t-desktop').textContent = `local network · ${s.pairingAddress}`;
  if (s.publicAddress) $('#t-browser').textContent = s.publicAddress.replace(/^https?:\/\//, '');
  renderDevices(s.devices);
  const f = flow || s.githubLogin;
  renderGithub(s.github, f);
  if (f && (f.status === 'starting' || f.status === 'waiting')) ghPoll = setTimeout(pollLogin, 2000);
  renderSsh(s.ssh);
  renderClaude(s.claude);
}

loadAll();
loadAgents();
