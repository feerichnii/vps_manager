import Charts
import SwiftUI

struct StatusDot: View {
    let status: ServerStatus
    var monitored = true

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .help(help)
    }

    private var color: Color {
        guard monitored else { return .gray.opacity(0.4) }
        switch status {
        case .unknown: return .gray
        case .online: return .green
        case .offline(_, let reachable): return reachable ? .orange : .red
        }
    }

    private var help: String {
        guard monitored else { return "Мониторинг выключен" }
        switch status {
        case .unknown: return "Нет данных"
        case .online: return "Онлайн"
        case .offline(let reason, let reachable):
            return (reachable ? "Хост отвечает, но SSH недоступен: " : "Хост недоступен: ") + reason
        }
    }
}

struct OverviewView: View {
    @Environment(AppServices.self) private var services
    let server: Server

    var body: some View {
        let state = services.monitoring.state(for: server.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                StatusBanner(server: server, state: state) {
                    services.monitoring.refreshNow(server.id)
                }

                if !server.monitoringEnabled {
                    ContentUnavailableView {
                        Label("Мониторинг выключен", systemImage: "chart.xyaxis.line")
                    } description: {
                        Text("Приложение опрашивает сервер, пока оно запущено.")
                    } actions: {
                        Button("Включить мониторинг") { server.monitoringEnabled = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else if let latest = state.latest {
                    MetricTiles(sample: latest)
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

private struct StatusBanner: View {
    let server: Server
    let state: ServerMonitorState
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            StatusDot(status: state.status, monitored: server.monitoringEnabled)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            if state.isRefreshing { ProgressView().controlSize(.small) }
            if server.monitoringEnabled {
                Button {
                    refresh()
                } label: {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(statusColor.opacity(0.35), lineWidth: 1)
        }
    }

    private var title: String {
        guard server.monitoringEnabled else { return "Мониторинг выключен" }
        switch state.status {
        case .unknown: return "Ожидание данных"
        case .online: return "Онлайн"
        case .offline(_, let reachable): return reachable ? "SSH недоступен" : "Сервер недоступен"
        }
    }

    private var statusColor: Color {
        guard server.monitoringEnabled else { return .secondary }
        switch state.status {
        case .unknown: return .secondary
        case .online: return .green
        case .offline(_, let reachable): return reachable ? .orange : .red
        }
    }

    private var subtitle: String? {
        guard server.monitoringEnabled else { return nil }
        switch state.status {
        case .offline(let reason, let reachable):
            let prefix = reachable ? "Порт отвечает, но подключиться по SSH не удалось" : "Порт не отвечает"
            var text = "\(prefix): \(reason)"
            if let since = state.offlineSince {
                text += " · с \(since.formatted(date: .omitted, time: .standard))"
            }
            return text
        default:
            if let last = state.lastUpdate {
                return "Обновлено в \(last.formatted(date: .omitted, time: .standard)) · каждые \(server.monitoringInterval) с"
            }
            return nil
        }
    }
}

// MARK: - Tiles

private struct MetricTiles: View {
    let sample: MetricsSample

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
            Tile(title: "CPU", systemImage: "cpu", value: Format.percent(sample.cpuPercent), progress: sample.cpuPercent.map { $0 / 100 }, tint: .blue)
            Tile(
                title: "Память",
                systemImage: "memorychip",
                value: Format.percent(sample.memPercent),
                detail: "\(Format.bytes(sample.memUsed)) из \(Format.bytes(sample.memTotal))",
                progress: sample.memPercent / 100,
                tint: .green
            )
            Tile(
                title: "Средняя нагрузка",
                systemImage: "speedometer",
                value: String(format: "%.2f", sample.load1),
                detail: String(format: "5м %.2f · 15м %.2f", sample.load5, sample.load15)
            )
            Tile(
                title: "Время работы",
                systemImage: "clock.arrow.circlepath",
                value: Format.uptime(sample.uptime),
                tint: .orange
            )
            Tile(
                title: "Сеть",
                systemImage: "arrow.up.arrow.down",
                value: "↓ \(Format.rate(sample.netRxRate))",
                detail: "↑ \(Format.rate(sample.netTxRate))",
                tint: .cyan
            )
            if sample.swapTotal > 0 {
                Tile(
                    title: "Swap",
                    systemImage: "square.stack.3d.up",
                    value: Format.percent(Double(sample.swapUsed) / Double(sample.swapTotal) * 100),
                    detail: "\(Format.bytes(sample.swapUsed)) из \(Format.bytes(sample.swapTotal))",
                    tint: .pink
                )
            }
        }
    }
}

private struct Tile: View {
    let title: String
    let systemImage: String
    let value: String
    var detail: String?
    var progress: Double?
    var tint: Color = .accentColor

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.title3.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title2.monospacedDigit().weight(.semibold))
                if let progress {
                    ProgressView(value: min(1, max(0, progress)))
                        .tint(progress > 0.9 ? .red : progress > 0.75 ? .orange : tint)
                }
                if let detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.white.opacity(0.07), lineWidth: 1)
        }
    }
}

// MARK: - Charts

private struct ChartsSection: View {
    let history: [MetricsSample]

    var body: some View {
        VStack(spacing: 14) {
            SectionCard(title: "CPU и память, %") {
                Chart {
                    ForEach(history) { sample in
                        if let cpu = sample.cpuPercent {
                            LineMark(x: .value("Время", sample.date), y: .value("%", cpu), series: .value("Метрика", "CPU"))
                                .foregroundStyle(by: .value("Метрика", "CPU"))
                        }
                        LineMark(x: .value("Время", sample.date), y: .value("%", sample.memPercent), series: .value("Метрика", "Память"))
                            .foregroundStyle(by: .value("Метрика", "Память"))
                    }
                }
                .chartYScale(domain: 0...100)
                .chartForegroundStyleScale(["CPU": .blue, "Память": .green])
                .frame(height: 160)
            }

            SectionCard(title: "Сетевой трафик") {
                Chart {
                    ForEach(history) { sample in
                        if let rx = sample.netRxRate {
                            LineMark(x: .value("Время", sample.date), y: .value("Б/с", rx), series: .value("Направление", "Входящий"))
                                .foregroundStyle(by: .value("Направление", "Входящий"))
                        }
                        if let tx = sample.netTxRate {
                            LineMark(x: .value("Время", sample.date), y: .value("Б/с", tx), series: .value("Направление", "Исходящий"))
                                .foregroundStyle(by: .value("Направление", "Исходящий"))
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let rate = value.as(Double.self) { Text(Format.rate(rate)) }
                        }
                    }
                }
                .chartForegroundStyleScale(["Входящий": .blue, "Исходящий": .green])
                .frame(height: 140)
            }

            SectionCard(title: "Средняя нагрузка") {
                Chart {
                    ForEach(history) { sample in
                        LineMark(x: .value("Время", sample.date), y: .value("Load", sample.load1), series: .value("Период", "1 мин"))
                            .foregroundStyle(by: .value("Период", "1 мин"))
                        LineMark(x: .value("Время", sample.date), y: .value("Load", sample.load5), series: .value("Период", "5 мин"))
                            .foregroundStyle(by: .value("Период", "5 мин"))
                        LineMark(x: .value("Время", sample.date), y: .value("Load", sample.load15), series: .value("Период", "15 мин"))
                            .foregroundStyle(by: .value("Период", "15 мин"))
                    }
                }
                .chartForegroundStyleScale(["1 мин": .blue, "5 мин": .green, "15 мин": .orange])
                .frame(height: 120)
            }
        }
    }
}

// MARK: - Disks & services

private struct DisksSection: View {
    let disks: [DiskUsage]

    var body: some View {
        SectionCard(title: "Диски") {
            ForEach(disks) { disk in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(disk.mount).font(.callout.weight(.medium))
                        Text(disk.filesystem).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Format.bytes(disk.used)) из \(Format.bytes(disk.total)) · \(Format.percent(disk.percent))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(1, disk.percent / 100))
                        .tint(disk.percent > 90 ? .red : disk.percent > 80 ? .orange : .accentColor)
                }
            }
        }
    }
}

private struct ServicesSummary: View {
    let state: ServerMonitorState

    var body: some View {
        SectionCard(title: "Сервисы") {
            switch state.dockerAvailability {
            case .unknown:
                Label("Docker: собираю данные…", systemImage: "shippingbox").foregroundStyle(.secondary)
            case .notInstalled:
                Label("Docker не установлен", systemImage: "shippingbox").foregroundStyle(.secondary)
            case .unavailable(let message):
                Label("Docker недоступен: \(message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            case .available:
                let running = state.containers.filter(\.isRunning).count
                Label(
                    "Docker: запущено \(running) из \(state.containers.count) контейнеров",
                    systemImage: "shippingbox"
                )
            }
            if let failed = state.failedUnits {
                if failed.isEmpty {
                    Label("systemd: упавших сервисов нет", systemImage: "checkmark.circle").foregroundStyle(.green)
                } else {
                    Label("systemd: упавших сервисов — \(failed.count)", systemImage: "xmark.octagon")
                        .foregroundStyle(.red)
                }
            }
        }
    }
}
