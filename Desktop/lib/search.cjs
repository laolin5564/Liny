'use strict';

const { setImmediate: yieldToLoop } = require('node:timers/promises');
const blockSize = 64 * 1024;
const { matcher, previewMatch } = require('../renderer/literal.mjs');

function* fields(turn) {
  yield ['提问', turn.prompt];
  yield ['回答', turn.answer];
  for (const file of turn.files || []) yield ['文件', file.path];
}

async function search(sessions, term, signal) {
  signal?.throwIfAborted();
  const query = typeof term === 'string' ? term.trim() : '';
  if (!query) return [];
  const find = matcher(query);
  const hits = [];
  let deadline = performance.now() + 4;
  // New sessions can be prepended while yielding. Only snapshot the references.
  sessionsLoop: for (const session of sessions.slice()) {
    if (session.archived) continue;
    for (let i = session.turns.length - 1; i >= 0; i--) {
      const turn = session.turns[i];
      for (const [label, text] of fields(turn)) {
        for (let offset = 0; ; offset += blockSize) {
          if (performance.now() >= deadline) {
            await yieldToLoop();
            signal?.throwIfAborted();
            deadline = performance.now() + 4;
            if (session.archived) continue sessionsLoop;
          }
          if (typeof text !== 'string' || text.length - offset < query.length) break;
          // Overlap adjacent blocks so a literal spanning their boundary still matches.
          const chunk = text.slice(offset, offset + blockSize + query.length - 1);
          const index = find(chunk);
          if (index < 0) {
            if (offset + chunk.length === text.length) break;
            continue;
          }
          const preview = previewMatch(text, offset + index, query.length);
          hits.push({session, jid:turn.id, label, preview});
          continue sessionsLoop;
        }
      }
    }
  }
  // Another session may have been archived or pinned while scanning a large
  // answer. Use the same stable ordering as Workspace.state at delivery time.
  return hits.filter(({session}) => !session.archived)
    .sort(({session:a}, {session:b}) => Number(!!b.pinned) - Number(!!a.pinned) || b.updated - a.updated)
    .map(({session, jid, label, preview}) => ({sid:session.id, jid, label, ...preview}));
}

module.exports = { search };
