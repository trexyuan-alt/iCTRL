#!/usr/bin/env python3
"""Offline structural/model acceptance for cross-interface RemotePairing aggregation.

This is deliberately zero-phone and zero-network. It binds the required repair
architecture to production Swift source, then exercises the lifecycle semantics
in a deterministic model mirroring the Oracle transitions.
"""

from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Optional

ROOT = Path(__file__).resolve().parents[1]
ORACLE = (ROOT / "iCTRLKit" / "RemotePairingEndpointOracle.swift").read_text(encoding="utf-8")
PROJECT = (ROOT / "project.yml").read_text(encoding="utf-8")


def require(label: str, condition: bool) -> None:
    if not condition:
        raise SystemExit(f"FAIL {label}")
    print(f"PASS {label}")


for label, token in {
    "observation-key-retained": "private struct RemotePairingServiceKey: Hashable",
    "observation-key-interface": "let interfaceIndex: UInt32",
    "logical-key-added": "private struct RemotePairingLogicalServiceKey: Hashable",
    "logical-evaluation": "private func logicalEvaluationLocked()",
    "material-guard-type": "private struct RemotePairingResolvedMaterial: Equatable",
    "material-identifier": "let identifier: String",
    "material-authtag": "let authTag: String",
    "material-port": "let port: Int",
    "material-wire": "let wireProtocolVersion: String?",
    "canonical-cache": "private var cachedGeneration: UInt64?",
    "ambiguity-enter": "private func enterAmbiguityLocked(",
    "ambiguity-exit": "private func exitAmbiguityLocked(now: Date)",
    "canonical-promotion": "private func promoteAfterCanonicalLossLocked(now: Date)",
    "canonical-promotion-reason": '"CANONICAL_MEMBER_PROMOTED"',
    "ambiguity-exit-reason": '"AMBIGUITY_EPOCH_ENDED"',
    "logicalized-current-publication": "let evaluation = logicalEvaluationLocked()",
    "logicalized-authority-proof": "cachedCanonicalObservationLocked(in: evaluation)",
}.items():
    require(label, token in ORACLE)

logical_struct = ORACLE.split("private struct RemotePairingLogicalServiceKey", 1)[1].split(
    "private enum RemotePairingGenerationState", 1
)[0]
require("logical-key-has-service-name", "let serviceName: String" in logical_struct)
require("logical-key-has-regtype", "let regtype: String" in logical_struct)
require("logical-key-has-domain", "let domain: String" in logical_struct)
require("logical-key-excludes-interface", "interfaceIndex" not in logical_struct)
require("no-interface-name-observability", "interface_name" not in ORACLE)
require("version-unchanged", 'MARKETING_VERSION: "1.0.0"' in PROJECT and "CURRENT_PROJECT_VERSION: 2" in PROJECT)

exit_block = ORACLE.split("private func exitAmbiguityLocked", 1)[1].split(
    "private func promoteAfterCanonicalLossLocked", 1
)[0]
require("ambiguity-exit-publishes-fresh-only", "publicationLocked(replacement)" in exit_block)
require("ambiguity-exit-never-publishes-old-generation", "publicationLocked(promoted.invalidated)" not in exit_block)


@dataclass(frozen=True, order=True)
class Key:
    interface: int
    service: str = "service"
    regtype: str = "_remotepairing._tcp."
    domain: str = "local."

    @property
    def logical(self):
        return (self.service, self.regtype, self.domain)


@dataclass(frozen=True)
class Material:
    identifier: str = "id"
    auth: str = "auth"
    port: int = 50000
    wire: Optional[str] = "1"


@dataclass
class Record:
    generation: int
    key: Optional[Key]
    state: str
    material: Optional[Material] = None
    reason: Optional[str] = None


class Model:
    def __init__(self):
        self.next_generation = 0
        self.active: Dict[Key, int] = {}
        self.records: Dict[int, Record] = {}
        self.cached: Optional[int] = None
        self.ambiguity: Optional[int] = None
        self.was_ambiguous = False

    def alloc(self, key: Optional[Key], state: str, material: Optional[Material] = None) -> int:
        self.next_generation += 1
        g = self.next_generation
        self.records[g] = Record(g, key, state, material)
        return g

    def add(self, key: Key) -> int:
        old = self.active.get(key)
        if old is not None and self.records[old].state != "INVALID":
            return old
        g = self.alloc(key, "RESOLVING")
        self.active[key] = g
        return g

    def observations(self):
        out = []
        for key, g in self.active.items():
            rec = self.records[g]
            if rec.state == "VALID":
                out.append((g, key, rec))
        return sorted(out, key=lambda row: (row[0], row[1].interface, row[1].service, row[1].regtype, row[1].domain))

    def evaluation(self):
        observations = self.observations()
        groups = {}
        for row in observations:
            groups.setdefault(row[1].logical, []).append(row)
        ambiguous = len(groups) > 1
        for members in groups.values():
            if len(members) > 1:
                first = members[0][2].material
                if first is None or any(row[2].material != first for row in members[1:]):
                    ambiguous = True
        return observations, groups, ambiguous

    def cached_valid(self) -> bool:
        return self.cached is not None and any(g == self.cached for g, _, _ in self.observations())

    def enter_ambiguity(self):
        if self.ambiguity is None:
            self.ambiguity = self.alloc(None, "INVALID")
            self.records[self.ambiguity].reason = "MULTIPLE_CURRENT_SERVICES"
        self.was_ambiguous = True
        self.cached = None
        return self.ambiguity

    def promote(self, row, reason):
        g, key, rec = row
        assert self.active[key] == g and rec.state == "VALID"
        rec.state = "INVALID"
        rec.reason = reason
        newg = self.alloc(key, "VALID", rec.material)
        self.active[key] = newg
        self.cached = newg
        return newg

    def exit_ambiguity(self):
        obs, groups, ambiguous = self.evaluation()
        assert not ambiguous and len(groups) == 1 and obs
        old_ambiguity = self.ambiguity
        newg = self.promote(obs[0], "AMBIGUITY_EPOCH_ENDED")
        assert old_ambiguity is not None and newg > old_ambiguity
        self.was_ambiguous = False
        self.ambiguity = None
        return newg

    def reconcile_loss(self, removed_was_canonical: bool):
        obs, groups, ambiguous = self.evaluation()
        if ambiguous:
            self.enter_ambiguity()
            return
        if self.was_ambiguous and obs:
            self.exit_ambiguity()
            return
        if not obs:
            self.was_ambiguous = False
            self.ambiguity = None
            self.cached = None
            return
        if removed_was_canonical:
            self.promote(obs[0], "CANONICAL_MEMBER_PROMOTED")
            return
        if not self.cached_valid():
            self.cached = obs[0][0]

    def resolve(self, key: Key, generation: int, material: Material):
        assert self.active.get(key) == generation
        rec = self.records[generation]
        was_canonical = self.cached == generation
        if rec.state == "VALID" and rec.material == material:
            return generation
        if rec.state == "VALID":
            rec.state = "INVALID"
            rec.reason = "MATERIAL_CHANGE"
            replacement = self.alloc(key, "VALID", material)
            self.active[key] = replacement
            if was_canonical:
                self.cached = None
            generation = replacement
        else:
            rec.state = "VALID"
            rec.material = material

        obs, groups, ambiguous = self.evaluation()
        if ambiguous:
            self.enter_ambiguity()
        elif self.was_ambiguous:
            self.exit_ambiguity()
        elif was_canonical:
            self.cached = generation
        elif not self.cached_valid() and obs:
            self.cached = obs[0][0]
        return generation

    def remove(self, key: Key):
        g = self.active.pop(key)
        rec = self.records[g]
        was_canonical = self.cached == g
        rec.state = "INVALID"
        rec.reason = "DNS_SD_REMOVE"
        if was_canonical:
            self.cached = None
        self.reconcile_loss(was_canonical)
        return g

    def fail(self, key: Key):
        g = self.active.pop(key)
        rec = self.records[g]
        was_canonical = self.cached == g
        rec.state = "INVALID"
        rec.reason = "DNS_SD_RESOLVE_FAILED"
        if was_canonical:
            self.cached = None
        self.reconcile_loss(was_canonical)
        return g

    def current(self):
        obs, groups, ambiguous = self.evaluation()
        if ambiguous:
            return ("INVALID", self.enter_ambiguity())
        if len(groups) == 1:
            if self.was_ambiguous:
                return ("VALID", self.exit_ambiguity())
            if self.cached_valid():
                return ("VALID", self.cached)
            self.cached = obs[0][0]
            return ("VALID", self.cached)
        return ("INVALID", 0)

    def proof(self):
        obs, groups, ambiguous = self.evaluation()
        if not ambiguous and len(groups) == 1 and self.cached_valid():
            return ("VALID", self.cached)
        return ("INVALID", self.ambiguity or 0)


SAME = Material()
ALT_ID = Material(identifier="id2")
ALT_AUTH = Material(auth="auth2")
ALT_PORT = Material(port=50001)
ALT_WIRE = Material(wire="2")


m = Model(); a = Key(1); ga = m.add(a); m.resolve(a, ga, SAME)
require("01-a-only-one-valid", m.current() == ("VALID", ga))
m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); canonical = m.cached; m.resolve(b, gb, SAME)
require("02-two-interfaces-one-logical", m.current() == ("VALID", canonical))
require("03-cross-interface-consistent-not-ambiguous", not m.was_ambiguous and m.ambiguity is None)
m = Model(); ks = [Key(1), Key(16), Key(22)]; gs = [m.add(k) for k in ks]; [m.resolve(k, g, SAME) for k, g in zip(ks, gs)]
require("04-three-interfaces-one-service", not m.evaluation()[2] and len(m.evaluation()[1]) == 1)
require("05-secondary-add-no-canonical-churn", m.cached == gs[0])
same_again = m.add(ks[0])
require("06-duplicate-add-reuses-observation", same_again == gs[0])

m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); canonical = m.cached; m.remove(b)
require("07-remove-secondary-preserves-canonical", m.cached == canonical and m.records[canonical].state == "VALID")
m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); old = m.cached; m.remove(a); promoted = m.cached
require("08-remove-canonical-promotes-secondary", promoted is not None and m.records[promoted].key == b)
require("09-promoted-generation-is-fresh", promoted > old and promoted > gb)
m.remove(b)
require("10-remove-last-no-service", m.cached is None and not m.observations())
require("11-remove-exact-interface-only", a not in m.active and b not in m.active)
require("12-no-immortal-logical-member", len(m.evaluation()[1]) == 0)

m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); canonical = m.cached; m.fail(b)
require("13-secondary-failure-preserves-canonical", m.cached == canonical)
m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); old = m.cached; m.fail(a)
require("14-canonical-failure-fresh-promotion", m.cached is not None and m.cached > max(old, gb))
m.fail(b)
require("15-all-members-failed-no-service", m.cached is None and not m.observations())

for label, material in [
    ("16-identifier-conflict", ALT_ID),
    ("17-authtag-conflict", ALT_AUTH),
    ("18-port-conflict", ALT_PORT),
    ("19-wire-conflict", ALT_WIRE),
]:
    m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, material)
    require(label, m.was_ambiguous and m.records[m.ambiguity].reason == "MULTIPLE_CURRENT_SERVICES")

for label, b in [
    ("20-service-name-distinct", Key(16, service="other")),
    ("21-regtype-distinct", Key(16, regtype="_other._tcp.")),
    ("22-domain-distinct", Key(16, domain="other.")),
]:
    m = Model(); a = Key(1); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME)
    require(label, m.was_ambiguous)
require("23-genuine-multi-service-fail-closed", m.proof()[0] == "INVALID")

m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, ALT_ID); amb = m.ambiguity
require("24-conflict-enters-ambiguity", amb is not None)
m.remove(b); survivor = m.cached
require("25-remove-conflict-exits-fresh", survivor is not None and survivor > amb)
require("27-no-pre-ambiguity-resurrection", survivor not in (ga, gb))
m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, ALT_ID); amb = m.ambiguity; gb2 = m.resolve(b, gb, SAME)
require("26-later-convergence-fresh-after-ambiguity", m.cached is not None and m.cached > amb and m.cached != gb2)

m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); canonical = m.cached; m.resolve(b, gb, SAME)
require("28-secondary-same-material-no-churn", m.cached == canonical)
m.resolve(b, gb, ALT_ID); amb = m.ambiguity
require("29-secondary-divergence-ambiguous", amb is not None)
m = Model(); a, b = Key(1), Key(16); ga, gb = m.add(a), m.add(b); m.resolve(a, ga, SAME); m.resolve(b, gb, SAME); new_ga = m.resolve(a, ga, ALT_ID); amb = m.ambiguity
require("30-canonical-divergence-ambiguous", amb is not None)
m.resolve(b, gb, ALT_ID)
require("31-both-converge-fresh-canonical", m.cached is not None and m.cached > amb and m.cached != new_ga)

m = Model(); ks = [Key(1), Key(16), Key(22)]; gs = [m.add(k) for k in ks]; [m.resolve(k, g, SAME) for k, g in zip(ks, gs)]
state, current = m.current()
require("32-current-publication-one-canonical", state == "VALID" and current == m.cached)
require("33-authority-proof-canonical", m.proof() == ("VALID", m.cached))
require("34-secondary-no-competing-authority", m.cached == gs[0])
require("35-cache-means-canonical-published", m.current()[1] == m.cached == m.proof()[1])
publication_block = ORACLE.split("private func publicationLocked", 1)[1].split("private func publisherUnavailableLocked", 1)[0]
for field in ("publisher_instance_id", "generation", "service_name", "regtype", "domain", "interface_index", "identifier", "authTag", "port", "wireProtocolVersion", "discovered_at", "resolved_at", "source", "state"):
    require(f"36-publication-schema-{field}", f'"{field}"' in publication_block)
material_change = ORACLE.split("let materialChanged =", 1)[1].split("guard materialChanged else", 1)[0]
require("37-authtag-material-contract", "record.authTag != authTag" in material_change)

print("PASS remotepairing-cross-interface-repair-structural-model")
