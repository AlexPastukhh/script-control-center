'use strict';
const fs = require('fs');
const http = require('http');

const HOST = '127.0.0.1';
const PORT = 4096;
const MAX_BODY = 2 * 1024 * 1024;
const TIMEOUT_MS = 5000;

function isObject(v) { return v !== null && typeof v === 'object' && !Array.isArray(v); }
function finish(obj) {
  try { fs.writeSync(1, JSON.stringify(obj) + '\n'); } catch (_) {}
  process.exit(0);
}
function getJson(path, authHeader) {
  return new Promise((resolve) => {
    let done = false;
    function complete(value) { if (!done) { done = true; resolve(value); } }
    const req = http.request({
      host: HOST, port: PORT, method: 'GET', path,
      headers: { Authorization: authHeader, Accept: 'application/json', Connection: 'close' },
      agent: false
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
        if (res.statusCode !== 200) {
          if (res.statusCode === 401) complete({ ok: false, code: 'AUTH_FAILED' });
          else complete({ ok: false, code: 'HTTP_' + String(res.statusCode) });
          return;
        }
        const text = Buffer.concat(chunks).toString('utf8');
        if (!text || text.trim().startsWith('<')) { complete({ ok: false, code: 'NON_JSON_RESPONSE' }); return; }
        try {
          complete({ ok: true, json: JSON.parse(text) });
        } catch (_) { complete({ ok: false, code: 'INVALID_JSON' }); }
      });
      res.on('error', () => complete({ ok: false, code: 'NETWORK_ERROR' }));
    });
    req.setTimeout(TIMEOUT_MS, () => { req.destroy(); complete({ ok: false, code: 'TIMEOUT' }); });
    req.on('error', () => complete({ ok: false, code: 'NETWORK_ERROR' }));
    req.end();
  });
}
function parseInfo(result) {
  if (!result.ok) return result;
  const v = result.json;
  if (!isObject(v) || typeof v.version !== 'string' ||
      !/^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$/.test(v.version) ||
      !Number.isInteger(v.pid) || v.pid <= 0) return { ok: false, code: 'INVALID_SHAPE' };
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
    const auth = 'Basic ' + Buffer.from('opencode:' + input.password, 'utf8').toString('base64');
    const info = parseInfo(await getJson('/api/info', auth));
    if (!info.ok) {
      finish({ ok: true, info, active: { ok: false, code: 'SKIPPED' }, shell: { ok: false, code: 'SKIPPED' }, permission: { ok: false, code: 'SKIPPED' }, form: { ok: false, code: 'SKIPPED' } });
      return;
    }
    const [active, shell, permission, form] = await Promise.all([
      getJson('/api/session/active', auth).then(parseMapResult),
      getJson('/api/shell', auth).then(parseArrayResult),
      getJson('/api/permission/request', auth).then(parseArrayResult),
      getJson('/api/form', auth).then(parseArrayResult)
    ]);
    finish({ ok: true, info, active, shell, permission, form });
  } catch (_) {
    finish({ ok: false, error: 'PROBE_HELPER_FAILED' });
  }
})();
