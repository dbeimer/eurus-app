import SwiftUI

/// Una tarjeta de Eurus: el JSON de un bloque `eurus-card` de su respuesta. El formato es uno
/// para todos los clientes: `agent/docs/card.schema.json` en el repositorio de Eurus.
/// ponytail: se dibuja lo que solo se muestra y las opciones; un campo de formulario sale con su
/// etiqueta y se contesta por voz o escribiendo. Campos editables cuando el iPhone los necesite.
struct EurusCard {
    struct Option: Identifiable {
        let id: String
        let label: String
        let effect: String
        let recommended: Bool
    }

    struct Part: Identifiable {
        let id: Int
        let type: String
        let label: String
        let text: String
        let options: [String]
        let columns: [String]
        let rows: [[String]]
        let value: Double?
        let max: Double?
        let cards: [[String]]
    }

    let kind: String
    let title: String
    let detail: String
    let options: [Option]
    let parts: [Part]

    /// Lo que solo se muestra: no espera respuesta.
    static let shown: Set<String> = ["note", "image", "audio", "progress", "checklist", "flashcards", "list", "table"]

    /// El texto de una respuesta partido en lo de antes, la tarjeta y lo de después. Mientras el
    /// bloque llega (sin cerrar) no se enseña su JSON a medias.
    static func split(_ text: String) -> (before: String, card: EurusCard?, after: String) {
        guard let open = text.range(of: "```eurus-card") else { return (text, nil, "") }
        let before = String(text[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let close = text.range(of: "```", range: open.upperBound..<text.endIndex) else { return (before, nil, "") }
        let after = String(text[close.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let json = Data(text[open.upperBound..<close.lowerBound].utf8)
        guard let raw = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return (before, nil, after) }
        return (before, EurusCard(raw), after)
    }

    init?(_ raw: [String: Any]) {
        guard let kind = raw["kind"] as? String, let title = raw["title"] as? String else { return nil }
        self.kind = kind
        self.title = title
        detail = raw["detail"] as? String ?? ""
        options = (raw["options"] as? [[String: Any]] ?? []).compactMap { o in
            guard let label = o["label"] as? String else { return nil }
            return Option(id: o["id"] as? String ?? label, label: label, effect: o["effect"] as? String ?? "",
                          recommended: o["recommended"] as? Bool ?? false)
        }
        parts = (raw["parts"] as? [[String: Any]] ?? []).prefix(12).enumerated().map { i, p in
            let columns = (p["columns"] as? [Any] ?? []).map(EurusCard.name)
            let rows = (p["rows"] as? [Any] ?? p["items"] as? [Any] ?? []).prefix(50).map { row -> [String] in
                if let cells = row as? [Any] { return cells.map(EurusCard.name) }
                if let cells = row as? [String: Any], !columns.isEmpty { return columns.map { EurusCard.name(cells[$0] ?? "") } }
                return [EurusCard.name(row)]
            }
            return Part(
                id: i, type: p["type"] as? String ?? "note", label: p["label"] as? String ?? "",
                text: p["text"] as? String ?? "", options: (p["options"] as? [Any] ?? []).map(EurusCard.name),
                columns: columns, rows: rows, value: (p["value"] as? NSNumber)?.doubleValue,
                max: (p["max"] as? NSNumber)?.doubleValue,
                cards: (p["cards"] as? [[String: Any]] ?? []).map { [EurusCard.name($0["front"] ?? ""), EurusCard.name($0["back"] ?? "")] }
            )
        }
    }

    /// Una opción, fila o columna escrita como texto o como `{label}`.
    private static func name(_ value: Any) -> String {
        if let named = value as? [String: Any] { return named["label"] as? String ?? named["id"] as? String ?? "" }
        if let text = value as? String { return text }
        return value is NSNull ? "" : "\(value)"
    }
}

/// La tarjeta dibujada con piezas del iPhone. `answer` recibe la etiqueta de la opción elegida.
struct EurusCardView: View {
    let card: EurusCard
    let answer: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(card.title).font(.headline)
            if !card.detail.isEmpty { Text(card.detail).font(.subheadline).foregroundStyle(.secondary) }
            ForEach(card.parts) { part($0) }
            ForEach(card.options) { option in
                Button { answer(option.label) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label).fontWeight(option.recommended ? .semibold : .regular)
                        if !option.effect.isEmpty { Text(option.effect).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func part(_ part: EurusCard.Part) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !part.label.isEmpty { Text(part.label).font(.footnote.weight(.semibold)).foregroundStyle(.secondary) }
            switch part.type {
            case "note":
                Text(part.text)
            case "list":
                ForEach(Array(part.rows.enumerated()), id: \.offset) { _, row in
                    Text("• " + (row.first ?? ""))
                }
            case "table":
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    GridRow { ForEach(Array(part.columns.enumerated()), id: \.offset) { _, c in Text(c).font(.caption.weight(.semibold)) } }
                    ForEach(Array(part.rows.enumerated()), id: \.offset) { _, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(cell).font(.callout) } }
                    }
                }
            case "progress":
                ProgressView(value: min(part.value ?? 0, part.max ?? 1), total: Swift.max(part.max ?? 1, 0.0001))
            case "flashcards":
                ForEach(Array(part.cards.enumerated()), id: \.offset) { _, sides in
                    DisclosureGroup(sides.first ?? "") { Text(sides.last ?? "").frame(maxWidth: .infinity, alignment: .leading) }
                }
            default:
                // Lo que este cliente aún no dibuja nunca se calla: su texto, sus opciones y cómo seguir.
                if !part.text.isEmpty { Text(part.text) }
                if !part.options.isEmpty { Text(part.options.joined(separator: " · ")).font(.callout) }
                Text(EurusCard.shown.contains(part.type) ? "Se ve en el escritorio." : "Contéstalo por voz o escribiendo.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
