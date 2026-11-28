// Copies the Flutter web build into backend/public/web for same-origin serving.
const fs = require('fs');
const path = require('path');
const src = path.join(__dirname, '..', '..', 'frontend', 'build', 'web');
const dest = path.join(__dirname, '..', 'public', 'web');
if (!fs.existsSync(path.join(src, 'index.html'))) {
  console.error('frontend/build/web/index.html not found — run flutter build web first');
  process.exit(1);
}
fs.rmSync(dest, { recursive: true, force: true });
fs.cpSync(src, dest, { recursive: true });
// WASM-only renderer artifacts aren't needed for the JS build.
for (const f of fs.readdirSync(path.join(dest, 'canvaskit'))) {
  if (/^(skwasm|wimp)/.test(f) || f.endsWith('.symbols') || f.endsWith('.map')) {
    fs.rmSync(path.join(dest, 'canvaskit', f), { force: true });
  }
}
console.log('Synced Flutter web build ->', dest);
