// eager — an experiment: let jobs in as fast as memory allows (no start-up wait, no CPU check).
// Use it to see where things break (flaky UI tests, slow builds) compared with "recommended".
function decide(ctx) {
  const m = ctx.machine, e = ctx.estimate
  const o = ctx.config.policyOptions || {}
  const maxJobs = o.maxJobs ?? Math.max(ctx.slots, Math.floor((m.totalGB - ctx.reserveGB) / e.gb))
  if (ctx.occupied >= maxJobs) return { allow: false, reason: `${ctx.occupied} jobs running (max ${maxJobs})` }
  if (m.memoryPressure >= 4) return { allow: false, reason: "memory pressure is critical" }
  if (m.availableGB - e.gb < ctx.reserveGB / 2) return { allow: false, reason: "almost out of memory" }
  return { allow: true, reason: `job ${ctx.occupied + 1} of ${maxJobs}` }
}
