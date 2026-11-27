import XCTest
@testable import VPSManager

final class SmokeTests: XCTestCase {
    func testServerConfigAddress() {
        let server = Server(name: "A", host: "1.2.3.4", port: 2222, username: "root")
        XCTAssertEqual(server.config.address, "root@1.2.3.4:2222")
    }
}
