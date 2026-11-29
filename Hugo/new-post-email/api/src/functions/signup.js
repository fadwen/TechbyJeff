// HTTP Functions behind the /subscribe/ pages. SWA serves them at /api/subscribe and
// /api/confirm. Both are POST only: mail security scanners open every link in a message,
// so a GET that confirmed would confirm people who never pressed anything.
import { app } from '@azure/functions';
import * as ses from '../lib/ses.js';
import { seal, open } from '../lib/tokens.js';
import { makeThrottle } from '../lib/throttle.js';
import { makeVerifier } from '../lib/turnstile.js';
import { makeHandlers } from '../lib/handlers.js';

const { subscribe, confirm } = makeHandlers({
  ses,
  seal,
  open,
  takeSlot: makeThrottle(20),
  verifyHuman: makeVerifier(process.env.TURNSTILE_SECRET),
  site: 'https://www.example.com',
});

app.http('subscribe', { methods: ['POST'], authLevel: 'anonymous', handler: subscribe });
app.http('confirm', { methods: ['POST'], authLevel: 'anonymous', handler: confirm });
