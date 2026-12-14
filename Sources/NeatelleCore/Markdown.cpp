#include "NeatelleCore.hpp"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace NeatelleCore {
namespace {

struct Span {
    std::int64_t start{};
    std::int64_t length{};
    std::string kind;
    std::string value;
};

struct ParsedMarkdown {
    std::string text;
    std::vector<Span> spans;
};

std::int64_t utf16Length(std::string_view value) {
    std::int64_t length = 0;
    for (std::size_t i = 0; i < value.size();) {
        const auto c = static_cast<unsigned char>(value[i]);
        std::uint32_t point = c;
        std::size_t width = 1;
        if ((c & 0xe0) == 0xc0 && i + 1 < value.size()) {
            point = ((c & 0x1f) << 6) | (static_cast<unsigned char>(value[i + 1]) & 0x3f);
            width = 2;
        } else if ((c & 0xf0) == 0xe0 && i + 2 < value.size()) {
            point = ((c & 0x0f) << 12) | ((static_cast<unsigned char>(value[i + 1]) & 0x3f) << 6) |
                    (static_cast<unsigned char>(value[i + 2]) & 0x3f);
            width = 3;
        } else if ((c & 0xf8) == 0xf0 && i + 3 < value.size()) {
            point = ((c & 0x07) << 18) | ((static_cast<unsigned char>(value[i + 1]) & 0x3f) << 12) |
                    ((static_cast<unsigned char>(value[i + 2]) & 0x3f) << 6) |
                    (static_cast<unsigned char>(value[i + 3]) & 0x3f);
            width = 4;
        }
        length += point > 0xffff ? 2 : 1;
        i += width;
    }
    return length;
}

std::size_t byteOffset(std::string_view value, std::int64_t target) {
    if (target <= 0) return 0;
    std::int64_t count = 0;
    for (std::size_t i = 0; i < value.size();) {
        if (count >= target) return i;
        const auto c = static_cast<unsigned char>(value[i]);
        std::size_t width = c < 0x80 ? 1 : ((c & 0xe0) == 0xc0 ? 2 : ((c & 0xf0) == 0xe0 ? 3 : 4));
        width = std::min(width, value.size() - i);
        const std::uint32_t point = width == 4 ? 0x10000 : 0;
        count += point ? 2 : 1;
        i += width;
    }
    return value.size();
}

std::string jsonEscape(std::string_view value) {
    std::string result;
    result.reserve(value.size() + 8);
    for (unsigned char c : value) {
        switch (c) {
        case '"': result += "\\\""; break;
        case '\\': result += "\\\\"; break;
        case '\n': result += "\\n"; break;
        case '\r': result += "\\r"; break;
        case '\t': result += "\\t"; break;
        default:
            if (c < 0x20) {
                constexpr char digits[] = "0123456789abcdef";
                result += "\\u00";
                result += digits[c >> 4];
                result += digits[c & 0xf];
            } else result += static_cast<char>(c);
        }
    }
    return result;
}

void appendUTF8(std::string &output, std::uint32_t point) {
    if (point < 0x80) output += static_cast<char>(point);
    else if (point < 0x800) {
        output += static_cast<char>(0xc0 | (point >> 6));
        output += static_cast<char>(0x80 | (point & 0x3f));
    } else if (point < 0x10000) {
        output += static_cast<char>(0xe0 | (point >> 12));
        output += static_cast<char>(0x80 | ((point >> 6) & 0x3f));
        output += static_cast<char>(0x80 | (point & 0x3f));
    } else {
        output += static_cast<char>(0xf0 | (point >> 18));
        output += static_cast<char>(0x80 | ((point >> 12) & 0x3f));
        output += static_cast<char>(0x80 | ((point >> 6) & 0x3f));
        output += static_cast<char>(0x80 | (point & 0x3f));
    }
}

void appendSpan(std::vector<Span> &spans, std::int64_t start, std::int64_t length,
                std::string kind, std::string value = {}) {
    if (length <= 0) return;
    if (!spans.empty() && spans.back().kind == kind && spans.back().value == value &&
        spans.back().start + spans.back().length == start) {
        spans.back().length += length;
    } else spans.push_back({start, length, std::move(kind), std::move(value)});
}

void appendPlain(ParsedMarkdown &result, std::string_view value) {
    result.text.append(value);
}

void parseInlineLine(std::string_view input, ParsedMarkdown &result) {
    std::size_t cursor = 0;
    while (cursor < input.size()) {
        const auto bold = input.find("**", cursor);
        const auto strike = input.find("~~", cursor);
        const auto underline = input.find("<u>", cursor);
        const auto code = input.find('`', cursor);
        const auto link = input.find('[', cursor);
        const auto italic = input.find('*', cursor);

        std::size_t next = input.size();
        for (const auto pos : {bold, strike, underline, code, link, italic}) {
            if (pos != std::string_view::npos && pos < next) next = pos;
        }
        if (next > cursor) appendPlain(result, input.substr(cursor, next - cursor));
        if (next == input.size()) break;

        if (next == bold && bold + 2 < input.size() && input[bold + 2] == '*') {
            const auto close = input.find("***", bold + 3);
            if (close != std::string_view::npos && close > bold + 3) {
                const auto value = input.substr(bold + 3, close - bold - 3);
                const auto start = utf16Length(result.text);
                parseInlineLine(value, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "bold");
                appendSpan(result.spans, start, len, "italic");
                cursor = close + 3;
                continue;
            }
        }

        if (next == bold) {
            auto close = input.find("**", bold + 2);
            if (close != std::string_view::npos && close + 2 < input.size() && input[close + 2] == '*') {
                ++close;
            }
            if (close != std::string_view::npos && close > bold + 2) {
                const auto value = input.substr(bold + 2, close - bold - 2);
                const auto start = utf16Length(result.text);
                parseInlineLine(value, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "bold");
                cursor = close + 2;
                continue;
            }
        }

        if (next == strike) {
            const auto close = input.find("~~", strike + 2);
            if (close != std::string_view::npos && close > strike + 2) {
                const auto value = input.substr(strike + 2, close - strike - 2);
                const auto start = utf16Length(result.text);
                parseInlineLine(value, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "strike");
                cursor = close + 2;
                continue;
            }
        }

        if (next == underline) {
            const auto close = input.find("</u>", underline + 3);
            if (close != std::string_view::npos && close > underline + 3) {
                const auto value = input.substr(underline + 3, close - underline - 3);
                const auto start = utf16Length(result.text);
                parseInlineLine(value, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "underline");
                cursor = close + 4;
                continue;
            }
        }

        if (next == code && (next + 2 >= input.size() || input.substr(next, 3) != "```")) {
            const auto close = input.find('`', code + 1);
            if (close != std::string_view::npos && close > code + 1) {
                const auto value = input.substr(code + 1, close - code - 1);
                const auto start = utf16Length(result.text);
                appendPlain(result, value);
                appendSpan(result.spans, start, utf16Length(value), "inlineCode");
                cursor = close + 1;
                continue;
            }
        }

        if (next == link) {
            const auto closeLabel = input.find("](", link + 1);
            const auto closeURL = closeLabel == std::string_view::npos ? std::string_view::npos : input.find(')', closeLabel + 2);
            if (closeLabel != std::string_view::npos && closeURL != std::string_view::npos && closeLabel > link + 1) {
                const auto label = input.substr(link + 1, closeLabel - link - 1);
                const auto destination = input.substr(closeLabel + 2, closeURL - closeLabel - 2);
                const auto start = utf16Length(result.text);
                parseInlineLine(label, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "link", std::string(destination));
                cursor = closeURL + 1;
                continue;
            }
        }

        if (next == italic && (italic + 1 >= input.size() || input[italic + 1] != '*')) {
            const auto close = input.find('*', italic + 1);
            if (close != std::string_view::npos && close > italic + 1 &&
                (close + 1 >= input.size() || input[close + 1] != '*')) {
                const auto value = input.substr(italic + 1, close - italic - 1);
                const auto start = utf16Length(result.text);
                parseInlineLine(value, result);
                const auto len = utf16Length(result.text) - start;
                appendSpan(result.spans, start, len, "italic");
                cursor = close + 1;
                continue;
            }
        }

        appendPlain(result, input.substr(next, 1));
        cursor = next + 1;
    }
}

void parseInline(std::string_view input, ParsedMarkdown &result) {
    std::size_t lineStart = 0;
    while (lineStart < input.size()) {
        const auto nl = input.find('\n', lineStart);
        const auto lineEnd = nl == std::string_view::npos ? input.size() : nl;
        std::string_view line = input.substr(lineStart, lineEnd - lineStart);

        std::string blockKind;
        std::size_t prefixLen = 0;
        if (line.starts_with("### ")) { blockKind = "h3"; prefixLen = 4; }
        else if (line.starts_with("## ")) { blockKind = "h2"; prefixLen = 3; }
        else if (line.starts_with("# ")) { blockKind = "h1"; prefixLen = 2; }

        const auto spanStart = utf16Length(result.text);
        if (!blockKind.empty() && line.size() > prefixLen) {
            parseInlineLine(line.substr(prefixLen), result);
            const auto spanLen = utf16Length(result.text) - spanStart;
            if (spanLen > 0) appendSpan(result.spans, spanStart, spanLen, blockKind);
        } else {
            parseInlineLine(line, result);
        }

        if (nl != std::string_view::npos) appendPlain(result, "\n");
        lineStart = lineEnd + 1;
    }
}

ParsedMarkdown parseMarkdown(std::string_view markdown) {
    ParsedMarkdown result;
    std::size_t cursor = 0;
    while (cursor < markdown.size()) {
        std::size_t opening = markdown.find("```", cursor);
        while (opening != std::string_view::npos && opening != 0 && markdown[opening - 1] != '\n')
            opening = markdown.find("```", opening + 3);
        if (opening == std::string_view::npos) {
            parseInline(markdown.substr(cursor), result);
            break;
        }
        parseInline(markdown.substr(cursor, opening - cursor), result);
        const auto languageEnd = markdown.find('\n', opening + 3);
        if (languageEnd == std::string_view::npos) {
            parseInline(markdown.substr(opening), result);
            break;
        }
        auto language = markdown.substr(opening + 3, languageEnd - opening - 3);
        while (!language.empty() && (language.back() == ' ' || language.back() == '\t')) language.remove_suffix(1);
        std::size_t closing = markdown.find("\n```", languageEnd + 1);
        while (closing != std::string_view::npos) {
            const auto lineEnd = markdown.find('\n', closing + 4);
            const auto suffixEnd = lineEnd == std::string_view::npos ? markdown.size() : lineEnd;
            bool valid = true;
            for (std::size_t i = closing + 4; i < suffixEnd; ++i)
                if (markdown[i] != ' ' && markdown[i] != '\t' && markdown[i] != '\r') valid = false;
            if (valid) break;
            closing = markdown.find("\n```", closing + 4);
        }
        if (closing == std::string_view::npos) {
            parseInline(markdown.substr(opening), result);
            break;
        }
        const std::size_t codeStart = languageEnd + 1;
        const std::size_t codeEnd = closing + 1;
        const auto code = markdown.substr(codeStart, codeEnd - codeStart);
        const auto spanStart = utf16Length(result.text);
        appendPlain(result, code);
        appendSpan(result.spans, spanStart, utf16Length(code), "code",
                   language.empty() ? "text" : std::string(language));
        cursor = closing + 4;
    }
    return result;
}

std::string spansJSON(const std::vector<Span> &spans) {
    std::string json = "[";
    bool first = true;
    for (const auto &span : spans) {
        if (!first) json += ',';
        first = false;
        json += "{\"start\":" + std::to_string(span.start) + ",\"length\":" + std::to_string(span.length) +
                ",\"kind\":\"" + jsonEscape(span.kind) + "\",\"value\":\"" + jsonEscape(span.value) + "\"}";
    }
    return json + "]";
}

std::string parseJSONString(std::string_view json, std::size_t &position) {
    std::string value;
    if (position >= json.size() || json[position] != '"') return value;
    ++position;
    while (position < json.size() && json[position] != '"') {
        char c = json[position++];
        if (c != '\\' || position >= json.size()) { value += c; continue; }
        c = json[position++];
        switch (c) {
        case '"': value += '"'; break;
        case '\\': value += '\\'; break;
        case '/': value += '/'; break;
        case 'n': value += '\n'; break;
        case 'r': value += '\r'; break;
        case 't': value += '\t'; break;
        case 'b': value += '\b'; break;
        case 'f': value += '\f'; break;
        case 'u': {
            const auto readHex = [&](std::size_t offset) -> std::uint32_t {
                if (offset + 4 > json.size()) return 0;
                std::uint32_t point = 0;
                for (std::size_t digit = 0; digit < 4; ++digit) {
                    const char h = json[offset + digit];
                    point <<= 4;
                    if (h >= '0' && h <= '9') point |= static_cast<std::uint32_t>(h - '0');
                    else if (h >= 'a' && h <= 'f') point |= static_cast<std::uint32_t>(h - 'a' + 10);
                    else if (h >= 'A' && h <= 'F') point |= static_cast<std::uint32_t>(h - 'A' + 10);
                }
                return point;
            };
            auto point = readHex(position);
            position = std::min(position + 4, json.size());
            if (point >= 0xd800 && point <= 0xdbff && position + 6 <= json.size() &&
                json[position] == '\\' && json[position + 1] == 'u') {
                const auto low = readHex(position + 2);
                if (low >= 0xdc00 && low <= 0xdfff) {
                    point = 0x10000 + ((point - 0xd800) << 10) + (low - 0xdc00);
                    position += 6;
                }
            }
            appendUTF8(value, point);
            break;
        }
        default: value += c; break;
        }
    }
    if (position < json.size()) ++position;
    return value;
}

std::vector<Span> parseSpans(std::string_view json) {
    std::vector<Span> spans;
    std::size_t position = 0;
    while ((position = json.find('{', position)) != std::string_view::npos) {
        const auto end = json.find('}', position);
        if (end == std::string_view::npos) break;
        const auto object = json.substr(position, end - position + 1);
        Span span;
        for (std::size_t i = 0; i < object.size();) {
            if (object[i] != '"') { ++i; continue; }
            const auto key = parseJSONString(object, i);
            while (i < object.size() && (object[i] == ':' || std::isspace(static_cast<unsigned char>(object[i])))) ++i;
            if (key == "kind" || key == "value") {
                auto parsed = parseJSONString(object, i);
                if (key == "kind") span.kind = std::move(parsed); else span.value = std::move(parsed);
            } else if (key == "start" || key == "length") {
                const auto begin = i;
                while (i < object.size() && (object[i] == '-' || std::isdigit(static_cast<unsigned char>(object[i])))) ++i;
                try {
                    const auto number = std::stoll(std::string(object.substr(begin, i - begin)));
                    if (key == "start") span.start = number; else span.length = number;
                } catch (...) {}
            } else ++i;
        }
        if (span.length > 0 && !span.kind.empty()) spans.push_back(std::move(span));
        position = end + 1;
    }
    std::stable_sort(spans.begin(), spans.end(), [](const Span &a, const Span &b) { return a.start < b.start; });
    return spans;
}

std::string normalizeURL(std::string_view value) {
    while (!value.empty() && std::isspace(static_cast<unsigned char>(value.front()))) value.remove_prefix(1);
    while (!value.empty() && std::isspace(static_cast<unsigned char>(value.back()))) value.remove_suffix(1);
    if (value.empty()) return {};
    std::string encoded;
    encoded.reserve(value.size());
    for (unsigned char c : value) {
        if (c == ' ') encoded += "%20";
        else encoded += static_cast<char>(c);
    }
    const auto colon = encoded.find(':');
    const auto slash = encoded.find('/');
    const auto question = encoded.find('?');
    const auto hash = encoded.find('#');
    const auto delimiter = std::min({slash == std::string_view::npos ? encoded.size() : slash,
                                     question == std::string_view::npos ? encoded.size() : question,
                                     hash == std::string_view::npos ? encoded.size() : hash});
    if (colon != std::string_view::npos && colon < delimiter) return encoded;
    return "https://" + encoded;
}

void replaceSpan(std::vector<Span> &spans, std::int64_t start, std::int64_t length,
                 std::string_view kind, std::string_view value, bool toggle) {
    const auto end = start + length;
    bool allPresent = true;
    std::int64_t covered = start;
    for (const auto &span : spans) {
        if (span.kind != kind || (kind == "link" && span.value != value)) continue;
        const auto overlapStart = std::max(start, span.start);
        const auto overlapEnd = std::min(end, span.start + span.length);
        if (overlapEnd > overlapStart) {
            if (overlapStart > covered) allPresent = false;
            covered = std::max(covered, overlapEnd);
        }
    }
    if (covered < end) allPresent = false;

    std::vector<Span> updated;
    for (const auto &span : spans) {
        if (span.kind != kind || span.start + span.length <= start || span.start >= end) {
            updated.push_back(span);
            continue;
        }
        if (span.start < start) updated.push_back({span.start, start - span.start, span.kind, span.value});
        if (span.start + span.length > end)
            updated.push_back({end, span.start + span.length - end, span.kind, span.value});
    }
    if (!toggle || !allPresent) updated.push_back({start, length, std::string(kind), std::string(value)});
    std::stable_sort(updated.begin(), updated.end(), [](const Span &a, const Span &b) { return a.start < b.start; });
    spans = std::move(updated);
}

std::int64_t codePointWidth(unsigned char c) {
    if (c < 0x80) return 1;
    if ((c & 0xe0) == 0xc0) return 2;
    if ((c & 0xf0) == 0xe0) return 3;
    return 4;
}

} // namespace

const char *markdownParseJSON(const char *markdown) {
    thread_local std::string result;
    const auto parsed = parseMarkdown(markdown ? markdown : "");
    result = "{\"text\":\"" + jsonEscape(parsed.text) + "\",\"spans\":" + spansJSON(parsed.spans) + "}";
    return result.c_str();
}

const char *markdownSerialize(const char *plainText, const char *spansJSONValue) {
    thread_local std::string result;
    const std::string_view plain = plainText ? plainText : "";
    const auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    const auto textLength = utf16Length(plain);
    std::int64_t cursor = 0;
    result.clear();

    auto isHeadingKind = [](const std::string &k) {
        return k == "h1" || k == "h2" || k == "h3";
    };

    while (cursor < textLength) {
        for (const auto &span : spans) {
            if (isHeadingKind(span.kind) && span.start == cursor) {
                if (span.kind == "h1") result += "# ";
                else if (span.kind == "h2") result += "## ";
                else if (span.kind == "h3") result += "### ";
                break;
            }
        }

        const Span *codeBlock = nullptr;
        for (const auto &span : spans) {
            if (span.kind == "code" && span.start <= cursor && cursor < span.start + span.length) {
                codeBlock = &span;
                break;
            }
        }
        if (codeBlock) {
            const auto begin = byteOffset(plain, cursor);
            const auto endIndex = std::min(textLength, codeBlock->start + codeBlock->length);
            const auto end = byteOffset(plain, endIndex);
            const std::string value(plain.substr(begin, end - begin));
            result += "```" + (codeBlock->value == "text" ? "" : codeBlock->value) + "\n" + value;
            if (value.empty() || value.back() != '\n') result += '\n';
            result += "```";
            cursor = endIndex;
            continue;
        }

        std::int64_t next = textLength;
        for (const auto &span : spans) {
            if (isHeadingKind(span.kind)) continue;
            if (span.start > cursor) next = std::min(next, span.start);
            if (span.start <= cursor && cursor < span.start + span.length) {
                next = std::min(next, span.start + span.length);
            }
        }
        next = std::min(next, textLength);

        const Span *linkSpan = nullptr;
        bool hasBold = false, hasItalic = false, hasStrike = false, hasUnderline = false, hasInlineCode = false;
        for (const auto &span : spans) {
            if (isHeadingKind(span.kind) || span.kind == "code") continue;
            if (span.start <= cursor && next <= span.start + span.length) {
                if (span.kind == "link") linkSpan = &span;
                else if (span.kind == "bold") hasBold = true;
                else if (span.kind == "italic") hasItalic = true;
                else if (span.kind == "strike") hasStrike = true;
                else if (span.kind == "underline") hasUnderline = true;
                else if (span.kind == "inlineCode") hasInlineCode = true;
            }
        }

        const auto begin = byteOffset(plain, cursor);
        const auto end = byteOffset(plain, next);
        std::string segment(plain.substr(begin, end - begin));
        if (hasInlineCode) segment = "`" + segment + "`";
        if (hasUnderline) segment = "<u>" + segment + "</u>";
        if (hasStrike) segment = "~~" + segment + "~~";
        if (hasItalic) segment = "*" + segment + "*";
        if (hasBold) segment = "**" + segment + "**";
        if (linkSpan) segment = "[" + segment + "](" + linkSpan->value + ")";
        result += segment;
        cursor = next;
    }
    return result.c_str();
}

const char *markdownToggleBold(const char *spansJSONValue, std::int64_t location, std::int64_t length) {
    return markdownToggleSpan(spansJSONValue, location, length, "bold");
}

const char *markdownToggleSpan(const char *spansJSONValue, std::int64_t location, std::int64_t length,
                               const char *kindValue) {
    thread_local std::string result;
    auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    const std::string_view kind = kindValue ? kindValue : "";
    if (location >= 0 && length > 0 && !kind.empty()) {
        if (kind == "h1" || kind == "h2" || kind == "h3") {
            for (const auto *other : {"h1", "h2", "h3"}) {
                if (kind != other) {
                    std::erase_if(spans, [&](const Span &s) {
                        return s.kind == other && !(s.start + s.length <= location || s.start >= location + length);
                    });
                }
            }
        }
        replaceSpan(spans, location, length, kind, "", true);
    }
    result = spansJSON(spans);
    return result.c_str();
}

const char *markdownSetLink(const char *spansJSONValue, std::int64_t location, std::int64_t length,
                            const char *destination) {
    thread_local std::string result;
    auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    if (location >= 0 && length > 0)
        replaceSpan(spans, location, length, "link", normalizeURL(destination ? destination : ""), false);
    result = spansJSON(spans);
    return result.c_str();
}

const char *markdownInsertLink(const char *plainText, const char *spansJSONValue,
                               std::int64_t location, std::int64_t length,
                               const char *labelValue, const char *destinationValue) {
    thread_local std::string result;
    std::string text = plainText ? plainText : "";
    auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    const auto originalLength = utf16Length(text);
    location = std::clamp<std::int64_t>(location, 0, originalLength);
    length = std::clamp<std::int64_t>(length, 0, originalLength - location);
    if (length == 0) {
        std::string label = labelValue && *labelValue ? labelValue : "link text";
        const auto offset = byteOffset(text, location);
        text.insert(offset, label);
        const auto insertedLength = utf16Length(label);
        for (auto &span : spans) {
            if (span.start >= location) span.start += insertedLength;
            else if (span.start + span.length > location) span.length += insertedLength;
        }
        length = insertedLength;
    }
    replaceSpan(spans, location, length, "link", normalizeURL(destinationValue ? destinationValue : ""), false);
    result = "{\"text\":\"" + jsonEscape(text) + "\",\"spans\":" + spansJSON(spans) + "}";
    return result.c_str();
}

const char *markdownRemoveLink(const char *plainText, const char *spansJSONValue,
                               std::int64_t location, std::int64_t length) {
    thread_local std::string result;
    const std::string_view text = plainText ? plainText : "";
    auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    const auto textLength = utf16Length(text);
    location = std::clamp<std::int64_t>(location, 0, textLength);
    length = std::clamp<std::int64_t>(length, 0, textLength - location);
    const auto end = location + length;

    std::vector<Span> updated;
    updated.reserve(spans.size() + 1);
    for (const auto &span : spans) {
        const auto spanEnd = span.start + span.length;
        if (span.kind != "link" || length == 0 || spanEnd <= location || span.start >= end) {
            updated.push_back(span);
            continue;
        }
        if (span.start < location) {
            updated.push_back({span.start, location - span.start, span.kind, span.value});
        }
        if (spanEnd > end) {
            updated.push_back({end, spanEnd - end, span.kind, span.value});
        }
    }

    result = "{\"text\":\"" + jsonEscape(text) + "\",\"spans\":" + spansJSON(updated) + "}";
    return result.c_str();
}

const char *markdownLinkAt(const char *spansJSONValue, std::int64_t location, std::int64_t length) {
    thread_local std::string result;
    result.clear();
    const auto spans = parseSpans(spansJSONValue ? spansJSONValue : "[]");
    const auto probe = length > 0 ? location : std::max<std::int64_t>(0, location - 1);
    for (const auto &span : spans) {
        if (span.kind == "link" && span.start <= probe && probe < span.start + span.length) {
            result = span.value;
            break;
        }
    }
    return result.c_str();
}

const char *markdownWordRangeJSON(const char *plainText, std::int64_t cursor) {
    thread_local std::string result;
    const std::string_view text = plainText ? plainText : "";
    const auto length = utf16Length(text);
    if (text.empty()) { result = "{\"start\":0,\"length\":0}"; return result.c_str(); }
    cursor = std::clamp<std::int64_t>(cursor, 0, length);
    std::size_t position = byteOffset(text, cursor);
    if (position == text.size()) {
        std::size_t previous = position - 1;
        while (previous > 0 && (static_cast<unsigned char>(text[previous]) & 0xc0) == 0x80) --previous;
        position = previous;
    }
    const auto delimiterAt = [&](std::size_t offset) {
        if (offset >= text.size()) return true;
        const auto c = static_cast<unsigned char>(text[offset]);
        return c < 0x80 && (std::isspace(c) || std::ispunct(c));
    };
    if (delimiterAt(position)) { result = "{\"start\":" + std::to_string(cursor) + ",\"length\":0}"; return result.c_str(); }
    std::size_t start = position;
    while (start > 0) {
        std::size_t previous = start - 1;
        while (previous > 0 && (static_cast<unsigned char>(text[previous]) & 0xc0) == 0x80) --previous;
        if (delimiterAt(previous)) break;
        start = previous;
    }
    std::size_t end = position + static_cast<std::size_t>(codePointWidth(static_cast<unsigned char>(text[position])));
    end = std::min(end, text.size());
    while (end < text.size() && !delimiterAt(end))
        end += std::min<std::size_t>(static_cast<std::size_t>(codePointWidth(static_cast<unsigned char>(text[end]))), text.size() - end);
    const auto utf16Start = utf16Length(text.substr(0, start));
    const auto utf16End = utf16Length(text.substr(0, end));
    result = "{\"start\":" + std::to_string(utf16Start) + ",\"length\":" +
             std::to_string(utf16End - utf16Start) + "}";
    return result.c_str();
}

const char *markdownNormalizeURL(const char *value) {
    thread_local std::string result;
    result = normalizeURL(value ? value : "");
    return result.c_str();
}

const char *markdownSyntaxSpansJSON(const char *codeValue, const char *languageValue) {
    thread_local std::string result;
    const std::string_view code = codeValue ? codeValue : "";
    std::string language = languageValue ? languageValue : "";
    std::transform(language.begin(), language.end(), language.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (language.empty() || language == "text" || language == "plain" || language == "plaintext") {
        result = "[]";
        return result.c_str();
    }

    static const std::vector<std::string> pythonKeywords = {
        "and","as","assert","async","await","break","class","continue","def","del","elif","else",
        "except","False","finally","for","from","global","if","import","in","is","lambda","None",
        "nonlocal","not","or","pass","raise","return","True","try","while","with","yield","match","case"
    };
    static const std::vector<std::string> swiftKeywords = {
        "actor","as","async","await","break","case","catch","class","continue","default","defer",
        "do","else","enum","extension","fallthrough","false","fileprivate","for","func","guard",
        "if","import","in","init","inout","internal","is","let","nil","open","operator","private",
        "protocol","public","repeat","return","self","Self","some","any","static","struct","subscript",
        "super","switch","throw","throws","true","try","typealias","var","where","while"
    };
    static const std::vector<std::string> cppKeywords = {
        "alignas","alignof","auto","bool","break","case","catch","char","class","const",
        "constexpr","consteval","continue","default","delete","do","double","else","enum","explicit",
        "extern","false","float","for","friend","goto","if","inline","int","long","mutable",
        "namespace","new","noexcept","nullptr","operator","override","private","protected","public",
        "return","short","signed","sizeof","static","static_cast","std","string","struct",
        "switch","template","this","throw","true","try","typedef","typename","union",
        "unsigned","using","virtual","void","volatile","while"
    };
    static const std::vector<std::string> jsKeywords = {
        "any","as","async","await","boolean","break","case","catch","class","const","continue",
        "debugger","declare","default","delete","do","else","enum","export","extends","false",
        "finally","for","from","function","if","implements","import","in","instanceof","interface",
        "let","new","null","number","of","package","private","protected","public","readonly",
        "return","static","string","super","switch","this","throw","true","try","type","typeof",
        "undefined","var","void","while","with","yield"
    };
    static const std::vector<std::string> goKeywords = {
        "break","case","chan","const","continue","default","defer","else","fallthrough","false",
        "for","func","go","goto","if","import","interface","map","nil","package","range",
        "return","select","struct","switch","true","type","var"
    };
    static const std::vector<std::string> rustKeywords = {
        "as","async","await","break","const","continue","crate","dyn","else","enum","extern",
        "false","fn","for","if","impl","in","let","loop","match","mod","move","mut","pub",
        "ref","return","self","Self","static","struct","super","trait","true","type","unsafe",
        "use","where","while"
    };
    static const std::vector<std::string> javaCSharpKeywords = {
        "abstract","as","async","await","base","bool","boolean","break","byte","case","catch",
        "char","class","const","continue","default","do","double","else","enum","extends",
        "false","final","finally","float","for","foreach","fun","if","implements","import","in",
        "interface","internal","is","long","namespace","new","null","object","override","package",
        "private","protected","public","readonly","return","sealed","short","static","string",
        "struct","super","switch","this","throw","throws","true","try","using","val","var",
        "virtual","void","when","while"
    };
    static const std::vector<std::string> sqlKeywords = {
        "ALL","AND","AS","ASC","BETWEEN","BY","CASE","CREATE","DELETE","DESC","DISTINCT",
        "DROP","ELSE","END","EXISTS","FROM","GROUP","HAVING","IN","INNER","INSERT","INTO",
        "IS","JOIN","LEFT","LIKE","LIMIT","NOT","NULL","ON","OR","ORDER","OUTER","RIGHT",
        "SELECT","SET","TABLE","THEN","UNION","UPDATE","VALUES","WHEN","WHERE"
    };
    static const std::vector<std::string> shellKeywords = {
        "case","do","done","elif","else","esac","export","fi","for","function","if","in",
        "local","return","select","then","until","while","true","false","sudo","echo","exit"
    };
    static const std::vector<std::string> phpKeywords = {
        "abstract","and","array","as","break","callable","case","catch","class","clone","const",
        "continue","declare","default","do","echo","else","elseif","empty","enddeclare","endfor",
        "endforeach","endif","endswitch","endwhile","enum","extends","false","final","finally",
        "fn","for","foreach","function","global","if","implements","include","include_once",
        "instanceof","interface","isset","match","namespace","new","null","or","private",
        "protected","public","readonly","require","require_once","return","static","switch",
        "throw","trait","true","try","unset","use","var","while","xor","yield"
    };
    static const std::vector<std::string> rubyKeywords = {
        "alias","and","begin","break","case","class","def","defined","do","else","elsif","end",
        "ensure","false","for","if","in","module","next","nil","not","or","redo","rescue",
        "retry","return","self","super","then","true","undef","unless","until","when","while",
        "yield","require","include","attr_accessor","attr_reader","attr_writer","puts"
    };
    static const std::vector<std::string> luaKeywords = {
        "and","break","do","else","elseif","end","false","for","function","goto","if","in",
        "local","nil","not","or","repeat","return","then","true","until","while"
    };
    static const std::vector<std::string> dartKeywords = {
        "abstract","as","assert","async","await","break","case","catch","class","const",
        "continue","default","deferred","do","dynamic","else","enum","export","extends",
        "extension","external","factory","false","final","finally","for","if","implements",
        "import","in","interface","is","late","library","mixin","new","null","on","operator",
        "part","required","rethrow","return","sealed","set","show","static","super","switch",
        "sync","this","throw","true","try","typedef","var","void","while","with","yield"
    };
    static const std::vector<std::string> zigKeywords = {
        "addrspace","align","allowzero","and","anyframe","anytype","asm","async","await","break",
        "catch","comptime","const","continue","defer","else","enum","errdefer","error","export",
        "extern","false","fn","for","if","inline","noalias","nosuspend","null","or","orelse",
        "packed","pub","resume","return","struct","suspend","switch","test","threadlocal","true",
        "try","undefined","union","unreachable","var","volatile","while"
    };
    static const std::vector<std::string> elixirKeywords = {
        "after","alias","and","case","catch","cond","def","defmodule","defp","defstruct","do",
        "else","end","false","fn","for","if","import","in","nil","not","or","quote","raise",
        "receive","require","rescue","true","try","unless","unquote","use","when","with"
    };
    static const std::vector<std::string> objcKeywords = {
        "auto","BOOL","break","case","char","Class","const","continue","default","do","double",
        "else","enum","extern","FALSE","float","for","goto","id","if","IMP","inline","int",
        "instancetype","long","nil","Nil","NO","register","return","SEL","self","short","signed",
        "sizeof","static","struct","super","switch","TRUE","typedef","union","unsigned","void",
        "volatile","while","YES"
    };
    static const std::vector<std::string> rKeywords = {
        "break","else","FALSE","for","function","if","in","Inf","NA","NaN","next","NULL",
        "repeat","return","TRUE","while"
    };
    static const std::vector<std::string> perlKeywords = {
        "continue","die","do","else","elsif","for","foreach","given","if","last","local",
        "my","next","our","package","print","return","say","sub","undef","unless","until",
        "use","when","while"
    };
    static const std::vector<std::string> adaKeywords = {
        "abort","abs","abstract","accept","access","aliased","all","and","array","at","begin",
        "body","case","constant","declare","delay","delta","digits","do","else","elsif","end",
        "entry","exception","exit","for","function","generic","goto","if","in","interface","is",
        "limited","loop","mod","new","not","null","of","or","others","out","overriding",
        "package","pragma","private","procedure","protected","raise","range","record","rem",
        "renames","requeue","return","reverse","select","separate","some","subtype","tagged",
        "task","terminate","then","type","until","use","when","while","with","xor"
    };
    static const std::vector<std::string> graphqlKeywords = {
        "directive","enum","extend","false","fragment","implements","input","interface",
        "mutation","null","on","query","scalar","schema","subscription","true","type","union"
    };
    static const std::vector<std::string> dockerKeywords = {
        "ADD","ARG","CMD","COPY","ENTRYPOINT","ENV","EXPOSE","FROM","HEALTHCHECK","LABEL",
        "MAINTAINER","ONBUILD","RUN","SHELL","STOPSIGNAL","USER","VOLUME","WORKDIR"
    };
    static const std::vector<std::string> cmakeKeywords = {
        "add_custom_command","add_custom_target","add_definitions","add_dependencies",
        "add_executable","add_library","add_subdirectory","cmake_minimum_required",
        "elseif","else","endforeach","endfunction","endif","endmacro","endwhile",
        "find_package","foreach","function","if","include","install","list","macro",
        "message","option","project","set","target_include_directories",
        "target_link_libraries","while"
    };
    static const std::vector<std::string> asmKeywords = {
        "add","and","b","bl","br","call","cmp","dec","div","inc","int","je","jmp","jne",
        "lea","ldr","mov","mul","nop","or","pop","push","ret","section","global","str",
        "sub","syscall","xor"
    };
    static const std::vector<std::string> dataKeywords = {"true","false","null","yes","no","on","off"};

    const bool isPython = (language == "python" || language == "python3" || language == "py");
    const bool isSwift = (language == "swift");
    const bool isJS = (language == "javascript" || language == "js" || language == "typescript" || language == "ts");
    const bool isGo = (language == "go");
    const bool isRust = (language == "rust");
    const bool isJavaCS = (language == "java" || language == "kotlin" || language == "csharp" || language == "cs" || language == "c#" || language == "scala" || language == "apex");
    const bool isSQL = (language == "sql");
    const bool isShell = (language == "bash" || language == "sh" || language == "zsh" || language == "shell" || language == "powershell");
    const bool isHTML = (language == "html" || language == "xml");
    const bool isCSS = (language == "css");
    const bool isJSON = (language == "json");
    const bool isYAML = (language == "yaml" || language == "yml");
    const bool isTOML = (language == "toml");
    const bool isMarkdown = (language == "markdown" || language == "md");
    const bool isPHP = (language == "php");
    const bool isRuby = (language == "ruby" || language == "rb");
    const bool isLua = (language == "lua");
    const bool isDart = (language == "dart");
    const bool isZig = (language == "zig");
    const bool isElixir = (language == "elixir");
    const bool isObjC = (language == "objc" || language == "objective-c" || language == "objectivec");
    const bool isR = (language == "r");
    const bool isPerl = (language == "perl");
    const bool isAda = (language == "ada");
    const bool isGraphQL = (language == "graphql");
    const bool isDocker = (language == "dockerfile");
    const bool isCMake = (language == "cmake");
    const bool isApache = (language == "apache");
    const bool isAsm = (language == "asm");

    const bool usesHashComment = isPython || isShell || isRuby || isPerl || isR ||
        isYAML || isTOML || isCMake || isDocker || isElixir || isGraphQL || isApache || isPHP;
    const bool usesDashComment = isSQL || isLua || isAda;
    const bool usesSemicolonComment = isAsm;
    const bool usesSlashComment = !isHTML && !isJSON && !isYAML && !isTOML && !isMarkdown &&
        !isPython && !isShell && !isRuby && !isPerl && !isR && !isCMake && !isDocker &&
        !isElixir && !isGraphQL && !isApache && !isLua && !isAda && !isAsm;

    const auto &keywords = isPython ? pythonKeywords :
                           isSwift ? swiftKeywords :
                           isJS ? jsKeywords :
                           isGo ? goKeywords :
                           isRust ? rustKeywords :
                           isJavaCS ? javaCSharpKeywords :
                           isSQL ? sqlKeywords :
                           isShell ? shellKeywords :
                           isPHP ? phpKeywords :
                           isRuby ? rubyKeywords :
                           isLua ? luaKeywords :
                           isDart ? dartKeywords :
                           isZig ? zigKeywords :
                           isElixir ? elixirKeywords :
                           isObjC ? objcKeywords :
                           isR ? rKeywords :
                           isPerl ? perlKeywords :
                           isAda ? adaKeywords :
                           isGraphQL ? graphqlKeywords :
                           isDocker ? dockerKeywords :
                           isCMake ? cmakeKeywords :
                           isAsm ? asmKeywords :
                           (isJSON || isYAML || isTOML) ? dataKeywords : cppKeywords;

    auto isBuiltinWord = [](std::string_view word) {
        return word == "print" || word == "println" || word == "printf" || word == "len" ||
               word == "range" || word == "String" || word == "Int" || word == "Bool" ||
               word == "Double" || word == "Float" || word == "Array" || word == "Dictionary" ||
               word == "cout" || word == "cin" || word == "endl" || word == "console" ||
               word == "Math" || word == "JSON" || word == "fmt" || word == "Vec" ||
               word == "Option" || word == "Result" || word == "NSString" || word == "NSArray" ||
               word == "NSDictionary" || word == "NSNumber" || word == "NSLog" ||
               word == "Future" || word == "Stream" || word == "Widget" || word == "COUNT" ||
               word == "SUM" || word == "AVG" || word == "MIN" || word == "MAX" ||
               word == "pairs" || word == "ipairs" || word == "table" || word == "math";
    };

    std::vector<Span> spans;
    for (std::size_t i = 0; i < code.size();) {
        const auto c = static_cast<unsigned char>(code[i]);
        const std::size_t start = i;
        std::string kind;

        if (isHTML && code.substr(i).starts_with("<!--")) {
            const auto close = code.find("-->", i + 4);
            i = close == std::string_view::npos ? code.size() : close + 3;
            kind = "comment";
        } else if (usesHashComment && c == '#') {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "comment";
        } else if (usesDashComment && c == '-' && i + 1 < code.size() && code[i + 1] == '-') {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "comment";
        } else if (usesSemicolonComment && c == ';') {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "comment";
        } else if ((usesSlashComment || isCSS) && c == '/' && i + 1 < code.size() && code[i + 1] == '*') {
            const auto close = code.find("*/", i + 2);
            i = close == std::string_view::npos ? code.size() : close + 2;
            kind = "comment";
        } else if (usesSlashComment && c == '/' && i + 1 < code.size() && code[i + 1] == '/') {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "comment";
        } else if (isMarkdown && (i == 0 || code[i - 1] == '\n') && c == '#') {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "keyword";
        } else if (isMarkdown && c == '`') {
            ++i;
            while (i < code.size() && code[i] != '`' && code[i] != '\n') ++i;
            if (i < code.size() && code[i] == '`') ++i;
            kind = "string";
        } else if (isHTML && (c == '<' || c == '>')) {
            ++i;
            if (c == '<') {
                if (i < code.size() && (code[i] == '/' || code[i] == '!')) ++i;
                while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '-' || code[i] == '_')) ++i;
            }
            kind = "keyword";
        } else if (isCSS && c == '#' && i + 1 < code.size() && std::isxdigit(static_cast<unsigned char>(code[i + 1]))) {
            ++i;
            while (i < code.size() && std::isxdigit(static_cast<unsigned char>(code[i]))) ++i;
            kind = "number";
        } else if (c == '"' || c == '\'' || (isJS && c == '`')) {
            const char quote = static_cast<char>(c);
            ++i;
            while (i < code.size()) {
                if (code[i] == '\\' && i + 1 < code.size()) { i += 2; continue; }
                if (code[i++] == quote) break;
            }
            if (isJSON || isYAML) {
                std::size_t probe = i;
                while (probe < code.size() && (code[probe] == ' ' || code[probe] == '\t')) ++probe;
                kind = (probe < code.size() && code[probe] == ':') ? "builtin" : "string";
            } else {
                kind = "string";
            }
        } else if ((isSwift || isPython || isJavaCS || isZig || isObjC || isCSS) && c == '@' &&
                   i + 1 < code.size() && std::isalpha(static_cast<unsigned char>(code[i + 1]))) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            const std::string_view dir = code.substr(start, i - start);
            kind = (isObjC && (dir == "@interface" || dir == "@implementation" || dir == "@end" ||
                               dir == "@property" || dir == "@synthesize" || dir == "@protocol" ||
                               dir == "@selector" || dir == "@class" || dir == "@try" || dir == "@catch"))
                   ? "keyword" : "builtin";
        } else if ((isPHP || isPerl || isShell) && c == '$' &&
                   i + 1 < code.size() && (std::isalpha(static_cast<unsigned char>(code[i + 1])) || code[i + 1] == '_')) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            kind = "builtin";
        } else if ((isRuby || isElixir) && c == ':' &&
                   i + 1 < code.size() && (std::isalpha(static_cast<unsigned char>(code[i + 1])) || code[i + 1] == '_')) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            kind = "builtin";
        } else if ((language == "cpp" || language == "c" || isObjC) && c == '#' &&
                   i + 1 < code.size() && std::isalpha(static_cast<unsigned char>(code[i + 1]))) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            kind = "keyword";
        } else if (std::isdigit(c)) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '.' || code[i] == '%')) ++i;
            kind = "number";
        } else if (std::isalpha(c) || c == '_') {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_' || (isCSS && code[i] == '-'))) ++i;
            const std::string word(code.substr(start, i - start));
            if (isYAML || isTOML || isCSS) {
                std::size_t probe = i;
                while (probe < code.size() && (code[probe] == ' ' || code[probe] == '\t')) ++probe;
                if (probe < code.size() && (code[probe] == ':' || (isTOML && code[probe] == '='))) {
                    kind = "builtin";
                }
            } else if (isHTML) {
                std::size_t probe = i;
                while (probe < code.size() && (code[probe] == ' ' || code[probe] == '\t')) ++probe;
                if (probe < code.size() && code[probe] == '=') {
                    kind = "builtin";
                }
            }
            if (kind.empty()) {
                std::string lookupWord = word;
                if (isSQL || isDocker) {
                    std::transform(lookupWord.begin(), lookupWord.end(), lookupWord.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::toupper(ch)); });
                } else if (isAda || isCMake || isAsm) {
                    std::transform(lookupWord.begin(), lookupWord.end(), lookupWord.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
                }
                if (std::find(keywords.begin(), keywords.end(), lookupWord) != keywords.end()) {
                    kind = "keyword";
                } else if (isBuiltinWord(word) || isBuiltinWord(lookupWord)) {
                    kind = "builtin";
                }
            }
        } else {
            ++i;
        }
        if (!kind.empty()) {
            appendSpan(spans, utf16Length(code.substr(0, start)), utf16Length(code.substr(start, i - start)), kind);
        }
    }
    result = spansJSON(spans);
    return result.c_str();
}

} // namespace NeatelleCore