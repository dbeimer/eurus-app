import SwiftUI

/// Lo que la pantalla de voz necesita saber de la llamada; `LiveVoiceView` lo saca de LiveKit.
struct CallState: Equatable {
    enum Phase { case offline, connecting, waiting, listening, thinking, speaking }

    struct Line: Equatable {
        var text: String
        var isUser: Bool
        var isFinal: Bool
    }

    var phase: Phase
    /// Nivel de audio 0–1 de quien habla (el agente al responder, tú al escuchar).
    var level: CGFloat = 0
    var muted = false
    /// Eurus duerme (atributo `eurus.listening` = asleep): solo despierta al oír «Eurus».
    var asleep = false
    /// Otro dispositivo tiene el turno (atributo `eurus.floor` = elsewhere): este no se oye.
    var elsewhere = false
    var sharing = false
    var line: Line?

    var statusText: String {
        switch phase {
        case .offline: "Sin conexión"
        case .connecting: "Conectando…"
        case .waiting: "Esperando a Eurus…"
        case .listening where elsewhere && !muted: "Escucha otro dispositivo"
        case .listening: asleep ? "Dormido · di «Eurus»" : muted ? "Micrófono silenciado" : "Escuchando"
        case .thinking: "Pensando…"
        case .speaking: "Hablando"
        }
    }
}

struct VoiceActions {
    var connect: () -> Void = {}
    var hangUp: () -> Void = {}
    var toggleMic: () -> Void = {}
    var toggleShare: () -> Void = {}
    var openSettings: () -> Void = {}
    var openTerminal: () -> Void = {}
    var openChat: () -> Void = {}
}

/// Pantalla de voz. Tres zonas: arriba lo secundario (pantalla compartida, ajustes), en el centro
/// exacto el orbe con su estado y la última intervención, abajo los controles de la llamada.
struct VoiceScreen: View {
    let call: CallState
    let actions: VoiceActions
    /// Centro del orbe en el espacio `orbit`: el eje de las ventanas que giran (TerminalPanel.swift).
    var onOrb: (CGPoint) -> Void = { _ in }

    /// Altura reservada bajo el orbe (estado + última frase). Encima va un contrapeso más corto:
    /// el orbe queda algo por encima del centro y no se mueve diga lo que diga la transcripción.
    private static let captionHeight: CGFloat = 132
    /// Conectado, la pantalla queda vacía: solo el holograma. Un toque muestra los controles y se
    /// esconden solos al rato.
    @State private var showControls = false
    private var controlsVisible: Bool { call.phase == .offline || showControls }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // El holograma ocupa toda la pantalla y se toca: girar, acercar, enderezar.
            Orb(call: call) { showControls.toggle() }
                .ignoresSafeArea()
                .onGeometryChange(for: CGPoint.self) { g in
                    let f = g.frame(in: .named("orbit"))
                    return CGPoint(x: f.midX, y: f.midY)
                } action: { onOrb($0) }
            Caption(call: call)
                .frame(height: Self.captionHeight, alignment: .top)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 110)  // sobre los controles de la llamada
                .allowsHitTesting(false)
                .padding(.horizontal, 32)
        }
        .overlay(alignment: .top) { if controlsVisible { topBar.transition(.opacity) } }
        .overlay(alignment: .bottom) { if controlsVisible { controls.transition(.opacity) } }
        .animation(.smooth(duration: 0.3), value: controlsVisible)
        .statusBarHidden(!controlsVisible)  // hora, batería y señal solo junto a los controles
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        .task(id: showControls) {
            guard showControls else { return }
            try? await Task.sleep(for: .seconds(5))
            showControls = false
        }
        .animation(.smooth(duration: 0.35), value: call.phase == .offline)
        .animation(.smooth(duration: 0.25), value: call.sharing)
        .preferredColorScheme(.dark)
    }

    private var topBar: some View {
        GlassEffectContainer(spacing: 24) {  // más que el hueco: los botones se funden como gotas
            HStack(spacing: 6) {
                Status(call: call)
                    .layoutPriority(-1)  // con poco espacio se acorta el estado, no los botones
                Spacer()
                if call.phase != .offline {
                    GlassButton(title: "Escribir a Eurus", symbol: "text.bubble", action: actions.openChat)
                        .transition(.opacity)
                    GlassButton(title: "Terminales y sesiones", symbol: "apple.terminal", action: actions.openTerminal)
                        .transition(.opacity)
                }
                GlassButton(title: "Ajustes", symbol: "gearshape", action: actions.openSettings)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    @ViewBuilder private var controls: some View {
        if call.phase == .offline {
            Button(action: actions.connect) {
                Label("Hablar con Eurus", systemImage: "phone")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .padding(.horizontal, 40)
            .padding(.bottom, 16)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else {
            let ready = call.phase != .connecting
            HStack(spacing: 32) {
                GlassEffectContainer(spacing: 24) {
                    HStack(spacing: 6) {
                        // El estado lo dice el símbolo (tachado = apagado), nunca un color.
                        GlassButton(title: call.muted ? "Activar micrófono" : "Silenciar micrófono",
                                    symbol: call.muted ? "mic.slash" : "mic", action: actions.toggleMic)
                            .disabled(!ready)
                            .opacity(ready ? 1 : 0.35)
                        GlassButton(title: call.sharing ? "Dejar de compartir pantalla" : "Compartir pantalla",
                                    symbol: call.sharing ? "rectangle.on.rectangle.slash" : "rectangle.on.rectangle",
                                    action: actions.toggleShare)
                            .disabled(!ready)
                            .opacity(ready ? 1 : 0.35)
                    }
                }
                // Colgar va aparte, en su propia gota roja.
                GlassButton(title: "Colgar", symbol: "phone.down", tint: .red, action: actions.hangUp)
            }
            .padding(.bottom, 16)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

/// Botón redondo de cristal nativo, el mismo arriba y abajo: mismo tamaño, icono blanco; solo
/// colgar lleva el vidrio teñido de rojo.
private struct GlassButton: View {
    let title: String
    let symbol: String
    var tint: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.title2)
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 64, height: 64)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(tint).interactive(), in: .circle)  // dentro de un GlassEffectContainer se une con sus vecinos
    }
}

/// El orbe de Eurus en la pantalla de voz.
private struct Orb: View {
    let call: CallState
    var onTap: () -> Void = {}

    var body: some View {
        HologramOrb(phase: call.phase, level: call.level, muted: call.muted, asleep: call.asleep, onTap: onTap)
            .accessibilityHidden(true)
    }
}

/// Estado y última intervención, centrados bajo el orbe, con las etiquetas «TÚ» / «EURUS», sin color.
private struct Caption: View {
    let call: CallState

    var body: some View {
        VStack(spacing: 18) {
            if let line = call.line {
                VStack(spacing: 6) {
                    Text(line.isUser ? "TÚ" : "EURUS")
                        .font(.caption2.weight(.medium))
                        .tracking(1.6)
                        .foregroundStyle(.white.opacity(0.5))
                    Text(line.text)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(line.isFinal ? 0.92 : 0.62))
                        .lineLimit(3)
                        .truncationMode(.head)
                }
                .id(line.isUser)
                .transition(.opacity)
            } else if call.phase == .listening {
                Text("Di «Eurus» para empezar")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: call.line?.isUser)
        .accessibilityElement(children: .combine)
    }
}

/// Estado de la llamada, arriba a la izquierda en la barra superior.
private struct Status: View {
    let call: CallState

    var body: some View {
        Label {
            Text(call.statusText)
        } icon: {
            if call.asleep && call.phase == .listening {
                Image(systemName: "moon.zzz")
            } else if call.muted {
                Image(systemName: "mic.slash")
            }
        }
        .labelStyle(StatusLabelStyle(showsIcon: call.muted || (call.asleep && call.phase == .listening)))
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.6))
        .lineLimit(1)
        .contentTransition(.opacity)
        .animation(.easeInOut(duration: 0.25), value: call.statusText)
    }
}

private struct StatusLabelStyle: LabelStyle {
    let showsIcon: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            if showsIcon { configuration.icon }
            configuration.title
        }
    }
}

#if DEBUG
extension CallState {
    /// Estados de muestra para capturas del simulador y previsualizaciones.
    static func demo(_ name: String) -> CallState {
        let agent = Line(text: "¡Perfecto! Pruébame como quieras: puedo buscar algo en la web, revisar tus proyectos o mirar tu pantalla si la compartes.",
                         isUser: false, isFinal: false)
        let user = Line(text: "Sí, estoy probando cómo funcionas", isUser: true, isFinal: true)
        return switch name {
        case "connecting": CallState(phase: .connecting)
        case "listening": CallState(phase: .listening, level: 0.08)
        case "thinking": CallState(phase: .thinking, line: user)
        case "speaking": CallState(phase: .speaking, level: 0.3, line: agent)
        case "asleep": CallState(phase: .listening, asleep: true)
        case "muted": CallState(phase: .listening, muted: true, sharing: true, line: agent)
        default: CallState(phase: .offline)
        }
    }
}

#Preview("Sin conexión") { VoiceScreen(call: .demo("offline"), actions: .init()) }
#Preview("Dormido") { VoiceScreen(call: .demo("asleep"), actions: .init()) }
#Preview("Hablando") { VoiceScreen(call: .demo("speaking"), actions: .init()) }
#Preview("Silenciado y compartiendo") { VoiceScreen(call: .demo("muted"), actions: .init()) }
#endif
