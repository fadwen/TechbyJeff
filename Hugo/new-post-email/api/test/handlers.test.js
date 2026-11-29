// node --test, from api/. Runs the signup handlers against an in-memory SES, so nothing
// here reaches AWS.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { makeHandlers, isOptedIn, describe, fitAttributes } from '../src/lib/handlers.js';
import { seal, open } from '../src/lib/tokens.js';
import { makeThrottle } from '../src/lib/throttle.js';
import { makeVerifier } from '../src/lib/turnstile.js';

const SECRET = 'test-secret';
const T0 = Date.UTC(2026, 10, 28, 12, 0, 0);

const fakeSes = () => {
  const contacts = new Map();
  const sent = [];
  // Mirror SES: AttributesData over 1,000 characters is refused.
  const checkSize = (attributes) => {
    if (JSON.stringify(attributes).length > 1000) {
      throw Object.assign(new Error('Attributes must be valid JSON and it can contain up to 1000 characters.'), { name: 'BadRequestException' });
    }
  };
  return {
    contacts, sent,
    getContact: async (email) => contacts.get(email) ?? null,
    savePending: async (email, attributes, exists) => {
      const prior = contacts.get(email);
      assert.equal(exists, Boolean(prior), 'savePending told the wrong create/update');
      checkSize(attributes);
      // Mirror SES: an update without TopicPreferences keeps them.
      contacts.set(email, { ...(prior ?? {}), EmailAddress: email, AttributesData: JSON.stringify(attributes) });
    },
    optIn: async (email, attributes) => {
      checkSize(attributes);
      contacts.set(email, {
        ...contacts.get(email), UnsubscribeAll: false,
        TopicPreferences: [{ TopicName: 'new-posts', SubscriptionStatus: 'OPT_IN' }],
        AttributesData: JSON.stringify(attributes),
      });
    },
    sendConfirmation: async (email, message) => { sent.push({ email, ...message }); },
  };
};

const setup = ({ now = T0, cap = 20, verifyHuman = null } = {}) => {
  const ses = fakeSes();
  const clock = { now };
  const h = makeHandlers({
    ses,
    seal: (c) => seal(c, SECRET),
    open: (t) => open(t, SECRET),
    takeSlot: makeThrottle(cap, () => clock.now),
    verifyHuman,
    now: () => clock.now,
    site: 'https://www.example.com',
  });
  return { ses, clock, ...h };
};

const ctx = { warn() {}, error() {} };
const form = (fields) => ({ formData: async () => { const f = new FormData(); for (const [k, v] of Object.entries(fields)) f.set(k, String(v)); return f; } });
const signup = (email, extra = {}, elapsed = 10_000) => form({ email, elapsed, ...extra });
const tokenFrom = (sent) => new URL(sent.text.match(/https:\S+/)[0]).hash.replace('#t=', '');

test('a new address gets a pending contact and one confirmation email', async () => {
  const { ses, subscribe } = setup();
  const res = await subscribe(signup('Reader@Example.test '), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  const c = ses.contacts.get('reader@example.test');
  assert.ok(c, 'contact created, address normalized');
  assert.equal(isOptedIn(c), false, 'pending, not opted in');
  assert.equal(JSON.parse(c.AttributesData).source, 'form');
  assert.equal(ses.sent.length, 1);
  assert.match(ses.sent[0].text, /^https:\/\/www\.example\.com\/subscribe\/confirm\/#t=/m, 'token rides after #');
});

test('confirming opts the contact in and records consent', async () => {
  const { ses, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  const res = await confirm(form({ t: tokenFrom(ses.sent[0]) }), ctx);
  assert.equal(res.headers.Location, '/subscribe/confirmed/');
  const c = ses.contacts.get('reader@example.test');
  assert.equal(isOptedIn(c), true);
  const a = JSON.parse(c.AttributesData);
  assert.ok(a.confirmedAt && a.confirmSentAt && a.source === 'form', 'attributes kept and consent recorded');
});

test('a second signup within a day sends nothing', async () => {
  const { ses, clock, subscribe } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  clock.now += 3_600_000;
  const res = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1);
  clock.now += 86_400_000;
  await subscribe(signup('reader@example.test'), ctx);
  assert.equal(ses.sent.length, 2, 'a day later it may resend');
});

test('an address already subscribed gets the same answer and no email', async () => {
  const { ses, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  await confirm(form({ t: tokenFrom(ses.sent[0]) }), ctx);
  const res = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1);
});

test('the honeypot, a missing elapsed time and a too-fast form send nothing', async () => {
  const { ses, subscribe } = setup();
  for (const req of [
    signup('a@example.test', { website: 'http://spam.example' }),
    form({ email: 'b@example.test' }),
    signup('c@example.test', {}, 1000),
    signup('d@example.test', {}, 'not-a-number'),
    signup('e@example.test', {}, -5000),
    form({ email: 'f@example.test', ts: T0 - 60_000 }), // the old timestamp field no longer counts
  ]) {
    const res = await subscribe(req, ctx);
    assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  }
  assert.equal(ses.sent.length, 0);
  assert.equal(ses.contacts.size, 0);
});

test('an invalid address goes back to the form', async () => {
  const { ses, subscribe } = setup();
  for (const bad of ['', 'no-at-sign', 'two@@example.test', `${'x'.repeat(250)}@example.test`]) {
    const res = await subscribe(signup(bad), ctx);
    assert.equal(res.headers.Location, '/subscribe/?invalid=1', bad);
  }
  assert.equal(ses.sent.length, 0);
});

test('an expired, edited or foreign token does not confirm', async () => {
  const { ses, clock, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  const token = tokenFrom(ses.sent[0]);
  const edited = token.slice(0, -2) + (token.endsWith('A') ? 'BB' : 'AA');
  const foreign = seal({ e: 'reader@example.test', i: T0 }, 'another-secret');
  for (const t of [edited, foreign, '', 'not-a-token']) {
    assert.equal((await confirm(form({ t }), ctx)).headers.Location, '/subscribe/expired/');
  }
  clock.now += 49 * 3_600_000;
  assert.equal((await confirm(form({ t: token }), ctx)).headers.Location, '/subscribe/expired/');
  assert.equal(isOptedIn(ses.contacts.get('reader@example.test')), false);
});

test('someone who unsubscribed can sign up and confirm again', async () => {
  const { ses, clock, subscribe, confirm } = setup();
  ses.contacts.set('reader@example.test', {
    EmailAddress: 'reader@example.test', UnsubscribeAll: true,
    TopicPreferences: [{ TopicName: 'new-posts', SubscriptionStatus: 'OPT_OUT' }],
    AttributesData: JSON.stringify({ source: 'ghost', posts: { 'old-post': 'sent' } }),
  });
  await subscribe(signup('reader@example.test'), ctx);
  assert.equal(isOptedIn(ses.contacts.get('reader@example.test')), false, 'still out until confirmed');
  clock.now += 60_000;
  await confirm(form({ t: tokenFrom(ses.sent[0]) }), ctx);
  const c = ses.contacts.get('reader@example.test');
  assert.equal(isOptedIn(c), true);
  const a = JSON.parse(c.AttributesData);
  assert.equal(a.source, 'ghost', 'original source kept');
  assert.deepEqual(a.posts, { 'old-post': 'sent' }, 'send history kept, so nothing is resent');
});

test('the hourly cap stops confirmation emails', async () => {
  const { ses, subscribe } = setup({ cap: 2 });
  for (const n of [1, 2, 3]) await subscribe(signup(`r${n}@example.test`), ctx);
  assert.equal(ses.sent.length, 2);
});

test('a confirmation that fails to send does not use up the daily limit', async () => {
  const { ses, clock, subscribe } = setup();
  const realSend = ses.sendConfirmation;
  ses.sendConfirmation = async () => { throw Object.assign(new Error('Throttling'), { name: 'TooManyRequestsException' }); };
  const first = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(first.headers.Location, '/subscribe/?error=1');
  ses.sendConfirmation = realSend;
  clock.now += 60_000;
  const retry = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(retry.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1, 'the retry sends the confirmation');
});

test('a used confirm link cannot sign someone back up after they unsubscribe', async () => {
  const { ses, clock, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  const token = tokenFrom(ses.sent[0]);
  await confirm(form({ t: token }), ctx);
  // Unsubscribe through the SES page: topic out, and "unsubscribe from all" ticked.
  const c = ses.contacts.get('reader@example.test');
  ses.contacts.set('reader@example.test', { ...c, UnsubscribeAll: true, TopicPreferences: [{ TopicName: 'new-posts', SubscriptionStatus: 'OPT_OUT' }] });
  clock.now += 3_600_000; // still inside the link's 48 hours
  const again = await confirm(form({ t: token }), ctx);
  assert.equal(again.headers.Location, '/subscribe/expired/');
  assert.equal(isOptedIn(ses.contacts.get('reader@example.test')), false, 'stays unsubscribed');
  assert.equal(ses.contacts.get('reader@example.test').UnsubscribeAll, true);
});

test('pressing the confirm button twice still lands on the confirmed page', async () => {
  const { ses, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  const token = tokenFrom(ses.sent[0]);
  await confirm(form({ t: token }), ctx);
  const again = await confirm(form({ t: token }), ctx);
  assert.equal(again.headers.Location, '/subscribe/confirmed/');
  assert.equal(isOptedIn(ses.contacts.get('reader@example.test')), true);
});

test('a newer signup retires the older confirm link', async () => {
  const { ses, clock, subscribe, confirm } = setup();
  await subscribe(signup('reader@example.test'), ctx);
  const older = tokenFrom(ses.sent[0]);
  clock.now += 25 * 3_600_000; // past the one-a-day limit, inside the older link's 48 hours
  await subscribe(signup('reader@example.test'), ctx);
  assert.equal(ses.sent.length, 2);
  assert.equal((await confirm(form({ t: older }), ctx)).headers.Location, '/subscribe/expired/');
  assert.equal((await confirm(form({ t: tokenFrom(ses.sent[1]) }), ctx)).headers.Location, '/subscribe/confirmed/');
});

test('the check reads time spent on the page, so a visitor whose clock is off still gets through', async () => {
  // The old check compared the browser's clock at page load with the server's clock.
  // Elapsed time is measured entirely in the browser, so the server clock is irrelevant:
  // move it a day either way and a form that took 10 seconds is still accepted.
  for (const shift of [-86_400_000, 86_400_000]) {
    const { ses, subscribe } = setup({ now: T0 + shift });
    const res = await subscribe(signup('reader@example.test', {}, 10_000), ctx);
    assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
    assert.equal(ses.sent.length, 1, `clock shifted by ${shift} ms`);
  }
});

test('every answer tells caches not to store it', async () => {
  const { ses, subscribe, confirm } = setup();
  const answers = [
    await subscribe(signup('reader@example.test'), ctx),
    await subscribe(signup('not-an-email'), ctx),
    await confirm(form({ t: tokenFrom(ses.sent[0]) }), ctx),
    await confirm(form({ t: 'not-a-token' }), ctx),
  ];
  for (const res of answers) assert.equal(res.headers['Cache-Control'], 'no-store', res.headers.Location);
});

test('an SES failure sends the reader back to the form with an error', async () => {
  const { ses, subscribe } = setup();
  ses.getContact = async () => { throw Object.assign(new Error('Rate exceeded'), { name: 'TooManyRequestsException' }); };
  const res = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(res.headers.Location, '/subscribe/?error=1');
});

test('an SES error that quotes the address back is logged without it', async () => {
  const { ses, subscribe } = setup();
  ses.sendConfirmation = async (email) => {
    throw Object.assign(new Error(`Email address is not verified: ${email.toUpperCase()}`), { name: 'MessageRejected' });
  };
  const logged = [];
  await subscribe(signup('reader+tag@example.test'), { warn() {}, error: (m) => logged.push(m) });
  assert.equal(logged.length, 1);
  assert.doesNotMatch(logged[0], /reader/i);
  assert.match(logged[0], /^subscribe failed: MessageRejected: Email address is not verified: <address>$/);
  assert.equal(describe(new Error('plain'), undefined), 'Error: plain');
});

// ---- Turnstile ----

const fakeSiteverify = (answer) => {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push({ url, method: init.method, body: Object.fromEntries(init.body) });
    if (answer instanceof Error) throw answer;
    return { ok: answer.status === undefined, status: answer.status ?? 200, json: async () => answer };
  };
  return { calls, fetchImpl };
};

test('with no Turnstile secret there is no verifier and signups work as before', async () => {
  assert.equal(makeVerifier(undefined), null);
  assert.equal(makeVerifier(''), null);
  const { ses, subscribe } = setup({ verifyHuman: makeVerifier('') });
  const res = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1);
});

test('a signup with a token Cloudflare accepts goes through, and the token is sent with the secret', async () => {
  const cf = fakeSiteverify({ success: true });
  const { ses, subscribe } = setup({ verifyHuman: makeVerifier('s3cret', cf) });
  const res = await subscribe(signup('reader@example.test', { 'cf-turnstile-response': 'tok-1' }), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1);
  assert.deepEqual(cf.calls, [{
    url: 'https://challenges.cloudflare.com/turnstile/v0/siteverify', method: 'POST',
    body: { secret: 's3cret', response: 'tok-1' },
  }]);
});

test('a missing or refused token sends nothing, touches no contact and says so', async () => {
  const cf = fakeSiteverify({ success: false, 'error-codes': ['timeout-or-duplicate'] });
  const { ses, subscribe } = setup({ verifyHuman: makeVerifier('s3cret', cf) });

  const none = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(none.headers.Location, '/subscribe/?verify=1');
  assert.equal(cf.calls.length, 0, 'no token, so Cloudflare is not asked');

  const refused = await subscribe(signup('reader@example.test', { 'cf-turnstile-response': 'spent' }), ctx);
  assert.equal(refused.headers.Location, '/subscribe/?verify=1');
  assert.equal(refused.headers['Cache-Control'], 'no-store');
  assert.equal(cf.calls.length, 1);

  assert.equal(ses.sent.length, 0);
  assert.equal(ses.contacts.size, 0);
});

test('when Cloudflare cannot be asked, the signup fails closed with the error page', async () => {
  for (const answer of [new Error('fetch failed'), { status: 503 }]) {
    const cf = fakeSiteverify(answer);
    const { ses, subscribe } = setup({ verifyHuman: makeVerifier('s3cret', cf) });
    const logged = [];
    const res = await subscribe(signup('reader@example.test', { 'cf-turnstile-response': 'tok' }), { warn() {}, error: (m) => logged.push(m) });
    assert.equal(res.headers.Location, '/subscribe/?error=1');
    assert.equal(ses.sent.length, 0);
    assert.equal(ses.contacts.size, 0);
    assert.equal(logged.length, 1);
    assert.doesNotMatch(logged[0], /s3cret|reader/);
  }
});

test('the honeypot still answers as normal without asking Cloudflare', async () => {
  const cf = fakeSiteverify({ success: true });
  const { ses, subscribe } = setup({ verifyHuman: makeVerifier('s3cret', cf) });
  const res = await subscribe(signup('reader@example.test', { website: 'x', 'cf-turnstile-response': 'tok' }), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(cf.calls.length, 0);
  assert.equal(ses.sent.length, 0);
});

// ---- SES's 1,000-character limit on a contact's attributes ----

const fullPosts = (n) => Object.fromEntries(
  Array.from({ length: n }, (_, i) => [`a-post-with-a-reasonably-long-slug-number-${String(i).padStart(2, '0')}`, 'sent']));

test('attributes that fit are written as they are', () => {
  const a = { source: 'form', posts: { 'one-post': 'sent' }, lastError: 'x' };
  assert.deepEqual(fitAttributes(a), a);
});

test('attributes over the limit give up the error note, then the oldest posts, never the signup fields', () => {
  const a = { source: 'import', confirmedAt: '2026-11-01T00:00:00.000Z', posts: fullPosts(20), lastError: 'e'.repeat(300), confirmNonce: 'n'.repeat(36) };
  assert.ok(JSON.stringify(a).length > 1000);
  const f = fitAttributes(a);
  assert.ok(JSON.stringify(f).length <= 1000);
  assert.equal(f.lastError, undefined);
  assert.equal(f.source, 'import');
  assert.equal(f.confirmedAt, a.confirmedAt);
  assert.equal(f.confirmNonce, a.confirmNonce);
  const kept = Object.keys(f.posts);
  assert.ok(kept.length > 5 && kept.length < 20);
  assert.deepEqual(kept, Object.keys(a.posts).slice(-kept.length), 'the newest posts are the ones kept');
  assert.equal(Object.keys(a.posts).length, 20, 'the input is not changed');
});

test('someone whose contact is full of post records can still sign up again and confirm', async () => {
  const { ses, subscribe, confirm } = setup();
  // An imported subscriber with no signup fields, mailed 16 posts (about 990 characters), who then unsubscribed.
  const attrs = { posts: fullPosts(16), postsUpdatedAt: '2026-11-20T00:00:00Z' };
  const before = JSON.stringify(attrs).length;
  assert.ok(before > 900 && before <= 1000, `seed is ${before} characters`);
  ses.contacts.set('reader@example.test', {
    EmailAddress: 'reader@example.test', UnsubscribeAll: true,
    TopicPreferences: [{ TopicName: 'new-posts', SubscriptionStatus: 'OPT_OUT' }],
    AttributesData: JSON.stringify(attrs),
  });
  const res = await subscribe(signup('reader@example.test'), ctx);
  assert.equal(res.headers.Location, '/subscribe/check-your-inbox/');
  assert.equal(ses.sent.length, 1);
  const pending = JSON.parse(ses.contacts.get('reader@example.test').AttributesData);
  assert.ok(pending.confirmNonce && pending.confirmSentAt, 'both signup writes went through');

  const done = await confirm(form({ t: tokenFrom(ses.sent[0]) }), ctx);
  assert.equal(done.headers.Location, '/subscribe/confirmed/');
  const c = ses.contacts.get('reader@example.test');
  assert.equal(isOptedIn(c), true);
  const a = JSON.parse(c.AttributesData);
  assert.ok(a.confirmedAt && !a.confirmNonce);
  assert.ok(Object.keys(a.posts).includes('a-post-with-a-reasonably-long-slug-number-15'), 'the newest post record survives');
});
