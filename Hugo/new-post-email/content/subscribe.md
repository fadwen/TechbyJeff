---
title: 'Get New Posts by Email'
slug: subscribe
date: '2026-11-27T19:30:00-08:00'
draft: false
summary: 'Leave your address and get one email each time a new post goes up: the title, a short summary and a link.'
description: 'Subscribe to Example Blog by email: one message per new post, confirmed before anything is sent, with an unsubscribe link in every email.'
hideMeta: true
ShowToc: false
ShowBreadCrumbs: false
ShowPostNavLinks: false
---

Leave your address and you'll get one email each time a new post goes up: the
title, a short summary and a link to read it.

<p class="tbj-subscribe-note" id="tbj-sub-invalid" hidden>That address doesn&rsquo;t look right. Check it and try again.</p>
<p class="tbj-subscribe-note" id="tbj-sub-error" hidden>Something went wrong on my end, so nothing was sent. Try again in a few minutes.</p>
<p class="tbj-subscribe-note" id="tbj-sub-verify" hidden>The check that you&rsquo;re a person hadn&rsquo;t finished, so nothing was sent. Give it a few seconds and press Subscribe again.</p>
<form class="tbj-subscribe" method="post" action="/api/subscribe">
  <label for="tbj-sub-email">Your email address</label>
  <input id="tbj-sub-email" name="email" type="email" required autocomplete="email" maxlength="254" placeholder="you@example.com">
  <div class="tbj-hp" aria-hidden="true">
    <label for="tbj-sub-website">Leave this empty</label>
    <input id="tbj-sub-website" name="website" type="text" tabindex="-1" autocomplete="off">
  </div>
  <input type="hidden" name="elapsed" id="tbj-sub-elapsed">
  {{< turnstile >}}
  <button type="submit">Subscribe</button>
</form>
<noscript><p class="tbj-subscribe-note">The form needs JavaScript turned on. Without it, the RSS feed below still works.</p></noscript>
<script>
  // How long the page has been open, in ms. performance.now() counts from page load and
  // ignores the device clock, so a clock that is off can't make a signup look like a bot.
  document.querySelector('.tbj-subscribe').addEventListener('submit', function (e) {
    document.getElementById('tbj-sub-elapsed').value = Math.round(performance.now());
    // With the Turnstile widget on the page, the form has nothing to prove it with
    // until the widget has filled in its field. Say so here and keep the address in
    // the box; sending it now would only come back with the same message. Only once
    // Cloudflare's script has loaded, though: if it was blocked or never arrived, no
    // token is coming, so let the form go and the server answer for itself.
    if (this.querySelector('.cf-turnstile') && typeof window.turnstile !== 'undefined') {
      var tbjToken = this.querySelector('[name="cf-turnstile-response"]');
      if (!tbjToken || !tbjToken.value) {
        e.preventDefault();
        document.getElementById('tbj-sub-verify').hidden = false;
      }
    }
  });
  var tbjQ = new URLSearchParams(location.search);
  if (tbjQ.has('invalid')) {
    document.getElementById('tbj-sub-invalid').hidden = false;
    document.getElementById('tbj-sub-email').focus();
  }
  if (tbjQ.has('error')) document.getElementById('tbj-sub-error').hidden = false;
  if (tbjQ.has('verify')) document.getElementById('tbj-sub-verify').hidden = false;
</script>

I'll send you a confirmation email first, and nothing else goes out until you
press the button in it. Your address is stored with Amazon SES, which sends the
email, and isn't used for anything else.

If you'd rather use a feed reader, [the RSS feed](/index.xml) carries every post in
full.
