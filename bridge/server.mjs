import http from 'node:http';
import { AlexaService } from './lib/alexaService.mjs';

const PORT = Number(process.env.PORT || 48731);
const HOST = '127.0.0.1';

const service = new AlexaService({
  proxyPort: Number(process.env.ALEXA_PROXY_PORT || 48732),
});

const sseClients = new Set();

function broadcastState(snapshot) {
  const payload = `event: state\ndata: ${JSON.stringify(snapshot)}\n\n`;
  for (const res of sseClients) {
    try {
      res.write(payload);
    } catch {
      sseClients.delete(res);
    }
  }
}

service.on('state', (snapshot) => {
  broadcastState(snapshot);
});

// SSE heartbeat every 25s to keep connections alive
const heartbeatTimer = setInterval(() => {
  for (const res of sseClients) {
    try {
      res.write(': keepalive\n\n');
    } catch {
      sseClients.delete(res);
    }
  }
}, 25000);

function sendJson(res, statusCode, body) {
  const json = JSON.stringify(body);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(json);
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let raw = '';
    req.on('data', (chunk) => {
      raw += chunk;
      if (raw.length > 64 * 1024) {
        reject(new Error('Request body too large'));
        req.destroy();
      }
    });
    req.on('end', () => {
      if (!raw.trim()) return resolve({});
      try {
        resolve(JSON.parse(raw));
      } catch {
        reject(new Error('Invalid JSON body'));
      }
    });
    req.on('error', reject);
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || '/', `http://${HOST}:${PORT}`);
  const { pathname } = url;

  try {
    if (req.method === 'GET' && pathname === '/health') {
      const snap = service.getSnapshot();
      return sendJson(res, 200, {
        ok: true,
        status: snap.status,
        wsConnected: snap.wsConnected,
        amazonPage: snap.amazonPage,
        proxyUrl: snap.proxyUrl,
      });
    }

    if (req.method === 'GET' && pathname === '/state') {
      return sendJson(res, 200, service.getSnapshot());
    }

    if (req.method === 'GET' && pathname === '/events') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache, no-transform',
        Connection: 'keep-alive',
      });
      res.write(`event: state\ndata: ${JSON.stringify(service.getSnapshot())}\n\n`);
      sseClients.add(res);
      req.on('close', () => {
        sseClients.delete(res);
      });
      return;
    }

    if (req.method === 'POST' && pathname === '/auth/start') {
      const body = await readJsonBody(req);
      const result = await service.startAuth(body.amazonPage, { locale: body.locale });
      return sendJson(res, 200, {
        ...result,
        state: service.getSnapshot(),
      });
    }

    if (req.method === 'POST' && pathname === '/auth/logout') {
      await service.logout();
      return sendJson(res, 200, { ok: true, state: service.getSnapshot() });
    }

    if (req.method === 'POST' && pathname === '/device/select') {
      const body = await readJsonBody(req);
      const snapshot = service.selectDevice(body.serialNumber);
      return sendJson(res, 200, snapshot);
    }

    if (req.method === 'POST' && pathname === '/playback/command') {
      const body = await readJsonBody(req);
      const snapshot = await service.sendPlaybackCommand({
        command: body.command,
        value: body.value,
        serialNumber: body.serialNumber,
      });
      return sendJson(res, 200, snapshot);
    }

    if (req.method === 'POST' && pathname === '/refresh') {
      const snapshot = await service.refreshAll();
      return sendJson(res, 200, snapshot);
    }

    sendJson(res, 404, { error: 'Not found' });
  } catch (err) {
    sendJson(res, 400, { error: err?.message || 'Request failed' });
  }
});

function shutdown() {
  clearInterval(heartbeatTimer);
  for (const res of sseClients) {
    try {
      res.end();
    } catch {
      // Ignore
    }
  }
  sseClients.clear();
  service.stop();
  server.close(() => {
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 1500).unref();
}

process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

server.listen(PORT, HOST, () => {
  console.log(`NowPlayingAMZ bridge listening on http://${HOST}:${PORT}`);
  service.boot().catch((err) => {
    console.error('Bridge boot error:', err);
  });
});
