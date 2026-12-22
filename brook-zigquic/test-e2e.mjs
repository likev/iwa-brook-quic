#!/usr/bin/env node
/**
 * Live End-to-End Verification Suite for brook-zigquic against brook-quicserver.go
 *
 * Tests:
 *   1. WithoutBrook (default) mode with separate --socks5 and --http listeners:
 *      - SOCKS5 TCP CONNECT IPv4 (ATYP 0x01)
 *      - SOCKS5 TCP CONNECT Domain (ATYP 0x03, localhost)
 *      - HTTP CONNECT tunnel
 *      - Plain HTTP forward proxy (GET + POST)
 *      - Large 4 MiB full-duplex transfer with SHA-256 integrity + half-close
 *      - 20 concurrent simultaneous streams multiplexed over QUIC with per-stream SHA-256
 *      - Graceful error handling when target refuses connection (SOCKS5 + HTTP CONNECT)
 *        + subsequent healthy connection confirming client & QUIC session stay intact
 *   2. Unified --auto-detect port mode (SOCKS5 IPv4, SOCKS5 Domain, HTTP CONNECT, plain HTTP on 1 port)
 *   3. Standard Brook mode (--with-brook against -withoutBrookProtocol=false server):
 *      - SOCKS5 echo, HTTP CONNECT echo, 2 MiB SHA-256 integrity
 *      - Wrong password rejection (clean error, no hang/crash)
 */

import { spawn } from 'node:child_process';
import net from 'node:net';
import dgram from 'node:dgram';
import http from 'node:http';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CLIENT_BIN = process.env.BROOK_ZIGQUIC_BIN || path.join(__dirname, 'zig-out', 'release', 'brook-zigquic-linux-x86_64');
const SERVER_BIN = process.env.BROOK_SERVER_BIN || path.resolve(__dirname, '..', 'brook-quicserver.go', 'brook-quicserver');

const activeProcs = new Set();

function cleanupAll() {
  for (const p of activeProcs) {
    try { p.kill('SIGKILL'); } catch {}
  }
  activeProcs.clear();
}
process.on('SIGINT', () => { cleanupAll(); process.exit(130); });
process.on('SIGTERM', () => { cleanupAll(); process.exit(143); });

async function getFreeTcpPort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

async function getFreeUdpAndTcpPort() {
  // brook-quicserver binds BOTH UDP and TCP on the exact same port.
  for (let attempt = 0; attempt < 20; attempt++) {
    const port = await getFreeTcpPort();
    const ok = await new Promise((resolve) => {
      const udp = dgram.createSocket('udp4');
      udp.on('error', () => resolve(false));
      udp.bind(port, '127.0.0.1', () => {
        udp.close(() => resolve(true));
      });
    });
    if (ok) return port;
  }
  throw new Error('Could not find a free port for both TCP and UDP');
}

function startEchoServer() {
  return new Promise((resolve, reject) => {
    const server = net.createServer({ allowHalfOpen: true }, (sock) => {
      sock.on('error', () => {});
      sock.on('data', (chunk) => {
        if (!sock.writableEnded) {
          const ok = sock.write(chunk);
          if (!ok) {
            sock.pause();
            sock.once('drain', () => sock.resume());
          }
        }
      });
      sock.on('end', () => {
        if (!sock.writableEnded) sock.end();
      });
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      resolve({ server, port: server.address().port });
    });
  });
}

function startHttpTargetServer() {
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        const body = Buffer.concat(chunks).toString('utf8');
        const payload = JSON.stringify({
          ok: true,
          method: req.method,
          url: req.url,
          host: req.headers.host || '',
          body,
        });
        res.writeHead(200, {
          'Content-Type': 'application/json',
          'Content-Length': Buffer.byteLength(payload),
          'Connection': 'close',
        });
        res.end(payload);
      });
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      resolve({ server, port: server.address().port });
    });
  });
}

async function startBrookServer({ port, password, withoutBrook = true }) {
  const args = [
    '-l', `127.0.0.1:${port}`,
    '-p', password,
    `-withoutBrookProtocol=${withoutBrook ? 'true' : 'false'}`,
    '-tcp-timeout', '30',
  ];
  const proc = spawn(SERVER_BIN, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, NO_AUTOCERT: '1' },
  });
  activeProcs.add(proc);

  let logs = '';
  const ready = new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error(`Timed out waiting for brook-quicserver on ${port}. Logs:\n${logs}`));
    }, 8000);
    const onData = (buf) => {
      logs += buf.toString('utf8');
      if (logs.includes('listening on') || logs.includes('Endpoints:')) {
        clearTimeout(timer);
        resolve();
      }
    };
    proc.stdout.on('data', onData);
    proc.stderr.on('data', onData);
    proc.on('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`brook-quicserver exited early (code=${code}). Logs:\n${logs}`));
    });
  });

  await ready;
  return {
    proc,
    getLogs: () => logs,
    stop: async () => {
      if (!activeProcs.has(proc)) return;
      activeProcs.delete(proc);
      await new Promise((res) => {
        const t = setTimeout(() => { try { proc.kill('SIGKILL'); } catch {} res(); }, 2000);
        proc.once('exit', () => { clearTimeout(t); res(); });
        try { proc.kill('SIGTERM'); } catch { clearTimeout(t); res(); }
      });
    },
  };
}

async function waitForPortListening(port, proc, getLogs, timeoutMs = 8000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (proc.exitCode !== null) {
      throw new Error(`brook-zigquic exited early (code=${proc.exitCode}). Logs:\n${getLogs()}`);
    }
    const connected = await new Promise((resolve) => {
      const sock = net.createConnection({ host: '127.0.0.1', port });
      sock.once('connect', () => { sock.destroy(); resolve(true); });
      sock.once('error', () => { sock.destroy(); resolve(false); });
    });
    if (connected) return;
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(`Timed out waiting for brook-zigquic port ${port}. Logs:\n${getLogs()}`);
}

async function startZigClient(args, waitPort) {
  const proc = spawn(CLIENT_BIN, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  activeProcs.add(proc);

  let logs = '';
  let sawListening = false;
  const onData = (buf) => {
    logs += buf.toString('utf8');
    if (logs.toLowerCase().includes('listening') || logs.includes(`:${waitPort}`)) {
      sawListening = true;
    }
  };
  proc.stdout.on('data', onData);
  proc.stderr.on('data', onData);

  // Wait up to 3s for startup log, then confirm TCP port is listening
  const logDeadline = Date.now() + 3000;
  while (!sawListening && Date.now() < logDeadline) {
    if (proc.exitCode !== null) {
      throw new Error(`brook-zigquic exited early (code=${proc.exitCode}). Logs:\n${logs}`);
    }
    await new Promise((r) => setTimeout(r, 30));
  }
  await waitForPortListening(waitPort, proc, () => logs, 5000);

  return {
    proc,
    getLogs: () => logs,
    stop: async () => {
      if (!activeProcs.has(proc)) return;
      activeProcs.delete(proc);
      await new Promise((res) => {
        const t = setTimeout(() => { try { proc.kill('SIGKILL'); } catch {} res(); }, 2000);
        proc.once('exit', () => { clearTimeout(t); res(); });
        try { proc.kill('SIGTERM'); } catch { clearTimeout(t); res(); }
      });
    },
  };
}

function connectTcp(port, timeoutMs = 5000) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: '127.0.0.1', port });
    const timer = setTimeout(() => {
      sock.destroy();
      reject(new Error(`TCP connect to 127.0.0.1:${port} timed out`));
    }, timeoutMs);
    sock.once('connect', () => { clearTimeout(timer); resolve(sock); });
    sock.once('error', (e) => { clearTimeout(timer); reject(e); });
  });
}

class SocketReader {
  constructor(sock) {
    this.sock = sock;
    this.buf = Buffer.alloc(0);
    this.ended = false;
    this.err = null;
    this.waiters = [];

    sock.on('data', (chunk) => {
      this.buf = this.buf.length === 0 ? chunk : Buffer.concat([this.buf, chunk]);
      this._flush();
    });
    sock.on('end', () => {
      this.ended = true;
      this._flush();
    });
    sock.on('close', () => {
      this.ended = true;
      this._flush();
    });
    sock.on('error', (e) => {
      this.err = e;
      this.ended = true;
      this._flush();
    });
  }

  _flush() {
    while (this.waiters.length > 0) {
      const w = this.waiters[0];
      if (w.type === 'exact') {
        if (this.buf.length >= w.n) {
          this.waiters.shift();
          clearTimeout(w.timer);
          const out = this.buf.subarray(0, w.n);
          this.buf = this.buf.subarray(w.n);
          w.resolve(out);
          continue;
        }
        if (this.err) {
          this.waiters.shift();
          clearTimeout(w.timer);
          w.reject(this.err);
          continue;
        }
        if (this.ended) {
          this.waiters.shift();
          clearTimeout(w.timer);
          w.reject(new Error(`EOF before reading ${w.n} bytes (got ${this.buf.length})`));
          continue;
        }
        break;
      } else if (w.type === 'until') {
        const idx = this.buf.indexOf(w.delim);
        if (idx !== -1) {
          this.waiters.shift();
          clearTimeout(w.timer);
          const endIdx = idx + w.delim.length;
          const out = this.buf.subarray(0, endIdx);
          this.buf = this.buf.subarray(endIdx);
          w.resolve(out);
          continue;
        }
        if (this.err) {
          this.waiters.shift();
          clearTimeout(w.timer);
          w.reject(this.err);
          continue;
        }
        if (this.ended) {
          this.waiters.shift();
          clearTimeout(w.timer);
          w.reject(new Error(`EOF before delimiter (buffered ${this.buf.length} bytes)`));
          continue;
        }
        break;
      } else if (w.type === 'all') {
        if (this.err && this.buf.length === 0) {
          this.waiters.shift();
          clearTimeout(w.timer);
          w.reject(this.err);
          continue;
        }
        if (this.ended) {
          this.waiters.shift();
          clearTimeout(w.timer);
          const out = this.buf;
          this.buf = Buffer.alloc(0);
          w.resolve(out);
          continue;
        }
        break;
      }
    }
  }

  readExact(n, timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.waiters.findIndex((x) => x.timer === timer);
        if (i >= 0) this.waiters.splice(i, 1);
        reject(new Error(`Timed out reading ${n} bytes (have ${this.buf.length})`));
      }, timeoutMs);
      this.waiters.push({ type: 'exact', n, resolve, reject, timer });
      this._flush();
    });
  }

  readUntil(delim, timeoutMs = 15000) {
    const delimBuf = Buffer.isBuffer(delim) ? delim : Buffer.from(delim);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.waiters.findIndex((x) => x.timer === timer);
        if (i >= 0) this.waiters.splice(i, 1);
        reject(new Error(`Timed out waiting for delimiter (have ${this.buf.length} bytes)`));
      }, timeoutMs);
      this.waiters.push({ type: 'until', delim: delimBuf, resolve, reject, timer });
      this._flush();
    });
  }

  readAll(timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.waiters.findIndex((x) => x.timer === timer);
        if (i >= 0) this.waiters.splice(i, 1);
        reject(new Error(`Timed out reading until EOF (have ${this.buf.length} bytes)`));
      }, timeoutMs);
      this.waiters.push({ type: 'all', resolve, reject, timer });
      this._flush();
    });
  }
}

async function socks5Connect(proxyPort, { atyp, host, port }) {
  const sock = await connectTcp(proxyPort);
  const reader = new SocketReader(sock);

  // Greeting: VER=5, NMETHODS=1, NO_AUTH=0
  sock.write(Buffer.from([0x05, 0x01, 0x00]));
  const methodReply = await reader.readExact(2);
  assert.deepEqual(methodReply, Buffer.from([0x05, 0x00]), 'SOCKS5 method reply must be 05 00');

  // CONNECT request
  const portBuf = Buffer.alloc(2);
  portBuf.writeUInt16BE(port, 0);
  let addrPart;
  if (atyp === 0x01) {
    addrPart = Buffer.from(host.split('.').map((x) => parseInt(x, 10)));
    assert.equal(addrPart.length, 4);
  } else if (atyp === 0x03) {
    const dom = Buffer.from(host, 'utf8');
    addrPart = Buffer.concat([Buffer.from([dom.length]), dom]);
  } else {
    throw new Error(`Unsupported atyp ${atyp}`);
  }
  const req = Buffer.concat([Buffer.from([0x05, 0x01, 0x00, atyp]), addrPart, portBuf]);
  sock.write(req);

  const head4 = await reader.readExact(4);
  assert.equal(head4[0], 0x05, 'SOCKS5 reply version must be 5');
  const rep = head4[1];
  const repAtyp = head4[3];
  if (repAtyp === 0x01) {
    await reader.readExact(4 + 2);
  } else if (repAtyp === 0x04) {
    await reader.readExact(16 + 2);
  } else if (repAtyp === 0x03) {
    const l = (await reader.readExact(1))[0];
    await reader.readExact(l + 2);
  }
  return { sock, reader, rep };
}

async function httpConnect(proxyPort, targetHost, targetPort) {
  const sock = await connectTcp(proxyPort);
  const reader = new SocketReader(sock);
  sock.write(`CONNECT ${targetHost}:${targetPort} HTTP/1.1\r\nHost: ${targetHost}:${targetPort}\r\n\r\n`);
  const respBuf = await reader.readUntil('\r\n\r\n');
  const respText = respBuf.toString('utf8');
  const statusLine = respText.split('\r\n')[0];
  return { sock, reader, statusLine, respText };
}

async function testSocks5Echo(proxyPort, { atyp, host, port }, payloadSize = 4096) {
  const { sock, reader, rep } = await socks5Connect(proxyPort, { atyp, host, port });
  try {
    assert.equal(rep, 0x00, `Expected SOCKS5 REP=0x00, got 0x${rep.toString(16)}`);
    const payload = crypto.randomBytes(payloadSize);
    const expectedHash = crypto.createHash('sha256').update(payload).digest('hex');

    // Write in chunks while reading concurrently for large transfers
    const recvPromise = reader.readAll(30000);
    sock.write(payload);
    sock.end(); // Half-close write side (FIN)

    const echoed = await recvPromise;
    assert.equal(echoed.length, payload.length, `Echo byte count mismatch: got ${echoed.length}, want ${payload.length}`);
    const actualHash = crypto.createHash('sha256').update(echoed).digest('hex');
    assert.equal(actualHash, expectedHash, 'SHA-256 mismatch on echoed data');
  } finally {
    sock.destroy();
  }
}

async function testHttpConnectEcho(proxyPort, targetHost, targetPort, payloadSize = 4096) {
  const { sock, reader, statusLine } = await httpConnect(proxyPort, targetHost, targetPort);
  try {
    assert.ok(statusLine.includes(' 200 '), `Expected HTTP 200, got: ${statusLine}`);
    const payload = crypto.randomBytes(payloadSize);
    const expectedHash = crypto.createHash('sha256').update(payload).digest('hex');

    const recvPromise = reader.readAll(30000);
    sock.write(payload);
    sock.end();

    const echoed = await recvPromise;
    assert.equal(echoed.length, payload.length, `HTTP CONNECT echo length mismatch: ${echoed.length} vs ${payload.length}`);
    const actualHash = crypto.createHash('sha256').update(echoed).digest('hex');
    assert.equal(actualHash, expectedHash, 'SHA-256 mismatch on HTTP CONNECT echo');
  } finally {
    sock.destroy();
  }
}

async function testPlainHttpProxy(proxyPort, targetPort) {
  // 1. Plain HTTP GET
  {
    const sock = await connectTcp(proxyPort);
    const reader = new SocketReader(sock);
    try {
      sock.write(
        `GET http://127.0.0.1:${targetPort}/hello?via=brook-zigquic HTTP/1.1\r\n` +
        `Host: 127.0.0.1:${targetPort}\r\n` +
        `Proxy-Connection: close\r\n` +
        `Connection: close\r\n\r\n`
      );
      const raw = (await reader.readAll(10000)).toString('utf8');
      const sep = raw.indexOf('\r\n\r\n');
      assert.ok(sep > 0, `Invalid HTTP response: ${raw}`);
      const headers = raw.slice(0, sep);
      const body = raw.slice(sep + 4);
      assert.ok(headers.startsWith('HTTP/1.1 200'), `Expected 200 OK, got: ${headers}`);
      const json = JSON.parse(body);
      assert.equal(json.ok, true);
      assert.equal(json.method, 'GET');
      assert.equal(json.url, '/hello?via=brook-zigquic');
    } finally {
      sock.destroy();
    }
  }

  // 2. Plain HTTP POST with body
  {
    const sock = await connectTcp(proxyPort);
    const reader = new SocketReader(sock);
    try {
      const postBody = 'hello-plain-http-post-payload-12345';
      sock.write(
        `POST http://127.0.0.1:${targetPort}/echo HTTP/1.1\r\n` +
        `Host: 127.0.0.1:${targetPort}\r\n` +
        `Content-Length: ${Buffer.byteLength(postBody)}\r\n` +
        `Connection: close\r\n\r\n` +
        postBody
      );
      const raw = (await reader.readAll(10000)).toString('utf8');
      const sep = raw.indexOf('\r\n\r\n');
      assert.ok(sep > 0, `Invalid HTTP POST response: ${raw}`);
      const json = JSON.parse(raw.slice(sep + 4));
      assert.equal(json.ok, true);
      assert.equal(json.method, 'POST');
      assert.equal(json.url, '/echo');
      assert.equal(json.body, postBody);
    } finally {
      sock.destroy();
    }
  }
}

let passed = 0;
function ok(msg) {
  passed++;
  console.log(`  ✅ ${msg}`);
}

console.log('=== brook-zigquic Live End-to-End Verification ===');
console.log(`Client binary: ${CLIENT_BIN}`);
console.log(`Server binary: ${SERVER_BIN}`);

const echoSrv = await startEchoServer();
const httpSrv = await startHttpTargetServer();
const refusedPort = await getFreeTcpPort(); // Closed immediately -> ECONNREFUSED

try {
  // ==========================================================================
  // Suite 1: WithoutBrook (default) mode with separate --socks5 and --http
  // ==========================================================================
  console.log('\n[Suite 1] WithoutBrook (default) mode — separate SOCKS5 & HTTP listeners');
  const quicPort1 = await getFreeUdpAndTcpPort();
  const socksPort1 = await getFreeTcpPort();
  const httpPort1 = await getFreeTcpPort();
  const pass1 = 'e2e-withoutbrook-pass-2026';

  const srv1 = await startBrookServer({ port: quicPort1, password: pass1, withoutBrook: true });
  const cli1 = await startZigClient([
    '-s', `127.0.0.1:${quicPort1}`,
    '-p', pass1,
    '--socks5', `127.0.0.1:${socksPort1}`,
    '--http', `127.0.0.1:${httpPort1}`,
    '--insecure',
  ], socksPort1);

  try {
    // 1a. SOCKS5 IPv4 (ATYP 0x01)
    await testSocks5Echo(socksPort1, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, 8192);
    ok('SOCKS5 TCP CONNECT IPv4 (ATYP 0x01) echo + half-close');

    // 1b. SOCKS5 Domain (ATYP 0x03)
    await testSocks5Echo(socksPort1, { atyp: 0x03, host: 'localhost', port: echoSrv.port }, 8192);
    ok('SOCKS5 TCP CONNECT Domain (ATYP 0x03, localhost) echo + half-close');

    // 1c. HTTP CONNECT
    await testHttpConnectEcho(httpPort1, '127.0.0.1', echoSrv.port, 8192);
    ok('HTTP CONNECT tunnel echo + half-close');

    // 1d. Plain HTTP forward proxy (GET + POST)
    await testPlainHttpProxy(httpPort1, httpSrv.port);
    ok('Plain HTTP forward proxy (GET + POST with URL rewriting)');

    // 1e. Large multi-MB (4 MiB) full-duplex transfer with SHA-256 integrity
    {
      const TOTAL = 4 * 1024 * 1024;
      const t0 = performance.now();
      await testSocks5Echo(socksPort1, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, TOTAL);
      const elapsedSec = (performance.now() - t0) / 1000;
      const mbps = (TOTAL / (1024 * 1024)) / elapsedSec;
      ok(`Large 4 MiB full-duplex transfer SHA-256 matched (${elapsedSec.toFixed(2)}s, ${mbps.toFixed(1)} MiB/s round-trip)`);
    }

    // 1f. 20 concurrent simultaneous streams over QUIC
    {
      const N = 20;
      const PER_STREAM = 64 * 1024;
      const tasks = [];
      for (let i = 0; i < N; i++) {
        if (i % 2 === 0) {
          tasks.push(testSocks5Echo(socksPort1, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, PER_STREAM));
        } else {
          tasks.push(testHttpConnectEcho(httpPort1, '127.0.0.1', echoSrv.port, PER_STREAM));
        }
      }
      await Promise.all(tasks);
      ok(`${N} concurrent simultaneous QUIC streams (${PER_STREAM / 1024} KiB each, SOCKS5 + HTTP CONNECT) passed with SHA-256`);
    }

    // 1g. Target refuses connection (graceful handling without hang or crash)
    {
      // Note: brook-quicserver sends server nonce `sn` before dialing target TCP, so
      // client may either return SOCKS5 failure OR return 0x00 and immediately EOF when server closes.
      const { sock, reader, rep } = await socks5Connect(socksPort1, { atyp: 0x01, host: '127.0.0.1', port: refusedPort });
      try {
        if (rep === 0x00) {
          const data = await reader.readAll(5000);
          assert.equal(data.length, 0, 'Expected clean EOF with 0 bytes on refused target');
        } else {
          assert.notEqual(rep, 0x00);
        }
      } finally {
        sock.destroy();
      }

      const hc = await httpConnect(httpPort1, '127.0.0.1', refusedPort);
      try {
        if (hc.statusLine.includes(' 200 ')) {
          const data = await hc.reader.readAll(5000);
          assert.equal(data.length, 0, 'Expected clean EOF with 0 bytes on refused HTTP CONNECT target');
        }
      } finally {
        hc.sock.destroy();
      }

      // Verify client & QUIC connection remain completely healthy afterwards
      await testSocks5Echo(socksPort1, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, 2048);
      ok('Target connection-refused handled gracefully (SOCKS5 + HTTP CONNECT) & subsequent connection succeeded');
    }
  } catch (err) {
    console.error('\n--- Suite 1 Server Logs ---\n' + srv1.getLogs());
    console.error('\n--- Suite 1 Client Logs ---\n' + cli1.getLogs());
    throw err;
  } finally {
    await cli1.stop();
    await srv1.stop();
  }

  // ==========================================================================
  // Suite 2: Unified --auto-detect port mode
  // ==========================================================================
  console.log('\n[Suite 2] Unified --auto-detect port mode');
  const quicPort2 = await getFreeUdpAndTcpPort();
  const unifiedPort = await getFreeTcpPort();
  const pass2 = 'e2e-autodetect-pass-77';

  const srv2 = await startBrookServer({ port: quicPort2, password: pass2, withoutBrook: true });
  const cli2 = await startZigClient([
    '-s', `127.0.0.1:${quicPort2}`,
    '-p', pass2,
    '--socks5', `127.0.0.1:${unifiedPort}`,
    '--auto-detect',
    '--insecure',
  ], unifiedPort);

  try {
    await testSocks5Echo(unifiedPort, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, 4096);
    await testSocks5Echo(unifiedPort, { atyp: 0x03, host: 'localhost', port: echoSrv.port }, 4096);
    await testHttpConnectEcho(unifiedPort, '127.0.0.1', echoSrv.port, 4096);
    await testPlainHttpProxy(unifiedPort, httpSrv.port);
    ok('Unified --auto-detect port handled SOCKS5 (IPv4 + Domain), HTTP CONNECT, and plain HTTP on the same port');
  } catch (err) {
    console.error('\n--- Suite 2 Server Logs ---\n' + srv2.getLogs());
    console.error('\n--- Suite 2 Client Logs ---\n' + cli2.getLogs());
    throw err;
  } finally {
    await cli2.stop();
    await srv2.stop();
  }

  // ==========================================================================
  // Suite 3: Standard Brook mode (--with-brook) + wrong-password rejection
  // ==========================================================================
  console.log('\n[Suite 3] Standard Brook mode (--with-brook) & wrong-password rejection');
  const quicPort3 = await getFreeUdpAndTcpPort();
  const stdPort = await getFreeTcpPort();
  const badPort = await getFreeTcpPort();
  const pass3 = 'std-brook-secret-99';

  const srv3 = await startBrookServer({ port: quicPort3, password: pass3, withoutBrook: false });
  const cli3 = await startZigClient([
    '-s', `127.0.0.1:${quicPort3}`,
    '-p', pass3,
    '--with-brook',
    '--socks5', `127.0.0.1:${stdPort}`,
    '--auto-detect',
    '--insecure',
  ], stdPort);

  try {
    await testSocks5Echo(stdPort, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, 4096);
    await testHttpConnectEcho(stdPort, '127.0.0.1', echoSrv.port, 4096);
    await testSocks5Echo(stdPort, { atyp: 0x03, host: 'localhost', port: echoSrv.port }, 2 * 1024 * 1024);
    ok('Standard Brook mode (--with-brook) passed SOCKS5, HTTP CONNECT, and 2 MiB SHA-256 transfer');
  } catch (err) {
    console.error('\n--- Suite 3 Server Logs ---\n' + srv3.getLogs());
    console.error('\n--- Suite 3 Client Logs ---\n' + cli3.getLogs());
    throw err;
  } finally {
    await cli3.stop();
  }

  // Wrong password client against srv3 -> must fail cleanly without hanging
  const cliBad = await startZigClient([
    '-s', `127.0.0.1:${quicPort3}`,
    '-p', 'completely-wrong-password',
    '--with-brook',
    '--socks5', `127.0.0.1:${badPort}`,
    '--insecure',
  ], badPort);
  try {
    let failedCleanly = false;
    try {
      const { sock, rep } = await socks5Connect(badPort, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port });
      sock.destroy();
      if (rep !== 0x00) failedCleanly = true;
    } catch {
      failedCleanly = true;
    }
    assert.ok(failedCleanly, 'Wrong password must be rejected cleanly by server/client');
    ok('Wrong password rejected cleanly (no hang or crash)');
  } finally {
    await cliBad.stop();
    await srv3.stop();
  }

  // ==========================================================================
  // Suite 4: Alternate ALPNs (--alpn brook and --alpn h3 with datagrams off)
  // ==========================================================================
  console.log('\n[Suite 4] Alternate ALPNs (--alpn brook, --alpn h3 Raw Brook QUIC)');
  const quicPort4 = await getFreeUdpAndTcpPort();
  const pass4 = 'alpn-test-pass-44';
  const srv4 = await startBrookServer({ port: quicPort4, password: pass4, withoutBrook: true });
  try {
    for (const alpn of ['brook', 'h3']) {
      const lp = await getFreeTcpPort();
      const cli = await startZigClient([
        '-s', `127.0.0.1:${quicPort4}`,
        '-p', pass4,
        '--socks5', `127.0.0.1:${lp}`,
        '--alpn', alpn,
        '--insecure',
      ], lp);
      try {
        await testSocks5Echo(lp, { atyp: 0x01, host: '127.0.0.1', port: echoSrv.port }, 4096);
      } finally {
        await cli.stop();
      }
    }
    ok('Alternate ALPNs (--alpn brook and --alpn h3 without datagrams) both routed to Raw Brook QUIC');
  } finally {
    await srv4.stop();
  }

  console.log(`\n🎉 ALL ${passed} LIVE E2E VERIFICATION CHECKS PASSED!`);
} finally {
  echoSrv.server.close();
  httpSrv.server.close();
  cleanupAll();
}
