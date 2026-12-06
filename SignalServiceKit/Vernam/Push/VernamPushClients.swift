//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Errors from apns-gateway and MollySocket. `message` is short and safe to show.
public enum VernamPushError: Error, Equatable, CustomStringConvertible {
    case notConfigured(String)
    case invalidURL(String)
    case http(service: String, status: Int)
    case badResponse(service: String)
    case rateLimited(service: String)
    /// The gateway no longer knows the registration (404, or 410 for a dead APNs token).
    case registrationGone
    case mollySocket(status: String)
    case notPrimary
    case linkFailed(String)

    public var description: String {
        switch self {
        case .notConfigured(let what): return "Not configured: \(what)"
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .http(let service, let status): return "\(service) answered HTTP \(status)"
        case .badResponse(let service): return "\(service) sent an answer Vernam cannot read"
        case .rateLimited(let service): return "\(service) is rate limiting; try again later"
        case .registrationGone: return "The push gateway no longer has this phone's registration"
        case .mollySocket(let status): return "MollySocket refused the connection: \(status)"
        case .notPrimary: return "Only the primary device can create the MollySocket device. Link MollySocket from your primary device."
        case .linkFailed(let why): return "Could not create the MollySocket device: \(why)"
        }
    }
}

/// HTTP plumbing shared by both clients: an ephemeral session (no cookies, no cache) and no
/// redirects, so a URL typed by the user is the only host Vernam talks to.
final class VernamPushHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = VernamPushHTTP()

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VernamPushError.badResponse(service: request.url?.host ?? "server")
        }
        return (http.statusCode, data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
    ) async -> URLRequest? {
        nil
    }
}

/// Validates a URL the user typed: https only (http is allowed for localhost while debugging).
public enum VernamPushURL {
    public static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            var components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            let host = components.host, !host.isEmpty,
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil
        else {
            return nil
        }
        #if DEBUG
        guard scheme == "https" || (scheme == "http" && (host == "localhost" || host == "127.0.0.1")) else { return nil }
        #else
        guard scheme == "https" else { return nil }
        #endif
        if components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }

    static func appending(_ base: URL, _ path: String) -> URL {
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s + path)!
    }
}

// MARK: - apns-gateway (services/apns-gateway, SPEC-v0 6)

enum VernamGatewayClient {
    struct RegisterBody: Encodable, Equatable {
        var apns_token: String
        var topic: String
        var environment: String
    }

    struct RegisterAnswer: Decodable {
        var endpoint: String
        var delete_token: String
    }

    static func registerRequest(gatewayURL: URL, apnsToken: String, topic: String, environment: String) throws -> URLRequest {
        var request = URLRequest(url: VernamPushURL.appending(gatewayURL, "/v1/register"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RegisterBody(apns_token: apnsToken, topic: topic, environment: environment))
        return request
    }

    /// 201 `{endpoint, delete_token}`. The endpoint must be on the gateway's own scheme and host:
    /// it is what MollySocket will POST to, and its `allowed_endpoints` names that origin.
    static func parseRegister(status: Int, body: Data, gatewayURL: URL, apnsToken: String, topic: String, environment: String) throws -> VernamGatewayRegistration {
        switch status {
        case 200, 201:
            guard
                let answer = try? JSONDecoder().decode(RegisterAnswer.self, from: body),
                let endpoint = URL(string: answer.endpoint),
                endpoint.scheme == gatewayURL.scheme, endpoint.host?.lowercased() == gatewayURL.host?.lowercased(),
                endpoint.pathComponents.count >= 3, endpoint.pathComponents[endpoint.pathComponents.count - 2] == "push",
                !answer.delete_token.isEmpty
            else {
                throw VernamPushError.badResponse(service: "Push gateway")
            }
            return VernamGatewayRegistration(
                gatewayURL: gatewayURL,
                endpoint: endpoint,
                deleteToken: answer.delete_token,
                apnsToken: apnsToken,
                topic: topic,
                environment: environment,
            )
        case 429:
            throw VernamPushError.rateLimited(service: "Push gateway")
        default:
            throw VernamPushError.http(service: "Push gateway", status: status)
        }
    }

    static func register(gatewayURL: URL, apnsToken: String, topic: String, environment: String) async throws -> VernamGatewayRegistration {
        let request = try registerRequest(gatewayURL: gatewayURL, apnsToken: apnsToken, topic: topic, environment: environment)
        let (status, body) = try await VernamPushHTTP.shared.send(request)
        return try parseRegister(status: status, body: body, gatewayURL: gatewayURL, apnsToken: apnsToken, topic: topic, environment: environment)
    }

    static func deleteRequest(_ registration: VernamGatewayRegistration) -> URLRequest {
        var request = URLRequest(url: VernamPushURL.appending(registration.gatewayURL, "/v1/register/" + registration.id))
        request.httpMethod = "DELETE"
        request.setValue("Bearer " + registration.deleteToken, forHTTPHeaderField: "Authorization")
        return request
    }

    /// 204 deleted; 404 and 410 mean it is already gone, which is the goal too.
    static func delete(_ registration: VernamGatewayRegistration) async throws {
        let (status, _) = try await VernamPushHTTP.shared.send(deleteRequest(registration))
        switch status {
        case 200, 204, 404, 410: return
        case 429: throw VernamPushError.rateLimited(service: "Push gateway")
        default: throw VernamPushError.http(service: "Push gateway", status: status)
        }
    }
}

// MARK: - MollySocket (mollyim/mollysocket src/server/web.rs)

public enum MollySocketStatus: String, Sendable {
    case ok
    case forbidden
    case internalError = "internal_error"
    case invalidUuid = "invalid_uuid"
    case invalidEndpoint = "invalid_endpoint"
}

enum MollySocketClient {
    /// `ConnectionData`.
    struct ConnectionBody: Encodable, Equatable {
        var uuid: String
        var device_id: UInt32
        var password: String
        var endpoint: String
        var ping: Bool
    }

    private struct Answer: Decodable {
        struct Inner: Decodable {
            var status: String?
            var version: String?
        }
        var mollysocket: Inner
    }

    /// `GET /discover`: JSON on every User-Agent (`GET /` answers HTML unless the agent says
    /// Signal-Android). Returns the version.
    static func discover(_ url: URL) async throws -> String {
        var request = URLRequest(url: VernamPushURL.appending(url, "/discover"))
        request.httpMethod = "GET"
        let (status, body) = try await VernamPushHTTP.shared.send(request)
        guard status == 200 else { throw VernamPushError.http(service: "MollySocket", status: status) }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: body), let version = answer.mollysocket.version else {
            throw VernamPushError.badResponse(service: "MollySocket")
        }
        return version
    }

    static func registerRequest(_ url: URL, device: VernamMollySocketDevice, endpoint: URL, ping: Bool) throws -> URLRequest {
        var request = URLRequest(url: VernamPushURL.appending(url, "/"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ConnectionBody(
            uuid: device.aci,
            device_id: device.deviceId,
            password: device.password,
            endpoint: endpoint.absoluteString,
            ping: ping,
        ))
        return request
    }

    static func parseStatus(httpStatus: Int, body: Data) throws -> MollySocketStatus {
        guard
            let answer = try? JSONDecoder().decode(Answer.self, from: body),
            let raw = answer.mollysocket.status
        else {
            if httpStatus != 200 { throw VernamPushError.http(service: "MollySocket", status: httpStatus) }
            throw VernamPushError.badResponse(service: "MollySocket")
        }
        guard let status = MollySocketStatus(rawValue: raw) else {
            throw VernamPushError.mollySocket(status: raw)
        }
        return status
    }

    /// `POST /` with the linked device's credentials and our gateway endpoint.
    static func register(_ url: URL, device: VernamMollySocketDevice, endpoint: URL, ping: Bool) async throws -> MollySocketStatus {
        let request = try registerRequest(url, device: device, endpoint: endpoint, ping: ping)
        let (status, body) = try await VernamPushHTTP.shared.send(request)
        return try parseStatus(httpStatus: status, body: body)
    }
}
