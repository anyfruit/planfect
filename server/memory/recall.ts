// Task-level recall: what this user actually did the last few times they planned something like
// the thing they just asked for.
//
// The planner already receives category-level habits (`summarizeHabits`: "fitness: usually ~18:30")
// and the full preference list. Neither answers the question that actually decides a slot — "when
// does THIS user do THIS task?" — so the model falls back on asking ("投简历几点方便？上午还是下
// 午？"), a round trip the user's own history could have answered.
//
// Retrieval is deliberately local. The past blocks are ALREADY fetched for habit mining, so ranking
// them against the current message costs no extra query, no embedding call, and no latency — which
// matters when a turn already runs 8s at the median. Matching is character-bigram Dice plus a
// containment rule, covering the two shapes that actually occur: a short title sitting inside a
// longer sentence ("明天投简历" ⊇ "投简历") and an English title with filler around it ("gym").
//
// What comes out is AGGREGATE only — a typical weekday, time, duration, and how often it stuck.
// Never ids, never absolute past dates: the planner has been poisoned before by stale dates and ids
// leaking in from old context, and a recalled plan must never be mistakable for a current one.

/** A past task block, as stored. Only the fields recall needs. */
export interface PastBlock {
  title: string;
  category?: string | null;
  start_at: string;
  end_at: string;
  status?: string | null;
  moved_count?: number | null;
}

/** One group of past plans that match the query, collapsed to its typical shape. */
export interface RecalledPlan {
  title: string;         // the most recent spelling of the title
  count: number;         // how many past occurrences matched
  startMin: number;      // median local start, minutes past midnight
  durationMin: number;   // median duration
  weekday: number | null;// dominant local weekday (0=Sun), or null when it's spread across the week
  done: number;          // how many were marked done
  moved: number;         // how many were rescheduled at least once after being planned
  score: number;         // match strength against the query, 0–1
}

const CJK = /[㐀-鿿豈-﫿぀-ヿ]/;
/** Whitespace and punctuation (ASCII + CJK) carry no signal for matching. */
const NOISE = /[\s\p{P}\p{S}]+/gu;
/** The recency stamp `/plan` prepends to the latest user turn — not part of what they asked for. */
const NOW_TAG = /^\[Now:[^\]]*\]\s*/;

function normalize(s: string): string {
  return s.toLowerCase().replace(NOW_TAG, '').replace(NOISE, '');
}

function bigrams(s: string): Set<string> {
  const out = new Set<string>();
  for (let i = 0; i + 1 < s.length; i++) out.add(s.slice(i, i + 2));
  return out;
}

/**
 * How much a past title looks like what the user just said, 0–1.
 *
 * Containment dominates on purpose: titles are short ("投简历", "看牙医", "gym") and the query is a
 * whole sentence, so Dice alone scores a perfect match low ("gym" vs "go to the gym" ⇒ 0.36).
 */
export function similarity(query: string, title: string): number {
  const q = normalize(query), t = normalize(title);
  if (!q || !t) return 0;
  if (q === t) return 1;
  const [short, long] = q.length <= t.length ? [q, t] : [t, q];
  // A latin fragment needs to be a real word-ish length before containment means anything; two
  // CJK characters already are a word ("买菜", "开会").
  const minLen = CJK.test(short) ? 2 : 3;
  if (short.length >= minLen && long.includes(short)) return 0.9;
  const a = bigrams(q), b = bigrams(t);
  if (!a.size || !b.size) return 0;
  let shared = 0;
  for (const g of a) if (b.has(g)) shared++;
  return (2 * shared) / (a.size + b.size);
}

/** Local weekday (0=Sun) and minutes-past-midnight of an instant, in `tz`. */
function localInfo(ms: number, tz: string): { weekday: number; minutes: number } {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone: tz, hourCycle: 'h23', weekday: 'short', hour: '2-digit', minute: '2-digit',
  }).formatToParts(new Date(ms));
  const m: Record<string, string> = {};
  for (const p of parts) if (p.type !== 'literal') m[p.type] = p.value;
  const weekday = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'].indexOf(m.weekday);
  return { weekday, minutes: Number(m.hour) * 60 + Number(m.minute) };
}

function median(xs: number[]): number {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

/**
 * Rank the user's past task blocks against what they just said and collapse each matching title
 * into its typical shape. Returns at most `k` groups, strongest match first.
 */
export function recallSimilarPlans(
  query: string,
  blocks: PastBlock[],
  tz: string,
  k = 3,
  minScore = 0.55,
): RecalledPlan[] {
  if (!query.trim() || !blocks.length) return [];
  // Group by normalized title so the same task across weeks becomes one pattern, not N hits.
  const groups = new Map<string, { blocks: PastBlock[]; score: number }>();
  for (const b of blocks) {
    const title = String(b.title ?? '');
    if (!title.trim()) continue;
    const key = normalize(title);
    if (!key) continue;
    let g = groups.get(key);
    if (!g) {
      const score = similarity(query, title);
      if (score < minScore) { groups.set(key, { blocks: [], score: 0 }); continue; }
      g = { blocks: [], score };
      groups.set(key, g);
    }
    if (g.score) g.blocks.push(b);
  }

  const out: RecalledPlan[] = [];
  for (const g of groups.values()) {
    if (!g.blocks.length) continue;
    const mins: number[] = [], durs: number[] = [], days: number[] = [];
    let done = 0, moved = 0;
    for (const b of g.blocks) {
      const start = Date.parse(b.start_at), end = Date.parse(b.end_at);
      if (!Number.isFinite(start) || !Number.isFinite(end)) continue;
      const info = localInfo(start, tz);
      mins.push(info.minutes);
      days.push(info.weekday);
      durs.push(Math.round((end - start) / 60_000));
      if (b.status === 'done') done++;
      if ((b.moved_count ?? 0) > 0) moved++;
    }
    if (!mins.length) continue;
    // A weekday is only worth naming when the task really clusters on one — otherwise it reads as
    // a rule the user never set.
    const byDay = new Map<number, number>();
    for (const d of days) byDay.set(d, (byDay.get(d) ?? 0) + 1);
    let weekday: number | null = null;
    for (const [d, n] of byDay) if (n >= 2 && n / days.length >= 0.6) weekday = d;
    // The latest spelling wins — the user may have renamed it since.
    const latest = [...g.blocks].sort((a, b) => Date.parse(b.start_at) - Date.parse(a.start_at))[0];
    out.push({
      title: String(latest.title), count: mins.length, startMin: median(mins),
      durationMin: median(durs), weekday, done, moved, score: g.score,
    });
  }
  // Strongest match first; break ties by how much evidence there is.
  out.sort((a, b) => b.score - a.score || b.count - a.count);
  return out.slice(0, k);
}

const DAY_NAMES = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

function hhmm(min: number): string {
  return `${String(Math.floor(min / 60)).padStart(2, '0')}:${String(min % 60).padStart(2, '0')}`;
}

/** One compact line for the system prompt. `none` when nothing matched — the common case. */
export function formatRecall(plans: RecalledPlan[]): string {
  if (!plans.length) return 'none';
  return plans.map((p) => {
    const bits = [`${p.count}×`];
    if (p.weekday != null) bits.push(`usually ${DAY_NAMES[p.weekday]}`);
    bits.push(`~${hhmm(p.startMin)}`, `~${p.durationMin}min`);
    if (p.count > 1) bits.push(`${p.done}/${p.count} done`);
    else if (p.done) bits.push('done');
    if (p.moved) bits.push(`rescheduled ${p.moved}×`);
    return `"${p.title}": ${bits.join(', ')}`;
  }).join('; ');
}

/** The text to match against: the last thing the user actually said, minus the recency stamp. */
export function recallQuery(messages: Array<{ role: string; content?: unknown }>): string {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m.role === 'user' && typeof m.content === 'string') {
      const text = m.content.replace(NOW_TAG, '').trim();
      // An integrity nudge is the server talking to itself, not the user asking for something.
      if (!text || text.startsWith('[Integrity check')) continue;
      return text.slice(0, 200);
    }
  }
  return '';
}
