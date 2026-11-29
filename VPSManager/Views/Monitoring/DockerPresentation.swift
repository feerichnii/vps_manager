import Foundation

/// How a container is shown in the UI. Derived from `DockerContainer` without changing the model:
/// docker's English `Status` line ("Up 3 days (healthy)") is translated and split into parts.
struct DockerDisplay: Equatable {
    struct Tag: Equatable {
        let title: String
        let health: Health
    }

    let stateTitle: String
    let health: Health
    /// Human description incl. uptime, e.g. "Работает 3 дня" or "Остановлен 2 дня назад".
    let detail: String
    /// Result of docker's health check, if the image defines one.
    let healthCheck: Tag?
    let exitCode: Int?
    /// Crashed: exited with a non-zero code or in the "dead" state.
    let isFailed: Bool
    let isRestarting: Bool
    /// Short reason for the "needs attention" block.
    let problemReason: String?

    /// `problemReason` starting with a capital letter.
    var problemText: String? {
        problemReason.map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }
}

enum DockerPresentation {
    static func display(for container: DockerContainer) -> DockerDisplay {
        let status = container.status.trimmingCharacters(in: .whitespaces)
        let state = container.state

        var healthCheck: DockerDisplay.Tag?
        var exitCode: Int?
        var duration: String?

        if state == "running" || status.hasPrefix("Up ") {
            let body = status.hasPrefix("Up ") ? String(status.dropFirst(3)) : status
            let (rest, check) = splitHealthSuffix(body)
            healthCheck = check
            duration = russianDuration(rest)
        } else if let groups = match(#"^(?:Exited|Restarting) \((-?\d+)\) (.+?)(?: ago)?$"#, in: status), groups.count == 2 {
            exitCode = Int(groups[0])
            duration = russianDuration(groups[1])
        }

        let stateTitle: String
        let health: Health
        var detail: String
        var problem: String?

        switch state {
        case "running":
            stateTitle = "Работает"
            health = healthCheck?.health == .warning ? .warning : .normal
            detail = duration.map { "Работает \($0)" } ?? "Работает"
        case "restarting":
            stateTitle = "Перезапускается"
            health = .warning
            detail = restartDetail(code: exitCode, duration: duration)
            problem = "перезапускается\(exitCode.map { " (код \($0))" } ?? "")"
        case "paused":
            stateTitle = "На паузе"
            health = .neutral
            detail = "Приостановлен"
        case "created":
            stateTitle = "Создан"
            health = .neutral
            detail = "Создан, но не запускался"
        case "dead":
            stateTitle = "Сбой"
            health = .critical
            detail = "Контейнер в состоянии dead"
            problem = "в состоянии dead"
        case "exited":
            stateTitle = "Остановлен"
            let failed = (exitCode ?? 0) != 0
            health = failed ? .critical : .neutral
            detail = exitDetail(code: exitCode, duration: duration)
            if failed { problem = "завершился с кодом \(exitCode ?? 0)" }
        default:
            stateTitle = state.isEmpty ? "Неизвестно" : state.prefix(1).uppercased() + state.dropFirst()
            health = .neutral
            detail = status
        }

        if healthCheck?.health == .warning, problem == nil, state == "running" {
            problem = "не проходит проверку здоровья"
        }

        return DockerDisplay(
            stateTitle: stateTitle,
            health: health,
            detail: detail,
            healthCheck: healthCheck,
            exitCode: exitCode,
            isFailed: state == "dead" || (state == "exited" && (exitCode ?? 0) != 0),
            isRestarting: state == "restarting",
            problemReason: problem
        )
    }

    struct Summary: Equatable {
        var running = 0
        var stopped = 0
        var restarting = 0
        var total: Int { running + stopped + restarting }
    }

    static func summary(of containers: [DockerContainer]) -> Summary {
        var result = Summary()
        for container in containers {
            if container.isRunning {
                result.running += 1
            } else if container.state == "restarting" {
                result.restarting += 1
            } else {
                result.stopped += 1
            }
        }
        return result
    }

    /// Containers that crashed, restart in a loop or fail their health check.
    static func problems(in containers: [DockerContainer]) -> [(container: DockerContainer, display: DockerDisplay)] {
        containers
            .map { (container: $0, display: display(for: $0)) }
            .filter { $0.display.problemReason != nil }
    }

    // MARK: Parsing

    /// "3 days (healthy)" -> ("3 days", healthy tag)
    private static func splitHealthSuffix(_ text: String) -> (String, DockerDisplay.Tag?) {
        guard let groups = match(#"^(.*?)\s*\(([^)]*)\)\s*$"#, in: text), groups.count == 2 else {
            return (text, nil)
        }
        let inner = groups[1].lowercased()
        let tag: DockerDisplay.Tag?
        if inner == "healthy" {
            tag = .init(title: "Проверка пройдена", health: .normal)
        } else if inner == "unhealthy" {
            tag = .init(title: "Проверка не пройдена", health: .warning)
        } else if inner.contains("starting") {
            tag = .init(title: "Идёт проверка", health: .neutral)
        } else {
            tag = nil // e.g. "Paused"
        }
        return (groups[0], tag)
    }

    /// "3 days" / "About an hour" / "Less than a second" -> Russian text.
    static func russianDuration(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if value == "less than a second" { return "меньше секунды" }
        var approximate = false
        if value.hasPrefix("about ") {
            approximate = true
            value.removeFirst("about ".count)
        }
        let parts = value.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let count: Int
        if parts[0] == "a" || parts[0] == "an" {
            count = 1
        } else if let number = Int(parts[0]) {
            count = number
        } else {
            return nil
        }
        var unit = String(parts[1])
        if unit.hasSuffix("s") { unit.removeLast() }

        let forms: [String: (one: String, few: String, many: String, genitive: String)] = [
            "second": ("секунда", "секунды", "секунд", "секунды"),
            "minute": ("минута", "минуты", "минут", "минуты"),
            "hour": ("час", "часа", "часов", "часа"),
            "day": ("день", "дня", "дней", "дня"),
            "week": ("неделя", "недели", "недель", "недели"),
            "month": ("месяц", "месяца", "месяцев", "месяца"),
            "year": ("год", "года", "лет", "года"),
        ]
        guard let form = forms[unit] else { return nil }
        if approximate, count == 1 { return "около \(form.genitive)" }
        var word = Format.plural(count, form.one, form.few, form.many)
        if word == form.one, let accusative = ["секунда": "секунду", "минута": "минуту", "неделя": "неделю"][word] {
            word = accusative // "21 минуту", not "21 минута"
        }
        return (approximate ? "около " : "") + "\(count) \(word)"
    }

    private static func restartDetail(code: Int?, duration: String?) -> String {
        var text = "Перезапускается"
        if let code { text += " после сбоя (код \(code))" }
        if let duration { text += ", \(duration) назад" }
        return text
    }

    private static func exitDetail(code: Int?, duration: String?) -> String {
        var text = "Остановлен"
        if let code, code != 0 { text += " с кодом \(code)" }
        if let duration { text += ", \(duration) назад" }
        return text
    }

    private static func match(_ pattern: String, in text: String) -> [String]? {
        guard
            let regex = try? NSRegularExpression(pattern: pattern),
            let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return (1..<result.numberOfRanges).map { index in
            Range(result.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
