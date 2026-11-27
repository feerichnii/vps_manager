import XCTest
@testable import VPSManager

final class TerminalLogFormatterTests: XCTestCase {
    private func lines(_ input: String, chunk: Int? = nil) -> [String] {
        var formatter = TerminalLogFormatter()
        var result: [String] = []
        let data = Data(input.utf8)
        if let chunk {
            var index = 0
            while index < data.count {
                let end = min(index + chunk, data.count)
                result += formatter.feed(data.subdata(in: index..<end))
                index = end
            }
        } else {
            result = formatter.feed(data)
        }
        if let rest = formatter.flush() { result.append(rest) }
        return result
    }

    func testPlainLines() {
        XCTAssertEqual(lines("one\r\ntwo\nthree"), ["one", "two", "three"])
    }

    func testStripsColorsAndCursorSequences() {
        XCTAssertEqual(lines("\u{1b}[1;32mroot@host\u{1b}[0m:\u{1b}[34m~\u{1b}[0m# ls\r\n"), ["root@host:~# ls"])
        XCTAssertEqual(lines("a\u{1b}[2Kb\u{1b}[10;20Hc\r\n"), ["abc"])
    }

    func testStripsOSCTitleAndBracketedPaste() {
        XCTAssertEqual(lines("\u{1b}]0;user@host: ~\u{07}\u{1b}[?2004hprompt$ \r\n"), ["prompt$"])
        XCTAssertEqual(lines("\u{1b}]8;;http://x\u{1b}\\link\u{1b}]8;;\u{1b}\\\r\n"), ["link"])
    }

    func testCharsetDesignationAndDCS() {
        XCTAssertEqual(lines("\u{1b}(Bhello\r\n"), ["hello"])
        XCTAssertEqual(lines("\u{1b}Pq data\u{1b}\\after\r\n"), ["after"])
    }

    func testSequencesSplitAcrossChunks() {
        let input = "\u{1b}[1;32mgreen\u{1b}[0m text\r\n\u{1b}]0;title\u{07}done\r\n"
        XCTAssertEqual(lines(input, chunk: 1), ["green text", "done"])
        XCTAssertEqual(lines(input, chunk: 3), ["green text", "done"])
    }

    func testCarriageReturnOverwritesProgressLines() {
        XCTAssertEqual(lines("10%\r50%\r100%\r\ndone\r\n"), ["100%", "done"])
        XCTAssertEqual(lines("prompt\r\u{1b}[Knew\r\n"), ["new"])
    }

    func testBackspaceEditsLine() {
        XCTAssertEqual(lines("lss\u{08} -l\r\n"), ["ls -l"])
        XCTAssertEqual(lines("привеx\u{08}т\r\n"), ["привет"])
    }

    func testUTF8SplitAcrossChunks() {
        XCTAssertEqual(lines("héllo wörld ✓\r\n", chunk: 1), ["héllo wörld ✓"])
    }

    func testTrailingSpacesAndEmptyLines() {
        XCTAssertEqual(lines("a   \r\n\r\nb\r\n"), ["a", "", "b"])
    }

    func testIgnoresBellAndControlChars() {
        XCTAssertEqual(lines("a\u{07}b\u{0e}c\r\n"), ["abc"])
    }

    func testVeryLongLineIsSplit() {
        var formatter = TerminalLogFormatter(maxLineBytes: 10)
        let out = formatter.feed(Data(String(repeating: "x", count: 25).utf8))
        XCTAssertEqual(out, [String(repeating: "x", count: 10), String(repeating: "x", count: 10)])
        XCTAssertEqual(formatter.flush(), "xxxxx")
    }
}
