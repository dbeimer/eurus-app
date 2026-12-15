import LiveKit
import SwiftUI

struct SettingsView: View {
    var room: Room?
    @AppStorage(LiveKitConfig.urlKey) private var serverUrl = ""
    @AppStorage(LiveKitConfig.apiKeyKey) private var apiKey = ""
    @AppStorage(LiveKitConfig.agentNameKey) private var agentName = ""
    @State private var apiSecret = LiveKitConfig.apiSecret
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("wss://tu-proyecto.livekit.cloud", text: $serverUrl)
                        .keyboardType(.URL)
                    TextField("API key", text: $apiKey)
                    SecureField("API secret", text: $apiSecret)
                } header: {
                    Text("LiveKit")
                } footer: {
                    Text("El secreto se guarda en el Keychain de este dispositivo.")
                }
                Section {
                    TextField("Nombre del agente (opcional)", text: $agentName)
                } footer: {
                    Text("Vacío: entra cualquier agente disponible.")
                }
                ShortcutsSection()
                if let room { PublishedSection(room: room) }
                SharedToolsSection(room: room)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Ajustes")
            .toolbar {
                Button("Listo") { dismiss() }
            }
            .onChange(of: apiSecret) { _, value in LiveKitConfig.apiSecret = value }
        }
    }
}

/// «Atajos»: atajos de la app Atajos que Eurus puede usar como tools.
private struct ShortcutsSection: View {
    @AppStorage(ShortcutTools.storageKey) private var stored = "[]"

    private var tools: Binding<[ShortcutTool]> {
        Binding { ShortcutTools.load(stored) } set: { stored = ShortcutTools.save($0) }
    }

    var body: some View {
        Section {
            ForEach(tools) { $tool in
                NavigationLink {
                    ShortcutEditor(tool: $tool)
                } label: {
                    VStack(alignment: .leading) {
                        Text(tool.shortcut.isEmpty ? "Atajo sin nombre" : tool.shortcut)
                        if !tool.toolName.isEmpty {
                            Text("shortcuts.\(tool.toolName)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .onDelete { tools.wrappedValue.remove(atOffsets: $0) }
            Button("Añadir atajo", systemImage: "plus") { tools.wrappedValue.append(ShortcutTool()) }
        } header: {
            Text("Atajos")
        } footer: {
            Text("Eurus recibe los parámetros como texto JSON: empieza el atajo con «Obtener diccionario de la entrada». Solo funciona con la app abierta; los cambios se aplican en la siguiente conexión.")
        }
    }
}

/// «Publicadas en Eurus»: las tools que este iPhone entregó al agente en esta conexión.
private struct PublishedSection: View {
    @ObservedObject var room: Room
    @AppStorage(ClientCapabilities.servedKey) private var stored = ""

    var body: some View {
        let served = ClientCapabilities.served(stored)
        Section {
            if room.connectionState != .connected {
                Text("Sin conexión").foregroundStyle(.secondary)
            } else if let served {
                ForEach(served.tools, id: \.self) { Text($0).font(.callout.monospaced()) }
            } else {
                Label("Eurus aún no ha pedido las herramientas", systemImage: "hourglass")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Publicadas en Eurus")
        } footer: {
            if let served, room.connectionState == .connected {
                Text("Entregadas a las \(served.at.formatted(date: .omitted, time: .standard)). Si falta un atajo, reconecta.")
            }
        }
    }
}

private struct ShortcutEditor: View {
    @Binding var tool: ShortcutTool

    var body: some View {
        Form {
            Section {
                TextField("Nombre exacto en Atajos", text: $tool.shortcut)
                TextField("Qué hace (para Eurus)", text: $tool.description, axis: .vertical)
            } footer: {
                if !tool.toolName.isEmpty { Text("Tool: shortcuts.\(tool.toolName)") }
            }
            Section {
                Picker("Eurus", selection: Binding { tool.waits } set: { tool.startOnly = !$0 }) {
                    Text("Espera la respuesta").tag(true)
                    Text("Solo lo inicia").tag(false)
                }
            } footer: {
                Text(tool.waits
                     ? "Eurus sigue al momento y recibe la respuesta cuando el atajo llame a «Notificar a Eurus» con el run_id, tarde lo que tarde."
                     : "Eurus lo lanza y no espera respuesta. Solo se entera si falla o se cancela.")
            }
            Section("Parámetros") {
                if tool.waits {
                    // Lo añade la app en cada ejecución; el atajo lo pasa a «Notificar a Eurus».
                    LabeledContent {
                        Label("Fijo", systemImage: "lock.fill").font(.caption)
                    } label: {
                        Text("run_id").font(.body.monospaced())
                        Text("Texto · id de la ejecución, para «Notificar a Eurus»")
                    }
                    .foregroundStyle(.secondary)
                }
                ForEach($tool.params) { $param in
                    VStack {
                        TextField("nombre", text: $param.name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("descripción", text: $param.description)
                        Picker("Tipo", selection: $param.type) {
                            Text("Texto").tag("string")
                            Text("Número").tag("number")
                            Text("Sí/No").tag("boolean")
                        }
                        Toggle("Obligatorio", isOn: $param.required)
                    }
                }
                .onDelete { tool.params.remove(atOffsets: $0) }
                Button("Añadir parámetro", systemImage: "plus") { tool.params.append(.init()) }
            }
        }
        .navigationTitle(tool.shortcut.isEmpty ? "Atajo" : tool.shortcut)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// «Herramientas compartidas»: las que ofrecen otros clientes (catálogo `eurus.shared_tools` del
/// agente) con un interruptor cada una, y las propias que ofrece este iPhone.
private struct SharedToolsSection: View {
    var room: Room?

    var body: some View {
        if let room {
            RoomShared(room: room)
        } else {
            SharedToolsList(catalog: nil, localIdentity: nil)
        }
    }

    private struct RoomShared: View {
        @ObservedObject var room: Room

        var body: some View {
            if let agent = room.remoteParticipants.values.first(where: \.isAgent) {
                AgentShared(agent: agent, localIdentity: room.localParticipant.identity?.stringValue)
            } else {
                SharedToolsList(catalog: nil, localIdentity: nil)
            }
        }
    }

    private struct AgentShared: View {
        @ObservedObject var agent: Participant
        let localIdentity: String?

        var body: some View {
            SharedToolsList(catalog: ClientCapabilities.catalog(agent.attributes[ClientCapabilities.sharedToolsKey]),
                            localIdentity: localIdentity)
        }
    }
}

private struct SharedToolsList: View {
    let catalog: [ClientCapabilities.SharedTool]?
    let localIdentity: String?
    @AppStorage(ClientCapabilities.sharedEnabledKey) private var stored = ""

    private var others: [(owner: String, tools: [ClientCapabilities.SharedTool])] {
        let tools = (catalog ?? []).filter { $0.ownerIdentity != localIdentity }
        return Dictionary(grouping: tools, by: \.owner).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private var own: [String] {
        ClientCapabilities.tools.filter { $0["shared"] as? Bool == true }
            .map { "\($0["namespace"] ?? "").\($0["name"] ?? "")" }
    }

    var body: some View {
        Section {
            if others.isEmpty {
                Text("No hay herramientas compartidas disponibles.")
                    .foregroundStyle(.secondary)
            }
            ForEach(others, id: \.owner) { group in
                ForEach(group.tools) { tool in
                    Toggle(isOn: binding(tool.name)) {
                        Text("\(tool.namespace).\(tool.tool) (\(group.owner))")
                        Text(tool.description)
                    }
                }
            }
            LabeledContent("Este iPhone ofrece", value: own.joined(separator: ", "))
        } header: {
            Text("Herramientas compartidas")
        } footer: {
            Text("Las que actives las podrá usar Eurus cuando le hables desde este iPhone; se ejecutan en el cliente que las ofrece.")
        }
    }

    private func binding(_ name: String) -> Binding<Bool> {
        Binding {
            ClientCapabilities.enabled(stored).contains(name)
        } set: { on in
            var names = ClientCapabilities.enabled(stored)
            if on { names.insert(name) } else { names.remove(name) }
            stored = ClientCapabilities.enabledDocument(names)
        }
    }
}

#Preview {
    SettingsView()
}
