'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');

const E2E_DIR = __dirname;
const REPO_ROOT = path.resolve(E2E_DIR, '../..');
const FRONTEND_DIR = path.join(REPO_ROOT, 'frontend');
const API_DIR = path.join(E2E_DIR, 'api');
const FLUTTER_DIR = path.join(E2E_DIR, 'flutter');
const LIVE_ANDROID_SCRIPT = path.join(E2E_DIR, 'live_android', 'verify_live_e2e.py');

const DEFAULT_LIVE_URL = 'https://safesphere-backend-c4fs.onrender.com';

function stripAnsi(str) {
  return String(str).replace(/\x1b\[[0-9;]*m/g, '');
}

function parseArgs(argv) {
  const opts = {
    tier: 'all',
    suite: null,
    liveSafe: false,
    json: false,
    help: false
  };

  for (const arg of argv) {
    if (arg === '--help' || arg === '-h') {
      opts.help = true;
    } else if (arg === '--live-safe') {
      opts.liveSafe = true;
    } else if (arg === '--json') {
      opts.json = true;
    } else if (arg.startsWith('--tier=')) {
      opts.tier = arg.slice('--tier='.length).trim().toLowerCase();
    } else if (arg.startsWith('--suite=')) {
      opts.suite = arg.slice('--suite='.length).trim().toLowerCase();
    } else {
      throw new Error(`Unknown CLI argument: ${arg}`);
    }
  }

  if (!opts.suite) {
    opts.suite = opts.liveSafe ? 'api' : 'all';
  }

  const validTiers = new Set(['1', '2', '3', '4', 'tier1', 'tier2', 'tier3', 'tier4', 'smoke', 'all']);
  if (!validTiers.has(opts.tier)) {
    throw new Error(`Invalid --tier="${opts.tier}". Expected 1|2|3|4|smoke|all.`);
  }

  const validSuites = new Set(['api', 'flutter', 'live', 'all']);
  if (!validSuites.has(opts.suite)) {
    throw new Error(`Invalid --suite="${opts.suite}". Expected api|flutter|live|all.`);
  }

  return opts;
}

function listFilesMatching(dir, predicate) {
  if (!fs.existsSync(dir)) return [];
  const results = [];
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      results.push(...listFilesMatching(full, predicate));
    } else if (entry.isFile() && predicate(entry.name, full)) {
      results.push(full);
    }
  }
  results.sort((a, b) => a.localeCompare(b));
  return results;
}

function discoverApiTiers(tierFilter) {
  const normalized = tierFilter.replace(/^tier/, '');
  const allTiers = [
    {
      key: 'smoke',
      label: 'Smoke',
      files: fs.existsSync(path.join(API_DIR, 'smoke.e2e.test.js'))
        ? [path.join(API_DIR, 'smoke.e2e.test.js')]
        : []
    },
    {
      key: 'tier1',
      label: 'Tier 1 (Happy Path)',
      files: listFilesMatching(path.join(API_DIR, 'tier1'), (n) => n.endsWith('.e2e.test.js'))
    },
    {
      key: 'tier2',
      label: 'Tier 2 (Boundary/Neg)',
      files: listFilesMatching(path.join(API_DIR, 'tier2'), (n) => n.endsWith('.e2e.test.js'))
    },
    {
      key: 'tier3',
      label: 'Tier 3 (Pairwise)',
      files: listFilesMatching(path.join(API_DIR, 'tier3'), (n) => n.endsWith('.e2e.test.js'))
    },
    {
      key: 'tier4',
      label: 'Tier 4 (Scenarios)',
      files: listFilesMatching(path.join(API_DIR, 'tier4'), (n) => n.endsWith('.e2e.test.js'))
    }
  ];

  if (normalized === 'all') return allTiers;
  if (normalized === 'smoke') return allTiers.filter((t) => t.key === 'smoke');
  return allTiers.filter((t) => t.key === `tier${normalized}`);
}

function parseNodeTestSummary(rawOutput, format) {
  const text = stripAnsi(rawOutput);
  const summary = {
    total: 0,
    passed: 0,
    failed: 0,
    skipped: 0,
    durationMs: 0
  };

  if (format === 'tap') {
    const mTests = text.match(/^# tests (\d+)/m);
    const mPass = text.match(/^# pass (\d+)/m);
    const mFail = text.match(/^# fail (\d+)/m);
    const mSkip = text.match(/^# skipped (\d+)/m);
    const mDur = text.match(/^# duration_ms ([\d.]+)/m);
    if (mTests) summary.total = Number(mTests[1]);
    if (mPass) summary.passed = Number(mPass[1]);
    if (mFail) summary.failed = Number(mFail[1]);
    if (mSkip) summary.skipped = Number(mSkip[1]);
    if (mDur) summary.durationMs = Number(mDur[1]);
    return summary;
  }

  // Spec reporter summary lines: "ℹ tests 8", "ℹ pass 8", "ℹ fail 0", etc.
  const mTests = text.match(/(?:^|\n)\s*[ℹi]\s+tests\s+(\d+)/);
  const mPass = text.match(/(?:^|\n)\s*[ℹi]\s+pass\s+(\d+)/);
  const mFail = text.match(/(?:^|\n)\s*[ℹi]\s+fail\s+(\d+)/);
  const mSkip = text.match(/(?:^|\n)\s*[ℹi]\s+skipped\s+(\d+)/);
  const mDur = text.match(/(?:^|\n)\s*[ℹi]\s+duration_ms\s+([\d.]+)/);
  if (mTests) summary.total = Number(mTests[1]);
  if (mPass) summary.passed = Number(mPass[1]);
  if (mFail) summary.failed = Number(mFail[1]);
  if (mSkip) summary.skipped = Number(mSkip[1]);
  if (mDur) summary.durationMs = Number(mDur[1]);
  return summary;
}

function runSubprocess(command, args, { cwd, env, streamOutput }) {
  return new Promise((resolve) => {
    const start = Date.now();
    const child = spawn(command, args, {
      cwd,
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
      windowsHide: true,
      shell: process.platform === 'win32' && /\.(bat|cmd)$/i.test(command)
    });

    let stdout = '';
    let stderr = '';
    child.stdout?.on('data', (chunk) => {
      const s = chunk.toString('utf8');
      stdout += s;
      if (streamOutput) process.stdout.write(s);
    });
    child.stderr?.on('data', (chunk) => {
      const s = chunk.toString('utf8');
      stderr += s;
      if (streamOutput) process.stderr.write(s);
    });

    child.on('error', (err) => {
      resolve({
        code: 1,
        stdout,
        stderr: `${stderr}\n${err.message}`,
        durationMs: Date.now() - start
      });
    });

    child.on('close', (code) => {
      resolve({
        code: code === null ? 1 : code,
        stdout,
        stderr,
        durationMs: Date.now() - start
      });
    });
  });
}

async function runApiSuite(opts) {
  const tiers = discoverApiTiers(opts.tier);
  const childEnv = { ...process.env };
  if (opts.liveSafe) {
    childEnv.SAFESPHERE_E2E_URL = childEnv.SAFESPHERE_E2E_URL || DEFAULT_LIVE_URL;
  }

  const reporter = opts.json ? 'tap' : 'spec';
  const tierResults = [];
  let allOk = true;

  for (const tier of tiers) {
    if (tier.files.length === 0) {
      tierResults.push({
        tier: tier.key,
        label: tier.label,
        files: 0,
        executed: false,
        ok: true,
        total: 0,
        passed: 0,
        failed: 0,
        skipped: 0,
        durationMs: 0
      });
      continue;
    }

    if (!opts.json) {
      console.log(`\n=== Running API ${tier.label} (${tier.files.length} file${tier.files.length === 1 ? '' : 's'}) ===`);
    }

    const args = ['--test', `--test-reporter=${reporter}`];
    if (opts.liveSafe) {
      args.push('--test-name-pattern=@live-safe');
    }
    args.push(...tier.files);

    const res = await runSubprocess(process.execPath, args, {
      cwd: REPO_ROOT,
      env: childEnv,
      streamOutput: !opts.json
    });

    const parsed = parseNodeTestSummary(res.stdout, reporter);
    const tierOk = res.code === 0 && parsed.failed === 0;
    if (!tierOk) allOk = false;

    tierResults.push({
      tier: tier.key,
      label: tier.label,
      files: tier.files.length,
      executed: true,
      ok: tierOk,
      exitCode: res.code,
      total: parsed.total,
      passed: parsed.passed,
      failed: parsed.failed,
      skipped: parsed.skipped,
      durationMs: parsed.durationMs || res.durationMs
    });
  }

  const totals = tierResults.reduce(
    (acc, t) => {
      acc.files += t.files;
      acc.total += t.total;
      acc.passed += t.passed;
      acc.failed += t.failed;
      acc.skipped += t.skipped;
      acc.durationMs += t.durationMs;
      return acc;
    },
    { files: 0, total: 0, passed: 0, failed: 0, skipped: 0, durationMs: 0 }
  );

  return {
    ok: allOk,
    tiers: tierResults,
    ...totals
  };
}

function resolveFlutterBin() {
  if (process.env.FLUTTER_BIN) return process.env.FLUTTER_BIN;
  if (process.platform === 'win32') {
    const winDefault = 'C:\\src\\flutter\\bin\\flutter.bat';
    if (fs.existsSync(winDefault)) return winDefault;
  }
  return 'flutter';
}

function parseFlutterExpandedSummary(rawOutput, exitCode) {
  const text = stripAnsi(rawOutput);
  // Matches Flutter test progress lines like "00:04 +12 ~1 -0: All tests passed!"
  const matches = [...text.matchAll(/\d{2}:\d{2}\s+\+(\d+)(?:\s+~(\d+))?(?:\s+-(\d+))?:/g)];
  if (matches.length > 0) {
    const last = matches[matches.length - 1];
    const passed = Number(last[1] || 0);
    const skipped = Number(last[2] || 0);
    const failed = Number(last[3] || 0);
    return {
      passed,
      skipped,
      failed,
      total: passed + skipped + failed
    };
  }
  return {
    passed: 0,
    skipped: 0,
    failed: exitCode === 0 ? 0 : 1,
    total: exitCode === 0 ? 0 : 1
  };
}

async function runFlutterSuite(opts) {
  const dartFiles = listFilesMatching(FLUTTER_DIR, (n) => n.endsWith('_test.dart'));
  if (dartFiles.length === 0) {
    if (!opts.json) {
      console.log('\n=== Flutter E2E Suite: 0 *_test.dart files found in tests/e2e/flutter/ (skipped) ===');
    }
    return {
      ok: true,
      executed: false,
      files: 0,
      total: 0,
      passed: 0,
      failed: 0,
      skipped: 0,
      durationMs: 0
    };
  }

  const flutterBin = resolveFlutterBin();
  const relFiles = dartFiles.map((f) => path.relative(FRONTEND_DIR, f).replace(/\\/g, '/'));

  if (!opts.json) {
    console.log(`\n=== Running Flutter E2E Suite (${relFiles.length} file${relFiles.length === 1 ? '' : 's'}) ===`);
  }

  const args = ['test', '--reporter', 'expanded', ...relFiles];
  const res = await runSubprocess(flutterBin, args, {
    cwd: FRONTEND_DIR,
    env: process.env,
    streamOutput: !opts.json
  });

  const parsed = parseFlutterExpandedSummary(res.stdout, res.code);
  const ok = res.code === 0 && parsed.failed === 0;

  return {
    ok,
    executed: true,
    exitCode: res.code,
    files: relFiles.length,
    total: parsed.total,
    passed: parsed.passed,
    failed: parsed.failed,
    skipped: parsed.skipped,
    durationMs: res.durationMs
  };
}

async function runLiveAndroidSuite(opts) {
  if (!fs.existsSync(LIVE_ANDROID_SCRIPT)) {
    const msg = `Live Android verification script not found at ${LIVE_ANDROID_SCRIPT}`;
    if (!opts.json) {
      console.error(`\n=== Live Android E2E Suite: ${msg} ===`);
    }
    return {
      ok: false,
      executed: false,
      error: msg,
      files: 0,
      total: 0,
      passed: 0,
      failed: 1,
      skipped: 0,
      durationMs: 0
    };
  }

  if (!opts.json) {
    console.log('\n=== Running Live Android + Render E2E Suite ===');
  }

  const pyBin = process.env.PYTHON_BIN || 'python';
  const res = await runSubprocess(pyBin, [LIVE_ANDROID_SCRIPT], {
    cwd: REPO_ROOT,
    env: { ...process.env, PYTHONUNBUFFERED: '1' },
    streamOutput: !opts.json
  });

  const ok = res.code === 0;
  return {
    ok,
    executed: true,
    exitCode: res.code,
    files: 1,
    total: 1,
    passed: ok ? 1 : 0,
    failed: ok ? 0 : 1,
    skipped: 0,
    durationMs: res.durationMs
  };
}

function printSummaryTable(report) {
  console.log('\n====================================================================');
  console.log('  SafeSphere E2E Summary');
  console.log(`  Target: ${report.targetUrl}`);
  console.log('--------------------------------------------------------------------');

  if (report.suites.api) {
    for (const t of report.suites.api.tiers) {
      const status = !t.executed ? 'SKIP (0 files)' : (t.ok ? 'PASS' : 'FAIL');
      console.log(
        `  API ${t.label.padEnd(22)} | ${status.padEnd(14)} | files=${String(t.files).padStart(2)} | pass=${String(t.passed).padStart(3)} fail=${String(t.failed).padStart(2)} skip=${String(t.skipped).padStart(2)} | ${Math.round(t.durationMs)}ms`
      );
    }
  }

  if (report.suites.flutter) {
    const f = report.suites.flutter;
    const status = !f.executed ? 'SKIP (0 files)' : (f.ok ? 'PASS' : 'FAIL');
    console.log(
      `  Flutter E2E               | ${status.padEnd(14)} | files=${String(f.files).padStart(2)} | pass=${String(f.passed).padStart(3)} fail=${String(f.failed).padStart(2)} skip=${String(f.skipped).padStart(2)} | ${Math.round(f.durationMs)}ms`
    );
  }

  if (report.suites.live) {
    const l = report.suites.live;
    const status = !l.executed ? 'FAIL (missing)' : (l.ok ? 'PASS' : 'FAIL');
    console.log(
      `  Live Android + Render     | ${status.padEnd(14)} | files=${String(l.files).padStart(2)} | pass=${String(l.passed).padStart(3)} fail=${String(l.failed).padStart(2)} skip=${String(l.skipped).padStart(2)} | ${Math.round(l.durationMs)}ms`
    );
  }

  console.log('--------------------------------------------------------------------');
  console.log(
    `  TOTAL: pass=${report.totals.passed} fail=${report.totals.failed} skip=${report.totals.skipped} total=${report.totals.total} (${Math.round(report.totals.durationMs)}ms) -> ${report.ok ? 'PASS' : 'FAIL'}`
  );
  console.log('====================================================================\n');
}

async function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(err.message);
    process.exit(2);
  }

  if (opts.help) {
    console.log(
      'Usage: node tests/e2e/run_e2e.js [--tier=1|2|3|4|smoke|all] [--suite=api|flutter|live|all] [--live-safe] [--json]'
    );
    process.exit(0);
  }

  const runApi = opts.suite === 'api' || opts.suite === 'all';
  const runFlutter = opts.suite === 'flutter' || opts.suite === 'all';
  const runLive = opts.suite === 'live';

  const suites = {};
  if (runApi) {
    suites.api = await runApiSuite(opts);
  }
  if (runFlutter) {
    suites.flutter = await runFlutterSuite(opts);
  }
  if (runLive) {
    suites.live = await runLiveAndroidSuite(opts);
  }

  const suiteList = Object.values(suites);
  const totals = suiteList.reduce(
    (acc, s) => {
      acc.passed += s.passed || 0;
      acc.failed += s.failed || 0;
      acc.skipped += s.skipped || 0;
      acc.total += s.total || 0;
      acc.durationMs += s.durationMs || 0;
      return acc;
    },
    { passed: 0, failed: 0, skipped: 0, total: 0, durationMs: 0 }
  );

  const ok = suiteList.every((s) => s.ok);
  const targetUrl = opts.liveSafe
    ? (process.env.SAFESPHERE_E2E_URL || DEFAULT_LIVE_URL)
    : (process.env.SAFESPHERE_E2E_URL || 'ephemeral-local (127.0.0.1)');

  const report = {
    ok,
    timestamp: new Date().toISOString(),
    tier: opts.tier,
    suite: opts.suite,
    liveSafe: opts.liveSafe,
    targetUrl,
    suites,
    totals
  };

  if (opts.json) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    printSummaryTable(report);
  }

  process.exit(ok ? 0 : 1);
}

main().catch((err) => {
  console.error('run_e2e fatal error:', err);
  process.exit(1);
});
