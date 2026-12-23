'use strict';

// Run with: node ui/static/app.test.js
//
// The fixtures below are the exact byte sequences the release scripts print,
// transcribed from their printf format strings, with the OCR_* colour codes
// already stripped the way the UI strips them before matching.

const assert = require('assert');
const { parseApproval } = require('./prompt.js');

const cases = [
  {
    name: 'ocr_confirm_action (common.sh:312)',
    tail: 'Approval required. Type exactly: execute 1.24.5 build 2.10\n> ',
    want: { phrase: 'execute 1.24.5 build 2.10', canSkip: false, production: false },
  },
  {
    name: 'ocr_confirm_production (common.sh:326)',
    tail: '⚠  Production release gate. Type exactly: start production-release 1.24.5\n> ',
    want: { phrase: 'start production-release 1.24.5', canSkip: false, production: true },
  },
  {
    name: 'biu_confirm_execute (base-image-update/execute.sh:68)',
    tail: 'About to open pull requests.\nType exactly: update base images 1.24\n> ',
    want: { phrase: 'update base images 1.24', canSkip: false, production: false },
  },
  {
    name: 'stage-runner.sh:404 plain variant',
    tail: 'Approval required. Type exactly: execute 1.24.5 config 1.1\n> ',
    want: { phrase: 'execute 1.24.5 config 1.1', canSkip: false, production: false },
  },
  {
    name: 'stage-runner.sh:399 skip variant',
    tail: 'Approval required. Type exactly: execute 1.24.5 build 2.9\n'
        + '  OR type "s" to skip, or Enter to stop:\n> ',
    want: { phrase: 'execute 1.24.5 build 2.9', canSkip: true, production: false },
  },
];

for (const c of cases) {
  const got = parseApproval(c.tail);
  assert.ok(got, `${c.name}: expected a match, got null`);
  assert.deepStrictEqual(got, c.want, c.name);
  console.log(`ok - ${c.name}`);
}

// Things that must NOT be read as an approval prompt.
const negatives = [
  ['mid-stream output', 'Type exactly: execute 1.24.5 build 2.10\nsome later output\n'],
  ['no marker at all', 'Checked 19 components.\n> '],
  ['blocked-step prompt', 'Type "s" to skip this step and proceed, or press Enter to stop: '],
  ['marker with an empty phrase', 'Type exactly: \n> '],
];

for (const [name, tail] of negatives) {
  assert.strictEqual(parseApproval(tail), null, `negative: ${name}`);
  console.log(`ok - rejects ${name}`);
}

// The last prompt wins when several scroll past in one buffer.
const multi = 'Type exactly: execute 1.24.5 build 2.1\n> s\n'
            + 'Type exactly: execute 1.24.5 build 2.2\n> ';
assert.strictEqual(parseApproval(multi).phrase, 'execute 1.24.5 build 2.2');
console.log('ok - uses the most recent prompt');

console.log(`\n${cases.length + negatives.length + 1} passed`);
