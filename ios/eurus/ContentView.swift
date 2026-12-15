import AVFAudio
import LiveKit
import SwiftUI

/// La `Session` del SDK conecta, enciende el micro y junta las transcripciones (`lk.transcription`).
struct ContentView: View {
    // Pantalla compartida por la extensión de Broadcast (sigue fuera de la app); ScreenCaptureKit
    // se corta al salir de la app.
    @StateObject private var session = Session(
        tokenSource: EurusTokenSource(),
        options: SessionOptions(
            room: Room(roomOptions: RoomOptions(
                defaultScreenShareCaptureOptions: ScreenShareCaptureOptions(useScreenCaptureKit: false))),
            preConnectAudio: false))

    var body: some View {
        #if DEBUG
        // Capturas del simulador sin servidor: EURUS_DEMO=listening|thinking|speaking|…
        if let demo = ProcessInfo.processInfo.environment["EURUS_DEMO"] {
            VoiceScreen(call: .demo(demo), actions: .init())
        } else {
            LiveVoiceView(session: session, room: session.room)
        }
        #else
        LiveVoiceView(session: session, room: session.room)
        #endif
    }
}

/// Mintea un token nuevo en cada conexión con los ajustes guardados (sala nueva = sesión nueva).
nonisolated struct EurusTokenSource: TokenSourceFixed {
    func fetch() async throws -> TokenSourceResponse {
        try await MainActor.run {
            let defaults = UserDefaults.standard
            let url = defaults.string(forKey: LiveKitConfig.urlKey) ?? ""
            guard let serverURL = URL(string: url) else { throw URLError(.badURL) }
            let token = try LiveKitConfig.token(
                apiKey: defaults.string(forKey: LiveKitConfig.apiKeyKey) ?? "",
                apiSecret: LiveKitConfig.apiSecret,
                agentName: defaults.string(forKey: LiveKitConfig.agentNameKey) ?? "")
            return TokenSourceResponse(serverURL: serverURL, participantToken: token)
        }
    }
}

/// Traduce la sala de LiveKit al estado que pinta `VoiceScreen`, y lo refleja en la isla.
private struct LiveVoiceView: View {
    @ObservedObject var session: Session
    @ObservedObject var room: Room
    @AppStorage(LiveKitConfig.urlKey) private var serverUrl = ""
    @AppStorage(LiveKitConfig.apiKeyKey) private var apiKey = ""
    @AppStorage(ClientCapabilities.sharedEnabledKey) private var sharedEnabled = ""
    @State private var showSettings = false
    @State private var showChat = false
    @StateObject private var tools = EurusToolFeed()
    /// Centro del orbe: el eje de las ventanas que giran.
    @State private var orbCenter = CGPoint(x: UIScreen.main.bounds.midX, y: UIScreen.main.bounds.midY)
    @State private var terminals: TerminalDesk?
    @Environment(\.scenePhase) private var scenePhase

    private var agent: Participant? {
        room.remoteParticipants.values.first(where: \.isAgent)
    }

    private var phase: CallState.Phase {
        switch room.connectionState {
        case .disconnected, .disconnecting: .offline
        case .connecting, .reconnecting: .connecting
        case .connected:
            switch agent?.agentState {
            case nil, .idle, .initializing: .waiting
            case .listening: .listening
            case .thinking: .thinking
            case .speaking: .speaking
            }
        }
    }

    private var call: CallState {
        let local = room.localParticipant
        let phase = phase
        let last = session.messages.last
        return CallState(
            phase: phase,
            // El aro sigue a quien habla: al agente cuando responde, a ti cuando escucha.
            level: CGFloat(phase == .speaking ? agent?.audioLevel ?? 0 : local.audioLevel),
            muted: phase != .offline && !local.isMicrophoneEnabled(),
            asleep: agent?.attributes["eurus.listening"] == "asleep",
            elsewhere: agent?.attributes["eurus.floor"] == "elsewhere",
            sharing: local.isScreenShareEnabled(),
            line: last.map { .init(text: $0.line.text, isUser: $0.line.isUser, isFinal: $0.isFinal) })
    }

    private var activityState: EurusActivityAttributes.ContentState? {
        let call = call
        guard call.phase != .offline else { return nil }
        return .init(status: call.statusText, speaking: call.phase == .speaking,
                     isUser: call.line?.isUser ?? false, line: call.line?.text ?? "", muted: call.muted)
    }

    /// La pantalla de voz; con las ventanas de Eurus, también su canvas (las órbitas del orbe).
    @ViewBuilder private var screen: some View {
        let voice = VoiceScreen(call: call, actions: .init(
            connect: { Task { await connect() } },
            hangUp: { Task { await session.end() } },
            toggleMic: { Task { await toggleMic() } },
            toggleShare: {
                let sharing = room.localParticipant.isScreenShareEnabled()
                Task { _ = try? await room.localParticipant.setScreenShare(enabled: !sharing) }
            },
            openSettings: { showSettings = true },
            openTerminal: { desk().showList = true },
            openChat: { showChat = true }),
            onOrb: { orbCenter = $0 })
        if let terminals {
            OrbitCanvas(desk: terminals, orb: orbCenter) { voice }
        } else {
            voice
        }
    }

    var body: some View {
        screen
        .sheet(isPresented: $showSettings) { SettingsView(room: room) }
        .sheet(isPresented: $showChat) {
            EurusChat(session: session, feed: tools, thinking: phase == .thinking)
                .presentationDetents([.medium, .large])
                .presentationBackground(.black)
        }
        .alert("No se pudo conectar", isPresented: .constant(session.error != nil)) {
            Button("Ajustes") { session.dismissError(); showSettings = true }
            Button("OK", role: .cancel) { session.dismissError() }
        } message: {
            Text("Revisa que el servidor de LiveKit esté encendido y que la URL y las claves sean correctas.")
        }
        .onChange(of: activityState) { _, state in LiveActivity.show(state) }
        .onOpenURL { ShortcutRunner.handle($0) }
        .onReceive(NotificationCenter.default.publisher(for: .eurusShowTerminal)) { note in
            // Eurus pidió mostrar una terminal: su ventana se abre, o vuelve al frente si ya está.
            let desk = desk()
            let id = note.userInfo?["id"] as? String ?? "eurus"
            Task {
                await desk.remote.refresh()
                await desk.open(id: id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .eurusShowAcp)) { note in
            // Eurus pidió mostrar una sesión de código (`acp.show`).
            guard let id = note.userInfo?["session"] as? String else { return }
            showAcp(id)
        }
        // Al conectar, al reconectar y al cambiar en Ajustes.
        .onChange(of: room.connectionState) { _, state in
            if state == .connected {
                AirPodsMute.observe()  // otra vez, con el audio de la llamada ya activo
                Task { await publishSharedEnabled() }
                Task { await desk().acp.refresh() }  // sus RPC (permisos) quedan registradas ya
            }
        }
        .onChange(of: sharedEnabled) { Task { await publishSharedEnabled() } }
        // Al abrir la app (o volver a ella) sin llamada, conecta sola si ya está configurada.
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active, room.connectionState == .disconnected, isConfigured else { return }
            Task { await connect() }
        }
        .task {
            await LiveActivity.endLeftovers()
            EurusControls.toggleMic = { await toggleMic() }
            EurusControls.hangUp = { [session] in await session.end() }
            AirPodsMute.onChange = { muted in Task { await airPodsMute(muted) } }
        }
    }

    /// Pulsación del tallo de los AirPods (o la corona) en llamada. Silenciar apaga el micro;
    /// activarlo también despierta a Eurus (sin decir su nombre). Un aviso que repite el estado
    /// que ya tiene el micro no es una pulsación (iOS lo reenvía al activarse la sesión).
    private func airPodsMute(_ muted: Bool) async {
        let micOn = room.localParticipant.isMicrophoneEnabled()
        guard room.connectionState == .connected, muted == micOn else { return }
        if muted {
            _ = try? await room.localParticipant.setMicrophone(enabled: false)
        } else {
            try? await ShortcutRunner.wake()
        }
    }

    /// Las ventanas flotantes (terminales y sesiones), creadas una vez por sala.
    private func desk() -> TerminalDesk {
        if let terminals { return terminals }
        let desk = TerminalDesk(room: room)
        desk.acp.onRequest = { id in showAcp(id) }  // un permiso pendiente abre su sesión
        terminals = desk
        return desk
    }

    private func showAcp(_ id: String) {
        let desk = desk()
        Task {
            await desk.acp.refresh()
            await desk.openAcp(id)
        }
    }

    private func toggleMic() async {
        let enabled = room.localParticipant.isMicrophoneEnabled()
        _ = try? await room.localParticipant.setMicrophone(enabled: !enabled)
        // El sistema (y los AirPods) siguen al botón de la app.
        try? AVAudioApplication.shared.setInputMuted(enabled)
    }

    private var isConfigured: Bool {
        !serverUrl.isEmpty && !apiKey.isEmpty && !LiveKitConfig.apiSecret.isEmpty
    }

    private func connect() async {
        guard isConfigured else {
            showSettings = true
            return
        }
        UserDefaults.standard.removeObject(forKey: ClientCapabilities.servedKey)  // conexión nueva
        await ClientCapabilities.register(on: room)
        await tools.register(on: room)
        try? AVAudioApplication.shared.setInputMuted(false)  // cada llamada empieza con micro
        await session.start()
    }

    private func publishSharedEnabled() async {
        guard room.connectionState == .connected else { return }
        let doc = ClientCapabilities.enabledDocument(ClientCapabilities.enabled(sharedEnabled))
        try? await room.localParticipant.set(attributes: [ClientCapabilities.sharedEnabledKey: doc])
    }
}

extension ReceivedMessage {
    /// Texto de la intervención y si es del usuario.
    var line: (text: String, isUser: Bool) {
        switch content {
        case let .agentTranscript(text): (text, false)
        case let .userTranscript(text), let .userInput(text): (text, true)
        }
    }
}

/// Press to Mute de los AirPods sin CallKit: la app se apunta observando
/// `inputMuteStateChangeNotification`. Hay que crear antes la instancia compartida (si no, iOS
/// rechaza la pulsación con «Cannot Control Mic with AirPods») y el observador vive lo que la app,
/// no lo que una vista; se registra otra vez al activarse el audio de cada llamada.
@MainActor
enum AirPodsMute {
    static var onChange: ((Bool) -> Void)?
    private static var token: NSObjectProtocol?

    static func observe() {
        _ = AVAudioApplication.shared
        if let token { NotificationCenter.default.removeObserver(token) }
        token = NotificationCenter.default.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification, object: nil, queue: .main
        ) { note in
            guard let muted = note.userInfo?[AVAudioApplication.muteStateKey] as? Bool else { return }
            MainActor.assumeIsolated { onChange?(muted) }
        }
    }
}
