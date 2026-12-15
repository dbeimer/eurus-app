import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct EurusWidgetBundle: WidgetBundle {
    var body: some Widget {
        EurusLiveActivity()
    }
}

struct EurusLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: EurusActivityAttributes.self) { context in
            // Pantalla bloqueada.
            HStack(spacing: 14) {
                Ring(speaking: context.state.speaking, size: 36)
                Caption(state: context.state)
                Spacer(minLength: 0)
                Controls(muted: context.state.muted)
            }
            .padding(16)
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Ring(speaking: context.state.speaking, size: 32)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Controls(muted: context.state.muted)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Caption(state: context.state)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
            } compactLeading: {
                Ring(speaking: context.state.speaking, size: 14)
            } compactTrailing: {
                Image(systemName: context.state.muted ? "mic.slash.fill"
                    : context.state.speaking ? "waveform" : "ear")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
            } minimal: {
                Ring(speaking: context.state.speaking, size: 14)
            }
            .keylineTint(.white)
        }
    }
}

/// El aro blanco de la app; brilla cuando Eurus habla.
private struct Ring: View {
    let speaking: Bool
    let size: CGFloat

    var body: some View {
        Circle()
            .stroke(.white.opacity(speaking ? 1 : 0.45), lineWidth: size > 20 ? 3 : 2)
            .frame(width: size, height: size)
    }
}

/// Última intervención con la etiqueta «TÚ» / «EURUS» de la app; sin texto, el estado.
private struct Caption: View {
    let state: EurusActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if state.line.isEmpty {
                Text(state.status)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
            } else {
                Text(state.isUser ? "TÚ" : "EURUS")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(state.isUser ? Color(red: 0.38, green: 0.65, blue: 0.98)
                                                  : Color(red: 0.20, green: 0.83, blue: 0.60))
                Text(state.line)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .truncationMode(.head)
            }
        }
    }
}

private struct Controls: View {
    let muted: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button(intent: ToggleMicIntent()) {
                Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
            }
            .tint(.white)
            Button(intent: HangUpIntent()) {
                Image(systemName: "phone.down.fill")
            }
            .tint(.red)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
    }
}
