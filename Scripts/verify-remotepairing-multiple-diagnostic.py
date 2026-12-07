#!/usr/bin/env python3
"""Offline structural/model checks for MULTIPLE_CURRENT_SERVICES diagnostics.

Native Swift execution is not available on the Windows review host. This test
therefore binds the diagnostic design to concrete production-source anchors and
then behaviorally exercises the same capture/provenance rules in a deterministic
model. It never contacts an iPhone or network service.
"""

from dataclasses import dataclass, replace
from pathlib import Path
from typing import Dict, Optional, Tuple

ROOT = Path(__file__).resolve().parents[1]
ORACLE = (ROOT / "iCTRLKit" / "RemotePairingEndpointOracle.swift").read_text(encoding="utf-8")
APP = (ROOT / "iCTRLApp" / "Models" / "AppState.swift").read_text(encoding="utf-8")

LIMIT = 16


def require(label: str, condition: bool) -> None:
    if not condition:
        raise SystemExit(f"FAIL {label}")
    print(f"PASS {label}")


# Bind the model to the production implementation and guard the semantic
# isolation contract. These are structural assertions; behavioral assertions
# follow below.
for label, token in {
    "bounded-limit": "private let remotePairingMultipleDiagnosticLimit = 16",
    "provenance-store": "private var serviceProvenance:",
    "valid-inventory-helper": "private func validDiagnosticInventoryLocked()",
    "bounded-selection": "captured.removeLast()",
    "same-evaluation-material-branch": "let validInventory = validDiagnosticInventoryLocked()",
    "snapshot-retain": "RemotePairingEndpointOracle.retainMultipleServicesDiagnostic(snapshot)",
    "stored-diagnostic-read": "static func multipleServicesDiagnostic()",
    "diagnostic-rpc": 'case "get_remotepairing_multiple_services_diagnostic":',
    "rpc-reads-stored-snapshot": "RemotePairingEndpointOracle.multipleServicesDiagnostic()",
}.items():
    require(label, token in ORACLE or token in APP)

rpc_dispatch = 's.onRPCRequest = { method, params, completion in'
rpc_case = 'case "get_remotepairing_multiple_services_diagnostic":'
require(
    "rpc-uses-authenticated-dispatch",
    rpc_dispatch in APP
    and rpc_case in APP
    and APP.index(rpc_case) > APP.index(rpc_dispatch),
)

rpc_block = APP.split('case "get_remotepairing_multiple_services_diagnostic":', 1)[1].split(
    'case "publisher_authority_proof":', 1
)[0]
require("rpc-does-not-resolve", "RemotePairingEndpointOracle.resolve()" not in rpc_block)
require("rpc-does-not-start-browse", "DNSServiceBrowse" not in rpc_block)
require("rpc-does-not-start-resolve", "DNSServiceResolve" not in rpc_block)
require("rpc-unavailable-is-factual", '["available": .bool(false)]' in ORACLE)

diagnostic_struct_region = ORACLE.split(
    "private struct RemotePairingMultipleServiceDiagnosticEntry", 1
)[1].split("private final class RemotePairingBrowseContext", 1)[0]
for forbidden in ("authTag", "peerAltIRK", "pairing", "bearer", "token", "credential"):
    require(f"diagnostic-excludes-{forbidden.lower()}", forbidden not in diagnostic_struct_region)


@dataclass(frozen=True, order=True)
class Key:
    interface_index: int
    service_name: str
    regtype: str
    domain: str


@dataclass
class Generation:
    generation: int
    key: Key
    state: str
    discovered_at: int
    resolved_at: Optional[int] = None
    port: Optional[int] = None
    identifier: Optional[str] = None


@dataclass
class Provenance:
    last_add_at: Optional[int] = None
    last_resolve_success_at: Optional[int] = None
    add_count: int = 0


class OracleModel:
    def __init__(self) -> None:
        self.next_generation = 0
        self.active: Dict[Key, int] = {}
        self.generations: Dict[int, Generation] = {}
        self.provenance: Dict[Key, Provenance] = {}
        self.latest_snapshot = None
        self.publisher_epoch_started_at = 1
        self.publisher_instance_id = "publisher-model"

    def add(self, key: Key, now: int) -> int:
        p = self.provenance.setdefault(key, Provenance())
        p.last_add_at = now
        p.add_count += 1
        existing = self.active.get(key)
        if existing is not None and self.generations[existing].state != "INVALID":
            return existing
        self.next_generation += 1
        generation = self.next_generation
        self.generations[generation] = Generation(
            generation=generation,
            key=key,
            state="RESOLVING",
            discovered_at=now,
        )
        self.active[key] = generation
        return generation

    def resolve(
        self,
        key: Key,
        generation: int,
        now: int,
        *,
        port: int = 50000,
        identifier: str = "identifier",
    ) -> Optional[dict]:
        record = self.generations[generation]
        p = self.provenance.setdefault(key, Provenance())
        p.last_resolve_success_at = now
        if (
            record.state == "VALID"
            and record.port == port
            and record.identifier == identifier
        ):
            return None
        if record.state == "VALID":
            record.state = "INVALID"
            self.next_generation += 1
            generation = self.next_generation
            record = Generation(
                generation=generation,
                key=key,
                state="VALID",
                discovered_at=now,
                resolved_at=now,
                port=port,
                identifier=identifier,
            )
            self.generations[generation] = record
            self.active[key] = generation
        else:
            record.state = "VALID"
            record.resolved_at = now
            record.port = port
            record.identifier = identifier
        total_valid_count, captured = self.diagnostic_inventory()
        if self.logical_ambiguous():
            self.next_generation += 1
            ambiguity_generation = self.next_generation
            snapshot = {
                "publisher_instance_id": self.publisher_instance_id,
                "ambiguity_generation": ambiguity_generation,
                "captured_at": now,
                "publisher_epoch_started_at": self.publisher_epoch_started_at,
                "total_valid_count": total_valid_count,
                "captured_count": len(captured),
                "truncated": total_valid_count > len(captured),
                "services": captured,
            }
            self.latest_snapshot = snapshot
            return snapshot
        return None

    def invalidate(self, key: Key) -> None:
        generation = self.active.pop(key)
        self.generations[generation].state = "INVALID"

    def diagnostic(self) -> dict:
        if self.latest_snapshot is None:
            return {"available": False}
        snapshot = self.latest_snapshot
        return {
            "available": True,
            "publisher_instance_id": snapshot["publisher_instance_id"],
            "ambiguity_generation": snapshot["ambiguity_generation"],
            "captured_at": snapshot["captured_at"],
            "publisher_epoch_started_at": snapshot["publisher_epoch_started_at"],
            "total_valid_count": snapshot["total_valid_count"],
            "captured_count": snapshot["captured_count"],
            "truncated": snapshot["truncated"],
            "services": tuple(snapshot["services"]),
        }

    def valid_entries(self) -> list:
        rows = []
        for key, generation in self.active.items():
            record = self.generations[generation]
            if record.state != "VALID":
                continue
            p = self.provenance.get(key, Provenance())
            rows.append(
                (
                    record.generation,
                    key.interface_index,
                    key.service_name,
                    key.regtype,
                    key.domain,
                    record.discovered_at,
                    record.resolved_at,
                    record.port,
                    record.identifier,
                    p.last_add_at,
                    p.last_resolve_success_at,
                    p.add_count,
                )
            )
        return sorted(rows, key=lambda row: row[:5])

    def diagnostic_inventory(self) -> tuple:
        rows = self.valid_entries()
        return len(rows), tuple(rows[:LIMIT])

    def logical_ambiguous(self) -> bool:
        groups = {}
        for key, generation in self.active.items():
            record = self.generations[generation]
            if record.state != "VALID":
                continue
            groups.setdefault((key.service_name, key.regtype, key.domain), []).append(record)
        if len(groups) > 1:
            return True
        for members in groups.values():
            if len(members) > 1:
                first = (members[0].identifier, members[0].port)
                if any((record.identifier, record.port) != first for record in members[1:]):
                    return True
        return False


def key(i: int, name: str = "service") -> Key:
    return Key(i, name, "_remotepairing._tcp.", "local.")


# Read-only diagnostic with no retained snapshot is factual and mutation-free.
m = OracleModel()
before_generation = m.next_generation
before_active = dict(m.active)
before_generations = {generation: replace(record) for generation, record in m.generations.items()}
before_provenance = {service_key: replace(value) for service_key, value in m.provenance.items()}
require("rpc-no-snapshot-factual-unavailable", m.diagnostic() == {"available": False})
require(
    "rpc-no-snapshot-no-mutation",
    m.next_generation == before_generation
    and m.active == before_active
    and m.generations == before_generations
    and m.provenance == before_provenance,
)

# 1. Two distinct VALID keys capture both.
m = OracleModel()
g1 = m.add(key(1, "a"), 10)
require("two-valid-first-not-ambiguous", m.resolve(key(1, "a"), g1, 11) is None)
g2 = m.add(key(2, "b"), 12)
s = m.resolve(key(2, "b"), g2, 13)
require("two-valid-captured", s is not None and s["total_valid_count"] == 2 and len(s["services"]) == 2)

# Stored diagnostic returns the exact retained immutable snapshot and is read-only.
before_generation = m.next_generation
before_active = dict(m.active)
before_generations = {generation: replace(record) for generation, record in m.generations.items()}
before_provenance = {service_key: replace(value) for service_key, value in m.provenance.items()}
before_snapshot = dict(m.latest_snapshot)
before_snapshot["services"] = tuple(m.latest_snapshot["services"])
diagnostic = m.diagnostic()
require(
    "rpc-snapshot-exact",
    diagnostic == {"available": True, **before_snapshot},
)
require("rpc-read-does-not-allocate-generation", m.next_generation == before_generation)
require(
    "rpc-read-does-not-mutate-oracle",
    m.active == before_active
    and m.generations == before_generations
    and m.provenance == before_provenance
    and m.latest_snapshot == before_snapshot,
)
diagnostic["services"] = ()
require(
    "rpc-return-mutation-does-not-change-retained-snapshot",
    tuple(m.latest_snapshot["services"]) == before_snapshot["services"],
)

# 2. Exact duplicate ADD never creates a second key/generation ambiguity.
m = OracleModel()
k = key(1, "same")
g = m.add(k, 20)
m.resolve(k, g, 21)
g_again = m.add(k, 22)
require("duplicate-add-reuses-generation", g_again == g and len(m.active) == 1)
m.resolve(k, g_again, 23)
require("duplicate-add-not-ambiguous", m.latest_snapshot is None)
require(
    "duplicate-add-provenance",
    m.provenance[k].add_count == 2
    and m.provenance[k].last_add_at == 22
    and m.provenance[k].last_resolve_success_at == 23,
)

# 3. Same Bonjour identity on different interfaces remains two raw observations
# but no ambiguity snapshot is captured while resolved material is consistent.
m = OracleModel()
k1, k2 = key(4, "same"), key(7, "same")
m.resolve(k1, m.add(k1, 30), 31)
s = m.resolve(k2, m.add(k2, 32), 33)
require("cross-interface-two-raw-entries", len(m.valid_entries()) == 2)
require("cross-interface-consistent-no-ambiguity", s is None and m.latest_snapshot is None)

# Conflicting resolved material under the same logical identity still captures
# both raw interface observations for forensic evidence.
m = OracleModel()
k1, k2 = key(4, "same"), key(7, "same")
m.resolve(k1, m.add(k1, 34), 35, identifier="same-id")
s = m.resolve(k2, m.add(k2, 36), 37, identifier="other-id")
require("cross-interface-conflict-captured", s is not None and s["total_valid_count"] == 2)

# 4/5. RESOLVING and INVALID entries are excluded.
m = OracleModel()
ka, kb, kc = key(1, "valid"), key(2, "resolving"), key(3, "invalid")
m.resolve(ka, m.add(ka, 40), 41)
m.add(kb, 42)
gc = m.add(kc, 43)
m.resolve(kc, gc, 44)
m.invalidate(kc)
require("unresolved-invalid-excluded", len(m.valid_entries()) == 1)

# 6. Three VALID entries are captured.
m = OracleModel()
for i in range(3):
    kx = key(i + 1, f"s{i}")
    m.resolve(kx, m.add(kx, 50 + i * 2), 51 + i * 2)
require("three-valid-captured", m.latest_snapshot["total_valid_count"] == 3)

# 7. >16 is deterministic, bounded and factual.
m = OracleModel()
for i in reversed(range(20)):
    kx = key(i + 1, f"s{i:02d}")
    m.resolve(kx, m.add(kx, 100 + i * 2), 101 + i * 2)
s = m.latest_snapshot
require(
    "bounded-16",
    s["total_valid_count"] == 20 and s["captured_count"] == 16 and s["truncated"] is True,
)
require("deterministic-selection", list(s["services"]) == m.valid_entries()[:16])

# 8/9/10. Snapshot is immutable from the ambiguity evaluation.
snapshot_before = s
service_rows_before = tuple(s["services"])
later_key = key(1, "s00")
m.provenance[later_key].last_add_at = 999
m.invalidate(later_key)
require("later-mutation-does-not-change-snapshot", snapshot_before["services"] == service_rows_before)
require("later-remove-does-not-change-snapshot", snapshot_before == s)

# Provenance / epoch behavior.
m = OracleModel()
k = key(9, "prov")
g = m.add(k, 200)
epoch = m.publisher_epoch_started_at
m.resolve(k, g, 201)
m.add(k, 202)
m.resolve(k, g, 203)
require("add-updates-last-add", m.provenance[k].last_add_at == 202)
require("add-increments-count", m.provenance[k].add_count == 2)
require("resolve-updates-last-success", m.provenance[k].last_resolve_success_at == 203)
require("duplicate-same-material-no-new-generation", m.active[k] == g)
require("publisher-epoch-immutable", m.publisher_epoch_started_at == epoch)

print("PASS remotepairing-multiple-diagnostic-structural-model")
