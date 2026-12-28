import Charts
import SwiftUI

struct OverviewView: View {
    @Environment(AppServices.self) private var services
    let server: Server

    var body: some View {
        let state = services.monitoring.state(for: server.id)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                StatusSummary(server: server, state: state, refresh: {
                    services.monitoring.refreshNow(server.id)
                }, verifyKey: {
                    services.verifyHostKey(of: server)
                })

                if !server.monitoringEnabled {
                    SectionCard(title: "Мониторинг", systemImage: "chart.xyaxis.line") {
                        PanelEmptyState(
                            title: "Мониторинг выключен",
                            message: "Приложение опрашивает сервер, пока оно запущено. Включите мониторинг, чтобы видеть нагрузку, диски и сеть.",
                            systemImage: "chart.xyaxis.line"
                        ) {
                            Button("Включить мониторинг") { server.monitoringEnabled = true }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else if let latest = state.latest {
                    MetricGrid(sample: latest)
                    ChartsSection(history: state.history)
                    if !latest.disks.isEmpty { DisksSection(disks: latest.disks) }
                    ServicesSummary(state: state)
                } else if state.status == .unknown || state.isRefreshing {
                    ProgressView("Собираю метрики…")
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(20)
        }
    }
}

// MARK: - Status

private struct StatusSummary: View {
    let server: Server
    let state: ServerMonitorState
    let refresh: () -> Void
    let verifyKey: () -> Void

    private var keyIssue: HostKeyIssue? { server.monitoringEnabled ? state.hostKeyIssue : nil }

    var body: some View {
        NoticeBanner(health: health, title: title, message: message, systemImage: symbol) {
            HStack(spacing: 10) {
                // Always in the layout: otherwise the button next to it jumps on every poll.
                if server.monitoringEnabled {
                    ProgressView().controlSize(.small).opacity(state.isRefreshing ? 1 : 0)
                }
                if let keyIssue {
                    Button(action: verifyKey) {
                        Label(keyIssue == .rejected ? "Повторить проверку" : "Подтвердить ключ", systemImage: "lock.shield")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else if server.monitoringEnabled {
                    Button(action: refresh) {
                        Label("Обновить", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var health: Health {
        guard server.monitoringEnabled else { return .neutral }
        return keyIssue == nil ? state.status.health : .warning
    }

    private var symbol: String? {
        guard server.monitoringEnabled else { return "pause.circle.fill" }
        if keyIssue != nil { return "lock.trianglebadge.exclamationmark.fill" }
        switch state.status {
        case .unknown: return "clock"
        case .online: return "checkmark.circle.fill"
        case .offline(_, let reachable): return reachable ? "exclamationmark.triangle.fill" : "wifi.slash"
        }
    }

    private var title: String {
        guard server.monitoringEnabled else { return "Мониторинг выключен" }
        switch keyIssue {
        case .notConfirmed: return "Ключ хоста не подтверждён"
        case .rejected: return "Ключ хоста отклонён"
        case nil: break
        }
        switch state.status {
        case .unknown: return "Ожидание данных"
        case .online: return "Сервер онлайн"
        case .offline(_, let reachable): return reachable ? "SSH недоступен" : "Сервер недоступен"
        }
    }

    private var message: String? {
        guard server.monitoringEnabled else { return nil }
        switch keyIssue {
        case .notConfirmed:
            return "Мониторинг не подключается к серверу, пока вы не подтвердили его отпечаток: сам он ничего не принимает."
        case .rejected:
            return "Вы отклонили отпечаток (или не ответили вовремя). Подключений нет, пока вы не повторите проверку."
        case nil: break
        }
        switch state.status {
        case .offline(let reason, let reachable):
            var text = reachable ? "Порт отвечает, но подключиться по SSH не удалось: \(reason)" : "Порт не отвечает: \(reason)"
            if let since = state.offlineSince {
                text += " · с \(since.formatted(date: .omitted, time: .standard))"
            }
            if state.latest != nil { text += ". Ниже — последние известные данные." }
            return text
        default:
            guard let last = state.lastUpdate else { return nil }
            return "Обновлено в \(last.formatted(date: .omitted, time: .standard)) · опрос каждые \(server.monitoringInterval) с"
        }
    }
}

// MARK: - Metric cards

private struct MetricGrid: View {
    let sample: MetricsSample

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 220), spacing: Theme.gridSpacing)],
            spacing: Theme.gridSpacing
        ) {
            MetricCard(
                title: "Процессор",
                systemImage: "cpu",
                value: Format.percent(sample.cpuPercent),
                detail: "за последний интервал",
                progress: sample.cpuPercent.map { $0 / 100 },
                health: sample.cpuPercent.map(Health.usage) ?? .neutral
            )
            MetricCard(
                title: "Память",
                systemImage: "memorychip",
                value: Format.percent(sample.memPercent),
                detail: "\(Format.bytes(sample.memUsed)) из \(Format.bytes(sample.memTotal))",
                progress: sample.memPercent / 100,
                health: .usage(sample.memPercent)
            )
            if sample.swapTotal > 0 {
                let swapPercent = Double(sample.swapUsed) / Double(sample.swapTotal) * 100
                MetricCard(
                    title: "Подкачка",
                    systemImage: "square.stack.3d.up",
                    value: Format.percent(swapPercent),
                    detail: "\(Format.bytes(sample.swapUsed)) из \(Format.bytes(sample.swapTotal))",
                    progress: swapPercent / 100,
                    health: .usage(swapPercent)
                )
            }
            MetricCard(
                title: "Средняя нагрузка",
                systemImage: "speedometer",
                value: Format.decimal(sample.load1, fractionDigits: 2),
                detail: "5 мин \(Format.decimal(sample.load5, fractionDigits: 2)) · 15 мин \(Format.decimal(sample.load15, fractionDigits: 2))"
            )
            MetricCard(
                title: "Сеть",
                systemImage: "arrow.up.arrow.down",
                value: "↓ \(Format.rate(sample.netRxRate))",
                detail: "↑ \(Format.rate(sample.netTxRate))"
            )
            MetricCard(
                title: "Время работы",
                systemImage: "clock.arrow.circlepath",
                value: Format.uptime(sample.uptime),
                detail: "с последней перезагрузки"
            )
        }
    }
}

// MARK: - Charts

/// Chart series colors: blue family only, so green/orange/red keep their "state" meaning.
private enum ChartPalette {
    static let primary = Theme.accent
    static let secondary = Color.cyan
    static let tertiary = Color.gray
}

/// Picks one display unit for the whole network chart so axis ticks are round numbers.
private struct RateScale {
    let divisor: Double
    let unit: String

    init(history: [MetricsSample]) {
        let peak = history.flatMap { [$0.netRxRate ?? 0, $0.netTxRate ?? 0] }.max() ?? 0
        if peak >= 1_048_576 {
            divisor = 1_048_576
            unit = "МБ/с"
        } else if peak >= 1024 {
            divisor = 1024
            unit = "КБ/с"
        } else {
            divisor = 1
            unit = "Б/с"
        }
    }

    func label(_ scaled: Double) -> String {
        let whole = scaled.rounded() == scaled
        return Format.decimal(scaled, fractionDigits: whole ? 0 : 1) + " " + unit
    }
}

private struct ChartsSection: View {
    let history: [MetricsSample]

    var body: some View {
        VStack(spacing: Theme.spacing) {
            SectionCard(title: "Процессор и память", systemImage: "cpu") {
                Chart {
                    ForEach(history) { sample in
                        if let cpu = sample.cpuPercent {
                            LineMark(x: .value("Время", sample.date), y: .value("Загрузка, %", cpu), series: .value("Метрика", "Процессор"))
                                .foregroundStyle(by: .value("Метрика", "Процессор"))
                        }
                        LineMark(x: .value("Время", sample.date), y: .value("Загрузка, %", sample.memPercent), series: .value("Метрика", "Память"))
                            .foregroundStyle(by: .value("Метрика", "Память"))
                    }
                }
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0.0, 25, 50, 75, 100]) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let percent = value.as(Double.self) { Text(Format.percent(percent)) }
                        }
                    }
                }
                .timeAxis()
                .chartForegroundStyleScale(["Процессор": ChartPalette.primary, "Память": ChartPalette.secondary])
                .chartLegend(position: .bottom, alignment: .leading)
                .frame(height: 170)
            }

            SectionCard(title: "Сетевой трафик", systemImage: "arrow.up.arrow.down") {
                let scale = RateScale(history: history)
                Chart {
                    ForEach(history) { sample in
                        if let rx = sample.netRxRate {
                            LineMark(x: .value("Время", sample.date), y: .value("Скорость", rx / scale.divisor), series: .value("Направление", "Входящий"))
                                .foregroundStyle(by: .value("Направление", "Входящий"))
                        }
                        if let tx = sample.netTxRate {
                            LineMark(x: .value("Время", sample.date), y: .value("Скорость", tx / scale.divisor), series: .value("Направление", "Исходящий"))
                                .foregroundStyle(by: .value("Направление", "Исходящий"))
                        }
                    }
                }
                .chartYScale(domain: .automatic(includesZero: true))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let scaled = value.as(Double.self) { Text(scale.label(scaled)) }
                        }
                    }
                }
                .timeAxis()
                .chartForegroundStyleScale(["Входящий": ChartPalette.primary, "Исходящий": ChartPalette.secondary])
                .chartLegend(position: .bottom, alignment: .leading)
                .frame(height: 150)
            }

            SectionCard(title: "Средняя нагрузка", systemImage: "speedometer") {
                Chart {
                    ForEach(history) { sample in
                        LineMark(x: .value("Время", sample.date), y: .value("Нагрузка", sample.load1), series: .value("Период", "1 мин"))
                            .foregroundStyle(by: .value("Период", "1 мин"))
                        LineMark(x: .value("Время", sample.date), y: .value("Нагрузка", sample.load5), series: .value("Период", "5 мин"))
                            .foregroundStyle(by: .value("Период", "5 мин"))
                        LineMark(x: .value("Время", sample.date), y: .value("Нагрузка", sample.load15), series: .value("Период", "15 мин"))
                            .foregroundStyle(by: .value("Период", "15 мин"))
                    }
                }
                .chartYScale(domain: .automatic(includesZero: true))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let load = value.as(Double.self) { Text(Format.decimal(load, fractionDigits: load.rounded() == load ? 0 : 1)) }
                        }
                    }
                }
                .timeAxis()
                .chartForegroundStyleScale(["1 мин": ChartPalette.primary, "5 мин": ChartPalette.secondary, "15 мин": ChartPalette.tertiary])
                .chartLegend(position: .bottom, alignment: .leading)
                .frame(height: 140)
            }
        }
    }
}

private extension View {
    /// Hours and minutes on the time axis.
    func timeAxis() -> some View {
        chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
    }
}

// MARK: - Disks & services

private struct DisksSection: View {
    let disks: [DiskUsage]

    var body: some View {
        SectionCard(title: "Диски", systemImage: "internaldrive") {
            ForEach(disks) { disk in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(disk.mount).font(.callout.weight(.medium))
                        Text(disk.filesystem).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text("\(Format.bytes(disk.used)) из \(Format.bytes(disk.total)) · \(Format.percent(disk.percent))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HealthBar(value: disk.percent / 100, health: .usage(disk.percent))
                }
            }
        }
    }
}

private struct ServicesSummary: View {
    let state: ServerMonitorState

    var body: some View {
        SectionCard(title: "Службы", systemImage: "shippingbox") {
            dockerRow
            if let failed = state.failedUnits {
                if failed.isEmpty {
                    StateRow(health: .normal, text: "systemd: упавших служб нет")
                } else {
                    StateRow(
                        health: .critical,
                        text: "systemd: упавших служб — \(failed.count)",
                        symbol: "xmark.octagon.fill"
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var dockerRow: some View {
        switch state.dockerAvailability {
        case .unknown:
            StateRow(health: .neutral, text: "Docker: данные собираются…", symbol: "clock")
        case .notInstalled:
            StateRow(health: .neutral, text: "Docker не установлен", symbol: "shippingbox")
        case .unavailable(let message):
            StateRow(health: .warning, text: "Docker недоступен: \(message)")
        case .available:
            let summary = DockerPresentation.summary(of: state.containers)
            let problems = DockerPresentation.problems(in: state.containers)
            let health: Health = problems.contains { $0.display.isFailed } ? .critical : (problems.isEmpty ? .normal : .warning)
            let tail = problems.isEmpty ? "" : " · требуют внимания: \(problems.count)"
            StateRow(
                health: health,
                text: "Docker: работает \(summary.running) из \(summary.total)\(tail)",
                symbol: health == .normal ? "checkmark.circle.fill" : nil
            )
        }
    }
}
