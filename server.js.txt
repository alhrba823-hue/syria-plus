'use strict';
/*
 * Syria Plus backend (points only, no money handling).
 * Requires Node 22+. No npm packages: uses node:sqlite, node:http and node:crypto.
 * Run: node server.js   (add --disable-warning=ExperimentalWarning to silence the sqlite notice)
 */
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');

const PORT = Number(process.env.PORT) || 3000;
const TZ = 'Asia/Damascus';
const db = new DatabaseSync(process.env.DB_FILE || path.join(__dirname, 'syriaplus.db'));

db.exec(`
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS users(
  id INTEGER PRIMARY KEY,
  username TEXT NOT NULL UNIQUE COLLATE NOCASE,
  salt TEXT NOT NULL,
  hash TEXT NOT NULL,
  points INTEGER NOT NULL DEFAULT 0,
  streak INTEGER NOT NULL DEFAULT 0,
  best INTEGER NOT NULL DEFAULT 0,
  last_checkin TEXT NOT NULL DEFAULT '',
  code TEXT NOT NULL UNIQUE,
  invited_by INTEGER REFERENCES users(id),
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions(
  token_hash TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id),
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS done(
  user_id INTEGER NOT NULL, day TEXT NOT NULL, task TEXT NOT NULL,
  PRIMARY KEY(user_id, day, task)
);
CREATE TABLE IF NOT EXISTS votes(
  user_id INTEGER NOT NULL, poll TEXT NOT NULL, option INTEGER NOT NULL,
  PRIMARY KEY(user_id, poll)
);
CREATE TABLE IF NOT EXISTS ledger(
  id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, day TEXT NOT NULL,
  reason TEXT NOT NULL, amount INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_users_points ON users(points DESC);
CREATE INDEX IF NOT EXISTS idx_ledger_user ON ledger(user_id, day, reason);
`);

/* ---------- content (kept on the server so clients cannot forge answers) ---------- */
const REWARD = [10, 10, 15, 15, 20, 20, 50];
const POLLS = [
  { id: 'p1', q: 'ما الميزة التي تريدها أولًا في سوريا بلاس؟', o: ['مهام جديدة كل أسبوع', 'مسابقات ثقافية', 'لوحة المتصدرين', 'ألوان وثيمات'] },
  { id: 'p2', q: 'ما أفضل وقت لتذكيرك بمهام اليوم؟', o: ['صباحًا', 'ظهرًا', 'مساءً', 'قبل النوم'] },
  { id: 'p3', q: 'أي نوع من المحتوى تفضّل؟', o: ['ثقافة وتاريخ', 'رياضة', 'تقنية', 'طبخ'] }
];
const QUIZ = [
  { q: 'ما اسم أطول نهر يجري في سوريا؟', o: ['العاصي', 'الفرات', 'بردى', 'الخابور'], a: 1 },
  { q: 'في أي محافظة تقع قلعة الحصن؟', o: ['اللاذقية', 'درعا', 'حمص', 'الرقة'], a: 2 },
  { q: 'ما اسم المدينة الأثرية الشهيرة في البادية السورية، ومعروفة بأعمدتها؟', o: ['بصرى', 'أفاميا', 'معلولا', 'تدمر'], a: 3 },
  { q: 'ما أكبر المدن السورية على الساحل؟', o: ['اللاذقية', 'طرطوس', 'بانياس', 'جبلة'], a: 0 }
];
const FACTS = [
  'دمشق من أقدم العواصم المأهولة باستمرار في العالم.',
  'سوق الحميدية في دمشق القديمة من أشهر الأسواق المسقوفة في المنطقة.',
  'قلعة حلب من أقدم القلاع وأكبرها في العالم.'
];
const LIMITS = { referralsPerDay: 5, referralReward: 50, welcome: 10, share: 20, read: 5, pollTask: 5, pollVote: 10, quizRight: 15, quizTry: 3 };

/* ---------- helpers ---------- */
const fmtDay = (ms) => new Date(ms).toLocaleDateString('en-CA', { timeZone: TZ });
const today = () => fmtDay(Date.now());
const yesterday = () => fmtDay(Date.now() - 864e5);
const dayIndex = () => Math.floor(Date.now() / 864e5);

function tx(fn) {
  db.exec('BEGIN IMMEDIATE');
  try { const r = fn(); db.exec('COMMIT'); return r; }
  catch (e) { db.exec('ROLLBACK'); throw e; }
}
function award(userId, amount, reason) {
  db.prepare('UPDATE users SET points = points + ? WHERE id = ?').run(amount, userId);
  db.prepare('INSERT INTO ledger(user_id, day, reason, amount) VALUES(?,?,?,?)').run(userId, today(), reason, amount);
}
function markDone(userId, task) {
  const r = db.prepare('INSERT OR IGNORE INTO done(user_id, day, task) VALUES(?,?,?)').run(userId, today(), task);
  return r.changes === 1;
}
function hashPw(pw, salt) { return crypto.scryptSync(pw, salt, 64).toString('hex'); }
const sha = (s) => crypto.createHash('sha256').update(s).digest('hex');
function newCode() {
  const A = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  for (;;) {
    let c = 'SY';
    for (let i = 0; i < 4; i++) c += A[crypto.randomInt(A.length)];
    if (!db.prepare('SELECT 1 FROM users WHERE code = ?').get(c)) return c;
  }
}
function publicUser(u) {
  const doneToday = db.prepare('SELECT task FROM done WHERE user_id = ? AND day = ?').all(u.id, today()).map((r) => r.task);
  const friends = db.prepare('SELECT COUNT(*) AS n FROM users WHERE invited_by = ?').get(u.id).n;
  return {
    username: u.username, points: u.points, streak: u.streak, best: u.best,
    checkedInToday: u.last_checkin === today(),
    streakActive: u.last_checkin === today() || u.last_checkin === yesterday(),
    code: u.code, friends, doneToday
  };
}

/* ---------- tiny rate limiter for auth endpoints ---------- */
const attempts = new Map();
function limited(ip) {
  const now = Date.now(), a = attempts.get(ip) || { n: 0, t: now };
  if (now - a.t > 15 * 60e3) { a.n = 0; a.t = now; }
  a.n++; attempts.set(ip, a);
  return a.n > 20;
}

/* ---------- http plumbing ---------- */
function send(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'X-Content-Type-Options': 'nosniff', 'Cache-Control': 'no-store' });
  res.end(body);
}
function readBody(req) {
  return new Promise((resolve, reject) => {
    let s = '';
    req.on('data', (c) => { s += c; if (s.length > 10_000) { reject(new Error('big')); req.destroy(); } });
    req.on('end', () => { try { resolve(s ? JSON.parse(s) : {}); } catch { reject(new Error('json')); } });
    req.on('error', reject);
  });
}
function authUser(req) {
  const h = req.headers.authorization || '';
  if (!h.startsWith('Bearer ')) return null;
  const row = db.prepare('SELECT u.* FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.token_hash = ?').get(sha(h.slice(7)));
  return row || null;
}
function login(userId) {
  const token = crypto.randomBytes(32).toString('hex');
  db.prepare('INSERT INTO sessions(token_hash, user_id, created_at) VALUES(?,?,?)').run(sha(token), userId, Date.now());
  return token;
}

/* ---------- routes ---------- */
const routes = {
  'POST /api/register': async (req, res, b, ip) => {
    if (limited(ip)) return send(res, 429, { error: 'محاولات كثيرة، حاول لاحقًا.' });
    const username = String(b.username || '').trim();
    const password = String(b.password || '');
    if (!/^[\p{L}\p{N}_]{3,20}$/u.test(username)) return send(res, 400, { error: 'اسم المستخدم من 3 إلى 20 حرفًا أو رقمًا.' });
    if (password.length < 8) return send(res, 400, { error: 'كلمة المرور 8 أحرف على الأقل.' });
    if (db.prepare('SELECT 1 FROM users WHERE username = ?').get(username)) return send(res, 409, { error: 'اسم المستخدم مستخدم.' });
    const inviter = b.invite ? db.prepare('SELECT * FROM users WHERE code = ?').get(String(b.invite).trim().toUpperCase()) : null;
    const salt = crypto.randomBytes(16).toString('hex');
    const result = tx(() => {
      const r = db.prepare('INSERT INTO users(username, salt, hash, code, invited_by, created_at) VALUES(?,?,?,?,?,?)')
        .run(username, salt, hashPw(password, salt), newCode(), inviter ? inviter.id : null, new Date().toISOString());
      const id = Number(r.lastInsertRowid);
      award(id, LIMITS.welcome, 'welcome');
      let rewarded = false;
      if (inviter) {
        const n = db.prepare("SELECT COUNT(*) AS n FROM ledger WHERE user_id = ? AND day = ? AND reason = 'referral'").get(inviter.id, today()).n;
        if (n < LIMITS.referralsPerDay) { award(inviter.id, LIMITS.referralReward, 'referral'); rewarded = true; }
      }
      return { id, rewarded };
    });
    const user = db.prepare('SELECT * FROM users WHERE id = ?').get(result.id);
    send(res, 201, { token: login(user.id), user: publicUser(user), inviterRewarded: result.rewarded });
  },

  'POST /api/login': async (req, res, b, ip) => {
    if (limited(ip)) return send(res, 429, { error: 'محاولات كثيرة، حاول لاحقًا.' });
    const u = db.prepare('SELECT * FROM users WHERE username = ?').get(String(b.username || '').trim());
    const ok = u && crypto.timingSafeEqual(Buffer.from(hashPw(String(b.password || ''), u.salt), 'hex'), Buffer.from(u.hash, 'hex'));
    if (!ok) return send(res, 401, { error: 'اسم المستخدم أو كلمة المرور غير صحيحة.' });
    send(res, 200, { token: login(u.id), user: publicUser(u) });
  },

  'GET /api/me': async (req, res, b, ip, u) => send(res, 200, { user: publicUser(u) }),

  'POST /api/logout': async (req, res, b, ip, u) => {
    db.prepare('DELETE FROM sessions WHERE token_hash = ?').run(sha((req.headers.authorization || '').slice(7)));
    send(res, 200, { ok: true });
  },

  'POST /api/checkin': async (req, res, b, ip, u) => {
    const r = tx(() => {
      const cur = db.prepare('SELECT * FROM users WHERE id = ?').get(u.id);
      if (cur.last_checkin === today()) return null;
      const streak = cur.last_checkin === yesterday() ? cur.streak + 1 : 1;
      const reward = REWARD[(streak - 1) % 7];
      db.prepare('UPDATE users SET streak = ?, best = MAX(best, ?), last_checkin = ? WHERE id = ?').run(streak, streak, today(), u.id);
      award(u.id, reward, 'checkin');
      markDone(u.id, 'checkin');
      return { reward, streak };
    });
    if (!r) return send(res, 409, { error: 'استلمت مكافأة اليوم بالفعل.' });
    send(res, 200, { ...r, user: publicUser(db.prepare('SELECT * FROM users WHERE id = ?').get(u.id)) });
  },

  'POST /api/share': async (req, res, b, ip, u) => {
    const first = tx(() => { if (!markDone(u.id, 'share')) return false; award(u.id, LIMITS.share, 'share'); return true; });
    send(res, 200, { awarded: first ? LIMITS.share : 0, user: publicUser(db.prepare('SELECT * FROM users WHERE id = ?').get(u.id)) });
  },

  'GET /api/daily': async (req, res, b, ip, u) => {
    const q = QUIZ[dayIndex() % QUIZ.length];
    send(res, 200, { fact: FACTS[dayIndex() % FACTS.length], quiz: { q: q.q, o: q.o } });
  },

  'POST /api/read': async (req, res, b, ip, u) => {
    const first = tx(() => { if (!markDone(u.id, 'read')) return false; award(u.id, LIMITS.read, 'read'); return true; });
    send(res, 200, { awarded: first ? LIMITS.read : 0, user: publicUser(db.prepare('SELECT * FROM users WHERE id = ?').get(u.id)) });
  },

  'POST /api/quiz': async (req, res, b, ip, u) => {
    const q = QUIZ[dayIndex() % QUIZ.length], c = Number(b.choice);
    if (!Number.isInteger(c) || c < 0 || c >= q.o.length) return send(res, 400, { error: 'اختيار غير صالح.' });
    const out = tx(() => {
      if (!markDone(u.id, 'quiz')) return null;
      const pts = c === q.a ? LIMITS.quizRight : LIMITS.quizTry;
      award(u.id, pts, 'quiz');
      return pts;
    });
    if (out === null) return send(res, 409, { error: 'أجبت عن سؤال اليوم بالفعل.' });
    send(res, 200, { correct: c === q.a, answer: q.a, awarded: out, user: publicUser(db.prepare('SELECT * FROM users WHERE id = ?').get(u.id)) });
  },

  'GET /api/polls': async (req, res, b, ip, u) => {
    const out = POLLS.map((p) => {
      const mine = db.prepare('SELECT option FROM votes WHERE user_id = ? AND poll = ?').get(u.id, p.id);
      const body = { id: p.id, q: p.q, o: p.o, myVote: mine ? mine.option : null };
      if (mine) {
        const counts = p.o.map(() => 0);
        db.prepare('SELECT option, COUNT(*) AS n FROM votes WHERE poll = ? GROUP BY option').all(p.id).forEach((r) => { counts[r.option] = r.n; });
        body.counts = counts;
      }
      return body;
    });
    send(res, 200, { polls: out });
  },

  'POST /api/polls/vote': async (req, res, b, ip, u) => {
    const p = POLLS.find((x) => x.id === b.poll), o = Number(b.option);
    if (!p || !Number.isInteger(o) || o < 0 || o >= p.o.length) return send(res, 400, { error: 'طلب غير صالح.' });
    const pts = tx(() => {
      const r = db.prepare('INSERT OR IGNORE INTO votes(user_id, poll, option) VALUES(?,?,?)').run(u.id, p.id, o);
      if (r.changes === 0) return null;
      let total = LIMITS.pollVote;
      award(u.id, LIMITS.pollVote, 'poll_vote');
      if (markDone(u.id, 'poll')) { award(u.id, LIMITS.pollTask, 'poll_task'); total += LIMITS.pollTask; }
      return total;
    });
    if (pts === null) return send(res, 409, { error: 'صوّتّ في هذا الاستطلاع بالفعل.' });
    send(res, 200, { awarded: pts, user: publicUser(db.prepare('SELECT * FROM users WHERE id = ?').get(u.id)) });
  },

  'GET /api/leaderboard': async (req, res, b, ip, u) => {
    const top = db.prepare('SELECT username, points FROM users ORDER BY points DESC, id ASC LIMIT 20').all();
    const rank = db.prepare('SELECT COUNT(*) + 1 AS r FROM users WHERE points > ?').get(u.points).r;
    const total = db.prepare('SELECT COUNT(*) AS n FROM users').get().n;
    send(res, 200, { top, me: { username: u.username, points: u.points, rank }, total });
  }
};
const PUBLIC = new Set(['POST /api/register', 'POST /api/login']);

/* ---------- the web app: index.html sits next to this file ---------- */
const INDEX = path.join(__dirname, 'index.html');
function serveStatic(req, res) {
  const p = new URL(req.url, 'http://x').pathname;
  if (p !== '/' && p !== '/index.html') { res.writeHead(404); return res.end('Not found'); }
  fs.readFile(INDEX, (err, data) => {
    if (err) { res.writeHead(500); return res.end('index.html missing'); }
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'X-Content-Type-Options': 'nosniff' });
    res.end(data);
  });
}

const server = http.createServer(async (req, res) => {
  const pathname = new URL(req.url, 'http://x').pathname;
  if (!pathname.startsWith('/api/')) return serveStatic(req, res);
  const key = req.method + ' ' + pathname;
  const handler = routes[key];
  if (!handler) return send(res, 404, { error: 'غير موجود.' });
  try {
    // Behind a reverse proxy (Render, Fly, Nginx...) set TRUST_PROXY=1 so the rate limit sees each visitor's own address.
    const fwd = process.env.TRUST_PROXY === '1' ? String(req.headers['x-forwarded-for'] || '').split(',')[0].trim() : '';
    const ip = fwd || req.socket.remoteAddress || '';
    let user = null;
    if (!PUBLIC.has(key)) {
      user = authUser(req);
      if (!user) return send(res, 401, { error: 'سجّل الدخول أولًا.' });
    }
    const body = req.method === 'POST' ? await readBody(req) : {};
    await handler(req, res, body, ip, user);
  } catch (e) {
    if (e.message === 'json' || e.message === 'big') return send(res, 400, { error: 'طلب غير صالح.' });
    console.error(e);
    send(res, 500, { error: 'خطأ في الخادم.' });
  }
});

server.listen(PORT, () => console.log('Syria Plus server on http://localhost:' + PORT));
