import Combine
import LiveKit
import SwiftUI

// Sesiones de agentes de código en el iPhone (contrato: eurus-agent/docs/acp.md, «Relé por
// llamada»). Las sesiones son del host ACP de Eurus; aquí hay un visor: lo que pasa en la sesión
// llega por el text stream `acp/<id>` (una línea JSON por evento: primero el replay, luego en
// vivo) y las órdenes van por RPC al agente de la sala.

struct AcpSessionInfo: Identifiable, Hashable {
    var id: String
    var title: String
    var cwd: String?
    var state: String
    /// Turno en curso en el host (también si espera un permiso).
    var busy = false
}

/// Un permiso o una escritura que el agente de código espera.
struct AcpRequest: Identifiable {
    var id: String
    var session: String
    var doc: [String: Any]
    var kind: String { doc["kind"] as? String ?? "permission" }
}

/// RPC al participante agente de la sala; `{"error"}` se lanza.
@MainActor func agentRpc(_ room: Room, _ method: String, _ payload: [String: Any],
                         timeout: TimeInterval = 10) async throws -> [String: Any] {
    guard let agent = room.remoteParticipants.first(where: { $0.value.isAgent })?.key else {
        throw TerminalError(message: "Eurus no está en la sala")
    }
    let raw = try await room.localParticipant.performRpc(
        destinationIdentity: agent, method: method, payload: ClientCapabilities.json(payload), responseTimeout: timeout)
    let doc = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
    if let error = doc["error"] as? String { throw TerminalError(message: error) }
    return doc
}

private func parse(_ payload: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]) ?? [:]
}

/// Eurus y las sesiones de código de su host ACP.
@MainActor final class AcpRemote: ObservableObject {
    let room: Room
    @Published var sessions: [AcpSessionInfo] = []
    @Published var requests: [AcpRequest] = []
    @Published var status: String?
    fileprivate var viewers: [String: AcpSession] = [:]
    /// Llegó un permiso o una escritura: la ventana de esa sesión se abre.
    var onRequest: (String) -> Void = { _ in }
    private var registered = false

    init(room: Room) {
        self.room = room
    }

    func call(_ method: String, _ payload: [String: Any], timeout: TimeInterval = 10) async throws -> [String: Any] {
        try await agentRpc(room, method, payload, timeout: timeout)
    }

    func refresh() async {
        await register()
        guard room.remoteParticipants.values.contains(where: \.isAgent) else {
            sessions = []
            status = room.connectionState == .connected ? "Esperando a Eurus…" : nil
            return
        }
        do {
            let doc = try await call("acpSessions", [:])
            sessions = (doc["sessions"] as? [[String: Any]] ?? []).compactMap(Self.info)
            status = nil
            // El estado del host manda: un turno de otro cliente también muestra ■ en su panel.
            for s in sessions { viewers[s.id]?.busy = s.busy }
            let pending = try await call("acpRequests", [:])
            requests = (pending["requests"] as? [[String: Any]] ?? []).compactMap(Self.request)
        } catch {
            status = "Sesiones: \(error.localizedDescription)"
        }
    }

    /// Detiene el turno en curso de cualquier sesión; la lista llega luego con `acpSessionsChanged`.
    func cancel(_ id: String) async {
        _ = try? await call("acpCancel", ["id": id])
        await refresh()
    }

    nonisolated static func info(_ s: [String: Any]) -> AcpSessionInfo? {
        guard let id = s["session"] as? String else { return nil }
        let cwd = s["cwd"] as? String
        let folder = cwd.map { ($0 as NSString).lastPathComponent } ?? ""
        let agent = s["profileName"] as? String ?? ""
        let fallback = [folder, agent].filter { !$0.isEmpty }.joined(separator: " · ")
        let title = (s["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (fallback.isEmpty ? id : fallback)
        return AcpSessionInfo(id: id, title: title, cwd: cwd, state: s["state"] as? String ?? "idle",
                              busy: s["busy"] as? Bool ?? false)
    }

    nonisolated static func request(_ r: [String: Any]) -> AcpRequest? {
        guard let id = r["id"] as? String, let session = r["session"] as? String else { return nil }
        return AcpRequest(id: id, session: session, doc: r)
    }

    func add(_ r: AcpRequest) {
        guard !requests.contains(where: { $0.id == r.id }) else { return }
        requests.append(r)
    }

    func respond(_ r: AcpRequest, _ answer: [String: Any]) {
        requests.removeAll { $0.id == r.id }
        Task { _ = try? await call("acpRespond", answer.merging(["request": r.id]) { a, _ in a }) }
    }

    func create() async throws -> String {
        let doc = try await call("acpCreate", [:], timeout: 60)
        guard let id = doc["session"] as? String else { throw TerminalError(message: "Sin sesión") }
        await refresh()
        return id
    }

    /// RPC del agente: peticiones, resueltas y cambios de la lista. Una vez por sala.
    func register() async {
        guard !registered else { return }
        registered = true
        try? await room.registerRpcMethod("acpRequest") { [weak self] data in
            if let r = parse(data.payload)["request"] as? [String: Any], let req = AcpRemote.request(r) {
                await MainActor.run {
                    self?.add(req)
                    self?.onRequest(req.session)
                }
            }
            return "{}"
        }
        try? await room.registerRpcMethod("acpResolved") { [weak self] data in
            let id = parse(data.payload)["request"] as? String
            await MainActor.run { self?.requests.removeAll { $0.id == id } }
            return "{}"
        }
        try? await room.registerRpcMethod("acpSessionsChanged") { [weak self] _ in
            Task { await self?.refresh() }
            return "{}"
        }
    }
}

/// Una línea de la conversación de la sesión.
struct AcpItem: Identifiable {
    enum Kind { case user, agent, thought, tool, write, system }
    let id: Int
    var kind: Kind
    var text: String
    var status: String? = nil
    var toolId: String? = nil
    var media: [ToolMedia] = []
}

/// Un visor de una sesión: su conversación reconstruida de los `session/update`.
@MainActor final class AcpSession: ObservableObject {
    let id: String
    @Published var title: String
    @Published var items: [AcpItem] = []
    @Published var plan: [(text: String, status: String)] = []
    @Published var busy = false
    @Published var closed = false
    @Published var error: String?
    /// Mensajes del historial que aún no están en memoria (los pide `loadOlder` al subir).
    @Published private(set) var older = 0
    private var openOlder = 0
    /// Cuántos de `items` llegaron por páginas anteriores: `trimOlder` los suelta.
    private var extra = 0
    private var loading = false
    private(set) weak var remote: AcpRemote?
    private var buffer = ""
    private var seq = 0
    /// Lo que mandé yo: si el relé me devuelve la burbuja, no se duplica.
    private var echo: String?

    init(id: String, title: String, remote: AcpRemote) {
        self.id = id
        self.title = title
        self.remote = remote
    }

    var topic: String { "acp/\(id)" }

    func attach() async {
        guard let remote else { return }
        remote.viewers[id] = self
        items = []
        plan = []
        buffer = ""
        extra = 0
        loading = false
        await remote.room.unregisterTextStreamHandler(for: topic)
        do {
            try await remote.room.registerTextStreamHandler(for: topic) { [weak self] reader, _ in
                for try await chunk in reader {
                    await MainActor.run { self?.feed(chunk) }
                }
            }
            let doc = try await remote.call("acpOpen", ["id": id])
            busy = doc["busy"] as? Bool ?? false
            openOlder = doc["older"] as? Int ?? 0
            older = openOlder
            if let t = doc["title"] as? String, !t.isEmpty { title = t }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func detach() async {
        guard let remote else { return }
        remote.viewers[id] = nil
        await remote.room.unregisterTextStreamHandler(for: topic)
        _ = try? await remote.call("acpClose", ["id": id])
    }

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let remote else { return }
        add(.user, text)
        echo = text
        busy = true
        Task {
            do {
                _ = try await remote.call("acpPrompt", ["id": id, "text": text], timeout: 20)
            } catch {
                busy = false
                add(.system, "No se envió: \(error.localizedDescription)")
            }
        }
    }

    /// Pide la página anterior; llega por el stream como `older`.
    func loadOlder() {
        guard older > 0, !loading, let remote else { return }
        loading = true
        Task {
            do { _ = try await remote.call("acpOlder", ["id": id, "before": older]) }
            catch { loading = false }
        }
    }

    /// De vuelta al final: suelta las páginas anteriores, se vuelven a pedir al subir.
    func trimOlder() {
        guard extra > 0 else { return }
        items.removeFirst(min(extra, items.count))
        extra = 0
        older = openOlder
    }

    private func prepend(_ updates: [[String: Any]], start: Int) {
        let current = items, keepPlan = plan, keepTitle = title
        items = []
        for u in updates { apply(u, replay: true) }
        extra += items.count
        items += current
        plan = keepPlan
        title = keepTitle
        older = start
        loading = false
    }

    func cancel() {
        Task { _ = try? await remote?.call("acpCancel", ["id": id]) }
    }

    /// Los trozos del stream no respetan las líneas: se juntan y se corta por "\n".
    fileprivate func feed(_ chunk: String) {
        buffer += chunk
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(...nl)
            if !line.isEmpty { handle(parse(line)) }
        }
    }

    private func handle(_ ev: [String: Any]) {
        switch ev["ev"] as? String {
        case "update":
            if let u = ev["update"] as? [String: Any] { apply(u, replay: ev["replay"] as? Bool ?? false) }
        case "older":
            prepend(ev["updates"] as? [[String: Any]] ?? [], start: ev["start"] as? Int ?? 0)
        case "request":
            if let r = ev["request"] as? [String: Any], let req = AcpRemote.request(r) { remote?.add(req) }
        case "turn_ended":
            busy = false
            if let e = ev["error"] as? String { add(.system, "Error: \(e)") }
        case "error":
            let message = ev["message"] as? String ?? "Error"
            add(.system, message)
            if message.contains("exited") { busy = false }
        case "closed":
            closed = true
            busy = false
        default:
            break
        }
    }

    private func add(_ kind: AcpItem.Kind, _ text: String, status: String? = nil, toolId: String? = nil) {
        seq += 1
        items.append(AcpItem(id: seq, kind: kind, text: text, status: status, toolId: toolId))
    }

    /// Los trozos seguidos del mismo tipo forman una sola burbuja.
    private func append(_ kind: AcpItem.Kind, _ text: String) {
        if let last = items.indices.last, items[last].kind == kind {
            items[last].text += text
        } else {
            add(kind, text)
        }
    }

    func apply(_ u: [String: Any], replay: Bool) {
        let content = u["content"] as? [String: Any]
        let text = content?["text"] as? String
        switch u["sessionUpdate"] as? String {
        case "user_message_chunk":
            if content?["type"] as? String == "image" { append(.user, "\n[imagen]"); return }
            guard let text else { return }
            if !replay, let e = echo, e == text { echo = nil; return }  // ya la pinté al enviarla
            if !replay { busy = true }
            append(.user, text)
        case "agent_message_chunk":
            if let text { append(.agent, text) }
        case "agent_thought_chunk":
            if let text { append(.thought, text) }
        case "tool_call":
            add(.tool, u["title"] as? String ?? "Herramienta", status: u["status"] as? String, toolId: u["toolCallId"] as? String)
            items[items.count - 1].media = ToolMedia.find(in: [u["content"], u["rawOutput"]].compactMap { $0 })
        case "tool_call_update":
            guard let tid = u["toolCallId"] as? String,
                  let i = items.lastIndex(where: { $0.toolId == tid }) else { return }
            if let t = u["title"] as? String, !t.isEmpty { items[i].text = t }
            if let s = u["status"] as? String { items[i].status = s }
            let media = ToolMedia.find(in: [u["content"], u["rawOutput"]].compactMap { $0 })
            if !media.isEmpty { items[i].media = media }
        case "plan":
            plan = (u["entries"] as? [[String: Any]] ?? []).map { ($0["content"] as? String ?? "", $0["status"] as? String ?? "") }
        case "fs_write":
            let path = u["path"] as? String ?? ""
            let (plus, minus) = lineDelta(old: u["oldText"] as? String ?? "", new: u["newText"] as? String ?? "")
            add(.write, "\((path as NSString).lastPathComponent)  +\(plus) −\(minus)", status: path)
        case "session_loading":
            items = []
            plan = []
            extra = 0
        case "session_info_update":
            if let t = u["title"] as? String, !t.isEmpty { title = t }
        default:
            break
        }
    }
}

/// Líneas añadidas y quitadas, sin orden. ponytail: por conjuntos, no un diff real; basta para el resumen.
func lineDelta(old: String, new: String) -> (Int, Int) {
    let a = old.split(separator: "\n", omittingEmptySubsequences: false)
    let b = new.split(separator: "\n", omittingEmptySubsequences: false)
    let sa = Set(a), sb = Set(b)
    return (b.filter { !sa.contains($0) }.count, a.filter { !sb.contains($0) }.count)
}

// MARK: - Vista

/// El chat de una sesión, nativo: el agente a todo el ancho con su Markdown, tú en burbuja a
/// la derecha, la caja de texto flotante abajo y ↓ para volver al final.
struct AcpSessionBody: View {
    @ObservedObject var session: AcpSession
    @ObservedObject var remote: AcpRemote
    @State private var draft = ""
    @State private var atEnd = true
    var onActivate: () -> Void = {}

    init(session: AcpSession, onActivate: @escaping () -> Void) {
        self.session = session
        remote = session.remote!
        self.onActivate = onActivate
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if !session.plan.isEmpty { planView }
                    if session.older > 0 {
                        // Al asomar arriba pide la página anterior.
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                            .onAppear { session.loadOlder() }
                    }
                    ForEach(session.items) { item in row(item).id(item.id) }
                    ForEach(remote.requests.filter { $0.session == session.id }) { r in
                        AcpRequestCard(request: r, remote: remote)
                    }
                    if session.busy && session.items.last?.kind != .agent {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Trabajando…").foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                    }
                    if let e = session.error { Text(e).font(.footnote).foregroundStyle(.red) }
                    if session.closed { Text("La sesión terminó.").font(.footnote).foregroundStyle(.secondary) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 80
            } action: { _, end in
                atEnd = end
                if end { session.trimOlder() }  // de vuelta abajo: suelta lo que quedó lejos
            }
            // Mientras estás al final, lo nuevo (y lo que se va escribiendo) se queda a la vista.
            // Una página anterior entra arriba: la vista se queda en el mensaje que mirabas.
            .onChange(of: session.items.first?.id) { old, _ in
                if !atEnd, let old { proxy.scrollTo(old, anchor: .top) }
            }
            .onChange(of: session.items.count) { if atEnd { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: session.items.last?.text) { if atEnd { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: remote.requests.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    if !atEnd {
                        Button {
                            withAnimation(.smooth) { proxy.scrollTo("end", anchor: .bottom) }
                        } label: {
                            Image(systemName: "arrow.down").font(.body.weight(.semibold)).frame(width: 40, height: 40)
                        }
                        .foregroundStyle(.white)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    composer
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .animation(.smooth(duration: 0.2), value: atEnd)
            }
        }
    }

    @ViewBuilder private func row(_ item: AcpItem) -> some View {
        switch item.kind {
        case .user:
            Text(item.text)
                .font(.body)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(Color(red: 0.16, green: 0.26, blue: 0.52), in: .rect(cornerRadius: 22, style: .continuous))
                .contextMenu { copy(item.text) }
                .padding(.leading, 48)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .agent:
            MarkdownText(text: item.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
                .contextMenu { copy(item.text) }
        case .thought:
            DisclosureGroup {
                Text(item.text).font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            } label: {
                Label("Pensamiento", systemImage: "sparkles").font(.subheadline).foregroundStyle(.secondary)
            }
            .tint(.secondary)
        case .tool:
            VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                switch item.status {
                case "completed": Image(systemName: "checkmark").foregroundStyle(.secondary)
                case "failed": Image(systemName: "xmark").foregroundStyle(.red)
                default: ProgressView().controlSize(.mini)
                }
                Text(item.text).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.footnote.weight(.semibold))
            MediaStrip(media: item.media)
            }
        case .write:
            Label(item.text, systemImage: "doc.badge.ellipsis").font(.footnote.monospaced()).foregroundStyle(.secondary)
        case .system:
            Text(item.text).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private func copy(_ text: String) -> some View {
        Button("Copiar", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
    }

    private var planView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Plan").font(.subheadline.weight(.semibold))
            ForEach(Array(session.plan.enumerated()), id: \.offset) { _, e in
                Label {
                    Text(e.text).strikethrough(e.status == "completed")
                } icon: {
                    Image(systemName: e.status == "completed" ? "checkmark.circle.fill"
                          : e.status == "in_progress" ? "circle.dotted" : "circle")
                }
                .font(.subheadline)
                .foregroundStyle(e.status == "completed" ? .secondary : .primary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11), in: .rect(cornerRadius: 20, style: .continuous))
    }

    /// Cápsula flotante: crece hasta seis líneas; ↑ envía, ■ detiene al agente mientras trabaja.
    private var composer: some View {
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("Escribe al agente", text: $draft, axis: .vertical)
                .font(.body)
                .lineLimit(1...6)
                .padding(.leading, 18)
                .padding(.vertical, 13)
            Button {
                if session.busy { session.cancel() } else { send() }
            } label: {
                Image(systemName: session.busy ? "stop.fill" : "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(!session.busy && empty ? 0.35 : 1), in: Circle())
            }
            .disabled(!session.busy && empty)
            .accessibilityLabel(session.busy ? "Detener" : "Enviar")
            .padding(6)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func send() {
        session.send(draft)
        draft = ""
    }
}

/// Markdown de bloques (Markdown.swift) con el estilo de la app: lectura cómoda, tablas con
/// separadores, código en su caja con desplazamiento horizontal.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(Markdown.blocks(text).enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder private func view(_ block: Markdown.Block) -> some View {
        switch block {
        case let .heading(level, text):
            Text(inline(text)).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
        case let .paragraph(text):
            Text(inline(text)).font(.body)
        case let .list(items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(item.marker).foregroundStyle(.secondary).monospacedDigit()
                        Text(inline(item.text))
                    }
                    .padding(.leading, CGFloat(item.indent) * 18)
                }
            }
            .font(.body)
        case let .quote(text):
            HStack(spacing: 12) {
                Capsule().fill(.secondary).frame(width: 3)
                Text(inline(text)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case let .code(code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code).font(.system(.callout, design: .monospaced)).padding(14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.1), in: .rect(cornerRadius: 14, style: .continuous))
        case let .table(rows):
            let width = rows.map(\.count).max() ?? 0
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                        if r > 0 { Divider().overlay(Color.white.opacity(0.15)) }
                        GridRow {
                            ForEach(0..<width, id: \.self) { c in
                                Text(inline(c < row.count ? row[c] : ""))
                                    .font(r == 0 ? .body.weight(.semibold) : .body)
                                    .padding(.vertical, 12)
                            }
                        }
                    }
                }
            }
        case .rule:
            Divider().overlay(Color.white.opacity(0.15))
        }
    }

    /// Negrita, cursiva, `código` y enlaces dentro de la línea.
    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// Un permiso (las opciones del agente) o una escritura (ruta, vista previa, aceptar/rechazar).
private struct AcpRequestCard: View {
    let request: AcpRequest
    let remote: AcpRemote

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if request.kind == "write" {
                let path = request.doc["path"] as? String ?? ""
                Label("Quiere escribir \((path as NSString).lastPathComponent)", systemImage: "square.and.pencil")
                    .font(.footnote.weight(.semibold))
                Text(preview).font(.caption2.monospaced()).foregroundStyle(.white.opacity(0.7)).lineLimit(10)
                HStack {
                    Button("Rechazar", role: .destructive) { remote.respond(request, ["accepted": false]) }
                    Spacer()
                    Button("Aceptar") { remote.respond(request, ["accepted": true]) }.buttonStyle(.glassProminent)
                }
            } else {
                let call = request.doc["toolCall"] as? [String: Any]
                Label(call?["title"] as? String ?? "Solicitud de permiso", systemImage: "hand.raised")
                    .font(.footnote.weight(.semibold))
                ForEach(Array((request.doc["options"] as? [[String: Any]] ?? []).enumerated()), id: \.offset) { _, o in
                    let kind = o["kind"] as? String ?? ""
                    Button(o["name"] as? String ?? o["optionId"] as? String ?? "?") {
                        remote.respond(request, ["option": o["optionId"] as? String ?? ""])
                    }
                    .buttonStyle(.glass)
                    .tint(kind.contains("reject") ? .red : kind.contains("allow") ? .green : nil)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11), in: .rect(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.orange.opacity(0.5)))
    }

    /// Las líneas nuevas y las quitadas, las primeras.
    private var preview: String {
        let old = request.doc["oldText"] as? String ?? "", new = request.doc["newText"] as? String ?? ""
        let a = Set(old.split(separator: "\n")), b = Set(new.split(separator: "\n"))
        let added = new.split(separator: "\n").filter { !a.contains($0) }.prefix(6).map { "+ \($0)" }
        let removed = old.split(separator: "\n").filter { !b.contains($0) }.prefix(4).map { "− \($0)" }
        return (removed + added).joined(separator: "\n")
    }
}
