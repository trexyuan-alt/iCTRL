import Foundation
import dnssd

private struct RemotePairingServiceKey: Hashable {
    let interfaceIndex: UInt32
    let serviceName: String
    let regtype: String
    let domain: String
}

private enum RemotePairingGenerationState {
    case resolving
    case valid
    case invalid
}

private enum RemotePairingObserverState {
    case unestablished
    case starting
    case healthy
    case lost
}

typealias RemotePairingLifecycleHandler = ([String: JSONValue]) -> Void

private struct RemotePairingGeneration {
    let generation: UInt64
    let key: RemotePairingServiceKey?
    let discoveredAt: Date
    var resolvedAt: Date?
    var identifier: String?
    var authTag: String?
    var port: Int?
    var wireProtocolVersion: String?
    var source: String
    var state: RemotePairingGenerationState
    var invalidatedAt: Date?
    var invalidationReason: String?
}

private let remotePairingMultipleDiagnosticLimit = 16

private struct RemotePairingServiceProvenance {
    var lastAddAt: Date?
    var lastResolveSuccessAt: Date?
    var addCount: UInt64
}

fileprivate struct RemotePairingMultipleServiceDiagnosticEntry {
    let generation: UInt64
    let state: String
    let serviceName: String
    let regtype: String
    let domain: String
    let interfaceIndex: UInt32
    let discoveredAt: Date
    let resolvedAt: Date?
    let port: Int?
    let identifier: String?
    let lastAddAt: Date?
    let lastResolveSuccessAt: Date?
    let addCount: UInt64

    func jsonValue() -> JSONValue {
        .object([
            "generation": .int(Int(generation)),
            "state": .string(state),
            "service_name": .string(serviceName),
            "regtype": .string(regtype),
            "domain": .string(domain),
            "interface_index": .int(Int(interfaceIndex)),
            "discovered_at": .string(remotePairingDiagnosticISO(discoveredAt)),
            "resolved_at": resolvedAt.map { .string(remotePairingDiagnosticISO($0)) } ?? .null,
            "port": port.map { .int($0) } ?? .null,
            "identifier": identifier.map { .string($0) } ?? .null,
            "last_add_at": lastAddAt.map { .string(remotePairingDiagnosticISO($0)) } ?? .null,
            "last_resolve_success_at": lastResolveSuccessAt.map {
                .string(remotePairingDiagnosticISO($0))
            } ?? .null,
            "add_count": .int(Int(addCount)),
        ])
    }
}

fileprivate struct RemotePairingMultipleServicesDiagnosticSnapshot {
    let publisherInstanceID: String
    let ambiguityGeneration: UInt64
    let capturedAt: Date
    let publisherEpochStartedAt: Date
    let totalValidCount: Int
    let services: [RemotePairingMultipleServiceDiagnosticEntry]

    func jsonObject() -> [String: JSONValue] {
        [
            "available": .bool(true),
            "publisher_instance_id": .string(publisherInstanceID),
            "ambiguity_generation": .int(Int(ambiguityGeneration)),
            "captured_at": .string(remotePairingDiagnosticISO(capturedAt)),
            "publisher_epoch_started_at": .string(remotePairingDiagnosticISO(publisherEpochStartedAt)),
            "total_valid_count": .int(totalValidCount),
            "captured_count": .int(services.count),
            "truncated": .bool(totalValidCount > services.count),
            "services": .array(services.map { $0.jsonValue() }),
        ]
    }
}

private func remotePairingDiagnosticISO(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private final class RemotePairingBrowseContext {
    let publisher: RemotePairingPublisherState
    let startupToken: UUID

    init(publisher: RemotePairingPublisherState, startupToken: UUID) {
        self.publisher = publisher
        self.startupToken = startupToken
    }
}

private final class RemotePairingResolveContext {
    let publisher: RemotePairingPublisherState
    let key: RemotePairingServiceKey
    let generation: UInt64
    let startupToken: UUID
    let id = UUID()

    init(
        publisher: RemotePairingPublisherState,
        key: RemotePairingServiceKey,
        generation: UInt64,
        startupToken: UUID
    ) {
        self.publisher = publisher
        self.key = key
        self.generation = generation
        self.startupToken = startupToken
    }
}

private struct RemotePairingResolveRegistration {
    let ref: DNSServiceRef
    let context: UnsafeMutableRawPointer
}

fileprivate final class RemotePairingPublisherState {
    let publisherInstanceID = UUID().uuidString
    let publisherEpochStartedAt = Date()
    let queue = DispatchQueue(label: "com.openminis.ictrl.remotepairing-oracle")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()
    private var browseRef: DNSServiceRef?
    private var browseContext: UnsafeMutableRawPointer?
    private var startError: String?
    private var observerState: RemotePairingObserverState = .unestablished
    private var startupToken: UUID?
    private var lifecycleHandler: RemotePairingLifecycleHandler?
    private var nextGeneration: UInt64 = 0
    private var active: [RemotePairingServiceKey: UInt64] = [:]
    private var generations: [UInt64: RemotePairingGeneration] = [:]
    private var serviceProvenance: [RemotePairingServiceKey: RemotePairingServiceProvenance] = [:]
    private var cachedGeneration: UInt64?
    private var resolveRefs: [UUID: RemotePairingResolveRegistration] = [:]
    private var ambiguityGeneration: UInt64?
    private var wasAmbiguous = false

    init(lifecycleHandler: RemotePairingLifecycleHandler? = nil) {
        self.lifecycleHandler = lifecycleHandler
        queue.setSpecific(key: queueKey, value: 1)
    }

    func setLifecycleHandler(_ handler: RemotePairingLifecycleHandler?) {
        lock.lock()
        lifecycleHandler = handler
        lock.unlock()
    }

    private func onAuthorityQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        }
        return queue.sync(execute: body)
    }

    var authorityLost: Bool {
        onAuthorityQueue {
            lock.lock()
            defer { lock.unlock() }
            return observerState == .lost
        }
    }

    private func emit(_ publication: [String: JSONValue]?) {
        guard let publication else { return }
        lock.lock()
        let handler = lifecycleHandler
        lock.unlock()
        handler?(publication)
    }

    private func releaseBrowseContextLater(_ context: UnsafeMutableRawPointer) {
        queue.async {
            Unmanaged<RemotePairingBrowseContext>.fromOpaque(context).release()
        }
    }

    private func releaseResolveContextLater(_ context: UnsafeMutableRawPointer) {
        queue.async {
            Unmanaged<RemotePairingResolveContext>.fromOpaque(context).release()
        }
    }

    func startIfNeeded() {
        let token = UUID()
        lock.lock()
        guard observerState == .unestablished else {
            lock.unlock()
            return
        }
        observerState = .starting
        startupToken = token
        startError = nil
        lock.unlock()

        let callbackContext = RemotePairingBrowseContext(
            publisher: self,
            startupToken: token
        )
        let opaque = Unmanaged.passRetained(callbackContext).toOpaque()
        var ref: DNSServiceRef?
        let error = DNSServiceBrowse(
            &ref, 0, 0,
            "_remotepairing._tcp", "local.",
            remotePairingBrowseCallback, opaque
        )
        guard error == kDNSServiceErr_NoError, let ref else {
            Unmanaged<RemotePairingBrowseContext>.fromOpaque(opaque).release()
            markLost(reason: "DNS_SD_BROWSE_START_FAILED_\(error)")
            return
        }
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(ref)
            Unmanaged<RemotePairingBrowseContext>.fromOpaque(opaque).release()
            markLost(reason: "DNS_SD_BROWSE_QUEUE_FAILED")
            return
        }

        let stillCurrent = RemotePairingEndpointOracle.isCurrentPublisher(self)
        lock.lock()
        guard stillCurrent,
              observerState == .starting,
              startupToken == token else {
            lock.unlock()
            DNSServiceRefDeallocate(ref)
            releaseBrowseContextLater(opaque)
            return
        }
        browseRef = ref
        browseContext = opaque
        startError = nil
        observerState = .healthy
        lock.unlock()
    }

    func markLost(reason: String) {
        onAuthorityQueue {
            var ref: DNSServiceRef?
            var callbackContext: UnsafeMutableRawPointer?
            var pendingResolveRefs: [RemotePairingResolveRegistration] = []
            var publication: [String: JSONValue]?
            lock.lock()
            guard observerState != .lost else {
                lock.unlock()
                return
            }
            observerState = .lost
            startupToken = nil
            startError = reason
            ref = browseRef
            browseRef = nil
            callbackContext = browseContext
            browseContext = nil
            pendingResolveRefs = Array(resolveRefs.values)
            resolveRefs.removeAll()
            publication = publisherUnavailableLocked(reason: reason)
            lock.unlock()
            if let ref { DNSServiceRefDeallocate(ref) }
            pendingResolveRefs.forEach { DNSServiceRefDeallocate($0.ref) }
            if let callbackContext {
                releaseBrowseContextLater(callbackContext)
            }
            pendingResolveRefs.forEach { releaseResolveContextLater($0.context) }
            emit(publication)
        }
    }

    func handleObserverFatal(_ errorCode: DNSServiceErrorType) {
        markLost(reason: "DNS_SD_BROWSE_RUNTIME_FAILED_\(errorCode)")
    }

    private func allocateGenerationLocked(
        key: RemotePairingServiceKey?,
        discoveredAt: Date,
        source: String,
        state: RemotePairingGenerationState
    ) -> UInt64 {
        nextGeneration &+= 1
        if nextGeneration == 0 { nextGeneration = 1 }
        let generation = nextGeneration
        generations[generation] = RemotePairingGeneration(
            generation: generation,
            key: key,
            discoveredAt: discoveredAt,
            resolvedAt: nil,
            identifier: nil,
            authTag: nil,
            port: nil,
            wireProtocolVersion: nil,
            source: source,
            state: state,
            invalidatedAt: nil,
            invalidationReason: nil
        )
        return generation
    }

    private func acceptsCallback(startupToken token: UUID) -> Bool {
        guard RemotePairingEndpointOracle.isCurrentPublisher(self) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return observerState == .healthy &&
            startupToken == token &&
            browseRef != nil
    }

    func handleBrowse(
        flags: DNSServiceFlags,
        interfaceIndex: UInt32,
        serviceName: String,
        regtype: String,
        domain: String,
        startupToken: UUID
    ) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        let key = RemotePairingServiceKey(
            interfaceIndex: interfaceIndex,
            serviceName: serviceName,
            regtype: regtype,
            domain: domain
        )
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
            handleAdd(key, startupToken: startupToken)
        } else {
            handleRemove(key, startupToken: startupToken)
        }
    }

    private func handleAdd(_ key: RemotePairingServiceKey, startupToken: UUID) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        let now = Date()
        let generation: UInt64
        lock.lock()
        if var provenance = serviceProvenance[key] {
            provenance.lastAddAt = now
            if provenance.addCount < UInt64.max {
                provenance.addCount += 1
            }
            serviceProvenance[key] = provenance
        } else {
            serviceProvenance[key] = RemotePairingServiceProvenance(
                lastAddAt: now,
                lastResolveSuccessAt: nil,
                addCount: 1
            )
        }
        if let existing = active[key],
           let record = generations[existing],
           record.state != .invalid {
            generation = existing
        } else {
            generation = allocateGenerationLocked(
                key: key, discoveredAt: Date(), source: "NEW_RESOLVE", state: .resolving
            )
            active[key] = generation
        }
        lock.unlock()
        startResolve(key: key, generation: generation, startupToken: startupToken)
    }

    private func startResolve(key: RemotePairingServiceKey, generation: UInt64, startupToken: UUID) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        let resolveContext = RemotePairingResolveContext(
            publisher: self,
            key: key,
            generation: generation,
            startupToken: startupToken
        )
        let opaque = Unmanaged.passRetained(resolveContext).toOpaque()
        var ref: DNSServiceRef?
        let error = DNSServiceResolve(
            &ref, 0, key.interfaceIndex,
            key.serviceName, key.regtype, key.domain,
            remotePairingResolveCallback, opaque
        )
        guard error == kDNSServiceErr_NoError, let ref else {
            Unmanaged<RemotePairingResolveContext>.fromOpaque(opaque).release()
            invalidate(
                key: key,
                generation: generation,
                startupToken: startupToken,
                reason: "DNS_SD_RESOLVE_START_FAILED"
            )
            return
        }
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(ref)
            Unmanaged<RemotePairingResolveContext>.fromOpaque(opaque).release()
            invalidate(
                key: key,
                generation: generation,
                startupToken: startupToken,
                reason: "DNS_SD_RESOLVE_QUEUE_FAILED"
            )
            return
        }
        guard acceptsCallback(startupToken: startupToken) else {
            DNSServiceRefDeallocate(ref)
            releaseResolveContextLater(opaque)
            return
        }
        lock.lock()
        resolveRefs[resolveContext.id] = RemotePairingResolveRegistration(
            ref: ref,
            context: opaque
        )
        lock.unlock()
    }

    func finishResolve(id: UUID) {
        lock.lock()
        let registration = resolveRefs.removeValue(forKey: id)
        lock.unlock()
        if let registration {
            DNSServiceRefDeallocate(registration.ref)
            Unmanaged<RemotePairingResolveContext>.fromOpaque(registration.context).release()
        }
    }

    func handleResolveFailure(
        key: RemotePairingServiceKey,
        generation: UInt64,
        startupToken: UUID,
        reason: String
    ) {
        invalidate(
            key: key,
            generation: generation,
            startupToken: startupToken,
            reason: reason
        )
    }

    func handleResolved(
        key: RemotePairingServiceKey,
        generation: UInt64,
        startupToken: UUID,
        identifier: String,
        authTag: String,
        port: Int,
        wireProtocolVersion: String?
    ) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        let now = Date()
        var publications: [[String: JSONValue]] = []
        lock.lock()
        guard observerState == .healthy,
              self.startupToken == startupToken,
              active[key] == generation, var record = generations[generation],
              record.state != .invalid else {
            lock.unlock()
            return
        }
        if var provenance = serviceProvenance[key] {
            provenance.lastResolveSuccessAt = now
            serviceProvenance[key] = provenance
        } else {
            serviceProvenance[key] = RemotePairingServiceProvenance(
                lastAddAt: nil,
                lastResolveSuccessAt: now,
                addCount: 0
            )
        }

        if record.state == .valid {
            let materialChanged =
                record.identifier != identifier ||
                record.authTag != authTag ||
                record.port != port ||
                record.wireProtocolVersion != wireProtocolVersion
            guard materialChanged else {
                lock.unlock()
                return
            }

            record.state = .invalid
            record.invalidatedAt = now
            record.invalidationReason = "MATERIAL_CHANGE"
            generations[generation] = record
            if cachedGeneration == generation { cachedGeneration = nil }
            publications.append(publicationLocked(record))

            let replacement = allocateGenerationLocked(
                key: key, discoveredAt: now, source: "NEW_RESOLVE", state: .valid
            )
            active[key] = replacement
            var next = generations[replacement]!
            next.resolvedAt = now
            next.identifier = identifier
            next.authTag = authTag
            next.port = port
            next.wireProtocolVersion = wireProtocolVersion
            generations[replacement] = next
            cachedGeneration = replacement
            let validInventory = validDiagnosticInventoryLocked()
            if validInventory.totalCount > 1 {
                wasAmbiguous = true
                let ambiguity = allocateGenerationLocked(
                    key: nil, discoveredAt: now, source: "PUBLISHER_STATE", state: .invalid
                )
                var ambiguityRecord = generations[ambiguity]!
                ambiguityRecord.invalidatedAt = now
                ambiguityRecord.invalidationReason = "MULTIPLE_CURRENT_SERVICES"
                generations[ambiguity] = ambiguityRecord
                ambiguityGeneration = ambiguity
                cachedGeneration = nil
                captureMultipleServicesDiagnosticLocked(
                    entries: validInventory.captured,
                    totalValidCount: validInventory.totalCount,
                    ambiguityGeneration: ambiguity,
                    capturedAt: now
                )
                publications.append(publicationLocked(ambiguityRecord))
            } else {
                publications.append(publicationLocked(next))
            }
            lock.unlock()
            publications.forEach { emit($0) }
            return
        }

        record.state = .valid
        record.resolvedAt = now
        record.identifier = identifier
        record.authTag = authTag
        record.port = port
        record.wireProtocolVersion = wireProtocolVersion
        generations[generation] = record
        cachedGeneration = generation
        let validInventory = validDiagnosticInventoryLocked()
        if validInventory.totalCount > 1 {
            wasAmbiguous = true
            let ambiguity = allocateGenerationLocked(
                key: nil, discoveredAt: now, source: "PUBLISHER_STATE", state: .invalid
            )
            var ambiguityRecord = generations[ambiguity]!
            ambiguityRecord.invalidatedAt = now
            ambiguityRecord.invalidationReason = "MULTIPLE_CURRENT_SERVICES"
            generations[ambiguity] = ambiguityRecord
            ambiguityGeneration = ambiguity
            cachedGeneration = nil
            captureMultipleServicesDiagnosticLocked(
                entries: validInventory.captured,
                totalValidCount: validInventory.totalCount,
                ambiguityGeneration: ambiguity,
                capturedAt: now
            )
            publications.append(publicationLocked(ambiguityRecord))
        } else {
            publications.append(publicationLocked(record))
        }
        lock.unlock()
        publications.forEach { emit($0) }
    }

    private func invalidate(
        key: RemotePairingServiceKey,
        generation: UInt64,
        startupToken: UUID,
        reason: String
    ) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        lock.lock()
        guard self.startupToken == startupToken,
              active[key] == generation,
              var record = generations[generation] else {
            lock.unlock()
            return
        }
        record.state = .invalid
        record.invalidatedAt = Date()
        record.invalidationReason = reason
        generations[generation] = record
        active.removeValue(forKey: key)
        if cachedGeneration == generation { cachedGeneration = nil }
        let hasOtherValid = active.values.contains { generations[$0]?.state == .valid }
        let publication = hasOtherValid ? nil : publicationLocked(record)
        lock.unlock()
        emit(publication)
    }

    private func handleRemove(_ key: RemotePairingServiceKey, startupToken: UUID) {
        guard acceptsCallback(startupToken: startupToken) else { return }
        let now = Date()
        var publications: [[String: JSONValue]] = []
        lock.lock()
        guard self.startupToken == startupToken,
              let generation = active.removeValue(forKey: key),
              var record = generations[generation] else {
            lock.unlock()
            return
        }
        record.state = .invalid
        record.invalidatedAt = now
        record.invalidationReason = "DNS_SD_REMOVE"
        generations[generation] = record
        if cachedGeneration == generation { cachedGeneration = nil }
        publications.append(publicationLocked(record))

        let remainingValid = active.compactMap { pair -> (RemotePairingServiceKey, UInt64, RemotePairingGeneration)? in
            guard let candidate = generations[pair.value], candidate.state == .valid else { return nil }
            return (pair.key, pair.value, candidate)
        }
        if wasAmbiguous && remainingValid.count == 1 {
            let (remainingKey, oldGeneration, oldRecord) = remainingValid[0]
            var invalidOld = oldRecord
            invalidOld.state = .invalid
            invalidOld.invalidatedAt = now
            invalidOld.invalidationReason = "AMBIGUITY_EPOCH_ENDED"
            generations[oldGeneration] = invalidOld
            publications.append(publicationLocked(invalidOld))

            let replacement = allocateGenerationLocked(
                key: remainingKey, discoveredAt: now, source: "NEW_RESOLVE", state: .valid
            )
            var next = generations[replacement]!
            next.resolvedAt = now
            next.identifier = oldRecord.identifier
            next.authTag = oldRecord.authTag
            next.port = oldRecord.port
            next.wireProtocolVersion = oldRecord.wireProtocolVersion
            generations[replacement] = next
            active[remainingKey] = replacement
            cachedGeneration = replacement
            publications.append(publicationLocked(next))
            wasAmbiguous = false
            ambiguityGeneration = nil
        } else if remainingValid.isEmpty {
            wasAmbiguous = false
            ambiguityGeneration = nil
        }
        lock.unlock()
        publications.forEach { emit($0) }
    }

    private func diagnosticEntryLess(
        _ lhs: RemotePairingMultipleServiceDiagnosticEntry,
        _ rhs: RemotePairingMultipleServiceDiagnosticEntry
    ) -> Bool {
        if lhs.generation != rhs.generation { return lhs.generation < rhs.generation }
        if lhs.interfaceIndex != rhs.interfaceIndex { return lhs.interfaceIndex < rhs.interfaceIndex }
        if lhs.serviceName != rhs.serviceName { return lhs.serviceName < rhs.serviceName }
        if lhs.regtype != rhs.regtype { return lhs.regtype < rhs.regtype }
        return lhs.domain < rhs.domain
    }

    private func validDiagnosticInventoryLocked() -> (
        totalCount: Int,
        captured: [RemotePairingMultipleServiceDiagnosticEntry]
    ) {
        var totalCount = 0
        var captured: [RemotePairingMultipleServiceDiagnosticEntry] = []
        for pair in active {
            guard let record = generations[pair.value], record.state == .valid else { continue }
            totalCount += 1
            let provenance = serviceProvenance[pair.key]
            let entry = RemotePairingMultipleServiceDiagnosticEntry(
                generation: record.generation,
                state: "VALID",
                serviceName: pair.key.serviceName,
                regtype: pair.key.regtype,
                domain: pair.key.domain,
                interfaceIndex: pair.key.interfaceIndex,
                discoveredAt: record.discoveredAt,
                resolvedAt: record.resolvedAt,
                port: record.port,
                identifier: record.identifier,
                lastAddAt: provenance?.lastAddAt,
                lastResolveSuccessAt: provenance?.lastResolveSuccessAt,
                addCount: provenance?.addCount ?? 0
            )
            captured.append(entry)
            captured.sort(by: diagnosticEntryLess)
            if captured.count > remotePairingMultipleDiagnosticLimit {
                captured.removeLast()
            }
        }
        return (totalCount, captured)
    }

    private func captureMultipleServicesDiagnosticLocked(
        entries: [RemotePairingMultipleServiceDiagnosticEntry],
        totalValidCount: Int,
        ambiguityGeneration: UInt64,
        capturedAt: Date
    ) {
        let snapshot = RemotePairingMultipleServicesDiagnosticSnapshot(
            publisherInstanceID: publisherInstanceID,
            ambiguityGeneration: ambiguityGeneration,
            capturedAt: capturedAt,
            publisherEpochStartedAt: publisherEpochStartedAt,
            totalValidCount: totalValidCount,
            services: entries
        )
        RemotePairingEndpointOracle.retainMultipleServicesDiagnostic(snapshot)
    }

    private func ensureMultipleServicesDiagnosticLocked(
        entries: [RemotePairingMultipleServiceDiagnosticEntry],
        totalValidCount: Int,
        ambiguityGeneration: UInt64,
        capturedAt: Date
    ) {
        guard !RemotePairingEndpointOracle.hasMultipleServicesDiagnostic(
            publisherInstanceID: publisherInstanceID,
            ambiguityGeneration: ambiguityGeneration
        ) else {
            return
        }
        captureMultipleServicesDiagnosticLocked(
            entries: entries,
            totalValidCount: totalValidCount,
            ambiguityGeneration: ambiguityGeneration,
            capturedAt: capturedAt
        )
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func publicationLocked(_ record: RemotePairingGeneration) -> [String: JSONValue] {
        var output: [String: JSONValue] = [
            "publisher_instance_id": .string(publisherInstanceID),
            "generation": .int(Int(record.generation)),
            "state": .string(record.state == .valid ? "VALID" : "INVALID"),
            "source": .string(record.source),
            "discovered_at": .string(iso(record.discoveredAt)),
            "service_type": .string("_remotepairing._tcp.local."),
        ]
        if let key = record.key {
            output["service_name"] = .string(key.serviceName)
            output["regtype"] = .string(key.regtype)
            output["domain"] = .string(key.domain)
            output["interface_index"] = .int(Int(key.interfaceIndex))
        }
        if let identifier = record.identifier { output["identifier"] = .string(identifier) }
        if let authTag = record.authTag { output["authTag"] = .string(authTag) }
        if let port = record.port { output["port"] = .int(port) }
        if let wire = record.wireProtocolVersion, !wire.isEmpty {
            output["wireProtocolVersion"] = .string(wire)
        }
        if let resolvedAt = record.resolvedAt {
            output["resolved_at"] = .string(iso(resolvedAt))
        }
        if let invalidatedAt = record.invalidatedAt {
            output["invalidated_at"] = .string(iso(invalidatedAt))
        }
        if let reason = record.invalidationReason {
            output["invalidation_reason"] = .string(reason)
        }
        return output
    }

    private func publisherUnavailableLocked(reason: String) -> [String: JSONValue] {
        let now = Date()
        return [
            "publisher_instance_id": .string(publisherInstanceID),
            "generation": .int(0),
            "state": .string("INVALID"),
            "source": .string("PUBLISHER_STATE"),
            "service_type": .string("_remotepairing._tcp.local."),
            "invalidated_at": .string(iso(now)),
            "invalidation_reason": .string(reason),
        ]
    }

    func currentPublication() -> [String: JSONValue]? {
        lock.lock()
        defer { lock.unlock() }

        switch observerState {
        case .unestablished, .starting:
            return nil
        case .lost:
            return publisherUnavailableLocked(reason: startError ?? "PUBLISHER_AUTHORITY_LOST")
        case .healthy:
            break
        }

        if let error = startError {
            return publisherUnavailableLocked(reason: error)
        }

        if let cached = cachedGeneration,
           let record = generations[cached],
           record.state == .valid,
           active.values.contains(cached) {
            let validCount = active.values.filter {
                generations[$0]?.state == .valid
            }.count
            if validCount == 1 {
                return publicationLocked(record)
            }
        }

        let validInventory = validDiagnosticInventoryLocked()
        if validInventory.totalCount == 1,
           let generation = validInventory.captured.first?.generation,
           let record = generations[generation] {
            cachedGeneration = record.generation
            return publicationLocked(record)
        }
        if validInventory.totalCount > 1 {
            wasAmbiguous = true
            if let generation = ambiguityGeneration,
               let record = generations[generation] {
                ensureMultipleServicesDiagnosticLocked(
                    entries: validInventory.captured,
                    totalValidCount: validInventory.totalCount,
                    ambiguityGeneration: generation,
                    capturedAt: Date()
                )
                return publicationLocked(record)
            }
            let now = Date()
            let generation = allocateGenerationLocked(
                key: nil, discoveredAt: now, source: "PUBLISHER_STATE", state: .invalid
            )
            var record = generations[generation]!
            record.invalidatedAt = now
            record.invalidationReason = "MULTIPLE_CURRENT_SERVICES"
            generations[generation] = record
            ambiguityGeneration = generation
            cachedGeneration = nil
            captureMultipleServicesDiagnosticLocked(
                entries: validInventory.captured,
                totalValidCount: validInventory.totalCount,
                ambiguityGeneration: generation,
                capturedAt: now
            )
            return publicationLocked(record)
        }

        let resolving = active.values.contains {
            generations[$0]?.state == .resolving
        }
        if resolving { return nil }

        if let latest = generations.keys.sorted().last,
           let record = generations[latest],
           record.state == .invalid {
            return publicationLocked(record)
        }
        return publisherUnavailableLocked(reason: "NO_SERVICE_VISIBLE")
    }

    func authorityProof(
        nonce: String,
        expectedPublisher: String,
        expectedGeneration: UInt64
    ) -> [String: JSONValue] {
        onAuthorityQueue {
            _ = expectedPublisher
            lock.lock()
            defer { lock.unlock() }

            let observerHealthy = observerState == .healthy && browseRef != nil
            var currentGeneration: UInt64 = 0
            var generationState = "INVALID"
            if observerHealthy {
                let valid = active.values.compactMap { generation -> UInt64? in
                    guard generations[generation]?.state == .valid else { return nil }
                    return generation
                }
                if valid.count == 1, let only = valid.first {
                    currentGeneration = only
                    generationState = "VALID"
                } else if valid.count > 1 {
                    currentGeneration = valid.max() ?? 0
                    generationState = "INVALID"
                } else if let record = generations[expectedGeneration] {
                    currentGeneration = expectedGeneration
                    generationState = record.state == .valid ? "VALID" : "INVALID"
                } else if let latest = generations.keys.max(), let record = generations[latest] {
                    currentGeneration = latest
                    generationState = record.state == .valid ? "VALID" : "INVALID"
                }
            } else if let record = generations[expectedGeneration] {
                currentGeneration = expectedGeneration
                generationState = record.state == .valid ? "VALID" : "INVALID"
            }

            return [
                "nonce": .string(nonce),
                "publisher_instance_id": .string(publisherInstanceID),
                "observer_state": .string(observerHealthy ? "HEALTHY" : "LOST"),
                "current_generation": .int(Int(currentGeneration)),
                "generation_state": .string(generationState),
            ]
        }
    }
}

private func remotePairingBrowseCallback(
    _ sdRef: DNSServiceRef?,
    _ flags: DNSServiceFlags,
    _ interfaceIndex: UInt32,
    _ errorCode: DNSServiceErrorType,
    _ serviceName: UnsafePointer<CChar>?,
    _ regtype: UnsafePointer<CChar>?,
    _ replyDomain: UnsafePointer<CChar>?,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let browseContext = Unmanaged<RemotePairingBrowseContext>.fromOpaque(context).takeUnretainedValue()
    withExtendedLifetime(browseContext) {
        let publisher = browseContext.publisher
        guard errorCode == kDNSServiceErr_NoError else {
            publisher.handleObserverFatal(errorCode)
            return
        }
        guard let serviceName, let regtype, let replyDomain else {
            publisher.markLost(reason: "DNS_SD_BROWSE_RUNTIME_METADATA_INVALID")
            return
        }
        publisher.handleBrowse(
            flags: flags,
            interfaceIndex: interfaceIndex,
            serviceName: String(cString: serviceName),
            regtype: String(cString: regtype),
            domain: String(cString: replyDomain),
            startupToken: browseContext.startupToken
        )
    }
}

private func parseRemotePairingTXT(_ data: Data) -> [String: String] {
    let bytes = [UInt8](data)
    var index = 0
    var out: [String: String] = [:]
    while index < bytes.count {
        let length = Int(bytes[index])
        index += 1
        guard length > 0, index + length <= bytes.count else { break }
        let entry = Array(bytes[index..<(index + length)])
        index += length
        guard let text = String(bytes: entry, encoding: .utf8) else { continue }
        if let split = text.firstIndex(of: "=") {
            let key = String(text[..<split])
            let value = String(text[text.index(after: split)...])
            if !key.isEmpty { out[key] = value }
        } else if !text.isEmpty {
            out[text] = ""
        }
    }
    return out
}

private func remotePairingResolveCallback(
    _ sdRef: DNSServiceRef?,
    _ flags: DNSServiceFlags,
    _ interfaceIndex: UInt32,
    _ errorCode: DNSServiceErrorType,
    _ fullname: UnsafePointer<CChar>?,
    _ hosttarget: UnsafePointer<CChar>?,
    _ port: UInt16,
    _ txtLen: UInt16,
    _ txtRecord: UnsafePointer<UInt8>?,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let resolveContext = Unmanaged<RemotePairingResolveContext>.fromOpaque(context).takeUnretainedValue()
    withExtendedLifetime(resolveContext) {
        defer { resolveContext.publisher.finishResolve(id: resolveContext.id) }

        guard errorCode == kDNSServiceErr_NoError else {
            resolveContext.publisher.handleResolveFailure(
                key: resolveContext.key,
                generation: resolveContext.generation,
                startupToken: resolveContext.startupToken,
                reason: "DNS_SD_RESOLVE_FAILED_\(errorCode)"
            )
            return
        }
        var fields: [String: String] = [:]
        if let txtRecord, txtLen > 0 {
            fields = parseRemotePairingTXT(Data(bytes: txtRecord, count: Int(txtLen)))
        }
        guard let identifier = fields["identifier"], !identifier.isEmpty,
              let authTag = fields["authTag"], !authTag.isEmpty else {
            resolveContext.publisher.handleResolveFailure(
                key: resolveContext.key,
                generation: resolveContext.generation,
                startupToken: resolveContext.startupToken,
                reason: "DNS_SD_RESOLVE_METADATA_INCOMPLETE"
            )
            return
        }

        resolveContext.publisher.handleResolved(
            key: resolveContext.key,
            generation: resolveContext.generation,
            startupToken: resolveContext.startupToken,
            identifier: identifier,
            authTag: authTag,
            port: Int(UInt16(bigEndian: port)),
            wireProtocolVersion: fields["wireProtocolVersion"]
        )
    }
}

/// Process-lifetime read-only Bonjour publisher for this device's RemotePairing
/// TCP listener. Service truth is generation-scoped: REMOVE/replacement can
/// invalidate a generation immediately and a cache can never resurrect it.
enum RemotePairingEndpointOracle {
    private static let publisherLock = NSLock()
    private static var lifecycleHandler: RemotePairingLifecycleHandler?
    private static var publisher = RemotePairingPublisherState()
    private static let resolveLock = NSLock()
    private static let multipleServicesDiagnosticLock = NSLock()
    private static var latestMultipleServicesDiagnostic: RemotePairingMultipleServicesDiagnosticSnapshot?

    fileprivate static func retainMultipleServicesDiagnostic(
        _ snapshot: RemotePairingMultipleServicesDiagnosticSnapshot
    ) {
        multipleServicesDiagnosticLock.lock()
        latestMultipleServicesDiagnostic = snapshot
        multipleServicesDiagnosticLock.unlock()
    }

    fileprivate static func hasMultipleServicesDiagnostic(
        publisherInstanceID: String,
        ambiguityGeneration: UInt64
    ) -> Bool {
        multipleServicesDiagnosticLock.lock()
        defer { multipleServicesDiagnosticLock.unlock() }
        return latestMultipleServicesDiagnostic?.publisherInstanceID == publisherInstanceID &&
            latestMultipleServicesDiagnostic?.ambiguityGeneration == ambiguityGeneration
    }

    static func multipleServicesDiagnostic() -> [String: JSONValue] {
        multipleServicesDiagnosticLock.lock()
        let snapshot = latestMultipleServicesDiagnostic
        multipleServicesDiagnosticLock.unlock()
        return snapshot?.jsonObject() ?? ["available": .bool(false)]
    }

    static func setLifecyclePublicationHandler(_ handler: RemotePairingLifecycleHandler?) {
        publisherLock.lock()
        lifecycleHandler = handler
        let current = publisher
        publisherLock.unlock()
        current.setLifecycleHandler(handler)
    }

    fileprivate static func isCurrentPublisher(_ candidate: RemotePairingPublisherState) -> Bool {
        publisherLock.lock()
        defer { publisherLock.unlock() }
        return publisher === candidate
    }

    private static func currentPublisher() -> RemotePairingPublisherState {
        publisherLock.lock()
        let current = publisher
        let handler = lifecycleHandler
        publisherLock.unlock()

        guard current.authorityLost else { return current }

        publisherLock.lock()
        defer { publisherLock.unlock() }
        if publisher === current {
            publisher = RemotePairingPublisherState(lifecycleHandler: handler)
        }
        return publisher
    }

    private static func publisherSnapshot() -> RemotePairingPublisherState {
        publisherLock.lock()
        defer { publisherLock.unlock() }
        return publisher
    }

    static func applicationBecameActive() {
        currentPublisher().startIfNeeded()
    }

    static func applicationBecameInactive() {
        publisherSnapshot().markLost(reason: "APPLICATION_INACTIVE")
    }

    static func shutdownObserver(reason: String = "OBSERVER_SHUTDOWN") {
        publisherSnapshot().markLost(reason: reason)
    }

    static func authorityProof(
        nonce: String,
        expectedPublisher: String,
        expectedGeneration: UInt64
    ) -> [String: JSONValue] {
        publisherSnapshot().authorityProof(
            nonce: nonce,
            expectedPublisher: expectedPublisher,
            expectedGeneration: expectedGeneration
        )
    }

    static func resolve() -> ([String: JSONValue]?, JSONRPCError?) {
        resolveLock.lock()
        defer { resolveLock.unlock() }

        let publisher = currentPublisher()
        publisher.startIfNeeded()

        // Give the process-lifetime browse/resolve pipeline one bounded chance to
        // produce its current publication. This is observation only: no TCP1,
        // pairing, PREWARM, retry, or control mutation occurs.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let publication = publisher.currentPublication() {
                return (publication, nil)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        // An unresolved generation is not admissible endpoint truth.
        return ([
            "publisher_instance_id": .string(publisher.publisherInstanceID),
            "generation": .int(0),
            "state": .string("INVALID"),
            "source": .string("PUBLISHER_STATE"),
            "service_type": .string("_remotepairing._tcp.local."),
            "invalidated_at": .string(ISO8601DateFormatter().string(from: Date())),
            "invalidation_reason": .string("RESOLVE_PENDING_TIMEOUT"),
        ], nil)
    }
}
