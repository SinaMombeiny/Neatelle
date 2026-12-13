#include "Crypto.hpp"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <random>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#endif

namespace NeatelleCrypto {
namespace {

constexpr char kMagic[4] = {'N', 'T', 'L', '1'};
constexpr size_t kNonceSize = 12;
constexpr size_t kTagSize = 16;
constexpr size_t kHeaderSize = 4 + kNonceSize;

inline uint32_t load32LE(const uint8_t *p) {
    return static_cast<uint32_t>(p[0])
         | (static_cast<uint32_t>(p[1]) << 8)
         | (static_cast<uint32_t>(p[2]) << 16)
         | (static_cast<uint32_t>(p[3]) << 24);
}

inline void store32LE(uint8_t *p, uint32_t v) {
    p[0] = static_cast<uint8_t>(v & 0xff);
    p[1] = static_cast<uint8_t>((v >> 8) & 0xff);
    p[2] = static_cast<uint8_t>((v >> 16) & 0xff);
    p[3] = static_cast<uint8_t>((v >> 24) & 0xff);
}

inline void store64LE(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; ++i) {
        p[i] = static_cast<uint8_t>((v >> (8 * i)) & 0xff);
    }
}

inline uint32_t rotl32(uint32_t v, int n) {
    return (v << n) | (v >> (32 - n));
}

inline void quarterRound(uint32_t &a, uint32_t &b, uint32_t &c, uint32_t &d) {
    a += b; d ^= a; d = rotl32(d, 16);
    c += d; b ^= c; b = rotl32(b, 12);
    a += b; d ^= a; d = rotl32(d, 8);
    c += d; b ^= c; b = rotl32(b, 7);
}

std::array<uint8_t, 64> chacha20Block(const Key &key, uint32_t counter, const uint8_t nonce[12]) {
    uint32_t state[16] = {
        0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
        load32LE(key.data() + 0),  load32LE(key.data() + 4),
        load32LE(key.data() + 8),  load32LE(key.data() + 12),
        load32LE(key.data() + 16), load32LE(key.data() + 20),
        load32LE(key.data() + 24), load32LE(key.data() + 28),
        counter,
        load32LE(nonce + 0), load32LE(nonce + 4), load32LE(nonce + 8)
    };

    uint32_t working[16];
    std::memcpy(working, state, sizeof(state));

    for (int i = 0; i < 10; ++i) {
        quarterRound(working[0], working[4], working[8],  working[12]);
        quarterRound(working[1], working[5], working[9],  working[13]);
        quarterRound(working[2], working[6], working[10], working[14]);
        quarterRound(working[3], working[7], working[11], working[15]);
        quarterRound(working[0], working[5], working[10], working[15]);
        quarterRound(working[1], working[6], working[11], working[12]);
        quarterRound(working[2], working[7], working[8],  working[13]);
        quarterRound(working[3], working[4], working[9],  working[14]);
    }

    std::array<uint8_t, 64> out{};
    for (int i = 0; i < 16; ++i) {
        store32LE(out.data() + i * 4, working[i] + state[i]);
    }
    return out;
}

void chacha20Xor(const Key &key, uint32_t counter, const uint8_t nonce[12],
                 const uint8_t *in, uint8_t *out, size_t len) {
    size_t offset = 0;
    while (offset < len) {
        const auto block = chacha20Block(key, counter++, nonce);
        const size_t chunk = std::min<size_t>(64, len - offset);
        for (size_t i = 0; i < chunk; ++i) {
            out[offset + i] = in[offset + i] ^ block[i];
        }
        offset += chunk;
    }
}

struct Poly1305 {
    uint32_t r[5]{};
    uint32_t h[5]{};
    uint32_t pad[4]{};
    uint8_t buffer[16]{};
    size_t leftover = 0;

    explicit Poly1305(const uint8_t key[32]) {
        r[0] = (load32LE(key + 0)) & 0x3ffffff;
        r[1] = (load32LE(key + 3) >> 2) & 0x3ffff03;
        r[2] = (load32LE(key + 6) >> 4) & 0x3ffc0ff;
        r[3] = (load32LE(key + 9) >> 6) & 0x3f03fff;
        r[4] = (load32LE(key + 12) >> 8) & 0x00fffff;

        pad[0] = load32LE(key + 16);
        pad[1] = load32LE(key + 20);
        pad[2] = load32LE(key + 24);
        pad[3] = load32LE(key + 28);
    }

    void blocks(const uint8_t *m, size_t bytes, bool finalBlock) {
        const uint32_t hibit = finalBlock ? 0 : (1U << 24);
        const uint32_t r0 = r[0], r1 = r[1], r2 = r[2], r3 = r[3], r4 = r[4];
        const uint32_t s1 = r1 * 5, s2 = r2 * 5, s3 = r3 * 5, s4 = r4 * 5;
        uint32_t h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3], h4 = h[4];

        while (bytes >= 16) {
            h0 += (load32LE(m + 0)) & 0x3ffffff;
            h1 += (load32LE(m + 3) >> 2) & 0x3ffffff;
            h2 += (load32LE(m + 6) >> 4) & 0x3ffffff;
            h3 += (load32LE(m + 9) >> 6) & 0x3ffffff;
            h4 += (load32LE(m + 12) >> 8) | hibit;

            const uint64_t d0 = uint64_t(h0) * r0 + uint64_t(h1) * s4 + uint64_t(h2) * s3 + uint64_t(h3) * s2 + uint64_t(h4) * s1;
            const uint64_t d1 = uint64_t(h0) * r1 + uint64_t(h1) * r0 + uint64_t(h2) * s4 + uint64_t(h3) * s3 + uint64_t(h4) * s2;
            const uint64_t d2 = uint64_t(h0) * r2 + uint64_t(h1) * r1 + uint64_t(h2) * r0 + uint64_t(h3) * s4 + uint64_t(h4) * s3;
            const uint64_t d3 = uint64_t(h0) * r3 + uint64_t(h1) * r2 + uint64_t(h2) * r1 + uint64_t(h3) * r0 + uint64_t(h4) * s4;
            const uint64_t d4 = uint64_t(h0) * r4 + uint64_t(h1) * r3 + uint64_t(h2) * r2 + uint64_t(h3) * r1 + uint64_t(h4) * r0;

            uint32_t c = static_cast<uint32_t>(d0 >> 26); h0 = static_cast<uint32_t>(d0) & 0x3ffffff;
            const uint64_t t1 = d1 + c; c = static_cast<uint32_t>(t1 >> 26); h1 = static_cast<uint32_t>(t1) & 0x3ffffff;
            const uint64_t t2 = d2 + c; c = static_cast<uint32_t>(t2 >> 26); h2 = static_cast<uint32_t>(t2) & 0x3ffffff;
            const uint64_t t3 = d3 + c; c = static_cast<uint32_t>(t3 >> 26); h3 = static_cast<uint32_t>(t3) & 0x3ffffff;
            const uint64_t t4 = d4 + c; c = static_cast<uint32_t>(t4 >> 26); h4 = static_cast<uint32_t>(t4) & 0x3ffffff;
            h0 += c * 5; c = h0 >> 26; h0 &= 0x3ffffff;
            h1 += c;

            m += 16;
            bytes -= 16;
        }

        h[0] = h0; h[1] = h1; h[2] = h2; h[3] = h3; h[4] = h4;
    }

    void update(const uint8_t *m, size_t bytes) {
        if (leftover > 0) {
            const size_t want = std::min(16 - leftover, bytes);
            std::memcpy(buffer + leftover, m, want);
            bytes -= want;
            m += want;
            leftover += want;
            if (leftover < 16) return;
            blocks(buffer, 16, false);
            leftover = 0;
        }
        if (bytes >= 16) {
            const size_t want = bytes & ~size_t(15);
            blocks(m, want, false);
            m += want;
            bytes -= want;
        }
        if (bytes > 0) {
            std::memcpy(buffer, m, bytes);
            leftover = bytes;
        }
    }

    void finish(uint8_t mac[16]) {
        if (leftover > 0) {
            buffer[leftover++] = 1;
            while (leftover < 16) buffer[leftover++] = 0;
            blocks(buffer, 16, true);
        }

        uint32_t h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3], h4 = h[4];
        uint32_t c = h1 >> 26; h1 &= 0x3ffffff;
        h2 += c; c = h2 >> 26; h2 &= 0x3ffffff;
        h3 += c; c = h3 >> 26; h3 &= 0x3ffffff;
        h4 += c; c = h4 >> 26; h4 &= 0x3ffffff;
        h0 += c * 5; c = h0 >> 26; h0 &= 0x3ffffff;
        h1 += c;

        uint32_t g0 = h0 + 5; c = g0 >> 26; g0 &= 0x3ffffff;
        uint32_t g1 = h1 + c; c = g1 >> 26; g1 &= 0x3ffffff;
        uint32_t g2 = h2 + c; c = g2 >> 26; g2 &= 0x3ffffff;
        uint32_t g3 = h3 + c; c = g3 >> 26; g3 &= 0x3ffffff;
        uint32_t g4 = h4 + c - (1U << 26);

        uint32_t mask = (g4 >> 31) - 1;
        g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask; g4 &= mask;
        mask = ~mask;
        h0 = (h0 & mask) | g0;
        h1 = (h1 & mask) | g1;
        h2 = (h2 & mask) | g2;
        h3 = (h3 & mask) | g3;
        h4 = (h4 & mask) | g4;

        uint32_t f0 = (h0 | (h1 << 26));
        uint32_t f1 = ((h1 >> 6) | (h2 << 20));
        uint32_t f2 = ((h2 >> 12) | (h3 << 14));
        uint32_t f3 = ((h3 >> 18) | (h4 << 8));

        uint64_t f = uint64_t(f0) + pad[0]; f0 = static_cast<uint32_t>(f);
        f = uint64_t(f1) + pad[1] + (f >> 32); f1 = static_cast<uint32_t>(f);
        f = uint64_t(f2) + pad[2] + (f >> 32); f2 = static_cast<uint32_t>(f);
        f = uint64_t(f3) + pad[3] + (f >> 32); f3 = static_cast<uint32_t>(f);

        store32LE(mac + 0, f0);
        store32LE(mac + 4, f1);
        store32LE(mac + 8, f2);
        store32LE(mac + 12, f3);
    }
};

void computeTag(const Key &key, const uint8_t nonce[12],
                const uint8_t *aad, size_t aadLen,
                const uint8_t *cipher, size_t cipherLen,
                uint8_t tagOut[16]) {
    const auto block0 = chacha20Block(key, 0, nonce);
    Poly1305 poly(block0.data());
    static const uint8_t zeros[16]{};

    if (aadLen > 0) {
        poly.update(aad, aadLen);
        if (aadLen % 16 != 0) poly.update(zeros, 16 - (aadLen % 16));
    }
    if (cipherLen > 0) {
        poly.update(cipher, cipherLen);
        if (cipherLen % 16 != 0) poly.update(zeros, 16 - (cipherLen % 16));
    }
    uint8_t lengths[16];
    store64LE(lengths, static_cast<uint64_t>(aadLen));
    store64LE(lengths + 8, static_cast<uint64_t>(cipherLen));
    poly.update(lengths, 16);
    poly.finish(tagOut);
}

bool randomBytes(uint8_t *out, size_t len) {
#if defined(__APPLE__)
    return SecRandomCopyBytes(kSecRandomDefault, len, out) == errSecSuccess;
#else
    std::random_device rd;
    for (size_t i = 0; i < len; ++i) {
        out[i] = static_cast<uint8_t>(rd() & 0xff);
    }
    return true;
#endif
}

} // namespace

bool isEncryptedEnvelope(const std::string &data) {
    return data.size() >= kHeaderSize + kTagSize &&
           std::memcmp(data.data(), kMagic, sizeof(kMagic)) == 0;
}

std::optional<std::string> encrypt(const std::string &plaintext, const Key &key) {
    uint8_t nonce[kNonceSize];
    if (!randomBytes(nonce, kNonceSize)) return std::nullopt;

    std::string out(kHeaderSize + plaintext.size() + kTagSize, '\0');
    std::memcpy(out.data(), kMagic, sizeof(kMagic));
    std::memcpy(out.data() + 4, nonce, kNonceSize);

    auto *cipherPtr = reinterpret_cast<uint8_t *>(out.data() + kHeaderSize);
    chacha20Xor(key, 1, nonce,
                reinterpret_cast<const uint8_t *>(plaintext.data()),
                cipherPtr, plaintext.size());

    auto *tagPtr = reinterpret_cast<uint8_t *>(out.data() + kHeaderSize + plaintext.size());
    computeTag(key, nonce,
               reinterpret_cast<const uint8_t *>(kMagic), sizeof(kMagic),
               cipherPtr, plaintext.size(), tagPtr);
    return out;
}

std::optional<std::string> decrypt(const std::string &envelope, const Key &key) {
    if (!isEncryptedEnvelope(envelope)) return std::nullopt;

    const auto *nonce = reinterpret_cast<const uint8_t *>(envelope.data() + 4);
    const size_t cipherLen = envelope.size() - kHeaderSize - kTagSize;
    const auto *cipherPtr = reinterpret_cast<const uint8_t *>(envelope.data() + kHeaderSize);
    const auto *tagPtr = reinterpret_cast<const uint8_t *>(envelope.data() + kHeaderSize + cipherLen);

    uint8_t expectedTag[kTagSize];
    computeTag(key, nonce,
               reinterpret_cast<const uint8_t *>(kMagic), sizeof(kMagic),
               cipherPtr, cipherLen, expectedTag);

    uint8_t diff = 0;
    for (size_t i = 0; i < kTagSize; ++i) {
        diff |= static_cast<uint8_t>(tagPtr[i] ^ expectedTag[i]);
    }
    if (diff != 0) return std::nullopt;

    std::string plaintext(cipherLen, '\0');
    chacha20Xor(key, 1, nonce, cipherPtr,
                reinterpret_cast<uint8_t *>(plaintext.data()), cipherLen);
    return plaintext;
}

std::optional<Key> loadOrCreateMasterKey() {
#if defined(__APPLE__)
    static constexpr char kService[] = "com.sinamombeiny.snote";
    static constexpr char kAccount[] = "notes-encryption-key-v1";

    CFStringRef service = CFStringCreateWithCString(kCFAllocatorDefault, kService, kCFStringEncodingUTF8);
    CFStringRef account = CFStringCreateWithCString(kCFAllocatorDefault, kAccount, kCFStringEncodingUTF8);
    if (!service || !account) {
        if (service) CFRelease(service);
        if (account) CFRelease(account);
        return std::nullopt;
    }

    const void *queryKeys[] = {
        kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnData, kSecMatchLimit
    };
    const void *queryValues[] = {
        kSecClassGenericPassword, service, account, kCFBooleanTrue, kSecMatchLimitOne
    };
    CFDictionaryRef query = CFDictionaryCreate(
        kCFAllocatorDefault, queryKeys, queryValues, 5,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    CFTypeRef result = nullptr;
    OSStatus status = SecItemCopyMatching(query, &result);
    CFRelease(query);

    if (status == errSecSuccess && result != nullptr) {
        Key key{};
        bool valid = false;
        if (CFGetTypeID(result) == CFDataGetTypeID()) {
            auto data = static_cast<CFDataRef>(result);
            if (CFDataGetLength(data) == 32) {
                std::memcpy(key.data(), CFDataGetBytePtr(data), 32);
                valid = true;
            }
        }
        CFRelease(result);
        CFRelease(service);
        CFRelease(account);
        if (valid) return key;
        return std::nullopt;
    }
    if (result != nullptr) CFRelease(result);

    if (status != errSecItemNotFound) {
        CFRelease(service);
        CFRelease(account);
        return std::nullopt;
    }

    Key newKey{};
    if (!randomBytes(newKey.data(), newKey.size())) {
        CFRelease(service);
        CFRelease(account);
        return std::nullopt;
    }

    CFDataRef keyData = CFDataCreate(kCFAllocatorDefault, newKey.data(), 32);
    if (!keyData) {
        CFRelease(service);
        CFRelease(account);
        return std::nullopt;
    }

    const void *addKeys[] = {
        kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData, kSecAttrAccessible
    };
    const void *addValues[] = {
        kSecClassGenericPassword, service, account, keyData, kSecAttrAccessibleAfterFirstUnlock
    };
    CFDictionaryRef addDict = CFDictionaryCreate(
        kCFAllocatorDefault, addKeys, addValues, 5,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    OSStatus addStatus = SecItemAdd(addDict, nullptr);
    CFRelease(addDict);
    CFRelease(keyData);
    CFRelease(service);
    CFRelease(account);

    if (addStatus == errSecSuccess) {
        return newKey;
    }
    return std::nullopt;
#else
    return std::nullopt;
#endif
}

} // namespace NeatelleCrypto
