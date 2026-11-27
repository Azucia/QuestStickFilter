#pragma once
#include "abi.h"

struct HandSettings {
    int inner;
    int outer;
    int gamma;
    int centerX;
    int centerY;
};
struct Settings {
    int version;
    int enabled;
    HandSettings hand[2];
};
struct Vector {
    float x;
    float y;
};
inline constexpr Settings DefaultSettings{1, 1, {{25, 100, 100, 0, 0}, {25, 100, 100, 0, 0}}};

inline bool Valid(const HandSettings& h) {
    return h.inner >= 0 && h.inner <= 95 && h.outer <= 100 && h.outer >= h.inner + 3
        && h.gamma >= 25 && h.gamma <= 400
        && h.centerX >= -75 && h.centerX <= 75
        && h.centerY >= -75 && h.centerY <= 75;
}

inline Vector Filter(Vector raw, const HandSettings& h) {
    double x = static_cast<double>(raw.x) - h.centerX / 100.0;
    double y = static_cast<double>(raw.y) - h.centerY / 100.0;
    double radius = sqrt(x * x + y * y);
    double inner = h.inner / 100.0;
    double outer = h.outer / 100.0;
    if (radius <= inner) return {0, 0};
    double magnitude = radius >= outer ? 1.0 : (radius - inner) / (outer - inner);
    if (h.gamma != 100) magnitude = pow(magnitude, h.gamma / 100.0);
    double scale = magnitude / radius;
    return {static_cast<float>(x * scale), static_cast<float>(y * scale)};
}
