import CryptoKit
import Foundation
import Security

/// Ajustes de LiveKit, como en la app de Tauri (Ajustes → LiveKit).
/// URL, API key y agente van en UserDefaults; el secreto, en el Keychain.
enum LiveKitConfig {
    static let urlKey = "livekit.serverUrl"
    static let apiKeyKey = "livekit.apiKey"
    static let agentNameKey = "livekit.agentName"
    private static let secretAccount = "livekit.apiSecret"

    /// Nuestro servidor por defecto: el LiveKit local del Mac (el de la app de escritorio) por la red
    /// de casa. Lo guardado en Ajustes manda sobre esto.
    /// En un iPhone, cambia la URL en Ajustes por la IP del Mac en la red local (p. ej. ws://192.168.1.10:7880).
    private static let defaultSecret = "secret"
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            urlKey: "ws://localhost:7880",
            apiKeyKey: "devkey",
            agentNameKey: "Eurus",
        ])
    }

    static var apiSecret: String {
        get {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query.merging([
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]) { $1 } as CFDictionary, &item)
            guard status == errSecSuccess, let data = item as? Data else { return defaultSecret }
            return String(decoding: data, as: UTF8.self)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard !newValue.isEmpty else { return }
            SecItemAdd(query.merging([
                kSecValueData as String: Data(newValue.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]) { $1 } as CFDictionary, nil)
        }
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: secretAccount]
    }

    /// Token de 15 minutos para una sala nueva, igual que `livekit_connection_details` en
    /// eurus-tauri/src-tauri/src/bridge.rs. Con `agentName` solo entra el worker con ese nombre;
    /// vacío = despacho automático.
    /// ponytail: sin metadata de sala (MCPs, perfil ACP, resume); añadirla cuando iOS los configure.
    static func token(apiKey: String, apiSecret: String, agentName: String) throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        var claims: [String: Any] = [
            "iss": apiKey,
            "sub": "voice_user_\(Int.random(in: 0..<10_000))",
            "name": "quickstart-username",
            "nbf": now,
            "exp": now + 15 * 60,
            "video": [
                "room": "voice_room_\(Int.random(in: 0..<10_000))",
                "roomJoin": true,
                "canPublish": true,
                "canSubscribe": true,
                "canPublishData": true,
                "canUpdateOwnMetadata": true,
            ],
        ]
        if !agentName.isEmpty {
            claims["roomConfig"] = ["agents": [["agentName": agentName]]]
        }
        let header = try base64URL(JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"]))
        let payload = try base64URL(JSONSerialization.data(withJSONObject: claims))
        let signed = "\(header).\(payload)"
        let signature = HMAC<SHA256>.authenticationCode(
            for: Data(signed.utf8), using: SymmetricKey(data: Data(apiSecret.utf8)))
        return "\(signed).\(base64URL(Data(signature)))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
