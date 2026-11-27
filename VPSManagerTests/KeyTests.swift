import XCTest
@testable import VPSManager

final class KeyTests: XCTestCase {
    func testEd25519ParsingMatchesSSHKeygen() throws {
        let parsed = try OpenSSHKeyParser.parsePrivateKey(pem: TestKeys.ed25519PEM)
        XCTAssertEqual(parsed.publicInfo.type, "ssh-ed25519")
        XCTAssertFalse(parsed.isEncrypted)
        XCTAssertEqual(parsed.publicInfo.fingerprint, TestKeys.ed25519Fingerprint)
        XCTAssertEqual(parsed.publicInfo.authorizedKeysLine(comment: "test-ed"), TestKeys.ed25519Line)
    }

    func testRSAParsingMatchesSSHKeygen() throws {
        let parsed = try OpenSSHKeyParser.parsePrivateKey(pem: TestKeys.rsaPEM)
        XCTAssertEqual(parsed.publicInfo.type, "ssh-rsa")
        XCTAssertEqual(parsed.publicInfo.fingerprint, TestKeys.rsaFingerprint)
    }

    func testPublicLineRoundTrip() throws {
        let info = try OpenSSHPublicInfo(authorizedKeysLine: TestKeys.ed25519Line)
        XCTAssertEqual(info.type, "ssh-ed25519")
        XCTAssertEqual(info.fingerprint, TestKeys.ed25519Fingerprint)
    }

    func testEncryptedKeyNeedsPassphrase() throws {
        let parsed = try OpenSSHKeyParser.parsePrivateKey(pem: TestKeys.encryptedPEM)
        XCTAssertTrue(parsed.isEncrypted)
        XCTAssertEqual(parsed.publicInfo.fingerprint, TestKeys.encryptedFingerprint)

        XCTAssertThrowsError(try KeyMaterial(pem: TestKeys.encryptedPEM).makeAuthenticationFactory(username: "u"))
        XCTAssertThrowsError(
            try KeyMaterial(pem: TestKeys.encryptedPEM, passphrase: "wrong").makeAuthenticationFactory(username: "u")
        )
        XCTAssertNoThrow(
            try KeyMaterial(pem: TestKeys.encryptedPEM, passphrase: TestKeys.encryptedPassphrase)
                .makeAuthenticationFactory(username: "u")
        )
    }

    func testAuthenticationFactoriesForPlainKeys() throws {
        XCTAssertNoThrow(try KeyMaterial(pem: TestKeys.ed25519PEM).makeAuthenticationFactory(username: "u"))
        XCTAssertNoThrow(try KeyMaterial(pem: TestKeys.rsaPEM).makeAuthenticationFactory(username: "u"))
    }

    func testGeneratedKeyIsUsableAndStable() throws {
        let material = KeyMaterial.generateEd25519(comment: "vpsmanager")
        let info = try material.publicInfo
        XCTAssertEqual(info.type, "ssh-ed25519")
        XCTAssertTrue(info.fingerprint.hasPrefix("SHA256:"))
        XCTAssertFalse(info.fingerprint.hasSuffix("="))
        XCTAssertNoThrow(try material.makeAuthenticationFactory(username: "u"))
        // JSON round trip (as stored in the Keychain)
        let decoded = try KeyMaterial.decode(try material.encoded())
        XCTAssertEqual(decoded, material)
    }

    func testRejectsLegacyPEM() {
        let legacy = "-----BEGIN RSA PRIVATE KEY-----\nMIIB\n-----END RSA PRIVATE KEY-----"
        XCTAssertThrowsError(try OpenSSHKeyParser.parsePrivateKey(pem: legacy))
    }

    func testShellQuote() {
        XCTAssertEqual(shellQuote("abc"), "'abc'")
        XCTAssertEqual(shellQuote("it's"), "'it'\\''s'")
    }
}
