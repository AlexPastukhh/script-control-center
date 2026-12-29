'use strict';
const fs = require('fs');
const crypto = require('crypto');

const EXPECTED_EXE = '/workspace/repo/.fortis-opencode/lib/node_modules/@opencode/cli/bin/opencode.exe';
const EXPECTED_ARGV0 = '/workspace/repo/.fortis-opencode/bin/opencode';
const EXPECTED_ARGS = ['serve', '--hostname', '127.0.0.1', '--port', '4096'];
const EXPECTED_CONFIG = '/workspace/repo/.fortis-opencode/config';
const EXPECTED_DATA = '/workspace/repo/.fortis-opencode/data';
const EXPECTED_STATE = '/workspace/repo/.fortis-opencode/state';
const EXPECTED_CACHE = '/workspace/repo/.fortis-opencode/cache';
const EXPECTED_TMP = '/workspace/repo/.fortis-opencode/tmp';
const EXPECTED_NPM_CACHE = '/workspace/repo/.fortis-opencode/npm-cache';
const EXPECTED_PTY_RUNTIME = '/workspace/repo/.fortis-opencode/state/opencode/pty';
const EXPECTED_HOME = '/home/node';
const EXPECTED_CWD = '/workspace/repo';
const EXPECTED_UID = 1000;
const PTY_EXE_PATTERN = /^\/workspace\/repo\/\.fortis-opencode\/cache\/opencode\/bin\/opencode-pty\/[A-Za-z0-9][A-Za-z0-9._-]{0,63}\/opencode-pty$/;
const PTY_NAME_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const RELAY_SHA256 = 'dbec845fd520d184ba621e139841c5a6f5520624d44a9153f578e14b47d48d0c';
const PROC_RECHECK_LIMIT = 2;

function errorCode(err) {
  return err && typeof err.code === 'string' ? err.code : '';
}
function isProcessGone(err) {
  const code = errorCode(err);
  return code === 'ENOENT' || code === 'ESRCH';
}
function observationError(label, err) {
  const error = new Error('OBSERVE_' + label + '_' + (errorCode(err) || 'UNKNOWN'));
  error.observation = true;
  return error;
}
function readText(path, label) {
  try {
    const text = fs.readFileSync(path, 'utf8');
    if (typeof text !== 'string') throw observationError(label, { code: 'INVALID_CONTENT' });
    return { gone: false, text };
  } catch (err) {
    if (err && err.observation) throw err;
    if (isProcessGone(err)) return { gone: true, text: null };
    throw observationError(label, err);
  }
}
function readLink(path, label) {
  try {
    const target = fs.readlinkSync(path);
    if (typeof target !== 'string') throw observationError(label, { code: 'INVALID_CONTENT' });
    return { gone: false, target };
  } catch (err) {
    if (err && err.observation) throw err;
    if (isProcessGone(err)) return { gone: true, target: null };
    throw observationError(label, err);
  }
}
function probePidPersists(pid, failedSuffix) {
  const candidates = ['stat', 'status', 'comm'].filter((suffix) => suffix !== failedSuffix);
  for (let attempt = 0; attempt < PROC_RECHECK_LIMIT; attempt++) {
    for (const suffix of candidates) {
      const probe = readText('/proc/' + pid + '/' + suffix, 'presence-' + suffix);
      if (!probe.gone) return true;
    }
  }
  return false;
}
function readProcText(pid, suffix, label) {
  const path = '/proc/' + pid + '/' + suffix;
  for (let attempt = 0; attempt < PROC_RECHECK_LIMIT; attempt++) {
    const result = readText(path, label);
    if (!result.gone) return result;
  }
  if (probePidPersists(pid, suffix)) throw observationError(label, { code: 'PID_PRESENT_UNREADABLE' });
  return { gone: true, text: null };
}
function readProcLink(pid, suffix, label) {
  const path = '/proc/' + pid + '/' + suffix;
  for (let attempt = 0; attempt < PROC_RECHECK_LIMIT; attempt++) {
    const result = readLink(path, label);
    if (!result.gone) return result;
  }
  if (probePidPersists(pid, suffix)) throw observationError(label, { code: 'PID_PRESENT_UNREADABLE' });
  return { gone: true, target: null };
}
function readProcDir(pid, suffix, label) {
  const path = '/proc/' + pid + '/' + suffix;
  for (let attempt = 0; attempt < PROC_RECHECK_LIMIT; attempt++) {
    try {
      const entries = fs.readdirSync(path);
      if (!Array.isArray(entries)) throw observationError(label, { code: 'INVALID_CONTENT' });
      return { gone: false, entries };
    } catch (err) {
      if (err && err.observation) throw err;
      if (!isProcessGone(err)) throw observationError(label, err);
    }
  }
  if (probePidPersists(pid, suffix)) throw observationError(label, { code: 'PID_PRESENT_UNREADABLE' });
  return { gone: true, entries: null };
}
function readNetTable(path) {
  try {
    const text = fs.readFileSync(path, 'utf8');
    if (typeof text !== 'string') throw observationError('net', { code: 'INVALID_CONTENT' });
    return text;
  } catch (err) {
    if (err && err.observation) throw err;
    throw observationError('net', err);
  }
}
function splitNull(text) {
  if (text === null) return [];
  const parts = text.split('\0');
  if (parts.length && parts[parts.length - 1] === '') parts.pop();
  return parts;
}
function parseStat(text) {
  const close = text.lastIndexOf(')');
  if (close < 0) return null;
  const rest = text.slice(close + 2).trim().split(' ');
  if (rest.length < 20 || !rest[0]) return null;
  const ppid = Number(rest[1]);
  if (!Number.isInteger(ppid) || ppid < 0 || !/^\d+$/.test(rest[19])) return null;
  return { state: rest[0], ppid, startTicks: rest[19] };
}
function parseUid(text) {
  const m = text.match(/^Uid:\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)/m);
  if (!m) return null;
  return { uid: Number(m[1]), euid: Number(m[2]) };
}
function readProc(pid) {
  const statRead = readProcText(pid, 'stat', 'stat');
  if (statRead.gone) return null;
  const stat = parseStat(statRead.text);
  if (!stat) throw observationError('stat', { code: 'INVALID_CONTENT' });
  if (stat.state === 'Z') return null;
  const uidRead = readProcText(pid, 'status', 'status');
  if (uidRead.gone) return null;
  const uidInfo = parseUid(uidRead.text);
  if (!uidInfo) throw observationError('status', { code: 'INVALID_CONTENT' });
  const argvRead = readProcText(pid, 'cmdline', 'cmdline');
  if (argvRead.gone) return null;
  const argv = splitNull(argvRead.text);
  const exeRead = readProcLink(pid, 'exe', 'exe');
  if (exeRead.gone) return null;
  const cwdRead = readProcLink(pid, 'cwd', 'cwd');
  if (cwdRead.gone) return null;
  const envRead = readProcText(pid, 'environ', 'environ');
  if (envRead.gone) return null;
  const env = {};
  let hasPassword = false;
  for (const item of envRead.text.split('\0')) {
    const eq = item.indexOf('=');
    if (eq < 1) continue;
    const key = item.slice(0, eq);
    if (key === 'XDG_CONFIG_HOME' || key === 'XDG_DATA_HOME' || key === 'XDG_STATE_HOME' ||
        key === 'XDG_CACHE_HOME' || key === 'TMPDIR' || key === 'npm_config_cache' || key === 'HOME') {
      env[key] = item.slice(eq + 1);
    } else if (key === 'OPENCODE_PASSWORD' && item.length > eq + 1) {
      hasPassword = true;
    }
  }
  const commRead = readProcText(pid, 'comm', 'comm');
  if (commRead.gone) return null;
  const comm = commRead.text.trim();
  if (!comm) throw observationError('comm', { code: 'INVALID_CONTENT' });
  return { pid, state: stat.state, ppid: stat.ppid, startTicks: stat.startTicks, uid: uidInfo.uid, euid: uidInfo.euid, argv, exe: exeRead.target, cwd: cwdRead.target, env, hasPassword, comm };
}
function isExactServer(p) {
  if (!p || p.state === 'Z') return false;
  if (p.uid !== EXPECTED_UID || p.euid !== EXPECTED_UID) return false;
  if (p.cwd !== EXPECTED_CWD) return false;
  if (p.exe !== EXPECTED_EXE) return false;
  if (p.argv.length !== 6) return false;
  if (p.argv[0] !== EXPECTED_ARGV0) return false;
  for (let i = 0; i < EXPECTED_ARGS.length; i++) {
    if (p.argv[i + 1] !== EXPECTED_ARGS[i]) return false;
  }
  if (p.env.HOME !== EXPECTED_HOME) return false;
  if (p.env.XDG_CONFIG_HOME !== EXPECTED_CONFIG) return false;
  if (p.env.XDG_DATA_HOME !== EXPECTED_DATA) return false;
  if (p.env.XDG_STATE_HOME !== EXPECTED_STATE) return false;
  if (!p.hasPassword) return false;
  return true;
}
function isExpectedPtyDaemon(p, exactServerPids) {
  if (!p || p.state === 'Z') return false;
  if (p.uid !== EXPECTED_UID || p.euid !== EXPECTED_UID) return false;
  if (p.cwd !== EXPECTED_CWD) return false;
  if (!exactServerPids || !exactServerPids.has(p.ppid)) return false;
  if (typeof p.exe !== 'string' || !PTY_EXE_PATTERN.test(p.exe)) return false;
  if (!Array.isArray(p.argv) || p.argv.length !== 6) return false;
  if (p.argv[0] !== p.exe || p.argv[1] !== 'daemon' ||
      p.argv[2] !== '--runtime-dir' || p.argv[3] !== EXPECTED_PTY_RUNTIME ||
      p.argv[4] !== '--name' || !PTY_NAME_PATTERN.test(p.argv[5])) return false;
  if (p.env.HOME !== EXPECTED_HOME || p.env.XDG_CONFIG_HOME !== EXPECTED_CONFIG ||
      p.env.XDG_DATA_HOME !== EXPECTED_DATA || p.env.XDG_STATE_HOME !== EXPECTED_STATE ||
      p.env.XDG_CACHE_HOME !== EXPECTED_CACHE || p.env.TMPDIR !== EXPECTED_TMP ||
      p.env.npm_config_cache !== EXPECTED_NPM_CACHE) return false;
  if (!p.hasPassword) return false;
  return true;
}
function isOpenCodeProcess(p) {
  if (p.state === 'Z') return false;
  const a0 = p.argv.length ? p.argv[0] : '';
  const exeLower = p.exe.toLowerCase();
  const a0Lower = a0.toLowerCase();
  if (exeLower.includes('/.fortis-opencode/') || a0Lower.includes('/.fortis-opencode/')) return true;
  if (exeLower.endsWith('/opencode') || exeLower.endsWith('/opencode.exe')) return true;
  return false;
}
function decodeV4(hex) {
  const value = parseInt(hex, 16);
  if (!Number.isFinite(value)) return 'invalid';
  const bytes = [];
  for (let i = 0; i < 4; i++) bytes.push((value >>> (8 * i)) & 0xff);
  return bytes.join('.');
}
function decodeV6(hex) {
  if (!/^[0-9a-fA-F]{32}$/.test(hex)) return 'invalid';
  const bytes = [];
  for (let w = 0; w < 4; w++) {
    const word = parseInt(hex.slice(w * 8, w * 8 + 8), 16);
    for (let i = 0; i < 4; i++) bytes.push((word >>> (8 * i)) & 0xff);
  }
  const groups = [];
  for (let i = 0; i < 16; i += 2) {
    groups.push(('00' + bytes[i].toString(16)).slice(-2) + ('00' + bytes[i + 1].toString(16)).slice(-2));
  }
  return groups.join(':');
}
function scanListeners(pidList) {
  const inodePid = new Map();
  const disappeared = new Set();
  for (const pid of pidList) {
    const fdRead = readProcDir(pid, 'fd', 'fd');
    if (fdRead.gone) { disappeared.add(pid); continue; }
    for (const fd of fdRead.entries) {
      let target;
      try { target = fs.readlinkSync('/proc/' + pid + '/fd/' + fd); }
      catch (err) {
        if (isProcessGone(err)) continue;
        throw observationError('fdlink', err);
      }
      if (typeof target !== 'string') throw observationError('fdlink', { code: 'INVALID_CONTENT' });
      if (target.startsWith('socket:[') && target.endsWith(']')) {
        const inode = target.slice(8, -1);
        if (!inodePid.has(inode)) inodePid.set(inode, pid);
      }
    }
  }
  const listeners = [];
  for (const spec of [{ file: '/proc/net/tcp', family: 'tcp' }, { file: '/proc/net/tcp6', family: 'tcp6' }]) {
    const text = readNetTable(spec.file);
    const lines = text.split('\n');
    const header = lines[0].trim();
    const headerParts = header ? header.split(/\s+/) : [];
    if (headerParts.length !== 12 ||
        headerParts[0] !== 'sl' || headerParts[1] !== 'local_address' ||
        (headerParts[2] !== 'rem_address' && headerParts[2] !== 'remote_address') ||
        headerParts[3] !== 'st' || headerParts[4] !== 'tx_queue' ||
        headerParts[5] !== 'rx_queue' || headerParts[6] !== 'tr' ||
        headerParts[7] !== 'tm->when' || headerParts[8] !== 'retrnsmt' ||
        headerParts[9] !== 'uid' || headerParts[10] !== 'timeout' ||
        headerParts[11] !== 'inode') {
      throw observationError('net-header', { code: 'INVALID_CONTENT' });
    }
    for (const line of lines.slice(1)) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      const parts = trimmed.split(/\s+/);
      if (parts.length < 10 || !/^[0-9A-Fa-f]{2}$/.test(parts[3])) {
        throw observationError('net-row', { code: 'INVALID_CONTENT' });
      }
      if (parts[3] !== '0A') continue;
      const local = parts[1].split(':');
      if (local.length !== 2 || !/^[0-9A-Fa-f]{1,4}$/.test(local[1]) || !/^[0-9]+$/.test(parts[9])) {
        throw observationError('net-row', { code: 'INVALID_CONTENT' });
      }
      let address;
      if (spec.family === 'tcp') {
        if (!/^[0-9A-Fa-f]{8}$/.test(local[0])) throw observationError('net-row', { code: 'INVALID_CONTENT' });
        address = decodeV4(local[0]);
      } else {
        if (!/^[0-9A-Fa-f]{32}$/.test(local[0])) throw observationError('net-row', { code: 'INVALID_CONTENT' });
        address = decodeV6(local[0]);
      }
      const port = parseInt(local[1], 16);
      if (address === 'invalid' || !Number.isInteger(port) || port <= 0 || port > 65535) {
        throw observationError('net-row', { code: 'INVALID_CONTENT' });
      }
      const inode = parts[9];
      listeners.push({ family: spec.family, address, port, pid: inodePid.has(inode) ? inodePid.get(inode) : null });
    }
  }
  return { listeners, disappeared };
}
function relayMatches(p) {
  if (p.state === 'Z') return false;
  const idx = p.argv.indexOf('-e');
  if (idx < 0 || idx + 1 >= p.argv.length) return false;
  const arg = p.argv[idx + 1];
  const prefix = "eval(Buffer.from('";
  const suffix = "','base64').toString('utf8'))";
  if (!arg.startsWith(prefix) || !arg.endsWith(suffix)) return false;
  const b64 = arg.slice(prefix.length, arg.length - suffix.length);
  try {
    const source = Buffer.from(b64, 'base64');
    const digest = crypto.createHash('sha256').update(source).digest('hex');
    return digest === RELAY_SHA256;
  } catch (_) { return false; }
}

try {
  const entries = fs.readdirSync('/proc');
  if (!Array.isArray(entries)) throw observationError('proc', { code: 'INVALID_CONTENT' });
  const pids = [];
  for (const entry of entries) {
    if (typeof entry !== 'string' || !/^[0-9]+$/.test(entry)) continue;
    const pid = Number(entry);
    if (!Number.isSafeInteger(pid) || pid <= 0) throw observationError('proc', { code: 'INVALID_CONTENT' });
    pids.push(pid);
  }
  const rawProcs = [];
  for (const pid of pids) {
    const p = readProc(pid);
    if (p && p.state !== 'Z') rawProcs.push(p);
  }
  const scan = scanListeners(rawProcs.map((p) => p.pid));
  const gone = scan.disappeared;
  const procs = gone.size ? rawProcs.filter((p) => !gone.has(p.pid)) : rawProcs;
  const listeners = gone.size
    ? scan.listeners.map((l) => (l.pid !== null && gone.has(l.pid) ? Object.assign({}, l, { pid: null }) : l))
    : scan.listeners;
  const byPid = new Map(procs.map((p) => [p.pid, p]));
  const children = new Map();
  for (const p of procs) {
    if (!children.has(p.ppid)) children.set(p.ppid, []);
    children.get(p.ppid).push(p.pid);
  }
  const exactServers = [];
  const extraOpenCode = [];
  const exactServerPids = new Set(procs.filter(isExactServer).map((p) => p.pid));
  const expectedPtyPids = new Set(procs
    .filter((p) => isExpectedPtyDaemon(p, exactServerPids))
    .map((p) => p.pid));
  for (const p of procs) {
    if (isExactServer(p)) {
      const descendants = [];
      const stack = [...(children.get(p.pid) || [])];
      const seen = new Set();
      while (stack.length) {
        const childPid = stack.pop();
        if (seen.has(childPid)) continue;
        seen.add(childPid);
        const child = byPid.get(childPid);
        if (!child) continue;
        if (!expectedPtyPids.has(childPid)) {
          descendants.push({ pid: child.pid, ppid: child.ppid, comm: child.comm });
        }
        for (const next of (children.get(childPid) || [])) stack.push(next);
      }
      exactServers.push({ pid: p.pid, ppid: p.ppid, uid: p.uid, startTicks: p.startTicks, descendants });
    } else if (isOpenCodeProcess(p) && !expectedPtyPids.has(p.pid)) {
      const isService = p.argv.includes('serve') && p.argv.includes('--service');
      extraOpenCode.push({ pid: p.pid, ppid: p.ppid, kind: isService ? 'service' : 'other', startTicks: p.startTicks });
    }
  }
  const relayProcesses = procs.filter(relayMatches).map((p) => ({ pid: p.pid, ppid: p.ppid, startTicks: p.startTicks }));
  fs.writeSync(1, JSON.stringify({ ok: true, exactServers, extraOpenCode, listeners, relayProcesses }) + '\n');
} catch (e) {
  fs.writeSync(1, JSON.stringify({ ok: false, error: 'INSPECT_HELPER_FAILED' }) + '\n');
}
