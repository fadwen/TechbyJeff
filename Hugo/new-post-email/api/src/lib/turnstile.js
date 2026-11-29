// Cloudflare Turnstile, the check that a signup comes from a browser a person is using.
// The honeypot and the time-on-page field are values the sender fills in, so a script
// passes them by filling them in. A Turnstile token is issued by Cloudflare to the
// page and checked here against Cloudflare, which a script cannot do for itself.
//
// Off until the SWA app setting TURNSTILE_SECRET is set: with no secret there is no
// verifier, and the signup handler skips the step. The matching site key is
// params.turnstile.siteKey in hugo.toml. Set the site key and deploy it first; a
// secret with no widget on the page refuses every signup.
const VERIFY_URL = 'https://challenges.cloudflare.com/turnstile/v0/siteverify';

// Returns null when there is no secret, otherwise an async (token) => boolean. It is
// false for a token Cloudflare refuses (missing, expired after five minutes, or used
// before: a token validates once), and throws when Cloudflare cannot be asked at all,
// so the handler can tell "not a person" from "could not check".
export const makeVerifier = (secret, { fetchImpl = fetch, timeoutMs = 5000 } = {}) => {
  if (!secret) return null;
  return async (token) => {
    if (!token || token.length > 2048) return false;
    const res = await fetchImpl(VERIFY_URL, {
      method: 'POST',
      body: new URLSearchParams({ secret, response: token }),
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (!res.ok) throw new Error(`siteverify answered HTTP ${res.status}`);
    const body = await res.json();
    return body?.success === true;
  };
};
