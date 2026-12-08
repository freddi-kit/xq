// one-at-a-time — never more than `slots` jobs at once (the safe baseline to compare others against).
function decide(ctx) {
  return { allow: false, reason: `one at a time (${ctx.occupied} running)` }
}
