'use strict';

// parseApproval pulls the required phrase out of a "Type exactly:" prompt.
//
// Kept pure and DOM-free so it can be tested directly (app.test.js). Five
// places in the release scripts emit this marker and the wording differs at
// each:
//
//   lib/common.sh:312            "execute 1.24.5 build 2.10"
//   lib/common.sh:326            "start production-release 1.24.5"
//   lib/stage-runner.sh:404      "execute ..."
//   lib/stage-runner.sh:399      "execute ...", with an extra
//                                'OR type "s" to skip, or Enter to stop:'
//                                line between the phrase and the > prompt
//   base-image-update/execute.sh:68   "update base images 1.24"
//
// Matching each phrase individually is what left base-image-update with no
// Approve button, so take whatever follows the marker instead.
function parseApproval(tail) {
  if (!/>\s*$/.test(tail)) return null;

  const marker = 'Type exactly:';
  const at = tail.lastIndexOf(marker);
  if (at === -1) return null;

  const after = tail.slice(at + marker.length);
  const phrase = after.split('\n')[0].trim();
  if (!phrase) return null;

  return {
    phrase,
    canSkip: /type\s*"s"\s*to skip/i.test(after),
    production: phrase.startsWith('start production-release'),
  };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { parseApproval };
}
