@preconcurrency import Citadel
import Foundation
import NIOCore

enum UploadError: LocalizedError, Equatable {
    case sftpUnavailable(String)
    case writeFailed(String)
    case remote(String)
    case tooLarge(Int)
    case digestMismatch(String)
    case badStagingPath(String)
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .sftpUnavailable(let detail):
            "SFTP недоступен на сервере (нужна подсистема sftp в sshd_config): \(detail)"
        case .writeFailed(let detail):
            "Не удалось записать файл по SFTP: \(detail)"
        case .remote(let detail):
            "Команда на сервере не удалась: \(detail)"
        case .tooLarge(let size):
            "Файл слишком большой для загрузки (\(size) байт)"
        case .digestMismatch(let name):
            "После записи SHA-256 \(name) не совпал"
        case .badStagingPath(let path):
            "Путь staging отклонён: \(path)"
        case .cleanup(let detail):
            "Временный каталог не удалён: \(detail)"
        }
    }
}

/// A staging directory this app created: `…/.cache/vpsmanager-upload/<uuid>`. Cleanup accepts only this type,
/// so a path from the server cannot make `rm` touch anything else.
struct StagingHandle: Sendable, Equatable {
    let id: UUID
    let path: String

    static let parentSuffix = "/.cache/vpsmanager-upload"

    static func parse(_ path: String) -> StagingHandle? {
        guard path.hasPrefix("/"), !path.contains(".."), !path.contains("//") else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let id = UUID(uuidString: url.lastPathComponent),
              url.deletingLastPathComponent().path.hasSuffix(parentSuffix) else { return nil }
        return StagingHandle(id: id, path: path)
    }

    func file(_ name: String) throws -> String {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw UploadError.badStagingPath(name)
        }
        return path + "/" + name
    }
}

/// Uploads files to a server over SFTP into a private staging directory in the user's home.
///
/// The home directory is used instead of `/tmp` because `/tmp` is often mounted `noexec`, and the staged `rulesd`
/// has to run from there once (`rulesd install --release-dir …`). The directory is created with mode 0700 and
/// removed by `cleanup` when the install is done.
struct RemoteUploader: Sendable {
    let pool: SSHConnectionPool

    /// SFTP writes of this size are accepted by every common server (OpenSSH allows up to 256 KiB).
    static let chunkSize = 64 * 1024
    /// Writes in flight at once: hides round-trip latency without flooding the channel.
    static let window = 4
    /// Largest file accepted for upload. mihomo and rulesd are well below this.
    static let maxBytes = 64 * 1024 * 1024
    /// Inactive staging directories older than this are removed by `collectGarbage`.
    static let stagingTTL: TimeInterval = 24 * 60 * 60

    /// Creates `~/.cache/vpsmanager-upload/<uuid>` (0700). The parent is 0700 as well, so a file is private
    /// even before its own mode is set.
    func makeStagingDirectory(on server: ServerConfig) async throws -> StagingHandle {
        let id = UUID()
        let name = id.uuidString.lowercased()
        let script = """
        set -e
        umask 077
        parent="$HOME/.cache/vpsmanager-upload"
        mkdir -p "$parent"
        chmod 700 "$HOME/.cache" "$parent"
        d="$parent/\(name)"
        mkdir "$d"
        chmod 700 "$d"
        printf '%s' "$d"
        """
        let result = try await pool.run(script, on: server, timeout: 20)
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, let handle = StagingHandle.parse(path), handle.id == id else {
            throw UploadError.remote(result.combinedOutput)
        }
        return handle
    }

    /// Writes `data` to `remotePath` (truncating), then sets the mode with `chmod`.
    /// `progress` receives the fraction written, from 0 to 1.
    func upload(
        _ data: Data,
        to remotePath: String,
        mode: String = "0755",
        on server: ServerConfig,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        guard data.count <= Self.maxBytes else { throw UploadError.tooLarge(data.count) }
        let connection = try await pool.connection(for: server)
        try await connection.sftpWrite(data, to: remotePath, progress: progress)
        let chmod = try await pool.run("chmod \(mode) \(shellQuote(remotePath))", on: server, timeout: 20)
        guard chmod.succeeded else { throw UploadError.remote(chmod.combinedOutput) }
        let digest = try await remoteSHA256(remotePath, on: server)
        guard digest == ComponentStore.sha256(data) else {
            throw UploadError.digestMismatch((remotePath as NSString).lastPathComponent)
        }
    }

    /// `sha256sum` of a remote file, or nil when the file does not exist.
    func remoteSHA256(_ remotePath: String, on server: ServerConfig) async throws -> String? {
        let q = shellQuote(remotePath)
        let result = try await pool.run("[ -f \(q) ] && sha256sum \(q) | cut -d' ' -f1 || true", on: server, timeout: 60)
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.count == 64 ? value : nil
    }

    /// Removes one staging directory. Refuses a symlink and anything that is not our UUID directory.
    func cleanup(_ staging: StagingHandle, on server: ServerConfig) async throws {
        guard StagingHandle.parse(staging.path) == staging else { throw UploadError.badStagingPath(staging.path) }
        let q = shellQuote(staging.path)
        let script = """
        set -e
        if [ -L \(q) ]; then echo symlink; exit 2; fi
        if [ -d \(q) ]; then rm -rf \(q); fi
        """
        let result = try await pool.run(script, on: server, timeout: 30)
        guard result.succeeded else { throw UploadError.cleanup(result.combinedOutput) }
    }

    /// Deletes only our inactive UUID directories older than `stagingTTL`. Symlinks are left alone.
    func collectGarbage(on server: ServerConfig) async throws {
        let script = """
        set -e
        parent="$HOME/.cache/vpsmanager-upload"
        [ -d "$parent" ] && [ ! -L "$parent" ] || exit 0
        find "$parent" -mindepth 1 -maxdepth 1 -type d ! -type l -mmin +\(Int(Self.stagingTTL / 60)) -print | while IFS= read -r d; do
          base=$(basename "$d")
          echo "$base" | grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' || continue
          rm -rf "$d"
        done
        """
        let result = try await pool.run(script, on: server, timeout: 30)
        guard result.succeeded else { throw UploadError.cleanup(result.combinedOutput) }
    }
}

extension SSHConnection {
    /// Writes a whole file over SFTP with a small window of concurrent chunk writes.
    func sftpWrite(_ data: Data, to remotePath: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let sftp: SFTPClient
        do {
            sftp = try await client.openSFTP()
        } catch {
            throw UploadError.sftpUnavailable(describe(error))
        }
        do {
            let file = try await sftp.openFile(filePath: remotePath, flags: [.write, .create, .truncate])
            do {
                try await Self.writeChunks(data, to: file, progress: progress)
                try await file.close()
            } catch {
                try? await file.close()
                throw error
            }
            try await sftp.close()
        } catch let error as UploadError {
            try? await sftp.close()
            throw error
        } catch {
            try? await sftp.close()
            throw UploadError.writeFailed(describe(error))
        }
    }

    private static func writeChunks(_ data: Data, to file: SFTPFile, progress: @escaping @Sendable (Double) -> Void) async throws {
        let handle = SFTPFileHandle(file: file)
        let total = data.count
        guard total > 0 else {
            progress(1)
            return
        }
        let offsets = Array(stride(from: 0, to: total, by: RemoteUploader.chunkSize))
        var written = 0
        var next = 0
        try await withThrowingTaskGroup(of: Int.self) { group in
            func enqueue(_ index: Int) {
                let start = offsets[index]
                let end = min(start + RemoteUploader.chunkSize, total)
                let chunk = data.subdata(in: start..<end)
                group.addTask {
                    try await handle.file.write(ByteBuffer(bytes: chunk), at: UInt64(start))
                    return chunk.count
                }
            }
            while next < min(RemoteUploader.window, offsets.count) {
                enqueue(next)
                next += 1
            }
            while let done = try await group.next() {
                try Task.checkCancellation()
                written += done
                progress(Double(written) / Double(total))
                if next < offsets.count {
                    enqueue(next)
                    next += 1
                }
            }
        }
    }
}

/// `SFTPFile` (Citadel) is not declared `Sendable`. Each write is an independent request with its own id and offset,
/// matched to its reply by the client, so concurrent writes to different offsets of one handle are safe.
private struct SFTPFileHandle: @unchecked Sendable {
    let file: SFTPFile
}
