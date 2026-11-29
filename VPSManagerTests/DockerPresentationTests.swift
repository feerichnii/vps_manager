import XCTest
@testable import VPSManager

final class DockerPresentationTests: XCTestCase {
    private func container(_ state: String, _ status: String, name: String = "app") -> DockerContainer {
        DockerContainer(id: name, name: name, image: "img:1", state: state, status: status)
    }

    func testRunningContainerIsNormalWithRussianUptime() {
        let display = DockerPresentation.display(for: container("running", "Up 3 days"))
        XCTAssertEqual(display.stateTitle, "Работает")
        XCTAssertEqual(display.health, .normal)
        XCTAssertNil(display.problemReason)
        XCTAssertTrue(display.detail.contains("3 дня"), display.detail)
        XCTAssertFalse(display.detail.contains("days"))
    }

    func testHealthCheckSuffixBecomesTag() {
        let ok = DockerPresentation.display(for: container("running", "Up 2 hours (healthy)"))
        XCTAssertEqual(ok.healthCheck?.health, .normal)
        XCTAssertNil(ok.problemReason)

        let bad = DockerPresentation.display(for: container("running", "Up 2 hours (unhealthy)"))
        XCTAssertEqual(bad.healthCheck?.health, .warning)
        XCTAssertNotNil(bad.problemReason)
    }

    func testExitedWithNonZeroCodeIsFailed() {
        let display = DockerPresentation.display(for: container("exited", "Exited (1) 5 minutes ago"))
        XCTAssertEqual(display.stateTitle, "Остановлен")
        XCTAssertEqual(display.exitCode, 1)
        XCTAssertTrue(display.isFailed)
        XCTAssertNotNil(display.problemReason)
        XCTAssertTrue(display.detail.contains("5 минут"), display.detail)
    }

    func testCleanExitIsNotAProblem() {
        let display = DockerPresentation.display(for: container("exited", "Exited (0) 2 days ago"))
        XCTAssertFalse(display.isFailed)
        XCTAssertNil(display.problemReason)
        XCTAssertEqual(display.health, .neutral)
    }

    func testRestartingIsWarning() {
        let display = DockerPresentation.display(for: container("restarting", "Restarting (1) 12 seconds ago"))
        XCTAssertTrue(display.isRestarting)
        XCTAssertEqual(display.health, .warning)
        XCTAssertNotNil(display.problemReason)
    }

    func testSummaryAndProblems() {
        let list = [
            container("running", "Up 1 hour", name: "a"),
            container("running", "Up 1 hour (healthy)", name: "b"),
            container("restarting", "Restarting (1) 3 seconds ago", name: "c"),
            container("exited", "Exited (0) 1 day ago", name: "d"),
            container("exited", "Exited (137) 1 hour ago", name: "e"),
        ]
        let summary = DockerPresentation.summary(of: list)
        XCTAssertEqual(summary.running, 2)
        XCTAssertEqual(summary.restarting, 1)
        XCTAssertEqual(summary.stopped, 2)
        XCTAssertEqual(summary.total, 5)

        let problems = DockerPresentation.problems(in: list).map(\.container.name)
        XCTAssertEqual(Set(problems), ["c", "e"])
    }

    func testRussianDuration() {
        XCTAssertEqual(DockerPresentation.russianDuration("1 minute"), "1 минуту")
        XCTAssertEqual(DockerPresentation.russianDuration("5 minutes"), "5 минут")
        XCTAssertEqual(DockerPresentation.russianDuration("21 hours"), "21 час")
        XCTAssertEqual(DockerPresentation.russianDuration("3 days"), "3 дня")
        XCTAssertEqual(DockerPresentation.russianDuration("12 days"), "12 дней")
        XCTAssertNotNil(DockerPresentation.russianDuration("About an hour"))
        XCTAssertNotNil(DockerPresentation.russianDuration("Less than a second"))
    }
}

final class FormatDesignTests: XCTestCase {
    func testBytesUseRussianUnits() {
        XCTAssertEqual(Format.bytes(512), "512 Б")
        XCTAssertEqual(Format.bytes(1536), "1,5 КБ")
        XCTAssertEqual(Format.bytes(3 << 30), "3,0 ГБ")
        XCTAssertEqual(Format.bytes(52 << 30), "52 ГБ")
    }

    func testRateHandlesMissingAndZero() {
        XCTAssertEqual(Format.rate(nil), "—")
        XCTAssertEqual(Format.rate(0), "0 Б/с")
        XCTAssertEqual(Format.rate(1536), "1,5 КБ/с")
    }

    func testUptimeAndPercent() {
        XCTAssertEqual(Format.uptime(14 * 86400 + 60), "14 д 0 ч")
        XCTAssertEqual(Format.uptime(5 * 3600 + 120), "5 ч 2 мин")
        XCTAssertEqual(Format.uptime(90), "1 мин")
        XCTAssertEqual(Format.percent(nil), "—")
        XCTAssertEqual(Format.percent(94.4), "94%")
    }

    func testPlural() {
        let forms = ("служба", "службы", "служб")
        XCTAssertEqual(Format.plural(1, forms.0, forms.1, forms.2), "служба")
        XCTAssertEqual(Format.plural(3, forms.0, forms.1, forms.2), "службы")
        XCTAssertEqual(Format.plural(5, forms.0, forms.1, forms.2), "служб")
        XCTAssertEqual(Format.plural(11, forms.0, forms.1, forms.2), "служб")
        XCTAssertEqual(Format.plural(21, forms.0, forms.1, forms.2), "служба")
    }

    func testHealthThresholds() {
        XCTAssertEqual(Health.usage(10), .normal)
        XCTAssertEqual(Health.usage(75), .warning)
        XCTAssertEqual(Health.usage(89.9), .warning)
        XCTAssertEqual(Health.usage(90), .critical)
    }
}
