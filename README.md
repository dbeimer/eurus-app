# Eurus App

Mobile apps for [Eurus](https://github.com/dbeimer/eurus), a local-first personal voice
assistant.

| Platform | Folder | Status |
|---|---|---|
| iOS | [`ios/`](ios) | Experimental |
| Android | — | Planned |

## iOS

Talk to Eurus from your phone, see its coding-agent sessions and terminals, and use
iOS Shortcuts as tools.

- SwiftUI app with a holographic orb (Metal), chat sheet and settings.
- Live Activity / Dynamic Island with mute and hang-up.
- Broadcast extension to share the whole screen with Eurus.
- Dependencies (Swift Package Manager): [LiveKit Swift SDK](https://github.com/livekit/client-sdk-swift), [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm).

### Requirements

- Xcode 27 and an iPhone on iOS 27.2+.
- An Apple developer account (App Groups and Live Activities need a paid one).
- A running [Eurus Agent](https://github.com/dbeimer/eurus) and LiveKit server reachable
  from the phone (same Wi-Fi: `ws://<your-mac-ip>:7880`).

### Build

1. Open `ios/eurus.xcodeproj`.
2. For the three targets (`eurus`, `EurusWidget`, `EurusBroadcast`) pick your team in
   *Signing & Capabilities* and change the bundle id prefix `io.github.dbeimer` to your own;
   change the App Group `group.io.github.dbeimer.eurus` in both `.entitlements` files to match.
3. Run on your device and fill **Settings → LiveKit** (URL, API key, secret, agent name).

> Security note: the app signs its own LiveKit token, so the API secret is stored in the
> device Keychain. Fine for a personal setup with your own server; do not ship it with a shared
> secret.

## License

[MIT](LICENSE) © dbeimer
