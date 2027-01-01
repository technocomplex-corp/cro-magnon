'use strict';
// Orca Console: the Git accounts page (gitaccounts.py). Uses h, api, toast, copy and loadAll
// from app.js, at call time (this file loads first). Every value from the server is put in the
// page with textContent, never as HTML.

let gitPoll;
let gitState = null;
let addForge = 'github';

const STORES = {
  gh: 'held by gh', glab: 'held by glab', file: 'token kept by the console',
};

function renderGit(g) {
  gitState = g;
  const box = $('#git');
  if (!g) return;
  clearTimeout(gitPoll);
  const parts = [];
  if (g.error) parts.push(h('div', { class: 'error' }, g.error));
  if (g.envToken && g.envToken.length) {
    parts.push(h('p', { class: 'warn' },
      `${g.envToken.join(', ')} is set in the deployment's environment: the CLIs run by the agents use it `,
      'rather than the accounts below. git uses the rules below either way.'));
  }
  const flow = g.login || {};
  if (flow.status === 'starting' || flow.status === 'waiting') {
    parts.push(renderGitFlow(flow));
    gitPoll = setTimeout(pollGitLogin, 2000);
  } else if (flow.status === 'error') {
    parts.push(h('div', { class: 'error' }, flow.error || 'Sign-in failed.'));
  }
  parts.push(h('h3', { class: 'sub-title' }, 'Accounts'), renderAccounts(g));
  parts.push(renderAddAccount(g));
  parts.push(h('h3', { class: 'sub-title' }, 'Rules'), renderRules(g));
  parts.push(h('h3', { class: 'sub-title' }, 'Forge CLIs'), renderClis(g));
  if (g.factoryForge && g.factoryForge.length) {
    parts.push(h('p', { class: 'note' },
      `The factory's forge (${g.factoryForge.join(', ')}) keeps its own account, from the secret store.`));
  }
  box.replaceChildren(...parts);
}

function forgeLabel(g, forge) {
  return (g.forges[forge] || {}).label || forge;
}

function renderAccounts(g) {
  if (!g.accounts.length) return h('p', { class: 'muted' }, 'No account yet.');
  return h('ul', { class: 'devices' }, g.accounts.map((a) => {
    const li = h('li', {});
    const who = h('div', { class: 'who' },
      h('div', { class: 'name' }, a.login, ' ',
        a.bot ? h('span', { class: 'pill warn' }, 'bot') : null, ' ',
        a.adopt ? h('span', { class: 'pill off' }, 'signed in to gh before') : null),
      h('div', { class: 'sub' }, `${forgeLabel(g, a.forge)} · ${a.host} · ${STORES[a.store] || a.store}`,
        a.store === 'file' && (a.forge === 'gitea' || a.forge === 'forgejo')
          ? (a.tea ? ' · tea signed in' : ' · tea not signed in') : ''));
    const rulesFor = g.rules.filter((r) => r.account === a.id).length;
    const showButton = () => li.replaceChildren(who,
      h('button', { class: 'small', onclick: showConfirm }, 'Remove'));
    const showConfirm = () => li.replaceChildren(who,
      h('div', { class: 'confirm' },
        h('span', {}, `Sign ${a.login} out and delete its token` + (rulesFor ? ` and its ${rulesFor} rule(s)?` : '?')),
        h('button', { class: 'small', onclick: showButton }, 'Cancel'),
        h('button', { class: 'small danger', onclick: doRemove }, 'Remove')));
    async function doRemove(ev) {
      ev.target.disabled = true;
      const r = await gitAction('/api/git/account/remove', { id: a.id }, `${a.login} removed`);
      if (!r.ok) li.replaceChildren(who, h('div', { class: 'error' }, r.error || 'Failed.'));
    }
    showButton();
    return li;
  }));
}

function renderAddAccount(g) {
  const forge = g.forges[addForge];
  const host = h('input', { id: 'git-host', value: forge.host, placeholder: forge.host || 'forge.example.com', 'aria-label': 'Host', autocomplete: 'off' });
  const bot = h('input', { id: 'git-bot', type: 'checkbox' });
  const token = h('input', { id: 'git-token', type: 'password', placeholder: 'token', autocomplete: 'off', 'aria-label': 'Token' });
  const values = () => ({ forge: addForge, host: host.value.trim(), bot: bot.checked });
  const select = h('select', { 'aria-label': 'Forge', onchange: (ev) => { addForge = ev.target.value; renderGit(gitState); } },
    Object.entries(g.forges).map(([k, v]) => h('option', { value: k, selected: k === addForge }, v.label)));
  const signIn = forge.device
    ? h('button', { class: 'primary', onclick: async () => {
      const d = await api('/api/git/login', values());
      if (!d.ok) return toast(d.error || 'Failed');
      pollGitLogin();
    } }, 'Sign in with a code')
    : null;
  const hint = {
    github: 'A link and a code; or a token (classic, scopes repo, read:org, gist).',
    gitlab: 'A link and a code (GitLab 17.9 or later; one per host, glab holds it); or a token, with the scopes api and write_repository.',
    gitea: 'A token from Settings → Applications, with repository and user access.',
    forgejo: 'A token from Settings → Applications, with repository and user access.',
  }[addForge];
  return h('details', { open: !g.accounts.length },
    h('summary', {}, 'Add an account'),
    h('div', { class: 'form' },
      h('div', { class: 'tokenrow' }, select, host,
        h('label', { class: 'check' }, bot, ' bot')),
      h('p', { class: 'note' }, hint),
      signIn ? h('div', { class: 'actions' }, signIn) : null,
      h('form', { class: 'tokenrow', onsubmit: async (ev) => {
        ev.preventDefault();
        const t = token.value.trim();
        if (!t) return;
        token.value = '';
        await gitAction('/api/git/token', { ...values(), token: t }, 'Account added');
      } }, token, h('button', { type: 'submit' }, 'Add with the token'))));
}

function renderGitFlow(flow) {
  if (flow.status === 'starting') {
    return h('div', { class: 'status' }, h('span', { class: 'muted grow' }, `Starting the sign-in to ${flow.host}…`),
      h('button', { class: 'small ghost', onclick: cancelGitLogin }, 'Cancel'));
  }
  return h('div', { class: 'result' },
    h('ol', { class: 'steps' },
      h('li', {}, 'Open ', h('a', { href: flow.url, target: '_blank', rel: 'noopener noreferrer' }, flow.url), '.'),
      h('li', {}, 'Sign in with the account to add, enter this code and authorize:')),
    h('div', { class: 'status' },
      h('span', { class: 'code-big mono grow' }, flow.code),
      h('button', { onclick: () => copy(flow.code) }, 'Copy')),
    h('div', { class: 'status' },
      h('span', { class: 'muted grow' }, 'Waiting for your authorization…'),
      h('button', { class: 'small ghost', onclick: cancelGitLogin }, 'Cancel')));
}

async function pollGitLogin() {
  clearTimeout(gitPoll);
  const flow = await api('/api/git/login');
  if (flow.status === 'starting' || flow.status === 'waiting') {
    if (gitState) renderGit({ ...gitState, login: flow });
    return;
  }
  if (flow.status === 'done') toast(`${flow.login} added`);
  loadAll();
}

async function cancelGitLogin() {
  clearTimeout(gitPoll);
  await api('/api/git/login/cancel', {});
  loadAll();
}

function renderRules(g) {
  const rows = g.rules.map((r) => {
    const a = g.accounts.find((x) => x.id === r.account);
    const author = [r.authorName, r.authorEmail ? `<${r.authorEmail}>` : null].filter(Boolean).join(' ');
    return h('li', {},
      h('div', { class: 'who' },
        h('div', { class: 'name mono' }, r.prefix),
        h('div', { class: 'sub' }, '→ ', a ? `${a.login} (${a.host})` : `${r.account} (unknown account)`,
          author ? ` · author ${author}` : '')),
      h('button', { class: 'small', onclick: () => gitAction('/api/git/rule/remove', { prefix: r.prefix }, 'Rule removed') }, 'Remove'));
  });
  const prefix = h('input', { placeholder: 'https://github.com/acme/', 'aria-label': 'URL prefix', autocomplete: 'off' });
  const account = h('select', { 'aria-label': 'Account' },
    g.accounts.map((a) => h('option', { value: a.id }, `${a.login} · ${a.host}`)));
  const name = h('input', { placeholder: 'author name (optional)', 'aria-label': 'Author name', autocomplete: 'off' });
  const email = h('input', { placeholder: 'author email (optional)', 'aria-label': 'Author email', autocomplete: 'off' });
  const form = g.accounts.length
    ? h('form', { class: 'form', onsubmit: async (ev) => {
      ev.preventDefault();
      await gitAction('/api/git/rule', {
        prefix: prefix.value.trim(), account: account.value, authorName: name.value.trim(), authorEmail: email.value.trim(),
      }, 'Rule saved');
    } },
    h('div', { class: 'tokenrow' }, prefix, account),
    h('div', { class: 'tokenrow' }, name, email, h('button', { type: 'submit' }, 'Save the rule')),
    h('p', { class: 'note' }, 'A host (https://github.com/), an organization (https://github.com/acme/) or a repository. ',
      'A host with a rule gets its credentials from these rules only; a host without one, from its CLI\'s active account. The author applies to the commits of repositories whose remote is under the prefix (written with the same case).'))
    : h('p', { class: 'note' }, 'Add an account first.');
  return h('div', {}, rows.length ? h('ul', { class: 'devices' }, rows) : h('p', { class: 'muted' }, 'No rule: git uses no account from this page.'), form);
}

function renderClis(g) {
  return h('ul', { class: 'devices' }, g.clis.map((c) => {
    let status;
    if (c.installed) {
      const current = c.version === c.pinned;
      status = [h('span', { class: `pill ${current ? 'ok' : 'warn'}` }, c.version || 'installed'),
        current ? '' : ` · pinned ${c.pinned}`];
    } else if (c.image) {
      status = [h('span', { class: 'pill off' }, "image's"), ` · pinned ${c.pinned} not installed`];
    } else {
      status = [h('span', { class: 'pill off' }, 'not installed'), ` · pinned ${c.pinned}`];
    }
    return h('li', {},
      h('div', { class: 'who' },
        h('div', { class: 'name' }, c.name, ' ', h('span', { class: 'muted' }, c.label)),
        h('div', { class: 'sub' }, ...status)),
      (!c.installed || c.version !== c.pinned)
        ? h('button', { class: 'small', onclick: (ev) => installCli(ev, c) }, c.installed ? `Update to ${c.pinned}` : 'Install')
        : null,
      c.installed
        ? h('button', { class: 'small ghost', onclick: () => gitAction('/api/git/cli/remove', { name: c.name }, `${c.name} removed`) }, 'Remove')
        : null);
  }));
}

async function installCli(ev, c) {
  ev.target.disabled = true;
  ev.target.textContent = 'Installing…';
  await gitAction('/api/git/cli/install', { name: c.name }, `${c.name} ${c.pinned} installed`);
}

async function gitAction(path, body, done) {
  const d = await api(path, body);
  toast(d.ok ? done : (d.error || 'Failed'));
  loadAll();
  return d;
}
