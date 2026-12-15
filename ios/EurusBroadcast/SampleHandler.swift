import LiveKit

/// Extensión de Broadcast: captura la pantalla de todo el iPhone desde un proceso aparte, así
/// sigue compartiendo aunque salgas de la app. LiveKit le pasa los fotogramas a la app por el
/// App Group `group.io.github.dbeimer.eurus`.
class SampleHandler: LKSampleHandler, @unchecked Sendable {}
