'use strict';
const fs = require('fs');
const http = require('http');

const HOST = '127.0.0.1';
const PORT = 4096;
const MAX_BODY = 2 * 1024 * 1024;
const TIMEOUT_MS = 5000;
const SUPPORTED_SERVER_VERSIONS = ['2.5.1'];

function isObject(v) { return v !== null && typeof v === 'object' && !Array.isArray(v); }
function finish(obj) {
  try { fs.writeSync(1, JSON.stringify(obj) + '\n'); } catch (_) {}
  process.exit(0);
}
function rawRequest(path, authHeader) {
  return new Promise((resolve) => {
    let done = false;
    function complete(value) { if (!done) { done = true; resolve(value); } }
    const headers = { Accept: 'application/json', Connection: 'close' };
    if (authHeader) headers.Authorization = authHeader;
    const req = http.request({
      host: HOST, port: PORT, method: 'GET', path, headers, agent: false
    }, (res) => {
      const chunks = [];
      let total = 0;
      res.on('data', (chunk) => {
        total += chunk.length;
        if (total > MAX_BODY) { req.destroy(); complete({ ok: false, code: 'BODY_TOO_LARGE' }); return; }
        chunks.push(chunk);
      });
      res.on('end', () => {
        if (done) return;
        complete({ ok: true, status: res.statusCode, text: Buffer.concat(chunks).toString('utf8') });
      });
      res.on('error', () => complete({ ok: false, code: 'NETWORK_ERROR' }));
    });
    req.setTimeout(TIMEOUT_MS, () => { req.destroy(); complete({ ok: false, code: 'TIMEOUT' }); });
    req.on('error', () => complete({ ok: false, code: 'NETWORK_ERROR' }));
    req.end();
  });
}
function getJson(path, authHeader) {
  return rawRequest(path, authHeader).then((raw) => {
    if (!raw.ok) return raw;
    if (raw.status !== 200) {
      if (raw.status === 401) return { ok: false, code: 'AUTH_FAILED' };
      return { ok: false, code: 'HTTP_' + String(raw.status) };
    }
    if (!raw.text || raw.text.trim().startsWith('<')) return { ok: false, code: 'NON_JSON_RESPONSE' };
    try {
      return { ok: true, json: JSON.parse(raw.text) };
    } catch (_) { return { ok: false, code: 'INVALID_JSON' }; }
  });
}
async function checkUnauthenticated() {
  const raw = await rawRequest('/api/info', '');
  if (!raw.ok) return { ok: false, code: raw.code };
  if (raw.status !== 401) {
    return { ok: false, code: raw.status === 200 ? 'UNAUTH_ACCEPTED' : 'UNAUTH_STATUS_' + String(raw.status) };
  }
  let body;
  try { body = JSON.parse(raw.text); } catch (_) { return { ok: false, code: 'UNAUTH_BODY_INVALID' }; }
  if (!isObject(body) || body._tag !== 'UnauthorizedError') return { ok: false, code: 'UNAUTH_BODY_INVALID' };
  return { ok: true };
}
function parseInfo(result) {
  if (!result.ok) return result;
  const v = result.json;
  if (!isObject(v) || typeof v.version !== 'string' ||
      !SUPPORTED_SERVER_VERSIONS.includes(v.version) ||
      !Number.isInteger(v.pid) || v.pid <= 0) {
    if (isObject(v) && typeof v.version === 'string' && !SUPPORTED_SERVER_VERSIONS.includes(v.version)) {
      return { ok: false, code: 'VERSION_UNSUPPORTED' };
    }
    return { ok: false, code: 'INVALID_SHAPE' };
  }
  return { ok: true, version: v.version, pid: v.pid };
}
function parseMapResult(result) {
  if (!result.ok) return result;
  const v = result.json;
  if (!isObject(v) || !isObject(v.data)) return { ok: false, code: 'INVALID_SHAPE' };
  return { ok: true, count: Object.keys(v.data).length };
}
function parseArrayResult(result) {
  if (!result.ok) return result;
  const v = result.json;
  if (!isObject(v) || !Array.isArray(v.data)) return { ok: false, code: 'INVALID_SHAPE' };
  return { ok: true, count: v.data.length };
}

(async () => {
  try {
    const raw = fs.readFileSync(0, 'utf8');
    if (raw.length <= 0 || raw.length > 65536) finish({ ok: false, error: 'INPUT_INVALID' });
    let input;
    try { input = JSON.parse(raw); } catch (_) { finish({ ok: false, error: 'INPUT_INVALID' }); }
    if (!input || typeof input.password !== 'string' || input.password.length === 0 ||
        input.password.length > 4096 || /[\x00\r\n]/.test(input.password)) {
      finish({ ok: false, error: 'PASSWORD_INVALID' });
    }
    const unauth = await checkUnauthenticated();
    if (!unauth.ok) {
      finish({
        ok: true, unauth,
        info: { ok: false, code: 'UNAUTH_CHECK_FAILED' },
        active: { ok: false, code: 'SKIPPED' },
        shell: { ok: false, code: 'SKIPPED' },
        permission: { ok: false, code: 'SKIPPED' },
        form: { ok: false, code: 'SKIPPED' }
      });
      return;
    }
    const auth = 'Basic ' + Buffer.from('opencode:' + input.password, 'utf8').toString('base64');
    const info = parseInfo(await getJson('/api/info', auth));
    if (!info.ok) {
      finish({
        ok: true, unauth, info,
        active: { ok: false, code: 'SKIPPED' }, shell: { ok: false, code: 'SKIPPED' },
        permission: { ok: false, code: 'SKIPPED' }, form: { ok: false, code: 'SKIPPED' }
      });
      return;
    }
    const [active, shell, permission, form] = await Promise.all([
      getJson('/api/session/active', auth).then(parseMapResult),
      getJson('/api/shell', auth).then(parseArrayResult),
      getJson('/api/permission/request', auth).then(parseArrayResult),
      getJson('/api/form', auth).then(parseArrayResult)
    ]);
    finish({ ok: true, unauth, info, active, shell, permission, form });
  } catch (_) {
    finish({ ok: false, error: 'PROBE_HELPER_FAILED' });
  }
})();
