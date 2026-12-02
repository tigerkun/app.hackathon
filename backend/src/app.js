/**
 * SafeSphere Express Application
 * Configures middleware, security, route aggregators, and centralized error handling.
 */

const express = require('express');
const cors = require('cors');
const config = require('./config');
const apiV1Router = require('./routes');
const { globalLimiter } = require('./middleware/rateLimiter');
const { notFoundHandler, errorHandler } = require('./middleware/errorHandler');

const app = express();
const configuredCorsOrigins = config.corsOrigin
  .split(',')
  .map((origin) => origin.trim())
  .filter(Boolean);

function isAllowedCorsOrigin(
  origin,
  allowedOrigins = configuredCorsOrigins,
  isProduction = config.isProduction
) {
  if (!origin) return true;
  if (allowedOrigins.includes(origin)) return true;
  return !isProduction && allowedOrigins.includes('*');
}

// Security & Parsing Middleware
app.use(cors({
  origin: (origin, callback) => callback(null, isAllowedCorsOrigin(origin)),
  credentials: true,
  methods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS'],
  allowedHeaders: ['Content-Type', 'Authorization', 'X-Requested-With']
}));

app.use(express.json({ limit: '10mb' }));
app.use(express.urlencoded({ extended: true, limit: '10mb' }));

// M-sec: baseline security headers (Lighthouse Best Practices).
// CSP allows the Flutter web build (wasm + inline bootstrap) and the tracker
// page (inline styles/scripts); HSTS only over HTTPS; COOP/XFO isolate and
// block clickjacking. API JSON responses are unaffected functionally.
app.use((req, res, next) => {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('X-Frame-Options', 'DENY');
  res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
  res.setHeader('Referrer-Policy', 'strict-origin-when-cross-origin');
  if (req.secure || req.get('x-forwarded-proto') === 'https') {
    res.setHeader('Strict-Transport-Security', 'max-age=31536000; includeSubDomains');
  }
  res.setHeader(
    'Content-Security-Policy',
    "default-src 'self'; " +
    "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; " +
    "style-src 'self' 'unsafe-inline'; " +
    "img-src 'self' data: https://*.openstreetmap.org https://*.carto.com https://*.openfreemap.org; " +
    "connect-src 'self' https://*.openfreemap.org https://*.overpass-api.de https://overpass.kumi.systems https://overpass.osm.ch https://tile.openstreetmap.org https://api.maptiler.com; " +
    "font-src 'self' data:; " +
    "worker-src 'self' blob:; " +
    "frame-ancestors 'none'; " +
    "base-uri 'self'; " +
    "form-action 'self'"
  );
  next();
});

// Global sliding window rate limiter
app.use(globalLimiter);

const path = require('path');
const fs = require('fs');
const { trackerHtml } = require('./views/trackerPage');
const { privacyPolicyHtml } = require('./views/privacyPolicyPage');

// Optional Flutter web build served same-origin (Lighthouse/browser access).
// Generated via `npm run build:web` (copies frontend/build/web here).
const webDir = path.join(__dirname, '..', 'public', 'web');
const hasWebBuild = fs.existsSync(path.join(webDir, 'index.html'));

// Root System Health Check (for Docker, load balancers, and monitoring)
app.get('/health', (req, res) => {
  const start = Date.now();
  let dbStatus = 'OK';
  let dbReachable = true;

  try {
    const { db } = require('./data/store');
    if (!db || typeof db.ping !== 'function' || !db.ping()) {
      dbStatus = 'ERROR';
      dbReachable = false;
    }
  } catch (err) {
    dbStatus = 'ERROR';
    dbReachable = false;
  }

  let wsClients = 0;
  try {
    const serverModule = require('./server');
    if (typeof serverModule.getWebSocketClientCount === 'function') {
      wsClients = serverModule.getWebSocketClientCount();
    } else if (serverModule.wss && serverModule.wss.clients) {
      wsClients = serverModule.wss.clients.size;
    }
  } catch (_) {
    wsClients = 0;
  }

  const uptime = process.uptime();
  const isHealthy = dbReachable;

  res.status(isHealthy ? 200 : 503).json({
    status: isHealthy ? 'healthy' : 'unhealthy',
    timestamp: new Date().toISOString(),
    service: 'safesphere-backend',
    version: '1.0.0',
    uptime,
    uptimeSeconds: Math.floor(uptime),
    database: dbStatus,
    databaseStatus: dbStatus,
    db: dbStatus.toLowerCase(),
    wsClients,
    wsClientCount: wsClients,
    isProduction: config.isProduction,
    demoMode: config.isDemoMode,
    responseTimeMs: Date.now() - start
  });
});

// Lightweight Liveness Endpoint (Docker / K8s liveness probe)
app.get('/healthz', (req, res) => {
  res.status(200).json({ status: 'ok' });
});

// Root API Metadata or Browser-accessible Guardian Tracker (W2-1)
app.get('/', (req, res) => {
  if (req.query.session || req.query.sessionId || req.query.token) {
    res.setHeader('Content-Type', 'text/html; charset=utf-8');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    return res.status(200).send(trackerHtml);
  }
  if (hasWebBuild && (req.get('accept') || '').includes('text/html')) {
    return res.sendFile(path.join(webDir, 'index.html'));
  }
  res.status(200).json({
    name: 'SafeSphere API Service',
    status: 'operational',
    version: '1.0.0',
    apiRoot: '/api/v1'
  });
});

// Dedicated /track browser route
app.get('/track', (req, res) => {
  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  return res.status(200).send(trackerHtml);
});

// Public Privacy Policy HTML page for Play Store Data Safety & DPDP Act compliance
app.get(['/privacy', '/privacy-policy'], (req, res) => {
  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  return res.status(200).send(privacyPolicyHtml);
});

// API Version 1
app.use('/api/v1', apiV1Router);

// Flutter web SPA: static assets + client-side route fallback.
// Registered after API routes so /api/* 404s stay JSON, not HTML.
if (hasWebBuild) {
  app.use(express.static(webDir, { index: false, maxAge: '1h' }));
  app.get('*', (req, res, next) => {
    if (req.path.startsWith('/api') || req.path === '/ws') return next();
    if (!(req.get('accept') || '').includes('text/html')) return next();
    res.sendFile(path.join(webDir, 'index.html'));
  });
}

// Centralized Error Handling
app.use(notFoundHandler);
app.use(errorHandler);

module.exports = {
  app,
  isAllowedCorsOrigin
};
