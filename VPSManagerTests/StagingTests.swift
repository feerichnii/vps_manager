import XCTest
@testable import VPSManager

/// T15: cleanup and file names accept only a staging directory this app created.
final class StagingTests: XCTestCase {
    func testOnlyOurUUIDDirectoryIsAccepted() {
        let id = UUID()
        let path = "/home/root/.cache/vpsmanager-upload/\(id.uuidString.lowercased())"
        XCTAssertEqual(StagingHandle.parse(path)?.id, id)
        XCTAssertNil(StagingHandle.parse("/home/root/.cache/vpsmanager-upload/../etc"))
        XCTAssertNil(StagingHandle.parse("/tmp/vpsmanager-upload/\(id.uuidString.lowercased())"))
        XCTAssertNil(StagingHandle.parse("/home/root/.cache/vpsmanager-upload/not-a-uuid"))
        XCTAssertNil(StagingHandle.parse("home/root/.cache/vpsmanager-upload/\(id.uuidString.lowercased())"))
        XCTAssertNil(StagingHandle.parse(path + "/nested"))
    }

    func testFileNameCannotEscapeTheStagingDirectory() throws {
        let handle = try XCTUnwrap(StagingHandle.parse("/home/u/.cache/vpsmanager-upload/\(UUID().uuidString.lowercased())"))
        XCTAssertEqual(try handle.file("secret"), handle.path + "/secret")
        XCTAssertThrowsError(try handle.file("../env"))
        XCTAssertThrowsError(try handle.file("a/b"))
        XCTAssertThrowsError(try handle.file(".."))
    }
}
