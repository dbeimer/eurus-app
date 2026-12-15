import Combine
import LiveKit
import SwiftTerm
import SwiftUI
import UIKit

// Terminales de Eurus en el iPhone (contrato: eurus-agent/docs/terminal.md). Las shells viven en
// el servidor del agente; aquí hay un visor: la salida llega como byte stream `terminal/<id>` (primero el
// scrollback, luego en vivo) y teclado y tamaño van por RPC. El panel flota sobre la pantalla de
// voz como un canvas 3D (como W-Canvas): se navega con arrastre y pellizco y se abre con un toque.

struct DesktopTerminal: Identifiable, Hashable {
    var id: String
    var title: String
    var cwd: String?
    var alive: Bool
}

struct TerminalError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Eurus (el participante agente de la sala) y sus terminales.
@MainActor final class TerminalRemote: ObservableObject {
    let room: Room
    @Published var terminals: [DesktopTerminal] = []
    @Published var status: String?
    private var desktop: Participant.Identity?
    /// Visores abiertos por id, para avisarles de `terminalClosed`.
    fileprivate var sessions: [String: TerminalSession] = [:]
    private var registered = false

    init(room: Room) {
        self.room = room
    }

    /// Las terminales viven en el agente (eurus-agent/eurus/terminals): se piden a Eurus.
    func refresh() async {
        await registerClosed()
        desktop = room.remoteParticipants.first(where: { $0.value.isAgent })?.key
        guard let agent = desktop else {
            terminals = []
            status = room.connectionState == .connected
                ? "Esperando a Eurus…"
                : "Conéctate con Eurus para ver sus terminales."
            return
        }
        do {
            terminals = try await list(agent)
            status = nil
        } catch {
            terminals = []
            status = "Eurus no respondió: \(error.localizedDescription)"
        }
    }

    private func list(_ identity: Participant.Identity) async throws -> [DesktopTerminal] {
        let doc = try await call(identity, "terminalList", [:])
        return (doc["terminals"] as? [[String: Any]] ?? []).compactMap { t in
            guard let id = t["id"] as? String else { return nil }
            return DesktopTerminal(id: id, title: t["title"] as? String ?? id,
                                   cwd: t["cwd"] as? String, alive: t["alive"] as? Bool ?? false)
        }
    }

    func call(_ method: String, _ payload: [String: Any], timeout: TimeInterval = 10) async throws -> [String: Any] {
        guard let desktop else { throw TerminalError(message: "Eurus no está en la sala") }
        return try await call(desktop, method, payload, timeout: timeout)
    }

    private func call(_ identity: Participant.Identity, _ method: String, _ payload: [String: Any],
                      timeout: TimeInterval = 5) async throws -> [String: Any] {
        let raw = try await room.localParticipant.performRpc(
            destinationIdentity: identity, method: method,
            payload: ClientCapabilities.json(payload), responseTimeout: timeout)
        let doc = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        if let error = doc["error"] as? String { throw TerminalError(message: error) }
        return doc
    }

    /// `terminalClosed {id}`: la shell terminó en el escritorio.
    private func registerClosed() async {
        guard !registered else { return }
        registered = true
        try? await room.registerRpcMethod("terminalClosed") { [weak self] data in
            let doc = try? JSONSerialization.jsonObject(with: Data(data.payload.utf8)) as? [String: Any]
            if let id = doc?["id"] as? String {
                await MainActor.run { self?.sessions[id]?.closedRemotely() }
            }
            return "{}"
        }
    }
}

/// Un visor: la vista de SwiftTerm conectada a una terminal del escritorio.
@MainActor final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate, UIGestureRecognizerDelegate {
    let terminal: DesktopTerminal
    let view: TerminalView
    @Published var closed = false
    @Published var error: String?
    /// Cuándo llegó la última salida: el filamento de su punto pulsa mientras escribe.
    /// Sin @Published: el canvas lo lee en cada fotograma y no hace falta repintar por chunk.
    var lastOutput: TimeInterval = 0
    private weak var remote: TerminalRemote?
    /// Teclas y tamaños en orden: cada RPC espera a la anterior.
    private var queue: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var fontSize: CGFloat = 11
    /// Un toque en la terminal: su ventana pasa al frente (la vista de UIKit se queda el toque).
    var onActivate: () -> Void = {}

    init(terminal: DesktopTerminal, remote: TerminalRemote) {
        self.terminal = terminal
        self.remote = remote
        view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 11, weight: .regular))
        super.init()
        view.terminalDelegate = self
        view.backgroundColor = .clear
        view.nativeBackgroundColor = .clear
        view.nativeForegroundColor = UIColor(white: 1, alpha: 0.88)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    @objc private func tapped() { onActivate() }

    nonisolated func gestureRecognizer(_ g: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    var topic: String { "terminal/\(terminal.id)" }

    /// Abre (o reabre tras volver del segundo plano): limpia la vista, escucha el stream y pide
    /// el scrollback + la salida en vivo; luego publica el tamaño de esta vista (manda la última).
    func attach() async {
        guard let remote else { return }
        remote.sessions[terminal.id] = self
        view.getTerminal().resetToInitialState()
        await remote.room.unregisterByteStreamHandler(for: topic)
        do {
            try await remote.room.registerByteStreamHandler(for: topic) { [weak self] reader, _ in
                for try await chunk in reader {
                    await MainActor.run {
                        self?.view.feed(byteArray: ArraySlice([UInt8](chunk)))
                        self?.lastOutput = Date.timeIntervalSinceReferenceDate
                    }
                }
            }
            _ = try await remote.call("terminalOpen", ["id": terminal.id])
            error = nil
            let t = view.getTerminal()
            sendResize(cols: t.cols, rows: t.rows)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func detach() async {
        queue?.cancel()
        guard let remote else { return }
        remote.sessions[terminal.id] = nil
        await remote.room.unregisterByteStreamHandler(for: topic)
        _ = try? await remote.call("terminalDetach", ["id": terminal.id])
    }

    func closedRemotely() {
        closed = true
        Task { await detach() }
    }

    private func enqueue(_ method: String, _ payload: [String: Any]) {
        let previous = queue
        queue = Task { [weak remote] in
            await previous?.value
            _ = try? await remote?.call(method, payload)
        }
    }

    private func sendResize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))  // un arrastre manda un solo tamaño
            guard !Task.isCancelled, let self else { return }
            self.enqueue("terminalResize", ["id": self.terminal.id, "cols": cols, "rows": rows])
        }
    }

    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        guard g.state == .changed else { return }
        let size = min(max(fontSize * g.scale, 7), 22)
        g.scale = 1
        guard abs(size - fontSize) >= 0.5 else { return }
        fontSize = size
        view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: TerminalViewDelegate

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let b64 = Data(data).base64EncodedString()
        MainActor.assumeIsolated { enqueue("terminalInput", ["id": terminal.id, "data": b64]) }
    }

    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated { sendResize(cols: newCols, rows: newRows) }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) {
            MainActor.assumeIsolated { UIApplication.shared.open(url) }
        }
    }

    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        if let text = String(data: content, encoding: .utf8) {
            MainActor.assumeIsolated { UIPasteboard.general.string = text }
        }
    }
}

private struct TerminalHost: UIViewRepresentable {
    let view: TerminalView
    func makeUIView(context: Context) -> TerminalView { view }
    func updateUIView(_ uiView: TerminalView, context: Context) {}
}

// MARK: - Canvas

/// Geometría del canvas, la de W-Canvas: cada ventana gira en su propia órbita inclinada
/// alrededor del orbe; el sistema gira entero alrededor del orbe y la cámara lo proyecta con perspectiva
/// m34 = -1/d. Coordenadas del mundo relativas al centro de la pantalla.
enum CanvasLayout {
    struct Orbit { let radius, tilt, turn, speed, phase: CGFloat }

    static let d: CGFloat = 1000                    // distancia de la perspectiva
    static let plane: CGFloat = -700                // centro de las órbitas con la cámara en reposo
    static let stretch = CGPoint(x: 0.7, y: 1.2)    // órbitas a lo alto de la pantalla
    static let zoomRange: ClosedRange<CGFloat> = -1500...450

    /// Órbitas distintas por ventana (radio, inclinación, giro, sentido) para llenar el espacio.
    static func orbit(_ i: Int) -> Orbit {
        let golden = CGFloat.pi * (3 - 5.0.squareRoot()), ring = CGFloat(i % 3)
        return Orbit(radius: 230 + 80 * ring,
                     tilt: [-1.0, 0.55, 1.15, -0.35, 0.85][i % 5],
                     turn: CGFloat(i) * golden,
                     speed: (0.14 - 0.03 * ring) * (i % 2 == 0 ? 1 : -1),
                     phase: CGFloat(i) * 2.4)
    }

    /// Dónde está la órbita en el instante t: círculo → giro en Z → inclinación en X → estirado.
    static func position(_ o: Orbit, t: CGFloat) -> (p: CGPoint, z: CGFloat) {
        let a = o.phase + o.speed * t
        let x0 = o.radius * cos(a), y0 = o.radius * sin(a)
        let x1 = x0 * cos(o.turn) - y0 * sin(o.turn), y1 = x0 * sin(o.turn) + y0 * cos(o.turn)
        return (CGPoint(x: x1 * stretch.x, y: y1 * cos(o.tilt) * stretch.y), y1 * sin(o.tilt))
    }

    /// Escala de lo que está a profundidad `z`; nil si queda detrás de la cámara.
    static func factor(z: CGFloat, zoom: CGFloat) -> CGFloat? {
        let depth = plane + z + zoom
        guard depth < d - 40 else { return nil }
        return d / (d - depth)
    }

    /// Centro en pantalla y escala del punto `p` del mundo.
    static func project(_ p: CGPoint, z: CGFloat, zoom: CGFloat,
                        center: CGPoint) -> (center: CGPoint, scale: CGFloat)? {
        guard let f = factor(z: z, zoom: zoom) else { return nil }
        return (CGPoint(x: center.x + p.x * f, y: center.y + p.y * f), f)
    }

    /// El sistema girado alrededor del orbe: `yaw` en el eje vertical, luego `pitch` en el horizontal.
    static func rotate(_ p: CGPoint, z: CGFloat, yaw: CGFloat, pitch: CGFloat) -> (p: CGPoint, z: CGFloat) {
        let x1 = p.x * cos(yaw) + z * sin(yaw), z1 = -p.x * sin(yaw) + z * cos(yaw)
        let y2 = p.y * cos(pitch) - z1 * sin(pitch), z2 = p.y * sin(pitch) + z1 * cos(pitch)
        return (CGPoint(x: x1, y: y2), z2)
    }

    /// La inclinación no da la vuelta: el sistema siempre se ve de frente o de lado.
    static func clampPitch(_ pitch: CGFloat) -> CGFloat { min(max(pitch, -1.2), 1.2) }

    /// El pellizco escala lo que se ve en el centro de las órbitas: el zoom que multiplica su
    /// escala por `m`.
    static func zoom(_ zoom: CGFloat, pinch m: CGFloat) -> CGFloat {
        guard let f = factor(z: 0, zoom: zoom), m > 0 else { return zoom }
        let next = d - d / (f * m) - plane
        return min(max(next, zoomRange.lowerBound), zoomRange.upperBound)
    }

    static func selfTest() {
        let flat = Orbit(radius: 100, tilt: 0, turn: 0, speed: 1, phase: 0)
        let p0 = position(flat, t: 0), pq = position(flat, t: .pi / 2)
        precondition(abs(p0.p.x - 100 * stretch.x) < 0.001 && abs(p0.z) < 0.001, "órbita plana en t=0")
        precondition(abs(pq.p.y - 100 * stretch.y) < 0.001 && abs(pq.p.x) < 0.001, "órbita plana en t=π/2")
        let tilted = position(Orbit(radius: 100, tilt: .pi / 2, turn: 0, speed: 1, phase: 0), t: .pi / 2)
        precondition(abs(tilted.z - 100) < 0.001 && abs(tilted.p.y) < 0.001, "inclinada va en profundidad")
        precondition(Set((0..<6).map { orbit($0).turn }).count == 6, "órbitas distintas")
        precondition(factor(z: 0, zoom: d - plane) == nil, "detrás de la cámara")
        let c = CGPoint(x: 200, y: 400)
        precondition(project(.zero, z: 0, zoom: 0, center: c)!.center == c, "el orbe, en el centro")
        let turned = rotate(CGPoint(x: 100, y: 0), z: 0, yaw: .pi / 2, pitch: 0)
        precondition(abs(turned.p.x) < 0.001 && abs(turned.z + 100) < 0.001, "girar 90° la manda al fondo")
        precondition(rotate(.zero, z: 0, yaw: 1, pitch: 1).p == .zero, "el orbe no se mueve al girar")
        let f0 = factor(z: 0, zoom: 0)!, f2 = factor(z: 0, zoom: zoom(0, pinch: 1.3))!
        precondition(abs(f2 / f0 - 1.3) < 0.001, "pellizcar ×1,3 agranda ×1,3")
        precondition(zoom(0, pinch: 10) == zoomRange.upperBound, "el pellizco se queda en el límite")
    }
}

/// Lo que muestra una ventana: una terminal o una sesión de código (AcpPanel.swift).
enum DeskContent {
    case terminal(TerminalSession)
    case acp(AcpSession)
}

/// Una ventana del canvas: una terminal o una sesión, en su órbita.
@MainActor final class FloatingTerminal: ObservableObject, Identifiable {
    let content: DeskContent
    let spot: Int
    var id: String {
        switch content {
        case let .terminal(s): s.terminal.id
        case let .acp(s): "acp:\(s.id)"
        }
    }

    var icon: String {
        if case .acp = content { return "chevron.left.forwardslash.chevron.right" }
        return "apple.terminal"
    }

    /// Trabajando ahora: el agente tiene un turno en curso o la terminal escribió hace poco.
    func active(at now: TimeInterval) -> Bool {
        switch content {
        case let .terminal(s): now - s.lastOutput < 1.5
        case let .acp(s): s.busy
        }
    }

    var color: SwiftUI.Color {
        if case .acp = content { return Color(red: 0.38, green: 0.65, blue: 0.98) }
        return Color(red: 0.20, green: 0.83, blue: 0.60)
    }

    init(content: DeskContent, spot: Int) {
        self.content = content
        self.spot = spot
    }

    var closed: Bool {
        switch content {
        case let .terminal(s): s.closed
        case let .acp(s): s.closed
        }
    }

    func attach() async {
        switch content {
        case let .terminal(s): await s.attach()
        case let .acp(s): await s.attach()
        }
    }

    func detach() async {
        switch content {
        case let .terminal(s): await s.detach()
        case let .acp(s): await s.detach()
        }
    }

    /// La terminal toma el teclado al abrirse; una sesión, al tocar su campo de texto.
    func focus(_ on: Bool) {
        guard case let .terminal(s) = content else { return }
        _ = on ? s.view.becomeFirstResponder() : s.view.resignFirstResponder()
    }
}

/// El título de una ventana; el de una sesión cambia cuando el agente la titula.
private struct WindowTitle: View {
    let window: FloatingTerminal
    var body: some View {
        switch window.content {
        case let .terminal(s): Text(s.terminal.title)
        case let .acp(s): AcpTitle(session: s)
        }
    }
}

private struct AcpTitle: View {
    @ObservedObject var session: AcpSession
    var body: some View { Text(session.title) }
}

/// Las ventanas del canvas, la cámara y cuál está al frente (con el teclado).
@MainActor final class TerminalDesk: ObservableObject {
    let remote: TerminalRemote
    let acp: AcpRemote
    @Published var windows: [FloatingTerminal] = []
    /// La ventana al frente; las demás giran alrededor del orbe.
    @Published var focused: String?
    @Published var showList = false
    /// Giro del sistema alrededor del orbe (rad) y profundidad de la cámara.
    @Published var yaw: CGFloat = 0
    @Published var pitch: CGFloat = 0
    @Published var zoom: CGFloat = 0
    /// Inercia al soltar un giro: velocidad (rad/s) y cuándo empezó; se frena sola.
    var spin: (yaw: CGFloat, pitch: CGFloat, start: TimeInterval)?
    static let glide: CGFloat = 0.6
    /// Viajes entre la órbita y el frente en curso: ventana → cuándo empezó.
    var moves: [String: TimeInterval] = [:]
    /// La cámara volviendo a la vista general: desde dónde y cuándo.
    var cameraMove: (yaw: CGFloat, pitch: CGFloat, zoom: CGFloat, start: TimeInterval)?
    /// Origen del tiempo de las órbitas.
    let start = Date.timeIntervalSinceReferenceDate
    private var nextSpot = 0

    init(room: Room) {
        remote = TerminalRemote(room: room)
        acp = AcpRemote(room: room)
        #if DEBUG
        // Solo a petición (argumento de lanzamiento), para que una comprobación no tumbe la app.
        if ProcessInfo.processInfo.arguments.contains("--selftest") {
            CanvasLayout.selfTest()
            Markdown.selfTest()
            ToolMedia.selfTest()
        }
        #endif
    }

    /// Abre la terminal en su ventana, o trae al frente la que ya la muestra.
    func open(_ t: DesktopTerminal) async {
        showList = false
        if let w = windows.first(where: { $0.id == t.id }) { return focus(w) }
        let session = TerminalSession(terminal: t, remote: remote)
        add(.terminal(session))
        await session.attach()
    }

    /// Abre una sesión de código en su ventana, o trae al frente la que ya la muestra.
    func openAcp(_ id: String) async {
        showList = false
        if let w = windows.first(where: { $0.id == "acp:\(id)" }) { return focus(w) }
        let title = acp.sessions.first(where: { $0.id == id })?.title ?? "Sesión"
        let session = AcpSession(id: id, title: title, remote: acp)
        add(.acp(session))
        await session.attach()
    }

    /// Una ventana nueva sale de su órbita al frente.
    private func add(_ content: DeskContent) {
        let w = FloatingTerminal(content: content, spot: nextSpot)
        nextSpot += 1
        windows.append(w)
        focus(w)
    }

    func open(id: String) async {
        let t = remote.terminals.first(where: { $0.id == id })
            ?? DesktopTerminal(id: id, title: id == "eurus" ? "Eurus" : id.components(separatedBy: ":").last ?? id,
                               cwd: nil, alive: true)
        await open(t)
    }

    /// Al frente desde su órbita; la que estaba al frente vuelve a girar.
    func focus(_ w: FloatingTerminal) {
        guard focused != w.id else { return }
        let now = Date.timeIntervalSinceReferenceDate
        release(at: now)
        moves[w.id] = now
        focused = w.id
        w.focus(true)
    }

    /// Vista general: la del frente vuelve a su órbita y la cámara a su distancia; `reset`
    /// endereza además el giro.
    func overview(reset: Bool = false) {
        let now = Date.timeIntervalSinceReferenceDate
        release(at: now)
        settle(at: now)
        focused = nil
        cameraMove = (yaw, pitch, zoom, now)
        zoom = 0
        if reset { yaw = 0; pitch = 0 }
    }

    /// Lo que la inercia ya giró desde que se soltó.
    func coast(at now: TimeInterval) -> (yaw: CGFloat, pitch: CGFloat) {
        guard let s = spin else { return (0, 0) }
        let k = Self.glide * (1 - exp(-CGFloat(now - s.start) / Self.glide))
        return (s.yaw * k, s.pitch * k)
    }

    /// Fija lo girado por la inercia y la para (un gesto nuevo la agarra).
    func settle(at now: TimeInterval) {
        let c = coast(at: now)
        yaw += c.yaw
        pitch = CanvasLayout.clampPitch(pitch + c.pitch)
        spin = nil
    }

    private func release(at now: TimeInterval) {
        guard let w = windows.first(where: { $0.id == focused }) else { return }
        w.focus(false)
        moves[w.id] = now
    }

    func close(_ w: FloatingTerminal) {
        w.focus(false)
        windows.removeAll { $0 === w }
        moves[w.id] = nil
        if focused == w.id { focused = nil }
        Task { await w.detach() }
    }

    /// Volver del segundo plano: iOS cortó la conexión; cada ventana se reabre.
    func reattachAll() async {
        for w in windows where !w.closed { await w.attach() }
    }
}

/// El canvas es la pantalla de voz: las ventanas giran alrededor de su orbe como puntos con su
/// título, y solo la que tocas se pinta entera, al frente. Arrastrar en cualquier parte gira el
/// sistema alrededor del orbe (con la ventana al frente, el arrastre es suyo), pellizcar cambia
/// la profundidad; doble toque fuera de los botones: vista general y giro enderezado.
struct OrbitCanvas<Content: View>: View {
    @ObservedObject var desk: TerminalDesk
    /// Centro del orbe en el espacio `orbit`; lo informa la pantalla de voz.
    let orb: CGPoint
    @ViewBuilder var content: Content
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyboard: CGFloat = 0
    @GestureState private var drag: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    private static var turn: CGFloat { 0.006 }  // rad por punto arrastrado

    /// Dónde se pinta una ventana y cómo.
    private struct Placement {
        var center: CGPoint
        var scale: CGFloat
        var opacity: CGFloat
        var z: Double
    }

    var body: some View {
        ZStack {
            content
            GeometryReader { geo in
                let full = geo.frame(in: .local)
                let bounds = visibleArea(full)
                ZStack(alignment: .topLeading) {
                    TimelineView(.animation) { context in
                        scene(now: context.date.timeIntervalSinceReferenceDate, bounds: bounds)
                    }
                    if desk.showList {
                        Color.black.opacity(0.4).ignoresSafeArea().onTapGesture { desk.showList = false }
                        TerminalPicker(desk: desk) { desk.showList = false }
                            .frame(width: min(geo.size.width - 40, 360), height: min(geo.size.height * 0.5, 380))
                            .position(x: geo.size.width / 2, y: bounds.minY + min(geo.size.height * 0.5, 380) / 2 + 60)
                    }
                }
            }
        }
        .coordinateSpace(.named("orbit"))
        .simultaneousGesture(navigation, including: desk.focused == nil ? .all : .subviews)
        .simultaneousGesture(TapGesture(count: 2).onEnded { desk.overview(reset: true) },
                             including: desk.focused == nil ? .all : .subviews)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            withAnimation(.smooth(duration: 0.25)) { keyboard = max(0, UIScreen.main.bounds.height - end.minY) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await desk.reattachAll() } }
        }
    }

    /// Un fotograma: cada ventana como punto en su órbita, y la del frente (o la que viaja) entera.
    private func scene(now: TimeInterval, bounds: CGRect) -> some View {
        let camera = camera(now)
        let links = desk.windows.compactMap { w in
            orbit(w, now: now, camera: camera).map { (w, $0) }
        }
        return ZStack(alignment: .topLeading) {
            Filaments(orb: orb, links: links.filter { $0.0.id != desk.focused }.map {
                (end: $0.1.center, color: $0.0.color, opacity: $0.1.opacity, active: $0.0.active(at: now))
            }, now: now)
            .allowsHitTesting(false)
            .zIndex(-100_000)
            if desk.focused != nil {  // la del frente se lee sobre la pantalla de voz
                Color.black.opacity(0.55).ignoresSafeArea().allowsHitTesting(false)
            }
            ForEach(desk.windows) { w in
                let open = desk.focused == w.id
                let e = progress(desk.moves[w.id], now: now)
                let dot = orbit(w, now: now, camera: camera)
                if let dot, !open {
                    OrbitDot(window: w)
                        .scaleEffect(dot.scale)
                        .position(dot.center)
                        .opacity(dot.opacity)
                        .zIndex(dot.z)
                        .onTapGesture { desk.focus(w) }
                }
                if open || e < 1 {
                    // Al frente ocupa toda la pantalla (menos el teclado): es pequeña, se aprovecha entera.
                    let front = Placement(center: CGPoint(x: bounds.midX, y: bounds.midY), scale: 1,
                                          opacity: 1, z: 10_000)
                    let from = dot.map { Placement(center: $0.center, scale: 0.04, opacity: 0, z: 10_000) } ?? front
                    let place = open ? mix(from, front, e) : mix(front, from, e)
                    CanvasWindow(window: w, desk: desk, open: open)
                        .frame(width: bounds.width, height: bounds.height)
                        .scaleEffect(place.scale)
                        .position(place.center)
                        .opacity(place.opacity)
                        .allowsHitTesting(open)
                        .zIndex(place.z)
                }
            }
        }
    }

    /// El punto de la ventana en su órbita: centro, escala por la profundidad y opacidad.
    private func orbit(_ w: FloatingTerminal, now: TimeInterval,
                       camera: (yaw: CGFloat, pitch: CGFloat, zoom: CGFloat)) -> Placement? {
        let a = CanvasLayout.position(CanvasLayout.orbit(w.spot), t: CGFloat(now - desk.start))
        let o = CanvasLayout.rotate(a.p, z: a.z, yaw: camera.yaw, pitch: camera.pitch)
        guard let p = CanvasLayout.project(o.p, z: o.z, zoom: camera.zoom, center: orb) else { return nil }
        let f0 = CanvasLayout.factor(z: 0, zoom: 0) ?? 1
        return Placement(center: p.center, scale: p.scale / f0, opacity: fade(p.scale), z: Double(o.z))
    }

    private func mix(_ a: Placement, _ b: Placement, _ e: CGFloat) -> Placement {
        Placement(center: CGPoint(x: a.center.x + (b.center.x - a.center.x) * e,
                                  y: a.center.y + (b.center.y - a.center.y) * e),
                  scale: a.scale + (b.scale - a.scale) * e,
                  opacity: a.opacity + (b.opacity - a.opacity) * e,
                  z: b.z)
    }

    /// 0→1 con suavizado en 0,5 s.
    private func progress(_ start: TimeInterval?, now: TimeInterval) -> CGFloat {
        guard let start else { return 1 }
        let x = CGFloat(min(max((now - start) / 0.5, 0), 1))
        return x * x * (3 - 2 * x)
    }

    /// La cámara con su vuelta a la vista general, la inercia y el gesto en curso (sin tocar el
    /// modelo hasta soltar).
    private func camera(_ now: TimeInterval) -> (yaw: CGFloat, pitch: CGFloat, zoom: CGFloat) {
        var yaw = desk.yaw, pitch = desk.pitch, zoom = desk.zoom
        if let m = desk.cameraMove {
            let e = progress(m.start, now: now)
            yaw = m.yaw + (yaw - m.yaw) * e
            pitch = m.pitch + (pitch - m.pitch) * e
            zoom = m.zoom + (zoom - m.zoom) * e
        }
        let coast = desk.coast(at: now)
        return (yaw + coast.yaw + drag.width * Self.turn,
                CanvasLayout.clampPitch(pitch + coast.pitch - drag.height * Self.turn),
                CanvasLayout.zoom(zoom, pinch: pinch))
    }

    /// Lejos se desvanece; los que pasan junto a la cámara también.
    private func fade(_ f: CGFloat) -> CGFloat {
        f > 1.1 ? max(0, 1 - (f - 1.1) * 2) : min(1, 0.25 + f * 1.2)
    }

    /// Arrastrar gira las ventanas alrededor del orbe (con inercia al soltar); pellizcar acerca o
    /// aleja. El orbe no se mueve.
    private var navigation: some Gesture {
        SimultaneousGesture(
            DragGesture(minimumDistance: 6)
                .updating($drag) { g, state, _ in state = g.translation }
                .onChanged { _ in
                    if desk.spin != nil { desk.settle(at: Date.timeIntervalSinceReferenceDate) }
                }
                .onEnded { g in
                    let now = Date.timeIntervalSinceReferenceDate
                    desk.settle(at: now)
                    desk.cameraMove = nil
                    desk.yaw += g.translation.width * Self.turn
                    desk.pitch = CanvasLayout.clampPitch(desk.pitch - g.translation.height * Self.turn)
                    desk.spin = (g.velocity.width * Self.turn, -g.velocity.height * Self.turn, now)
                },
            MagnifyGesture()
                .updating($pinch) { g, state, _ in state = g.magnification }
                .onEnded { g in
                    desk.cameraMove = nil
                    desk.zoom = CanvasLayout.zoom(desk.zoom, pinch: g.magnification)
                })
    }

    /// El área donde cabe la del frente: la pantalla menos el teclado.
    private func visibleArea(_ area: CGRect) -> CGRect {
        var r = area
        r.size.height -= max(0, keyboard - (UIScreen.main.bounds.height - area.maxY))
        return r
    }
}

/// Los hilos del orbe a cada ventana en órbita: tenues en reposo; mientras la ventana trabaja,
/// más brillantes y con pulsos que viajan de la ventana al orbe.
private struct Filaments: View {
    let orb: CGPoint
    let links: [(end: CGPoint, color: SwiftUI.Color, opacity: CGFloat, active: Bool)]
    let now: TimeInterval

    var body: some View {
        Canvas { ctx, _ in
            ctx.blendMode = .plusLighter
            for l in links where l.opacity > 0.01 {
                let dx = l.end.x - orb.x, dy = l.end.y - orb.y
                let length = max(hypot(dx, dy), 1)
                // Nace en el borde del brillo del orbe, no en su centro.
                let gap = min(36, length * 0.4)
                let start = CGPoint(x: orb.x + dx / length * gap, y: orb.y + dy / length * gap)
                var line = Path()
                line.move(to: start)
                line.addLine(to: l.end)
                ctx.stroke(line, with: .color(l.color.opacity(l.opacity * (l.active ? 0.45 : 0.16))),
                           lineWidth: l.active ? 1.2 : 0.7)
                guard l.active else { continue }
                for k in 0..<2 {  // dos pulsos desfasados, de la ventana al orbe
                    let t = (now * 0.9 + Double(k) * 0.5).truncatingRemainder(dividingBy: 1)
                    let p = CGPoint(x: l.end.x + (start.x - l.end.x) * t, y: l.end.y + (start.y - l.end.y) * t)
                    let r: CGFloat = 2.5
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(l.color.opacity(l.opacity * sin(.pi * t))))
                }
            }
        }
    }
}

/// Una ventana en órbita: un punto brillante (verde una terminal, azul una sesión de código)
/// con su título al lado. Su contenido no se pinta hasta que sale al frente.
private struct OrbitDot: View {
    @ObservedObject var window: FloatingTerminal

    var body: some View {
        let color = window.color
        // El punto queda en el sitio de la órbita; la etiqueta cuelga a su derecha.
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .shadow(color: color, radius: 6)
            .background(Circle().fill(color.opacity(0.25)).frame(width: 26, height: 26).blur(radius: 4))
            .frame(width: 30, height: 30)
            .contentShape(.rect)
            .overlay(alignment: .leading) {
                WindowTitle(window: window)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .frame(maxWidth: 130, alignment: .leading)
                    .fixedSize()
                    .padding(.vertical, 6)
                    .contentShape(.rect)
                    .offset(x: 28)
            }
    }
}

/// Una ventana del canvas a pantalla completa con controles flotantes. Solo se pinta al frente o
/// viajando desde/hacia su punto.
private struct CanvasWindow: View {
    @ObservedObject var window: FloatingTerminal
    @ObservedObject var desk: TerminalDesk
    let open: Bool

    var body: some View {
        Group {
            switch window.content {
            case let .terminal(s): SessionBody(session: s).padding(.top, 56)  // la terminal no pasa por debajo
            case let .acp(s): AcpSessionBody(session: s) {}.safeAreaPadding(.top, 56)  // el chat sí
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(open)
        .overlay(alignment: .top) { if open { controls } }
        .background(Color.black.ignoresSafeArea())  // pantalla completa, como una app normal
    }

    /// Controles flotantes de cristal: ‹ y el título vuelven a las órbitas; + abre otra; ⋯ detiene
    /// al agente o cierra la ventana.
    private var controls: some View {
        HStack(spacing: 12) {
            Button { desk.overview() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.backward").font(.body.weight(.semibold))
                    WindowTitle(window: window).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
            }
            .glassEffect(.regular.interactive(), in: .capsule)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Button { desk.showList = true } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Abrir otra")
                Menu {
                    if case let .acp(s) = window.content {
                        Button("Detener al agente", systemImage: "stop.circle", action: s.cancel)
                    }
                    Button("Cerrar ventana", systemImage: "xmark", role: .destructive) { desk.close(window) }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Más")
            }
            .font(.body.weight(.semibold))
            .padding(.horizontal, 2)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }
}

/// Lista de terminales y sesiones de código de Eurus para abrir una en su ventana.
private struct TerminalPicker: View {
    @ObservedObject var desk: TerminalDesk
    @ObservedObject var remote: TerminalRemote
    @ObservedObject var acp: AcpRemote
    let close: () -> Void
    @State private var creating = false

    init(desk: TerminalDesk, close: @escaping () -> Void) {
        self.desk = desk
        remote = desk.remote
        acp = desk.acp
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Eurus", systemImage: "apple.terminal").font(.footnote.weight(.semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark") }
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 14)
            .frame(height: 40)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("Terminales")
                    if let status = remote.status {
                        Text(status).font(.footnote).foregroundStyle(.secondary).padding(14)
                    }
                    ForEach(remote.terminals) { t in
                        Button { Task { await desk.open(t) } } label: {
                            HStack(spacing: 10) {
                                Circle().fill(t.alive ? Color.green : Color.white.opacity(0.25)).frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).font(.subheadline.weight(.medium)).foregroundStyle(.white)
                                    if let cwd = t.cwd {
                                        Text(cwd.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression))
                                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                if desk.windows.contains(where: { $0.id == t.id }) {
                                    Image(systemName: "macwindow").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                    sessions
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .refreshable {
                await remote.refresh()
                await acp.refresh()
            }
        }
        .background(Color.black.opacity(0.6))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .clipShape(.rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 8)
        .task {
            await remote.refresh()
            await acp.refresh()
        }
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
    }

    @ViewBuilder private var sessions: some View {
        HStack {
            section("Sesiones de código")
            Spacer()
            Button {
                creating = true
                Task {
                    defer { creating = false }
                    if let id = try? await acp.create() { await desk.openAcp(id) }
                }
            } label: {
                if creating { ProgressView().controlSize(.mini) } else { Image(systemName: "plus") }
            }
            .font(.caption).foregroundStyle(.white.opacity(0.8)).padding(.trailing, 14).padding(.top, 8)
        }
        if let status = acp.status {
            Text(status).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 14)
        }
        ForEach(acp.sessions) { s in
            Button { Task { await desk.openAcp(s.id) } } label: {
                HStack(spacing: 10) {
                    Circle().fill(badge(s)).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(1)
                        Text(stateText(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if desk.windows.contains(where: { $0.id == "acp:\(s.id)" }) {
                        Image(systemName: "macwindow").font(.caption).foregroundStyle(.secondary)
                    }
                    if s.busy {
                        // Detiene el turno en el host, lo haya empezado quien sea.
                        Button { Task { await acp.cancel(s.id) } } label: {
                            Image(systemName: "stop.fill").font(.caption).frame(width: 28, height: 28)
                        }
                        .foregroundStyle(.white)
                        .accessibilityLabel("Detener")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func badge(_ s: AcpSessionInfo) -> SwiftUI.Color {
        switch s.state {
        case "needs_permission": .orange
        case "working", "starting": .blue
        case "error": .red
        default: .green
        }
    }

    private func stateText(_ s: AcpSessionInfo) -> String {
        let state = switch s.state {
        case "needs_permission": "Espera permiso"
        case "working": "Trabajando"
        case "starting": "Arrancando"
        case "error": "Error"
        default: "Detenida"
        }
        let cwd = s.cwd?.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression)
        return [state, cwd].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct SessionBody: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        ZStack {
            TerminalHost(view: session.view)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            if session.closed || session.error != nil {
                VStack(spacing: 10) {
                    Text(session.closed ? "La shell terminó." : session.error ?? "")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Reabrir") {
                        session.closed = false
                        Task { await session.attach() }
                    }
                    .buttonStyle(.glass)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.6))
            }
        }
    }
}
