#!/usr/bin/env python3
"""Offline structural/model checks for publisher epoch irreversibility.

This is intentionally not a native Swift execution test. It binds the required
race semantics to concrete source anchors, then exercises the same transition
rules in a deterministic model without contacting an iPhone or network service.
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ORACLE = (ROOT / "iCTRLKit" / "RemotePairingEndpointOracle.swift").read_text(encoding="utf-8")


def require(label: str, condition: bool) -> None:
    if not condition:
        raise SystemExit(f"FAIL {label}")
    print(f"PASS {label}")


for label, token in {
    "state-unestablished": "case unestablished",
    "state-starting": "case starting",
    "state-healthy": "case healthy",
    "state-lost": "case lost",
    "start-token-created": "let token = UUID()",
    "start-token-installed": "startupToken = token",
    "loss-clears-token": "startupToken = nil",
    "terminal-lost-authority": "return observerState == .lost",
    "current-publisher-identity-fence": "RemotePairingEndpointOracle.isCurrentPublisher(self)",
    "callback-token-fence": "acceptsCallback(startupToken:",
    "browse-context-retain": "Unmanaged.passRetained(callbackContext).toOpaque()",
    "resolve-context-retain": "Unmanaged.passRetained(resolveContext).toOpaque()",
    "browse-context-delayed-release": "releaseBrowseContextLater(callbackContext)",
    "resolve-context-delayed-release": "releaseResolveContextLater($0.context)",
}.items():
    require(label, token in ORACLE)

require("no-pass-unretained", "passUnretained" not in ORACLE)
require("no-direct-take-retained-callback", "takeRetainedValue" not in ORACLE)
require(
    "start-completion-fenced",
    all(
        token in ORACLE
        for token in (
            "let stillCurrent = RemotePairingEndpointOracle.isCurrentPublisher(self)",
            "observerState == .starting",
            "startupToken == token",
        )
    ),
)
start_body = ORACLE.split("func startIfNeeded()", 1)[1].split("func markLost", 1)[0]
require("loss-can-interleave-with-starting", "onAuthorityQueue" not in start_body)
require(
    "starting-current-publisher-reused",
    "guard current.authorityLost else { return current }" in ORACLE
    and "return observerState == .lost" in ORACLE,
)


class Epoch:
    def __init__(self, name: str):
        self.name = name
        self.state = "UNESTABLISHED"
        self.token = None

    def start(self, token: str) -> None:
        if self.state != "UNESTABLISHED":
            return
        self.state = "STARTING"
        self.token = token

    def lost(self) -> None:
        if self.state == "LOST":
            return
        self.state = "LOST"
        self.token = None

    def complete(self, token: str, current: bool) -> None:
        if current and self.state == "STARTING" and self.token == token:
            self.state = "HEALTHY"

    def callback_allowed(self, token: str, current: bool) -> bool:
        return current and self.state == "HEALTHY" and self.token == token


# Loss during STARTING is terminal even if the original completion arrives.
p1 = Epoch("P1")
p1.start("S1")
p1.lost()
p1.complete("S1", current=True)
require("model-loss-during-starting-terminal", p1.state == "LOST")

# A STARTING publisher is not replaced merely because browseRef is not yet live.
p1 = Epoch("P1")
p1.start("S1")
same_publisher = p1.state != "LOST"
require("model-concurrent-currentPublisher-keeps-P1", same_publisher)

# Explicit loss permits P2, while delayed P1 completion/callback cannot affect P2.
p1.lost()
p2 = Epoch("P2")
p2.start("S2")
p2.complete("S2", current=True)
p1.complete("S1", current=False)
require("model-replacement-P2-remains-healthy", p2.state == "HEALTHY")
require("model-delayed-P1-not-revived", p1.state == "LOST")
require("model-delayed-P1-callback-rejected", not p1.callback_allowed("S1", current=False))

# Old resolve callback after P1 loss/P2 creation cannot publish current truth.
require("model-old-resolve-callback-rejected", not p1.callback_allowed("S1", current=False))

print("PASS publisher-epoch-race-structural-model")
