// sims-and-cpu — count of jobs from memory, plus a light CPU check (builds and simulators only).
// config.json: { "policy": "sims-and-cpu", "policyOptions": { "maxJobs": 4 } }
// (policyOptions is a key of your own; ctx.config holds config.json as is)
// Options: maxJobs (default: from memory), rampSeconds (default: 90), and coreLimit, the cores that builds and
// simulators may use together (default: 1.5 × the core count, so 18 on a 12-core Mac).
//
// decide(ctx) returns:
//   { allow: true }                  admit one more
//   { allow: false, reason: "why" }    wait (reason is shown in xq status and to whoever is waiting)
//   undefined                        leave it to the built-in rule (ctx.builtin)
function decide(ctx) {
  const m = ctx.machine, e = ctx.estimate
  const opt = ctx.config.policyOptions || {}

  // Job count: from memory (the per-job estimate is measured from past jobs)
  const maxJobs = opt.maxJobs ?? Math.max(ctx.slots, Math.floor((m.totalGB - ctx.reserveGB) / e.gb))
  if (ctx.occupied >= maxJobs) return { allow: false, reason: `already running the maximum of ${maxJobs} jobs` }

  if (m.thermal > 1) return { allow: false, reason: "machine is hot" }
  if (m.memoryPressure >= 2) return { allow: false, reason: "memory is under pressure" }
  if (m.availableGB - e.gb < ctx.reserveGB)
    return { allow: false, reason: `free memory ${m.availableGB.toFixed(1)} GB − ${e.gb.toFixed(1)} GB per job < reserve ${ctx.reserveGB.toFixed(1)} GB` }

  // Wait until the last started job has ramped up (startup is the heaviest part)
  const ramp = opt.rampSeconds ?? 90
  if (ctx.youngestSeconds !== null && ctx.youngestSeconds < ramp)
    return { allow: false, reason: `watching the job that just started ramp up (${Math.ceil(ramp - ctx.youngestSeconds)}s left)` }

  // CPU only lightly: enough if the cores used by builds and simulators leave any room under the allowed cores
  // (how busy other apps are is ignored)
  const coreLimit = opt.coreLimit ?? m.cores * 1.5
  const cpu = ctx.usage.buildCores
  if (cpu >= coreLimit) return { allow: false, reason: `builds and simulators use ${cpu.toFixed(1)} cores (allowed ${coreLimit})` }

  return { allow: true, reason: `${ctx.occupied + 1} jobs at once, builds and simulators use ${cpu.toFixed(1)}/${coreLimit} cores` }
}
