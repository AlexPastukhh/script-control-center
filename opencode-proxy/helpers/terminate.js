'use strict';
const fs = require('fs');

const EXPECTED_EXE = '/workspace/repo/.fortis-opencode/lib/node_modules/@opencode/cli/bin/opencode.exe';
const EXPECTED_ARGV0 = '/workspace/repo/.fortis-opencode/bin/opencode';
const EXPECTED_ARGS = ['serve', '--hostname', '127.0.0.1', '--port', '4096'];
const EXPECTED_CONFIG = '/workspace/repo/.fortis-opencode/config';
const EXPECTED_DATA = '/workspace/repo/.fortis-opencode/data';
const EXPECTED_STATE = '/workspace/repo/.fortis-opencode/state';
const EXPECTED_HOME = '/home/node';
const EXPECTED_CWD = '/workspace/repo';
const EXPECTED_UID = 1000;

function readText(path) {
  try { return fs.readFileSync(path, 'utf8'); } catch (_) { return null; }
}
function splitNull(text) {
  if (text === null) return [];
  const parts = text.split('\0');
  if (parts.length && parts[parts.length - 1] === '') parts.pop();
  return parts;
}
function verifyExactServer(pid, expectedStartTicks) {
  if (!Number.isInteger(pid) || pid <= 0) return 'PID_INVALID';
  const statText = readText('/proc/' + pid + '/stat');
  if (!statText) return 'PROCESS_MISSING';
  const close = statText.lastIndexOf(')');
  if (close < 0) return 'PROCESS_INVALID';
  const rest = statText.slice(close + 2).split(' ');
  if (rest.length < 20) return 'PROCESS_INVALID';
  if (rest[0] === 'Z') return 'PROCESS_ZOMBIE';
  if (String(rest[19]) !== String(expectedStartTicks)) return 'START_TIME_MISMATCH';
  const status = readText('/proc/' + pid + '/status');
  if (!status) return 'PROCESS_INVALID';
  const uidMatch = status.match(/^Uid:\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)/m);
  if (!uidMatch || Number(uidMatch[1]) !== EXPECTED_UID || Number(uidMatch[2]) !== EXPECTED_UID) return 'UID_MISMATCH';
  let exe = '';
  let cwd = '';
  try { exe = fs.readlinkSync('/proc/' + pid + '/exe'); } catch (_) { return 'EXE_UNKNOWN'; }
  try { cwd = fs.readlinkSync('/proc/' + pid + '/cwd'); } catch (_) { return 'CWD_UNKNOWN'; }
  if (exe !== EXPECTED_EXE || cwd !== EXPECTED_CWD) return 'IDENTITY_MISMATCH';
  const argv = splitNull(readText('/proc/' + pid + '/cmdline'));
  if (argv.length !== 6 || argv[0] !== EXPECTED_ARGV0) return 'CMDLINE_MISMATCH';
  for (let i = 0; i < EXPECTED_ARGS.length; i++) {
    if (argv[i + 1] !== EXPECTED_ARGS[i]) return 'CMDLINE_MISMATCH';
  }
  const envRaw = readText('/proc/' + pid + '/environ') || '';
  const env = {};
  let hasPassword = false;
  for (const item of envRaw.split('\0')) {
    const eq = item.indexOf('=');
    if (eq < 1) continue;
    const key = item.slice(0, eq);
    if (key === 'XDG_CONFIG_HOME' || key === 'XDG_DATA_HOME' || key === 'XDG_STATE_HOME' || key === 'HOME') {
      env[key] = item.slice(eq + 1);
    } else if (key === 'OPENCODE_PASSWORD' && item.length > eq + 1) {
      hasPassword = true;
    }
  }
  if (env.HOME !== EXPECTED_HOME || env.XDG_CONFIG_HOME !== EXPECTED_CONFIG ||
      env.XDG_DATA_HOME !== EXPECTED_DATA || env.XDG_STATE_HOME !== EXPECTED_STATE ||
      !hasPassword) return 'ENV_MISMATCH';
  return null;
}

function finish(obj) {
  try { fs.writeSync(1, JSON.stringify(obj) + '\n'); } catch (_) {}
  process.exit(0);
}
try {
  const raw = fs.readFileSync(0, 'utf8');
  if (raw.length <= 0 || raw.length > 65536) finish({ ok: false, error: 'INPUT_INVALID' });
  let input;
  try { input = JSON.parse(raw); } catch (_) { finish({ ok: false, error: 'INPUT_INVALID' }); }
  if (!input || !Number.isInteger(input.expectedPid) || input.expectedPid <= 0 ||
      typeof input.expectedStartTicks !== 'string' || !/^[0-9]+$/.test(input.expectedStartTicks)) {
    finish({ ok: false, error: 'INPUT_INVALID' });
  }
  const code = verifyExactServer(input.expectedPid, input.expectedStartTicks);
  if (code) finish({ ok: false, error: code });
  try {
    process.kill(input.expectedPid, 'SIGTERM');
    finish({ ok: true, pid: input.expectedPid });
  } catch (_) {
    finish({ ok: false, error: 'SIGNAL_FAILED' });
  }
} catch (_) {
  finish({ ok: false, error: 'TERMINATE_HELPER_FAILED' });
}
