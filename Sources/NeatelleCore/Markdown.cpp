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
    std::transform(language.begin(), language.end(), language.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    const std::vector<std::string> python = {"and","as","assert","async","await","break","class","continue","def","del","elif","else","except","False","finally","for","from","global","if","import","in","is","lambda","None","nonlocal","not","or","pass","raise","return","True","try","while","with","yield"};
    const std::vector<std::string> swift = {"actor","async","await","class","defer","enum","extension","func","guard","if","import","let","nil","private","protocol","public","return","self","static","struct","switch","throw","try","var"};
    const std::vector<std::string> cpp = {"auto","bool","break","case","char","class","const","continue","double","else","enum","false","float","for","if","int","long","namespace","new","nullptr","private","public","return","short","signed","sizeof","static","std","string","struct","switch","template","this","throw","true","try","using","void","while"};
    const auto &keywords = language == "python" || language == "python3" || language == "py" ? python :
                           language == "swift" ? swift : cpp;
    std::vector<Span> spans;
    for (std::size_t i = 0; i < code.size();) {
        const auto c = static_cast<unsigned char>(code[i]);
        const std::size_t start = i;
        std::string kind;
        if ((language == "python" && c == '#') || ((language != "python") && c == '/' && i + 1 < code.size() && code[i + 1] == '/')) {
            const auto newline = code.find('\n', i);
            i = newline == std::string_view::npos ? code.size() : newline;
            kind = "comment";
        } else if (c == '"' || c == '\'') {
            const char quote = static_cast<char>(c);
            ++i;
            while (i < code.size()) {
                if (code[i] == '\\' && i + 1 < code.size()) { i += 2; continue; }
                if (code[i++] == quote) break;
            }
            kind = "string";
        } else if (std::isdigit(c)) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '.')) ++i;
            kind = "number";
        } else if (std::isalpha(c) || c == '_') {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            const std::string word(code.substr(start, i - start));
            if (std::find(keywords.begin(), keywords.end(), word) != keywords.end()) kind = "keyword";
            else if (word == "print" || word == "len" || word == "range" || word == "String" || word == "Int" || word == "Bool" || word == "cout" || word == "cin") kind = "builtin";
        } else ++i;
        if (!kind.empty()) appendSpan(spans, utf16Length(code.substr(0, start)), utf16Length(code.substr(start, i - start)), kind);
    }
    result = spansJSON(spans);
    return result.c_str();
}

} // namespace NeatelleCore
