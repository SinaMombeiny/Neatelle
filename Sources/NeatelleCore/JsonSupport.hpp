#ifndef NEATELLE_JSON_SUPPORT_HPP
#define NEATELLE_JSON_SUPPORT_HPP

// Minimal JSON scalar helpers shared by the storage layer and the updater.
// The app only reads flat, trusted-shaped documents (its own note files and
// the GitHub releases API), so a full JSON parser would be dead weight.

#include <charconv>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>

namespace NeatelleCore::Json {

inline std::string escape(std::string_view value) {
    std::string escaped;
    escaped.reserve(value.size());
    for (unsigned char character : value) {
        switch (character) {
        case '"': escaped += "\\\""; break;
        case '\\': escaped += "\\\\"; break;
        case '\b': escaped += "\\b"; break;
        case '\f': escaped += "\\f"; break;
        case '\n': escaped += "\\n"; break;
        case '\r': escaped += "\\r"; break;
        case '\t': escaped += "\\t"; break;
        default:
            if (character < 0x20) {
                constexpr char hex[] = "0123456789abcdef";
                escaped += "\\u00";
                escaped += hex[character >> 4];
                escaped += hex[character & 0x0f];
            } else {
                escaped += static_cast<char>(character);
            }
        }
    }
    return escaped;
}

inline std::string unescape(std::string_view value) {
    std::string result;
    result.reserve(value.size());
    for (std::size_t index = 0; index < value.size(); ++index) {
        if (value[index] != '\\' || index + 1 >= value.size()) {
            result += value[index];
            continue;
        }
        ++index;
        switch (value[index]) {
        case '"': result += '"'; break;
        case '\\': result += '\\'; break;
        case '/': result += '/'; break;
        case 'b': result += '\b'; break;
        case 'f': result += '\f'; break;
        case 'n': result += '\n'; break;
        case 'r': result += '\r'; break;
        case 't': result += '\t'; break;
        case 'u':
            if (index + 4 < value.size()) {
                unsigned int codepoint = 0;
                const auto *begin = value.data() + index + 1;
                const auto [ptr, ec] = std::from_chars(begin, begin + 4, codepoint, 16);
                if (ec == std::errc{} && ptr == begin + 4) {
                    if (codepoint < 0x80) {
                        result += static_cast<char>(codepoint);
                    } else if (codepoint < 0x800) {
                        result += static_cast<char>(0xc0 | (codepoint >> 6));
                        result += static_cast<char>(0x80 | (codepoint & 0x3f));
                    } else {
                        result += static_cast<char>(0xe0 | (codepoint >> 12));
                        result += static_cast<char>(0x80 | ((codepoint >> 6) & 0x3f));
                        result += static_cast<char>(0x80 | (codepoint & 0x3f));
                    }
                }
                index += 4;
            }
            break;
        default: result += value[index]; break;
        }
    }
    return result;
}

inline std::size_t findKey(std::string_view json, std::string_view key) {
    if (key.size() <= 60) {
        char buf[64];
        buf[0] = '"';
        std::memcpy(buf + 1, key.data(), key.size());
        buf[key.size() + 1] = '"';
        return json.find(std::string_view(buf, key.size() + 2));
    }
    std::string needle;
    needle.reserve(key.size() + 2);
    needle.push_back('"');
    needle.append(key);
    needle.push_back('"');
    return json.find(needle);
}

inline std::string stringValue(std::string_view json, std::string_view key) {
    const std::size_t keyPosition = findKey(json, key);
    if (keyPosition == std::string_view::npos) return {};
    const std::size_t colon = json.find(':', keyPosition + key.size() + 2);
    if (colon == std::string_view::npos) return {};
    const std::size_t openingQuote = json.find('"', colon + 1);
    if (openingQuote == std::string_view::npos) return {};
    std::size_t closingQuote = openingQuote + 1;
    bool escaped = false;
    for (; closingQuote < json.size(); ++closingQuote) {
        if (json[closingQuote] == '\\' && !escaped) {
            escaped = true;
            continue;
        }
        if (json[closingQuote] == '"' && !escaped) break;
        escaped = false;
    }
    if (closingQuote >= json.size()) return {};
    return unescape(json.substr(openingQuote + 1, closingQuote - openingQuote - 1));
}

inline double numberValue(std::string_view json, std::string_view key, double fallback) {
    const std::size_t keyPosition = findKey(json, key);
    if (keyPosition == std::string_view::npos) return fallback;
    const std::size_t colon = json.find(':', keyPosition + key.size() + 2);
    if (colon == std::string_view::npos) return fallback;
    std::size_t start = colon + 1;
    while (start < json.size() &&
           (json[start] == ' ' || json[start] == '\n' || json[start] == '\r' || json[start] == '\t')) {
        ++start;
    }
    std::size_t end = start;
    while (end < json.size() && (end - start) < 63) {
        const char ch = json[end];
        if ((ch >= '0' && ch <= '9') || ch == '-' || ch == '+' || ch == '.' || ch == 'e' || ch == 'E') {
            ++end;
        } else {
            break;
        }
    }
    if (end == start) return fallback;
    char buf[64];
    std::memcpy(buf, json.data() + start, end - start);
    buf[end - start] = '\0';
    char *parsedEnd = nullptr;
    const double value = std::strtod(buf, &parsedEnd);
    if (parsedEnd == buf || !std::isfinite(value)) return fallback;
    return value;
}

} // namespace NeatelleCore::Json

#endif
