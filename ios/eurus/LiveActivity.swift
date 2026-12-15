import ActivityKit

/// Arranca, actualiza y cierra la Live Activity de la llamada (`nil` = colgado).
enum LiveActivity {
    private static var current: Activity<EurusActivityAttributes>?

    static func show(_ state: EurusActivityAttributes.ContentState?) {
        Task {
            guard let state else {
                await current?.end(nil, dismissalPolicy: .immediate)
                current = nil
                return
            }
            let content = ActivityContent(state: state, staleDate: nil)
            if let current {
                await current.update(content)
            } else if ActivityAuthorizationInfo().areActivitiesEnabled {
                current = try? Activity.request(attributes: EurusActivityAttributes(), content: content)
            }
        }
    }

    /// Cierra las que quedaron vivas si la app murió en plena llamada.
    static func endLeftovers() async {
        for activity in Activity<EurusActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
