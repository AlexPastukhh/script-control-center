'use strict';
const fs = require('fs');
const child_process = require('child_process');

function finish(obj) {
  try { fs.writeSync(1, JSON.stringify(obj) + '\n'); } catch (_) {}
  process.exit(0);
}
try {
  const raw = fs.readFileSync(0, 'utf8');
  if (raw.length <= 0 || raw.length > 65536) finish({ ok: false, error: 'INPUT_INVALID' });
  let input;
  try { input = JSON.parse(raw); } catch (_) { finish({ ok: false, error: 'INPUT_INVALID' }); }
  if (!input || typeof input.password !== 'string' || input.password.length === 0 || input.password.length > 4096 ||
      /[\x00\r\n]/.test(input.password)) {
    finish({ ok: false, error: 'PASSWORD_INVALID' });
  }
  const env = Object.assign({}, process.env, {
    HOME: '/home/node',
    XDG_CONFIG_HOME: '/workspace/repo/.fortis-opencode/config',
    XDG_DATA_HOME: '/workspace/repo/.fortis-opencode/data',
    XDG_STATE_HOME: '/workspace/repo/.fortis-opencode/state',
    OPENCODE_PASSWORD: input.password
  });
  let finished = false;
  let child;
  try {
    child = child_process.spawn('/workspace/repo/.fortis-opencode/bin/opencode',
      ['serve', '--hostname', '127.0.0.1', '--port', '4096'], {
        cwd: '/workspace/repo', env, detached: true, stdio: 'ignore'
      });
  } catch (_) {
    finish({ ok: false, error: 'SPAWN_FAILED' });
  }
  child.once('error', () => {
    if (finished) return;
    finished = true;
    finish({ ok: false, error: 'SPAWN_FAILED' });
  });
  child.once('spawn', () => {
    if (finished) return;
    finished = true;
    try { child.unref(); } catch (_) {}
    finish({ ok: true, pid: child.pid });
  });
  setTimeout(() => {
    if (finished) return;
    finished = true;
    finish({ ok: false, error: 'SPAWN_TIMEOUT' });
  }, 2000).unref();
} catch (_) {
  finish({ ok: false, error: 'START_HELPER_FAILED' });
}
