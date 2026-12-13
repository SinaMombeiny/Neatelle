#ifndef NEATELLE_CRYPTO_HPP
#define NEATELLE_CRYPTO_HPP

#include <array>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace NeatelleCrypto {

using Key = std::array<uint8_t, 32>;

bool isEncryptedEnvelope(const std::string &data);
std::optional<std::string> encrypt(const std::string &plaintext, const Key &key);
std::optional<std::string> decrypt(const std::string &envelope, const Key &key);
std::optional<Key> loadOrCreateMasterKey();

} // namespace NeatelleCrypto

#endif
