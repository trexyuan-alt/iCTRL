#!/usr/bin/env python3
"""Zero-phone structural regression for the publisher-authority core.

This intentionally does not claim native Swift compilation. It verifies that
the source wiring required for fail-closed publisher authority remains present
without contacting an iPhone or any network service.
"""

from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
oracle = (ROOT / "iCTRLKit" / "RemotePairingEndpointOracle.swift").read_text(encoding="utf-8")
app = (ROOT / "iCTRLApp" / "Models" / "AppState.swift").read_text(encoding="utf-8")
client = (ROOT / "iCTRLApp" / "Models" / "OwnerControlClient.swift").read_text(encoding="utf-8")
info = (ROOT / "iCTRLApp" / "Info.plist").read_text(encoding="utf-8")


def require(label: str, condition: bool) -> None:
    if not condition:
        raise SystemExit(f"FAIL {label}")
    print(f"PASS {label}")


require("observer-health-enum", "enum RemotePairingObserverState" in oracle and "case healthy" in oracle and "case lost" in oracle)
require("publisher-id-per-object", 'let publisherInstanceID = UUID().uuidString' in oracle)
require("healthy-only-after-browse-queue", "DNSServiceSetDispatchQueue" in oracle and "observerState = .healthy" in oracle)
require("lost-epoch-not-reused", "guard current.authorityLost else { return current }" in oracle and "RemotePairingPublisherState(lifecycleHandler: handler)" in oracle)
require("browse-ref-part-of-health", "observerState == .lost || browseRef == nil" in oracle and "observerState == .healthy && browseRef != nil" in oracle)
require("lost-cleans-resolve-refs", "pendingResolveRefs = Array(resolveRefs.values)" in oracle and "resolveRefs.removeAll()" in oracle)
require("background-marks-lost", 'markLost(reason: "APPLICATION_INACTIVE")' in oracle and "RemotePairingEndpointOracle.applicationBecameInactive()" in app)
require("explicit-shutdown-marks-lost", "shutdownObserver" in oracle and "RemotePairingEndpointOracle.shutdownObserver()" in app)
require("fatal-browse-marks-lost", "publisher.handleObserverFatal(errorCode)" in oracle and "DNS_SD_BROWSE_RUNTIME_FAILED_" in oracle)
require("remove-invalidates", '"DNS_SD_REMOVE"' in oracle and "publications.forEach { emit($0) }" in oracle)
require("publisher-unavailable-publication", '"PUBLISHER_STATE"' in oracle and "publisherUnavailableLocked" in oracle)
require("ambiguity-fails-proof", 'valid.count > 1' in oracle and 'generationState = "INVALID"' in oracle)

proof_match = re.search(
    r"func authorityProof\(.*?return \[(.*?)\n\s*\]\n\s*\}",
    oracle,
    flags=re.S,
)
require("proof-function-found", proof_match is not None)
proof_body = proof_match.group(1) if proof_match else ""
for field in ("nonce", "publisher_instance_id", "observer_state", "current_generation", "generation_state"):
    require(f"proof-field-{field}", f'"{field}"' in proof_body)
for forbidden in ("port", "identifier", "authTag", "wireProtocolVersion", "service_name"):
    require(f"proof-no-endpoint-{forbidden}", f'"{forbidden}"' not in proof_body)

require("proof-rpc-exposed", 'case "publisher_authority_proof"' in app)
require("proof-does-not-resolve", "RemotePairingEndpointOracle.authorityProof(" in app)
require("lifecycle-handler-installed", "setLifecyclePublicationHandler" in app)
require("existing-owner-client-reused", "OwnerControlClient.fromKeychain()?.publishRemotePairingLifecycle" in app)
require("publisher-route", 'send(endpoint: "publisher"' in client)
require("publisher-best-effort-no-loop", "One attempt only. Never retry" in client)
require("no-background-mode-added", "UIBackgroundModes" not in info and "remote-notification" not in info)
require("no-apns-receiver", "didReceiveRemoteNotification" not in app and "registerForRemoteNotifications" not in app)
require("no-publisher-lease", "publisherLease" not in oracle and "publisher_lease" not in oracle)

print("PASS publisher-authority-zero-phone-structural")
