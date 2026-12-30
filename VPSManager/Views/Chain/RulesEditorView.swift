import SwiftUI
import UniformTypeIdentifiers

/// Unsaved edits are mirrored into `AppServices.rulesDrafts`, so switching nodes or screens does not lose them.
struct RulesDraft: Equatable {
    /// Revision the edits were made on; a draft for another revision is not restored.
    let revision: String
    let rules: [RoutingRule]
    let defaultTarget: String
}

/// Rules of one node, edited as a local copy and sent to the server as a whole set (`rules replace --if-revision`),
/// then applied. The server is the source of truth: if someone changed the rules meanwhile, the save is refused
/// and the editor reloads.
struct RulesEditorView: View {
    @Environment(AppServices.self) private var services
    let server: ServerConfig
    let role: ChainRole

    @State private var loaded: RulesSet?
    @State private var targets: [String] = ["direct"]
    @State private var rules: [RoutingRule] = []
    @State private var defaultTarget = "direct"
    @State private var history: [HistoryEntry] = []
    @State private var loading = false
    @State private var loadError: String?
    /// The server holds rules that mihomo does not use yet (a previous apply failed).
    @State private var serverPending = false
    @State private var historyError: String?
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?
    @State private var showHistory = false

    // New rule form.
    @State private var newMatch: RuleMatch = .domainSuffix
    @State private var newValue = ""
    @State private var newTarget = "direct"

    // Route check.
    @State private var routeQuery = ""
    @State private var routeAnswer: String?

    // Bulk add (paste or file) and the table filter.
    @State private var showBulk = false
    @State private var filter = ""

    private var client: RulesdClient { RulesdClient(pool: services.pool) }

    private var isDirty: Bool {
        guard let loaded else { return false }
        return loaded.rules != rules || loaded.default != defaultTarget
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacing) {
            if loaded != nil {
                header
                if serverPending, !isDirty, !busy {
                    NoticeBanner(
                        health: .warning,
                        title: "Правила сохранены, но не применены",
                        message: "Сервер работает по прежним правилам. Нажмите «Применить», чтобы повторить."
                    )
                } else if let notice {
                    NoticeBanner(health: .normal, title: notice)
                }
                rulesTable.disabled(busy)
                addRow.disabled(busy)
                routeCheck
            } else if let loadError {
                // Never show an empty table here: it would read as "no rules, everything goes direct".
                PanelEmptyState(
                    title: "Не удалось загрузить правила",
                    message: loadError,
                    systemImage: "exclamationmark.triangle.fill",
                    health: .critical
                ) {
                    Button("Повторить") { Task { await reload() } }
                        .disabled(loading)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Загружаю правила с «\(server.name)»…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            }
        }
        .task(id: server.id) { await reload() }
        .onChange(of: rules) { _, _ in storeDraft() }
        .onChange(of: defaultTarget) { _, _ in storeDraft() }
        .errorAlert(message: $error)
        .sheet(isPresented: $showHistory) { historySheet }
        .sheet(isPresented: $showBulk) {
            BulkRulesSheet(targets: targets, initialTarget: newTarget, existing: rules) { added in
                rules.append(contentsOf: added)
                notice = "Добавлено правил: \(added.count). Нажмите «Применить», чтобы отправить на сервер."
            }
        }
    }

    private var moveHandler: ((IndexSet, Int) -> Void)? {
        filter.isEmpty ? { rules.move(fromOffsets: $0, toOffset: $1) } : nil
    }

    /// Rules shown in the table; an empty filter shows them all. Deleting and retargeting work on the filtered
    /// rows too, because the rows bind to the rules by identity.
    private var visibleRules: [(offset: Int, element: RoutingRule)] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return Array(rules.enumerated()).filter {
            needle.isEmpty || $0.element.value.lowercased().contains(needle) || $0.element.outbound.lowercased().contains(needle)
        }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Правила \(role.title) · \(server.name)").font(.headline)
                Text("Проверяются сверху вниз, срабатывает первое совпадение. Остальное идёт по маршруту по умолчанию.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // A separate row: next to the title the controls squeeze it to nothing in a narrow window.
            HStack(spacing: 12) {
                Picker("По умолчанию", selection: $defaultTarget) {
                    ForEach(targets, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 220)
                Spacer(minLength: 0)
                if loading || busy { ProgressView().controlSize(.small) }
                Button("История…") {
                    Task { await loadHistory() }
                }
                Button("Отменить правки") { resetToLoaded() }
                    .disabled(!isDirty || busy)
                Button("Применить") { Task { await save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!(isDirty || serverPending) || busy)
            }
        }
    }

    private var rulesTable: some View {
        Group {
            if rules.isEmpty {
                PanelEmptyState(
                    title: "Правил нет",
                    message: "Весь трафик идёт по маршруту «\(defaultTarget)». Добавьте правило ниже.",
                    systemImage: "arrow.triangle.branch"
                )
                .panel()
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: Theme.spaceM) {
                        Text("#").frame(minWidth: 22, alignment: .trailing)
                        Text("Тип").frame(minWidth: 120, idealWidth: 140, alignment: .leading)
                        Text("Значение")
                        Spacer(minLength: Theme.spaceS)
                        Text("Маршрут").frame(minWidth: 120, idealWidth: 150, alignment: .leading)
                        Color.clear.frame(width: 24)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.surfaceRaised)

                    if rules.count > 8 || !filter.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Найти по значению или маршруту", text: $filter)
                                .textFieldStyle(.plain)
                            if !filter.isEmpty {
                                Text("\(visibleRules.count) из \(rules.count)").font(.caption).foregroundStyle(.secondary)
                                Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.surfaceRaised)
                    }
                    let shown = visibleRules
                    List {
                        ForEach(shown, id: \.element.id) { item in
                            RuleRow(index: item.offset, rule: binding(for: item.element), targets: targets) {
                                rules.removeAll { $0.id == item.element.id }
                            }
                        }
                        // Reordering is meaningful only for the whole list; a filtered view cannot express it.
                        .onMove(perform: moveHandler)
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .scrollContentBackground(.hidden)
                    // Inside the page's ScrollView a List has no natural height: grow with the rules up to a limit.
                    .frame(height: min(max(CGFloat(shown.count) * 36 + 20, 120), 560))
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                        .strokeBorder(Theme.border, lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            }
        }
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            addForm
            if let hint = RuleInput.hint(newValue, match: newMatch) {
                Text(hint).font(.caption).foregroundStyle(Health.warning.color)
            }
        }
        .panel(padding: 10)
    }

    private var addForm: some View {
        HStack(spacing: 8) {
            Picker("", selection: $newMatch) {
                ForEach(RuleMatch.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 190)
            TextField(newMatch == .ipCIDR ? "203.0.113.0/24" : "example.com", text: $newValue)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .onSubmit(addRule)
            Picker("", selection: $newTarget) {
                ForEach(targets, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 160)
            Button("Добавить", action: addRule)
                .disabled(RuleInput.normalize(newValue, match: newMatch) == nil)
            Button("Списком…") { showBulk = true }
                .help("Вставить список доменов или сетей, или загрузить из файла")
        }
    }

    private var routeCheck: some View {
        HStack(spacing: 8) {
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            TextField("Куда пойдёт… (домен или IP)", text: $routeQuery)
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await checkRoute() } }
            Button("Проверить") { Task { await checkRoute() } }
                .disabled(routeQuery.trimmingCharacters(in: .whitespaces).isEmpty)
            if let routeAnswer {
                Text(routeAnswer).font(.callout).textSelection(.enabled)
            }
        }
        .help("Проверяет применённые правила на сервере, не локальные правки")
    }

    private var historySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("История применений · \(server.name)").font(.headline)
            if history.isEmpty {
                Text("Пусто").foregroundStyle(.secondary)
            }
            List(history) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.date.map { $0.formatted(date: .abbreviated, time: .standard) } ?? entry.at)
                        Text("\(entry.rules) \(Format.plural(entry.rules, "правило", "правила", "правил")) · по умолчанию \(entry.default)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if entry.applied {
                        StatusPill(text: "работает сейчас", health: .normal)
                    } else {
                        Button("Откатить") { Task { await rollback(entry) } }
                            .disabled(busy)
                    }
                }
            }
            .frame(minHeight: 260)
            HStack {
                Spacer()
                Button("Закрыть") { showHistory = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .errorAlert(message: $historyError)
    }

    // MARK: Actions

    private func binding(for rule: RoutingRule) -> Binding<RoutingRule> {
        Binding(
            get: { rules.first { $0.id == rule.id } ?? rule },
            set: { new in
                if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = new }
            }
        )
    }

    private func addRule() {
        guard let value = RuleInput.normalize(newValue, match: newMatch) else { return }
        let rule = RoutingRule(match: newMatch, value: value, outbound: newTarget)
        guard !rules.contains(where: { $0.id == rule.id }) else {
            error = "Такое правило уже есть"
            return
        }
        rules.append(rule)
        newValue = ""
    }

    private func storeDraft() {
        guard let loaded else { return }
        services.rulesDrafts[server.id] = isDirty
            ? RulesDraft(revision: loaded.revision, rules: rules, defaultTarget: defaultTarget)
            : nil
        if isDirty { notice = nil }
    }

    private func resetToLoaded() {
        guard let loaded else { return }
        rules = loaded.rules
        defaultTarget = loaded.default
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            async let node = client.node(on: server)
            async let set = client.rules(on: server)
            let (n, r) = try await (node, set)
            let pending = (try? await client.diff(on: server))?.pending ?? false
            let draft = services.rulesDrafts[server.id]
            let restored = draft.flatMap { $0.revision == r.revision ? $0 : nil }
            targets = n.targets
            loaded = r
            rules = restored?.rules ?? r.rules
            defaultTarget = restored?.defaultTarget ?? r.default
            serverPending = pending
            loadError = nil
            if draft != nil, restored == nil {
                services.rulesDrafts[server.id] = nil
                error = error ?? "Правила на сервере изменились, поэтому несохранённые правки к ним не восстановлены."
            }
            if !targets.contains(newTarget) { newTarget = targets.first ?? "direct" }
        } catch {
            if Task.isCancelled { return } // the user left the screen
            if loaded == nil { loadError = describe(error) } else { self.error = describe(error) }
        }
    }

    private func save() async {
        guard let loaded else { return }
        busy = true
        defer { busy = false }
        do {
            if isDirty {
                _ = try await client.replaceRules(
                    RulesReplacement(default: defaultTarget, rules: rules), ifRevision: loaded.revision, on: server
                )
                services.rulesDrafts[server.id] = nil // the edits are on the server now, even if apply fails
            }
            let applied = try await client.apply(on: server)
            notice = applied.warnings.isEmpty ? "Правила применены" : "Применено с предупреждениями: " + applied.warnings.joined(separator: "; ")
            await reload()
            services.chainStatus.refreshNow()
        } catch let failure as RulesdError where failure.code == "revision_conflict" {
            error = "Правила на сервере изменились, пока вы редактировали. Загружаю актуальную версию — повторите правки."
            await reload()
        } catch {
            self.error = describe(error)
            // replace may have succeeded and only apply failed: show what is on the server now.
            await reload()
        }
    }

    private func checkRoute() async {
        let query = RuleInput.routeTarget(routeQuery)
        guard !query.isEmpty else { return }
        do {
            let route = try await client.route(query, on: server)
            var text = route.match.map { "правило №\($0.index + 1) (\($0.rule.value))" } ?? "по умолчанию"
            text += " → \(route.outbound)"
            if let resolved = route.resolved, resolved != route.outbound { text += " → \(resolved)" }
            if let issue = route.resolvedError { text += " (\(issue))" }
            routeAnswer = text
        } catch {
            routeAnswer = describe(error)
        }
    }

    private func loadHistory() async {
        do {
            history = try await client.history(on: server).entries
            showHistory = true
        } catch {
            self.error = describe(error)
        }
    }

    private func rollback(_ entry: HistoryEntry) async {
        busy = true
        defer { busy = false }
        do {
            _ = try await client.rollback(to: entry.id, on: server)
            history = try await client.history(on: server).entries
            services.rulesDrafts[server.id] = nil
            await reload()
            notice = "Откат выполнен"
            services.chainStatus.refreshNow()
        } catch {
            historyError = describe(error) // an alert of the page would wait behind this sheet
        }
    }
}

private struct RuleRow: View {
    let index: Int
    @Binding var rule: RoutingRule
    let targets: [String]
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.spaceM) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 22, alignment: .trailing)
            Text(rule.match.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 120, idealWidth: 140, alignment: .leading)
            Text(rule.value)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Theme.spaceS)
            Picker("", selection: $rule.outbound) {
                ForEach(targets.contains(rule.outbound) ? targets : targets + [rule.outbound], id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(minWidth: 120, idealWidth: 150)
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Удалить правило")
        }
        .padding(.vertical, 2)
    }
}

/// Client-side normalization mirroring the server (rules.NormalizeValue / NormalizeCIDR), so the user sees the final
/// value before saving. The server still validates everything.
enum RuleInput {
    static func normalize(_ raw: String, match: RuleMatch) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch match {
        case .domain, .domainSuffix:
            value = host(from: value)
            if value.hasSuffix(".") { value.removeLast() }
            if value.hasPrefix("*.") { value.removeFirst(2) }
            while value.hasPrefix(".") { value.removeFirst() }
            guard !value.isEmpty, value.count <= 253, let ascii = Punycode.encode(domain: value), ascii.count <= 253 else { return nil }
            value = ascii
            let labels = value.split(separator: ".", omittingEmptySubsequences: false)
            for label in labels {
                guard !label.isEmpty, label.count <= 63, label.first != "-", label.last != "-",
                      label.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "_" })
                else { return nil }
            }
            return value
        case .ipCIDR:
            guard !value.isEmpty, !value.contains(","), !value.contains(" ") else { return nil }
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count <= 2, let address = parts.first, !address.isEmpty else { return nil }
            let isV6 = address.contains(":")
            if parts.count == 2 {
                guard let bits = Int(parts[1]), bits >= 0, bits <= (isV6 ? 128 : 32) else { return nil }
            }
            if !isV6 {
                let octets = address.split(separator: ".", omittingEmptySubsequences: false)
                guard octets.count == 4, octets.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else { return nil }
            }
            // Masking to the network address is left to the server, which reports the normalized value back.
            return value
        }
    }

    /// Why «Добавить» is disabled; nil while the field is empty or the value is fine.
    static func hint(_ raw: String, match: RuleMatch) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, normalize(value, match: match) == nil else { return nil }
        switch match {
        case .domain, .domainSuffix:
            return "Это не похоже на домен. Нужно имя без пробелов и запятых, например example.com."
        case .ipCIDR:
            return "Нужен IP-адрес или сеть, например 203.0.113.7 или 203.0.113.0/24."
        }
    }

    /// What to ask the server in «Куда пойдёт…»: a pasted link or a Cyrillic domain becomes a plain ASCII host.
    static func routeTarget(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains("/") || !value.allSatisfy(\.isASCII) else { return value }
        return normalize(value, match: .domain) ?? value
    }

    /// `https://user@example.com:8443/path?q` → `example.com`. A value that is not a link is returned unchanged.
    private static func host(from value: String) -> String {
        var rest = Substring(value)
        let isLink = rest.contains("://") || rest.contains("/")
        guard isLink else { return value }
        if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
        rest = rest.prefix { !"/?#".contains($0) }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        if let colon = rest.lastIndex(of: ":") { rest = rest[..<colon] }
        return String(rest)
    }
}

/// Punycode (RFC 3492) for domain labels: mihomo and rulesd accept ASCII names only.
enum Punycode {
    /// `пример.рф` → `xn--e1afmkfd.xn--p1ai`; nil when a label holds symbols that cannot be part of a domain.
    static func encode(domain: String) -> String? {
        var labels: [String] = []
        for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
            guard let encoded = encode(label: String(label)) else { return nil }
            labels.append(encoded)
        }
        return labels.joined(separator: ".")
    }

    static func encode(label: String) -> String? {
        let scalars = Array(label.precomposedStringWithCanonicalMapping.unicodeScalars)
        guard scalars.contains(where: { !$0.isASCII }) else { return label }
        guard scalars.allSatisfy({ $0.isASCII || CharacterSet.alphanumerics.contains($0) }) else { return nil }

        let input = scalars.map { Int($0.value) }
        var output = input.filter { $0 < 128 }
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append(45) } // "-"
        var n = 128
        var delta = 0
        var bias = 72

        while handled < input.count {
            guard let next = input.filter({ $0 >= n }).min() else { return nil }
            delta += (next - n) * (handled + 1)
            n = next
            for code in input {
                if code < n { delta += 1 }
                guard code == n else { continue }
                var q = delta
                var k = 36
                while true {
                    let threshold = k <= bias ? 1 : min(k - bias, 26)
                    if q < threshold { break }
                    output.append(digit(threshold + (q - threshold) % (36 - threshold)))
                    q = (q - threshold) / (36 - threshold)
                    k += 36
                }
                output.append(digit(q))
                bias = adapt(delta: delta, points: handled + 1, first: handled == basicCount)
                delta = 0
                handled += 1
            }
            delta += 1
            n += 1
        }
        return "xn--" + String(decoding: output.map { UInt8($0) }, as: UTF8.self)
    }

    /// 0…25 → a…z, 26…35 → 0…9.
    private static func digit(_ value: Int) -> Int { value < 26 ? value + 97 : value + 22 }

    private static func adapt(delta: Int, points: Int, first: Bool) -> Int {
        var delta = first ? delta / 700 : delta / 2
        delta += delta / points
        var k = 0
        while delta > 455 {
            delta /= 35
            k += 36
        }
        return k + 36 * delta / (delta + 38)
    }
}

/// Paste a list (one entry per line, or separated by commas/spaces) or load a text file. Lines in Surge/Clash
/// form (`DOMAIN-SUFFIX,example.com,Proxy`) are understood too; comments and empty lines are skipped.
private struct BulkRulesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let targets: [String]
    let initialTarget: String
    let existing: [RoutingRule]
    let onAdd: ([RoutingRule]) -> Void

    @State private var text = ""
    @State private var target: String
    @State private var defaultMatch: RuleMatch = .domainSuffix
    @State private var showImporter = false
    @State private var fileError: String?
    @State private var showSkipped = false

    init(targets: [String], initialTarget: String, existing: [RoutingRule], onAdd: @escaping ([RoutingRule]) -> Void) {
        self.targets = targets
        self.initialTarget = initialTarget
        self.existing = existing
        self.onAdd = onAdd
        _target = State(initialValue: targets.contains(initialTarget) ? initialTarget : (targets.first ?? "direct"))
    }

    private var parsed: RuleInput.BulkParse {
        RuleInput.parseBulk(text, defaultMatch: defaultMatch, target: target, existing: existing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Добавить правила списком").font(.headline)
            Text("По одному в строке или через запятую. Домен, `*.домен`, IP или сеть распознаются сами; строки вида `DOMAIN-SUFFIX,example.com` тоже понимаются. Строки с # пропускаются.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(minHeight: 220)
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, lineWidth: 1)
                }
            HStack(spacing: 12) {
                Picker("Домены как", selection: $defaultMatch) {
                    Text(RuleMatch.domainSuffix.title).tag(RuleMatch.domainSuffix)
                    Text(RuleMatch.domain.title).tag(RuleMatch.domain)
                }
                .frame(width: 300)
                Picker("Маршрут", selection: $target) {
                    ForEach(targets, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 220)
                Spacer()
                Button("Из файла…") { showImporter = true }
            }
            let result = parsed
            HStack(spacing: 8) {
                Text("Будет добавлено: \(result.rules.count)")
                if !result.skipped.isEmpty {
                    Button("пропущено: \(result.skipped.count)") { showSkipped.toggle() }
                        .buttonStyle(.link)
                }
                if let fileError {
                    Text(fileError).foregroundStyle(Health.critical.color)
                }
            }
            .font(.callout)
            if showSkipped, !result.skipped.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(result.skipped.prefix(50).enumerated()), id: \.offset) { _, item in
                            Text("\(item.line) — \(item.reason)").font(.caption.monospaced())
                        }
                        if result.skipped.count > 50 {
                            Text("… и ещё \(result.skipped.count - 50)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Добавить \(result.rules.count)") {
                    onAdd(result.rules)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(result.rules.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 460)
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.plainText, .text, .data]) { outcome in
            switch outcome {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    guard data.count <= 2_000_000 else {
                        fileError = "Файл больше 2 МБ; вставьте нужную часть текстом."
                        return
                    }
                    guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) else {
                        fileError = "Файл не текстовый или в неизвестной кодировке."
                        return
                    }
                    fileError = nil
                    text = text.isEmpty ? content : text + "\n" + content
                } catch {
                    fileError = describe(error)
                }
            case .failure(let error):
                fileError = describe(error)
            }
        }
    }
}

extension RuleInput {
    struct BulkParse: Equatable {
        var rules: [RoutingRule]
        var skipped: [(line: String, reason: String)]

        static func == (lhs: BulkParse, rhs: BulkParse) -> Bool {
            lhs.rules == rhs.rules && lhs.skipped.map(\.line) == rhs.skipped.map(\.line)
        }
    }

    /// Splits pasted text into rules. Each entry: a bare domain (`defaultMatch`), `*.domain`/`.domain` (suffix),
    /// an IP (a /32 or /128 network) or a CIDR, a URL (its host), or a Surge/Clash line whose first field names
    /// the type; its policy field is ignored, `target` is used for every rule. Duplicates of `existing` and of
    /// earlier entries are skipped with a reason; the order of the text is kept.
    static func parseBulk(_ text: String, defaultMatch: RuleMatch, target: String, existing: [RoutingRule]) -> BulkParse {
        var seen = Set(existing.map(\.id))
        var rules: [RoutingRule] = []
        var skipped: [(line: String, reason: String)] = []
        func append(_ entry: String, match: RuleMatch, source: String) {
            var candidate = entry
            if match == .ipCIDR, !candidate.contains("/") {
                candidate += candidate.contains(":") ? "/128" : "/32"
            }
            if match != .ipCIDR { candidate = stripHostPort(candidate) }
            guard let value = normalize(candidate, match: match) else {
                skipped.append((source, match == .ipCIDR ? "не IP и не сеть" : "не домен"))
                return
            }
            let rule = RoutingRule(match: match, value: value, outbound: target)
            guard !seen.contains(rule.id) else {
                skipped.append((source, "уже есть"))
                return
            }
            seen.insert(rule.id)
            rules.append(rule)
        }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = String(rawLine)
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // One typed entry per line: TYPE,value[,policy]. Unknown types (GEOIP, GEOSITE, …) are skipped
            // whole: splitting them would turn the policy and the country code into domains.
            let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count >= 2, looksLikeRuleType(fields[0]) {
                if let typed = match(forTypeName: fields[0]) {
                    append(fields[1], match: typed, source: line)
                } else {
                    skipped.append((line, "тип правила не поддерживается"))
                }
                continue
            }
            // Otherwise any mix of separators: commas, semicolons, spaces, tabs.
            for token in line.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " || $0 == "\t" }) {
                let entry = String(token)
                append(entry, match: guessMatch(entry, default: defaultMatch), source: entry)
            }
        }
        return BulkParse(rules: rules, skipped: skipped)
    }

    private static func match(forTypeName name: String) -> RuleMatch? {
        switch name.uppercased() {
        case "DOMAIN-SUFFIX": .domainSuffix
        case "DOMAIN": .domain
        case "IP-CIDR", "IP-CIDR6": .ipCIDR
        default: nil
        }
    }

    /// `example.com:443` → `example.com`. IPv6 and links are left unchanged.
    private static func stripHostPort(_ entry: String) -> String {
        guard !entry.contains("://"), !entry.contains("/") else { return entry }
        let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].contains("."), Int(parts[1]) != nil else { return entry }
        return String(parts[0])
    }

    private static func looksLikeRuleType(_ name: String) -> Bool {
        guard !name.isEmpty, name == name.uppercased() else { return false }
        return name.contains("-") || ["DOMAIN", "GEOIP", "GEOSITE", "FINAL", "MATCH"].contains(name)
    }

    private static func guessMatch(_ entry: String, default fallback: RuleMatch) -> RuleMatch {
        if entry.hasPrefix("*.") || entry.hasPrefix(".") { return .domainSuffix }
        // A link is a domain: `https:` must not be mistaken for an address with a colon.
        // A slash alone is not a link: `203.0.113.0/24` is a network.
        if entry.contains("://") { return fallback }
        let bare = entry.split(separator: "/").first.map(String.init) ?? entry
        if entry.contains("/"), !entry.contains("://"), Int(entry.split(separator: "/").last ?? "") != nil { return .ipCIDR }
        if bare.contains(":"), !bare.contains("://") {
            // host:port is a domain; an address with several colons is IPv6.
            let parts = bare.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, parts[0].contains("."), Int(parts[1]) != nil { return fallback }
            return .ipCIDR
        }
        let octets = bare.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ Int($0) != nil }) { return .ipCIDR }
        return fallback
    }
}
