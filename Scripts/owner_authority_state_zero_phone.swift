import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

let running = OwnerAuthorityStatus(
    ownerArmed: true,
    authorityEpoch: 19,
    armedGeneration: 3,
    absoluteExpiresAt: "2027-01-01T00:00:00Z",
    controlState: "RUNNING",
    controlGeneration: 3
)
expect(running.uiState == .armed, "running Owner authority must map to ARMED")

let armedTransportStopped = OwnerAuthorityStatus(
    ownerArmed: true,
    authorityEpoch: 20,
    armedGeneration: 4,
    absoluteExpiresAt: "",
    controlState: "STOPPED",
    controlGeneration: 4
)
expect(armedTransportStopped.uiState == .armed, "transport STOPPED must not hide durable Owner permission")

let disarmed = OwnerAuthorityStatus(
    ownerArmed: false,
    authorityEpoch: 21,
    armedGeneration: 0,
    absoluteExpiresAt: "",
    controlState: "STOPPED",
    controlGeneration: 5
)
expect(disarmed.uiState == .disarmed, "STOPPED without Owner permission must be DISARMED")

let invalidDisarmedRunning = OwnerAuthorityStatus(
    ownerArmed: false,
    authorityEpoch: 22,
    armedGeneration: 0,
    absoluteExpiresAt: "",
    controlState: "RUNNING",
    controlGeneration: 6
)
expect(invalidDisarmedRunning.uiState == .unknown, "DISARMED cannot claim RUNNING control")

let invalidArmedGeneration = OwnerAuthorityStatus(
    ownerArmed: true,
    authorityEpoch: 23,
    armedGeneration: 0,
    absoluteExpiresAt: "",
    controlState: "RUNNING",
    controlGeneration: 7
)
expect(invalidArmedGeneration.uiState == .unknown, "ARMED requires an armed_generation")

let invalidGeneration = OwnerAuthorityStatus(
    ownerArmed: true,
    authorityEpoch: 24,
    armedGeneration: 8,
    absoluteExpiresAt: "",
    controlState: "RUNNING",
    controlGeneration: 0
)
expect(invalidGeneration.uiState == .unknown, "missing control generation must map to UNKNOWN")

print("PASS canonical Owner authority/control state mapping")
