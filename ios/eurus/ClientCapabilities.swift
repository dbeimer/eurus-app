import Foundation
import LiveKit
import UIKit

/// Contrato de cliente de la app iOS (eurus-agent/docs/client-contexts.md): manifiesto que pide
/// Eurus con `getCapabilities`, los RPC de sus tools y el reparto de compartidas
/// (`eurus.shared_tools` del agente, `eurus.shared_enabled` propio).
nonisolated enum ClientCapabilities {
    static let sharedEnabledKey = "eurus.shared_enabled"
    static let sharedToolsKey = "eurus.shared_tools"
    /// Último `getCapabilities` atendido en esta conexión: `{"at": …, "tools": ["ns.nombre", …]}`.
    static let servedKey = "eurus.capabilities_served"

    static func served(_ stored: String) -> (at: Date, tools: [String])? {
        guard let doc = try? JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any],
              let at = doc["at"] as? Double
        else { return nil }
        return (Date(timeIntervalSince1970: at), doc["tools"] as? [String] ?? [])
    }

    static let tools: [[String: Any]] = [
        [
            "namespace": "clipboard", "name": "read", "shared": true,
            "description": "Read the text currently on the iPhone clipboard. Returns {ok, text}; text is empty when the clipboard holds no text.",
            "rpc_method": "readClipboard",
            "input_schema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "namespace": "clipboard", "name": "write", "shared": true,
            "description": "Put text on the iPhone clipboard so the user can paste it there. Returns {ok}.",
            "rpc_method": "writeClipboard",
            "input_schema": [
                "type": "object",
                "properties": ["text": ["type": "string", "description": "Text to copy."]],
                "required": ["text"],
            ],
        ],
    ]

    /// Mostrar una terminal de Eurus en el panel flotante (TerminalPanel.swift).
    static let terminalShow: [String: Any] = [
        "namespace": "terminal", "name": "show",
        "description": "Show one of your terminals in the iPhone canvas (it opens full screen). Use it after terminal_open, or when the user asks to see a terminal. Returns {ok}.",
        "rpc_method": "showTerminal",
        "input_schema": [
            "type": "object",
            "properties": ["id": ["type": "string", "description": "Terminal id: \"eurus\", \"eurus:<name>\" or \"session:<panelId>\"."]],
            "required": ["id"],
        ],
    ]

    /// Mostrar una sesión de agente de código en una ventana flotante (AcpPanel.swift).
    static let acpShow: [String: Any] = [
        "namespace": "acp", "name": "show",
        "description": "Show a code agent session in the iPhone canvas (it opens full screen), with its conversation, permissions and a box to write to it. Use it when the user asks to see a session. Returns {ok}.",
        "rpc_method": "showAcp",
        "input_schema": [
            "type": "object",
            "properties": ["session": ["type": "string", "description": "Session id from acp_list_sessions."]],
            "required": ["session"],
        ],
    ]

    static var manifest: [String: Any] {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        return [
            "client": ["id": "eurus-ios", "form": "mobile", "os": "ios", "version": version],
            "tools": tools + [terminalShow, acpShow] + ShortcutTools.configured.map(\.manifestEntry),
        ]
    }

    /// Registra los RPC en la sala; hay que hacerlo antes de `session.start()` para que Eurus
    /// encuentre `getCapabilities` al conectar. Los handlers de `Room` sobreviven a reconexiones.
    static func register(on room: Room) async {
        let handlers: [String: RpcHandler] = [
            "getCapabilities": { _ in
                let manifest = manifest
                let names = (manifest["tools"] as? [[String: Any]] ?? [])
                    .map { "\($0["namespace"] ?? "").\($0["name"] ?? "")" }
                UserDefaults.standard.set(json(["at": Date().timeIntervalSince1970, "tools": names]),
                                          forKey: servedKey)
                return json(manifest)
            },
            "readClipboard": { _ in
                let text = await MainActor.run { UIPasteboard.general.string } ?? ""
                return json(["ok": true, "text": text])
            },
            "showTerminal": { data in
                let args = try? JSONSerialization.jsonObject(with: Data(data.payload.utf8)) as? [String: Any]
                let id = args?["id"] as? String ?? "eurus"
                await MainActor.run {
                    NotificationCenter.default.post(name: .eurusShowTerminal, object: nil, userInfo: ["id": id])
                }
                return json(["ok": true])
            },
            "showAcp": { data in
                let args = try? JSONSerialization.jsonObject(with: Data(data.payload.utf8)) as? [String: Any]
                guard let session = args?["session"] as? String, !session.isEmpty else {
                    return json(["ok": false, "code": "invalid_arguments", "error": "session must be a string"])
                }
                await MainActor.run {
                    NotificationCenter.default.post(name: .eurusShowAcp, object: nil, userInfo: ["session": session])
                }
                return json(["ok": true])
            },
            "writeClipboard": { data in
                let args = try? JSONSerialization.jsonObject(with: Data(data.payload.utf8)) as? [String: Any]
                guard let text = args?["text"] as? String else {
                    return json(["ok": false, "code": "invalid_arguments", "error": "text must be a string"])
                }
                await MainActor.run { UIPasteboard.general.string = text }
                return json(["ok": true])
            },
        ]
        for (method, handler) in handlers {
            try? await room.registerRpcMethod(method, handler: handler)
        }
        await ShortcutTools.register(on: room)
    }

    static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: - Compartidas

    struct SharedTool: Identifiable, Hashable {
        var name: String
        var owner: String
        var ownerIdentity: String
        var namespace: String
        var tool: String
        var description: String
        var id: String { name }
    }

    /// Lee el atributo `eurus.shared_tools` del agente: JSON, o gzip+base64 si no empieza por `{`.
    /// `nil` = sin catálogo (sin agente o agente anterior).
    static func catalog(_ raw: String?) -> [SharedTool]? {
        guard let raw, !raw.isEmpty,
              let data = raw.hasPrefix("{") ? Data(raw.utf8) : Data(base64Encoded: raw).flatMap(gunzip),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tools = doc["tools"] as? [[String: Any]]
        else { return nil }
        return tools.compactMap { t in
            guard let name = t["name"] as? String else { return nil }
            return SharedTool(name: name, owner: t["owner"] as? String ?? "",
                              ownerIdentity: t["ownerIdentity"] as? String ?? "",
                              namespace: t["namespace"] as? String ?? "", tool: t["tool"] as? String ?? "",
                              description: t["description"] as? String ?? "")
        }
    }

    /// `eurus.shared_enabled` guardado en UserDefaults como `{"tools": [...]}`.
    static func enabled(_ stored: String) -> Set<String> {
        let doc = try? JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any]
        return Set(doc?["tools"] as? [String] ?? [])
    }

    static func enabledDocument(_ names: Set<String>) -> String {
        json(["tools": names.sorted()])
    }

    /// ponytail: solo cabecera gzip sin campos opcionales (FLG=0, lo que da `gzip.compress` de
    /// Python); si el agente añade nombre de archivo, saltar los campos según FLG.
    private static func gunzip(_ data: Data) -> Data? {
        guard data.count > 18, data[data.startIndex] == 0x1f, data[data.startIndex + 3] == 0 else { return nil }
        let deflate = data.subdata(in: (data.startIndex + 10)..<(data.endIndex - 8))
        return try? (deflate as NSData).decompressed(using: .zlib) as Data
    }
}

extension Notification.Name {
    /// Eurus pidió mostrar una terminal (`terminal.show`); `userInfo["id"]`.
    static let eurusShowTerminal = Notification.Name("eurus.showTerminal")
    /// Eurus pidió mostrar una sesión de código (`acp.show`); `userInfo["session"]`.
    static let eurusShowAcp = Notification.Name("eurus.showAcp")
}
