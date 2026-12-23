'use strict';

const $ = (id) => document.getElementById(id);

let CONFIG = { stages: [], stageOrder: [] };
let activeStage = 'config';
let session = null;   // { id, es }
let consoleBuf = '';

// ---------------------------------------------------------------- utilities

async function api(path, opts = {}) {
  const res = await fetch(path, {
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    ...opts,
  });
  if (res.status === 401) { showLogin(); throw new Error('unauthorized'); }
  if (!res.ok) throw new Error(await res.text());
  const ct = res.headers.get('content-type') || '';
  return ct.includes('json') ? res.json() : res.text();
}

// Scripts colour their output via OCR_* escape codes and run under a real PTY,
// so ANSI sequences arrive even with NO_COLOR set. Strip them for display.
const ANSI = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
const stripAnsi = (s) => s.replace(ANSI, '').replace(/\r(?!\n)/g, '\n');

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

// Render the markdown links the reports emit, e.g. [#123](https://...).
function renderLinks(md) {
  if (!md || md === '—') return '';
  return esc(md).replace(/\[([^\]]+)\]\((https?:[^)]+)\)/g,
    (_, text, href) => `<a href="${href}" target="_blank" rel="noopener">${text}</a>`);
}

// ------------------------------------------------------------------- login

function showLogin() {
  $('login').hidden = false;
  $('app').hidden = true;
}

$('login-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const err = $('login-error');
  err.hidden = true;
  try {
    // Trim here too: the token is copied out of a terminal and a trailing
    // newline is the usual reason a correct token appears to be rejected.
    const token = $('token').value.trim();
    const res = await fetch('/api/login', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token }),
    });
    if (res.status === 401) throw new Error('Invalid token.');
    if (!res.ok) throw new Error(`Sign-in failed (HTTP ${res.status}).`);
    $('token').value = '';
    await boot();
  } catch (e) {
    err.textContent = e.message || 'Sign-in failed.';
    err.hidden = false;
  }
});

// -------------------------------------------------------------------- boot

async function boot() {
  CONFIG = await api('/api/config');
  $('login').hidden = true;
  $('app').hidden = false;

  const versions = await api('/api/versions');
  $('versions').innerHTML = versions.map((v) => `<option value="${esc(v)}">`).join('');
  if (!$('version').value && versions.length) $('version').value = versions[0];

  renderTabs();
  await refreshStatus();
}

function renderTabs() {
  $('tabs').innerHTML = CONFIG.stages
    .map((s) => `<button data-stage="${esc(s.name)}" class="${s.name === activeStage ? 'active' : ''}">${esc(s.name)}</button>`)
    .join('');
  $('tabs').querySelectorAll('button').forEach((b) => {
    b.onclick = () => { activeStage = b.dataset.stage; renderTabs(); refreshStatus(); };
  });
}

// ------------------------------------------------------------------ status

async function refreshStatus() {
  const version = $('version').value.trim();
  const stage = CONFIG.stages.find((s) => s.name === activeStage) || { steps: [] };

  let statuses = [];
  if (/^\d+\.\d+\.\d+$/.test(version)) {
    try {
      const all = await api(`/api/status?version=${encodeURIComponent(version)}`);
      statuses = all.find((s) => s.stage === activeStage) || {};
    } catch { /* no reports yet */ }
  }
  const byId = Object.fromEntries((statuses.steps || []).map((s) => [s.id, s]));

  const localCount = stage.steps.filter((s) => s.localOnly).length;
  const note = $('stage-note');
  if (localCount) {
    note.hidden = false;
    note.textContent = `${localCount} step(s) in this stage reach gitlab.cee.redhat.com, which this cluster cannot resolve. Run those from your laptop; they are greyed out below.`;
  } else {
    note.hidden = true;
  }

  const tbody = $('steps').querySelector('tbody');
  if (!stage.steps.length) {
    tbody.innerHTML = `<tr><td colspan="5" class="muted">This stage has no step list — use the stage buttons above.</td></tr>`;
  } else {
    tbody.innerHTML = stage.steps.map((step) => {
      const st = byId[step.id] || {};
      const status = st.status || 'UNKNOWN';
      const tags = (step.localOnly ? `<span class="tag" title="${esc(step.localOnly)}">local only</span>` : '')
                 + (step.manual ? `<span class="tag" title="${esc(step.manual)}">manual</span>` : '');
      const links = renderLinks(st.links);
      return `<tr class="${step.localOnly ? 'local-only' : ''}">
        <td class="mono">${esc(step.id)}</td>
        <td>${esc(step.title)}${tags}</td>
        <td><span class="status ${esc(status)}">${esc(status)}</span></td>
        <td class="details">${esc(st.details || '')}${links ? `<div>${links}</div>` : ''}</td>
        <td>
          <button class="ghost small" data-verify="${esc(step.id)}">Verify</button>
          ${step.localOnly ? '' : `<button class="danger small" data-execute="${esc(step.id)}">Execute</button>`}
        </td>
      </tr>`;
    }).join('');
  }

  tbody.querySelectorAll('[data-verify]').forEach((b) => {
    b.onclick = () => run({ command: 'verify', stage: activeStage, step: b.dataset.verify });
  });
  tbody.querySelectorAll('[data-execute]').forEach((b) => {
    b.onclick = () => run({ command: 'execute', stage: activeStage, step: b.dataset.execute });
  });

  $('report-line').textContent = statuses.reportName
    ? `Latest report: ${statuses.reportName}`
    : 'No report yet for this version and stage.';

  // run mode refuses production-release and base-image-update
  $('run-through').disabled = !CONFIG.stageOrder.includes(activeStage) || activeStage === 'production-release';
}

$('refresh').onclick = refreshStatus;
$('version').onchange = refreshStatus;

// --------------------------------------------------------------- execution

$('verify-stage').onclick   = () => run({ command: 'verify', stage: activeStage });
$('verify-all').onclick     = () => run({ command: 'verify' });
$('execute-stage').onclick  = () => run({ command: 'execute', stage: activeStage });
$('run-through').onclick    = () => run({ command: 'run', through: activeStage });

async function run(req) {
  if (session) { alert('A run is already in progress. Cancel it or wait for it to finish.'); return; }

  const version = $('version').value.trim();
  if (!/^\d+\.\d+\.\d+$/.test(version)) { alert('Enter a release version like 1.24.5'); return; }

  consoleBuf = '';
  $('console').textContent = '';
  hidePrompt();
  setStatus('running', `${req.command} ${version}${req.stage ? ' ' + req.stage : ''}${req.step ? ' ' + req.step : ''}`);

  let started;
  try {
    started = await api('/api/run', { method: 'POST', body: JSON.stringify({ ...req, version }) });
  } catch (e) {
    setStatus('fail', 'failed to start');
    appendConsole(`\nCould not start: ${e.message}\n`);
    return;
  }

  session = { id: started.id };
  $('cancel').hidden = false;
  appendConsole(`$ one-click-release.sh ${started.args.join(' ')}\n\n`);

  const es = new EventSource(`/api/stream?id=${encodeURIComponent(started.id)}`);
  session.es = es;

  es.onmessage = (m) => {
    const ev = JSON.parse(m.data);
    if (ev.type === 'out') {
      appendConsole(stripAnsi(ev.data));
      detectPrompt();
    } else if (ev.type === 'exit') {
      finish(ev.code);
    }
  };
  es.onerror = () => { if (session) finish(-1, 'connection lost'); };
}

function finish(code, why) {
  if (session?.es) session.es.close();
  session = null;
  $('cancel').hidden = true;
  hidePrompt();
  if (why) appendConsole(`\n[${why}]\n`);
  if (code === 0)       setStatus('ok', 'completed');
  else if (code === 10) setStatus('fail', 'blocked — a step needs action');
  else                  setStatus('fail', `exited ${code}`);
  refreshStatus();
}

$('cancel').onclick = async () => {
  if (!session) return;
  await api(`/api/cancel?id=${encodeURIComponent(session.id)}`, { method: 'POST' });
};

function setStatus(kind, text) {
  const el = $('console-status');
  el.className = `badge ${kind}`;
  el.textContent = text;
}

function appendConsole(text) {
  consoleBuf += text;
  const el = $('console');
  const atBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
  el.textContent = consoleBuf;
  if (atBottom) el.scrollTop = el.scrollHeight;
}

// ----------------------------------------------------------------- prompts
//
// The scripts prompt on a TTY rather than exposing a machine interface, so the
// UI recognises the prompt shapes and offers buttons. Nothing is auto-answered:
// every one of these still needs a human click.

function detectPrompt() {
  const tail = consoleBuf.slice(-800);
  if (!/[:>]\s*$/.test(tail)) { hidePrompt(); return; }

  // Production gate — deliberately two clicks, not one.
  let m = tail.match(/Type exactly:\s*(start production-release [^\s\n]+)\s*\n?>\s*$/);
  if (m) return showPrompt(`Production release gate\n\n${m[1]}`, [
    { label: 'Approve production release', cls: 'danger', confirm: 'Click again to confirm', send: m[1] },
  ]);

  // Per-step approval phrase from ocr_confirm_action.
  m = tail.match(/Type exactly:\s*(execute [^\n]+?)\s*\n?>\s*$/);
  if (m) return showPrompt(`Approval required\n\n${m[1]}`, [
    { label: 'Approve', cls: 'danger', send: m[1] },
  ]);

  // Blocked-step prompt from stage-runner.sh (lines 62, 77, 328, 437). This is
  // the one you meet most often, so it gets explicit buttons rather than a box.
  m = tail.match(/Type "s" to skip this (step|check) and proceed, or press Enter to (stop|abort):\s*$/);
  if (m) {
    const stopWord = m[2] === 'abort' ? 'Abort' : 'Stop';
    return showPrompt(lastLine(tail), [
      { label: `Skip this ${m[1]}`, cls: 'ghost', send: 's' },
      { label: stopWord, cls: '', send: '' },
    ]);
  }

  // yes/no confirmations.
  if (/\(yes\/no\):\s*$/.test(tail)) {
    return showPrompt(lastLine(tail), [
      { label: 'Yes', cls: 'danger', send: 'yes' },
      { label: 'No', cls: 'ghost', send: 'no' },
    ]);
  }

  // Release date.
  if (/release date \(YYYY-MM-DD\):\s*$/.test(tail)) {
    return showPrompt(lastLine(tail), [], { type: 'date', label: 'Submit date' });
  }

  // Prompt offering a default in brackets — e.g. the snapshot prompts.
  m = tail.match(/([^\n]*?)\[([^\]\n]+)\]:\s*$/);
  if (m) {
    return showPrompt(lastLine(tail), [
      { label: `Use ${m[2]}`, cls: '', send: '' },   // bare newline accepts the default
    ], { type: 'text', label: 'Use this value instead' });
  }

  // base-image-update rewrite confirmation.
  if (/Type yes to rewrite[\s\S]*>\s*$/.test(tail)) {
    return showPrompt('Rewrite mismatched image names for this run?', [
      { label: 'Yes, rewrite', cls: 'danger', send: 'yes' },
      { label: 'Leave unchanged', cls: 'ghost', send: '' },
    ]);
  }

  // Anything else that ends in a prompt: free text.
  if (/[^\n]{3,}:\s*$/.test(tail)) {
    return showPrompt(lastLine(tail), [], { type: 'text', label: 'Send' });
  }

  hidePrompt();
}

const lastLine = (s) => (s.split('\n').filter((l) => l.trim()).pop() || '').trim();

function showPrompt(text, buttons, input) {
  $('prompt').hidden = false;
  $('prompt-text').textContent = text;

  const box = $('prompt-actions');
  box.innerHTML = '';

  for (const b of buttons) {
    const el = document.createElement('button');
    el.textContent = b.label;
    if (b.cls) el.className = b.cls;
    let armed = !b.confirm;
    el.onclick = () => {
      if (!armed) { armed = true; el.textContent = b.confirm; return; }
      send(b.send);
    };
    box.appendChild(el);
  }

  if (input) {
    const field = document.createElement('input');
    field.type = input.type;
    field.placeholder = input.label;
    const go = document.createElement('button');
    go.textContent = input.label;
    go.className = 'ghost';
    go.onclick = () => send(field.value);
    field.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); send(field.value); } };
    box.append(field, go);
  }
}

function hidePrompt() {
  $('prompt').hidden = true;
  $('prompt-actions').innerHTML = '';
}

async function send(text) {
  if (!session) return;
  hidePrompt();
  await api('/api/input', { method: 'POST', body: JSON.stringify({ id: session.id, text }) });
}

// Try an existing cookie first; fall back to the login form.
boot().catch(showLogin);
