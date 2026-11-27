import Foundation

/// Appends timestamped, ANSI-free lines to a log file. Thread-safe; writes happen on a private queue.
final class SessionLogger: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "com.feerichnii.VPSManager.SessionLogger")
    private var formatter = TerminalLogFormatter()
    private var handle: FileHandle?
    private let timestampFormatter: DateFormatter

    init(url: URL, header: [String]) {
        self.url = url
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        timestampFormatter = f

        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try? FileHandle(forWritingTo: url)
        queue.async { [self] in
            for line in header { writeRaw("# \(line)\n") }
            writeRaw("# Логируется вывод терминала (включая эхо вводимых команд); ANSI-последовательности удалены.\n")
        }
    }

    /// Records raw terminal output.
    func write(output data: Data) {
        queue.async { [self] in
            let lines = formatter.feed(data)
            guard !lines.isEmpty else { return }
            let stamp = timestampFormatter.string(from: Date())
            writeRaw(lines.map { "[\(stamp)] \($0)\n" }.joined())
        }
    }

    /// Writes a message line that is not part of the terminal stream (e.g. connection errors).
    func note(_ text: String) {
        queue.async { [self] in
            writeRaw("# [\(timestampFormatter.string(from: Date()))] \(text)\n")
        }
    }

    /// Flushes the partial last line, writes a footer and closes the file. Blocks until done.
    func close(reason: String) {
        queue.sync {
            let stamp = timestampFormatter.string(from: Date())
            if let rest = formatter.flush() { writeRaw("[\(stamp)] \(rest)\n") }
            writeRaw("# Сессия завершена \(stamp): \(reason)\n")
            try? handle?.close()
            handle = nil
        }
    }

    private func writeRaw(_ string: String) {
        guard let handle, let data = string.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }
}
