import ActivityKit
import AppIntents

// Compartido por la app y la extensión del widget (está en los dos targets).

/// Live Activity de la llamada con Eurus: isla dinámica y pantalla bloqueada.
nonisolated struct EurusActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String
        var speaking: Bool
        var isUser: Bool
        var line: String
        var muted: Bool
    }
}

/// Lo que hacen los botones de la isla. iOS ejecuta los intents en el proceso de la app,
/// que rellena estos manejadores al conectarse.
@MainActor enum EurusControls {
    static var toggleMic: () async -> Void = {}
    static var hangUp: () async -> Void = {}
}

nonisolated struct ToggleMicIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Silenciar o activar el micro"

    func perform() async throws -> some IntentResult {
        await EurusControls.toggleMic()
        return .result()
    }
}

nonisolated struct HangUpIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Colgar"

    func perform() async throws -> some IntentResult {
        await EurusControls.hangUp()
        return .result()
    }
}
