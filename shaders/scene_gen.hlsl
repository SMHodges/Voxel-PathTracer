// procedural 3D micro-voxel scene generator for 3 architectural/sandbox presets

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);
BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);

groupshared uint sWords[128];
groupshared uint sFlags;
groupshared uint sPoolIdx;

// helper signed distance to capsule segment for diagonal struts and crystal spires
float sdCapsule(float3 p, float3 a, float3 b, float r0, float r1) {
    float3 pa = p - a;
    float3 ba = b - a;
    float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-5));
    float r = lerp(r0, r1, h);
    return length(pa - ba * h) - r;
}

// scene 0 - sunlit stone courtyard with arches, pillars, wooden scaffolding, and water aqueduct
uint evalSceneCourtyard(int3 p) {
    int x = p.x;
    int y = p.y;
    int z = p.z;
    float3 fp = float3(p);

    // bedrock and courtyard foundation
    if (y <= 13) {
        uint v = uint(clamp(int(fbm3D(fp * 0.04) * 7.0), 0, 7));
        return packVoxel(MAT_STONE, v);
    }

    // central sunken reflecting basin (x in 216..296, z in 216..296)
    bool inPoolArea = (x >= 216 && x <= 296 && z >= 216 && z <= 296);
    bool onPoolRim  = (x >= 212 && x <= 300 && z >= 212 && z <= 300) && !inPoolArea;

    if (y <= 20) {
        if (inPoolArea) {
            if (y == 14) return packVoxel(MAT_BRICK, 2u);
            // central carved fountain plinth
            int dx = abs(x - 256);
            int dz = abs(z - 256);
            if (dx <= 7 && dz <= 7 && y <= 20) return packVoxel(MAT_STONE, 4u);
            if (y <= 18) return packVoxel(MAT_WATER, 8u);
            return 0u;
        }
        if (y == 20 && x >= 116 && x <= 396 && z >= 116 && z <= 396) {
            // tiled stone and cobblestone courtyard paving with mossy seams
            bool tileEdge = ((x % 12) == 0) || ((z % 12) == 0);
            float n = valueNoise3D(fp * 0.08);
            if (tileEdge && n > 0.56) return packVoxel(MAT_MOSS, uint(n * 10.0) & 15u);
            uint var = (((x / 12) + (z / 12)) & 1) ? 3u : 6u;
            return packVoxel(MAT_BRICK, var);
        }
        // outer sandy courtyard apron
        if (y >= 18 && (x < 116 || x > 396 || z < 116 || z > 396)) {
            float h = 19.0 + fbm3D(float3(x * 0.015, 0.0, z * 0.015)) * 12.0;
            if (float(y) <= h) return packVoxel(MAT_SAND, uint(hash31(p) * 10.0));
            return 0u;
        }
        return packVoxel(MAT_STONE, 2u);
    }

    // outer low sand dunes beyond walls
    if (x < 108 || x > 404 || z < 108 || z > 404) {
        float edgeDist = float(max(max(108 - x, x - 404), max(108 - z, z - 404)));
        float h = 20.0 + min(edgeDist * 0.25, 22.0) * fbm3D(float3(x * 0.018, 0.0, z * 0.018));
        if (float(y) <= h) return packVoxel(MAT_SAND, uint(hash31(p) * 12.0));
        return 0u;
    }

    // stone coping around central pool with warm corner bronze lanterns
    if (onPoolRim && y <= 31) {
        bool cornerPost = (abs(x - 256) >= 40 && abs(z - 256) >= 40);
        if (y <= 22) return packVoxel(MAT_STONE, 5u);
        if (cornerPost) {
            if (y <= 26) return packVoxel(MAT_STONE, 6u);
            if (y == 27 || y == 30) return packVoxel(MAT_METAL, 10u);
            if (y == 28 || y == 29) {
                bool core = (abs(abs(x - 256) - 42) <= 1 && abs(abs(z - 256) - 42) <= 1);
                return core ? packVoxel(MAT_CRYSTAL, 14u) : packVoxel(MAT_GLASS, 6u);
            }
        }
    }

    // central fountain obelisk pedestal catching aqueduct waterfall
    {
        int dx = abs(x - 256);
        int dz = abs(z - 256);
        if (dx <= 5 && dz <= 5 && y >= 21 && y <= 29) {
            if (y == 29 && dx <= 3 && dz <= 3) return packVoxel(MAT_WATER, 10u);
            return packVoxel(MAT_STONE, 6u);
        }
    }

    // three-sided two-story Romanesque arched colonnade (North, West, East)
    bool inNorthCol = (z >= 134 && z <= 156 && x >= 134 && x <= 378);
    bool inWestCol  = (x >= 134 && x <= 156 && z >= 134 && z <= 354);
    bool inEastCol  = (x >= 356 && x <= 378 && z >= 134 && z <= 354);
    if ((inNorthCol || inWestCol || inEastCol) && y >= 21 && y <= 116) {
        // determine coordinate along colonnade and across thickness
        int along = inNorthCol ? (x - 140) : (z - 140);
        int across = inNorthCol ? (z - 134) : (inWestCol ? (x - 134) : (378 - x));
        int cell = along % 36;
        if (cell < 0) cell += 36;
        int distCenter = abs(cell - 18);

        // solid back wall with window bays on outer edge (across < 6)
        if (across < 6) {
            // sanctuary stained-glass lancets on North back wall center
            if (inNorthCol && x >= 224 && x <= 288 && y >= 38 && y <= 98) {
                int wx = (x - 224) % 16;
                int wdx = abs(wx - 8);
                bool inArchWin = (wdx <= 4 && y <= 84) || (wdx * wdx + (y - 84) * (y - 84) <= 16);
                if (inArchWin && across >= 2 && across <= 3) {
                    uint tint = ((x / 16) & 1) ? 7u : 2u;
                    return packVoxel(MAT_GLASS, tint);
                }
                if (inArchWin) return 0u;
            }
            // subtle recessed blind arches on upper back wall
            if (y >= 111) {
                // crenellations
                if (((along / 8) & 1) == 0) return packVoxel(MAT_BRICK, 4u);
                return 0u;
            }
            if (y <= 26 && valueNoise3D(fp * 0.14) > 0.58) return packVoxel(MAT_MOSS, 6u);
            return packVoxel(((y % 12) == 0) ? MAT_STONE : MAT_BRICK, 3u);
        }

        // arcade piers and semicircular arches on inner face (across >= 14)
        bool innerFace = (across >= 14);
        if (innerFace) {
            // ground floor arch (y 21..64)
            if (y >= 21 && y <= 66) {
                bool openArch = (distCenter < 12 && y <= 48) ||
                    (y > 48 && (distCenter * distCenter + (y - 48) * (y - 48) < 12 * 12));
                if (!openArch) {
                    // pillar base and capital mouldings
                    if (y <= 25 || (y >= 46 && y <= 49) || y >= 63) return packVoxel(MAT_STONE, 6u);
                    return packVoxel(MAT_STONE, 4u);
                }
                return 0u;
            }
            // floor slab between stories
            if (y >= 67 && y <= 71) return packVoxel(MAT_STONE, 5u);
            // upper gallery smaller double arches (y 72..106)
            if (y >= 72 && y <= 108) {
                int uCell = along % 18;
                if (uCell < 0) uCell += 18;
                int uDist = abs(uCell - 9);
                bool openUpper = (uDist < 6 && y <= 94) ||
                    (y > 94 && (uDist * uDist + (y - 94) * (y - 94) < 6 * 6));
                if (!openUpper) {
                    if (y >= 105) return packVoxel(MAT_STONE, 6u);
                    return packVoxel(MAT_BRICK, 3u);
                }
                return 0u;
            }
            // top parapet balustrade
            if (y >= 109 && y <= 114) {
                if (y == 109 || y == 114 || ((along % 6) < 2)) return packVoxel(MAT_STONE, 6u);
                return 0u;
            }
        } else {
            // colonnade vaulted ceilings at y = 66..71 and roof deck at y = 107..111
            if ((y >= 67 && y <= 70) || (y >= 107 && y <= 110)) {
                return packVoxel(MAT_STONE, 3u);
            }
            // hanging metal lanterns under every other ground arch
            if (distCenter <= 1 && abs(across - 10) <= 1 && y >= 52 && y <= 66) {
                if (y >= 58) return packVoxel(MAT_METAL, 2u);
                if (y >= 54 && y <= 56 && distCenter == 0 && across == 10) return packVoxel(MAT_CRYSTAL, 14u);
                if (y == 53 || y == 57) return packVoxel(MAT_METAL, 8u);
                return packVoxel(MAT_GLASS, 6u);
            }
        }
    }

    // elevated stone water aqueduct spanning West-to-East (z = 186..200, x = 128..384)
    if (x >= 128 && x <= 384 && z >= 186 && z <= 200 && y >= 21 && y <= 92) {
        int aqAlong = x - 128;
        int aqCell = aqAlong % 42;
        int aqDist = abs(aqCell - 21);

        // tall narrow aqueduct arches (y 21..82)
        if (y <= 82) {
            bool aqOpen = (aqDist < 15 && y <= 64) ||
                (y > 64 && (aqDist * aqDist + (y - 64) * (y - 64) < 15 * 15));
            if (!aqOpen) {
                // ivy climbing up aqueduct piers
                if ((z == 186 || z == 200) && y < 52 && fbm3D(fp * 0.10) > 0.60) {
                    return packVoxel(MAT_FOLIAGE, uint(hash31(p) * 14.0));
                }
                if (y <= 25 || y >= 80) return packVoxel(MAT_STONE, 6u);
                return packVoxel(MAT_BRICK, 2u);
            }
            return 0u;
        }
        // aqueduct water channel trough (y 83..91)
        if (y >= 83 && y <= 91) {
            bool sideWall = (z <= 188 || z >= 198);
            // spout notch pouring water south toward central pool
            if (z >= 198 && x >= 252 && x <= 260 && y >= 85) {
                if (y <= 89) return packVoxel(MAT_WATER, 12u);
                return 0u;
            }
            if (y == 83 || y == 84 || sideWall) return packVoxel(MAT_STONE, 5u);
            if (y <= 89) return packVoxel(MAT_WATER, 10u);
            return 0u;
        }
    }

    // protruding stone water spout + falling waterfall stream into central basin
    if (x >= 250 && x <= 262 && z >= 200 && z <= 228) {
        if (y >= 83 && y <= 88) {
            bool rim = (x <= 251 || x >= 261) && y <= 87;
            if (y == 83 || y == 84 || rim) return packVoxel(MAT_STONE, 5u);
            if (y <= 87) return packVoxel(MAT_WATER, 12u);
        }
        // waterfall column cascading down into fountain pool
        if (x >= 253 && x <= 259 && z >= 225 && z <= 231 && y >= 20 && y <= 86) {
            float sway = sin(float(y) * 0.25) * 0.9;
            float dist = length(float2(float(x) - 256.0, float(z) - (228.0 + sway)));
            if (dist <= 3.1) return packVoxel(MAT_WATER, 12u);
        }
    }

    // multi-level wooden scaffolding against West colonnade (x 160..202, z 206..294)
    if (x >= 160 && x <= 202 && z >= 206 && z <= 294 && y >= 21 && y <= 94) {
        int sx = x - 160;
        int sz = z - 206;
        // vertical timber posts
        bool postX = (sx <= 2) || (sx >= 39) || (sx >= 19 && sx <= 21);
        bool postZ = (sz <= 2) || (sz >= 85) || ((sz % 28) <= 2);
        if (postX && postZ && y <= 92) return packVoxel(MAT_WOOD, 4u);

        // plank walkway decks at y = 44, 68, 90
        if ((y >= 44 && y <= 45) || (y >= 68 && y <= 69) || (y >= 89 && y <= 90)) {
            if ((sx % 5) != 0) return packVoxel(MAT_WOOD, uint((sx / 5) & 7) + 4u);
        }
        // horizontal guard rails
        if ((y == 54 || y == 78) && (sx >= 39 || sz <= 2 || sz >= 85)) {
            return packVoxel(MAT_WOOD, 2u);
        }
        // diagonal timber cross-braces on outer face
        if (sx >= 39 && sx <= 41) {
            float d1 = sdCapsule(fp, float3(200, 22, 208), float3(200, 44, 234), 1.3, 1.3);
            float d2 = sdCapsule(fp, float3(200, 45, 234), float3(200, 68, 262), 1.3, 1.3);
            float d3 = sdCapsule(fp, float3(200, 69, 262), float3(200, 89, 290), 1.3, 1.3);
            if (min(min(d1, d2), d3) <= 0.0) return packVoxel(MAT_WOOD, 6u);
        }
        // stacked TNT barrels and wooden crates on scaffolding and courtyard floor
        if (x >= 170 && x <= 179 && z >= 242 && z <= 251 && y >= 21 && y <= 28) {
            return packVoxel(MAT_TNT, 0u);
        }
        if (x >= 184 && x <= 194 && z >= 254 && z <= 264 && y >= 21 && y <= 29) {
            return packVoxel(MAT_WOOD, 8u);
        }
        if (x >= 172 && x <= 180 && z >= 220 && z <= 228 && y >= 46 && y <= 53) {
            return packVoxel(MAT_TNT, 0u);
        }
    }

    // courtyard corner ornamental cypress / ivy planters near East colonnade
    if (x >= 324 && x <= 346 && ((z >= 214 && z <= 236) || (z >= 276 && z <= 298))) {
        int cz = (z < 256) ? 225 : 287;
        int dx = abs(x - 335);
        int dz = abs(z - cz);
        if (y >= 21 && y <= 28 && dx <= 9 && dz <= 9) {
            if (y <= 26 || dx >= 8 || dz >= 8) return packVoxel(MAT_STONE, 5u);
            return packVoxel(MAT_MOSS, 4u);
        }
        if (y >= 27 && y <= 60) {
            float rad = lerp(7.5, 1.2, saturate(float(y - 27) / 33.0));
            float n = fbm3D(fp * 0.14) * 2.2;
            if (length(float2(float(dx), float(dz))) <= rad + n - 1.0) {
                return packVoxel(MAT_FOLIAGE, uint(hash31(p) * 14.0));
            }
        }
    }

    // trailing courtyard ivy on East and North stone arches
    if ((z >= 156 && z <= 160 && x >= 165 && x <= 345) || (x >= 352 && x <= 356 && z >= 165 && z <= 320)) {
        if (y >= 54 && y <= 108) {
            float vine = fbm3D(float3(x * 0.08, y * 0.04, z * 0.08));
            if (vine > 0.65) return packVoxel(MAT_FOLIAGE, uint(vine * 15.0));
        }
    }

    return 0u;
}

// scene 1 - multi-story destructible bridge and watchtower spanning a glowing lava canyon with TNT
uint evalSceneLavaBridge(int3 p) {
    int x = p.x;
    int y = p.y;
    int z = p.z;
    float3 fp = float3(p);

    // canyon river meanders gently in X as a function of Z
    float riverCenter = 256.0 + sin(float(z) * 0.018) * 16.0;
    float distRiver = abs(float(x) - riverCenter);

    // bedrock base
    if (y <= 10) return packVoxel(MAT_OBSIDIAN, 2u);

    // glowing lava river in canyon floor
    float riverHalfW = 54.0 + valueNoise3D(float3(x * 0.03, 0.0, z * 0.03)) * 12.0;
    if (y <= 18 && distRiver < riverHalfW) {
        if (y <= 17) return packVoxel(MAT_LAVA, uint(hash31(p) * 8.0));
        // hot glowing crust edge
        return packVoxel(MAT_LAVA, 4u);
    }

    // rugged basalt canyon cliffs rising on West and East flanks + distant silhouette peaks
    float cliffT = saturate((distRiver - 46.0) / 56.0);
    float strata = fbm3D(float3(x * 0.022, y * 0.045, z * 0.022));
    float cliffHeight = 14.0 + pow(cliffT, 1.35) * 98.0 + (strata - 0.5) * 28.0;
    // distant jagged volcanic peaks along far North skyline
    if (z < 130) {
        float farT = saturate((130.0 - float(z)) / 110.0);
        float ridge = fbm3D(float3(x * 0.014, 0.0, z * 0.014));
        cliffHeight = max(cliffHeight, 45.0 + farT * 115.0 * ridge);
    }
    // flatten road approach terraces at y = 88 near z in [226..286]
    bool nearRoadZ = (z >= 224 && z <= 288);
    if (nearRoadZ && distRiver > 92.0) {
        cliffHeight = min(cliffHeight, 88.0);
    }

    // dramatic glowing lava falls pouring out of East cliff wall into canyon river
    if (x >= 304 && x <= 346 && z >= 166 && z <= 182 && y >= 18 && y <= 80) {
        float lf = abs(float(z) - 174.0) + sin(float(y) * 0.18) * 1.4;
        if (lf <= 4.2 && float(y) > cliffHeight - 6.0 && float(y) <= cliffHeight + 4.0) {
            return packVoxel(MAT_LAVA, 2u);
        }
    }

    if (float(y) <= cliffHeight) {
        if (y <= 23 && distRiver < riverHalfW + 10.0) {
            return packVoxel(MAT_OBSIDIAN, uint(hash31(p) * 8.0));
        }
        // glowing molten magma fissures veining along lower cliff face (clear of bridge piers)
        if (y >= 24 && y <= 46 && distRiver < riverHalfW + 18.0 && abs(z - 256) > 38) {
            float vein = valueNoise3D(float3(x * 0.08, y * 0.16, z * 0.08));
            if (vein > 0.78) return packVoxel(MAT_LAVA, 3u);
        }
        uint bVar = 8u + uint(clamp(int(((y / 7) & 3) * 2 + int(strata * 3.0)), 0, 7));
        return packVoxel(MAT_STONE, bVar);
    }

    // monumental multi-story stone bridge spanning x = 136..376, z = 232..280
    if (x >= 134 && x <= 378 && z >= 232 && z <= 280) {
        int bz = z - 232; // 0..48
        bool edgeZ = (bz <= 3 || bz >= 45);

        // two massive bridge piers anchored into canyon bed + two abutment piers
        bool inPier1 = (x >= 198 && x <= 216);
        bool inPier2 = (x >= 296 && x <= 314);
        bool inAbutW = (x >= 134 && x <= 156);
        bool inAbutE = (x >= 356 && x <= 378);

        // lower masonry deck and 3 grand arches (y = 11..94)
        if (y >= 11 && y <= 94) {
            if (inPier1 || inPier2 || inAbutW || inAbutE) {
                // TNT demolition charges strapped around both central piers
                if ((inPier1 || inPier2) && bz >= 6 && bz <= 42) {
                    bool tntBandLow  = (y >= 40 && y <= 46) && (x <= 201 || x >= 213 || x <= 299 || x >= 311);
                    bool tntBandHigh = (y >= 74 && y <= 79) && (bz <= 11 || bz >= 37);
                    if (tntBandLow || tntBandHigh) return packVoxel(MAT_TNT, 0u);
                }
                // sturdy stepped masonry pier buttresses
                if (y <= 26) return packVoxel(MAT_OBSIDIAN, 4u);
                return packVoxel(((y % 8) == 0) ? MAT_STONE : MAT_BRICK, 9u);
            }

            // arch cut-outs under the main road deck
            bool underDeck = (y <= 87);
            if (underDeck) {
                // central grand arch (x 216..296, center 256, radius 40)
                if (x > 216 && x < 296) {
                    float dx = float(x) - 256.0;
                    float dy = float(y) - 46.0;
                    float r = sqrt(dx * dx + dy * dy);
                    if (y < 46 || r < 38.0) return 0u;
                    // TNT charge rigged right at arch keystone underside
                    if (abs(x - 256) <= 5 && y >= 83 && y <= 87 && bz >= 18 && bz <= 30) {
                        return packVoxel(MAT_TNT, 0u);
                    }
                } else if (x > 156 && x < 198) {
                    float dx = float(x) - 177.0;
                    float dy = float(y) - 62.0;
                    if (y < 62 || dx * dx + dy * dy < 20.0 * 20.0) return 0u;
                } else if (x > 314 && x < 356) {
                    float dx = float(x) - 335.0;
                    float dy = float(y) - 62.0;
                    if (y < 62 || dx * dx + dy * dy < 20.0 * 20.0) return 0u;
                }
                return packVoxel(MAT_BRICK, 10u);
            }

            // bridge main stone roadway (y = 88..94)
            if (y >= 88 && y <= 92) {
                if (edgeZ) return packVoxel(MAT_STONE, 5u);
                return packVoxel(MAT_BRICK, 4u);
            }
            // stone crenelated bridge parapet (y = 93..98)
            if (y >= 93 && y <= 94 && edgeZ) {
                return packVoxel(MAT_STONE, 5u);
            }
        }

        // bridge side parapets and iron fire braziers along deck (y = 93..108)
        if (y >= 93 && y <= 106 && edgeZ && (x < 234 || x > 278)) {
            if (y <= 98 && (((x / 8) & 1) == 0 || y <= 95)) {
                return packVoxel(MAT_STONE, 4u);
            }
            // iron torch braziers every 32 voxels
            int lx = abs(((x - 160) % 32) - 16);
            if (lx <= 1 && (bz == 2 || bz == 46) && y >= 95 && y <= 105) {
                if (y <= 102) return packVoxel(MAT_METAL, 2u);
                return packVoxel(MAT_FIRE, 12u);
            }
        }

        // timber roofed side galleries flanking central watchtower (x 164..233 and 279..348)
        if (((x >= 164 && x <= 233) || (x >= 279 && x <= 348)) && y >= 93 && y <= 116) {
            bool postX = ((x % 16) <= 2);
            bool railZ = (bz >= 4 && bz <= 6) || (bz >= 42 && bz <= 44);
            if (postX && railZ && y <= 111) return packVoxel(MAT_WOOD, 5u);
            // pitched timber gable roof
            int roofH = 116 - abs(bz - 24) / 3;
            if (y >= roofH - 2 && y <= roofH && bz >= 3 && bz <= 45) {
                return packVoxel(MAT_WOOD, 9u);
            }
        }
    }

    // central multi-story fortified watchtower (x = 234..278, z = 234..278, y = 93..178)
    if (x >= 234 && x <= 278 && z >= 234 && z <= 278 && y >= 93 && y <= 180) {
        int tx = x - 234; // 0..44
        int tz = z - 234; // 0..44
        bool wallX = (tx <= 4 || tx >= 40);
        bool wallZ = (tz <= 4 || tz >= 40);
        bool corner = (tx <= 7 || tx >= 37) && (tz <= 7 || tz >= 37);

        // wooden floors at each tower story (y = 115, 137, 159)
        if (!wallX && !wallZ) {
            if (y == 115 || y == 116 || y == 137 || y == 138 || y == 159 || y == 160) {
                return packVoxel(MAT_WOOD, 6u);
            }
            // stacked TNT powder kegs inside 1st and 2nd stories
            if (tx >= 16 && tx <= 28 && tz >= 16 && tz <= 28) {
                if ((y >= 93 && y <= 101) || (y >= 117 && y <= 125)) {
                    return packVoxel(MAT_TNT, 0u);
                }
            }
            // roof terrace fire pit
            if (y >= 161 && y <= 165 && abs(tx - 22) <= 4 && abs(tz - 22) <= 4) {
                if (y <= 162) return packVoxel(MAT_METAL, 3u);
                return packVoxel(MAT_FIRE, 14u);
            }
            return 0u;
        }

        // tower outer masonry walls with arched glass windows and bridge pass-through portal
        if (y <= 166) {
            // road archway through ground level along X
            if (wallX && y >= 93 && y <= 112) {
                int dz = abs(tz - 22);
                if (dz <= 11 && (y <= 104 || dz * dz + (y - 104) * (y - 104) <= 121)) {
                    return 0u;
                }
            }
            // tall arched stained glass windows on stories 2 and 3
            bool winFloor = (y >= 121 && y <= 133) || (y >= 143 && y <= 155);
            int dMid = wallX ? abs(tz - 22) : abs(tx - 22);
            if (winFloor && !corner && (abs(dMid - 8) <= 3 || dMid <= 3)) {
                bool innerGlass = (wallX && (tx == 2 || tx == 42)) || (wallZ && (tz == 2 || tz == 42));
                if (innerGlass) return packVoxel(MAT_GLASS, 6u);
                return 0u;
            }
            // corner quoins and stone courses
            if (corner) return packVoxel(MAT_STONE, 5u);
            return packVoxel(MAT_BRICK, 11u);
        }

        // upper battlements & 4 corner beacon braziers (y = 167..179)
        if (y >= 167 && y <= 173) {
            if (corner && y <= 172) return packVoxel(MAT_STONE, 6u);
            if ((((tx + tz) / 6) & 1) == 0 && y <= 171) return packVoxel(MAT_STONE, 5u);
            return 0u;
        }
        if (corner && y >= 173 && y <= 179) {
            int cx = (tx < 22) ? 3 : 41;
            int cz = (tz < 22) ? 3 : 41;
            if (abs(tx - cx) <= 2 && abs(tz - cz) <= 2) {
                if (y <= 174) return packVoxel(MAT_METAL, 2u);
                if (abs(tx - cx) <= 1 && abs(tz - cz) <= 1) return packVoxel(MAT_FIRE, 14u);
            }
        }
    }

    return 0u;
}

// scene 2 - underground cavern with emissive crystal clusters, waterfall, and lava pool
uint evalSceneCrystalCavern(int3 p) {
    int x = p.x;
    int y = p.y;
    int z = p.z;
    float3 fp = float3(p);

    // bedrock floor
    if (y <= 10) return packVoxel(MAT_STONE, 10u);

    // ellipsoidal underground cavern cavity centered at (256, 82, 256)
    float3 rel = (fp - float3(256.0, 82.0, 256.0)) / float3(156.0, 86.0, 156.0);
    float cavityR = length(rel);
    float wallNoise = (fbm3D(fp * 0.025) - 0.5) * 0.34 + (valueNoise3D(fp * 0.07) - 0.5) * 0.12;

    // skylight shaft piercing cavern ceiling around (254, y, 224)
    float skyDist = length(float2(float(x) - 254.0, float(z) - 224.0)) + (fbm3D(fp * 0.06) - 0.5) * 14.0;
    bool inSkylight = (y > 120 && skyDist < 24.0);

    // cavern shell walls and dome ceiling
    if (!inSkylight && cavityR + wallNoise > 0.96) {
        // outer clipping box so cavern has finite sparse brick footprint
        if (x < 72 || x > 440 || z < 72 || z > 440 || y > 192) return 0u;
        uint sVar = 8u + uint(clamp(int((wallNoise + 0.3) * 10.0), 0, 7));
        if (y < 68 && valueNoise3D(fp * 0.08) > 0.62) return packVoxel(MAT_MOSS, 4u);
        return packVoxel(MAT_STONE, sVar);
    }

    // hanging stalactites from upper cavern ceiling
    if (y >= 94 && !inSkylight && cavityR + wallNoise > 0.72) {
        float st = valueNoise3D(float3(x * 0.11, 2.5, z * 0.11));
        float st2 = valueNoise3D(float3(x * 0.24, 9.1, z * 0.24));
        float tipY = 148.0 - pow(saturate(st * st2 * 2.2), 1.6) * 62.0;
        if (float(y) > tipY && cavityR + wallNoise > 0.80) {
            return packVoxel(MAT_STONE, 11u);
        }
    }

    // natural terraced cavern floor
    float floorN = fbm3D(float3(x * 0.02, 0.0, z * 0.02));
    float floorH = 18.0 + floorN * 16.0;

    // waterfall stepped ledges on West side (x 132..204, z 214..268)
    if (x >= 122 && x <= 204 && z >= 210 && z <= 272) {
        if (x <= 156) floorH = max(floorH, 92.0 + floorN * 8.0);
        else if (x <= 178) floorH = max(floorH, 60.0 + floorN * 6.0);
        else floorH = max(floorH, 34.0 + floorN * 5.0);
    }

    // central rocky island between water lake (West) and lava pool (East)
    float islandDist = length(float2(float(x) - 266.0, float(z) - 246.0));
    if (islandDist < 36.0) {
        floorH = max(floorH, 28.0 + (1.0 - islandDist / 36.0) * 16.0);
    }

    // water basin on West floor (x 186..268, z 178..330)
    bool inWaterBasin = (x >= 182 && x <= 264 && z >= 182 && z <= 326);
    // lava pool on East floor (x 286..366, z 186..322)
    bool inLavaPool = (x >= 286 && x <= 368 && z >= 186 && z <= 322);
    // narrow obsidian ridge separating water and lava
    bool inObsidianRidge = (x >= 265 && x <= 285 && z >= 200 && z <= 316);

    if (inWaterBasin && islandDist > 26.0) floorH = min(floorH, 16.0);
    if (inLavaPool && islandDist > 26.0)   floorH = min(floorH, 16.0);

    if (float(y) <= floorH) {
        if (inObsidianRidge && y <= 26) return packVoxel(MAT_OBSIDIAN, uint(hash31(p) * 8.0));
        if (y <= 32 && x < 268 && valueNoise3D(fp * 0.10) > 0.54) return packVoxel(MAT_MOSS, 6u);
        uint sVar = 9u + uint(clamp(int(floorN * 6.0), 0, 6));
        return packVoxel(MAT_STONE, sVar);
    }

    // glowing lava pool surface
    if (inLavaPool && y <= 23 && float(y) > floorH) {
        return packVoxel(MAT_LAVA, uint(hash31(p) * 10.0));
    }

    // subterranean lake and cascading waterfall
    if (inWaterBasin && y <= 23 && float(y) > floorH) {
        return packVoxel(MAT_WATER, 10u);
    }
    // upper waterfall channel + falling curtains down ledges
    if (z >= 228 && z <= 254) {
        if (x >= 132 && x <= 160 && y >= 94 && y <= 101 && float(y) > floorH) return packVoxel(MAT_WATER, 12u);
        if (x >= 156 && x <= 164 && y >= 62 && y <= 98) return packVoxel(MAT_WATER, 12u);
        if (x >= 162 && x <= 182 && y >= 62 && y <= 67 && float(y) > floorH) return packVoxel(MAT_WATER, 12u);
        if (x >= 178 && x <= 186 && y >= 36 && y <= 66) return packVoxel(MAT_WATER, 12u);
        if (x >= 182 && x <= 208 && y >= 36 && y <= 40 && float(y) > floorH) return packVoxel(MAT_WATER, 12u);
        if (x >= 204 && x <= 212 && y >= 22 && y <= 39) return packVoxel(MAT_WATER, 12u);
    }

    // giant emissive crystal clusters (cyan, emerald, amethyst, amber)
    // cluster 1 - cyan spires near waterfall lake
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(204, 24, 286), float3(192, 68, 276), 7.5, 1.2));
        d = min(d, sdCapsule(fp, float3(210, 22, 294), float3(222, 56, 282), 5.5, 1.0));
        d = min(d, sdCapsule(fp, float3(198, 24, 296), float3(184, 52, 308), 5.0, 1.0));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, 1u);
    }
    // cluster 2 - emerald crystal crown on central mossy island
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(264, 34, 244), float3(260, 82, 236), 8.5, 1.5));
        d = min(d, sdCapsule(fp, float3(272, 32, 250), float3(286, 66, 244), 5.5, 1.0));
        d = min(d, sdCapsule(fp, float3(256, 32, 252), float3(244, 62, 260), 5.0, 1.0));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, 5u);
    }
    // cluster 3 - amethyst crystal spires on far North-East ledge overlooking lava
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(316, 26, 198), float3(304, 78, 208), 8.0, 1.4));
        d = min(d, sdCapsule(fp, float3(326, 28, 204), float3(342, 62, 214), 5.5, 1.0));
        d = min(d, sdCapsule(fp, float3(308, 24, 192), float3(294, 54, 186), 5.0, 1.0));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, 9u);
    }
    // cluster 4 - amber crystal cluster on foreground-right ledge
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(306, 24, 304), float3(294, 64, 294), 6.5, 1.2));
        d = min(d, sdCapsule(fp, float3(316, 26, 308), float3(330, 52, 298), 4.5, 1.0));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, 13u);
    }
    // cluster 5 - glowing cyan crystals backlighting the cascading waterfall
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(154, 92, 204), float3(178, 122, 214), 6.2, 1.2));
        d = min(d, sdCapsule(fp, float3(162, 92, 268), float3(186, 118, 262), 5.6, 1.0));
        d = min(d, sdCapsule(fp, float3(168, 56, 238), float3(192, 74, 242), 5.0, 1.0));
        d = min(d, sdCapsule(fp, float3(188, 32, 224), float3(204, 48, 228), 4.2, 0.9));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, 2u);
    }
    // cluster 6 - scattered small hanging amethyst and emerald ceiling shards for depth
    {
        float d = 1e6;
        d = min(d, sdCapsule(fp, float3(294, 134, 220), float3(286, 114, 226), 3.6, 0.8));
        d = min(d, sdCapsule(fp, float3(212, 128, 212), float3(222, 108, 218), 3.6, 0.8));
        if (d <= 0.0) return packVoxel(MAT_CRYSTAL, (x > 256) ? 10u : 6u);
    }

    // small wooden explorer catwalk + TNT crates crossing south-central rocks safely clear of lava
    if (x >= 216 && x <= 278 && z >= 280 && z <= 292 && y >= 24 && y <= 38) {
        if (y == 32 || y == 33) return packVoxel(MAT_WOOD, 5u);
        if ((x % 16) <= 1 && (z == 280 || z == 292) && y <= 37) return packVoxel(MAT_WOOD, 3u);
        if (x >= 244 && x <= 251 && z >= 283 && z <= 289 && y >= 34 && y <= 38) {
            return packVoxel(MAT_TNT, 0u);
        }
    }

    return 0u;
}

[numthreads(64, 1, 1)]
void main(uint3 gId : SV_GroupID, uint3 gtId : SV_GroupThreadID) {
    uint3 bp = gId;
    if (bp.x >= GRID_X || bp.y >= GRID_Y || bp.z >= GRID_Z) return;

    uint tid = gtId.x;
    if (tid == 0u) {
        sFlags = 0u;
        sPoolIdx = 0xFFFFFFFFu;
    }
    GroupMemoryBarrierWithGroupSync();

    uint ly = tid & 7u;
    uint lz = tid >> 3;
    int3 baseP = int3(bp << 3);
    uint sceneId = gPC.p0.x;

    uint w0 = 0u;
    uint w1 = 0u;
    uint localFlags = 0u;

    [unroll]
    for (uint lx = 0u; lx < 8u; ++lx) {
        int3 wp = baseP + int3(int(lx), int(ly), int(lz));
        uint v = 0u;
        if (sceneId == 0u) v = evalSceneCourtyard(wp);
        else if (sceneId == 1u) v = evalSceneLavaBridge(wp);
        else v = evalSceneCrystalCavern(wp);

        if (v != 0u) {
            uint mat = voxelMat(v);
            if (isMatTransmissive(mat)) localFlags |= BRICK_FLAG_TRANS;
            else localFlags |= BRICK_FLAG_OPAQUE;
            if (isMatEmissive(mat)) localFlags |= BRICK_FLAG_EMISSIVE;
            if (isMatDynamic(mat)) localFlags |= (1u << 28);

            if (lx < 4u) w0 |= (v << (lx * 8u));
            else w1 |= (v << ((lx - 4u) * 8u));
        }
    }

    sWords[tid * 2u] = w0;
    sWords[tid * 2u + 1u] = w1;
    if (localFlags != 0u) {
        InterlockedOr(sFlags, localFlags);
    }
    GroupMemoryBarrierWithGroupSync();

    uint bIdx = brickIndex(bp);
    if (sFlags == 0u) {
        if (tid == 0u) {
            gBrickGrid.Store(bIdx * 4u, 0u);
            gBrickDirty.Store(bIdx * 4u, 0u);
        }
        return;
    }

    if (tid == 0u) {
        uint slot = allocBrickSlot(gAllocState);
        sPoolIdx = slot;
        if (slot != 0xFFFFFFFFu) {
            uint gridFlags = sFlags & (BRICK_FLAG_OPAQUE | BRICK_FLAG_TRANS | BRICK_FLAG_EMISSIVE);
            gBrickGrid.Store(bIdx * 4u, (slot + 1u) | gridFlags);
            uint wake = ((sFlags & (1u << 28)) != 0u) ? 6u : 0u;
            gBrickDirty.Store(bIdx * 4u, wake | DIRTY_ACCEL_BIT);
        }
    }
    GroupMemoryBarrierWithGroupSync();

    uint pool = sPoolIdx;
    if (pool == 0xFFFFFFFFu) return;

    uint byteOff = (pool << 9) + tid * 8u;
    gBrickData.Store2(byteOff, uint2(sWords[tid * 2u], sWords[tid * 2u + 1u]));
}
