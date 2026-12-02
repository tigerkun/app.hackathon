'use strict';

const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawn, execFileSync } = require('node:child_process');
const { DatabaseSync } = require('node:sqlite');

const REPO_ROOT = path.resolve(__dirname, '../../..');
const BACKEND_DIR = path.join(REPO_ROOT, 'backend');
const SERVER_ENTRY = path.join(BACKEND_DIR, 'src', 'server.js');

let dbCounter = 0;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      const port = addr && typeof addr === 'object' ? addr.port : null;
      srv.close((closeErr) => {
        if (closeErr) return reject(closeErr);
        if (!port) return reject(new Error('Failed to acquire ephemeral loopback port'));
        resolve(port);
      });
    });
  });
}

function deriveWsUrl(baseUrl) {
  const clean = String(baseUrl).replace(/\/+$/, '');
  if (/^https:\/\//i.test(clean)) {
    return `${clean.replace(/^https:\/\//i, 'wss://')}/ws/sos`;
  }
  if (/^http:\/\//i.test(clean)) {
    return `${clean.replace(/^http:\/\//i, 'ws://')}/ws/sos`;
  }
  return `${clean}/ws/sos`;
}

function generateStrongSecret(label) {
  return `safesphere_e2e_${label}_${crypto.randomBytes(24).toString('hex')}`;
}

async function removeTempDbFiles(dbPath) {
  if (!dbPath || dbPath === ':memory:') return;
  const targets = [dbPath, `${dbPath}-wal`, `${dbPath}-shm`, `${dbPath}-journal`];
  for (const file of targets) {
    for (let attempt = 0; attempt < 5; attempt += 1) {
      try {
        if (fs.existsSync(file)) {
          fs.unlinkSync(file);
        }
        break;
      } catch (err) {
        if (attempt === 4) {
          // Best-effort warning only if locked permanently
          break;
        }
        await sleep(50 * (attempt + 1));
      }
    }
  }
}

async function killChildProcessTree(child) {
  if (!child || child.pid === undefined || child.exitCode !== null || child.signalCode !== null) {
    return;
  }

  const waitForExit = (timeoutMs) =>
    new Promise((resolve) => {
      if (child.exitCode !== null || child.signalCode !== null) {
        return resolve(true);
      }
      let settled = false;
      const onExit = () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(true);
        }
      };
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          child.removeListener('exit', onExit);
          child.removeListener('close', onExit);
          resolve(false);
        }
      }, timeoutMs);
      child.once('exit', onExit);
      child.once('close', onExit);
    });

  try {
    child.kill('SIGTERM');
  } catch (_) {}

  const exitedGracefully = await waitForExit(1200);
  if (exitedGracefully) return;

  if (process.platform === 'win32') {
    try {
      execFileSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], {
        stdio: 'ignore',
        windowsHide: true
      });
    } catch (_) {
      // Process may have exited concurrently
    }
  } else {
    try {
      child.kill('SIGKILL');
    } catch (_) {}
  }

  await waitForExit(1500);
}

/**
 * Starts an isolated ephemeral SafeSphere backend process (or binds to
 * process.env.SAFESPHERE_E2E_URL when set and !options.forceLocal).
 */
async function startEphemeralServer(options = {}) {
  const externalUrl = process.env.SAFESPHERE_E2E_URL;
  if (externalUrl && !options.forceLocal) {
    const baseUrl = String(externalUrl).replace(/\/+$/, '');
    return {
      baseUrl,
      wsUrl: deriveWsUrl(baseUrl),
      dbPath: null,
      env: {},
      isExternal: true,
      close: async () => {}
    };
  }

  const port = await getFreePort();
  const callerSuppliedDbPath = Boolean(options.dbPath);
  dbCounter += 1;
  const dbPath = options.dbPath || path.join(
    os.tmpdir(),
    `safesphere-e2e-${process.pid}-${Date.now()}-${dbCounter}.db`
  );

  const nodeEnv = options.nodeEnv || 'test';
  const demoMode = options.demoMode === undefined
    ? (nodeEnv === 'production' ? 'false' : 'true')
    : String(Boolean(options.demoMode));

  const baseUrl = `http://127.0.0.1:${port}`;
  const wsUrl = `ws://127.0.0.1:${port}/ws/sos`;

  const childEnv = {
    ...process.env,
    PORT: String(port),
    NODE_ENV: nodeEnv,
    DB_PATH: dbPath,
    DEMO_MODE: demoMode,
    // Explicitly blank external service credentials so .env or parent env
    // never touch Render, Supabase, Resend, Brevo, Groq, or SMS gateways.
    SUPABASE_URL: '',
    SUPABASE_SERVICE_ROLE_KEY: '',
    RESEND_API_KEY: '',
    BREVO_API_KEY: '',
    GROQ_API_KEY: '',
    FAST2SMS_API_KEY: '',
    TEXTLOCAL_API_KEY: '',
    CORS_ORIGIN: options.corsOrigin !== undefined
      ? String(options.corsOrigin)
      : (nodeEnv === 'production' ? baseUrl : '*'),
    JWT_SECRET: generateStrongSecret('jwt'),
    JWT_REFRESH_SECRET: generateStrongSecret('refresh')
  };

  if (options.escalateAfterMs !== undefined) {
    childEnv.ESCALATE_AFTER_MS = String(options.escalateAfterMs);
  }
  if (options.escalationTickMs !== undefined) {
    childEnv.ESCALATION_TICK_MS = String(options.escalationTickMs);
  }
  if (options.extraEnv && typeof options.extraEnv === 'object') {
    Object.assign(childEnv, options.extraEnv);
  }

  const child = spawn(process.execPath, [SERVER_ENTRY], {
    cwd: BACKEND_DIR,
    env: childEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
    windowsHide: true
  });

  const maxLogChars = 32 * 1024;
  let stdoutLog = '';
  let stderrLog = '';
  child.stdout?.on('data', (chunk) => {
    stdoutLog = (stdoutLog + chunk.toString('utf8')).slice(-maxLogChars);
  });
  child.stderr?.on('data', (chunk) => {
    stderrLog = (stderrLog + chunk.toString('utf8')).slice(-maxLogChars);
  });

  let earlyExitInfo = null;
  child.once('exit', (code, signal) => {
    earlyExitInfo = { code, signal };
  });

  const bootTimeoutMs = options.bootTimeoutMs || 15000;
  const deadline = Date.now() + bootTimeoutMs;
  let ready = false;
  let lastProbeError = null;

  while (Date.now() < deadline) {
    if (earlyExitInfo) {
      await removeTempDbFiles(callerSuppliedDbPath || options.keepDb ? null : dbPath);
      throw new Error(
        `Ephemeral server exited prematurely (code=${earlyExitInfo.code}, signal=${earlyExitInfo.signal}).\n` +
        `--- stderr ---\n${stderrLog}\n--- stdout ---\n${stdoutLog}`
      );
    }

    try {
      const res = await fetch(`${baseUrl}/healthz`);
      if (res.status === 200) {
        ready = true;
        break;
      }
      lastProbeError = `HTTP ${res.status}`;
    } catch (err) {
      lastProbeError = err && err.message ? err.message : String(err);
    }
    await sleep(75);
  }

  if (!ready) {
    await killChildProcessTree(child);
    if (!callerSuppliedDbPath && !options.keepDb) {
      await removeTempDbFiles(dbPath);
    }
    throw new Error(
      `Timed out waiting ${bootTimeoutMs}ms for ${baseUrl}/healthz (last error: ${lastProbeError}).\n` +
      `--- stderr ---\n${stderrLog}\n--- stdout ---\n${stdoutLog}`
    );
  }

  let closed = false;
  async function close() {
    if (closed) return;
    closed = true;
    await killChildProcessTree(child);
    if (!callerSuppliedDbPath && !options.keepDb) {
      await removeTempDbFiles(dbPath);
    }
  }

  return {
    baseUrl,
    wsUrl,
    dbPath,
    env: childEnv,
    isExternal: false,
    close
  };
}

function openIsolatedDb(dbPath) {
  if (!dbPath || dbPath === ':memory:') {
    throw new Error('Test DB helper requires an isolated file-backed dbPath');
  }
  if (!fs.existsSync(dbPath)) {
    throw new Error(`SQLite database file not found at ${dbPath}`);
  }
  const conn = new DatabaseSync(dbPath);
  conn.exec('PRAGMA busy_timeout = 5000;');
  return conn;
}

/**
 * Promotes or updates a user's role in an isolated test SQLite DB.
 */
function promoteTestUserRole(dbPath, emailOrId, role) {
  if (!emailOrId || !role) {
    throw new Error('promoteTestUserRole requires emailOrId and role');
  }
  const conn = openIsolatedDb(dbPath);
  try {
    const now = new Date().toISOString();
    const key = String(emailOrId).trim();
    const stmt = conn.prepare(
      'UPDATE users SET role = ?, updatedAt = ? WHERE LOWER(email) = LOWER(?) OR id = ?'
    );
    const info = stmt.run(String(role), now, key, key);
    if (info.changes === 0) {
      throw new Error(`promoteTestUserRole: no user found matching "${emailOrId}"`);
    }
    return { updated: info.changes, role: String(role) };
  } finally {
    conn.close();
  }
}

/**
 * Sets or clears banned status on a user in an isolated test SQLite DB.
 */
function banTestUser(dbPath, emailOrId, banned = true) {
  if (!emailOrId) {
    throw new Error('banTestUser requires emailOrId');
  }
  const conn = openIsolatedDb(dbPath);
  try {
    const now = new Date().toISOString();
    const key = String(emailOrId).trim();
    const bannedVal = banned ? 1 : 0;
    const stmt = conn.prepare(
      'UPDATE users SET banned = ?, updatedAt = ? WHERE LOWER(email) = LOWER(?) OR id = ?'
    );
    const info = stmt.run(bannedVal, now, key, key);
    if (info.changes === 0) {
      throw new Error(`banTestUser: no user found matching "${emailOrId}"`);
    }
    return { updated: info.changes, banned: Boolean(banned) };
  } finally {
    conn.close();
  }
}

/**
 * Sets a report's expiry timestamp to the past in an isolated test SQLite DB.
 * Dynamically inspects PRAGMA table_info(reports) to support camelCase or snake_case.
 */
function expireTestReport(dbPath, reportId) {
  if (!reportId) {
    throw new Error('expireTestReport requires reportId');
  }
  const conn = openIsolatedDb(dbPath);
  try {
    const columns = conn.prepare('PRAGMA table_info(reports)').all();
    const expiryCol = columns.find(
      (col) => col.name === 'expiresAt' || col.name === 'expires_at'
    );
    if (!expiryCol) {
      throw new Error('expireTestReport: reports table has neither expiresAt nor expires_at column');
    }
    const updatedCol = columns.find(
      (col) => col.name === 'updatedAt' || col.name === 'updated_at'
    );
    const pastIso = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
    const nowIso = new Date().toISOString();

    let info;
    if (updatedCol) {
      const sql = `UPDATE reports SET "${expiryCol.name}" = ?, "${updatedCol.name}" = ? WHERE id = ?`;
      info = conn.prepare(sql).run(pastIso, nowIso, String(reportId));
    } else {
      const sql = `UPDATE reports SET "${expiryCol.name}" = ? WHERE id = ?`;
      info = conn.prepare(sql).run(pastIso, String(reportId));
    }

    if (info.changes === 0) {
      throw new Error(`expireTestReport: no report found with id "${reportId}"`);
    }
    return { updated: info.changes, column: expiryCol.name, expiresAt: pastIso };
  } finally {
    conn.close();
  }
}

/**
 * Inspects tables, columns, and indexes of an isolated SQLite DB.
 */
function inspectSqliteSchema(dbPath) {
  const conn = openIsolatedDb(dbPath);
  try {
    const tableRows = conn
      .prepare(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
      )
      .all();
    const indexRows = conn
      .prepare(
        "SELECT name, tbl_name AS tableName, sql FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name"
      )
      .all();

    const tables = tableRows.map((r) => r.name);
    const columnsByTable = {};
    for (const tableName of tables) {
      const safeName = tableName.replace(/"/g, '""');
      columnsByTable[tableName] = conn.prepare(`PRAGMA table_info("${safeName}")`).all();
    }

    return {
      tables,
      columnsByTable,
      indexes: indexRows
    };
  } finally {
    conn.close();
  }
}

module.exports = {
  startEphemeralServer,
  promoteTestUserRole,
  banTestUser,
  expireTestReport,
  inspectSqliteSchema
};
