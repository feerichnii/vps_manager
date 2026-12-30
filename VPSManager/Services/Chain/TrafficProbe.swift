import Foundation
import Network

/// End-to-end check of the chain: an HTTPS request through the local SOCKS port, so it crosses the tunnel, the ingress
/// and the egress the same way traffic from Surge does. A listening port alone proves none of that.
enum TrafficProbe {
    struct Result: Equatable, Sendable {
        let ip: String
        let latencyMS: Int
    }

    /// `unreachable`: the request did not get through the chain (SOCKS refused, timed out, connection lost).
    /// `probeUnavailable`: the chain carried the request, but the check endpoint did not answer usefully.
    enum Failure: Equatable, Sendable {
        case unreachable(String)
        case probeUnavailable(String)
    }

    static func failure(for error: Error) -> Failure {
        if let probe = error as? ProbeError {
            return .probeUnavailable(probe.errorDescription ?? "проверочный адрес ответил непонятно")
        }
        if let urlError = error as? URLError {
            return .unreachable(describeNetwork(urlError))
        }
        let nsError = error as NSError
        // URLSession on macOS reports a SOCKS failure as CFNetwork, not as URLError. That is still the chain:
        // the request never came back through the local port.
        if nsError.domain == NSURLErrorDomain || nsError.domain == (kCFErrorDomainCFNetwork as String) {
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error, underlying as NSError != nsError {
                return failure(for: underlying)
            }
            return .unreachable(describeNetwork(nsError))
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return failure(for: underlying)
        }
        return .unreachable(describeNetwork(nsError))
    }

    /// Short text for the chain screen. The raw CFNetwork dump is not something a person can act on.
    private static func describeNetwork(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: "нет ответа за отведённое время"
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost: "соединение через локальный порт оборвалось"
        case .notConnectedToInternet: "нет сети"
        default: "запрос не прошёл через локальный порт"
        }
    }

    private static func describeNetwork(_ error: NSError) -> String {
        if error.domain == NSURLErrorDomain {
            return describeNetwork(URLError(URLError.Code(rawValue: error.code)))
        }
        // 310 is CFNetwork's failure to talk to the proxy that this request was sent through.
        if error.domain == (kCFErrorDomainCFNetwork as String), error.code == 310 {
            return "локальный SOCKS не пропустил запрос"
        }
        return "запрос не прошёл через локальный порт"
    }

    /// Whether the address seen by the check is the one expected for the egress that should carry the traffic.
    enum EgressCheck: Equatable, Sendable {
        case unchecked
        case match
        case mismatch(expected: String, observed: String)

        static func evaluate(observed: String, expected: String?) -> EgressCheck {
            guard let expected, !expected.isEmpty else { return .unchecked }
            return sameAddress(observed, expected) ? .match : .mismatch(expected: expected, observed: observed)
        }

        static func isValidAddress(_ text: String) -> Bool {
            IPv4Address(text) != nil || IPv6Address(text) != nil
        }

        /// Compares binary forms, so `2001:DB8::1` and `2001:db8:0::1` count as the same address.
        static func sameAddress(_ a: String, _ b: String) -> Bool {
            guard let x = address(a), let y = address(b) else { return a == b }
            return x == y
        }

        private static func address(_ text: String) -> Data? {
            IPv4Address(text)?.rawValue ?? IPv6Address(text)?.rawValue
        }
    }

    enum ProbeError: LocalizedError {
        case badStatus(Int)
        case noAddress

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): "проверочный адрес ответил HTTP \(code)"
            case .noAddress: "в ответе проверки нет адреса"
            }
        }
    }

    /// Returns the caller's address as seen from the internet. Replace with an endpoint you control if you need
    /// to avoid depending on a third party.
    static let endpoint = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!
    static let enabledKey = "chain.trafficProbeEnabled"

    /// On by default so an existing chain keeps the end-to-end check. Off means the app sends no request to the
    /// check endpoint. User traffic is never used for this check.
    static var isEnabled: Bool {
        #if DEBUG
        if let enabledOverride { return enabledOverride }
        #endif
        return UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    #if DEBUG
    /// Tests flip this instead of the user's defaults.
    nonisolated(unsafe) static var enabledOverride: Bool?
    #endif

    /// `nil` when the probe is switched off: no network request is made.
    static func runIfEnabled(socksPort: Int, timeout: TimeInterval = 20) async throws -> Result? {
        guard isEnabled else { return nil }
        return try await run(socksPort: socksPort, timeout: timeout)
    }

    static func run(socksPort: Int, timeout: TimeInterval = 20) async throws -> Result {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": socksPort,
        ]
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let started = Date()
        let (data, response) = try await session.data(from: endpoint)
        let latency = Int(Date().timeIntervalSince(started) * 1000)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ProbeError.badStatus(code) }
        guard let ip = parseIP(String(decoding: data, as: UTF8.self)) else { throw ProbeError.noAddress }
        return Result(ip: ip, latencyMS: latency)
    }

    static func parseIP(_ body: String) -> String? {
        body.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("ip=") }
            .map { String($0.dropFirst(3)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}
