export const title = "Vernant GRE to tasks-axi Dispatch, Claim CAS, and Red-Main Circuit Breaker";

export const colors = {
  ready: "blue",
  claimed: "teal",
  recovery: "orange",
  done: "purple",
};

export const state = (v) => {
  const active = Object.values(v.workerState).filter((s) => s === "active").length;
  if (active > 1) return "Double Active Worker (Broken Lock)";
  if (v.mergedOnRed) return "Merged on Red Main (Breaker Bypassed)";
  if (v.linearState === "Done") return v.prState === "merged" ? "Done (Merged)" : "Prematurely Closed";
  if (v.claimExpired) return "Claim Expired (Recovery Pending)";
  if (v.claimRef.owner !== "none") {
    const dead = v.workerState[v.claimRef.owner] === "dead";
    if (dead) return "Worker Dead (Lease Active)";
    if (v.prState === "merged") return "PR Merged (Awaiting Teardown)";
    if (v.prState === "green") return v.mainCi === "red" && !v.prIsRepair ? "PR Green (Frozen by Red Main)" : "PR Green (Ready to Merge)";
    if (v.prState === "open") return "PR Open (CI Running)";
    return "Claimed & Working";
  }
  return v.tasksState === "queued" ? "Ready (Queued in tasks-axi)" : "Ready (Linear GRE)";
};

export const group = (v) => {
  if (v.linearState === "Done") return "done";
  if (v.claimExpired) return "recovery";
  if (v.claimRef.owner !== "none") return "claimed";
  return "ready";
};

export const step = (action, from, to) => {
  switch (action) {
    case "SyncLinearToTasks": return "sync Linear Ready to tasks-axi";
    case "AcquireClaimCAS": return "atomic zero-OID push claims ref";
    case "ObserveRefFree": return "non-atomic read sees ref free";
    case "AcquireClaimNoCAS": return "unchecked push claims ref";
    case "OpenPR": return to.prIsRepair ? "open main-repair PR" : "open PR";
    case "PRTurnsGreen": return "CI and review pass";
    case "MainCiTurnsRed": return "ci-main-full turns red";
    case "MainCiRecovers": return "ci-main-full recovers green";
    case "AutonomousMerge": return to.prIsRepair ? "merge repair PR" : "autonomous merge";
    case "CloseAfterMerge": return "release ref and mark Done";
    case "PrematureClose": return "close before merge";
    case "WorkerDies": return "worker dies";
    case "LeaseExpires": return "45m lease TTL expires";
    case "RecoverExpiredClaim": return "force-with-lease frees expired ref";
    case "TerminalDone": return null;
    default: return action;
  }
};
