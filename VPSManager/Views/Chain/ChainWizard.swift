import SwiftData
import SwiftUI

/// Creates (or edits) the chain: which server is the ingress, which are egress and in what order, the proxy for
/// egress nodes and the local port for Surge. Saving starts the deploy right away.
struct ChainWizard: View {
    @Environment(AppServices.self) private var services
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Server.name) private var servers: [Server]

    /// nil — create a new chain.
    let chain: Chain?
    let onSaved: (Chain) -> Void

    @State private var name = "Основная"
    @State private var ingressID: UUID?
    @State private var egressIDs: [UUID] = []
    @State private var proxyState: ProxySecretStore.SecretState = .absent
    @State private var proxyMode: ProxySecretStore.Mode = .unchanged
    @State private var proxyInput = ""
    @State private var expectedIPs: [UUID: String] = [:]
    @State private var portText = "1080"
    @State private var autoStart = true
    @State private var error: String?

    private struct NodeSnapshot {
        var serverID: UUID
        var role: ChainRole
        var order: Int
        var linkName: String?
        var expectedEgressIP: String?
    }

    private struct ChainSnapshot {
        var name: String
        var localSocksPort: Int
        var tunnelAutoStart: Bool
        var nodes: [NodeSnapshot]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(chain == nil ? "Новая цепочка" : "Изменить цепочку")
                .font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Название", text: $name)
                }
                Section {
                    Picker("Ingress", selection: $ingressID) {
                        Text("Не выбран").tag(UUID?.none)
                        ForEach(eligible) { server in
                            Text("\(server.name) — \(server.host)").tag(UUID?.some(server.id))
                        }
                    }
                } header: {
                    Text("Первый узел")
                } footer: {
                    Text("Сюда подключается Mac. Правила ingress решают, что идёт напрямую, а что дальше на egress.")
                }
                Section {
                    if eligible.filter({ $0.id != ingressID }).isEmpty {
                        Text(eligible.count < 2
                            ? "Нужно минимум два сервера с подтверждённым ключом хоста (ingress и хотя бы один egress). Добавьте серверы в боковом меню и подключитесь к ним один раз."
                            : "Выберите сначала другой ingress или добавьте ещё сервер.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(eligible.filter { $0.id != ingressID }) { server in
                            Toggle(isOn: egressBinding(server.id)) {
                                HStack {
                                    Text(server.name)
                                    Text(server.host).foregroundStyle(.secondary).font(.caption.monospaced())
                                    Spacer()
                                    if let index = egressIDs.firstIndex(of: server.id) {
                                        Text(index == 0 ? "основной" : "резерв \(index)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("Egress")
                } footer: {
                    Text("Порядок выбора = порядок в группе fallback: работает первый живой, остальные — резерв.")
                }
                if !egressIDs.isEmpty {
                    Section {
                        ForEach(egressIDs, id: \.self) { id in
                            if let server = servers.first(where: { $0.id == id }) {
                                TextField(server.name, text: expectedBinding(id), prompt: Text("например 203.0.113.10"))
                                    .font(.body.monospaced())
                            }
                        }
                        if hasInvalidExpectedIP {
                            Text("Адрес не похож на IPv4 или IPv6.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    } header: {
                        Text("Ожидаемый выходной IP")
                    } footer: {
                        Text("Адрес, с которым сайты видят egress: это IP прокси, а не VPS. Поле пустое — проверка не сравнивает IP.")
                    }
                }
                Section {
                    if case .unavailable(let reason) = proxyState {
                        Label(
                            "Не удалось прочитать прокси из связки ключей: \(reason). При сохранении прокси не изменится ни здесь, ни на egress.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        SecureField(Self.proxyPlaceholder, text: .constant(""))
                            .disabled(true)
                    } else {
                        Picker("Прокси", selection: $proxyMode) {
                            Text(hasProxy ? "Оставить" : "Без прокси").tag(ProxySecretStore.Mode.unchanged)
                            Text(hasProxy ? "Заменить" : "Задать").tag(ProxySecretStore.Mode.replace)
                            if hasProxy { Text("Удалить").tag(ProxySecretStore.Mode.remove) }
                        }
                        .pickerStyle(.segmented)
                        if proxyMode == .replace {
                            SecureField(Self.proxyPlaceholder, text: $proxyInput)
                        }
                    }
                } header: {
                    Text("Прокси для выхода proxy на egress (необязательно)")
                } footer: {
                    Text("Хранится в связке ключей macOS и на egress в /etc/selfvpn/env (0640). В журнал и вывод не попадает. «Удалить» убирает прокси и с egress при следующем успешном развёртывании.")
                }
                Section {
                    TextField("Порт для Surge на 127.0.0.1", text: $portText)
                    if localPort == nil {
                        Text("Порт должен быть числом от 1024 до 65535.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Toggle("Включать туннель при запуске приложения", isOn: $autoStart)
                }
                if !hiddenServers.isEmpty {
                    Section {
                        Text("Без подтверждённого ключа сервера: " + hiddenServers.map(\.name).joined(separator: ", ")
                            + ". Откройте сервер и подключитесь к нему один раз.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(chain == nil ? "Создать и установить" : "Сохранить и обновить") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(20)
        }
        .frame(width: 560, height: 680)
        .onAppear(perform: load)
        .onChange(of: ingressID) { _, id in
            // One server cannot play both roles: the ingress leaves the egress list.
            egressIDs.removeAll { $0 == id }
        }
        .errorAlert(message: $error)
    }

    /// Only servers whose host key is confirmed: the deploy and the tunnel never ask about keys in the background.
    private var eligible: [Server] { servers.filter { $0.hostKey != nil } }
    private var hiddenServers: [Server] { servers.filter { $0.hostKey == nil } }

    private static let proxyPlaceholder = "http://user:pass@host:port или socks5://…"

    private var hasProxy: Bool {
        if case .present = proxyState { return true }
        return false
    }

    private var proxyEdit: ProxySecretStore.Edit {
        ProxySecretStore.edit(for: proxyState, mode: proxyMode, input: proxyInput)
    }

    private var canSave: Bool {
        guard ingressID != nil, !egressIDs.isEmpty, localPort != nil else { return false }
        if proxyMode == .replace, proxyEdit == .unchanged, !hasUnavailableProxy { return false }
        return !hasInvalidExpectedIP && !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var hasUnavailableProxy: Bool {
        if case .unavailable = proxyState { return true }
        return false
    }

    private var localPort: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(value) else { return nil }
        return value
    }

    private var hasInvalidExpectedIP: Bool {
        egressIDs.contains { id in
            let trimmed = (expectedIPs[id] ?? "").trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !TrafficProbe.EgressCheck.isValidAddress(trimmed)
        }
    }

    private func expectedBinding(_ id: UUID) -> Binding<String> {
        Binding(
            get: { expectedIPs[id] ?? "" },
            set: { expectedIPs[id] = $0 }
        )
    }

    private func egressBinding(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { egressIDs.contains(id) },
            set: { on in
                if on { if !egressIDs.contains(id) { egressIDs.append(id) } } else { egressIDs.removeAll { $0 == id } }
            }
        )
    }

    private func load() {
        guard let chain else { return }
        name = chain.name
        portText = String(chain.localSocksPort)
        autoStart = chain.tunnelAutoStart
        let nodes = (try? context.fetch(FetchDescriptor<ChainNode>()))?.filter { $0.chainID == chain.id } ?? []
        // Servers deleted from the app are dropped: otherwise they stay selected but invisible.
        let known = Set(servers.map(\.id))
        ingressID = nodes.first { $0.role == .ingress && known.contains($0.serverID) }?.serverID
        egressIDs = nodes.filter { $0.role == .egress && known.contains($0.serverID) }.sorted { $0.order < $1.order }.map(\.serverID)
        for node in nodes where node.role == .egress {
            if let ip = node.expectedEgressIP { expectedIPs[node.serverID] = ip }
        }
        proxyState = services.proxySecrets.state(for: chain.id)
        proxyMode = .unchanged
    }

    private func save() {
        guard let ingressID, let localPort else { return }
        let creating = chain == nil
        let target = chain ?? Chain(name: name)
        let existing = (try? context.fetch(FetchDescriptor<ChainNode>()))?.filter { $0.chainID == target.id } ?? []
        let snapshot = ChainSnapshot(
            name: target.name,
            localSocksPort: target.localSocksPort,
            tunnelAutoStart: target.tunnelAutoStart,
            nodes: existing.map {
                NodeSnapshot(
                    serverID: $0.serverID, role: $0.role, order: $0.order, linkName: $0.linkName,
                    expectedEgressIP: $0.expectedEgressIP
                )
            }
        )

        target.name = name.trimmingCharacters(in: .whitespaces)
        target.localSocksPort = localPort
        target.tunnelAutoStart = autoStart

        if creating { context.insert(target) }
        // Keep link names stable for egress nodes that stay in the chain: the ingress already has units for them.
        var linkNames: [UUID: String] = [:]
        for node in existing where node.role == .egress { linkNames[node.serverID] = node.linkName }
        for node in existing { context.delete(node) }

        context.insert(ChainNode(chainID: target.id, serverID: ingressID, role: .ingress))
        var used: Set<String> = []
        for (index, serverID) in egressIDs.enumerated() {
            let preserved = linkNames[serverID].flatMap { name in
                LinkIdentity.isValid(name) && !used.contains(name) ? name : nil
            }
            let link = preserved ?? LinkIdentity.allocate(serverID: serverID, used: &used)
            used.insert(link)
            let node = ChainNode(chainID: target.id, serverID: serverID, role: .egress, order: index, linkName: link)
            let expected = expectedIPs[serverID]?.trimmingCharacters(in: .whitespaces) ?? ""
            node.expectedEgressIP = expected.isEmpty ? nil : expected
            context.insert(node)
        }
        do {
            try context.save()
        } catch {
            self.error = describe(error)
            return
        }

        do {
            try services.proxySecrets.apply(proxyEdit, for: target.id)
        } catch {
            restoreSnapshot(snapshot, to: target, creating: creating)
            self.error = "Не удалось изменить прокси в связке ключей: \(describe(error)). Изменения цепочки отменены."
            return
        }

        services.chainDidChange()
        onSaved(target)
        dismiss()
    }

    private func restoreSnapshot(_ snapshot: ChainSnapshot, to target: Chain, creating: Bool) {
        if creating {
            let created = (try? context.fetch(FetchDescriptor<ChainNode>()))?.filter { $0.chainID == target.id } ?? []
            for node in created { context.delete(node) }
            context.delete(target)
            try? context.save()
            return
        }

        target.name = snapshot.name
        target.localSocksPort = snapshot.localSocksPort
        target.tunnelAutoStart = snapshot.tunnelAutoStart
        let current = (try? context.fetch(FetchDescriptor<ChainNode>()))?.filter { $0.chainID == target.id } ?? []
        for node in current { context.delete(node) }
        for item in snapshot.nodes {
            let node = ChainNode(
                chainID: target.id, serverID: item.serverID, role: item.role, order: item.order, linkName: item.linkName
            )
            node.expectedEgressIP = item.expectedEgressIP
            context.insert(node)
        }
        try? context.save()
    }
}
