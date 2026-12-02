'use strict';

const fs = require('node:fs');
const assert = require('node:assert/strict');
const { describe, it, after } = require('node:test');

const {
  startEphemeralServer,
  promoteTestUserRole,
  banTestUser,
  expireTestReport,
  inspectSqliteSchema
} = require('../helpers/serverHarness');
const { createClient } = require('../helpers/apiClient');
const {
  makeValidJpegBase64,
  makeValidPngBase64,
  makeOversizedJpegBase64,
  makeSpoofedPngWithJpegBytes,
  uniqueUser,
  DELHI_COORDS,
  SEHORE_COORDS,
  REMOTE_OCEAN_COORDS
} = require('../helpers/fixtures');

describe('SafeSphere E2E Infrastructure Smoke Suite', () => {
  const serversToClose = [];

  after(async () => {
    while (serversToClose.length > 0) {
      const srv = serversToClose.pop();
      await srv.close();
    }
  });

  it('boots ephemeral server in test mode and exposes expected SQLite schema', async () => {
    const srv = await startEphemeralServer({ forceLocal: true, nodeEnv: 'test' });
    serversToClose.push(srv);

    assert.equal(srv.isExternal, false);
    assert.ok(srv.baseUrl.startsWith('http://127.0.0.1:'));
    assert.ok(srv.wsUrl.startsWith('ws://127.0.0.1:'));
    assert.ok(fs.existsSync(srv.dbPath), 'Temp SQLite DB file should exist while server is running');

    const client = createClient(srv.baseUrl);
    const hz = await client.get('/healthz');
    assert.equal(hz.status, 200);
    assert.equal(hz.data?.status, 'ok');

    const health = await client.get('/health');
    assert.equal(health.status, 200);
    assert.equal(health.data?.status, 'healthy');
    assert.equal(health.data?.isProduction, false);
    assert.equal(health.data?.demoMode, true);

    const schema = inspectSqliteSchema(srv.dbPath);
    for (const table of ['users', 'reports', 'markers', 'alerts', 'tracking_sessions', 'connections']) {
      assert.ok(schema.tables.includes(table), `Expected SQLite table "${table}" to exist`);
      assert.ok(Array.isArray(schema.columnsByTable[table]) && schema.columnsByTable[table].length > 0);
    }
  });

  it('registers, logs in, and OTP-verifies citizens via apiClient', async () => {
    const srv = await startEphemeralServer({ forceLocal: true });
    serversToClose.push(srv);
    const client = createClient(srv.baseUrl);

    const reg = await client.registerCitizen();
    assert.ok(reg.user?.id);
    assert.ok(reg.token);
    assert.ok(reg.refreshToken);

    const loggedIn = await client.login({
      email: reg.credentials.email,
      password: reg.credentials.password
    });
    assert.equal(loggedIn.res.status, 200);
    assert.ok(loggedIn.token);

    const verified = await client.registerVerifiedCitizen({ aadhaarLast4: '4321' });
    assert.equal(verified.res.status, 200);
    assert.equal(verified.res.data?.verified, true);

    const me = await client.get('/api/v1/auth/me', { token: verified.token });
    assert.equal(me.status, 200);
    assert.equal(me.data?.user?.id, verified.user.id);
    assert.equal(me.data?.user?.aadhaarLinked, true);
  });

  it('supports promoteTestUserRole, banTestUser, and expireTestReport on isolated temp DB', async () => {
    const srv = await startEphemeralServer({ forceLocal: true });
    serversToClose.push(srv);
    const client = createClient(srv.baseUrl);

    const citizen = await client.registerVerifiedCitizen();
    const createRes = await client.post(
      '/api/v1/reports',
      {
        title: 'Broken streetlight near North Gate',
        type: 'Dark Area',
        description: 'Broken streetlight near North Gate plaza',
        location: 'North Gate Plaza',
        latitude: DELHI_COORDS.latitude,
        longitude: DELHI_COORDS.longitude
      },
      { token: citizen.token }
    );
    assert.equal(createRes.status, 201, `Unexpected report create status: ${createRes.text}`);
    const reportId = createRes.data?.data?.id || createRes.data?.report?.id || createRes.data?.id;
    assert.ok(reportId, 'Expected created report ID');

    const expResult = expireTestReport(srv.dbPath, reportId);
    assert.equal(expResult.updated, 1);

    const modResult = promoteTestUserRole(srv.dbPath, citizen.credentials.email, 'moderator');
    assert.equal(modResult.updated, 1);

    const meAfterPromote = await client.get('/api/v1/auth/me', { token: citizen.token });
    assert.equal(meAfterPromote.status, 200);
    assert.equal(meAfterPromote.data?.user?.role, 'moderator');

    const banResult = banTestUser(srv.dbPath, citizen.user.id, true);
    assert.equal(banResult.updated, 1);

    const bannedReportAttempt = await client.post(
      '/api/v1/reports',
      {
        title: 'Blocked report while banned',
        type: 'Threat',
        description: 'Should be blocked when user is banned',
        location: 'Gate 2',
        latitude: DELHI_COORDS.latitude,
        longitude: DELHI_COORDS.longitude
      },
      { token: citizen.token }
    );
    assert.equal(bannedReportAttempt.status, 403);
  });

  it('generates valid, oversized, and spoofed image fixtures and coordinate constants', async () => {
    const srv = await startEphemeralServer({ forceLocal: true });
    serversToClose.push(srv);
    const client = createClient(srv.baseUrl);

    const u1 = uniqueUser('fixture');
    const u2 = uniqueUser('fixture');
    assert.notEqual(u1.email, u2.email);
    assert.notEqual(u1.phone, u2.phone);
    assert.equal(DELHI_COORDS.latitude, 28.6139);
    assert.equal(SEHORE_COORDS.latitude, 23.2030);
    assert.equal(REMOTE_OCEAN_COORDS.latitude, -48.8767);

    const validJpeg = Buffer.from(makeValidJpegBase64(false), 'base64');
    assert.deepEqual([...validJpeg.subarray(0, 3)], [0xff, 0xd8, 0xff]);
    assert.deepEqual([...validJpeg.subarray(-2)], [0xff, 0xd9]);
    assert.ok(validJpeg.length <= 50 * 1024);

    const validPng = Buffer.from(makeValidPngBase64(false), 'base64');
    assert.deepEqual([...validPng.subarray(0, 8)], [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    assert.ok(validPng.length <= 50 * 1024);

    const oversized = Buffer.from(makeOversizedJpegBase64(), 'base64');
    assert.ok(oversized.length > 500 * 1024);

    const citizen = await client.registerVerifiedCitizen();

    const jpegReport = await client.post(
      '/api/v1/reports',
      {
        title: 'Valid JPEG attachment report',
        type: 'Infrastructure',
        description: 'Valid JPEG attachment report',
        location: 'Main Road',
        photoBase64: makeValidJpegBase64(true)
      },
      { token: citizen.token }
    );
    assert.equal(jpegReport.status, 201, `Unexpected JPEG report status: ${jpegReport.text}`);

    const pngReport = await client.post(
      '/api/v1/reports',
      {
        title: 'Valid PNG attachment report',
        type: 'Infrastructure',
        description: 'Valid PNG attachment report',
        location: 'Main Road',
        photoBase64: makeValidPngBase64(true)
      },
      { token: citizen.token }
    );
    assert.equal(pngReport.status, 201, `Unexpected PNG report status: ${pngReport.text}`);

    const oversizedReport = await client.post(
      '/api/v1/reports',
      {
        title: 'Oversized attachment report',
        type: 'Infrastructure',
        description: 'Oversized attachment report',
        location: 'Main Road',
        photoBase64: makeOversizedJpegBase64()
      },
      { token: citizen.token }
    );
    assert.equal(oversizedReport.status, 400);

    const spoofedReport = await client.post(
      '/api/v1/reports',
      {
        title: 'Spoofed MIME attachment report',
        type: 'Infrastructure',
        description: 'Spoofed MIME attachment report',
        location: 'Main Road',
        photoBase64: makeSpoofedPngWithJpegBytes()
      },
      { token: citizen.token }
    );
    assert.equal(spoofedReport.status, 400);
  });

  it('connects to /ws/sos and exchanges CONNECTION_ESTABLISHED and PING/PONG', async () => {
    const srv = await startEphemeralServer({ forceLocal: true });
    serversToClose.push(srv);
    const client = createClient(srv.baseUrl);

    const wsConn = await client.connectWs('/ws/sos');
    try {
      const welcome = await wsConn.waitFor((m) => m && m.type === 'CONNECTION_ESTABLISHED');
      assert.equal(welcome.type, 'CONNECTION_ESTABLISHED');

      wsConn.send({ type: 'PING' });
      const pong = await wsConn.waitFor((m) => m && m.type === 'PONG');
      assert.equal(pong.type, 'PONG');
    } finally {
      await wsConn.close();
    }
  });

  it('boots ephemeral server in production profile with strong distinct JWT secrets and demoMode=false', async () => {
    const srv = await startEphemeralServer({ forceLocal: true, nodeEnv: 'production' });
    serversToClose.push(srv);

    assert.ok(srv.env.JWT_SECRET.length >= 48);
    assert.ok(srv.env.JWT_REFRESH_SECRET.length >= 48);
    assert.notEqual(srv.env.JWT_SECRET, srv.env.JWT_REFRESH_SECRET);

    const client = createClient(srv.baseUrl);
    const health = await client.get('/health');
    assert.equal(health.status, 200);
    assert.equal(health.data?.isProduction, true);
    assert.equal(health.data?.demoMode, false);
  });

  it('cleans up temp SQLite files and child process on server.close()', async () => {
    const srv = await startEphemeralServer({ forceLocal: true });
    const dbPath = srv.dbPath;
    assert.ok(fs.existsSync(dbPath));

    await srv.close();

    assert.equal(fs.existsSync(dbPath), false, 'Temp DB file should be removed after close()');
    assert.equal(fs.existsSync(`${dbPath}-wal`), false, 'Temp WAL file should be removed after close()');
    assert.equal(fs.existsSync(`${dbPath}-shm`), false, 'Temp SHM file should be removed after close()');
  });

  it('@live-safe verifies /healthz and /health return healthy 200 responses', async () => {
    const srv = await startEphemeralServer();
    serversToClose.push(srv);

    const client = createClient(srv.baseUrl);
    const hz = await client.get('/healthz');
    assert.equal(hz.status, 200);
    assert.equal(hz.data?.status, 'ok');

    const health = await client.get('/health');
    assert.equal(health.status, 200);
    assert.equal(health.data?.status, 'healthy');
  });
});
