// daytime — hold back during the day, leave the night to the built-in rule.
// config.json: { "policy": "daytime", "policyOptions": { "dayJobs": 2, "dayFrom": 9, "dayTo": 19 } }
function decide(ctx) {
  const opt = ctx.config.policyOptions || {}
  const hour = new Date().getHours()
  const day = hour >= (opt.dayFrom ?? 9) && hour < (opt.dayTo ?? 19)
  if (!day) return undefined
  const limit = opt.dayJobs ?? 2
  if (ctx.occupied >= limit) return { allow: false, reason: `at most ${limit} jobs during the day` }
  // Apart from the job count, follow the built-in rule
  return { allow: ctx.builtin.allow, reason: ctx.builtin.reason }
}
