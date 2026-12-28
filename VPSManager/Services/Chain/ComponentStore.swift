import CryptoKit
import Foundation

enum ServerArch: String, Sendable, CaseIterable {
    case amd64
    case arm64

    /// From `uname -m`.
    init?(uname: String) {
        switch uname.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "x86_64", "amd64": self = .amd64
        case "aarch64", "arm64": self = .arm64
        default: return nil
        }
    }
}

enum ComponentError: LocalizedError, Equatable {
    case rulesdNotBundled
    case unsupportedArch(String)
    case checksumMismatch(String)
    case noDigest(String)
    case download(String)

    var errorDescription: String? {
        switch self {
        case .rulesdNotBundled:
            "В эту сборку не встроен rulesd. Соберите приложение через `make build` (нужен Go: brew install go)."
        case .unsupportedArch(let arch):
            "Архитектура сервера «\(arch)» не поддерживается (нужна x86_64 или aarch64)"
        case .checksumMismatch(let name):
            "Контрольная сумма \(name) не совпала — файл не будет загружен на сервер"
        case .noDigest(let name):
            "Для \(name) не удалось получить контрольную сумму; загрузка отменена"
        case .download(let detail):
            "Не удалось скачать mihomo: \(detail)"
        }
    }
}

/// A binary ready to upload: bytes already verified against a known SHA-256.
struct VerifiedBinary: Sendable {
    let name: String
    let version: String
    let data: Data
    /// mihomo comes gzip-compressed and is unpacked on the server (`gunzip`), which saves upload time.
    let gzipped: Bool
}

/// Where server binaries come from.
///
/// - `rulesd` is built from this repository by `make server` and shipped inside the app bundle
///   (`ServerBinaries/manifest.json` lists the SHA-256 of each architecture).
/// - `mihomo` (GPL-3.0) is not redistributed with the app: it is downloaded on the Mac from the official GitHub
///   release, checked against `MihomoPin` (or, when no pin is set, against the digest GitHub publishes for the
///   asset) and cached in Application Support. Servers never need access to GitHub.
struct ComponentStore: Sendable {
    struct BundleManifest: Decodable, Sendable {
        struct File: Decodable, Sendable {
            let file: String
            let sha256: String
        }

        let rulesd: String
        let api: Int
        let files: [String: File]
    }

    var bundle: Bundle = .main
    var cacheRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VPSManager/components", isDirectory: true)
    var session: URLSession = .shared

    // MARK: rulesd

    var bundledServerDirectory: URL? {
        bundle.resourceURL?.appendingPathComponent("ServerBinaries", isDirectory: true)
    }

    func bundledManifest() throws -> BundleManifest {
        guard let dir = bundledServerDirectory,
              let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        else { throw ComponentError.rulesdNotBundled }
        return try JSONDecoder().decode(BundleManifest.self, from: data)
    }

    func rulesd(for arch: ServerArch) throws -> VerifiedBinary {
        let manifest = try bundledManifest()
        guard let entry = manifest.files[arch.rawValue], let dir = bundledServerDirectory,
              let data = try? Data(contentsOf: dir.appendingPathComponent(entry.file))
        else { throw ComponentError.rulesdNotBundled }
        guard Self.sha256(data) == entry.sha256.lowercased() else { throw ComponentError.checksumMismatch("rulesd") }
        return VerifiedBinary(name: "rulesd", version: manifest.rulesd, data: data, gzipped: false)
    }

    // MARK: mihomo

    /// Test hook: when set, replaces the committed pin. nil — `MihomoPin`.
    var pinOverride: [ServerArch: MihomoPin.Asset]?

    private func pin(for arch: ServerArch) -> MihomoPin.Asset? {
        if let pinOverride { return pinOverride[arch] }
        return MihomoPin.asset(for: arch)
    }

    /// Production builds refuse an unpinned mihomo. Debug builds may follow the latest GitHub release.
    var requirePin: Bool = {
        #if DEBUG
        false
        #else
        true
        #endif
    }()

    /// Cache first. GitHub is asked only when the pinned asset is not already on disk with the right digest.
    /// A cached file whose digest does not match is deleted and never uploaded.
    func mihomo(for arch: ServerArch) async throws -> VerifiedBinary {
        if let pin = pin(for: arch) {
            return try await pinnedMihomo(pin, arch: arch)
        }
        if requirePin || (pinOverride == nil && MihomoPin.tag != nil) {
            throw ComponentError.noDigest("mihomo \(arch.rawValue)")
        }
        return try await unpinnedMihomo(for: arch)
    }

    /// SHA-256 of the unpacked binary the pin expects, or nil when this build has no pin.
    func expectedMihomoBinarySHA256(for arch: ServerArch) -> String? {
        pin(for: arch)?.binarySHA256
    }

    private func pinnedMihomo(_ pin: MihomoPin.Asset, arch: ServerArch) async throws -> VerifiedBinary {
        let cached = cacheRoot.appendingPathComponent("mihomo/\(pin.tag)/\(pin.name)")
        if let data = try? Data(contentsOf: cached) {
            if Self.sha256(data) == pin.sha256 {
                return VerifiedBinary(name: "mihomo", version: pin.tag, data: data, gzipped: true)
            }
            try? FileManager.default.removeItem(at: cached)
        }
        let data = try await download(pin.url, name: pin.name)
        guard Self.sha256(data) == pin.sha256 else { throw ComponentError.checksumMismatch(pin.name) }
        try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cached, options: .atomic)
        return VerifiedBinary(name: "mihomo", version: pin.tag, data: data, gzipped: true)
    }

    /// Debug-only path used while no pin is committed.
    private func unpinnedMihomo(for arch: ServerArch) async throws -> VerifiedBinary {
        let release = try await MihomoPin.release(session: session)
        guard let asset = release.asset(for: arch) else {
            throw ComponentError.download("в релизе \(release.tag) нет файла для \(arch.rawValue)")
        }
        guard let expected = asset.sha256 else { throw ComponentError.noDigest(asset.name) }
        let cached = cacheRoot.appendingPathComponent("mihomo/\(release.tag)/\(asset.name)")
        if let data = try? Data(contentsOf: cached), Self.sha256(data) == expected {
            return VerifiedBinary(name: "mihomo", version: release.tag, data: data, gzipped: true)
        }
        let data = try await download(asset.url, name: asset.name)
        guard Self.sha256(data) == expected else { throw ComponentError.checksumMismatch(asset.name) }
        try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cached, options: .atomic)
        return VerifiedBinary(name: "mihomo", version: release.tag, data: data, gzipped: true)
    }

    private func download(_ url: URL, name: String) async throws -> Data {
        do {
            let (body, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ComponentError.download("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            return body
        } catch let error as ComponentError {
            throw error
        } catch {
            throw ComponentError.download(describe(error))
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Which mihomo release the app installs.
///
/// Each architecture pins the release tag, asset name, download URL, SHA-256 of the `.gz` and SHA-256 of the
/// unpacked binary. The hashes were computed from the downloaded assets (`scripts/pin_mihomo.py`), not taken from
/// GitHub. A missing pin is an error in production; only a debug build without a pin follows the latest release.
enum MihomoPin {
    struct Asset: Sendable, Equatable {
        let tag: String
        let name: String
        let url: URL
        /// SHA-256 of the downloaded `.gz`.
        let sha256: String
        /// SHA-256 of the binary after `gunzip`. Compared with the digest of the installed mihomo.
        let binarySHA256: String
    }

    static let tag: String? = "v1.19.34"
    static let assets: [ServerArch: Asset] = [
        .amd64: Asset(
            tag: "v1.19.34",
            name: "mihomo-linux-amd64-compatible-v1.19.34.gz",
            url: URL(string: "https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-linux-amd64-compatible-v1.19.34.gz")!,
            sha256: "2763f5b414527f7baf6dc57e3f82f3ab561eedf34bfd7c2f2cde1f7e592efe06",
            binarySHA256: "5b6644c487e5dffae86b0e0e9bb5cec445579a3a9d03977c09576fee2aeefc01"
        ),
        .arm64: Asset(
            tag: "v1.19.34",
            name: "mihomo-linux-arm64-v1.19.34.gz",
            url: URL(string: "https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-linux-arm64-v1.19.34.gz")!,
            sha256: "daaf78a6240a282cdfd75bcbf98fe321f6bd52765cc29e79f344191198f0b50f",
            binarySHA256: "022da41e03ce70641a2f50c485b4f69ade8f1c7aeeece2cf1ec45c614a029441"
        ),
    ]

    static func asset(for arch: ServerArch) -> Asset? {
        guard let tag, let asset = assets[arch], asset.tag == tag else { return nil }
        return asset
    }

    struct Release: Sendable {
        struct Asset: Sendable {
            let name: String
            let url: URL
            let sha256: String?
        }

        let tag: String
        let assets: [Asset]

        /// `amd64-compatible` runs on every x86_64 CPU (the plain amd64 build needs newer instruction sets).
        func asset(for arch: ServerArch) -> Asset? {
            let wanted = switch arch {
            case .amd64: "mihomo-linux-amd64-compatible-\(tag).gz"
            case .arm64: "mihomo-linux-arm64-\(tag).gz"
            }
            return assets.first { $0.name == wanted }
        }
    }

    private struct APIRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let digest: String?
        }

        let tag_name: String
        let assets: [Asset]
    }

    static func release(session: URLSession) async throws -> Release {
        let path = tag.map { "tags/\($0)" } ?? "latest"
        guard let url = URL(string: "https://api.github.com/repos/MetaCubeX/mihomo/releases/\(path)") else {
            throw ComponentError.download("неверный адрес релиза")
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let decoded: APIRelease
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ComponentError.download("GitHub API: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            decoded = try JSONDecoder().decode(APIRelease.self, from: data)
        } catch let error as ComponentError {
            throw error
        } catch {
            throw ComponentError.download(describe(error))
        }
        return Release(
            tag: decoded.tag_name,
            assets: decoded.assets.map { asset in
                // GitHub publishes digests as "sha256:<hex>".
                let digest = asset.digest.flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)).lowercased() : nil }
                return Release.Asset(name: asset.name, url: asset.browser_download_url, sha256: digest)
            }
        )
    }
}
