'use strict';

const crypto = require('node:crypto');

const DELHI_COORDS = Object.freeze({ latitude: 28.6139, longitude: 77.2090 });
const SEHORE_COORDS = Object.freeze({ latitude: 23.2030, longitude: 77.0844 });
const REMOTE_OCEAN_COORDS = Object.freeze({ latitude: -48.8767, longitude: -123.3933 });

let userCounter = 0;

/**
 * Compute IEEE 802.3 CRC-32 for PNG chunk integrity.
 */
const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n += 1) {
    let c = n;
    for (let k = 0; k < 8; k += 1) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i += 1) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const typeBuf = Buffer.from(type, 'ascii');
  const lenBuf = Buffer.alloc(4);
  lenBuf.writeUInt32BE(data.length, 0);
  const crcInput = Buffer.concat([typeBuf, data]);
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(crcInput), 0);
  return Buffer.concat([lenBuf, typeBuf, data, crcBuf]);
}

/**
 * Generates a minimal valid JPEG binary payload (<= 50KB) with SOI (FF D8 FF E0)
 * JFIF header and EOI (FF D9) trailer.
 */
function makeValidJpegBase64(dataUrlPrefix = false) {
  const header = Buffer.from([
    0xff, 0xd8, 0xff, 0xe0, // SOI + APP0
    0x00, 0x10,             // APP0 length = 16
    0x4a, 0x46, 0x49, 0x46, 0x00, // "JFIF\0"
    0x01, 0x01,             // version 1.1
    0x00,                   // units
    0x00, 0x01, 0x00, 0x01, // X/Y density 1x1
    0x00, 0x00              // thumbnail 0x00
  ]);
  // Minimal SOS/comment payload so buffer is non-trivial yet tiny (256 bytes total)
  const commentMarker = Buffer.from([0xff, 0xfe, 0x00, 0x10]);
  const commentBody = Buffer.from('SafeSphereE2E0', 'ascii'); // 14 bytes -> length 16
  const body = Buffer.alloc(218, 0x00);
  const footer = Buffer.from([0xff, 0xd9]); // EOI
  const buf = Buffer.concat([header, commentMarker, commentBody, body, footer]);
  const b64 = buf.toString('base64');
  return dataUrlPrefix ? `data:image/jpeg;base64,${b64}` : b64;
}

/**
 * Generates a valid 1x1 RGB PNG binary payload (<= 50KB) with PNG signature,
 * IHDR, IDAT (zlib compressed scanline), and IEND chunks.
 */
function makeValidPngBase64(dataUrlPrefix = false) {
  const zlib = require('node:zlib');
  const signature = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

  const ihdrData = Buffer.alloc(13);
  ihdrData.writeUInt32BE(1, 0); // width = 1
  ihdrData.writeUInt32BE(1, 4); // height = 1
  ihdrData[8] = 8;              // bit depth = 8
  ihdrData[9] = 2;              // color type = 2 (RGB)
  ihdrData[10] = 0;             // compression = 0
  ihdrData[11] = 0;             // filter = 0
  ihdrData[12] = 0;             // interlace = 0

  // Scanline: filter byte 0 + R, G, B
  const rawScanline = Buffer.from([0x00, 0x22, 0x88, 0xdd]);
  const compressed = zlib.deflateSync(rawScanline);

  const buf = Buffer.concat([
    signature,
    pngChunk('IHDR', ihdrData),
    pngChunk('IDAT', compressed),
    pngChunk('IEND', Buffer.alloc(0))
  ]);
  const b64 = buf.toString('base64');
  return dataUrlPrefix ? `data:image/png;base64,${b64}` : b64;
}

/**
 * Generates an oversized JPEG binary payload (> 500KB by default) with valid
 * JPEG SOI/EOI framing.
 */
function makeOversizedJpegBase64(bytes = 600 * 1024, dataUrlPrefix = false) {
  const targetSize = Math.max(Number(bytes) || 600 * 1024, 500 * 1024 + 1024);
  const header = Buffer.from([
    0xff, 0xd8, 0xff, 0xe0,
    0x00, 0x10,
    0x4a, 0x46, 0x49, 0x46, 0x00,
    0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00
  ]);
  const footer = Buffer.from([0xff, 0xd9]);
  const fillerLen = targetSize - header.length - footer.length;
  const filler = Buffer.alloc(fillerLen, 0xaa);
  const buf = Buffer.concat([header, filler, footer]);
  const b64 = buf.toString('base64');
  return dataUrlPrefix ? `data:image/jpeg;base64,${b64}` : b64;
}

/**
 * Generates a MIME-spoofed payload claiming image/png whose decoded bytes
 * start with JPEG magic bytes (FF D8 FF) instead of PNG magic bytes.
 */
function makeSpoofedPngWithJpegBytes() {
  const jpegRawB64 = makeValidJpegBase64(false);
  return `data:image/png;base64,${jpegRawB64}`;
}

/**
 * Generates unique user registration fixtures guaranteed not to collide across
 * concurrent or sequential tests.
 */
function uniqueUser(prefix = 'citizen') {
  userCounter += 1;
  const safePrefix = String(prefix || 'citizen').replace(/[^a-zA-Z0-9_-]/g, '_');
  const rand = crypto.randomInt(1000, 9999);
  const ts = Date.now().toString().slice(-6);
  const seq = String(userCounter).padStart(4, '0');
  // 10-digit Indian mobile number starting with 9: +91 9 + 9 digits
  // Combine pid/counter/rand modulo 10^9 so every user gets a valid unique phone.
  const nineDigits = String(
    ((process.pid % 100) * 10000000 + userCounter * 10000 + rand) % 1000000000
  ).padStart(9, '0');

  return {
    name: `${safePrefix} User ${seq}`,
    email: `${safePrefix.toLowerCase()}_${ts}_${seq}_${rand}@safesphere.e2e.test`,
    phone: `+919${nineDigits}`,
    password: `SafeSphere#${seq}!${rand}`,
    pin: '4829'
  };
}

module.exports = {
  makeValidJpegBase64,
  makeValidPngBase64,
  makeOversizedJpegBase64,
  makeSpoofedPngWithJpegBytes,
  uniqueUser,
  DELHI_COORDS,
  SEHORE_COORDS,
  REMOTE_OCEAN_COORDS
};
