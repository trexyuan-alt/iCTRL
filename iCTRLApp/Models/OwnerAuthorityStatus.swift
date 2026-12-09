import Foundation

enum OwnerAuthorityUIState: Equatable {
    case unknown
    case disarmed
    case armed
}

struct OwnerAuthorityStatus: Equatable {
    let ownerArmed: Bool
    let authorityEpoch: UInt64
    let armedGeneration: UInt64
    let absoluteExpiresAt: String
    let controlState: String
    let controlGeneration: UInt64

    var uiState: OwnerAuthorityUIState {
        guard controlGeneration > 0,
              controlState == "RUNNING" || controlState == "STOPPED" else {
            return .unknown
        }
        if ownerArmed {
            // Owner permission is durable truth and must stay visible even while
            // the execution/control transport is temporarily STOPPED.
            guard armedGeneration > 0 else { return .unknown }
            return .armed
        }
        guard armedGeneration == 0, controlState == "STOPPED" else { return .unknown }
        return .disarmed
    }
}
