import SwiftUI
import simd

/// Lo que el agente tiene. El holograma dibuja exactamente esto: un panel por servidor MCP con una
/// barra por tool, una barra suelta por tool propia, un sector del borde por skill y una placa por
/// recuerdo. `sample` vale mientras Eurus no publique su configuración real.
struct HologramConfig: Equatable {
    struct MCP: Equatable {
        var tools: Int
        var active: Int
    }

    var mcps: [MCP]
    var tools: Int
    var skills: Int
    var activeSkills: Set<Int> = []
    /// Memoria de largo plazo asentada, 0–1.
    var memory: CGFloat = 1

    static let sample = HologramConfig(
        mcps: [.init(tools: 5, active: 5), .init(tools: 3, active: 3), .init(tools: 8, active: 8), .init(tools: 4, active: 4)],
        tools: 5, skills: 3)
}

/// Geometría exportada de Blender (`holo_export_ios.py` dentro de Holograma.blend → `orb.json`).
/// Todo va en 3D, en el espacio del mundo, con el núcleo en el origen: la app lo gira y lo proyecta.
nonisolated private struct HoloData: Decodable {
    struct Cam: Decodable { let pos, r, u, n: [Float]; let f: Float }
    /// Trazos de la red fija: brillo, radio del tubo en Blender, cantidad de flujo del material,
    /// polilíneas (x, y, z, x, y, z…) y el ruido de escala 3 de cada una.
    struct Stroke: Decodable { let a, w, f: Float; let l: [[Float]]; let n: [Float] }
    /// Nodos y destellos: brillo, radio, flujo y centelleo del material, centros y ruidos (escala 3 y 45).
    struct Dots: Decodable { let a, r, f, t: Float; let p, n, m: [Float] }
    /// Anillo (escucha) o cinta (voz) en reposo, en 3D: la app lo gira sobre `axis`, que pasa por el núcleo.
    struct Spinner: Decodable {
        let kind: String
        let axis: [Float]
        let speed: Float
        let lines: [[Float]]
        let alpha: [Float]
        let quads: [Float]
    }
    /// Sitio candidato para una capacidad: centro, ejes locales, capa y la cadena de nodos de la red
    /// que lo une al núcleo.
    struct Site: Decodable { let e, n, p: [Float]; let s: Int; let ch: [Int] }
    struct Skill: Decodable { let o: [Float]; let lines: [[Float]]; let path: [Float] }

    let cam: Cam
    let extent: Float
    let net: [Stroke]
    let dots: [Dots]
    let spinners: [Spinner]
    let padFills, padFrames: [[Float]]
    let sites: [Site]
    let nodes, roots: [String: [Float]]
    let skills: [Skill]
    /// Radio del núcleo.
    let rc: Float

    static let shared: HoloData? = {
        guard let url = Bundle.main.url(forResource: "orb", withExtension: "json"),
              let raw = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HoloData.self, from: raw)
    }()
}

/// Orbe de Eurus: el holograma de Holograma.blend, con sus animaciones (holo_modes.py y los drivers
/// de la escena). La red fija se proyecta a una imagen que sombrea `HoloFlow.metal` como el nodo
/// HOLO_Flow; lo que se mueve o depende de la configuración se dibuja encima. Cada estado tiene su
/// protagonista: pensando el núcleo, hablando las cintas y la cáscara, escuchando los anillos.
struct HologramOrb: View {
    var phase: CallState.Phase
    var level: CGFloat
    var muted = false
    var asleep = false
    var config = HologramConfig.sample
    /// Un toque (no doble) sobre el holograma.
    var onTap: () -> Void = {}
    @State private var life = Life()
    /// Tacto: arrastrar gira el holograma en cualquier dirección, pellizcar acerca o aleja, doble
    /// toque lo endereza.
    @State private var turn = CGSize.zero
    @State private var zoom: CGFloat = 1
    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    private static let turnPerPoint: CGFloat = 0.008

    /// Estado que se acumula entre fotogramas: así cambiar de modo sigue desde donde estaba.
    private final class Life {
        var last: TimeInterval?
        /// Las propiedades de HOLO_Growth_Settings y sus fases, que siguen sin reiniciarse.
        var spin: CGFloat = 0.6, flow: CGFloat = 0.5, tw: CGFloat = 0.4, twrate: CGFloat = 3
        var voice: CGFloat = 0, think: CGFloat = 0, listen: CGFloat = 0, bright: CGFloat = 0.4
        var phSpin: CGFloat = 0, phFlow: CGFloat = 0, phTw: CGFloat = 0, phCore: CGFloat = 0
        var mcps: CGFloat = 0, tools: CGFloat = 0, skills: CGFloat = 0, memory: CGFloat = 0
        var skillAct = [CGFloat](repeating: 0, count: 8)
        var mcpSite = [Int](repeating: -1, count: 12), toolSite = [Int](repeating: -1, count: 12)
        /// La red fija dibujada para el giro y tamaño actuales; se rehace solo cuando cambian.
        var net: (key: [Float], lines: CGImage, dots: CGImage)?
        var pads: (key: [Float], fill: Path, hi: Path, lo: Path)?
    }

    /// Gira el mundo (`yaw` sobre el eje vertical de la cámara, `pitch` sobre el horizontal) y lo
    /// proyecta con la cámara de Blender a puntos de pantalla.
    private struct Eye {
        let rot: simd_quatf
        let cp, cr, cu, cn: SIMD3<Float>
        let f: Float, k: CGFloat, c: CGPoint

        init(_ cam: HoloData.Cam, yaw: Float, pitch: Float, k: CGFloat, c: CGPoint) {
            cp = SIMD3(cam.pos[0], cam.pos[1], cam.pos[2]); cr = SIMD3(cam.r[0], cam.r[1], cam.r[2])
            cu = SIMD3(cam.u[0], cam.u[1], cam.u[2]); cn = SIMD3(cam.n[0], cam.n[1], cam.n[2])
            rot = simd_quatf(angle: pitch, axis: cr) * simd_quatf(angle: yaw, axis: cu)
            f = cam.f; self.k = k; self.c = c
        }

        func callAsFunction(_ v: SIMD3<Float>) -> CGPoint {
            let d = rot.act(v) - cp, z = simd_dot(d, cn)
            return CGPoint(x: c.x + CGFloat(f * simd_dot(d, cr) / z) * k, y: c.y - CGFloat(f * simd_dot(d, cu) / z) * k)
        }

        func callAsFunction(_ v: [Float], _ i: Int = 0) -> CGPoint { self(SIMD3(v[i], v[i + 1], v[i + 2])) }

        /// Puntos de pantalla por unidad del mundo a la distancia del núcleo.
        var unit: CGFloat { CGFloat(f / simd_dot(-cp, cn)) * k }
    }

    private static func v3(_ v: [Float], _ i: Int = 0) -> SIMD3<Float> { SIMD3(v[i], v[i + 1], v[i + 2]) }

    private struct Op {
        var path: Path
        var alpha: CGFloat
        var width: CGFloat?  // nil = relleno
    }

    private static let barHalfWidth: Float = 0.048, barHalfPitch: Float = 0.0105
    /// El único color del holograma (en Blender era ámbar: 1, 0.55, 0.14).
    private static let color = Color.white

    var body: some View {
        let yaw = Float((turn.width + drag.width) * Self.turnPerPoint)
        let pitch = Float((turn.height + drag.height) * Self.turnPerPoint)
        let scale = Self.clampZoom(zoom * pinch)
        TimelineView(.animation) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            Canvas { g, size in
                if let data = HoloData.shared { draw(g, size: size, now: now, data: data, yaw: yaw, pitch: pitch, scale: scale) }
            }
        }
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 6)
            .updating($drag) { g, state, _ in state = g.translation }
            .onEnded { turn.width += $0.translation.width; turn.height += $0.translation.height })
        .simultaneousGesture(MagnifyGesture()
            .updating($pinch) { g, state, _ in state = g.magnification }
            .onEnded { zoom = Self.clampZoom(zoom * $0.magnification) })
        .onTapGesture(count: 2) { turn = .zero; zoom = 1 }
        .onTapGesture { onTap() }
    }

    private static func clampZoom(_ z: CGFloat) -> CGFloat { min(4, max(0.6, z)) }

    // MARK: vida

    private func step(now: TimeInterval) {
        let dt = CGFloat(min(now - (life.last ?? now), 0.1))
        life.last = now
        // Los modos de holo_modes.py: giro, flujo (negativo = hacia el núcleo), centelleo, ritmo del
        // centelleo, voz, pensar, escuchar.
        let t: [CGFloat] = switch phase {
        case .thinking: [1, 0.5, 0.6, 5, 0, 1, 0]
        case .speaking: [0.8, 1.5, 0.5, 4, 1, 0, 0]
        case .listening where !asleep && !muted: [0.6, -1, 0.4, 3, 0, 0, 1]
        default: [0.6, 0.5, 0.4, 3, 0, 0, 0]  // reposo
        }
        let bright: CGFloat = switch phase {
        case .offline: 0.35
        case .connecting, .waiting: 0.6
        case .listening: asleep ? 0.3 : muted ? 0.6 : 1
        case .thinking, .speaking: 1
        }
        // Como en Blender, por fotograma a 24 fps: la luz sube rápido (0.3) y baja lento (0.06); el
        // movimiento siempre cambia con calma.
        func ease(_ v: inout CGFloat, _ to: CGFloat, light: Bool = false) {
            v += (to - v) * (1 - pow(1 - (light && to > v ? 0.3 : 0.06), dt * 24))
        }
        ease(&life.spin, t[0]); ease(&life.flow, t[1]); ease(&life.tw, t[2]); ease(&life.twrate, t[3])
        ease(&life.voice, t[4], light: true); ease(&life.think, t[5], light: true); ease(&life.listen, t[6], light: true)
        ease(&life.bright, bright, light: true)
        let w = 2 * .pi / 240 * 24 * dt  // W de holo_modes.py por segundo
        life.phSpin += w * life.spin
        life.phFlow += w * life.flow
        life.phTw += w * life.twrate
        life.phCore += w * (1 + 3 * life.think)
        // Las capacidades entran y salen de una en una.
        func walk(_ v: inout CGFloat, _ to: CGFloat, _ rate: CGFloat) { v += max(-rate * dt, min(rate * dt, to - v)) }
        walk(&life.mcps, CGFloat(min(12, config.mcps.count)), 1.2)
        walk(&life.tools, CGFloat(min(12, config.tools)), 1.2)
        walk(&life.skills, CGFloat(min(8, config.skills)), 1.2)
        walk(&life.memory, min(1, max(0, config.memory)), 0.4)
        for i in 0..<8 { ease(&life.skillAct[i], config.activeSkills.contains(i) ? 1 : 0) }
    }

    // MARK: colocación consciente (misma lógica que holo_modes.py)

    private func radius(mcp i: Int?) -> Float {
        guard let i, i < config.mcps.count else { return Self.barHalfWidth }
        return hypot(Self.barHalfWidth, Self.barHalfPitch * Float(max(1, min(8, config.mcps[i].tools))))
    }

    private func layout(_ data: HoloData) {
        func dist(_ a: HoloData.Site, _ b: HoloData.Site) -> Float {
            simd_distance(SIMD3(a.p[0], a.p[1], a.p[2]), SIMD3(b.p[0], b.p[1], b.p[2]))
        }
        func common(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).prefix { $0 == $1 }.count }
        func place(isMCP: Bool, index: Int) -> Int {
            // (sitio, es MCP, radio) de lo ya colocado
            let occ = life.mcpSite.enumerated().filter { $0.element >= 0 }.map { (data.sites[$0.element], true, radius(mcp: $0.offset)) }
                + life.toolSite.filter { $0 >= 0 }.map { (data.sites[$0], false, Self.barHalfWidth) }
            let r0 = isMCP ? radius(mcp: index) : Self.barHalfWidth
            var best: (cost: Float, site: Int)?
            for (j, st) in data.sites.enumerated() {
                if occ.contains(where: { dist(st, $0.0) < r0 + $0.2 + 0.012 }) { continue }  // nunca encima de un vecino
                let aff = Float(occ.filter { $0.1 == isMCP }.map { common(st.ch, $0.0.ch) }.max() ?? 0) / Float(st.ch.count)
                let far = occ.filter { $0.1 != isMCP }.map { dist(st, $0.0) }.min() ?? 0.3
                // Primero las capas interiores; luego junto a las de su tipo y lejos del otro.
                let cost = Float(st.s) - 0.6 * aff - 0.3 * min(1, far / 0.3)
                if best == nil || cost < best!.cost { best = (cost, j) }
            }
            return best?.site ?? -1
        }
        for i in 0..<12 {
            if i < config.mcps.count, life.mcpSite[i] < 0 { life.mcpSite[i] = place(isMCP: true, index: i) }
            else if i >= config.mcps.count, life.mcpSite[i] >= 0, life.mcps <= CGFloat(i) { life.mcpSite[i] = -1 }
        }
        for i in 0..<12 {
            if i < config.tools, life.toolSite[i] < 0 { life.toolSite[i] = place(isMCP: false, index: i) }
            else if i >= config.tools, life.toolSite[i] >= 0, life.tools <= CGFloat(i) { life.toolSite[i] = -1 }
        }
    }

    // MARK: dibujo

    /// La red fija, proyectada con el giro actual en dos imágenes de `side` píxeles (trazos y puntos)
    /// que cubren el encuadre de la cámara. No llevan color sino los datos que `HoloFlow.metal`
    /// necesita para sombrearlas como HOLO_Flow: r = ruido, g = radio, b = flujo (trazos) o ruido
    /// fino (puntos), a = brillo del material.
    private static func renderNet(_ data: HoloData, yaw: Float, pitch: Float, side: Int) -> (CGImage, CGImage)? {
        let s = CGFloat(side)
        func canvas() -> CGContext? {
            let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.translateBy(x: 0, y: s); ctx?.scaleBy(x: 1, y: -1)  // y hacia abajo, como en pantalla
            ctx?.setLineCap(.round); ctx?.setLineJoin(.round)
            return ctx
        }
        guard let lines = canvas(), let dots = canvas() else { return nil }
        let eye = Eye(data.cam, yaw: yaw, pitch: pitch, k: s, c: CGPoint(x: s / 2, y: s / 2)), unit = eye.unit
        // Se agrupa por valores cuantizados: pocas llamadas de dibujo, cada una de un color.
        func q(_ v: Float, _ steps: Float) -> Float { min(1, max(0, (v * steps).rounded() / steps)) }
        func radius(_ v: [Float], _ i: Int) -> Float { simd_length(v3(v, i)) / 0.65 }
        for stroke in data.net {
            var groups: [SIMD2<Float>: CGMutablePath] = [:]
            for (line, n) in zip(stroke.l, stroke.n) {
                let key = SIMD2(q(n, 8), q(radius(line, line.count / 6 * 3), 32))
                let path = groups[key] ?? CGMutablePath()
                path.move(to: eye(line))
                for i in stride(from: 3, to: line.count, by: 3) { path.addLine(to: eye(line, i)) }
                groups[key] = path
            }
            lines.setLineWidth(max(1, 2 * CGFloat(stroke.w) * unit))
            for (key, path) in groups {
                lines.setStrokeColor(CGColor(srgbRed: CGFloat(key.x), green: CGFloat(key.y), blue: CGFloat(stroke.f), alpha: CGFloat(stroke.a)))
                lines.addPath(path); lines.strokePath()
            }
        }
        // ponytail: destellos y nodos comparten flujo y centelleo (0.1 y 0.95; en Blender 0/1 y 0.3/0.8)
        for group in data.dots {
            let r = max(1, CGFloat(group.r) * unit)
            var groups: [SIMD2<Float>: CGMutablePath] = [:]
            for (j, i) in stride(from: 0, to: group.p.count, by: 3).enumerated() {
                let key = SIMD2(q(group.m[j], 32), q(radius(group.p, i), 32)), p = eye(group.p, i)
                let path = groups[key] ?? CGMutablePath()
                path.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                groups[key] = path
            }
            for (key, path) in groups {
                dots.setFillColor(CGColor(srgbRed: 0.5, green: CGFloat(key.y), blue: CGFloat(key.x), alpha: CGFloat(group.a)))
                dots.addPath(path); dots.fillPath()
            }
        }
        guard let l = lines.makeImage(), let d = dots.makeImage() else { return nil }
        return (l, d)
    }

    /// Lo que en Blender hacían los drivers con `frame`: la voz con sílabas y el pulso del pensamiento.
    private static func syllables(_ f: CGFloat) -> CGFloat {
        max(0, 0.5 * sin(f * 0.34034) + 0.3 * sin(f * 0.75922 + 1) + 0.2 * sin(f * 1.23046 + 2))
    }

    private func draw(_ g: GraphicsContext, size: CGSize, now: TimeInterval, data: HoloData, yaw: Float, pitch: Float, scale: CGFloat) {
        step(now: now)
        layout(data)
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let k = min(size.width, size.height) / 2 * 0.98 / CGFloat(data.extent)  // puntos por unidad normalizada
        let f = CGFloat(now.truncatingRemainder(dividingBy: 100_000)) * 24  // el `frame` de los drivers
        let voice = life.voice * Self.syllables(f)
        let think = life.think * (1.8 + 0.6 * sin(f * 0.445059) + 0.4 * sin(f * 0.811578 + 1))
        let bright = life.bright, color = Self.color
        let eye = Eye(data.cam, yaw: yaw, pitch: pitch, k: k, c: c)
        func clamp(_ v: CGFloat) -> CGFloat { min(1, max(0, v)) }
        var g = g
        g.blendMode = .plusLighter
        g.translateBy(x: c.x, y: c.y)
        g.scaleBy(x: scale, y: scale)
        g.translateBy(x: -c.x, y: -c.y)

        // Bruma.
        let reach = k * CGFloat(data.extent) * 1.25
        let disc = Path(ellipseIn: CGRect(x: c.x - reach, y: c.y - reach, width: reach * 2, height: reach * 2))
        g.fill(disc, with: .radialGradient(Gradient(colors: [color.opacity(0.10 * bright), color.opacity(0)]),
                                           center: c, startRadius: 0, endRadius: reach))

        // Shell_Sway: la red y lo que cuelga de ella se mece despacio y respira con la voz.
        // ponytail: solo la parte del vaivén que gira en el plano de la pantalla; la red es una imagen ya proyectada
        let sway = SIMD3<Float>(Float(0.05 * sin(f * 0.026180)), Float(0.04 * sin(f * 0.052360 + 1)), Float(0.06 * sin(f * 0.026180 + 2)))
        let core = eye(SIMD3<Float>.zero), breathe = 1 + 0.035 * voice
        let swayT = CGAffineTransform(translationX: core.x, y: core.y)
            .rotated(by: CGFloat(simd_dot(eye.rot.act(sway), -eye.cn)))
            .scaledBy(x: breathe, y: breathe)
            .translatedBy(x: -core.x, y: -core.y)

        // Red fija sombreada como HOLO_Flow: pulsos que viajan, voz en la cáscara, pensamiento dentro,
        // destellos que centellean. Una pasada difusa (el resplandor) y una nítida.
        // ponytail: se reproyecta en CPU en cada fotograma del arrastre; si se nota a tirones, pasarla a Metal
        let side = min(2048, Int(k * scale * 2.5)), key = [yaw, pitch, Float(side)]
        if life.net?.key != key, let images = Self.renderNet(data, yaw: yaw, pitch: pitch, side: side) {
            life.net = (key, images.0, images.1)
        }
        guard let net = life.net else { return }
        let frame = CGRect(x: c.x - k / 2, y: c.y - k / 2, width: k, height: k)
        var swaying = g
        swaying.concatenate(swayT)
        for (image, isDot) in [(net.lines, 0.0), (net.dots, 1.0)] {
            let shader = ShaderLibrary.holoFlow(
                .float(5 * life.phFlow), .float(life.listen), .float(voice), .float(think),
                .float(life.phTw), .float(life.tw), .float(bright), .float(isDot), .color(Self.color))
            let resolved = swaying.resolve(Image(decorative: image, scale: 1))
            for blur in [4.0, 0.0] {
                swaying.drawLayer { outer in
                    if blur > 0 { outer.addFilter(.blur(radius: blur)) }
                    outer.drawLayer { inner in
                        inner.addFilter(.colorShader(shader))
                        inner.draw(resolved, in: frame)
                    }
                }
            }
        }

        var ops: [Op] = []

        // Memoria: las placas asentadas, de dentro hacia fuera.
        let shown = Int((CGFloat(data.padFrames.count) * life.memory).rounded())
        let padKey = [Float(shown), yaw, pitch, Float(size.width), Float(size.height)]
        if life.pads?.key != padKey {
            let limit = shown > 0 ? data.padFrames[shown - 1][0] : -1
            func quad(_ p: inout Path, _ v: [Float], from: Int) {
                p.move(to: eye(v, from))
                for q in 1..<4 { p.addLine(to: eye(v, from + q * 3)) }
                p.closeSubpath()
            }
            var fill = Path(), hi = Path(), lo = Path()
            for pad in data.padFills where pad[0] <= limit { quad(&fill, pad, from: 1) }
            for pad in data.padFrames.prefix(shown) { pad[1] > 0.4 ? quad(&hi, pad, from: 2) : quad(&lo, pad, from: 2) }
            life.pads = (padKey, fill, hi, lo)
        }
        if let pads = life.pads {
            ops.append(Op(path: pads.fill, alpha: 0.22 * bright, width: nil))
            ops.append(Op(path: pads.hi, alpha: 0.45 * bright, width: 0.6))
            ops.append(Op(path: pads.lo, alpha: 0.16 * bright, width: 0.5))
        }

        // Skills: sectores del borde. Crece primero el camino desde el núcleo y luego el sector.
        for (i, skill) in data.skills.enumerated() {
            let s = life.skills - CGFloat(i)
            guard s > 0 else { continue }
            let grow = clamp(2 * s - 1), act = life.skillAct[i]
            let alpha = bright * (0.4 + 0.6 * act)
            var path = Path()
            for q in stride(from: 0, to: skill.path.count, by: 3) {
                let at = eye(skill.path, q)
                q == 0 ? path.move(to: at) : path.addLine(to: at)
            }
            ops.append(Op(path: path.trimmedPath(from: 0, to: clamp(2 * s)), alpha: alpha, width: 0.8 + act))
            guard grow > 0 else { continue }
            var sector = Path()
            for line in skill.lines {
                for q in stride(from: 0, to: line.count, by: 3) {
                    let o = Self.v3(skill.o), at = eye(o + (Self.v3(line, q) - o) * Float(grow))
                    q == 0 ? sector.move(to: at) : sector.addLine(to: at)
                }
            }
            ops.append(Op(path: sector, alpha: alpha, width: 0.7 + 0.6 * act))
        }

        // MCP (panel con una barra por tool) y tools sueltas (una barra), cada cual con su camino.
        func capability(site index: Int, s: CGFloat, bars: Int?, active: Int) {
            guard index >= 0, s > 0 else { return }
            let site = data.sites[index], grow = Float(clamp(2 * s - 1))
            var path = Path()
            if let root = data.roots[String(site.ch[0])] { path.move(to: eye(root)) }
            for id in site.ch {
                guard let n = data.nodes[String(id)] else { continue }
                path.isEmpty ? path.move(to: eye(n)) : path.addLine(to: eye(n))
            }
            ops.append(Op(path: path.trimmedPath(from: 0, to: clamp(2 * s)), alpha: 0.7 * bright, width: 0.9))
            guard grow > 0 else { return }
            func local(_ x: Float, _ y: Float) -> CGPoint {
                eye(Self.v3(site.p) + (Self.v3(site.e) * x + Self.v3(site.n) * y) * grow)
            }
            func rect(_ cy: Float, _ w: Float, _ h: Float) -> Path {
                var p = Path()
                p.move(to: local(-w, cy - h)); p.addLine(to: local(w, cy - h))
                p.addLine(to: local(w, cy + h)); p.addLine(to: local(-w, cy + h)); p.closeSubpath()
                return p
            }
            let w = Self.barHalfWidth, pitch = Self.barHalfPitch
            guard let bars else {
                ops.append(Op(path: rect(0, w * 0.9, pitch * 0.75), alpha: 0.85 * bright, width: nil))
                return
            }
            ops.append(Op(path: rect(0, w, pitch * Float(bars)), alpha: 0.8 * bright, width: 1))
            var on = Path(), off = Path()
            for b in 0..<bars {
                let bar = rect(pitch * Float(2 * b + 1 - bars), w * 0.9, pitch * 0.6)
                b < active ? on.addPath(bar) : off.addPath(bar)  // las inactivas siguen visibles, tenues
            }
            ops.append(Op(path: on, alpha: 0.85 * bright, width: nil))
            ops.append(Op(path: off, alpha: 0.15 * bright, width: nil))
        }
        for i in 0..<12 {
            let mcp = i < config.mcps.count ? config.mcps[i] : nil
            let bars = max(1, min(8, mcp?.tools ?? 4))
            capability(site: life.mcpSite[i], s: life.mcps - CGFloat(i), bars: bars, active: min(bars, mcp?.active ?? bars))
            capability(site: life.toolSite[i], s: life.tools - CGFloat(i), bars: nil, active: 0)
        }
        for i in ops.indices { ops[i].path = ops[i].path.applying(swayT) }  // memoria, skills y capacidades cuelgan de la red

        // Anillos (escucha) y cintas (voz): giran sobre su eje fijo, que pasa por el núcleo.
        for sp in data.spinners {
            let turn = simd_quatf(angle: Float(life.phSpin) * sp.speed, axis: simd_normalize(SIMD3(sp.axis[0], sp.axis[1], sp.axis[2])))
            func project(_ v: [Float], _ q: Int) -> CGPoint { eye(turn.act(Self.v3(v, q))) }
            let ring = sp.kind == "ring"
            // HOLO_RingGold_Pulse: late en reposo y se enciende al escuchar. Cintas: Act_0 = 1 + 2.2·voz.
            let ringGlow = (0.55 + 0.12 * sin(f * 0.078540) + 0.06 * sin(f * 0.183260)
                + life.listen * (2.6 + 0.5 * sin(f * 0.287979) + 0.25 * sin(f * 0.602139 + 1))) / 0.55
            let gain = bright * (ring ? ringGlow : (1 + 2.2 * voice) * (1 + voice))
            for (line, alpha) in zip(sp.lines, sp.alpha) {
                var path = Path()
                for q in stride(from: 0, to: line.count, by: 3) {
                    q == 0 ? path.move(to: project(line, q)) : path.addLine(to: project(line, q))
                }
                ops.append(Op(path: path, alpha: min(1, CGFloat(alpha) * gain), width: ring ? 0.7 : 0.8))
            }
            var fill = Path()
            for q in stride(from: 0, to: sp.quads.count, by: 12) {
                fill.move(to: project(sp.quads, q))
                for v in 1..<4 { fill.addLine(to: project(sp.quads, q + v * 3)) }
                fill.closeSubpath()
            }
            ops.append(Op(path: fill, alpha: min(1, 0.28 * gain), width: nil))
        }

        // Núcleo: esfera hueca de borde brillante con capas alrededor; al pensar brilla, late y se agita.
        let r = CGFloat(data.rc) * eye.unit
        let beat = 1 + life.think * (4.5 + 0.5 * sin(f * 0.445059) + 0.3 * sin(f * 0.811578 + 1))  // Act_0 del núcleo
        func circle(_ radius: CGFloat) -> Path { Path(ellipseIn: CGRect(x: core.x - radius, y: core.y - radius, width: radius * 2, height: radius * 2)) }
        g.fill(circle(r * 5), with: .radialGradient(Gradient(colors: [color.opacity(0.45 * life.think * bright), color.opacity(0)]),
                                                    center: core, startRadius: 0, endRadius: r * 5))
        g.fill(circle(r), with: .radialGradient(
            Gradient(stops: [.init(color: color.opacity(min(1, 0.12 * beat) * bright), location: 0),
                             .init(color: color.opacity(min(1, 0.22 * beat) * bright), location: 0.7),
                             .init(color: color.opacity(min(1, 0.9 * beat * bright)), location: 0.95),
                             .init(color: color.opacity(0), location: 1)]),
            center: core, startRadius: 0, endRadius: r))
        for (i, f) in [1.10, 1.27, 1.46, 1.58].enumerated() {
            // Growth_CoreShells: respira, late con la voz y se hincha al pensar.
            let swell = 1 + 0.035 * sin(f * 0.078540 + CGFloat(i)) + 0.07 * voice + life.think * (0.2 + 0.07 * sin(f * 0.445059 + CGFloat(i)))
            ops.append(Op(path: circle(r * f * swell), alpha: min(1, 0.22 * beat) * bright, width: 0.5))
        }
        for i in 0..<3 {  // vetas del líquido
            var vein = Path()
            let a = life.phCore * (0.5 + 0.2 * CGFloat(i)) + CGFloat(i) * 2.1
            vein.addArc(center: CGPoint(x: core.x + cos(a * 0.7) * r * 0.2, y: core.y + sin(a * 0.9) * r * 0.2),
                        radius: r * (0.45 + 0.12 * CGFloat(i)), startAngle: .radians(a), endAngle: .radians(a + 1.6), clockwise: false)
            ops.append(Op(path: vein, alpha: min(1, 0.45 * beat) * bright, width: 0.7))
        }

        // Lo dibujado en vector, dos veces: una pasada difusa (el resplandor) y una nítida.
        func replay(_ g: GraphicsContext, _ gain: CGFloat) {
            for op in ops where op.alpha > 0.01 {
                let shade = GraphicsContext.Shading.color(color.opacity(min(1, op.alpha * gain)))
                if let width = op.width { g.stroke(op.path, with: shade, lineWidth: width) } else { g.fill(op.path, with: shade) }
            }
        }
        g.drawLayer { l in
            l.addFilter(.blur(radius: 3))
            l.blendMode = .plusLighter
            replay(l, 0.8)
        }
        replay(g, 1)
    }
}

#if DEBUG
#Preview("Holograma · pensando") {
    HologramOrb(phase: .thinking, level: 0).frame(width: 320, height: 320).background(.black)
}
#Preview("Holograma · hablando") {
    HologramOrb(phase: .speaking, level: 0.25).frame(width: 320, height: 320).background(.black)
}
#endif
