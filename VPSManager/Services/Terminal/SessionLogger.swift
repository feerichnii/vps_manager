import Foundation

/// Appends timestamped, ANSI-free lines to a log file. Thread-safe; writes happen on a private queue.
///
/// `@unchecked Sendable`: every mutable property (formatter, masker, handle, counters) is touched only on `queue`;
/// `url` is immutable.
final class SessionLogger: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "com.feerichnii.VPSManager.SessionLogger")
    private var formatter = TerminalLogFormatter()
    private var handle: FileHandle?
    private let timestampFormatter: DateFormatter
    private var masker: SecretMasker?
    private let maxBytes: Int
    private var written = 0
    private var paused = false
    private var capReached = false

    /// - Parameters:
    ///   - maskSecrets: hide well-known secret formats line by line (best effort).
    ///   - maxBytes: the file stops growing at this size (0 = unlimited).
    init(url: URL, header: [String], maskSecrets: Bool = false, maxBytes: Int = 0) {
        self.url = url
        self.masker = maskSecrets ? SecretMasker() : nil
        self.maxBytes = maxBytes
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        timestampFormatter = f

        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try? FileHandle(forWritingTo: url)
        queue.async { [self] in
            for line in header { writeRaw("# \(line)\n") }
            writeRaw("# Логируется вывод терминала (включая эхо вводимых команд); ANSI-последовательности удалены.\n")
            if masker != nil {
                writeRaw("# Маскирование секретов включено (AWS/GitHub-токены, password=…, приватные ключи); это не гарантия.\n")
            }
        }
    }

    /// Temporarily stops recording (e.g. while typing a password into a program). The marker lines make the gap visible.
    func setPaused(_ value: Bool) {
        queue.async { [self] in
            guard paused != value else { return }
            paused = value
            writeRaw("# [\(timestampFormatter.string(from: Date()))] \(value ? "Логирование приостановлено пользователем" : "Логирование возобновлено")\n")
        }
    }

    /// Records raw terminal output.
    func write(output data: Data) {
        queue.async { [self] in
            let lines = formatter.feed(data)   // keep the formatter in sync even while paused
            guard !paused, !lines.isEmpty else { return }
            let stamp = timestampFormatter.string(from: Date())
            writeRaw(lines.map { "[\(stamp)] \(masked($0))\n" }.joined())
        }
    }

    /// Writes a message line that is not part of the terminal stream (e.g. connection errors).
    func note(_ text: String) {
        queue.async { [self] in
            writeRaw("# [\(timestampFormatter.string(from: Date()))] \(masked(text))\n")
        }
    }

    /// Flushes the partial last line, writes a footer and closes the file. Blocks until done.
    func close(reason: String) {
        queue.sync {
            let stamp = timestampFormatter.string(from: Date())
            if let rest = formatter.flush(), !paused { writeRaw("[\(stamp)] \(masked(rest))\n") }
            writeRaw("# Сессия завершена \(stamp): \(masked(reason))\n")
            try? handle?.close()
            handle = nil
        }
    }

    private func masked(_ line: String) -> String {
        guard masker != nil else { return line }
        return masker!.mask(line)
    }

    private func writeRaw(_ string: String) {
        guard let handle, let data = string.data(using: .utf8), !capReached else { return }
        if maxBytes > 0, written + data.count > maxBytes {
            capReached = true
            let note = "# Достигнут лимит размера файла лога; дальнейший вывод не записывается.\n"
            try? handle.write(contentsOf: Data(note.utf8))
            return
        }
        written += data.count
        try? handle.write(contentsOf: data)
    }
}
