import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  similarity,
  recallSimilarPlans,
  formatRecall,
  recallQuery,
  type PastBlock,
} from './recall.ts';

const NY = 'America/New_York';

/** A past block at a local wall-clock time in NY (EDT in June/August: UTC-4). */
function block(
  title: string,
  isoLocal: string,
  durMin: number,
  extra: Partial<PastBlock> = {},
): PastBlock {
  const start = new Date(`${isoLocal}:00-04:00`);
  return {
    title,
    start_at: start.toISOString(),
    end_at: new Date(start.getTime() + durMin * 60_000).toISOString(),
    ...extra,
  };
}

test('similarity: a short title inside a longer sentence matches, in both scripts', () => {
  assert.ok(similarity('明天投简历', '投简历') >= 0.9);
  assert.ok(similarity('tomorrow I need to hit the gym', 'gym') >= 0.9);
  assert.equal(similarity('投简历', '投简历'), 1);
  // Punctuation and case are noise, not signal.
  assert.equal(similarity('看牙医！', '看牙医'), 1);
  assert.equal(similarity('Gym', 'gym'), 1);
});

test('similarity: unrelated tasks stay below the retrieval threshold', () => {
  assert.ok(similarity('明天投简历', '看牙医') < 0.55);
  assert.ok(similarity('buy groceries', 'dentist appointment') < 0.55);
  // A one- or two-letter latin fragment must not match by containment ("go" ⊂ "groceries").
  assert.ok(similarity('go', 'groceries') < 0.55);
});

test('recallSimilarPlans: collapses repeats of the same task into its typical shape', () => {
  const blocks = [
    block('投简历', '2026-06-04T14:00', 45, { status: 'done' }),
    block('投简历', '2026-06-11T14:30', 60, { status: 'done' }),
    block('投简历', '2026-06-18T14:00', 45, { status: 'planned', moved_count: 1 }),
    block('看牙医', '2026-06-10T09:00', 60),
  ];
  const [top, ...rest] = recallSimilarPlans('明天投简历', blocks, NY);
  assert.equal(rest.length, 0, 'the dentist must not be recalled for a job-application message');
  assert.equal(top.title, '投简历');
  assert.equal(top.count, 3);
  assert.equal(top.startMin, 14 * 60);      // median of 14:00, 14:30, 14:00
  assert.equal(top.durationMin, 45);
  assert.equal(top.weekday, 4);             // all three are Thursdays
  assert.equal(top.done, 2);
  assert.equal(top.moved, 1);
});

test('recallSimilarPlans: a weekday is only named when the task really clusters on one', () => {
  const spread = [
    block('买菜', '2026-06-01T10:00', 45),   // Mon
    block('买菜', '2026-06-03T11:00', 45),   // Wed
    block('买菜', '2026-06-06T10:00', 45),   // Sat
  ];
  assert.equal(recallSimilarPlans('周末买菜', spread, NY)[0].weekday, null);
});

test('recallSimilarPlans: honours k and returns nothing when history is unrelated', () => {
  const blocks = [
    block('gym', '2026-06-01T07:00', 60),
    block('gym', '2026-06-03T07:00', 60),
  ];
  assert.deepEqual(recallSimilarPlans('dentist on Friday', blocks, NY), []);
  assert.deepEqual(recallSimilarPlans('anything', [], NY), []);
  assert.deepEqual(recallSimilarPlans('', blocks, NY), []);
  assert.equal(recallSimilarPlans('gym tomorrow', blocks, NY, 1).length, 1);
});

test('recallSimilarPlans: the most recent spelling of a renamed task wins', () => {
  const blocks = [
    block('gym', '2026-06-01T07:00', 60),
    block('Gym session', '2026-06-08T07:00', 60),
  ];
  // Both normalize apart, but each matches the query; the stronger match leads.
  const top = recallSimilarPlans('gym tomorrow morning', blocks, NY)[0];
  assert.equal(top.title, 'gym');
});

test('formatRecall: aggregates only — no ids, no absolute past dates', () => {
  const line = formatRecall(recallSimilarPlans('明天投简历', [
    block('投简历', '2026-06-04T14:00', 45, { status: 'done' }),
    block('投简历', '2026-06-11T14:00', 45, { status: 'planned', moved_count: 2 }),
  ], NY));
  assert.equal(line, '"投简历": 2×, usually Thu, ~14:00, ~45min, 1/2 done, rescheduled 1×');
  assert.ok(!/\d{4}-\d{2}-\d{2}/.test(line), 'must not leak a past date the model could reuse');
  assert.equal(formatRecall([]), 'none');
});

test('recallQuery: takes the last real user turn, without the recency stamp', () => {
  assert.equal(recallQuery([
    { role: 'user', content: '明天投简历' },
    { role: 'assistant', content: 'ok' },
    { role: 'user', content: '[Now: Sunday, June 21, 2026, 10:00 PM America/New_York]\n后天看牙医' },
  ]), '后天看牙医');
  // An integrity nudge is the server talking to itself — skip past it to the real message.
  assert.equal(recallQuery([
    { role: 'user', content: 'gym tomorrow' },
    { role: 'user', content: '[Integrity check] you claimed…' },
  ]), 'gym tomorrow');
  assert.equal(recallQuery([{ role: 'assistant', content: 'hi' }]), '');
});
