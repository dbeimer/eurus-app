import Combine
import LiveKit
import SwiftUI

/// Las llamadas a tools de Eurus, del text stream `eurus/tool` (eurus-agent/docs/tool-events.md):
/// una al empezar y otra con la salida al terminar, con el mismo `toolCallId`.
@MainActor final class EurusToolFeed: ObservableObject {
    struct Call: Identifiable {
        let id: String
        let at: Date
        var title: String
        var status: String
        var media: [ToolMedia]
    }

    @Published var calls: [Call] = []
    private var registered = false

    /// Una vez por sala: los handlers de `Room` sobreviven a las reconexiones.
    func register(on room: Room) async {
        guard !registered else { return }
        registered = true
        try? await room.registerTextStreamHandler(for: "eurus/tool") { [weak self] reader, _ in
            let raw = try await reader.readAll()
            guard let ev = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let id = ev["toolCallId"] as? String else { return }
            let media = ToolMedia.find(in: ev["content"] ?? "")
            await MainActor.run { self?.apply(id, ev, media) }
        }
    }

    private func apply(_ id: String, _ ev: [String: Any], _ media: [ToolMedia]) {
        let title = ev["title"] as? String ?? "Herramienta", status = ev["status"] as? String ?? "in_progress"
        if let i = calls.firstIndex(where: { $0.id == id }) {
            calls[i].status = status
            if !media.isEmpty { calls[i].media = media }
        } else if status != "cancelled" { // retirada por un reinicio: su tarjeta ya no está
            calls.append(Call(id: id, at: Date(), title: title, status: status, media: media))
        }
    }
}

/// El estado de una llamada, en el chat de Eurus y en los paneles ACP.
struct ToolStatus: View {
    let status: String

    var body: some View {
        switch status {
        case "completed": Image(systemName: "checkmark").foregroundStyle(.secondary)
        case "failed": Image(systemName: "xmark").foregroundStyle(.red)
        case "needs_approval": Label("Esperando aprobación", systemImage: "clock").fixedSize()
        case "rejected": Label("Rechazada", systemImage: "nosign").foregroundStyle(.secondary).fixedSize()
        case "cancelled": Label("Sin aprobar", systemImage: "nosign").foregroundStyle(.secondary).fixedSize()
        default: ProgressView().controlSize(.mini)
        }
    }
}

/// Chat de texto con Eurus: la transcripción de la llamada (`Session.messages` del SDK, también lo
/// que escribes), sus tools con el multimedia que devuelven, y una caja que manda texto por
/// `lk.chat` (`Session.send(text:)`).
struct EurusChat: View {
    @ObservedObject var session: Session
    @ObservedObject var feed: EurusToolFeed
    let thinking: Bool
    @State private var draft = ""
    @Environment(\.dismiss) private var dismiss

    private enum Entry: Identifiable {
        case message(ReceivedMessage)
        case tool(EurusToolFeed.Call)
        var id: String { switch self { case let .message(m): "m\(m.id)"; case let .tool(c): "t\(c.id)" } }
        var at: Date { switch self { case let .message(m): m.timestamp; case let .tool(c): c.at } }
    }

    private var entries: [Entry] {
        (session.messages.map(Entry.message) + feed.calls.map(Entry.tool)).sorted { $0.at < $1.at }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(entries) { row($0).id($0.id) }
                        if thinking {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text("Pensando…").foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .onChange(of: entries.count) { withAnimation(.smooth) { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: session.messages.last?.line.text) { proxy.scrollTo("end", anchor: .bottom) }
                .safeAreaInset(edge: .bottom) { composer.padding(.horizontal, 12).padding(.bottom, 8) }
            }
            .navigationTitle("Eurus")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cerrar", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private func row(_ entry: Entry) -> some View {
        switch entry {
        case let .message(m):
            let line = m.line
            if line.isUser {
                Text(line.text)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Color(red: 0.16, green: 0.26, blue: 0.52), in: .rect(cornerRadius: 22, style: .continuous))
                    .padding(.leading, 48)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                // Una tarjeta de Eurus viene dentro del texto: se dibuja en su sitio (EurusCard.swift).
                let parts = EurusCard.split(line.text)
                VStack(alignment: .leading, spacing: 14) {
                    if !parts.before.isEmpty { MarkdownText(text: parts.before) }
                    if let card = parts.card {
                        EurusCardView(card: card) { label in
                            Task { await session.send(text: "Respuesta a «\(card.title)»: \(label)") }
                        }
                    }
                    if !parts.after.isEmpty { MarkdownText(text: parts.after) }
                }
                .opacity(m.isFinal ? 1 : 0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { Button("Copiar", systemImage: "doc.on.doc") { UIPasteboard.general.string = parts.before } }
            }
        case let .tool(c):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ToolStatus(status: c.status)
                    Text(c.title).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.footnote.weight(.semibold))
                MediaStrip(media: c.media)
            }
        }
    }

    private var composer: some View {
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("Escribe a Eurus", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .padding(.leading, 18)
                .padding(.vertical, 13)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(empty ? 0.35 : 1), in: Circle())
            }
            .disabled(empty)
            .accessibilityLabel("Enviar")
            .padding(6)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        Task { await session.send(text: text) }
    }
}
