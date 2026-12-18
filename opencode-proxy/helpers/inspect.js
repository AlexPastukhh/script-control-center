'use strict';
const fs = require('fs');
const crypto = require('crypto');

const EXPECTED_EXE = '/workspace/repo/.fortis-opencode/lib/node_modules/@opencode/cli/bin/opencode.exe';
const EXPECTED_ARGV0 = '/workspace/repo/.fortis-opencode/bin/opencode';
const EXPECTED_ARGS = ['serve', '--hostname', '127.0.0.1', '--port', '4096'];
const EXPECTED_CONFIG = '/workspace/repo/.fortis-opencode/config';
const EXPECTED_DATA = '/workspace/repo/.fortis-opencode/data';
const EXPECTED_STATE = '/workspace/repo/.fortis-opencode/state';
const EXPECTED_HOME = '/home/node';
const EXPECTED_CWD = '/workspace/repo';
const EXPECTED_UID = 1000;
const RELAY_SHA256 = 'dbec845fd520d184ba621e139841c5a6f5520624d44a9153f578e14b47d48d0c';

function readText(path) {
  try { return fs.readFileSync(path, 'utf8'); } catch (_) { return null; }
}
function splitNull(text) {
  if (text === null) return [];
  const parts = text.split('\0');
  if (parts.length && parts[parts.length - 1] === '') parts.pop();
  return parts;
}
function readStat(pid) {
  const text = readText('/proc/' + pid + '/stat');
  if (!text) return null;
  const close = text.lastIndexOf(')');
  if (close < 0) return null;
  const rest = text.slice(close + 2).split(' ');
  if (rest.length < 20) return null;
  return { state: rest[0], ppid: Number(rest[1]), startTicks: rest[19] };
}
function readUid(pid) {
  const text = readText('/proc/' + pid + '/status');
  if (!text) return null;
  const m = text.match(/^Uid:\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)/m);
  return m ? { uid: Number(m[1]), euid: Number(m[2]) } : null;
}
function readProc(pid) {
  const stat = readStat(pid);
  if (!stat) return null;
  const uidInfo = readUid(pid);
  if (!uidInfo) return null;
  const argv = splitNull(readText('/proc/' + pid + '/cmdline'));
  let exe = '';
  try { exe = fs.readlinkSync('/proc/' + pid + '/exe'); } catch (_) { exe = ''; }
  let cwd = '';
  try { cwd = fs.readlinkSync('/proc/' + pid + '/cwd'); } catch (_) { cwd = ''; }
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
  let comm = '';
  try { comm = fs.readFileSync('/proc/' + pid + '/comm', 'utf8').trim(); } catch (_) { comm = ''; }
  return { pid, state: stat.state, ppid: stat.ppid, startTicks: stat.startTicks, uid: uidInfo.uid, euid: uidInfo.euid, argv, exe, cwd, env, hasPassword, comm };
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
  for (const pid of pidList) {
    let fds = [];
    try { fds = fs.readdirSync('/proc/' + pid + '/fd'); } catch (_) { continue; }
    for (const fd of fds) {
      let target = '';
      try { target = fs.readlinkSync('/proc/' + pid + '/fd/' + fd); } catch (_) { continue; }
      if (target.startsWith('socket:[') && target.endsWith(']')) {
        const inode = target.slice(8, -1);
        if (!inodePid.has(inode)) inodePid.set(inode, pid);
      }
    }
  }
  const result = [];
  for (const spec of [{ file: '/proc/net/tcp', family: 'tcp' }, { file: '/proc/net/tcp6', family: 'tcp6' }]) {
    const text = readText(spec.file);
    if (!text) continue;
    for (const line of text.split('\n').slice(1)) {
      const parts = line.trim().split(/\s+/);
      if (parts.length < 10) continue;
      if (parts[3] !== '0A') continue;
      const local = parts[1].split(':');
      if (local.length !== 2) continue;
      const port = parseInt(local[1], 16);
      const inode = parts[9];
      const address = spec.family === 'tcp' ? decodeV4(local[0]) : decodeV6(local[0]);
      result.push({ family: spec.family, address, port, pid: inodePid.has(inode) ? inodePid.get(inode) : null });
    }
  }
  return result;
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
  const pids = fs.readdirSync('/proc').filter((x) => /^[0-9]+$/.test(x)).map((x) => Number(x));
  const procs = [];
  for (const pid of pids) {
    const p = readProc(pid);
    if (p && p.state !== 'Z') procs.push(p);
  }
  const byPid = new Map(procs.map((p) => [p.pid, p]));
  const children = new Map();
  for (const p of procs) {
    if (!children.has(p.ppid)) children.set(p.ppid, []);
    children.get(p.ppid).push(p.pid);
  }
  const exactServers = [];
  const extraOpenCode = [];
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
        descendants.push({ pid: child.pid, ppid: child.ppid, comm: child.comm });
        for (const next of (children.get(childPid) || [])) stack.push(next);
      }
      exactServers.push({ pid: p.pid, ppid: p.ppid, uid: p.uid, startTicks: p.startTicks, descendants });
    } else if (isOpenCodeProcess(p)) {
      const isService = p.argv.includes('serve') && p.argv.includes('--service');
      extraOpenCode.push({ pid: p.pid, ppid: p.ppid, kind: isService ? 'service' : 'other', startTicks: p.startTicks });
    }
  }
  const listeners = scanListeners(procs.map((p) => p.pid));
  const relayProcesses = procs.filter(relayMatches).map((p) => ({ pid: p.pid, ppid: p.ppid, startTicks: p.startTicks }));
  fs.writeSync(1, JSON.stringify({ ok: true, exactServers, extraOpenCode, listeners, relayProcesses }) + '\n');
} catch (e) {
  fs.writeSync(1, JSON.stringify({ ok: false, error: 'INSPECT_HELPER_FAILED' }) + '\n');
}
