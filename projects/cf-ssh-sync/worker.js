/**
 * cf-ssh-sync worker — an encrypted blob store for `sm`.
 *
 * The payload is encrypted on the client (age); the worker never sees plaintext.
 *
 *   GET  /data        latest ciphertext (+ X-Vault-Rev, X-Vault-Time)
 *   GET  /data?v=N    snapshot N (1..5)
 *   POST /data        upload ciphertext        (X-Sync-Token, optional If-Match)
 *   GET  /api/meta    { rev, updated, size, device }
 *   GET  /api/history [{ version, rev, timestamp, size, device }, ...]
 *   DELETE /api/history  drop every snapshot        (X-Sync-Token)
 *   GET  /            short usage text
 */

const MAX_VERSIONS = 5;
const MAX_BYTES = 25 * 1024 * 1024; // Cloudflare KV value limit

const json = (data, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' },
  });

const text = (body, status = 200) =>
  new Response(body, {
    status,
    headers: { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' },
  });

const authorized = (request, env) => {
  if (!env.SYNC_TOKEN) return true;
  return request.headers.get('X-Sync-Token') === env.SYNC_TOKEN;
};

const readMeta = async (env) => {
  const raw = await env.SSH_KV.get('ssh_payload_meta', { type: 'json' });
  return raw && typeof raw === 'object'
    ? raw
    : { rev: 0, updated: null, size: 0, device: null, history: [] };
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, '') || '/';

    if (!env.SSH_KV) return text('KV binding "SSH_KV" is not configured.', 500);

    if (path === '/' && request.method === 'GET') {
      return text(
        [
          'cf-ssh-sync vault (encrypted blob store)',
          '',
          '  GET  /data[?v=N]   download ciphertext',
          '  POST /data         upload ciphertext (X-Sync-Token)',
          '  GET  /api/meta     current revision',
          '  GET  /api/history  snapshot list',
          '  DELETE /api/history purge snapshots (X-Sync-Token)',
          '',
          'Use the "sm" client: sm push / sm pull / sm status.',
        ].join('\n')
      );
    }

    if (path === '/api/meta' && request.method === 'GET') {
      const meta = await readMeta(env);
      return json({
        rev: meta.rev || 0,
        updated: meta.updated,
        size: meta.size || 0,
        device: meta.device,
      });
    }

    if (path === '/api/history' && request.method === 'GET') {
      const meta = await readMeta(env);
      return json(Array.isArray(meta.history) ? meta.history : []);
    }

    // Delete every historical snapshot (used after changing the passphrase).
    if (path === '/api/history' && request.method === 'DELETE') {
      if (!authorized(request, env)) return json({ error: 'unauthorized' }, 401);
      for (let i = 1; i <= MAX_VERSIONS; i += 1) {
        await env.SSH_KV.delete(`ssh_payload_v${i}`);
      }
      const meta = await readMeta(env);
      await env.SSH_KV.put(
        'ssh_payload_meta',
        JSON.stringify({ ...meta, history: [] })
      );
      return new Response(null, { status: 204, headers: { 'Cache-Control': 'no-store' } });
    }

    if (path === '/data' && request.method === 'GET') {
      const version = url.searchParams.get('v');
      let key = 'ssh_payload';
      if (version !== null) {
        const num = Number.parseInt(version, 10);
        if (!Number.isInteger(num) || num < 1 || num > MAX_VERSIONS) {
          return text(`Invalid version. Allowed: 1..${MAX_VERSIONS}.`, 400);
        }
        key = `ssh_payload_v${num}`;
      }
      const data = await env.SSH_KV.get(key, { type: 'arrayBuffer' });
      if (!data) return text('No snapshot for that version.', 404);

      const meta = await readMeta(env);
      return new Response(data, {
        headers: {
          'Content-Type': 'application/octet-stream',
          'Cache-Control': 'no-store, no-cache, must-revalidate',
          'X-Vault-Version': version ? `v${version}` : 'latest',
          'X-Vault-Rev': String(meta.rev || 0),
          'X-Vault-Time': meta.updated || '',
        },
      });
    }

    if (path === '/data' && request.method === 'POST') {
      if (!authorized(request, env)) return json({ error: 'unauthorized' }, 401);

      const body = await request.arrayBuffer();
      if (body.byteLength === 0) return json({ error: 'empty payload' }, 400);
      if (body.byteLength > MAX_BYTES) return json({ error: 'payload too large' }, 413);

      const meta = await readMeta(env);
      const currentRev = meta.rev || 0;

      if (!request.headers.get('X-Force')) {
        const ifMatch = request.headers.get('If-Match');
        if (ifMatch !== null && ifMatch !== String(currentRev)) {
          return json({ error: 'conflict', rev: currentRev }, 409);
        }
      }

      // Rotate snapshots: v4 -> v5 ... v1 -> v2, then store the current payload as v1.
      const current = await env.SSH_KV.get('ssh_payload', { type: 'arrayBuffer' });
      if (current && current.byteLength > 0) {
        for (let i = MAX_VERSIONS - 1; i >= 1; i -= 1) {
          const previous = await env.SSH_KV.get(`ssh_payload_v${i}`, { type: 'arrayBuffer' });
          if (previous) await env.SSH_KV.put(`ssh_payload_v${i + 1}`, previous);
        }
        await env.SSH_KV.put('ssh_payload_v1', current);
      }

      await env.SSH_KV.put('ssh_payload', body);

      const nextRev = currentRev + 1;
      const device = request.headers.get('X-Device') || 'unknown';
      const now = new Date().toISOString();

      const history = [{ version: 0, rev: nextRev, timestamp: now, size: body.byteLength, device }];
      for (const entry of Array.isArray(meta.history) ? meta.history : []) {
        if (history.length >= MAX_VERSIONS) break;
        history.push({ ...entry, version: history.length });
      }

      await env.SSH_KV.put(
        'ssh_payload_meta',
        JSON.stringify({ rev: nextRev, updated: now, size: body.byteLength, device, history })
      );

      return new Response(null, {
        status: 200,
        headers: {
          'X-Vault-Rev': String(nextRev),
          'X-Vault-Time': now,
          'Cache-Control': 'no-store',
        },
      });
    }

    return text('Not found.', 404);
  },
};
