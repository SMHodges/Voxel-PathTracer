#pragma once

// self-contained lossless RGB PNG writer using sub filter and fixed-Huffman LZ77 deflate

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

namespace png_detail {

inline uint32_t crc32Update(uint32_t crc, const uint8_t* data, size_t len) {
    static uint32_t table[256];
    static bool init = false;
    if (!init) {
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        init = true;
    }
    crc = ~crc;
    for (size_t i = 0; i < len; ++i) crc = table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    return ~crc;
}

inline uint32_t adler32(const uint8_t* data, size_t len) {
    uint32_t a = 1u, b = 0u;
    size_t i = 0;
    while (i < len) {
        size_t chunk = std::min<size_t>(len - i, 5552u);
        for (size_t k = 0; k < chunk; ++k) {
            a += data[i + k];
            b += a;
        }
        a %= 65521u;
        b %= 65521u;
        i += chunk;
    }
    return (b << 16) | a;
}

inline void writeBE32(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFu));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFu));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFu));
    out.push_back(static_cast<uint8_t>(v & 0xFFu));
}

inline void writeChunk(std::vector<uint8_t>& out, const char tag[4], const uint8_t* payload, size_t len) {
    writeBE32(out, static_cast<uint32_t>(len));
    size_t tagPos = out.size();
    out.insert(out.end(), tag, tag + 4);
    if (len > 0) out.insert(out.end(), payload, payload + len);
    uint32_t crc = crc32Update(0u, out.data() + tagPos, len + 4);
    writeBE32(out, crc);
}

struct BitWriter {
    std::vector<uint8_t>& dst;
    uint32_t bitBuf = 0u;
    int bitCnt = 0;

    void putBits(uint32_t val, int n) {
        bitBuf |= (val << bitCnt);
        bitCnt += n;
        while (bitCnt >= 8) {
            dst.push_back(static_cast<uint8_t>(bitBuf & 0xFFu));
            bitBuf >>= 8;
            bitCnt -= 8;
        }
    }

    void putRevBits(uint32_t code, int n) {
        uint32_t rev = 0u;
        for (int i = 0; i < n; ++i) {
            rev = (rev << 1) | ((code >> i) & 1u);
        }
        putBits(rev, n);
    }

    void flush() {
        if (bitCnt > 0) {
            dst.push_back(static_cast<uint8_t>(bitBuf & 0xFFu));
            bitBuf = 0u;
            bitCnt = 0;
        }
    }
};

inline void emitFixedLit(BitWriter& bw, uint32_t sym) {
    if (sym <= 143u)      bw.putRevBits(48u + sym, 8);
    else if (sym <= 255u) bw.putRevBits(400u + (sym - 144u), 9);
    else if (sym <= 279u) bw.putRevBits(sym - 256u, 7);
    else                  bw.putRevBits(192u + (sym - 280u), 8);
}

// compact fast LZ77 + fixed-Huffman zlib compressor
inline std::vector<uint8_t> zlibCompressFast(const uint8_t* src, size_t len) {
    static constexpr uint16_t kLenBase[29] = {
        3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258
    };
    static constexpr uint8_t kLenExtra[29] = {
        0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0
    };
    static constexpr uint16_t kDistBase[30] = {
        1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,
        1025,1537,2049,3073,4097,6145,8193,12289,16385,24577
    };
    static constexpr uint8_t kDistExtra[30] = {
        0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13
    };

    std::vector<uint8_t> out;
    out.reserve(len / 2 + 64);
    out.push_back(0x78u); // zlib CMF (deflate, 32K window)
    out.push_back(0x01u); // zlib FLG (no dict, fastest)

    BitWriter bw{ out };
    bw.putBits(1u, 1); // BFINAL = 1
    bw.putBits(1u, 2); // BTYPE = 01 (fixed Huffman)

    static constexpr uint32_t HASH_SIZE = 1u << 15;
    std::vector<int32_t> head(HASH_SIZE, -1);

    auto hash3 = [&](size_t pos) -> uint32_t {
        uint32_t v = (static_cast<uint32_t>(src[pos]) << 16)
            | (static_cast<uint32_t>(src[pos + 1]) << 8)
            | static_cast<uint32_t>(src[pos + 2]);
        return ((v * 2654435761u) >> 17) & (HASH_SIZE - 1u);
    };

    size_t i = 0;
    while (i < len) {
        size_t bestLen = 0;
        size_t bestDist = 0;
        if (i + 3 <= len) {
            uint32_t h = hash3(i);
            int32_t cand = head[h];
            head[h] = static_cast<int32_t>(i);
            if (cand >= 0 && (i - static_cast<size_t>(cand)) <= 32768u && (i - static_cast<size_t>(cand)) > 0u) {
                size_t dist = i - static_cast<size_t>(cand);
                size_t maxL = std::min<size_t>(258u, len - i);
                size_t m = 0;
                while (m < maxL && src[static_cast<size_t>(cand) + m] == src[i + m]) ++m;
                if (m >= 3) {
                    bestLen = m;
                    bestDist = dist;
                }
            }
        }

        if (bestLen >= 3) {
            uint32_t li = 0;
            while (li < 28u && bestLen >= kLenBase[li + 1]) ++li;
            emitFixedLit(bw, 257u + li);
            if (kLenExtra[li] > 0) bw.putBits(static_cast<uint32_t>(bestLen - kLenBase[li]), kLenExtra[li]);

            uint32_t di = 0;
            while (di < 29u && bestDist >= kDistBase[di + 1]) ++di;
            bw.putRevBits(di, 5);
            if (kDistExtra[di] > 0) bw.putBits(static_cast<uint32_t>(bestDist - kDistBase[di]), kDistExtra[di]);

            size_t endPos = i + bestLen;
            for (size_t k = i + 1; k < endPos && k + 3 <= len; ++k) {
                head[hash3(k)] = static_cast<int32_t>(k);
            }
            i = endPos;
        } else {
            emitFixedLit(bw, src[i]);
            ++i;
        }
    }

    emitFixedLit(bw, 256u); // end-of-block
    bw.flush();
    writeBE32(out, adler32(src, len));
    return out;
}

} // namespace png_detail

inline bool writePngFromRGBA8(const std::string& path, uint32_t width, uint32_t height, const uint8_t* rgba) {
    if (width == 0 || height == 0 || !rgba) return false;

    // apply PNG Sub filter (filter type 1) on RGB channels for strong lossless compression
    const size_t stride = static_cast<size_t>(width) * 3u + 1u;
    std::vector<uint8_t> raw(stride * height);
    for (uint32_t y = 0; y < height; ++y) {
        uint8_t* dst = raw.data() + static_cast<size_t>(y) * stride;
        const uint8_t* src = rgba + static_cast<size_t>(y) * width * 4u;
        dst[0] = 1u; // Sub filter
        uint8_t pr = 0, pg = 0, pb = 0;
        for (uint32_t x = 0; x < width; ++x) {
            uint8_t r = src[x * 4u + 0u];
            uint8_t g = src[x * 4u + 1u];
            uint8_t b = src[x * 4u + 2u];
            dst[1u + x * 3u + 0u] = static_cast<uint8_t>(r - pr);
            dst[1u + x * 3u + 1u] = static_cast<uint8_t>(g - pg);
            dst[1u + x * 3u + 2u] = static_cast<uint8_t>(b - pb);
            pr = r; pg = g; pb = b;
        }
    }

    std::vector<uint8_t> zdat = png_detail::zlibCompressFast(raw.data(), raw.size());

    std::vector<uint8_t> png;
    png.reserve(zdat.size() + 128);
    static constexpr uint8_t kSig[8] = { 137, 80, 78, 71, 13, 10, 26, 10 };
    png.insert(png.end(), kSig, kSig + 8);

    std::vector<uint8_t> ihdr;
    png_detail::writeBE32(ihdr, width);
    png_detail::writeBE32(ihdr, height);
    ihdr.push_back(8u); // bit depth
    ihdr.push_back(2u); // RGB
    ihdr.push_back(0u); // deflate
    ihdr.push_back(0u); // adaptive filter
    ihdr.push_back(0u); // no interlace
    png_detail::writeChunk(png, "IHDR", ihdr.data(), ihdr.size());
    png_detail::writeChunk(png, "IDAT", zdat.data(), zdat.size());
    png_detail::writeChunk(png, "IEND", nullptr, 0);

    std::ofstream f(path, std::ios::binary);
    if (!f) return false;
    f.write(reinterpret_cast<const char*>(png.data()), static_cast<std::streamsize>(png.size()));
    return static_cast<bool>(f);
}
