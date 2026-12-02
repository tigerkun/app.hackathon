/**
 * Test Server Harness
 * Boots Express on ephemeral port (0) for zero-port-collision isolated integration testing.
 */

// Test isolation: never inherit REAL provider credentials from the dev .env —
// suites that exercise dispatch set their own keys per-test (email_gateway).
// Without this, configured providers make tests send real emails and devOtp
// never surfaces, breaking the deterministic dev-fallback contract.
// NOTE: assign '' (not delete) — config's dotenv load skips keys already
// present in process.env, so empty strings survive; deletes would be re-filled.
process.env.BREVO_API_KEY = '';
process.env.BREVO_SENDER_EMAIL = '';
process.env.RESEND_API_KEY = '';
process.env.OTP_FROM_EMAIL = '';

const http = require('http');
const { app } = require('../../src/app');
const { db } = require('../../src/data/store');

async function startTestServer() {
  // Ensure clean test environment state
  process.env.NODE_ENV = 'test';
  db.reset();

  const server = http.createServer(app);

  await new Promise((resolve, reject) => {
    server.listen(0, '127.0.0.1', (err) => {
      if (err) reject(err);
      else resolve();
    });
  });

  const address = server.address();
  const port = address.port;
  const baseUrl = `http://127.0.0.1:${port}`;

  return {
    baseUrl,
    request: async (path, options = {}) => {
      const url = `${baseUrl}${path}`;
      const headers = {
        'Content-Type': 'application/json',
        ...(options.headers || {})
      };

      const response = await fetch(url, {
        method: options.method || 'GET',
        headers,
        body: options.body !== undefined ? JSON.stringify(options.body) : undefined
      });

      let jsonBody = null;
      try {
        jsonBody = await response.json();
      } catch (e) {
        jsonBody = null;
      }

      return {
        status: response.status,
        headers: response.headers,
        body: jsonBody
      };
    },
    close: () =>
      new Promise((resolve) => {
        server.close(resolve);
      })
  };
}

module.exports = {
  startTestServer
};
