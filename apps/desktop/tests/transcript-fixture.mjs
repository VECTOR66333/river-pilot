import { DatabaseSync } from 'node:sqlite';
import { join } from 'node:path';

/**
 * Appends one finished turn of `tools` tool calls after the thread's items, so
 * its newest pages fold into one work block.
 */
export function seedBusyTurn(id, tools) {
  const db = new DatabaseSync(join(process.env.RIVER_PILOT_DATA_DIR, 'threads.sqlite'));
  try {
    db.exec('PRAGMA busy_timeout=5000; BEGIN IMMEDIATE');
    let { seq } = db.prepare('SELECT max(seq) + 1 AS seq FROM items').get();
    const insert = db.prepare('INSERT INTO items(thread_id,id,body,seq) VALUES(?,?,?,?)');
    const at = (index) => new Date(1800000000000 + index * 1000).toISOString();
    const kinds = ['user', ...Array(tools).fill('tool'), 'assistant'];
    for (const [index, kind] of kinds.entries()) {
      const item = {
        id: `busy-${index}`,
        threadId: id,
        kind,
        state: 'complete',
        text:
          kind === 'user'
            ? 'Watch the fleet'
            : kind === 'assistant'
              ? 'The fleet is quiet.'
              : `printf check-${index}`,
        at: at(index),
        doneAt: at(index),
        ...(kind === 'tool'
          ? {
              tool: {
                name: 'bash',
                arguments: { command: `printf check-${index}`, description: 'Check the fleet' },
                output: `check-${index}`,
              },
            }
          : {}),
      };
      insert.run(id, item.id, JSON.stringify(item), seq++);
    }
    db.prepare("UPDATE sqlite_sequence SET seq=max(seq,?) WHERE name='events'").run(seq);
    db.exec('COMMIT');
  } finally {
    db.close();
  }
}

export function seedLongTranscript(id) {
  const text =
    'Measured **rendering** with `code`, [a file](README.md), and a list.\n\n- First result\n- Second result\n\n'.repeat(
      12,
    );
  const db = new DatabaseSync(join(process.env.RIVER_PILOT_DATA_DIR, 'threads.sqlite'));
  try {
    db.exec('PRAGMA busy_timeout=5000; BEGIN IMMEDIATE');
    const insert = db.prepare('INSERT INTO items(thread_id,id,body,seq) VALUES(?,?,?,?)');
    let seq = 10000;
    for (let turn = 0; turn < 200; turn++) {
      for (const [index, kind] of [
        'user',
        'reasoning',
        ...Array(9).fill('tool'),
        'assistant',
      ].entries()) {
        const item = {
          id: `history-${turn}-${index}`,
          threadId: id,
          kind,
          state: 'complete',
          text: kind === 'user' ? `Inspect result ${turn}` : text,
          at: new Date(1700000000000 + turn * 10000).toISOString(),
          doneAt: new Date(1700000001000 + turn * 10000).toISOString(),
          ...(kind === 'tool'
            ? {
                tool: {
                  name: 'bash',
                  arguments: { command: 'printf result', description: 'Measure rendering' },
                  output: text,
                },
              }
            : {}),
        };
        insert.run(id, item.id, JSON.stringify(item), seq++);
      }
    }
    db.prepare("UPDATE sqlite_sequence SET seq=max(seq,?) WHERE name='events'").run(seq);
    db.exec('COMMIT');
  } finally {
    db.close();
  }
}
