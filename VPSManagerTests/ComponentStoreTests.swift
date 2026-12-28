import XCTest
@testable import VPSManager

/// T13: a pinned mihomo is served from the cache without touching the network, and a bad cache is never used.
final class ComponentStoreTests: XCTestCase {
    private var cache: URL!
    private let payload = Data("pinned-mihomo-bytes".utf8)

    override func setUp() {
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("mihomo-cache-\(UUID().uuidString)", isDirectory: true)
        StubURLProtocol.reset()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cache)
    }

    private func pin() -> MihomoPin.Asset {
        MihomoPin.Asset(
            tag: "vtest", name: "mihomo-test.gz",
            url: URL(string: "https://example.invalid/mihomo-test.gz")!,
            sha256: ComponentStore.sha256(payload),
            binarySHA256: String(repeating: "b", count: 64)
        )
    }

    private func store() -> ComponentStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        var store = ComponentStore()
        store.cacheRoot = cache
        store.session = URLSession(configuration: config)
        store.requirePin = true
        store.pinOverride = [.amd64: pin()]
        return store
    }

    private func cached() -> URL {
        cache.appendingPathComponent("mihomo/vtest/mihomo-test.gz")
    }

    func testValidCacheIsUsedWithoutNetwork() async throws {
        try FileManager.default.createDirectory(at: cached().deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: cached())
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }

        let binary = try await store().mihomo(for: .amd64)

        XCTAssertEqual(binary.data, payload)
        XCTAssertEqual(StubURLProtocol.requests, 0, "offline cache must not touch the network")
    }

    func testCorruptedCacheIsDiscardedAndNotReturned() async throws {
        try FileManager.default.createDirectory(at: cached().deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("tampered".utf8).write(to: cached())
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }

        do {
            _ = try await store().mihomo(for: .amd64)
            XCTFail("a corrupted cache must not be returned")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: cached().path))
        }
    }

    func testDownloadIsCheckedAgainstThePinAndThenCached() async throws {
        StubURLProtocol.handler = { _ in (200, self.payload) }
        let first = try await store().mihomo(for: .amd64)
        XCTAssertEqual(first.data, payload)
        XCTAssertEqual(StubURLProtocol.requests, 1)

        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let second = try await store().mihomo(for: .amd64)
        XCTAssertEqual(second.data, payload)
        XCTAssertEqual(StubURLProtocol.requests, 1, "the second call is served from the cache")
    }

    func testDownloadWithWrongDigestIsRejectedAndNotCached() async throws {
        StubURLProtocol.handler = { _ in (200, Data("other build".utf8)) }
        do {
            _ = try await store().mihomo(for: .amd64)
            XCTFail("wrong digest")
        } catch let error as ComponentError {
            XCTAssertEqual(error, .checksumMismatch("mihomo-test.gz"))
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cached().path))
    }

    func testProductionWithoutPinFailsClosedWithoutNetwork() async {
        var store = store()
        store.pinOverride = [:]
        store.requirePin = true
        StubURLProtocol.handler = { _ in (200, self.payload) }
        do {
            _ = try await store.mihomo(for: .amd64)
            XCTFail("no pin")
        } catch let error as ComponentError {
            XCTAssertEqual(error, .noDigest("mihomo amd64"))
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(StubURLProtocol.requests, 0)
        XCTAssertNil(store.expectedMihomoBinarySHA256(for: .amd64))
    }
}

/// Counts requests and answers them from `handler`. No real network.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    nonisolated(unsafe) static var requests = 0

    static func reset() {
        handler = nil
        requests = 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests += 1
        do {
            let (status, data) = try Self.handler?(request) ?? (500, Data())
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
