// The subscribe and confirm handlers, built from their dependencies so tests can run
// them against a fake SES. src/functions/*.js wires in the real ones.
import { randomUUID } from 'node:crypto';
import { TOPIC } from './ses.js';

const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const DAY_MS = 86_400_000;
const CONFIRM_TTL_MS = 48 * 3_600_000;

// SWA applies none of staticwebapp.config.json's headers to API responses, so the
// Functions say no-store themselves.
const redirect = (path) => ({ status: 303, headers: { Location: path, 'Cache-Control': 'no-store' } });
const MIN_ELAPSED_MS = 3000;

const parseAttributes = (contact) => {
  try { return JSON.parse(contact?.AttributesData || '{}') ?? {}; } catch { return {}; }
};

// SES refuses AttributesData over 1,000 characters (measured on the live list,
// 29 November 2026), and a refused write here is a reader who can never sign up or
// confirm. The Functions' own fields are small; what fills a contact is the send
// script's record of recent posts, which it keeps to a budget that leaves room for
// them. This is the backstop for a contact that is over anyway: give up the send
// script's error note, then its oldest posts, and never the signup fields.
export const ATTRIBUTE_LIMIT = 1000;
export const fitAttributes = (attributes) => {
  const fitted = { ...attributes };
  const tooLong = () => JSON.stringify(fitted).length > ATTRIBUTE_LIMIT;
  if (tooLong()) delete fitted.lastError;
  if (tooLong() && fitted.posts && typeof fitted.posts === 'object' && !Array.isArray(fitted.posts)) {
    const posts = { ...fitted.posts };
    fitted.posts = posts;
    for (const slug of Object.keys(posts)) {
      if (!tooLong()) break;
      delete posts[slug];
    }
  }
  return fitted;
};

// One line for the log. SES sometimes quotes the address back in its error text, and a
// reader's address does not belong in the logs, so it is cut out.
export const describe = (err, email) => {
  const text = `${err?.name ?? 'Error'}: ${err?.message ?? err}`;
  if (!email) return text;
  return text.replace(new RegExp(email.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gi'), '<address>');
};

export const isOptedIn = (contact) =>
  Boolean(contact) && !contact.UnsubscribeAll &&
  (contact.TopicPreferences ?? []).some((t) => t.TopicName === TOPIC && t.SubscriptionStatus === 'OPT_IN');

export const confirmationEmail = (link) => ({
  subject: 'Confirm your Example Blog subscription',
  text: [
    'Someone, hopefully you, asked for an email whenever a new post goes up on',
    'Example Blog. To confirm, open this link and press the button:',
    '',
    link,
    '',
    "The link works for 48 hours. If this wasn't you, ignore this email and",
    'nothing more will be sent.',
  ].join('\n'),
});

export const makeHandlers = ({ ses, seal, open, takeSlot, verifyHuman = null, now = () => Date.now(), site }) => {
  // Every outcome of a signup gets the same answer, so the form never reveals whether
  // an address is already on the list.
  const done = () => redirect('/subscribe/check-your-inbox/');

  const subscribe = async (request, context) => {
    let form;
    try { form = await request.formData(); } catch { return redirect('/subscribe/?invalid=1'); }

    const email = String(form.get('email') ?? '').trim().toLowerCase();
    const elapsed = Number(form.get('elapsed'));

    // The honeypot is a field people never see. 'elapsed' is how long the page was open
    // before the form was sent, measured in the browser with performance.now(), so the
    // visitor's clock and the server's never get compared: a fast or slow device clock
    // cannot make a real signup look like a bot. A filled honeypot, no script, or a form
    // sent within three seconds is a bot, and gets the normal answer with no email.
    if (form.get('website') || !Number.isFinite(elapsed) || elapsed < MIN_ELAPSED_MS) return done();
    if (email.length > 254 || !EMAIL.test(email)) return redirect('/subscribe/?invalid=1');

    // The two checks above are values the sender supplies. This one is not: see
    // turnstile.js. It runs before anything touches SES, and unlike the checks above
    // it says so when it fails, because a real reader can fail it (a widget that had
    // not finished, a token older than five minutes) and needs to know to try again.
    if (verifyHuman) {
      let human;
      try { human = await verifyHuman(String(form.get('cf-turnstile-response') ?? '')); } catch (err) {
        context.error(`the Turnstile check could not be made: ${describe(err, email)}`);
        return redirect('/subscribe/?error=1');
      }
      if (!human) return redirect('/subscribe/?verify=1');
    }

    try {
      const contact = await ses.getContact(email);
      if (isOptedIn(contact)) return done();

      const attributes = parseAttributes(contact);
      const lastSent = Date.parse(attributes.confirmSentAt ?? '');
      if (Number.isFinite(lastSent) && now() - lastSent < DAY_MS) return done(); // one a day per address
      if (!takeSlot()) { context.warn('Confirmation cap reached for this hour; not sending.'); return done(); }

      // Each signup gets a one-time code, stored on the contact and sealed into the link.
      // Confirming spends it, and a newer signup replaces it, so a link works once and
      // only while it is the newest. The contact is saved before the email goes out,
      // because confirm needs it to exist.
      const nonce = randomUUID();
      // Fitted with the new confirmSentAt in place, so the write after the send needs
      // no more room than this one. Until the send works the contact keeps its old
      // confirmSentAt, if it has one: the one-a-day limit must not start on a failure.
      const sentAt = new Date(now()).toISOString();
      const recorded = fitAttributes(
        { ...attributes, source: attributes.source ?? 'form', confirmNonce: nonce, confirmSentAt: sentAt });
      const { confirmSentAt: _unsent, ...unsent } = recorded;
      const pending = attributes.confirmSentAt === undefined
        ? unsent : { ...unsent, confirmSentAt: attributes.confirmSentAt };
      await ses.savePending(email, pending, Boolean(contact));

      // The token goes after '#', which browsers never send to a server or to the
      // analytics on the page, so it stays out of every log.
      const link = `${site}/subscribe/confirm/#t=${seal({ e: email, i: now(), n: nonce })}`;
      await ses.sendConfirmation(email, confirmationEmail(link));

      // Only now does the one-a-day limit start: a send that failed must not block a retry.
      // If this write fails, the email has still gone out; the worst case is a second
      // confirmation on a retry today, so it is logged rather than shown as an error.
      try {
        await ses.savePending(email, recorded, true);
      } catch (err) {
        context.warn(`confirmation sent but its time was not recorded: ${describe(err, email)}`);
      }
      return done();
    } catch (err) {
      context.error(`subscribe failed: ${describe(err, email)}`);
      return redirect('/subscribe/?error=1');
    }
  };

  const confirm = async (request, context) => {
    let token = '';
    try { token = String((await request.formData()).get('t') ?? ''); } catch { /* treated as no token */ }

    const claim = open(token);
    const issued = Number(claim?.i);
    if (!claim || typeof claim.e !== 'string' || typeof claim.n !== 'string' ||
        !Number.isFinite(issued) || now() - issued > CONFIRM_TTL_MS) {
      return redirect('/subscribe/expired/');
    }

    try {
      const contact = await ses.getContact(claim.e);
      if (!contact) return redirect('/subscribe/expired/');
      const attributes = parseAttributes(contact);

      if (attributes.confirmNonce !== claim.n) {
        // This link was already used, or a newer signup replaced it. A second press of a
        // link that just worked lands on the confirmed page; otherwise the link is dead.
        // Either way nothing changes, so a used link can never undo an unsubscribe.
        return redirect(isOptedIn(contact) ? '/subscribe/confirmed/' : '/subscribe/expired/');
      }

      const { confirmNonce, ...rest } = attributes; // spend the code
      await ses.optIn(claim.e, fitAttributes({ ...rest, confirmedAt: new Date(now()).toISOString() }));
      return redirect('/subscribe/confirmed/');
    } catch (err) {
      context.error(`confirm failed: ${describe(err, claim.e)}`);
      return redirect('/subscribe/confirm/?error=1');
    }
  };

  return { subscribe, confirm };
};
