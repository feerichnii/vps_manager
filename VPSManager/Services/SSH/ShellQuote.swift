import Foundation

/// Quotes a string for safe use as a single argument in a POSIX shell.
func shellQuote(_ string: String) -> String {
    "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Wraps a multi-line script into a `sh -c '<script>'` command line.
func shellScript(_ script: String) -> String {
    "sh -c \(shellQuote(script))"
}
