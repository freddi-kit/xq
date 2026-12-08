// recommended — a balanced policy for builds and UI tests (a good place to start).
//
// One job is roughly "a build plus one simulator". How many fit is decided by memory; CPU is kept in mind only for
// what xcodebuild and the simulators use (other apps on the Mac are ignored). New jobs are let in one at a time,
// after the previous one got past its heavy start (boot + install + launch).
//
// Options (config.json → "policyOptions"):
//   maxJobs       cap on jobs at once (default: (total memory − reserve) ÷ estimated GB per job)
//   coreLimit     cores that xcodebuild + simulators may use together (default: 1.5 × cores)
//   rampSeconds   seconds to wait after the last job started before adding another (default: 20)
//   maxThermal    0 nominal, 1 fair, 2 serious (default: 1)
function decide(ctx) {
  const m = ctx.machine, e = ctx.estimate
  const o = ctx.config.policyOptions || {}

  const maxJobs = o.maxJobs ?? Math.max(ctx.slots, Math.floor((m.totalGB - ctx.reserveGB) / e.gb))
  if (ctx.occupied >= maxJobs) return { allow: false, reason: `${ctx.occupied} jobs running (max ${maxJobs})` }

  if (m.thermal > (o.maxThermal ?? 1)) return { allow: false, reason: "the Mac is hot" }
  if (m.memoryPressure >= 2) return { allow: false, reason: "memory pressure is high" }
  if (m.availableGB - e.gb < ctx.reserveGB)
    return { allow: false, reason: `not enough free memory (${m.availableGB.toFixed(1)} GB free − ${e.gb.toFixed(1)} GB per job < ${ctx.reserveGB.toFixed(1)} GB reserve)` }

  const ramp = o.rampSeconds ?? 20
  if (ctx.youngestSeconds !== null && ctx.youngestSeconds < ramp)
    return { allow: false, reason: `letting the last job start up (${Math.ceil(ramp - ctx.youngestSeconds)} s left)` }

  const coreLimit = o.coreLimit ?? m.cores * 1.5
  const cpu = ctx.usage.buildCores
  if (cpu >= coreLimit) return { allow: false, reason: `xcodebuild and simulators use ${cpu.toFixed(1)} cores (limit ${coreLimit})` }

  return { allow: true, reason: `job ${ctx.occupied + 1} of ${maxJobs}, builds and simulators ${cpu.toFixed(1)}/${coreLimit} cores` }
}
