import Foundation

/// Remote script that prints all metrics in `@@SECTION`-delimited blocks, and the parser for its output.
enum MetricsScript {
    /// `extended` also collects Docker containers and failed systemd units (heavier, so done less often).
    static func command(extended: Bool) -> String {
        var script = """
        echo '@@STAT'; head -n1 /proc/stat 2>/dev/null
        echo '@@LOADAVG'; cat /proc/loadavg 2>/dev/null
        echo '@@MEMINFO'; grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SReclaimable|SwapTotal|SwapFree):' /proc/meminfo 2>/dev/null
        echo '@@UPTIME'; cat /proc/uptime 2>/dev/null
        echo '@@NET'; cat /proc/net/dev 2>/dev/null
        echo '@@DF'; df -P -B1 -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null || df -P -B1 2>/dev/null || df -Pk 2>/dev/null | awk 'NR>1{printf "%s %.0f %.0f %.0f %s %s\\n", $1, $2*1024, $3*1024, $4*1024, $5, $6}'
        """
        if extended {
            script += """

            echo '@@DOCKER'
            if ! command -v docker >/dev/null 2>&1; then
              echo 'NONE'
            elif OUT="$(docker ps -a --format '{{json .}}' 2>&1)"; then
              if [ -n "$OUT" ]; then printf '%s\\n' "$OUT"; fi
            else
              echo "ERROR: $(printf '%s' "$OUT" | head -n1)"
            fi
            echo '@@FAILED'
            if command -v systemctl >/dev/null 2>&1; then
              systemctl list-units --type=service --state=failed --no-legend --plain 2>/dev/null
            else
              echo 'NONE'
            fi
            """
        }
        script += "\necho '@@END'"
        return shellScript(script)
    }
}

enum DockerAvailability: Equatable, Sendable {
    case unknown
    case notInstalled
    case unavailable(String)
    case available
}

enum MetricsParser {
    struct Parsed: Sendable {
        var cpuTotal: UInt64?
        var cpuBusy: UInt64?
        var load: (Double, Double, Double)?
        var memTotal: UInt64 = 0
        var memUsed: UInt64 = 0
        var swapTotal: UInt64 = 0
        var swapUsed: UInt64 = 0
        var uptime: TimeInterval?
        var netRx: UInt64?
        var netTx: UInt64?
        var disks: [DiskUsage] = []
        /// `nil` when the extended section was not collected on this tick.
        var docker: (availability: DockerAvailability, containers: [DockerContainer])?
        var failedUnits: [FailedUnit]?
        /// `true` if the end marker was seen (output was not cut off).
        var complete = false
    }

    static func parse(_ output: String) -> Parsed {
        var parsed = Parsed()
        let sections = split(output)
        parsed.complete = sections["END"] != nil

        if let stat = sections["STAT"]?.first(where: { $0.hasPrefix("cpu ") }) {
            let values = stat.split(whereSeparator: { $0 == " " }).dropFirst().compactMap { UInt64($0) }
            if values.count >= 4 {
                let idle = values[3] + (values.count > 4 ? values[4] : 0) // idle + iowait
                let total = values.prefix(8).reduce(0, +)
                parsed.cpuTotal = total
                parsed.cpuBusy = total >= idle ? total - idle : 0
            }
        }

        if let line = sections["LOADAVG"]?.first {
            let parts = line.split(separator: " ").prefix(3).compactMap { Double($0) }
            if parts.count == 3 { parsed.load = (parts[0], parts[1], parts[2]) }
        }

        if let lines = sections["MEMINFO"] {
            var info: [String: UInt64] = [:]
            for line in lines {
                let parts = line.split(whereSeparator: { $0 == ":" || $0 == " " })
                if parts.count >= 2, let kb = UInt64(parts[1]) { info[String(parts[0])] = kb * 1024 }
            }
            let total = info["MemTotal"] ?? 0
            let reclaimable: UInt64 = (info["MemFree"] ?? 0) + (info["Buffers"] ?? 0) + (info["Cached"] ?? 0) + (info["SReclaimable"] ?? 0)
            let available: UInt64 = info["MemAvailable"] ?? reclaimable
            parsed.memTotal = total
            parsed.memUsed = total > available ? total - available : 0
            parsed.swapTotal = info["SwapTotal"] ?? 0
            let swapFree = info["SwapFree"] ?? 0
            parsed.swapUsed = parsed.swapTotal > swapFree ? parsed.swapTotal - swapFree : 0
        }

        if let line = sections["UPTIME"]?.first, let first = line.split(separator: " ").first, let seconds = Double(first) {
            parsed.uptime = seconds
        }

        if let lines = sections["NET"] {
            var rx: UInt64 = 0
            var tx: UInt64 = 0
            var found = false
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                guard countsTowardsTraffic(interface: name) else { continue }
                let fields = line[line.index(after: colon)...].split(separator: " ").compactMap { UInt64($0) }
                guard fields.count >= 9 else { continue }
                rx &+= fields[0]
                tx &+= fields[8]
                found = true
            }
            if found {
                parsed.netRx = rx
                parsed.netTx = tx
            }
        }

        if let lines = sections["DF"] {
            parsed.disks = parseDisks(lines)
        }

        if let lines = sections["DOCKER"] {
            parsed.docker = parseDocker(lines)
        }

        if let lines = sections["FAILED"] {
            if lines.first == "NONE" {
                parsed.failedUnits = []
            } else {
                parsed.failedUnits = lines.compactMap(parseFailedUnit)
            }
        }
        return parsed
    }

    /// Turns parsed counters + the previous reading into a chart point.
    static func makeSample(
        from parsed: Parsed,
        previous: RawCounters?,
        now: Date
    ) -> (sample: MetricsSample, counters: RawCounters) {
        var sample = MetricsSample(date: now)
        sample.memTotal = parsed.memTotal
        sample.memUsed = parsed.memUsed
        sample.swapTotal = parsed.swapTotal
        sample.swapUsed = parsed.swapUsed
        sample.uptime = parsed.uptime ?? 0
        sample.disks = parsed.disks
        if let load = parsed.load {
            sample.load1 = load.0
            sample.load5 = load.1
            sample.load15 = load.2
        }

        let counters = RawCounters(
            date: now,
            cpuTotal: parsed.cpuTotal ?? 0,
            cpuBusy: parsed.cpuBusy ?? 0,
            netRx: parsed.netRx ?? 0,
            netTx: parsed.netTx ?? 0
        )

        if let previous {
            if parsed.cpuTotal != nil, counters.cpuTotal > previous.cpuTotal {
                let totalDelta = Double(counters.cpuTotal - previous.cpuTotal)
                let busyDelta = counters.cpuBusy >= previous.cpuBusy ? Double(counters.cpuBusy - previous.cpuBusy) : 0
                sample.cpuPercent = min(100, max(0, busyDelta / totalDelta * 100))
            }
            let dt = now.timeIntervalSince(previous.date)
            if parsed.netRx != nil, dt > 0 {
                // Counter went backwards (reboot / wrap): report 0 for this tick.
                sample.netRxRate = counters.netRx >= previous.netRx ? Double(counters.netRx - previous.netRx) / dt : 0
                sample.netTxRate = counters.netTx >= previous.netTx ? Double(counters.netTx - previous.netTx) / dt : 0
            }
        }
        return (sample, counters)
    }

    // MARK: - Helpers

    private static func split(_ output: String) -> [String: [String]] {
        var sections: [String: [String]] = [:]
        var current: String?
        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = String(rawLine).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("@@") {
                current = String(line.dropFirst(2))
                sections[current!] = []
            } else if let current, !line.trimmingCharacters(in: .whitespaces).isEmpty {
                sections[current, default: []].append(line)
            }
        }
        return sections
    }

    private static func countsTowardsTraffic(interface name: String) -> Bool {
        if name == "lo" { return false }
        for prefix in ["veth", "docker", "br-", "virbr", "cali", "flannel", "cni"] where name.hasPrefix(prefix) {
            return false
        }
        return true
    }

    private static func parseDisks(_ lines: [String]) -> [DiskUsage] {
        var disks: [DiskUsage] = []
        var seenDevices: Set<String> = []
        for line in lines {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            // Filesystem 1-blocks Used Available Capacity Mounted-on(may contain spaces)
            guard parts.count >= 6, let total = UInt64(parts[1]), let used = UInt64(parts[2]) else { continue }
            let filesystem = String(parts[0])
            guard filesystem.hasPrefix("/"), !filesystem.hasPrefix("/dev/loop") else { continue }
            guard total > 0, seenDevices.insert(filesystem).inserted else { continue }
            let mount = parts[5...].joined(separator: " ")
            disks.append(DiskUsage(filesystem: filesystem, mount: mount, total: total, used: used))
        }
        return disks
    }

    private static func parseDocker(_ lines: [String]) -> (DockerAvailability, [DockerContainer]) {
        if lines.first == "NONE" { return (.notInstalled, []) }
        if let first = lines.first, first.hasPrefix("ERROR:") {
            let message = first.dropFirst("ERROR:".count).trimmingCharacters(in: .whitespaces)
            return (.unavailable(message.isEmpty ? "docker недоступен" : message), [])
        }
        let containers: [DockerContainer] = lines.compactMap { line in
            guard
                let data = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let id = object["ID"] as? String
            else { return nil }
            return DockerContainer(
                id: id,
                name: (object["Names"] as? String ?? id).split(separator: ",").first.map(String.init) ?? id,
                image: object["Image"] as? String ?? "",
                state: (object["State"] as? String ?? "").lowercased(),
                status: object["Status"] as? String ?? ""
            )
        }
        return (.available, containers)
    }

    private static func parseFailedUnit(_ line: String) -> FailedUnit? {
        var tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if tokens.first == "●" || tokens.first == "*" { tokens.removeFirst() }
        guard let name = tokens.first, name.contains(".") else { return nil }
        let description = tokens.dropFirst(4).joined(separator: " ")
        return FailedUnit(name: name, description: description)
    }
}
