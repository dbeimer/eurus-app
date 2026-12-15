#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// El nodo HOLO_Flow de Holograma.blend, por píxel. La red llega pintada con sus datos en el color
// (HologramOrb.renderNet): r = ruido de escala 3, g = radio desde el núcleo / 0.65, b = cantidad de
// flujo (trazos) o ruido de escala 45 (puntos), a = brillo del material.
// T = ph_flow·5, voice = voz con sílabas, think = THK, twPh = ph_tw, tw = centelleo del modo.
[[stitchable]] half4 holoFlow(float2 position, half4 color, float T, float listen, float voice, float think,
                              float twPh, float tw, float gain, float isDot, half4 tint) {
    float a = color.a;
    if (a < 0.003) return half4(0);
    float n1 = color.r / a, r = color.g / a * 0.65, b = color.b / a;
    float flowAmt = isDot > 0.5 ? 0.1 : b, twAmt = isDot > 0.5 ? 0.95 : 0.0, n2 = isDot > 0.5 ? b : 0.0;

    // pulsos que viajan por radio (hacia fuera; hacia dentro al escuchar, y más fuertes)
    float pulse = pow(0.5 + 0.5 * sin(r * 19.0 - T + 3.0 * n1), 6.0);
    float flowT = 1.0 + flowAmt * (1.0 + 2.0 * listen) * (1.3 * pulse - 0.3);
    // la voz enciende la cáscara exterior; el pensamiento, lo de dentro
    float s = clamp(3.3 * r - 0.5, 0.0, 1.0);
    float radial = max(0.1, 1.0 + voice * (1.8 * s + 0.4)) + think * pow(1.0 - s, 3.0);
    // centelleo de los destellos
    float spark = clamp(5.0 * sin(n2 * 60.0 + twPh) - 3.5, 0.0, 1.0);
    float twT = 1.0 + twAmt * tw * (2.2 * spark - 0.5);

    float k = min(1.0, a * flowT * twT * radial * gain);
    return half4(tint.rgb * k, k);
}
