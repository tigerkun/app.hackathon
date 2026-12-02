'use strict';

const path = require('node:path');
const { WebSocket } = require(path.resolve(__dirname, '../../../backend/node_modules/ws'));
const { uniqueUser } = require('./fixtures');

function deriveWsBaseUrl(baseUrl) {
  const clean = String(baseUrl).replace(/\/+$/, '');
  if (/^https:\/\//i.test(clean)) {
    return clean.replace(/^https:\/\//i, 'wss://');
  }
  if (/^http:\/\//i.test(clean)) {
    return clean.replace(/^http:\/\//i, 'ws://');
  }
  return clean;
}

function extractAuthPayload(res) {
  const d = res && res.data ? res.data : {};
  const inner = d.data && typeof d.data === 'object' ? d.data : {};
  const user = d.user || inner.user || null;
  const token = d.accessToken || inner.accessToken || null;
  const refreshToken = d.refreshToken || inner.refreshToken || null;
  return { user, token, refreshToken };
}

function createClient(baseUrl) {
  if (!baseUrl || typeof baseUrl !== 'string') {
    throw new Error('createClient(baseUrl) requires a non-empty baseUrl');
  }
  const normalizedBaseUrl = baseUrl.replace(/\/+$/, '');

  async function raw(method, reqPath, { body, headers, token } = {}) {
    const targetPath = String(reqPath || '/');
    const url = /^https?:\/\//i.test(targetPath)
      ? targetPath
      : `${normalizedBaseUrl}${targetPath.startsWith('/') ? '' : '/'}${targetPath}`;

    const reqHeaders = { ...(headers || {}) };
    if (token && !Object.keys(reqHeaders).some((k) => k.toLowerCase() === 'authorization')) {
      reqHeaders.Authorization = `Bearer ${token}`;
    }

    let payload;
    if (body !== undefined) {
      if (typeof body === 'string' || Buffer.isBuffer(body) || body instanceof Uint8Array) {
        payload = body;
      } else {
        payload = JSON.stringify(body);
        if (!Object.keys(reqHeaders).some((k) => k.toLowerCase() === 'content-type')) {
          reqHeaders['Content-Type'] = 'application/json';
        }
      }
    }

    const response = await fetch(url, {
      method: String(method || 'GET').toUpperCase(),
      headers: reqHeaders,
      body: payload
    });

    const text = await response.text();
    let data = null;
    if (text) {
      try {
        data = JSON.parse(text);
      } catch (_) {
        data = null;
      }
    }

    return {
      status: response.status,
      ok: response.ok,
      headers: response.headers,
      data,
      text
    };
  }

  function get(reqPath, opts = {}) {
    return raw('GET', reqPath, opts);
  }

  function post(reqPath, body, opts = {}) {
    return raw('POST', reqPath, { ...opts, body });
  }

  function patch(reqPath, body, opts = {}) {
    return raw('PATCH', reqPath, { ...opts, body });
  }

  function del(reqPath, optsOrBody = {}, maybeOpts = undefined) {
    if (maybeOpts !== undefined) {
      return raw('DELETE', reqPath, { ...maybeOpts, body: optsOrBody });
    }
    if (
      optsOrBody &&
      typeof optsOrBody === 'object' &&
      (optsOrBody.token !== undefined || optsOrBody.headers !== undefined || optsOrBody.body !== undefined)
    ) {
      return raw('DELETE', reqPath, optsOrBody);
    }
    if (optsOrBody && typeof optsOrBody === 'object' && Object.keys(optsOrBody).length > 0) {
      return raw('DELETE', reqPath, { body: optsOrBody });
    }
    return raw('DELETE', reqPath, {});
  }

  async function registerCitizen(opts = {}) {
    const defaults = uniqueUser(opts.prefix || 'citizen');
    const payload = {
      name: opts.name || defaults.name,
      email: opts.email || defaults.email,
      phone: opts.phone || defaults.phone,
      password: opts.password || defaults.password,
      pin: opts.pin !== undefined ? opts.pin : defaults.pin
    };
    if (opts.emergencyContact !== undefined) {
      payload.emergencyContact = opts.emergencyContact;
    }
    if (opts.emergencyContacts !== undefined) {
      payload.emergencyContacts = opts.emergencyContacts;
    }

    const res = await post('/api/v1/auth/register', payload);
    if (!res.ok) {
      throw new Error(
        `registerCitizen failed with HTTP ${res.status}: ${res.text}`
      );
    }
    const { user, token, refreshToken } = extractAuthPayload(res);
    return {
      user,
      token,
      refreshToken,
      credentials: payload,
      res
    };
  }

  async function login({ email, phone, emailOrPhone, password } = {}) {
    const identifier = emailOrPhone || email || phone;
    const res = await post('/api/v1/auth/login', {
      emailOrPhone: identifier,
      password
    });
    const { user, token, refreshToken } = extractAuthPayload(res);
    return { user, token, refreshToken, res };
  }

  async function registerVerifiedCitizen(opts = {}) {
    const reg = await registerCitizen(opts);
    const purpose = opts.purpose || 'verification';

    const otpSendRes = await post('/api/v1/auth/otp/send', {
      phone: reg.credentials.phone,
      email: reg.credentials.email,
      purpose
    });
    if (!otpSendRes.ok) {
      throw new Error(
        `registerVerifiedCitizen otp/send failed with HTTP ${otpSendRes.status}: ${otpSendRes.text}`
      );
    }

    const otp = opts.otp || otpSendRes.data?.devOtp || otpSendRes.data?.data?.devOtp;
    if (!otp) {
      throw new Error(
        `registerVerifiedCitizen did not receive devOtp from /auth/otp/send (channel=${otpSendRes.data?.channel}). Ensure server runs in test/demo mode or pass opts.otp.`
      );
    }

    const otpVerifyRes = await post('/api/v1/auth/otp/verify', {
      phone: reg.credentials.phone,
      otp: String(otp),
      purpose
    });
    if (!otpVerifyRes.ok) {
      throw new Error(
        `registerVerifiedCitizen otp/verify failed with HTTP ${otpVerifyRes.status}: ${otpVerifyRes.text}`
      );
    }

    const verifiedAuth = extractAuthPayload(otpVerifyRes);
    let user = verifiedAuth.user || reg.user;
    const token = verifiedAuth.token || reg.token;
    const refreshToken = verifiedAuth.refreshToken || reg.refreshToken;

    let aadhaarRes = null;
    if (opts.aadhaarLast4) {
      aadhaarRes = await post(
        '/api/v1/auth/aadhaar/link',
        { aadhaarLast4: String(opts.aadhaarLast4) },
        { token }
      );
      if (!aadhaarRes.ok) {
        throw new Error(
          `registerVerifiedCitizen aadhaar/link failed with HTTP ${aadhaarRes.status}: ${aadhaarRes.text}`
        );
      }
      const meRes = await get('/api/v1/auth/me', { token });
      if (meRes.ok) {
        user = meRes.data?.user || meRes.data?.data || user;
      }
    }

    return {
      user,
      token,
      refreshToken,
      credentials: reg.credentials,
      res: otpVerifyRes,
      otpSendRes,
      aadhaarRes
    };
  }

  function connectWs(wsUrlOrPath = '/ws/sos', token = null, { openTimeoutMs = 5000 } = {}) {
    let fullUrl;
    if (typeof wsUrlOrPath === 'string' && /^wss?:\/\//i.test(wsUrlOrPath)) {
      fullUrl = wsUrlOrPath;
    } else {
      const p = String(wsUrlOrPath || '/ws/sos');
      fullUrl = `${deriveWsBaseUrl(normalizedBaseUrl)}${p.startsWith('/') ? '' : '/'}${p}`;
    }

    const wsOptions = token
      ? { headers: { Authorization: `Bearer ${token}` } }
      : undefined;

    const ws = new WebSocket(fullUrl, wsOptions);
    const messages = [];
    const waiters = new Set();

    // Attach message handler immediately before 'open' so initial frames
    // (such as CONNECTION_ESTABLISHED) are never dropped.
    ws.on('message', (rawData) => {
      const text = Buffer.isBuffer(rawData) ? rawData.toString('utf8') : String(rawData);
      let parsed = text;
      try {
        parsed = JSON.parse(text);
      } catch (_) {
        // Keep raw text when frame is non-JSON
      }
      messages.push(parsed);
      for (const waiter of Array.from(waiters)) {
        try {
          if (waiter.predicate(parsed)) {
            waiters.delete(waiter);
            clearTimeout(waiter.timer);
            waiter.resolve(parsed);
          }
        } catch (err) {
          waiters.delete(waiter);
          clearTimeout(waiter.timer);
          waiter.reject(err);
        }
      }
    });

    function waitFor(predicate, timeoutMs = 5000) {
      if (typeof predicate !== 'function') {
        return Promise.reject(new Error('waitFor(predicate) requires a predicate function'));
      }
      for (const existing of messages) {
        if (predicate(existing)) {
          return Promise.resolve(existing);
        }
      }
      return new Promise((resolve, reject) => {
        const waiter = { predicate, resolve, reject, timer: null };
        waiter.timer = setTimeout(() => {
          waiters.delete(waiter);
          const seenTypes = messages.map((m) => (m && typeof m === 'object' ? m.type || JSON.stringify(m) : String(m)));
          reject(new Error(`Timed out after ${timeoutMs}ms waiting for WS message. Seen: [${seenTypes.join(', ')}]`));
        }, timeoutMs);
        waiters.add(waiter);
      });
    }

    function send(obj) {
      const payload = typeof obj === 'string' ? obj : JSON.stringify(obj);
      ws.send(payload);
    }

    function close() {
      return new Promise((resolve) => {
        for (const waiter of waiters) {
          clearTimeout(waiter.timer);
        }
        waiters.clear();
        if (ws.readyState === WebSocket.CLOSED) {
          return resolve();
        }
        const forceTimer = setTimeout(() => {
          try {
            ws.terminate();
          } catch (_) {}
          resolve();
        }, 1000);
        ws.once('close', () => {
          clearTimeout(forceTimer);
          resolve();
        });
        try {
          ws.close();
        } catch (_) {
          clearTimeout(forceTimer);
          resolve();
        }
      });
    }

    return new Promise((resolve, reject) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          try {
            ws.terminate();
          } catch (_) {}
          reject(new Error(`Timed out after ${openTimeoutMs}ms connecting WebSocket to ${fullUrl}`));
        }
      }, openTimeoutMs);

      ws.once('open', () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve({ ws, messages, waitFor, send, close });
        }
      });

      ws.once('error', (err) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(err);
        }
      });
    });
  }

  return {
    baseUrl: normalizedBaseUrl,
    get,
    post,
    patch,
    del,
    raw,
    registerCitizen,
    login,
    registerVerifiedCitizen,
    connectWs
  };
}

module.exports = {
  createClient
};
