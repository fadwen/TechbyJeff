// A rough ceiling on confirmation emails per clock hour. The count lives in memory, so
// it is per instance and resets when an instance starts: it slows a burst, it does not
// guarantee a limit. The per-address limit (one confirmation a day) is the real guard,
// and it lives on the contact in SES.
export const makeThrottle = (cap, now = () => Date.now()) => {
  let hour = -1;
  let used = 0;
  return () => {
    const h = Math.floor(now() / 3_600_000);
    if (h !== hour) { hour = h; used = 0; }
    used += 1;
    return used <= cap;
  };
};
