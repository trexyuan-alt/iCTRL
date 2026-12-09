import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

let now = Date(timeIntervalSince1970: 1_000)
let fast = now.addingTimeInterval(OwnerAuthorityPollingPolicy.transientWindow)
let expired = now.addingTimeInterval(-1)
let armedRunning = OwnerAuthorityStatus(
    ownerArmed: true, authorityEpoch: 19, armedGeneration: 3, absoluteExpiresAt: "",
    controlState: "RUNNING", controlGeneration: 3
)
let disarmedStopped = OwnerAuthorityStatus(
    ownerArmed: false, authorityEpoch: 20, armedGeneration: 0, absoluteExpiresAt: "",
    controlState: "STOPPED", controlGeneration: 4
)
let armedStopped = OwnerAuthorityStatus(
    ownerArmed: true, authorityEpoch: 21, armedGeneration: 5, absoluteExpiresAt: "",
    controlState: "STOPPED", controlGeneration: 5
)

expect(OwnerAuthorityPollingPolicy.isStable(armedRunning), "ARMED+RUNNING must be stable")
expect(OwnerAuthorityPollingPolicy.isStable(disarmedStopped), "DISARMED+STOPPED must be stable")
expect(!OwnerAuthorityPollingPolicy.isStable(armedStopped), "ARMED+STOPPED must remain transient")
expect(!OwnerAuthorityPollingPolicy.isStable(nil), "UNKNOWN must be transient")

expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: nil, status: armedRunning, transitionActive: false) == 15,
    "stable ARMED interval must be 15s"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: nil, status: disarmedStopped, transitionActive: false) == 15,
    "stable DISARMED interval must be 15s"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: fast, status: nil, transitionActive: false) == 2,
    "UNKNOWN inside bounded window must poll at 2s"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: fast, status: armedStopped, transitionActive: false) == 2,
    "ARMED+STOPPED inside bounded window must poll at 2s"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: fast, status: armedRunning, transitionActive: true) == 2,
    "explicit transition inside bounded window must poll at 2s"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: expired, status: nil, transitionActive: false) == 15,
    "failed UNKNOWN polling must back off after bounded window"
)
expect(
    OwnerAuthorityPollingPolicy.nextInterval(now: now, transientUntil: expired, status: armedRunning, transitionActive: true) == 15,
    "transition polling must not remain permanently tight after bound"
)

print("PASS adaptive Owner status polling policy")
