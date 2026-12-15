import AVKit
import SwiftUI

/// Multimedia que devolvió una tool (de Eurus o de un agente de código), como `toolMedia.ts` del
/// escritorio: bloques ACP image/audio, URIs `data:` y URLs halladas en la salida, por extensión o
/// por la clave JSON que las guarda (`thumbnail`, `image_url`, `video`…).
/// ponytail: sin rutas locales (son del Mac, el iPhone no las lee) ni emparejar preview/original.
struct ToolMedia: Hashable, Identifiable {
    enum Kind: String { case image, audio, video }
    var kind: Kind
    var src: String
    var id: String { src }
    var url: URL? { URL(string: src) }

    static func find(in value: Any?) -> [ToolMedia] {
        var found: [ToolMedia] = []
        collect(value, key: "", into: &found, depth: 0)
        var seen = Set<String>()
        return found.filter { seen.insert($0.src.components(separatedBy: "?")[0]).inserted }
    }

    private static let ext: [(Kind, String)] = [
        (.image, "png|jpe?g|webp|gif|avif|bmp|heic"),
        (.audio, "mp3|wav|m4a|aac|ogg|oga|flac|opus"),
        (.video, "mp4|webm|mov|m4v|mkv"),
    ]
    private static let keyHint: [(Kind, String)] = [
        (.image, "image|img|thumb|photo|picture|poster|cover|avatar|icon"),
        (.audio, "audio|sound|music|voice|speech"),
        (.video, "video|clip|movie"),
    ]
    private static let urlRe = try! NSRegularExpression(pattern: #"https?://[^\s"'\\<>()\[\]]+"#)
    private static let dataRe = try! NSRegularExpression(pattern: #"data:(image|audio|video)/[\w.+-]+;base64,[A-Za-z0-9+/=]+"#)

    static func kind(of url: String, key: String = "") -> Kind? {
        let path = url.components(separatedBy: CharacterSet(charactersIn: "?#"))[0].lowercased()
        if let k = ext.first(where: { path.range(of: "\\.(?:\($0.1))$", options: .regularExpression) != nil }) { return k.0 }
        return keyHint.first(where: { key.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil })?.0
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s))
    }

    private static func collect(_ v: Any?, key: String, into found: inout [ToolMedia], depth: Int) {
        guard depth <= 8, let v else { return }
        if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            // Las tools MCP devuelven su JSON como texto: se recorre como JSON.
            if t.first == "{" || t.first == "[", t.count < 2_000_000,
               let json = try? JSONSerialization.jsonObject(with: Data(t.utf8)) {
                return collect(json, key: key, into: &found, depth: depth + 1)
            }
            for m in matches(dataRe, s) {
                let src = (s as NSString).substring(with: m.range)
                found.append(ToolMedia(kind: Kind(rawValue: (s as NSString).substring(with: m.range(at: 1)))!, src: src))
            }
            let text = dataRe.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
            // Un valor entero bajo una clave elocuente puede ser un enlace sin extensión.
            if t.range(of: #"^https?://\S+$"#, options: .regularExpression) != nil, let k = kind(of: t, key: key) {
                found.append(ToolMedia(kind: k, src: t))
                return
            }
            for m in matches(urlRe, text) {
                let url = (text as NSString).substring(with: m.range)
                if let k = kind(of: url) { found.append(ToolMedia(kind: k, src: url)) }
            }
            return
        }
        if let a = v as? [Any] { return a.forEach { collect($0, key: key, into: &found, depth: depth + 1) } }
        guard let o = v as? [String: Any] else { return }
        let type = o["type"] as? String, mime = o["mimeType"] as? String
        let mimeKind = mime.flatMap { Kind(rawValue: String($0.split(separator: "/").first ?? "")) }
        if let type, let k = Kind(rawValue: type), k != .video, let data = o["data"] as? String {
            return found.append(ToolMedia(kind: k, src: "data:\(mime ?? "\(type)/*");base64,\(data)"))
        }
        if let blob = o["blob"] as? String, let mimeKind, let mime {
            return found.append(ToolMedia(kind: mimeKind, src: "data:\(mime);base64,\(blob)"))
        }
        if let uri = o["uri"] as? String, let mimeKind, uri.hasPrefix("http") {
            return found.append(ToolMedia(kind: mimeKind, src: uri))
        }
        for (k, x) in o { collect(x, key: k, into: &found, depth: depth + 1) }
    }

    /// Bytes de una URI `data:`.
    var data: Data? {
        guard src.hasPrefix("data:"), let comma = src.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(src[src.index(after: comma)...]))
    }

    static func selfTest() {
        let out = find(in: [
            "content": #"{"images":[{"url":"https://x.com/a.png"},{"thumbnail":"https://cdn.x/abc"}],"song":"https://x.com/s.mp3?t=1"}"#,
            "raw": [["type": "image", "mimeType": "image/png", "data": "AAAA"]],
        ] as [String: Any])
        precondition(Set(out.map(\.src)) == ["https://x.com/a.png", "https://cdn.x/abc", "https://x.com/s.mp3?t=1",
                                              "data:image/png;base64,AAAA"], "toolMedia: \(out)")
        precondition(out.first { $0.src.hasSuffix("abc") }?.kind == .image, "clave thumbnail = imagen")
        precondition(find(in: "ver https://x.com/a.png y https://x.com/a.png").count == 1, "sin duplicados")
    }
}

/// Tira horizontal con lo que devolvió una tool; tocar abre el visor a pantalla completa.
struct MediaStrip: View {
    let media: [ToolMedia]
    @State private var open: ToolMedia?

    var body: some View {
        if !media.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(media) { m in
                        Button { open = m } label: { tile(m) }.buttonStyle(.plain)
                    }
                }
            }
            .fullScreenCover(item: $open) { MediaViewer(media: $0) }
        }
    }

    @ViewBuilder private func tile(_ m: ToolMedia) -> some View {
        switch m.kind {
        case .image:
            MediaImage(media: m, fit: false)
                .frame(width: 120, height: 120)
                .clipShape(.rect(cornerRadius: 14, style: .continuous))
        case .video, .audio:
            Label(m.kind == .video ? "Vídeo" : "Audio", systemImage: m.kind == .video ? "play.rectangle.fill" : "music.note")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(Color(white: 0.14), in: .rect(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Imagen de una URL o de una URI `data:`.
struct MediaImage: View {
    let media: ToolMedia
    var fit = true

    var body: some View {
        if let data = media.data, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
        } else {
            AsyncImage(url: media.url) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else if phase.error != nil {
                    Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.1))
        }
    }
}

/// Visor a pantalla completa: imagen con zoom, o el reproductor del sistema para vídeo y audio.
private struct MediaViewer: View {
    let media: ToolMedia
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch media.kind {
            case .image:
                MediaImage(media: media)
                    .scaleEffect(zoom)
                    .gesture(MagnifyGesture().onChanged { zoom = max(1, $0.magnification) }
                        .onEnded { _ in withAnimation(.smooth) { zoom = 1 } })
            case .video, .audio:
                if let url = playable { VideoPlayer(player: AVPlayer(url: url)) }
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack {
                if let url = media.url, !media.src.hasPrefix("data:") { ShareLink(item: url).labelStyle(.iconOnly) }
                Button("Cerrar", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
            }
            .font(.title3)
            .buttonStyle(.glass)
            .padding()
        }
        .preferredColorScheme(.dark)
    }

    /// AVPlayer no abre `data:`: se pasa por un archivo temporal.
    private var playable: URL? {
        guard let data = media.data else { return media.url }
        let ext = media.src.dropFirst(5).split(separator: ";").first?.split(separator: "/").last ?? "bin"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("eurus-media-\(abs(media.src.hashValue)).\(ext)")
        try? data.write(to: file)
        return file
    }
}
