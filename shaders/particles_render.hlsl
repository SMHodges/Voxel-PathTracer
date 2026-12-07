// project and depth-test dynamic debris, fire ember, and steam particles onto HDR overlay

#include "voxel_common.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(StructuredBuffer<Particle>, gParticles);
BIND_SRV_TEX_0(Texture2D<float4>, gNormDepthCurr);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gParticleOverlay);

[numthreads(64, 1, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint idx = dtId.x;
    if (idx >= MAX_PARTICLES) return;

    Particle pt = gParticles[idx];
    if (pt.posLife.w <= 0.0) return;

    float3 rel = pt.posLife.xyz - gCB.camPos.xyz;
    float pz = dot(rel, gCB.camForward.xyz);
    if (pz <= 1.0 || pz > 500.0) return;

    float tanY = gCB.camPos.w;
    float aspect = gCB.camRight.w;
    float3 rightU = gCB.camRight.xyz / max(tanY * aspect, 1e-5);
    float3 upU = gCB.camUp.xyz / max(tanY, 1e-5);

    float ndcX = dot(rel, rightU) / (pz * tanY * aspect);
    float ndcY = dot(rel, upU) / (pz * tanY);
    if (abs(ndcX) > 1.02 || abs(ndcY) > 1.02) return;

    uint2 dims = gCB.dimsAndFrame.xy;
    float2 fPx = float2((ndcX * 0.5 + 0.5) * float(dims.x), (0.5 - ndcY * 0.5) * float(dims.y));
    int2 cPx = int2(floor(fPx));

    float pixRad = clamp((pt.velSize.w * float(dims.y)) / (pz * tanY * 2.0), 1.0, 5.0);
    int r = int(ceil(pixRad));

    uint pType = pt.meta.y;
    float3 col;
    float alpha = 1.0;
    if (pType == 1u) {
        // glowing blast sparks and embers
        float fade = saturate(pt.posLife.w * 1.4);
        col = float3(1.0, 0.52, 0.12) * (10.0 * fade);
    } else if (pType == 2u) {
        // soft rising steam puff
        float fade = saturate(pt.posLife.w * 0.7);
        col = float3(0.75, 0.80, 0.86) * (0.65 * fade);
        alpha = 0.55 * fade;
    } else {
        // solid rubble/sand debris chunk shaded by sun + ambient (dimmer underground in cavern mode)
        VoxelMat vm = evalMaterial(pt.meta.x, int3(floor(pt.posLife.xyz)), pt.posLife.xyz, float3(0.0, 1.0, 0.0), gCB.camForward.w);
        bool cav = ((gCB.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u);
        float sunTerm = cav ? 0.06 : (max(0.25, gCB.sunDir.y) * 1.4);
        float3 amb = cav ? float3(0.14, 0.22, 0.26) : (gCB.skyHorizon.rgb * 0.45);
        col = vm.albedo * (gCB.sunColor.rgb * sunTerm * 0.35 + amb);
    }

    for (int oy = -r; oy <= r; ++oy) {
        for (int ox = -r; ox <= r; ++ox) {
            if (pType != 0u && float(ox * ox + oy * oy) > pixRad * pixRad + 0.5) continue;
            int2 q = cPx + int2(ox, oy);
            if (any(q < int2(0, 0)) || any(q >= int2(dims))) continue;

            float sceneDepth = gNormDepthCurr.Load(int3(q, 0)).w;
            if (sceneDepth > 0.0 && pz > sceneDepth + 0.5) continue;

            if (pType == 0u) {
                // crisp micro-voxel debris block with subtle top-lit cube shading
                float shade = (oy < 0) ? 1.18 : ((ox < 0) ? 0.92 : 0.72);
                gParticleOverlay[q] = float4(col * shade, 1.0);
            } else {
                float edge = saturate(1.0 - length(float2(ox, oy)) / (pixRad + 0.6));
                float a = alpha * edge;
                gParticleOverlay[q] = float4(col * a, a);
            }
        }
    }
}
