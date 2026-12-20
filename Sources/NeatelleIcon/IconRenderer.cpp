#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

namespace {

// Normalized geometry of the continuous macOS squircle (matched to 1024x1024 reference).
// Half-corner cubic Bezier in top-left quadrant (folded across x=y):
//   P0 = (P, 0) -> P1 = (P - a, 0) -> P2 = (D + b, D - b) -> P3 = (D, D)
// Mean radial error: 0.1758 px at 1024x1024.
constexpr double kRefSize = 1024.0;
constexpr double kCornerP = 355.0 / kRefSize;
constexpr double kCornerA = 132.0 / kRefSize;
constexpr double kCornerB = 71.0 / kRefSize;
constexpr double kCornerD = 77.38 / kRefSize;

// Physically matched glass rim & soft inner glow constants (in 1024x1024 pixel units).
constexpr double kBevelThreshold = 9.55;
constexpr double kBevelTransition = 0.6;

constexpr double kTopBevelAmp = 175.0 / 255.0;
constexpr double kTopBevelDecay = 6.92;
constexpr double kTopInnerAmp = 32.0 / 255.0;
constexpr double kTopInnerDecay = 8.63;

constexpr double kBotBevelAmp = 117.0 / 255.0;
constexpr double kBotBevelDecay = 7.17;
constexpr double kBotInnerAmp = 14.1 / 255.0;
constexpr double kBotInnerDecay = 9.94;

constexpr double kHorizontalFalloff = 1.80;
constexpr double kVerticalPower = 1.50;

struct Point2D {
    double x;
    double y;
};

// Precomputes the top-left 1/8 squircle corner curve (from straight top edge to diagonal x=y).
std::vector<Point2D> buildHalfCornerCurve(double size, int samples = 384) {
    const double P = kCornerP * size;
    const double A = kCornerA * size;
    const double B = kCornerB * size;
    const double D = kCornerD * size;

    std::vector<Point2D> pts;
    pts.reserve(static_cast<size_t>(samples) + 1);
    for (int i = 0; i <= samples; ++i) {
        const double t = static_cast<double>(i) / static_cast<double>(samples);
        const double mt = 1.0 - t;
        const double mt2 = mt * mt;
        const double mt3 = mt2 * mt;
        const double t2 = t * t;
        const double t3 = t2 * t;

        const double x = mt3 * P + 3.0 * mt2 * t * (P - A) + 3.0 * mt * t2 * (D + B) + t3 * D;
        const double y = 3.0 * mt * t2 * (D - B) + t3 * D;
        pts.push_back({x, y});
    }
    return pts;
}

// Adds the exact 8-way symmetric continuous squircle path to a Core Graphics mutable path.
CGMutablePathRef createSquirclePath(double size) {
    const double P = kCornerP * size;
    const double A = kCornerA * size;
    const double B = kCornerB * size;
    const double D = kCornerD * size;
    const double S = size;

    CGMutablePathRef path = CGPathCreateMutable();

    // Start on the top straight edge, moving clockwise in top-down coordinates (or CCW in CG Y-up;
    // the shape is fully symmetric horizontally and vertically).
    CGPathMoveToPoint(path, nullptr, P, 0.0);

    // Top straight edge -> Top-Right corner
    CGPathAddLineToPoint(path, nullptr, S - P, 0.0);
    CGPathAddCurveToPoint(path, nullptr, S - (P - A), 0.0, S - (D + B), D - B, S - D, D);
    CGPathAddCurveToPoint(path, nullptr, S - (D - B), D + B, S, P - A, S, P);

    // Right straight edge -> Bottom-Right corner
    CGPathAddLineToPoint(path, nullptr, S, S - P);
    CGPathAddCurveToPoint(path, nullptr, S, S - (P - A), S - (D - B), S - (D + B), S - D, S - D);
    CGPathAddCurveToPoint(path, nullptr, S - (D + B), S - (D - B), S - (P - A), S, S - P, S);

    // Bottom straight edge -> Bottom-Left corner
    CGPathAddLineToPoint(path, nullptr, P, S);
    CGPathAddCurveToPoint(path, nullptr, P - A, S, D + B, S - (D - B), D, S - D);
    CGPathAddCurveToPoint(path, nullptr, D - B, S - (D + B), 0.0, S - (P - A), 0.0, S - P);

    // Left straight edge -> Top-Left corner
    CGPathAddLineToPoint(path, nullptr, 0.0, P);
    CGPathAddCurveToPoint(path, nullptr, 0.0, P - A, D - B, D + B, D, D);
    CGPathAddCurveToPoint(path, nullptr, D + B, D - B, P - A, 0.0, P, 0.0);

    CGPathCloseSubpath(path);
    return path;
}

double distanceToHalfCorner(double fx, double fy, const std::vector<Point2D> &curve) {
    double bestDistSq = 1e30;
    for (const auto &pt : curve) {
        const double dx = fx - pt.x;
        const double dy = fy - pt.y;
        const double dSq = dx * dx + dy * dy;
        if (dSq < bestDistSq) {
            bestDistSq = dSq;
        }
    }
    return std::sqrt(bestDistSq);
}

inline double clamp01(double v) {
    return std::max(0.0, std::min(1.0, v));
}

// Renders the Neatelle app icon into a Core Graphics bitmap at the exact requested pixel size.
CGImageRef renderIconImage(int size) {
    const double S = static_cast<double>(size);
    const double scale = S / kRefSize;
    const double half = (S - 1.0) * 0.5;
    const double P = kCornerP * S;

    const size_t bytesPerRow = static_cast<size_t>(size) * 4;
    std::vector<uint8_t> pixels(bytesPerRow * static_cast<size_t>(size), 0);

    const std::vector<Point2D> cornerCurve = buildHalfCornerCurve(S, size >= 512 ? 384 : 192);

    // Compute exact distance field in the top-left quadrant (1/4 of pixels) and mirror 4 ways.
    const int halfH = (size + 1) / 2;
    const int halfW = (size + 1) / 2;

    for (int y = 0; y < halfH; ++y) {
        const double dy = static_cast<double>(y);
        const double vTop = clamp01((half - dy) / half);
        const double vWeight = std::pow(vTop, kVerticalPower);

        for (int x = 0; x < halfW; ++x) {
            const double dx = static_cast<double>(x);
            const double u = std::abs((dx - half) / half);
            const double hWeight = std::exp(-kHorizontalFalloff * u * u);
            const double weight = vWeight * hWeight;

            // Fold across diagonal x=y to reuse the 1/8 corner curve.
            const double fx = std::max(dx, dy);
            const double fy = std::min(dx, dy);

            double distPx = (fx >= P) ? fy : distanceToHalfCorner(fx, fy, cornerCurve);
            // Convert distance back to 1024-px reference units for resolution-independent bevel & glow.
            const double d = distPx / scale;

            // Early out to pure black deep inside the icon body.
            double topLum = 0.0;
            double botLum = 0.0;
            if (d < 48.0 && weight > 0.0005) {
                const double bevel = clamp01((kBevelThreshold - d) / kBevelTransition);
                const double inner = 1.0 - bevel;
                const double innerD = std::max(0.0, d - 10.0);

                topLum = weight * (bevel * kTopBevelAmp * std::exp(-d / kTopBevelDecay) +
                                   inner * kTopInnerAmp * std::exp(-innerD / kTopInnerDecay));
                botLum = weight * (bevel * kBotBevelAmp * std::exp(-d / kBotBevelDecay) +
                                   inner * kBotInnerAmp * std::exp(-innerD / kBotInnerDecay));
            }

            const uint8_t topByte = static_cast<uint8_t>(std::lround(clamp01(topLum) * 255.0));
            const uint8_t botByte = static_cast<uint8_t>(std::lround(clamp01(botLum) * 255.0));

            const int mx = size - 1 - x;
            const int my = size - 1 - y;

            auto writePixel = [&](int px, int py, uint8_t v) {
                const size_t idx = static_cast<size_t>(py) * bytesPerRow + static_cast<size_t>(px) * 4;
                pixels[idx + 0] = v;
                pixels[idx + 1] = v;
                pixels[idx + 2] = v;
                pixels[idx + 3] = 255;
            };

            writePixel(x, y, topByte);
            writePixel(mx, y, topByte);
            writePixel(x, my, botByte);
            writePixel(mx, my, botByte);
        }
    }

    // Wrap the raw shaded surface in a CGImage, then clip it to the exact anti-aliased
    // continuous squircle CGPath inside a Core Graphics bitmap context.
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef srcCtx = CGBitmapContextCreate(
        pixels.data(),
        static_cast<size_t>(size),
        static_cast<size_t>(size),
        8,
        bytesPerRow,
        colorSpace,
        static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big)
    );
    CGImageRef surfaceImage = CGBitmapContextCreateImage(srcCtx);
    CGContextRelease(srcCtx);

    CGContextRef outCtx = CGBitmapContextCreate(
        nullptr,
        static_cast<size_t>(size),
        static_cast<size_t>(size),
        8,
        bytesPerRow,
        colorSpace,
        static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big)
    );
    CGContextSetAllowsAntialiasing(outCtx, true);
    CGContextSetShouldAntialias(outCtx, true);
    CGContextSetInterpolationQuality(outCtx, kCGInterpolationHigh);

    const CGRect fullRect = CGRectMake(0.0, 0.0, S, S);
    CGContextClearRect(outCtx, fullRect);

    CGMutablePathRef squirclePath = createSquirclePath(S);
    CGContextAddPath(outCtx, squirclePath);
    CGContextClip(outCtx);
    CGContextDrawImage(outCtx, fullRect, surfaceImage);

    CGImageRef finalImage = CGBitmapContextCreateImage(outCtx);

    CGPathRelease(squirclePath);
    CGImageRelease(surfaceImage);
    CGContextRelease(outCtx);
    CGColorSpaceRelease(colorSpace);

    return finalImage;
}

std::vector<uint8_t> encodePNG(CGImageRef image) {
    std::vector<uint8_t> out;
    CFMutableDataRef data = CFDataCreateMutable(kCFAllocatorDefault, 0);
    if (!data) return out;

    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        data,
        CFSTR("public.png"),
        1,
        nullptr
    );
    if (!dest) {
        CFRelease(data);
        return out;
    }

    CGImageDestinationAddImage(dest, image, nullptr);
    const bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);

    if (ok) {
        const UInt8 *ptr = CFDataGetBytePtr(data);
        const CFIndex len = CFDataGetLength(data);
        out.assign(ptr, ptr + len);
    }
    CFRelease(data);
    return out;
}

bool writeBytesToFile(const std::string &path, const std::vector<uint8_t> &bytes) {
    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    if (!file) return false;
    file.write(reinterpret_cast<const char *>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    return static_cast<bool>(file);
}

void appendBigEndianU32(std::vector<uint8_t> &buf, uint32_t value) {
    buf.push_back(static_cast<uint8_t>((value >> 24) & 0xFF));
    buf.push_back(static_cast<uint8_t>((value >> 16) & 0xFF));
    buf.push_back(static_cast<uint8_t>((value >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>(value & 0xFF));
}

bool writeICNS(const std::string &path) {
    struct ChunkSpec {
        const char type[5];
        int size;
    };

    // Matches the exact macOS ICNS chunk layout of the original Neatelle.icns.
    static constexpr std::array<ChunkSpec, 9> kChunks = {{
        {"icp4", 16},
        {"icp5", 32},
        {"ic11", 32},
        {"ic07", 128},
        {"ic13", 256},
        {"ic08", 256},
        {"ic14", 512},
        {"ic09", 512},
        {"ic10", 1024},
    }};

    // Cache encoded PNGs by pixel dimension so duplicate retina/non-retina slots render once.
    std::vector<std::pair<int, std::vector<uint8_t>>> cache;
    cache.reserve(kChunks.size());
    auto getPNGIndex = [&](int size) -> size_t {
        for (size_t i = 0; i < cache.size(); ++i) {
            if (cache[i].first == size) return i;
        }
        CGImageRef img = renderIconImage(size);
        std::vector<uint8_t> png = encodePNG(img);
        CGImageRelease(img);
        cache.push_back({size, std::move(png)});
        return cache.size() - 1;
    };

    uint32_t totalSize = 8;
    std::vector<std::pair<const char *, size_t>> resolved;
    resolved.reserve(kChunks.size());

    for (const auto &spec : kChunks) {
        const size_t idx = getPNGIndex(spec.size);
        const auto &png = cache[idx].second;
        if (png.empty()) return false;
        totalSize += static_cast<uint32_t>(8 + png.size());
        resolved.push_back({spec.type, idx});
    }

    std::vector<uint8_t> icns;
    icns.reserve(totalSize);
    icns.push_back('i');
    icns.push_back('c');
    icns.push_back('n');
    icns.push_back('s');
    appendBigEndianU32(icns, totalSize);

    for (const auto &[type, idx] : resolved) {
        const auto &png = cache[idx].second;
        icns.push_back(static_cast<uint8_t>(type[0]));
        icns.push_back(static_cast<uint8_t>(type[1]));
        icns.push_back(static_cast<uint8_t>(type[2]));
        icns.push_back(static_cast<uint8_t>(type[3]));
        appendBigEndianU32(icns, static_cast<uint32_t>(8 + png.size()));
        icns.insert(icns.end(), png.begin(), png.end());
    }

    return writeBytesToFile(path, icns);
}

} // namespace

int main(int argc, char **argv) {
    std::string icnsPath;
    std::string pngPath;
    int pngSize = 1024;

    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (arg == "--icns" && i + 1 < argc) {
            icnsPath = argv[++i];
        } else if (arg == "--png" && i + 1 < argc) {
            pngPath = argv[++i];
        } else if (arg == "--size" && i + 1 < argc) {
            pngSize = std::max(16, std::atoi(argv[++i]));
        } else {
            std::fprintf(stderr, "Usage: %s [--icns <output.icns>] [--png <output.png>] [--size <px>]\n", argv[0]);
            return 2;
        }
    }

    if (icnsPath.empty() && pngPath.empty()) {
        std::fprintf(stderr, "Error: specify at least one of --icns or --png\n");
        return 2;
    }

    if (!pngPath.empty()) {
        CGImageRef image = renderIconImage(pngSize);
        if (!image) {
            std::fprintf(stderr, "Error: failed to render PNG image\n");
            return 1;
        }
        const std::vector<uint8_t> png = encodePNG(image);
        CGImageRelease(image);
        if (png.empty() || !writeBytesToFile(pngPath, png)) {
            std::fprintf(stderr, "Error: failed to write PNG to %s\n", pngPath.c_str());
            return 1;
        }
    }

    if (!icnsPath.empty()) {
        if (!writeICNS(icnsPath)) {
            std::fprintf(stderr, "Error: failed to write ICNS to %s\n", icnsPath.c_str());
            return 1;
        }
    }

    return 0;
}
