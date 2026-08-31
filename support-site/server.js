// Tiny zero-dependency static server for the Planfect support page.
// Railway sets PORT; the support email is injected from SUPPORT_EMAIL (set it in Railway,
// so the address never lives in the repo).
const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = process.env.PORT || 3000;
const EMAIL = process.env.SUPPORT_EMAIL || 'support@planfect.app';
const page = (file) =>
  fs.readFileSync(path.join(__dirname, 'public', file), 'utf8').replace(/__SUPPORT_EMAIL__/g, EMAIL);
const support = page('index.html');
const privacy = page('privacy.html');
const showcase = page('showcase.html');

// ---- Supabase keep-alive ---------------------------------------------------------------------
// A free-tier Supabase project is paused after 7 days without activity, which would take the
// shipped app, the widget and the live demo down with it. This box is already up 24 hours a day —
// it is the App Store support URL — so it does the cheapest thing that counts as activity: one
// RLS-guarded SELECT against Postgres every few hours.
//
// The anon key is public by design (it ships inside the iOS binary; RLS decides what it may read).
// With no signed-in user the query matches no rows and returns [], so this reads nobody's data.
const SUPABASE_URL = process.env.SUPABASE_URL || 'https://piyfhwmrumbexofbjqyu.supabase.co';
const SUPABASE_ANON_KEY =
  process.env.SUPABASE_ANON_KEY ||
  'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InBpeWZod21ydW1iZXhvZmJqcXl1Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODE0ODAwOTQsImV4cCI6MjA5NzA1NjA5NH0.3QG9PNI_8hqpxaj_mNyO8lHIO9UTogJiEyoFPqvAUqU';
// Every 6h — well inside the 7-day window even if a few pings in a row fail.
const KEEPALIVE_HOURS = Number(process.env.KEEPALIVE_INTERVAL_HOURS || 6);

let lastPing = null; // { at, ok, status } — served on /keepalive so a pause can be caught early.

async function pingSupabase() {
  const at = new Date().toISOString();
  try {
    const res = await fetch(SUPABASE_URL + '/rest/v1/tasks?select=id&limit=1', {
      headers: { apikey: SUPABASE_ANON_KEY, authorization: 'Bearer ' + SUPABASE_ANON_KEY },
      signal: AbortSignal.timeout(15000),
    });
    lastPing = { at, ok: res.ok, status: res.status };
  } catch (err) {
    lastPing = { at, ok: false, status: String((err && err.message) || err) };
  }
  console.log(`[keepalive] supabase ${lastPing.ok ? 'ok' : 'FAILED'} (${lastPing.status})`);
}

if (KEEPALIVE_HOURS > 0) {
  pingSupabase();
  setInterval(pingSupabase, KEEPALIVE_HOURS * 60 * 60 * 1000).unref();
}

http
  .createServer((req, res) => {
    const url = (req.url || '/').split('?')[0];
    if (url === '/healthz') {
      res.writeHead(200, { 'content-type': 'text/plain' });
      return res.end('ok');
    }
    // Last keep-alive result, so "is the backend still awake?" is one curl away.
    if (url === '/keepalive') {
      res.writeHead(200, { 'content-type': 'application/json' });
      return res.end(JSON.stringify({ everyHours: KEEPALIVE_HOURS, last: lastPing }));
    }
    // Static screenshots (served by us, so the showcase doesn't depend on the GitHub repo being
    // public). Read as binary; reject anything that escapes public/screenshots.
    if (url.startsWith('/screenshots/')) {
      const rel = path.normalize(url).replace(/^(\.\.(\/|\\|$))+/, '');
      const fp = path.join(__dirname, 'public', rel);
      const root = path.join(__dirname, 'public', 'screenshots');
      if (fp !== root && !fp.startsWith(root + path.sep)) {
        res.writeHead(403, { 'content-type': 'text/plain' });
        return res.end('forbidden');
      }
      return fs.readFile(fp, (err, buf) => {
        if (err) {
          res.writeHead(404, { 'content-type': 'text/plain' });
          return res.end('not found');
        }
        res.writeHead(200, { 'content-type': 'image/png', 'cache-control': 'public, max-age=86400' });
        res.end(buf);
      });
    }
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
    res.end(url === '/privacy' ? privacy : url === '/showcase' ? showcase : support);
  })
  .listen(PORT, () => console.log(`Planfect support site listening on ${PORT}`));
