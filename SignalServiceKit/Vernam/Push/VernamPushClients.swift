//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// A push run that stopped. `description` is the core's text (`pushErrorMessage`), short and
/// safe to show.
public struct VernamPushFailure: Error, CustomStringConvertible {
    public let description: String

    init(_ error: PushError) {
        description = pushErrorMessage(error: error)
    }

    init(_ message: String) {
        description = message
    }
}

/// The transport for the core's `PushAction.http`: an ephemeral session (no cookies, no cache)
/// and no redirects, so a URL typed by the user is the only host Vernam talks to. The core
/// builds every request and reads every answer (vernam `crates/vernam-push`: push-gateway
/// `POST /v1/register` and `DELETE /v1/register/<id>`, MollySocket `GET /discover` and
/// `POST /`); this only sends it and feeds back `httpResponse` or `httpFailed`.
final class VernamPushHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = VernamPushHTTP()

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Sends `request` and returns the event for the machine. Any HTTP status is a response;
    /// only a request that did not complete is `httpFailed`.
    func perform(_ request: PushRequest) async -> PushEvent {
        guard let url = URL(string: request.url) else {
            return .httpFailed(reason: "invalid URL")
        }
        var urlRequest = URLRequest(url: url)
        switch request.method {
        case .get: urlRequest.httpMethod = "GET"
        case .post: urlRequest.httpMethod = "POST"
        case .delete: urlRequest.httpMethod = "DELETE"
        }
        for header in request.headers {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        urlRequest.httpBody = request.body.map { Data($0.utf8) }
        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse, let status = UInt16(exactly: http.statusCode) else {
                return .httpFailed(reason: "not an HTTP answer")
            }
            return .httpResponse(status: status, body: data)
        } catch {
            // The error text can carry the URL; the core shows it to the user only, never logs it.
            return .httpFailed(reason: error.localizedDescription)
        }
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
