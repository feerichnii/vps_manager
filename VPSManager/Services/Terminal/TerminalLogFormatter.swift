import Foundation

/// Turns a raw terminal byte stream into clean text lines for log files:
/// strips ANSI/OSC escape sequences, resolves `\r` overwrites and backspaces, splits on newlines.
/// Works incrementally, so escape sequences and UTF-8 characters may be split across chunks.
struct TerminalLogFormatter {
    private enum State {
        case normal
        case escape
        case csi
        case osc
        case oscEscape
        case controlString   // DCS/PM/APC/SOS, terminated by ST
        case controlStringEscape
        case escapeIntermediate
    }

    private var state: State = .normal
    private var line: [UInt8] = []
    private var pendingCarriageReturn = false
    private let maxLineBytes: Int

    init(maxLineBytes: Int = 16_384) {
        self.maxLineBytes = maxLineBytes
    }

    /// Feeds bytes; returns the lines completed by them.
    mutating func feed(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data { process(byte, into: &lines) }
        return lines
    }

    /// Returns the unfinished last line (if any) and resets the buffer.
    mutating func flush() -> String? {
        pendingCarriageReturn = false
        state = .normal
        guard !line.isEmpty else { return nil }
        defer { line.removeAll(keepingCapacity: true) }
        return Self.decode(line)
    }

    private mutating func process(_ byte: UInt8, into lines: inout [String]) {
        switch state {
        case .normal:
            processNormal(byte, into: &lines)
        case .escape:
            switch byte {
            case UInt8(ascii: "["): state = .csi
            case UInt8(ascii: "]"): state = .osc
            case UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"): state = .controlString
            case 0x20...0x2F: state = .escapeIntermediate // e.g. ESC ( B
            default: state = .normal
            }
        case .csi:
            // Parameter bytes 0x30-0x3F and intermediates 0x20-0x2F continue; a final byte 0x40-0x7E ends.
            if (0x40...0x7E).contains(byte) { state = .normal }
            else if byte == 0x1B { state = .escape }
        case .osc:
            if byte == 0x07 { state = .normal }
            else if byte == 0x1B { state = .oscEscape }
        case .oscEscape:
            state = byte == UInt8(ascii: "\\") ? .normal : .osc
        case .controlString:
            if byte == 0x1B { state = .controlStringEscape }
        case .controlStringEscape:
            state = byte == UInt8(ascii: "\\") ? .normal : .controlString
        case .escapeIntermediate:
            if !(0x20...0x2F).contains(byte) { state = .normal }
        }
    }

    private mutating func processNormal(_ byte: UInt8, into lines: inout [String]) {
        if byte == 0x0A { // LF
            pendingCarriageReturn = false
            lines.append(Self.decode(line))
            line.removeAll(keepingCapacity: true)
            return
        }
        if byte == 0x0D { // CR
            pendingCarriageReturn = true
            return
        }
        if pendingCarriageReturn {
            // A lone CR returns the cursor to column 0: what follows overwrites the line.
            line.removeAll(keepingCapacity: true)
            pendingCarriageReturn = false
        }
        switch byte {
        case 0x1B:
            state = .escape
        case 0x08, 0x7F: // backspace / delete
            removeLastCharacter()
        case 0x09: // tab
            line.append(byte)
        case 0x00...0x1F:
            break // other control characters (BEL, SO, SI, ...) carry no text
        default:
            line.append(byte)
            if line.count >= maxLineBytes {
                lines.append(Self.decode(line))
                line.removeAll(keepingCapacity: true)
            }
        }
    }

    private mutating func removeLastCharacter() {
        guard !line.isEmpty else { return }
        // Drop UTF-8 continuation bytes, then the lead byte.
        while let last = line.last, last & 0b1100_0000 == 0b1000_0000 { line.removeLast() }
        if !line.isEmpty { line.removeLast() }
    }

    private static func decode(_ bytes: [UInt8]) -> String {
        var text = String(decoding: bytes, as: UTF8.self)
        while text.last == " " || text.last == "\t" { text.removeLast() }
        return text
    }
}
