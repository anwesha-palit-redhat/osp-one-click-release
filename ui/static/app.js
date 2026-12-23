'use strict';

const $ = (id) => document.getElementById(id);

let CONFIG = { stages: [], stageOrder: [] };
let activeStage = 'config';
let session = null;
let consoleBuf = '';
let authed = false;   // set once boot() succeeds

// ---------------------------------------------------------------- utilities

async function api(path, opts = {}) {
  const res = await fetch(path, {
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    ...opts,
  });
  // Only reload once we have been signed in — a 401 on the very first call
  // just means no cookie yet, and reloading on that would loop forever.
  if (res.status === 401) {
    if (authed) location.reload();
    throw new Error('unauthorized');
  }
  if (!res.ok) throw new Error((await res.text()).trim() || `HTTP ${res.status}`);
  const ct = res.headers.get('content-type') || '';
  return ct.includes('json') ? res.json() : res.text();
}

// Scripts colour their output and run under a real PTY, so ANSI sequences
// arrive even with NO_COLOR set. Strip them for display.
const ANSI = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
const stripAnsi = (s) => s.replace(ANSI, '').replace(/\r(?!\n)/g, '\n');

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

function renderLinks(md) {
  if (!md || md === '—') return '';
  return esc(md).replace(/\[([^\]]+)\]\((https?:[^)]+)\)/g,
    (_, text, href) => `<a href="${href}" target="_blank" rel="noopener">${text}</a>`);
}

const isVersion = (v) => /^\d+\.\d+\.\d+$/.test(v);

// base-image-update works on a release branch, so the patch number carries no
// meaning there and 1.23 is accepted. The server pads it to 1.23.0 for the
// script, which still wants X.Y.Z.
const isMinor = (v) => /^\d+\.\d+$/.test(v);
const stageWantsMinorOnly = (stage) => stage === 'base-image-update';
const versionOkFor = (v, stage) =>
  isVersion(v) || (stageWantsMinorOnly(stage) && isMinor(v));

// ------------------------------------------------------------------- theme

function applyTheme(name) {
  document.documentElement.dataset.theme = name;
  // The button names the theme you would switch *to*.
  $('theme').textContent = name === 'dark' ? 'Light' : 'Dark';
  localStorage.setItem('ocr-theme', name);
}

// Saved choice wins; otherwise follow the OS. Applied before first paint of
// the app so there is no flash of the wrong theme.
applyTheme(localStorage.getItem('ocr-theme')
  || (window.matchMedia?.('(prefers-color-scheme: light)').matches ? 'light' : 'dark'));

$('theme').onclick = () =>
  applyTheme(document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark');

// ------------------------------------------------------------------- login

$('login-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const err = $('login-error');
  err.hidden = true;
  try {
    // Trimmed because the token is copied out of a terminal and a trailing
    // newline is the usual reason a correct token appears to be rejected.
    const token = $('token').value.trim();
    const res = await fetch('/api/login', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token }),
    });
    if (res.status === 401) throw new Error('That token was not accepted.');
    if (!res.ok) throw new Error(`Sign-in failed (HTTP ${res.status}).`);
    await boot();
  } catch (e2) {
    err.textContent = e2.message || 'Sign-in failed.';
    err.hidden = false;
  }
});

// -------------------------------------------------------------------- boot

async function boot() {
  CONFIG = await api('/api/config');
  authed = true;

  // Remove the sign-in screen outright rather than hiding it, so nothing of
  // it can affect layout or be tabbed into.
  $('login')?.remove();
  $('app').hidden = false;

  const versions = await api('/api/versions').catch(() => []);
  $('versions').innerHTML = versions.map((v) => `<option value="${esc(v)}">`).join('');
  if (!$('version').value && versions.length) $('version').value = versions[0];

  renderTabs();
  await refreshStatus();
  if (!$('version').value) $('version').focus();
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

function setHint(msg) {
  const hint = $('hint');
  const field = $('version');
  if (!msg) {
    hint.hidden = true;
    field.classList.remove('invalid');
    return;
  }
  hint.textContent = msg;
  hint.hidden = false;
  field.classList.add('invalid');
  field.focus();
  field.select();
}

async function refreshStatus() {
  const version = $('version').value.trim();
  const stage = CONFIG.stages.find((s) => s.name === activeStage) || { steps: [] };
  const tbody = $('steps').querySelector('tbody');

  const minorOnly = stageWantsMinorOnly(activeStage);
  const ready = versionOkFor(version, activeStage);

  // base-image-update is a single operation, not a sequence of steps, so the
  // stage-sequencing buttons do not apply to it.
  $('verify-stage').disabled  = !ready;
  $('execute-stage').disabled = !ready;
  $('verify-all').disabled    = !ready || minorOnly;
  $('run-through').disabled   = !ready || minorOnly
    || !CONFIG.stageOrder.includes(activeStage)
    || activeStage === 'production-release';

  $('verify-stage').textContent  = minorOnly ? 'Compare base image digests' : 'Verify stage';
  $('execute-stage').textContent = minorOnly ? 'Update base image digests' : 'Execute next blocked step';

  if (!ready) {
    const want = minorOnly
      ? 'a release branch above (for example <strong>1.23</strong>)'
      : 'a release version above (for example <strong>1.24.5</strong>)';
    tbody.innerHTML = `<tr><td colspan="5" class="empty">Enter ${want} to load this stage.</td></tr>`;
    $('report-line').textContent = '';
    $('stage-note').hidden = true;
    return;
  }

  let statuses = {};
  if (isVersion(version)) {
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
    note.textContent = `${localCount} step(s) here read gitlab.cee.redhat.com, which this cluster cannot resolve. `
      + `Run them from your laptop with ui/deploy/ocr-local.sh — they are greyed out below.`;
  } else {
    note.hidden = true;
  }

  if (!stage.steps.length) {
    tbody.innerHTML = `<tr><td colspan="5" class="empty">${minorOnly
      ? 'Base image update runs as one operation for the whole release branch, '
        + 'independently of the other stages. Compare first, then update — '
        + 'results appear in the console.'
      : 'This stage has no step list — use the buttons above.'}</td></tr>`;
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
        <td class="actions">
          ${advisoryPicker(step)}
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
    b.onclick = () => run({
      command: 'execute',
      stage: activeStage,
      step: b.dataset.execute,
      advisoryType: $('advisory-type')?.value,
    });
  });

  currentReport = statuses.reportPath || '';
  $('report-line').textContent = statuses.reportName
    ? statuses.reportName
    : 'No report yet.';
  $('view-report').hidden = !currentReport;
}

// Step 1.1 dispatches release-manager.yaml, which takes an advisory type.
// RHEA is the workflow's own default; RHSA and RHBA are the patch cases.
function advisoryPicker(step) {
  if (step.id !== '1.1') return '';
  return `<select id="advisory-type" title="Advisory type passed to release-manager.yaml">
    <option value="RHEA">RHEA</option>
    <option value="RHSA">RHSA</option>
    <option value="RHBA">RHBA</option>
  </select>`;
}

// ----------------------------------------------------------- report viewer

let currentReport = '';

async function openReport(path) {
  if (!path) return;
  $('report-title').textContent = path.split('/').pop();
  $('report-body').textContent = 'Loading…';
  $('report-modal').hidden = false;
  try {
    $('report-body').textContent = await api(`/api/report?path=${encodeURIComponent(path)}`);
  } catch (e) {
    $('report-body').textContent = `Could not load the report:\n${e.message}`;
  }
}

function closeReport() { $('report-modal').hidden = true; }

$('view-report').onclick = () => openReport(currentReport);
$('report-close').onclick = closeReport;
$('report-modal').onclick = (e) => { if (e.target === $('report-modal')) closeReport(); };
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && !$('report-modal').hidden) closeReport();
});

$('refresh').onclick = refreshStatus;
$('version').addEventListener('change', () => { setHint(''); refreshStatus(); });
$('version').addEventListener('input', () => {
  if (versionOkFor($('version').value.trim(), activeStage)) setHint('');
});

// --------------------------------------------------------------- execution

$('verify-stage').onclick  = () => run({ command: 'verify', stage: activeStage });
$('verify-all').onclick    = () => run({ command: 'verify' });
$('execute-stage').onclick = () => run({ command: 'execute', stage: activeStage });
$('run-through').onclick   = () => run({ command: 'run', through: activeStage });

async function run(req) {
  if (session) {
    appendConsole('\n[a run is already in progress — cancel it or wait]\n');
    return;
  }

  const version = $('version').value.trim();
  const stage = req.stage || req.through || activeStage;
  if (!versionOkFor(version, stage)) {
    setHint(stageWantsMinorOnly(stage)
      ? 'Enter a release branch, e.g. 1.23'
      : 'Enter a release version, e.g. 1.24.5');
    return;
  }
  setHint('');

  consoleBuf = '';
  $('console').textContent = '';
  hidePrompt();
  setStatus('running', 'running');

  let started;
  try {
    started = await api('/api/run', { method: 'POST', body: JSON.stringify({ ...req, version }) });
  } catch (e) {
    setStatus('fail', 'failed to start');
    appendConsole(`Could not start:\n${e.message}\n`);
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

async function finish(code, why) {
  if (session?.es) session.es.close();
  session = null;
  $('cancel').hidden = true;
  hidePrompt();
  if (why) appendConsole(`\n[${why}]\n`);
  if (code === 0)       setStatus('ok', 'completed');
  else if (code === 10) setStatus('fail', 'blocked — a step needs action');
  else                  setStatus('fail', `exited ${code}`);

  await refreshStatus();

  // Stages without a step list (base-image-update) are not covered by the
  // status lookup, so fall back to the path the run printed.
  if (!currentReport) {
    const m = consoleBuf.match(/Report written to:\s*(\S+\.md)/);
    if (m) {
      currentReport = m[1];
      $('view-report').hidden = false;
    }
  }
}

$('cancel').onclick = async () => {
  if (session) await api(`/api/cancel?id=${encodeURIComponent(session.id)}`, { method: 'POST' });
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

// parseApproval lives in prompt.js, loaded before this file, so it can be
// unit-tested without a DOM.

function detectPrompt() {
  const tail = consoleBuf.slice(-800);
  if (!/[:>]\s*$/.test(tail)) { hidePrompt(); return; }

  // Approval phrases. Five places emit "Type exactly:" and the wording
  // differs at each — ocr_confirm_action ("execute ..."),
  // ocr_confirm_production ("start production-release ..."),
  // biu_confirm_execute ("update base images 1.24"), and two variants in
  // stage-runner.sh, one of which adds an "OR type s to skip" line between
  // the phrase and the > prompt. So take whatever follows the marker rather
  // than matching each phrase, or new prompts silently lose their button.
  const approval = parseApproval(tail);
  if (approval) {
    // The production gate is the one approval that takes two clicks.
    if (approval.production) {
      return showPrompt(`Production release gate\n\n${approval.phrase}`, [
        { label: 'Approve production release', cls: 'danger',
          confirm: 'Click again to confirm', send: approval.phrase },
      ]);
    }
    const buttons = [{ label: 'Approve', cls: 'danger', send: approval.phrase }];
    if (approval.canSkip) {
      buttons.push({ label: 'Skip this step', cls: 'ghost', send: 's' });
      buttons.push({ label: 'Stop', cls: '', send: '' });
    }
    return showPrompt(`Approval required\n\n${approval.phrase}`, buttons);
  }

  // Blocked-step prompt from stage-runner.sh — the most common one.
  let m = tail.match(/Type "s" to skip this (step|check) and proceed, or press Enter to (stop|abort):\s*$/);
  if (m) {
    return showPrompt(lastLine(tail), [
      { label: `Skip this ${m[1]}`, cls: 'ghost', send: 's' },
      { label: m[2] === 'abort' ? 'Abort' : 'Stop', cls: '', send: '' },
    ]);
  }

  if (/\(yes\/no\):\s*$/.test(tail)) {
    return showPrompt(lastLine(tail), [
      { label: 'Yes', cls: 'danger', send: 'yes' },
      { label: 'No', cls: 'ghost', send: 'no' },
    ]);
  }

  if (/release date \(YYYY-MM-DD\):\s*$/.test(tail)) {
    return showPrompt(lastLine(tail), [], { type: 'date', label: 'Submit date' });
  }

  // Prompt offering a default in brackets — e.g. the snapshot prompts.
  m = tail.match(/([^\n]*?)\[([^\]\n]+)\]:\s*$/);
  if (m) {
    return showPrompt(lastLine(tail), [
      { label: `Use ${m[2]}`, cls: '', send: '' },   // bare newline accepts the default
    ], { type: 'text', label: 'Use this instead' });
  }

  if (/Type yes to rewrite[\s\S]*>\s*$/.test(tail)) {
    return showPrompt('Rewrite mismatched image names for this run?', [
      { label: 'Yes, rewrite', cls: 'danger', send: 'yes' },
      { label: 'Leave unchanged', cls: 'ghost', send: '' },
    ]);
  }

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
    field.focus();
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

// An existing cookie signs you straight in; otherwise the form stays up.
boot().catch(() => { $('app').hidden = true; });
