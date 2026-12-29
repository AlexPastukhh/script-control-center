'use strict';
const fs = require('fs');
const child_process = require('child_process');

let outputSent = false;
function finish(obj) {
  outputSent = true;
  try { fs.writeSync(1, JSON.stringify(obj) + '\n'); } catch (_) {}
  process.exit(0);
}
const ENV_DIRS = [
  '/workspace/repo/.fortis-opencode/config',
  '/workspace/repo/.fortis-opencode/data',
  '/workspace/repo/.fortis-opencode/state',
  '/workspace/repo/.fortis-opencode/cache',
  '/workspace/repo/.fortis-opencode/tmp',
  '/workspace/repo/.fortis-opencode/npm-cache'
];
function ensurePrivateDir(path) {
  let stat;
  try {
    stat = fs.lstatSync(path);
  } catch (err) {
    if (!err || err.code !== 'ENOENT') throw err;
    try {
      fs.mkdirSync(path, { mode: 0o700 });
    } catch (mkdirErr) {
      if (!mkdirErr || mkdirErr.code !== 'EEXIST') throw mkdirErr;
    }
    stat = fs.lstatSync(path);
  }
  if (!stat || typeof stat.isSymbolicLink !== 'function' || stat.isSymbolicLink() ||
      !stat.isDirectory()) {
    throw new Error('ENV_DIR_INVALID');
  }
  if (typeof process.getuid === 'function' && Number(stat.uid) !== Number(process.getuid())) {
    throw new Error('ENV_DIR_INVALID');
  }
  if ((Number(stat.mode) & 0o077) !== 0) {
    fs.chmodSync(path, 0o700);
    stat = fs.lstatSync(path);
    if (!stat || typeof stat.isSymbolicLink !== 'function' || stat.isSymbolicLink() ||
        !stat.isDirectory() || (Number(stat.mode) & 0o077) !== 0) {
      throw new Error('ENV_DIR_INVALID');
    }
  }
  return path;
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
  try {
    for (const dir of ENV_DIRS) ensurePrivateDir(dir);
  } catch (_) {
    finish({ ok: false, error: 'ENV_DIR_INVALID' });
  }
  const env = Object.assign({}, process.env, {
    HOME: '/home/node',
    XDG_CONFIG_HOME: '/workspace/repo/.fortis-opencode/config',
    XDG_DATA_HOME: '/workspace/repo/.fortis-opencode/data',
    XDG_STATE_HOME: '/workspace/repo/.fortis-opencode/state',
    XDG_CACHE_HOME: '/workspace/repo/.fortis-opencode/cache',
    TMPDIR: '/workspace/repo/.fortis-opencode/tmp',
    npm_config_cache: '/workspace/repo/.fortis-opencode/npm-cache',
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
} catch (err) {
  if (outputSent) throw err;
  finish({ ok: false, error: 'START_HELPER_FAILED' });
}
