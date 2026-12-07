#pragma once

// smoothly damped free-fly and orbit camera with scene hero presets

#include <algorithm>
#include <cmath>
#include <cstdint>

struct Vec3 {
    float x = 0.0f, y = 0.0f, z = 0.0f;
    Vec3 operator+(const Vec3& o) const { return { x + o.x, y + o.y, z + o.z }; }
    Vec3 operator-(const Vec3& o) const { return { x - o.x, y - o.y, z - o.z }; }
    Vec3 operator*(float s) const { return { x * s, y * s, z * s }; }
    Vec3& operator+=(const Vec3& o) { x += o.x; y += o.y; z += o.z; return *this; }
};

inline float vdot(Vec3 a, Vec3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline Vec3 vcross(Vec3 a, Vec3 b) {
    return { a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x };
}
inline float vlen(Vec3 a) { return std::sqrt(vdot(a, a)); }
inline Vec3 vnorm(Vec3 a) {
    float l = vlen(a);
    return (l > 1e-6f) ? (a * (1.0f / l)) : Vec3{ 0.0f, 0.0f, -1.0f };
}

struct ScenePreset {
    Vec3  camPos;
    Vec3  camTarget;
    float fovDeg;
    float sunAzimuth;
    float sunElevation;
    float sunRadius;
    Vec3  sunColor;
    float skyIntensity;
    Vec3  skyZenith;
    Vec3  skyHorizon;
    float fogDensity;
    float exposure;
    bool  cavernMode;
};

inline ScenePreset getScenePreset(uint32_t sceneId) {
    if (sceneId == 0u) {
        // sunlit stone courtyard with arches, wooden scaffolding, and water aqueduct
        return {
            { 294.0f, 68.0f, 348.0f },
            { 230.0f, 48.0f, 200.0f },
            54.0f,
            0.72f, 0.48f, 0.022f,
            { 13.5f, 11.2f, 8.2f },
            0.92f,
            { 0.12f, 0.30f, 0.68f },
            { 0.64f, 0.74f, 0.88f },
            0.0018f,
            0.72f,
            false
        };
    }
    if (sceneId == 1u) {
        // multi-story destructible bridge and watchtower spanning glowing lava canyon
        return {
            { 170.0f, 122.0f, 408.0f },
            { 256.0f, 92.0f, 252.0f },
            58.0f,
            -0.88f, 0.19f, 0.028f,
            { 8.5f, 3.8f, 1.8f },
            0.46f,
            { 0.03f, 0.06f, 0.17f },
            { 0.42f, 0.19f, 0.12f },
            0.0014f,
            0.78f,
            false
        };
    }
    // underground cavern with emissive crystals, waterfall, and lava pool
    return {
        { 236.0f, 66.0f, 358.0f },
        { 254.0f, 50.0f, 232.0f },
        56.0f,
        0.35f, 1.18f, 0.032f,
        { 11.0f, 12.8f, 15.5f },
        0.18f,
        { 0.025f, 0.055f, 0.11f },
        { 0.012f, 0.020f, 0.032f },
        0.0022f,
        0.96f,
        true
    };
}

class SandboxCamera {
public:
    Vec3  pos{ 184.0f, 62.0f, 336.0f };
    Vec3  targetPos{ 184.0f, 62.0f, 336.0f };
    Vec3  orbitPivot{ 256.0f, 52.0f, 256.0f };
    float orbitDist = 140.0f;
    float targetOrbitDist = 140.0f;

    float yaw = 0.0f;
    float pitch = 0.0f;
    float targetYaw = 0.0f;
    float targetPitch = 0.0f;

    float fovDeg = 52.0f;
    float moveSpeed = 72.0f;
    bool  orbitMode = false;

    // basis vectors (unit)
    Vec3 right{ 1.0f, 0.0f, 0.0f };
    Vec3 up{ 0.0f, 1.0f, 0.0f };
    Vec3 forward{ 0.0f, 0.0f, -1.0f };

    // previous frame state for exact temporal reprojection
    Vec3  prevPos{};
    Vec3  prevRight{ 1.0f, 0.0f, 0.0f };
    Vec3  prevUp{ 0.0f, 1.0f, 0.0f };
    Vec3  prevForward{ 0.0f, 0.0f, -1.0f };
    float prevTanHalfFovY = 0.5f;
    float prevAspect = 16.0f / 9.0f;

    void setFromPreset(const ScenePreset& p, float aspect) {
        pos = targetPos = p.camPos;
        orbitPivot = p.camTarget;
        fovDeg = p.fovDeg;
        Vec3 dir = p.camTarget - p.camPos;
        orbitDist = targetOrbitDist = std::max(vlen(dir), 20.0f);
        Vec3 d = vnorm(dir);
        yaw = targetYaw = std::atan2(d.x, d.z);
        pitch = targetPitch = std::asin(std::clamp(d.y, -0.99f, 0.99f));
        updateBasis();
        snapPrevious(aspect);
    }

    void snapPrevious(float aspect) {
        prevPos = pos;
        prevRight = right;
        prevUp = up;
        prevForward = forward;
        prevTanHalfFovY = std::tan(fovDeg * 0.5f * 3.14159265f / 180.0f);
        prevAspect = aspect;
    }

    void toggleMode() {
        orbitMode = !orbitMode;
        if (orbitMode) {
            orbitDist = targetOrbitDist = 110.0f;
            orbitPivot = pos + forward * orbitDist;
        }
    }

    void onMouseDrag(float dx, float dy) {
        const float sens = 0.0032f;
        targetYaw += dx * sens;
        targetPitch = std::clamp(targetPitch - dy * sens, -1.50f, 1.50f);
    }

    void onScroll(float steps) {
        if (orbitMode) {
            targetOrbitDist = std::clamp(targetOrbitDist * std::pow(0.88f, steps), 18.0f, 360.0f);
        } else {
            moveSpeed = std::clamp(moveSpeed * std::pow(1.18f, steps), 12.0f, 320.0f);
        }
    }

    void update(float dt, float aspect, float fwdIn, float rightIn, float upIn, bool fast) {
        prevPos = pos;
        prevRight = right;
        prevUp = up;
        prevForward = forward;
        prevTanHalfFovY = std::tan(fovDeg * 0.5f * 3.14159265f / 180.0f);
        prevAspect = aspect;

        float damp = 1.0f - std::exp(-16.0f * std::clamp(dt, 0.001f, 0.05f));
        yaw += (targetYaw - yaw) * damp;
        pitch += (targetPitch - pitch) * damp;
        updateBasis();

        float spd = moveSpeed * (fast ? 2.4f : 1.0f) * dt;
        Vec3 move = forward * (fwdIn * spd) + right * (rightIn * spd) + Vec3{ 0.0f, upIn * spd, 0.0f };

        if (orbitMode) {
            orbitPivot += move;
            orbitDist += (targetOrbitDist - orbitDist) * damp;
            pos = orbitPivot - forward * orbitDist;
            targetPos = pos;
        } else {
            targetPos += move;
            pos += (targetPos - pos) * damp;
        }
    }

    float tanHalfFovY() const {
        return std::tan(fovDeg * 0.5f * 3.14159265f / 180.0f);
    }

private:
    void updateBasis() {
        float cp = std::cos(pitch);
        forward = vnorm({ std::sin(yaw) * cp, std::sin(pitch), std::cos(yaw) * cp });
        right = vnorm(vcross(forward, Vec3{ 0.0f, 1.0f, 0.0f }));
        up = vnorm(vcross(right, forward));
    }
};
