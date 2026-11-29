---
title: 'Confirm Your Subscription'
url: /subscribe/confirm/
date: '2026-11-27T19:30:00-08:00'
draft: false
hideMeta: true
ShowToc: false
ShowBreadCrumbs: false
ShowPostNavLinks: false
robotsNoIndex: true
searchHidden: true
sitemap:
  disable: true
---

<p id="tbj-confirm-intro">One more step: press the button and you&rsquo;re subscribed to new posts.</p>
<form class="tbj-confirm" id="tbj-confirm-form" method="post" action="/api/confirm">
  <input type="hidden" name="t" id="tbj-confirm-t">
  <button type="submit">Confirm my subscription</button>
</form>
<p class="tbj-subscribe-note" id="tbj-confirm-missing" hidden>This link is missing its confirmation code. Open the link from the email again, or <a href="/subscribe/">sign up again</a>.</p>
<p class="tbj-subscribe-note" id="tbj-confirm-error" hidden>Something went wrong on my end and you&rsquo;re not confirmed yet. Open the link from the email again in a few minutes.</p>
<script>
  // The token rides after '#', so it never reaches a server log or the analytics on
  // this page. It's copied into the form, then dropped from the address bar.
  var tbjT = new URLSearchParams(location.hash.slice(1)).get('t');
  var tbjShow = function (id) {
    document.getElementById('tbj-confirm-intro').hidden = true;
    document.getElementById('tbj-confirm-form').hidden = true;
    document.getElementById(id).hidden = false;
  };
  if (new URLSearchParams(location.search).has('error')) {
    tbjShow('tbj-confirm-error');
  } else if (tbjT) {
    document.getElementById('tbj-confirm-t').value = tbjT;
    history.replaceState(null, '', location.pathname);
  } else {
    tbjShow('tbj-confirm-missing');
  }
</script>
