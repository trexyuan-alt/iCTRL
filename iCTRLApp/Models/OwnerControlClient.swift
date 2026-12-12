import Foundation

enum OwnerControlClientError: LocalizedError {
    case configurationUnavailable
    case endpointInvalid
    case transportFailed
    case rejected
    case provisioningFailed

    var errorDescription: String? {
        switch self {
        case .configurationUnavailable:
            return "Owner control credential is not provisioned."
        case .endpointInvalid:
            return "RemotePairing endpoint snapshot is invalid."
        case .transportFailed:
            return "Owner control OOB request failed."
        case .rejected:
            return "Owner control OOB request was rejected."
        case .provisioningFailed:
            return "Owner control credential provisioning failed."
        }
    }
}

struct OwnerControlCredential: Codable {
    let baseURL: String
    let identity: String
    let token: String
    let createdAt: Date
}

enum OwnerControlCredentialStore {
    static let account = "owner-control-v2"

    static func load() -> OwnerControlCredential? {
        guard let data = KeychainStore.load(account: account) else { return nil }
        return try? JSONDecoder().decode(OwnerControlCredential.self, from: data)
    }

    @discardableResult
    static func ensure(baseURL raw: String) throws -> OwnerControlCredential {
        guard let url = URL(string: raw),
              url.scheme == "https",
              url.host != nil,
              url.user == nil,
              url.query == nil,
              url.fragment == nil else {
            throw OwnerControlClientError.provisioningFailed
        }
        let normalized = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let existing = load(),
           existing.baseURL == normalized,
           !existing.identity.isEmpty,
           existing.token.count == 64 {
            return existing
        }
        return try rotate(baseURL: normalized)
    }

    @discardableResult
    static func rotate(baseURL raw: String) throws -> OwnerControlCredential {
        guard let url = URL(string: raw),
              url.scheme == "https",
              url.host != nil,
              url.user == nil,
              url.query == nil,
              url.fragment == nil else {
            throw OwnerControlClientError.provisioningFailed
        }
        guard let secret = SecureEnvelope.randomBytes(32) else {
            throw OwnerControlClientError.provisioningFailed
        }
        let credential = OwnerControlCredential(
            baseURL: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
            identity: "ictrl-owner-" + UUID().uuidString.lowercased(),
            token: secret.hexString,
            createdAt: Date()
        )
        guard let data = try? JSONEncoder().encode(credential) else {
            throw OwnerControlClientError.provisioningFailed
        }
        KeychainStore.save(data, account: account)
        guard let verified = load(),
              verified.identity == credential.identity,
              verified.token == credential.token,
              verified.baseURL == credential.baseURL else {
            KeychainStore.clear(account: account)
            throw OwnerControlClientError.provisioningFailed
        }
        return credential
    }

    static func clear() {
        KeychainStore.clear(account: account)
    }
}

enum OwnerServiceAction: String {
    case start
    case stop
}

// Background V2: direct Companion-to-Observation authority transport.
final class OwnerControlClient {
    private let credential: OwnerControlCredential
    private let session: URLSession

    init(credential: OwnerControlCredential, session: URLSession? = nil) {
        self.credential = credential
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 5
            cfg.timeoutIntervalForResource = 7
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    static func fromKeychain() -> OwnerControlClient? {
        guard let credential = OwnerControlCredentialStore.load() else { return nil }
        return OwnerControlClient(credential: credential)
    }

    func arm(expectedAuthorityEpoch: UInt64, completion: @escaping (Result<Void, Error>) -> Void) {
        send(endpoint: "authority", payload: [
            "backend_identity": credential.identity,
            "action": "arm",
            "expected_authority_epoch": expectedAuthorityEpoch,
        ], completion: completion)
    }

    func off(completion: @escaping (Result<Void, Error>) -> Void) {
        send(endpoint: "authority", payload: [
            "backend_identity": credential.identity,
            "action": "off",
        ], completion: completion)
    }

    func service(_ action: OwnerServiceAction, completion: @escaping (Result<Void, Error>) -> Void) {
        send(endpoint: "service", payload: [
            "backend_identity": credential.identity,
            "action": action.rawValue,
        ], completion: completion)
    }

    /// Best-effort lifecycle publication for RemotePairing endpoint truth.
    /// Delivery failure is intentionally terminal for this one publication:
    /// admission safety comes from the later request-scoped authority proof.
    func publishRemotePairingLifecycle(_ publication: [String: JSONValue]) {
        let allowed = [
            "publisher_instance_id", "generation", "state",
            "service_name", "regtype", "domain", "interface_index",
            "port", "identifier", "authTag", "wireProtocolVersion",
            "discovered_at", "resolved_at", "source",
            "invalidated_at", "invalidation_reason",
        ]
        var payload: [String: Any] = ["backend_identity": credential.identity]
        for key in allowed {
            if let value = publication[key] {
                payload[key] = value.toAny()
            }
        }
        send(endpoint: "publisher", payload: payload) { _ in
            // One attempt only. Never retry, refresh, wake, or alter Owner authority.
        }
    }

    func status(completion: @escaping (Result<OwnerAuthorityStatus, Error>) -> Void) {
        guard let base = URL(string: credential.baseURL) else {
            completion(.failure(OwnerControlClientError.configurationUnavailable))
            return
        }
        let url = base
            .appendingPathComponent("owner")
            .appendingPathComponent("v1")
            .appendingPathComponent("authority")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.identity, forHTTPHeaderField: "X-Owner-Identity")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        session.dataTask(with: request) { data, response, error in
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  let data,
                  http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["ok"] as? Bool == true,
                  let ownerArmed = obj["owner_armed"] as? Bool,
                  let authorityEpochNumber = obj["authority_epoch"] as? NSNumber,
                  let armedGenerationNumber = obj["armed_generation"] as? NSNumber,
                  let absoluteExpiresAt = obj["absolute_expires_at"] as? String,
                  let controlState = obj["control_state"] as? String,
                  let generationNumber = obj["control_generation"] as? NSNumber else {
                completion(.failure(error == nil ? OwnerControlClientError.rejected : OwnerControlClientError.transportFailed))
                return
            }
            let generation = generationNumber.uint64Value
            let authorityEpoch = authorityEpochNumber.uint64Value
            let armedGeneration = armedGenerationNumber.uint64Value
            guard generation > 0,
                  controlState == "RUNNING" || controlState == "STOPPED" else {
                completion(.failure(OwnerControlClientError.rejected))
                return
            }
            completion(.success(OwnerAuthorityStatus(
                ownerArmed: ownerArmed,
                authorityEpoch: authorityEpoch,
                armedGeneration: armedGeneration,
                absoluteExpiresAt: absoluteExpiresAt,
                controlState: controlState,
                controlGeneration: generation
            )))
        }.resume()
    }

    private func send(endpoint: String, payload: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
        guard let base = URL(string: credential.baseURL) else {
            completion(.failure(OwnerControlClientError.configurationUnavailable))
            return
        }
        let url = base
            .appendingPathComponent("owner")
            .appendingPathComponent("v1")
            .appendingPathComponent(endpoint)
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion(.failure(OwnerControlClientError.transportFailed))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        session.dataTask(with: request) { data, response, error in
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  let data,
                  http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["ok"] as? Bool == true else {
                completion(.failure(error == nil ? OwnerControlClientError.rejected : OwnerControlClientError.transportFailed))
                return
            }
            completion(.success(()))
        }.resume()
    }
}
