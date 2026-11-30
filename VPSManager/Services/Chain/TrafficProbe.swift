import Foundation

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
        if error is URLError { return .unreachable(describe(error)) }
        return .probeUnavailable(describe(error))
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
