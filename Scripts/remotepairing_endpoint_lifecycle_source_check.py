#!/usr/bin/env python3
"""Zero-phone structural acceptance for RemotePairingEndpointOracle lifecycle semantics."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "iCTRLKit" / "RemotePairingEndpointOracle.swift"
text = SRC.read_text(encoding="utf-8")

checks = {
    "service_key_interface_aware": all(token in text for token in (
        "struct RemotePairingServiceKey",
        "let interfaceIndex: UInt32",
        "let serviceName: String",
        "let regtype: String",
        "let domain: String",
    )),
    "logical_service_key_interface_free": (
        "private struct RemotePairingLogicalServiceKey: Hashable" in text
        and "private func logicalEvaluationLocked()" in text
        and "RemotePairingLogicalServiceKey(" in text
    ),
    "resolved_material_consistency_guard": all(token in text for token in (
        "private struct RemotePairingResolvedMaterial: Equatable",
        "record.identifier != identifier",
        "record.authTag != authTag",
        "record.port != port",
        "record.wireProtocolVersion != wireProtocolVersion",
    )),
    "canonical_promotion_fresh_generation": (
        "private func promoteAfterCanonicalLossLocked(now: Date)" in text
        and '"CANONICAL_MEMBER_PROMOTED"' in text
        and "allocateGenerationLocked(" in text
    ),
    "browse_remove_not_ignored": (
        "if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0" in text
        and "handleRemove(key, startupToken: startupToken)" in text
        and "DNS_SD_REMOVE" in text
    ),
    "resolve_uses_exact_interface": bool(re.search(
        r"DNSServiceResolve\(\s*&ref,\s*0,\s*key\.interfaceIndex,",
        text,
        re.S,
    )),
    "publisher_instance_per_process": "let publisherInstanceID = UUID().uuidString" in text,
    "monotonic_generation": (
        "private var nextGeneration: UInt64 = 0" in text
        and "nextGeneration &+= 1" in text
        and "generation: generation" in text
    ),
    "valid_invalid_states": (
        "case valid" in text
        and "case invalid" in text
        and '"state": .string(record.state == .valid ? "VALID" : "INVALID")' in text
    ),
    "cache_is_canonical_generation_reference": (
        "private var cachedGeneration: UInt64?" in text
        and "let wasCanonical = cachedGeneration == generation" in text
        and "if wasCanonical { cachedGeneration = nil }" in text
        and "cachedCanonicalObservationLocked(in: evaluation)" in text
    ),
    "material_change_rolls_generation": (
        'record.invalidationReason = "MATERIAL_CHANGE"' in text
        and "let replacement = allocateGenerationLocked(" in text
    ),
    "interface_ambiguity_rolls_generation": (
        '"AMBIGUITY_EPOCH_ENDED"' in text
        and '"MULTIPLE_CURRENT_SERVICES"' in text
    ),
    "publication_identity_fields": all(token in text for token in (
        '"publisher_instance_id"',
        '"generation"',
        '"service_name"',
        '"regtype"',
        '"domain"',
        '"interface_index"',
        '"identifier"',
        '"authTag"',
        '"port"',
        '"wireProtocolVersion"',
        '"discovered_at"',
        '"resolved_at"',
        '"source"',
        '"state"',
        '"invalidated_at"',
        '"invalidation_reason"',
    )),
    "resolve_failure_invalidates": (
        "handleResolveFailure(" in text
        and '"DNS_SD_RESOLVE_METADATA_INCOMPLETE"' in text
        and '"DNS_SD_RESOLVE_FAILED_\\(errorCode)"' in text
    ),
    "no_legacy_ttl_authority": not any(token in text for token in (
        "cachedResult",
        "cacheExpiresAt",
        "cacheTTL",
    )),
    "no_interface_zero_resolve": not bool(re.search(
        r"DNSServiceResolve\(\s*&\w+,\s*0,\s*0,",
        text,
        re.S,
    )),
    "no_interface_name_heuristic": "interface_name" not in text,
}

failed = [name for name, ok in checks.items() if not ok]
for name, ok in checks.items():
    print(f"{name}={'PASS' if ok else 'FAIL'}")
print(f"CHECKS={len(checks)}")
print(f"FAILED={len(failed)}")
if failed:
    print("FAILED_CHECKS=" + ",".join(failed))
    sys.exit(1)
print("RESULT=PASS")
