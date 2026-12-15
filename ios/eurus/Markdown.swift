import Foundation

/// Markdown de bloques para las respuestas de los agentes: títulos, listas, citas, código, tablas,
/// separadores y párrafos. Lo de dentro de cada línea (negrita, código, enlaces) lo resuelve
/// `AttributedString` al pintarlo (AcpPanel.swift, `MarkdownText`).
/// ponytail: lo justo para respuestas de agentes; sin listas anidadas en bloques ni HTML.
enum Markdown {
    enum Block: Equatable {
        case heading(Int, String)
        case paragraph(String)
        case list([Item])
        case quote(String)
        case code(String)
        case table([[String]])
        case rule
    }

    struct Item: Equatable {
        var marker: String
        var text: String
        var indent: Int
    }

    static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        let lines = text.components(separatedBy: "\n")
        var i = 0
        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        while i < lines.count {
            let line = lines[i], trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flush()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i])
                    i += 1
                }
                out.append(.code(code.joined(separator: "\n")))
                i += 1  // la valla de cierre (o el final, si el agente aún escribe)
                continue
            }
            if trimmed.hasPrefix("|") {
                flush()
                var rows: [[String]] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    if !row.allSatisfy({ "|:- ".contains($0) }) { rows.append(cells(row)) }  // la fila ---
                    i += 1
                }
                out.append(.table(rows))
                continue
            }
            if let item = listItem(line) {
                flush()
                var items = [item]
                i += 1
                while i < lines.count, let next = listItem(lines[i]) {
                    items.append(next)
                    i += 1
                }
                out.append(.list(items))
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                var quote: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst())
                        .trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                out.append(.quote(quote.joined(separator: "\n")))
                continue
            }
            if let level = headingLevel(trimmed) {
                flush()
                out.append(.heading(level, String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                out.append(.rule)
            } else if trimmed.isEmpty {
                flush()
            } else {
                paragraph.append(trimmed)
            }
            i += 1
        }
        flush()
        return out
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    private static func cells(_ row: String) -> [String] {
        var parts = row.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    /// `- x`, `* x`, `+ x` o `1. x` / `1) x`; dos espacios de sangría por nivel.
    private static func listItem(_ line: String) -> Item? {
        let indent = line.prefix(while: { $0 == " " }).count / 2
        let s = line.trimmingCharacters(in: .whitespaces)
        for bullet in ["- ", "* ", "+ "] where s.hasPrefix(bullet) {
            let rest = String(s.dropFirst(2))
            if rest.hasPrefix("[ ] ") { return Item(marker: "☐", text: String(rest.dropFirst(4)), indent: indent) }
            if rest.hasPrefix("[x] ") { return Item(marker: "☑", text: String(rest.dropFirst(4)), indent: indent) }
            return Item(marker: "•", text: rest, indent: indent)
        }
        let digits = s.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let after = s.dropFirst(digits.count)
        guard let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " else { return nil }
        return Item(marker: "\(digits).", text: String(after.dropFirst(2)), indent: indent)
    }

    static func selfTest() {
        let b = blocks("""
        # Título
        Hola **mundo**
        sigue

        | A | B |
        |---|:-:|
        | 1 | 2 |

        - uno
          - dos
        3. tres

        ```swift
        let x = 1
        ```
        > cita
        ---
        """)
        precondition(b == [
            .heading(1, "Título"),
            .paragraph("Hola **mundo**\nsigue"),
            .table([["A", "B"], ["1", "2"]]),
            .list([Item(marker: "•", text: "uno", indent: 0), Item(marker: "•", text: "dos", indent: 1),
                   Item(marker: "3.", text: "tres", indent: 0)]),
            .code("let x = 1"),
            .quote("cita"),
            .rule,
        ], "bloques de markdown: \(b)")
        precondition(blocks("```\nsin cerrar") == [.code("sin cerrar")], "código que aún se escribe")
        precondition(blocks("#sin espacio") == [.paragraph("#sin espacio")], "un # sin espacio no es título")
    }
}
