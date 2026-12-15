import AVFAudio
import AppIntents
import Foundation
import LiveKit
import UIKit

/// Atajos de la app Atajos publicados como tools `shortcuts.<nombre>`. iOS no deja listar ni
/// leer los atajos, así que se configuran a mano en Ajustes. Se ejecutan con
/// `shortcuts://x-callback-url/run-shortcut`: los argumentos van como texto JSON (el atajo empieza
/// con «Obtener diccionario de la entrada») y el resultado vuelve por `eurus://shortcut/…`.
nonisolated struct ShortcutTool: Codable, Identifiable, Hashable {
    struct Param: Codable, Identifiable, Hashable {
        var id = UUID()
        var name = ""
        var type = "string"
        var required = true
        var description = ""
    }

    var id = UUID()
    /// Nombre exacto del atajo en la app Atajos.
    var shortcut = ""
    var description = ""
    var params: [Param] = []
    /// `true`: solo lo inicia, sin respuesta. Si no, la respuesta llega cuando el atajo llama a
    /// «Notificar a Eurus». Opcional para que los atajos guardados antes sigan leyéndose.
    var startOnly: Bool?

    var waits: Bool { startOnly != true }

    /// Nombre de la tool: el del atajo en minúsculas, solo `a-z`, `0-9` y `_`.
    var toolName: String {
        let folded = shortcut.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let slug = folded.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "_" }.joined()
        return slug.split(separator: "_").joined(separator: "_")
    }

    var rpcMethod: String { "runShortcut.\(toolName)" }

    var manifestEntry: [String: Any] {
        var properties: [String: Any] = [:]
        for p in params where !p.name.isEmpty {
            properties[p.name] = ["type": p.type, "description": p.description]
        }
        return [
            "namespace": "shortcuts", "name": toolName,
            "description": "\(description) Runs the iOS Shortcut «\(shortcut)» on the iPhone (the app must be open). "
                + (waits
                    ? "Returns at once {ok, pending, run_id}: it is still running. Its result arrives later as a 'shortcuts' notice with that run_id as key: shortcut_done (with the result), shortcut_error or shortcut_cancelled."
                    : "Only starts it: returns at once {ok, started, run_id} and no result comes back. A failure arrives as a 'shortcuts' notice (shortcut_error or shortcut_cancelled) with that run_id as key."),
            "rpc_method": rpcMethod,
            "input_schema": ["type": "object", "properties": properties,
                             "required": params.filter { $0.required && !$0.name.isEmpty }.map(\.name)],
        ]
    }
}

nonisolated enum ShortcutTools {
    static let storageKey = "eurus.shortcut_tools"

    static func load(_ stored: String) -> [ShortcutTool] {
        (try? JSONDecoder().decode([ShortcutTool].self, from: Data(stored.utf8))) ?? []
    }

    static func save(_ tools: [ShortcutTool]) -> String {
        (try? JSONEncoder().encode(tools)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    /// Los configurados con nombre, sin nombres de tool repetidos.
    static var configured: [ShortcutTool] {
        var seen = Set<String>()
        return load(UserDefaults.standard.string(forKey: storageKey) ?? "")
            .filter { !$0.toolName.isEmpty && seen.insert($0.toolName).inserted }
    }

    /// Un RPC por atajo; el handler busca la configuración al llamar, así editar un atajo no
    /// necesita volver a registrar. Uno nuevo entra al manifiesto en la siguiente conexión.
    static func register(on room: Room) async {
        await MainActor.run { ShortcutRunner.room = room }
        for tool in configured {
            let name = tool.toolName
            try? await room.registerRpcMethod(tool.rpcMethod) { data in
                guard let tool = configured.first(where: { $0.toolName == name }) else {
                    return ClientCapabilities.json(["ok": false, "code": "state_gone", "error": "shortcut removed"])
                }
                return await ShortcutRunner.run(tool.shortcut, input: data.payload, waits: tool.waits)
            }
        }
    }
}

/// Lanza el atajo con su `run_id` en el diccionario de entrada y responde al momento. Si espera
/// respuesta, la manda el atajo con «Notificar a Eurus»; si falla o se cancela, avisa la vuelta
/// `eurus://shortcut/<run_id>/<error|cancel>` (la de éxito solo trae la app al frente). Todo va a
/// Eurus por el RPC `notify` (`source: shortcuts`, `key: run_id`). ponytail: los pendientes
/// viven en memoria; si iOS mata la app, se pierden.
@MainActor
enum ShortcutRunner {
    /// La sala de la app; la rellena `ShortcutTools.register`.
    static var room: Room?
    private static var pending: [String: String] = [:]  // run_id → nombre del atajo

    static func run(_ shortcut: String, input: String, waits: Bool) async -> String {
        guard UIApplication.shared.applicationState == .active else {
            return ClientCapabilities.json(["ok": false, "code": "app_in_background",
                                            "error": "Open the Eurus app on the iPhone to run shortcuts."])
        }
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        var args = (try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any]) ?? [:]
        args["run_id"] = id
        var url = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        url.queryItems = [
            .init(name: "name", value: shortcut),
            .init(name: "input", value: "text"),
            .init(name: "text", value: ClientCapabilities.json(args)),
            .init(name: "x-success", value: "eurus://shortcut/\(id)/success"),
            .init(name: "x-error", value: "eurus://shortcut/\(id)/error"),
            .init(name: "x-cancel", value: "eurus://shortcut/\(id)/cancel"),
        ]
        pending[id] = shortcut  // antes de abrir Atajos: su vuelta puede llegar enseguida
        guard let target = url.url, await UIApplication.shared.open(target) else {
            pending.removeValue(forKey: id)
            return ClientCapabilities.json(["ok": false, "code": "open_failed", "error": "Could not open Shortcuts."])
        }
        return ClientCapabilities.json(["ok": true, waits ? "pending" : "started": true, "run_id": id])
    }

    /// `onOpenURL`: la vuelta de Atajos. El éxito no avisa: lo hace «Notificar a Eurus».
    static func handle(_ url: URL) {
        guard url.scheme == "eurus", url.host() == "shortcut" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, let shortcut = pending.removeValue(forKey: parts[0]) else { return }
        let id = parts[0]
        let error = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "errorMessage" }?.value ?? ""
        switch parts[1] {
        case "cancel":
            Task { try? await notify(id, kind: "shortcut_cancelled",
                                     text: "The shortcut «\(shortcut)» (run_id \(id)) was cancelled.") }
        case "error":
            Task { try? await notify(id, kind: "shortcut_error",
                                     text: "The shortcut «\(shortcut)» (run_id \(id)) failed: \(error)") }
        default: break
        }
    }

    /// «Notificar a Eurus»: la ejecución terminó bien.
    static func finish(_ id: String, result: String) async throws {
        let shortcut = pending[id].map { "«\($0)» " } ?? ""
        try await notify(id, kind: "shortcut_done",
                         text: "The shortcut \(shortcut)(run_id \(id)) finished. Result: \(result)")
    }

    static func notify(_ id: String, kind: String, text: String) async throws {
        guard let room, let agent = room.remoteParticipants.values.first(where: \.isAgent)?.identity else {
            throw ShortcutNotifyError.notConnected
        }
        let payload = ClientCapabilities.json(["source": "shortcuts", "kind": kind, "key": id, "text": text])
        _ = try await room.localParticipant.performRpc(destinationIdentity: agent, method: "notify", payload: payload)
    }
}

enum ShortcutNotifyError: Error, CustomLocalizedStringResourceConvertible {
    case notConnected
    var localizedStringResource: LocalizedStringResource { "Eurus no está conectado: abre la app y conecta." }
}

/// Acción de la app Atajos: el atajo que lanzó Eurus la pone al final para avisar de que terminó.
nonisolated struct NotifyEurusIntent: AppIntent {
    static let title: LocalizedStringResource = "Notificar a Eurus"
    static let description = IntentDescription(
        "Avisa a Eurus de que terminó la ejecución que él lanzó. Pásale el run_id del diccionario de entrada.")

    @Parameter(title: "ID de ejecución") var runId: String
    @Parameter(title: "Resultado") var result: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Notificar a Eurus que \(\.$runId) terminó con \(\.$result)")
    }

    func perform() async throws -> some IntentResult {
        try await ShortcutRunner.finish(runId.trimmingCharacters(in: .whitespacesAndNewlines), result: result ?? "")
        return .result()
    }
}

/// «Oye Siri, despierta a Eurus» (o la pulsación larga de los AirPods con Siri): Eurus deja de
/// esperar su nombre y el micro se activa. Corre en segundo plano, también bloqueado; sin llamada
/// conectada no puede abrir el micro desde ahí y lo dice.
nonisolated struct WakeEurusIntent: AppIntent {
    static let title: LocalizedStringResource = "Despertar a Eurus"
    static let description = IntentDescription("Despierta a Eurus en la llamada en curso y activa el micrófono.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await ShortcutRunner.wake()
        return .result(dialog: "Eurus te escucha.")
    }
}

extension ShortcutRunner {
    static func wake() async throws {
        guard let room, let agent = room.remoteParticipants.values.first(where: \.isAgent)?.identity else {
            throw ShortcutNotifyError.notConnected
        }
        _ = try await room.localParticipant.setMicrophone(enabled: true)
        try? AVAudioApplication.shared.setInputMuted(false)
        _ = try await room.localParticipant.performRpc(
            destinationIdentity: agent, method: "setAwake", payload: #"{"awake":true}"#)
    }
}

nonisolated struct EurusShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: WakeEurusIntent(),
                    phrases: ["Despierta a \(.applicationName)", "Despertar \(.applicationName)",
                              "Hola \(.applicationName)"],
                    shortTitle: "Despertar a Eurus", systemImageName: "waveform")
    }
}
