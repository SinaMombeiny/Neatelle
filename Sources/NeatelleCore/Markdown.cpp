#include "NeatelleCore.hpp"
#include "UnicodeTables.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <charconv>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <mutex>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace NeatelleCore {
namespace {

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

/// Maps UTF-16 offsets to byte offsets for targets that never decrease, so a
/// whole-document pass walks the string once instead of once per lookup.
class ForwardByteOffsets {
public:
    explicit ForwardByteOffsets(std::string_view value) : value_(value) {}

    std::size_t at(std::int64_t target) {
        while (byte_ < value_.size() && units_ < target) {
            const auto c = static_cast<unsigned char>(value_[byte_]);
            std::size_t width = c < 0x80 ? 1 : ((c & 0xe0) == 0xc0 ? 2 : ((c & 0xf0) == 0xe0 ? 3 : 4));
            width = std::min(width, value_.size() - byte_);
            units_ += (width == 4) ? 2 : 1;
            byte_ += width;
        }
        return byte_;
    }

private:
    std::string_view value_;
    std::size_t byte_ = 0;
    std::int64_t units_ = 0;
};

std::size_t byteOffset(std::string_view value, std::int64_t target) {
    return ForwardByteOffsets(value).at(target);
}

/// Parsed output plus its running UTF-16 length; recounting the whole output
/// for every span made parsing quadratic in the note's size.
struct ParseOutput {
    ParsedMarkdown &doc;
    std::int64_t length = 0;

    void append(std::string_view value) {
        doc.text.append(value);
        length += utf16Length(value);
    }
};

void appendSpan(std::vector<Span> &spans, std::int64_t start, std::int64_t length,
                std::string_view kind, std::string_view value = {}) {
    if (length <= 0) return;
    if (!spans.empty() && spans.back().kind == kind && spans.back().value == value &&
        spans.back().start + spans.back().length == start) {
        spans.back().length += length;
    } else {
        spans.push_back({start, length, std::string(kind), std::string(value)});
    }
}

void parseInlineLine(std::string_view input, ParseOutput &result) {
    struct InlineToken {
        enum class Kind { Text, StarDelim, Strike, Underline, Code, Link };
        Kind kind = Kind::Text;
        std::string_view text;
        std::string_view destination;
        std::size_t stars = 0;
        bool canOpen = false;
        bool canClose = false;
        std::vector<bool> openOrder;   // true = bold, false = italic
        std::vector<bool> closeOrder;  // true = bold, false = italic
    };

    std::vector<InlineToken> tokens;
    std::vector<std::size_t> delimIndices;
    std::size_t cursor = 0;
    while (cursor < input.size()) {
        const auto strike = input.find("~~", cursor);
        const auto underline = input.find("<u>", cursor);
        const auto code = input.find('`', cursor);
        const auto link = input.find('[', cursor);
        const auto star = input.find('*', cursor);

        std::size_t next = input.size();
        for (const auto pos : {strike, underline, code, link, star}) {
            if (pos != std::string_view::npos && pos < next) next = pos;
        }
        if (next > cursor) {
            tokens.push_back(InlineToken{InlineToken::Kind::Text, input.substr(cursor, next - cursor)});
        }
        if (next == input.size()) break;

        if (next == star) {
            std::size_t runEnd = star;
            while (runEnd < input.size() && input[runEnd] == '*') ++runEnd;
            auto isWs = [](char ch) {
                return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
            };
            const bool canOpen = (runEnd < input.size() && !isWs(input[runEnd]));
            const bool canClose = (star > 0 && !isWs(input[star - 1]));
            InlineToken delim;
            delim.kind = InlineToken::Kind::StarDelim;
            delim.stars = runEnd - star;
            delim.canOpen = canOpen;
            delim.canClose = canClose;
            delimIndices.push_back(tokens.size());
            tokens.push_back(std::move(delim));
            cursor = runEnd;
            continue;
        }

        if (next == strike) {
            const auto close = input.find("~~", strike + 2);
            if (close != std::string_view::npos && close > strike + 2) {
                tokens.push_back(InlineToken{InlineToken::Kind::Strike, input.substr(strike + 2, close - strike - 2)});
                cursor = close + 2;
                continue;
            }
        }

        if (next == underline) {
            const auto close = input.find("</u>", underline + 3);
            if (close != std::string_view::npos && close > underline + 3) {
                tokens.push_back(InlineToken{InlineToken::Kind::Underline, input.substr(underline + 3, close - underline - 3)});
                cursor = close + 4;
                continue;
            }
        }

        if (next == code && (next + 2 >= input.size() || input.substr(next, 3) != "```")) {
            const auto close = input.find('`', code + 1);
            if (close != std::string_view::npos && close > code + 1) {
                tokens.push_back(InlineToken{InlineToken::Kind::Code, input.substr(code + 1, close - code - 1)});
                cursor = close + 1;
                continue;
            }
        }

        if (next == link) {
            const auto closeLabel = input.find("](", link + 1);
            const auto closeURL = closeLabel == std::string_view::npos ? std::string_view::npos : input.find(')', closeLabel + 2);
            if (closeLabel != std::string_view::npos && closeURL != std::string_view::npos && closeLabel > link + 1) {
                tokens.push_back(InlineToken{
                    InlineToken::Kind::Link,
                    input.substr(link + 1, closeLabel - link - 1),
                    input.substr(closeLabel + 2, closeURL - closeLabel - 2)
                });
                cursor = closeURL + 1;
                continue;
            }
        }

        tokens.push_back(InlineToken{InlineToken::Kind::Text, input.substr(next, 1)});
        cursor = next + 1;
    }

    // Match '*' delimiter runs with flanking rules and a stack so nested/adjacent
    // bold+italic markers (like ***A*B*C*** or **A *B*!** or *A **B**!*) never leak raw '*'.
    if (delimIndices.size() >= 2) {
        std::vector<std::size_t> openStack;
        openStack.reserve(delimIndices.size());
        for (const auto tokenIndex : delimIndices) {
            auto &closer = tokens[tokenIndex];
            while (closer.stars > 0 && closer.canClose && !openStack.empty()) {
                std::size_t chosen = openStack.size();
                // Prefer exact-strength match (2+ with 2+, or 1 with 1) from top of stack.
                for (std::size_t s = openStack.size(); s-- > 0;) {
                    const auto oi = openStack[s];
                    if (oi + 1 == tokenIndex) continue;
                    const auto &op = tokens[oi];
                    if (op.stars == 0) continue;
                    if ((closer.stars >= 2 && op.stars >= 2) || (closer.stars == 1 && op.stars == 1)) {
                        chosen = s;
                        break;
                    }
                }
                if (chosen == openStack.size()) {
                    for (std::size_t s = openStack.size(); s-- > 0;) {
                        const auto oi = openStack[s];
                        if (oi + 1 == tokenIndex) continue;
                        const auto &op = tokens[oi];
                        if (op.stars == 0) continue;
                        // Never let a single '*' steal one star from '**' or vice versa.
                        if (closer.stars == 1 && op.stars == 2) continue;
                        if (closer.stars == 2 && op.stars == 1) continue;
                        chosen = s;
                        break;
                    }
                }
                if (chosen == openStack.size()) break;
                const auto openerTokenIndex = openStack[chosen];
                auto &opener = tokens[openerTokenIndex];
                const bool useBold = opener.stars >= 2 && closer.stars >= 2;
                const std::size_t consume = useBold ? 2 : 1;
                opener.stars -= consume;
                closer.stars -= consume;
                opener.openOrder.push_back(useBold);
                closer.closeOrder.push_back(useBold);
                if (opener.stars == 0) {
                    openStack.erase(openStack.begin() + static_cast<std::ptrdiff_t>(chosen));
                }
            }
            if (closer.stars > 0 && closer.canOpen) {
                openStack.push_back(tokenIndex);
            }
        }
    }

    std::vector<std::int64_t> boldStarts;
    std::vector<std::int64_t> italicStarts;
    for (const auto &token : tokens) {
        switch (token.kind) {
        case InlineToken::Kind::Text:
            result.append(token.text);
            break;
        case InlineToken::Kind::StarDelim: {
            // Close matched emphasis ending at this delimiter.
            for (bool isBold : token.closeOrder) {
                if (isBold && !boldStarts.empty()) {
                    const auto start = boldStarts.back();
                    boldStarts.pop_back();
                    appendSpan(result.doc.spans, start, result.length - start, "bold");
                } else if (!isBold && !italicStarts.empty()) {
                    const auto start = italicStarts.back();
                    italicStarts.pop_back();
                    appendSpan(result.doc.spans, start, result.length - start, "italic");
                }
            }
            // Any unmatched '*' stay as literal text.
            for (std::size_t i = 0; i < token.stars; ++i) {
                result.append("*");
            }
            // Open matched emphasis starting at this delimiter (innermost last).
            for (auto it = token.openOrder.rbegin(); it != token.openOrder.rend(); ++it) {
                if (*it) boldStarts.push_back(result.length);
                else italicStarts.push_back(result.length);
            }
            break;
        }
        case InlineToken::Kind::Strike: {
            const auto start = result.length;
            parseInlineLine(token.text, result);
            appendSpan(result.doc.spans, start, result.length - start, "strike");
            break;
        }
        case InlineToken::Kind::Underline: {
            const auto start = result.length;
            parseInlineLine(token.text, result);
            appendSpan(result.doc.spans, start, result.length - start, "underline");
            break;
        }
        case InlineToken::Kind::Code: {
            const auto start = result.length;
            result.append(token.text);
            appendSpan(result.doc.spans, start, utf16Length(token.text), "inlineCode");
            break;
        }
        case InlineToken::Kind::Link: {
            const auto start = result.length;
            parseInlineLine(token.text, result);
            appendSpan(result.doc.spans, start, result.length - start, "link", std::string(token.destination));
            break;
        }
        }
    }
}

void parseInline(std::string_view input, ParseOutput &result) {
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

        const auto spanStart = result.length;
        if (!blockKind.empty() && line.size() > prefixLen) {
            parseInlineLine(line.substr(prefixLen), result);
            const auto spanLen = result.length - spanStart;
            if (spanLen > 0) appendSpan(result.doc.spans, spanStart, spanLen, blockKind);
        } else {
            parseInlineLine(line, result);
        }

        if (nl != std::string_view::npos) result.append("\n");
        lineStart = lineEnd + 1;
    }
}

bool markdownNeedsLiveParse(std::string_view visibleText) {
    bool lineStart = true;
    for (std::size_t i = 0; i < visibleText.size(); ++i) {
        const char c = visibleText[i];
        if (c == '\n' || c == '\r') {
            lineStart = true;
            continue;
        }
        if (lineStart) {
            if (visibleText.substr(i).starts_with("# ") ||
                visibleText.substr(i).starts_with("## ") ||
                visibleText.substr(i).starts_with("### ")) {
                return true;
            }
            lineStart = false;
        }
        if (c == '*' || c == '`' || c == '[') return true;
        if (c == '~' && i + 1 < visibleText.size() && visibleText[i + 1] == '~') return true;
        if (c == '<' && visibleText.substr(i).starts_with("<u>")) return true;
    }
    return false;
}

std::int64_t parsedMarkdownDisplayLength(const ParsedMarkdown &parsed) {
    const auto textLength = utf16Length(parsed.text);
    std::int64_t length = textLength;
    bool endsWithCodeBlock = false;
    for (const auto &span : parsed.spans) {
        if (span.kind != "code" || span.length <= 0) continue;
        length -= span.length - 1;
        if (span.start + span.length == textLength) endsWithCodeBlock = true;
    }
    if (endsWithCodeBlock) length += 1;
    return length;
}

std::string normalizeURLImpl(std::string_view value) {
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
    updated.reserve(spans.size() + 2);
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

constexpr auto kPythonKeywords = std::to_array<std::string_view>({
    "and","as","assert","async","await","break","class","continue","def","del","elif","else",
    "except","False","finally","for","from","global","if","import","in","is","lambda","None",
    "nonlocal","not","or","pass","raise","return","True","try","while","with","yield","match","case"
});
constexpr auto kSwiftKeywords = std::to_array<std::string_view>({
    "actor","as","async","await","break","case","catch","class","continue","default","defer",
    "do","else","enum","extension","fallthrough","false","fileprivate","for","func","guard",
    "if","import","in","init","inout","internal","is","let","nil","open","operator","private",
    "protocol","public","repeat","return","self","Self","some","any","static","struct","subscript",
    "super","switch","throw","throws","true","try","typealias","var","where","while"
});
constexpr auto kCppKeywords = std::to_array<std::string_view>({
    "alignas","alignof","auto","bool","break","case","catch","char","class","const",
    "constexpr","consteval","continue","default","delete","do","double","else","enum","explicit",
    "extern","false","float","for","friend","goto","if","inline","int","long","mutable",
    "namespace","new","noexcept","nullptr","operator","override","private","protected","public",
    "return","short","signed","sizeof","static","static_cast","struct",
    "switch","template","this","throw","true","try","typedef","typename","union",
    "unsigned","using","virtual","void","volatile","while"
});
constexpr auto kJsKeywords = std::to_array<std::string_view>({
    "any","as","async","await","boolean","break","case","catch","class","const","continue",
    "debugger","declare","default","delete","do","else","enum","export","extends","false",
    "finally","for","from","function","if","implements","import","in","instanceof","interface",
    "let","new","null","number","of","package","private","protected","public","readonly",
    "return","static","string","super","switch","this","throw","true","try","type","typeof",
    "undefined","var","void","while","with","yield"
});
constexpr auto kGoKeywords = std::to_array<std::string_view>({
    "break","case","chan","const","continue","default","defer","else","fallthrough","false",
    "for","func","go","goto","if","import","interface","map","nil","package","range",
    "return","select","struct","switch","true","type","var"
});
constexpr auto kRustKeywords = std::to_array<std::string_view>({
    "as","async","await","break","const","continue","crate","dyn","else","enum","extern",
    "false","fn","for","if","impl","in","let","loop","match","mod","move","mut","pub",
    "ref","return","self","Self","static","struct","super","trait","true","type","unsafe",
    "use","where","while"
});
constexpr auto kJavaCSharpKeywords = std::to_array<std::string_view>({
    "abstract","as","async","await","base","bool","boolean","break","byte","case","catch",
    "char","class","const","continue","default","do","double","else","enum","extends",
    "false","final","finally","float","for","foreach","fun","if","implements","import","in",
    "interface","internal","is","long","namespace","new","null","object","override","package",
    "private","protected","public","readonly","return","sealed","short","static","string",
    "struct","super","switch","this","throw","throws","true","try","using","val","var",
    "virtual","void","when","while"
});
constexpr auto kSqlKeywords = std::to_array<std::string_view>({
    "ALL","AND","AS","ASC","BETWEEN","BY","CASE","CREATE","DELETE","DESC","DISTINCT",
    "DROP","ELSE","END","EXISTS","FROM","GROUP","HAVING","IN","INNER","INSERT","INTO",
    "IS","JOIN","LEFT","LIKE","LIMIT","NOT","NULL","ON","OR","ORDER","OUTER","RIGHT",
    "SELECT","SET","TABLE","THEN","UNION","UPDATE","VALUES","WHEN","WHERE"
});
constexpr auto kShellKeywords = std::to_array<std::string_view>({
    "case","do","done","elif","else","esac","export","fi","for","function","if","in",
    "local","return","select","then","until","while","true","false","sudo","echo","exit"
});
constexpr auto kPhpKeywords = std::to_array<std::string_view>({
    "abstract","and","array","as","break","callable","case","catch","class","clone","const",
    "continue","declare","default","do","echo","else","elseif","empty","enddeclare","endfor",
    "endforeach","endif","endswitch","endwhile","enum","extends","false","final","finally",
    "fn","for","foreach","function","global","if","implements","include","include_once",
    "instanceof","interface","isset","match","namespace","new","null","or","private",
    "protected","public","readonly","require","require_once","return","static","switch",
    "throw","trait","true","try","unset","use","var","while","xor","yield"
});
constexpr auto kRubyKeywords = std::to_array<std::string_view>({
    "alias","and","begin","break","case","class","def","defined","do","else","elsif","end",
    "ensure","false","for","if","in","module","next","nil","not","or","redo","rescue",
    "retry","return","self","super","then","true","undef","unless","until","when","while",
    "yield","require","include","attr_accessor","attr_reader","attr_writer","puts"
});
constexpr auto kLuaKeywords = std::to_array<std::string_view>({
    "and","break","do","else","elseif","end","false","for","function","goto","if","in",
    "local","nil","not","or","repeat","return","then","true","until","while"
});
constexpr auto kDartKeywords = std::to_array<std::string_view>({
    "abstract","as","assert","async","await","break","case","catch","class","const",
    "continue","default","deferred","do","dynamic","else","enum","export","extends",
    "extension","external","factory","false","final","finally","for","if","implements",
    "import","in","interface","is","late","library","mixin","new","null","on","operator",
    "part","required","rethrow","return","sealed","set","show","static","super","switch",
    "sync","this","throw","true","try","typedef","var","void","while","with","yield"
});
constexpr auto kZigKeywords = std::to_array<std::string_view>({
    "addrspace","align","allowzero","and","anyframe","anytype","asm","async","await","break",
    "catch","comptime","const","continue","defer","else","enum","errdefer","error","export",
    "extern","false","fn","for","if","inline","noalias","nosuspend","null","or","orelse",
    "packed","pub","resume","return","struct","suspend","switch","test","threadlocal","true",
    "try","undefined","union","unreachable","var","volatile","while"
});
constexpr auto kElixirKeywords = std::to_array<std::string_view>({
    "after","alias","and","case","catch","cond","def","defmodule","defp","defstruct","do",
    "else","end","false","fn","for","if","import","in","nil","not","or","quote","raise",
    "receive","require","rescue","true","try","unless","unquote","use","when","with"
});
constexpr auto kObjcKeywords = std::to_array<std::string_view>({
    "auto","BOOL","break","case","char","Class","const","continue","default","do","double",
    "else","enum","extern","FALSE","float","for","goto","id","if","IMP","inline","int",
    "instancetype","long","nil","Nil","NO","register","return","SEL","self","short","signed",
    "sizeof","static","struct","super","switch","TRUE","typedef","union","unsigned","void",
    "volatile","while","YES"
});
constexpr auto kRKeywords = std::to_array<std::string_view>({
    "break","else","FALSE","for","function","if","in","Inf","NA","NaN","next","NULL",
    "repeat","return","TRUE","while"
});
constexpr auto kPerlKeywords = std::to_array<std::string_view>({
    "continue","die","do","else","elsif","for","foreach","given","if","last","local",
    "my","next","our","package","print","return","say","sub","undef","unless","until",
    "use","when","while"
});
constexpr auto kAdaKeywords = std::to_array<std::string_view>({
    "abort","abs","abstract","accept","access","aliased","all","and","array","at","begin",
    "body","case","constant","declare","delay","delta","digits","do","else","elsif","end",
    "entry","exception","exit","for","function","generic","goto","if","in","interface","is",
    "limited","loop","mod","new","not","null","of","or","others","out","overriding",
    "package","pragma","private","procedure","protected","raise","range","record","rem",
    "renames","requeue","return","reverse","select","separate","some","subtype","tagged",
    "task","terminate","then","type","until","use","when","while","with","xor"
});
constexpr auto kGraphqlKeywords = std::to_array<std::string_view>({
    "directive","enum","extend","false","fragment","implements","input","interface",
    "mutation","null","on","query","scalar","schema","subscription","true","type","union"
});
constexpr auto kDockerKeywords = std::to_array<std::string_view>({
    "ADD","ARG","CMD","COPY","ENTRYPOINT","ENV","EXPOSE","FROM","HEALTHCHECK","LABEL",
    "MAINTAINER","ONBUILD","RUN","SHELL","STOPSIGNAL","USER","VOLUME","WORKDIR"
});
constexpr auto kCmakeKeywords = std::to_array<std::string_view>({
    "add_custom_command","add_custom_target","add_definitions","add_dependencies",
    "add_executable","add_library","add_subdirectory","cmake_minimum_required",
    "elseif","else","endforeach","endfunction","endif","endmacro","endwhile",
    "find_package","foreach","function","if","include","install","list","macro",
    "message","option","project","set","target_include_directories",
    "target_link_libraries","while"
});
constexpr auto kAsmKeywords = std::to_array<std::string_view>({
    "add","and","b","bl","br","call","cmp","dec","div","inc","int","je","jmp","jne",
    "lea","ldr","mov","mul","nop","or","pop","push","ret","section","global","str",
    "sub","syscall","xor"
});
constexpr auto kDataKeywords = std::to_array<std::string_view>({
    "true","false","null","yes","no","on","off"
});
constexpr auto kBuiltinWords = std::to_array<std::string_view>({
    "print","println","printf","len","range","String","Int","Bool","Double","Float",
    "Array","Dictionary","cout","cin","endl","console","Math","JSON","fmt","Vec",
    "Option","Result","NSString","NSArray","NSDictionary","NSNumber","NSLog",
    "Future","Stream","Widget","COUNT","SUM","AVG","MIN","MAX","pairs","ipairs","table","math"
});

/// Byte length of the line terminator starting at `index`, matching CFString:
/// LF, CR, CRLF, NEL, LINE SEPARATOR and PARAGRAPH SEPARATOR.
std::size_t lineTerminatorLength(std::string_view text, std::size_t index) {
    const auto c = static_cast<unsigned char>(text[index]);
    if (c == '\n') return 1;
    if (c == '\r') return index + 1 < text.size() && text[index + 1] == '\n' ? 2 : 1;
    if (c == 0xc2 && index + 1 < text.size() && static_cast<unsigned char>(text[index + 1]) == 0x85) return 2;
    if (c == 0xe2 && index + 2 < text.size() && static_cast<unsigned char>(text[index + 1]) == 0x80) {
        const auto last = static_cast<unsigned char>(text[index + 2]);
        if (last == 0xa8 || last == 0xa9) return 3;
    }
    return 0;
}

std::size_t lineStartBefore(std::string_view text, std::size_t position) {
    while (position > 0) {
        std::size_t previous = position - 1;
        while (previous > 0 && (static_cast<unsigned char>(text[previous]) & 0xc0) == 0x80) --previous;
        if (lineTerminatorLength(text, previous) == position - previous) return position;
        position = previous;
    }
    return 0;
}

std::size_t lineEndAfter(std::string_view text, std::size_t position) {
    while (position < text.size()) {
        const auto terminator = lineTerminatorLength(text, position);
        if (terminator > 0) return position + terminator;
        const auto c = static_cast<unsigned char>(text[position]);
        const std::size_t width = c < 0x80 ? 1 : ((c & 0xe0) == 0xc0 ? 2 : ((c & 0xf0) == 0xe0 ? 3 : 4));
        position += std::min(width, text.size() - position);
    }
    return text.size();
}

/// Byte bounds of the line range covering `location`/`length`, mirroring
/// NSString's `lineRange(for:)`: whole lines, trailing terminator included.
std::pair<std::size_t, std::size_t> lineByteBounds(std::string_view text, std::int64_t location, std::int64_t length) {
    const auto total = utf16Length(text);
    const auto safeLocation = std::clamp<std::int64_t>(location, 0, total);
    const auto safeLength = std::clamp<std::int64_t>(length, 0, total - safeLocation);
    const auto startByte = byteOffset(text, safeLocation);
    const auto probeByte = safeLength > 0 ? byteOffset(text, safeLocation + safeLength - 1) : startByte;
    const auto lineStart = lineStartBefore(text, startByte);
    const auto lineEnd = lineEndAfter(text, probeByte);
    return {lineStart, lineEnd};
}

std::int64_t bulletPrefixLength(std::string_view line) {
    if (line.size() < 2 || (line[0] != '-' && line[0] != '*') ||
        !std::isspace(static_cast<unsigned char>(line[1]))) return 0;
    std::size_t index = 2;
    while (index < line.size() && std::isspace(static_cast<unsigned char>(line[index]))) ++index;
    return static_cast<std::int64_t>(index);
}

std::int64_t numberedPrefixLength(std::string_view line) {
    std::size_t index = 0;
    while (index < line.size() && std::isdigit(static_cast<unsigned char>(line[index]))) ++index;
    if (index == 0 || index >= line.size() || line[index] != '.') return 0;
    ++index;
    if (index >= line.size() || !std::isspace(static_cast<unsigned char>(line[index]))) return 0;
    while (index < line.size() && std::isspace(static_cast<unsigned char>(line[index]))) ++index;
    return static_cast<std::int64_t>(index);
}

bool isMarkerOnlyLine(std::string_view content) {
    if (content == "- " || content == "* ") return true;
    std::size_t index = 0;
    while (index < content.size() && std::isdigit(static_cast<unsigned char>(content[index]))) ++index;
    return index > 0 && index + 2 == content.size() && content[index] == '.' &&
        std::isspace(static_cast<unsigned char>(content[index + 1]));
}

/// The UTF-16 code unit at `index`, matching NSString.character(at:): halves of
/// astral characters come back as surrogate values.
std::uint32_t utf16UnitAt(std::string_view text, std::int64_t index) {
    std::int64_t units = 0;
    for (std::size_t byte = 0; byte < text.size();) {
        const auto c = static_cast<unsigned char>(text[byte]);
        std::uint32_t point = c;
        std::size_t width = 1;
        if ((c & 0xe0) == 0xc0 && byte + 1 < text.size()) {
            point = ((c & 0x1f) << 6) | (static_cast<unsigned char>(text[byte + 1]) & 0x3f);
            width = 2;
        } else if ((c & 0xf0) == 0xe0 && byte + 2 < text.size()) {
            point = ((c & 0x0f) << 12) | ((static_cast<unsigned char>(text[byte + 1]) & 0x3f) << 6) |
                    (static_cast<unsigned char>(text[byte + 2]) & 0x3f);
            width = 3;
        } else if ((c & 0xf8) == 0xf0 && byte + 3 < text.size()) {
            point = ((c & 0x07) << 18) | ((static_cast<unsigned char>(text[byte + 1]) & 0x3f) << 12) |
                    ((static_cast<unsigned char>(text[byte + 2]) & 0x3f) << 6) |
                    (static_cast<unsigned char>(text[byte + 3]) & 0x3f);
            width = 4;
        }
        const std::int64_t count = point > 0xffff ? 2 : 1;
        if (index < units + count) {
            if (count == 1) return point;
            const std::uint32_t offset = point - 0x10000;
            return index == units ? 0xD800 + (offset >> 10) : 0xDC00 + (offset & 0x3FF);
        }
        units += count;
        byte += width;
    }
    return 0;
}

bool isAlphanumericScalar(std::uint32_t value) {
    if (value > 0x10FFFF) return false;
    const auto &ranges = Unicode::kAlphanumericRanges;
    auto low = ranges.begin();
    auto high = ranges.end();
    while (low < high) {
        const auto *mid = low + (high - low) / 2;
        if (value < mid->first) high = mid;
        else if (value > mid->second) low = mid + 1;
        else return true;
    }
    return false;
}

bool numberedLineWithContent(std::string_view content, long long &number) {
    std::size_t index = 0;
    while (index < content.size() && std::isdigit(static_cast<unsigned char>(content[index]))) ++index;
    if (index == 0 || index + 2 >= content.size() || content[index] != '.' ||
        !std::isspace(static_cast<unsigned char>(content[index + 1]))) return false;
    const auto parsed = std::from_chars(content.data(), content.data() + index, number);
    return parsed.ec == std::errc{};
}

} // namespace

ParsedMarkdown parseMarkdownDoc(const std::string &markdownValue) {
    ParsedMarkdown parsed;
    ParseOutput result{parsed};
    const std::string_view markdown = markdownValue;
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
        const auto spanStart = result.length;
        result.append(code);
        appendSpan(parsed.spans, spanStart, result.length - spanStart, "code",
                   language.empty() ? "text" : std::string(language));
        cursor = closing + 4;
    }
    return parsed;
}

bool markdownNeedsLiveParse(const std::string &visibleText) {
    return markdownNeedsLiveParse(std::string_view(visibleText));
}

std::int64_t parsedMarkdownDisplayLength(const std::string &markdown) {
    return parsedMarkdownDisplayLength(parseMarkdownDoc(markdown));
}

std::string serializeMarkdownDoc(const std::string &plainText, const std::vector<Span> &spans) {
    const std::string_view plain = plainText;
    const auto textLength = utf16Length(plain);
    std::int64_t cursor = 0;
    std::string result;
    result.reserve(plain.size() + 32);

    auto isHeadingKind = [](std::string_view k) {
        return k == "h1" || k == "h2" || k == "h3";
    };

    // Sweep spans in start order and keep only those covering the cursor, so
    // each segment looks at a handful of spans instead of all of them. Stable
    // sorting keeps original order among equal starts, and ties below resolve
    // by original index exactly as a full in-order scan would.
    std::vector<std::size_t> headings;
    std::vector<std::size_t> others;
    for (std::size_t index = 0; index < spans.size(); ++index) {
        (isHeadingKind(spans[index].kind) ? headings : others).push_back(index);
    }
    const auto byStart = [&](std::size_t a, std::size_t b) { return spans[a].start < spans[b].start; };
    std::ranges::stable_sort(headings, byStart);
    std::ranges::stable_sort(others, byStart);
    std::size_t nextHeading = 0;
    std::size_t nextOther = 0;
    struct LineRun {
        std::string text;
        bool bold = false;
        bool italic = false;
        bool strike = false;
        bool underline = false;
        bool inlineCode = false;
        bool hasLink = false;
        std::string linkValue;
    };
    std::vector<LineRun> lineRuns;

    auto emitInner = [&](const LineRun &run) {
        if (run.strike) result += "~~";
        if (run.underline) result += "<u>";
        if (run.inlineCode) result += '`';
        result += run.text;
        if (run.inlineCode) result += '`';
        if (run.underline) result += "</u>";
        if (run.strike) result += "~~";
    };

    auto sameOuterGroup = [](const LineRun &a, const LineRun &b) {
        return a.hasLink == b.hasLink && a.linkValue == b.linkValue;
    };

    auto trimRunOuterSpaces = [](const LineRun &run, std::string_view &lead, std::string_view &core, std::string_view &trail) {
        std::string_view sv = run.text;
        std::size_t l = 0;
        while (l < sv.size() && (sv[l] == ' ' || sv[l] == '\t')) ++l;
        std::size_t r = sv.size();
        while (r > l && (sv[r - 1] == ' ' || sv[r - 1] == '\t')) --r;
        lead = sv.substr(0, l);
        core = sv.substr(l, r - l);
        trail = sv.substr(r);
    };

    auto isAllSpaces = [](std::string_view sv) {
        for (char ch : sv) {
            if (ch != ' ' && ch != '\t') return false;
        }
        return true;
    };

    auto emitDecorated = [&](const LineRun &run, std::string_view body) {
        if (body.empty()) return;
        if (run.strike) result += "~~";
        if (run.underline) result += "<u>";
        if (run.inlineCode) result += '`';
        result += body;
        if (run.inlineCode) result += '`';
        if (run.underline) result += "</u>";
        if (run.strike) result += "~~";
    };

    auto coalesceRuns = [&](std::vector<LineRun> &runs) {
        std::size_t write = 0;
        for (std::size_t read = 0; read < runs.size(); ++read) {
            if (runs[read].text.empty()) continue;
            if (write > 0
                && runs[write - 1].bold == runs[read].bold
                && runs[write - 1].italic == runs[read].italic
                && runs[write - 1].strike == runs[read].strike
                && runs[write - 1].underline == runs[read].underline
                && runs[write - 1].inlineCode == runs[read].inlineCode
                && runs[write - 1].hasLink == runs[read].hasLink
                && runs[write - 1].linkValue == runs[read].linkValue) {
                runs[write - 1].text.append(runs[read].text);
            } else {
                if (write != read) runs[write] = std::move(runs[read]);
                ++write;
            }
        }
        runs.resize(write);
    };

    auto flushLineRuns = [&]() {
        if (lineRuns.empty()) return;

        // First strip bold/italic from leading and trailing whitespace-only runs of every
        // contiguous bold/italic span within each link group. Then re-coalesce so
        // adjacent strike/underline/code whitespace runs collapse into a single wrapper.
        auto stripOuterWhitespaceFlag = [&](bool isBold) {
            std::size_t i = 0;
            while (i < lineRuns.size()) {
                auto flag = [&](LineRun &r) -> bool& {
                    return isBold ? r.bold : r.italic;
                };
                if (!flag(lineRuns[i])) {
                    ++i;
                    continue;
                }
                std::size_t end = i + 1;
                while (end < lineRuns.size()
                       && sameOuterGroup(lineRuns[i], lineRuns[end])
                       && flag(lineRuns[end])) {
                    ++end;
                }
                std::size_t coreStart = i;
                while (coreStart < end && isAllSpaces(lineRuns[coreStart].text)) {
                    flag(lineRuns[coreStart]) = false;
                    ++coreStart;
                }
                std::size_t coreEnd = end;
                while (coreEnd > coreStart && isAllSpaces(lineRuns[coreEnd - 1].text)) {
                    --coreEnd;
                    flag(lineRuns[coreEnd]) = false;
                }
                i = end;
            }
        };

        // Repeat until stable because trimming bold can expose trailing spaces for italic and vice versa.
        stripOuterWhitespaceFlag(true);
        stripOuterWhitespaceFlag(false);
        stripOuterWhitespaceFlag(true);
        coalesceRuns(lineRuns);

        // Emit a contiguous slice [from, to) with a single active outer emphasis
        // (`outerBold` == true means bold is open; false means italic is open) while
        // keeping the inner emphasis continuously open across maximal sub-runs.
        auto emitWithOuter = [&](std::size_t from, std::size_t to, bool outerBold) {
            const char *outerMark = outerBold ? "**" : "*";
            const char *innerMark = outerBold ? "*" : "**";
            auto hasInner = [&](const LineRun &r) { return outerBold ? r.italic : r.bold; };

            while (from < to && isAllSpaces(lineRuns[from].text)) {
                emitInner(lineRuns[from++]);
            }
            std::size_t trailStart = to;
            while (trailStart > from && isAllSpaces(lineRuns[trailStart - 1].text)) {
                --trailStart;
            }
            const std::size_t origTo = to;
            to = trailStart;
            auto emitTrailingSpaces = [&]() {
                for (std::size_t t = trailStart; t < origTo; ++t) {
                    emitInner(lineRuns[t]);
                }
            };

            if (from >= to) {
                emitTrailingSpaces();
                return;
            }

            std::string_view firstLead, firstCore, firstTrail;
            std::string_view lastLead, lastCore, lastTrail;
            trimRunOuterSpaces(lineRuns[from], firstLead, firstCore, firstTrail);
            trimRunOuterSpaces(lineRuns[to - 1], lastLead, lastCore, lastTrail);

            if (from + 1 == to) {
                if (firstCore.empty()) {
                    emitInner(lineRuns[from]);
                    emitTrailingSpaces();
                    return;
                }
                result += firstLead;
                result += outerMark;
                if (hasInner(lineRuns[from])) result += innerMark;
                emitDecorated(lineRuns[from], firstCore);
                if (hasInner(lineRuns[from])) result += innerMark;
                result += outerMark;
                result += firstTrail;
                emitTrailingSpaces();
                return;
            }

            result += firstLead;
            result += outerMark;
            bool innerOpen = false;
            if (hasInner(lineRuns[from])) {
                result += innerMark;
                innerOpen = true;
            }
            emitDecorated(lineRuns[from], firstCore);
            if (innerOpen && !hasInner(lineRuns[from + 1])) {
                result += innerMark;
                innerOpen = false;
            }
            result += firstTrail;

            for (std::size_t k = from + 1; k + 1 < to; ++k) {
                const bool wantInner = hasInner(lineRuns[k]);
                if (wantInner && !innerOpen) {
                    std::string_view lead, core, trail;
                    trimRunOuterSpaces(lineRuns[k], lead, core, trail);
                    result += lead;
                    if (!core.empty()) {
                        result += innerMark;
                        innerOpen = true;
                        emitDecorated(lineRuns[k], core);
                        if (!hasInner(lineRuns[k + 1])) {
                            result += innerMark;
                            innerOpen = false;
                        }
                    } else {
                        emitInner(lineRuns[k]);
                    }
                    result += trail;
                } else if (!wantInner && innerOpen) {
                    result += innerMark;
                    innerOpen = false;
                    emitInner(lineRuns[k]);
                } else if (wantInner && innerOpen && !hasInner(lineRuns[k + 1])) {
                    std::string_view lead, core, trail;
                    trimRunOuterSpaces(lineRuns[k], lead, core, trail);
                    result += lead;
                    emitDecorated(lineRuns[k], core);
                    result += innerMark;
                    innerOpen = false;
                    result += trail;
                } else {
                    emitInner(lineRuns[k]);
                }
            }

            result += lastLead;
            if (hasInner(lineRuns[to - 1]) && !innerOpen) {
                result += innerMark;
                innerOpen = true;
            } else if (!hasInner(lineRuns[to - 1]) && innerOpen) {
                result += innerMark;
                innerOpen = false;
            }
            emitDecorated(lineRuns[to - 1], lastCore);
            if (innerOpen) {
                result += innerMark;
                innerOpen = false;
            }
            result += outerMark;
            result += lastTrail;
            emitTrailingSpaces();
        };

        std::size_t i = 0;
        while (i < lineRuns.size()) {
            const auto &first = lineRuns[i];
            if (!first.bold && !first.italic && !first.strike && !first.underline && !first.inlineCode && !first.hasLink) {
                result += first.text;
                ++i;
                continue;
            }
            std::size_t groupEnd = i + 1;
            while (groupEnd < lineRuns.size()
                   && sameOuterGroup(first, lineRuns[groupEnd])
                   && (lineRuns[groupEnd].bold || lineRuns[groupEnd].italic
                       || lineRuns[groupEnd].strike || lineRuns[groupEnd].underline
                       || lineRuns[groupEnd].inlineCode || lineRuns[groupEnd].hasLink)) {
                ++groupEnd;
            }
            if (first.hasLink) result += '[';

            std::size_t j = i;
            while (j < groupEnd) {
                if (lineRuns[j].bold && lineRuns[j].italic) {
                    std::size_t boldEnd = j + 1;
                    while (boldEnd < groupEnd && lineRuns[boldEnd].bold) ++boldEnd;
                    std::size_t italicEnd = j + 1;
                    while (italicEnd < groupEnd && lineRuns[italicEnd].italic) ++italicEnd;
                    if (italicEnd > boldEnd) {
                        emitWithOuter(j, italicEnd, false);
                        j = italicEnd;
                    } else {
                        emitWithOuter(j, boldEnd, true);
                        j = boldEnd;
                    }
                    continue;
                }
                if (lineRuns[j].italic) {
                    std::size_t italicEnd = j + 1;
                    while (italicEnd < groupEnd && lineRuns[italicEnd].italic) ++italicEnd;
                    if (italicEnd < groupEnd && lineRuns[italicEnd].bold && lineRuns[italicEnd - 1].bold) {
                        std::size_t split = italicEnd;
                        while (split > j && lineRuns[split - 1].bold) --split;
                        if (split > j) {
                            emitWithOuter(j, split, false);
                            j = split;
                            continue;
                        }
                    }
                    emitWithOuter(j, italicEnd, false);
                    j = italicEnd;
                    continue;
                }
                if (lineRuns[j].bold) {
                    std::size_t boldEnd = j + 1;
                    while (boldEnd < groupEnd && lineRuns[boldEnd].bold) ++boldEnd;
                    if (boldEnd < groupEnd && lineRuns[boldEnd].italic && lineRuns[boldEnd - 1].italic) {
                        std::size_t split = boldEnd;
                        while (split > j && lineRuns[split - 1].italic) --split;
                        if (split > j) {
                            emitWithOuter(j, split, true);
                            j = split;
                            continue;
                        }
                    }
                    emitWithOuter(j, boldEnd, true);
                    j = boldEnd;
                    continue;
                }
                emitInner(lineRuns[j]);
                ++j;
            }

            if (first.hasLink) {
                result += "](";
                result += first.linkValue;
                result += ')';
            }
            i = groupEnd;
        }
        lineRuns.clear();
    };

    std::vector<std::size_t> active;
    ForwardByteOffsets offsets(plain);

    while (cursor < textLength) {
        while (nextHeading < headings.size() && spans[headings[nextHeading]].start < cursor) ++nextHeading;
        if (nextHeading < headings.size() && spans[headings[nextHeading]].start == cursor) {
            const auto &kind = spans[headings[nextHeading]].kind;
            if (kind == "h1") result += "# ";
            else if (kind == "h2") result += "## ";
            else if (kind == "h3") result += "### ";
        }

        while (nextOther < others.size() && spans[others[nextOther]].start <= cursor) {
            active.push_back(others[nextOther++]);
        }
        std::erase_if(active, [&](std::size_t index) {
            return spans[index].start + spans[index].length <= cursor;
        });

        const Span *codeBlock = nullptr;
        std::size_t codeIndex = spans.size();
        for (const auto index : active) {
            if (spans[index].kind == "code" && index < codeIndex) {
                codeIndex = index;
                codeBlock = &spans[index];
            }
        }
        if (codeBlock) {
            flushLineRuns();
            const auto begin = offsets.at(cursor);
            const auto endIndex = std::min(textLength, codeBlock->start + codeBlock->length);
            const auto end = offsets.at(endIndex);
            const std::string_view value = plain.substr(begin, end - begin);
            result += "```";
            if (codeBlock->value != "text") result += codeBlock->value;
            result += '\n';
            result += value;
            if (value.empty() || value.back() != '\n') result += '\n';
            result += "```";
            cursor = endIndex;
            continue;
        }

        std::int64_t next = textLength;
        if (nextOther < others.size()) next = std::min(next, spans[others[nextOther]].start);
        for (const auto index : active) {
            next = std::min(next, spans[index].start + spans[index].length);
        }

        const Span *linkSpan = nullptr;
        std::size_t linkIndex = 0;
        bool hasBold = false, hasItalic = false, hasStrike = false, hasUnderline = false, hasInlineCode = false;
        for (const auto index : active) {
            const auto &span = spans[index];
            if (span.kind == "link") {
                if (linkSpan == nullptr || index > linkIndex) {
                    linkSpan = &span;
                    linkIndex = index;
                }
            }
            else if (span.kind == "bold") hasBold = true;
            else if (span.kind == "italic") hasItalic = true;
            else if (span.kind == "strike") hasStrike = true;
            else if (span.kind == "underline") hasUnderline = true;
            else if (span.kind == "inlineCode") hasInlineCode = true;
        }

        const auto begin = offsets.at(cursor);
        const auto end = offsets.at(next);
        const std::string_view fullSegment = plain.substr(begin, end - begin);
        const std::string_view linkVal = linkSpan ? std::string_view(linkSpan->value) : std::string_view{};
        const bool hasLink = linkSpan != nullptr;

        // Split on line terminators so inline markers never cross '\n' or '\r'.
        std::size_t segPos = 0;
        while (segPos < fullSegment.size()) {
            const std::size_t termPos = fullSegment.find_first_of("\r\n", segPos);
            const std::size_t chunkEnd = termPos == std::string_view::npos ? fullSegment.size() : termPos;
            if (chunkEnd > segPos) {
                const std::string_view chunk = fullSegment.substr(segPos, chunkEnd - segPos);
                if (!lineRuns.empty()
                    && lineRuns.back().bold == hasBold
                    && lineRuns.back().italic == hasItalic
                    && lineRuns.back().strike == hasStrike
                    && lineRuns.back().underline == hasUnderline
                    && lineRuns.back().inlineCode == hasInlineCode
                    && lineRuns.back().hasLink == hasLink
                    && lineRuns.back().linkValue == linkVal) {
                    lineRuns.back().text.append(chunk);
                } else {
                    lineRuns.push_back(LineRun{
                        std::string(chunk), hasBold, hasItalic, hasStrike, hasUnderline, hasInlineCode, hasLink, std::string(linkVal)
                    });
                }
            }
            if (termPos == std::string_view::npos) break;
            flushLineRuns();
            result += fullSegment[termPos];
            segPos = termPos + 1;
        }
        cursor = next;
    }
    flushLineRuns();
    return result;
}

std::string serializeMarkdownDocWithCodeBlocks(const std::string &plainText, const std::vector<Span> &spans,
                                               const std::vector<CodeBlockSpan> &codeBlocks) {
    if (codeBlocks.empty()) return serializeMarkdownDoc(plainText, spans);
    const std::string_view text = plainText;
    const auto textLength = utf16Length(text);

    std::vector<CodeBlockSpan> blocks = codeBlocks;
    std::ranges::stable_sort(blocks, [](const CodeBlockSpan &a, const CodeBlockSpan &b) { return a.start < b.start; });

    // Segments arrive in increasing order, so one forward byte-offset mapper
    // serves them all, and spans enter an active window once instead of being
    // rescanned for every segment.
    ForwardByteOffsets offsets(text);
    std::vector<std::size_t> orderOfSpans(spans.size());
    for (std::size_t index = 0; index < spans.size(); ++index) orderOfSpans[index] = index;
    std::ranges::stable_sort(orderOfSpans, [&](std::size_t a, std::size_t b) {
        return spans[a].start < spans[b].start;
    });
    std::size_t nextSpan = 0;
    std::vector<std::size_t> activeSpans;

    std::string result;
    const auto serializeSegment = [&](std::int64_t start, std::int64_t end) {
        if (end <= start) return std::string();
        while (nextSpan < orderOfSpans.size() && spans[orderOfSpans[nextSpan]].start < end) {
            activeSpans.push_back(orderOfSpans[nextSpan++]);
        }
        std::erase_if(activeSpans, [&](std::size_t index) {
            return spans[index].start + spans[index].length <= start;
        });
        const auto startByte = offsets.at(start);
        const auto endByte = offsets.at(end);
        std::vector<Span> segmentSpans;
        segmentSpans.reserve(activeSpans.size());
        for (const auto index : activeSpans) {
            const auto &span = spans[index];
            const auto spanStart = span.start;
            const auto spanEnd = span.start + span.length;
            const auto clippedStart = std::max(spanStart, start);
            const auto clippedEnd = std::min(spanEnd, end);
            if (clippedEnd <= clippedStart) continue;
            segmentSpans.push_back({clippedStart - start, clippedEnd - clippedStart, span.kind, span.value});
        }
        // Clipping can create new ties; the segment re-sorts like the
        // attributed substring it replaces.
        std::ranges::stable_sort(segmentSpans, [](const Span &a, const Span &b) {
            return a.start == b.start ? a.kind < b.kind : a.start < b.start;
        });
        return serializeMarkdownDoc(std::string(text.substr(startByte, endByte - startByte)), segmentSpans);
    };

    std::int64_t cursor = 0;
    for (const auto &block : blocks) {
        const auto blockStart = std::clamp<std::int64_t>(block.start, cursor, textLength);
        const auto blockEnd = std::clamp<std::int64_t>(block.start + block.length, blockStart, textLength);
        result += serializeSegment(cursor, blockStart);
        if (!result.empty() && result.back() != '\n') result += '\n';
        result += "```";
        if (!block.language.empty() && block.language != "text") result += block.language;
        result += '\n';
        result += block.code;
        if (block.code.empty() || block.code.back() != '\n') result += '\n';
        result += "```";
        cursor = blockEnd;
    }
    if (cursor < textLength) {
        const std::string tail = serializeSegment(cursor, textLength);
        if (!tail.empty() && tail.front() != '\n' && (result.empty() || result.back() != '\n')) result += '\n';
        result += tail;
    }
    return result;
}

std::vector<Span> toggleSpanList(std::vector<Span> spans, std::int64_t location, std::int64_t length,
                                 const std::string &kind) {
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
    return spans;
}

WordRange wordRange(const std::string &plainText, std::int64_t cursor) {
    const std::string_view text = plainText;
    const auto length = utf16Length(text);
    if (text.empty()) return {0, 0};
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
    if (delimiterAt(position)) return {cursor, 0};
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
    return {utf16Start, utf16End - utf16Start};
}

std::string normalizedURL(const std::string &value) {
    return normalizeURLImpl(value);
}

namespace {

constexpr auto kControlKeywords = std::to_array<std::string_view>({
    "await","break","case","catch","continue","default","defer","do","elif","else","elsif",
    "end","ensure","except","fallthrough","fi","finally","for","foreach","goto","guard",
    "if","match","next","raise","redo","repeat","rescue","rethrow","return","retry",
    "select","switch","then","throw","throws","try","unless","until","when","where",
    "while","yield","done","esac"
});
constexpr auto kCommonTypes = std::to_array<std::string_view>({
    "string","string_view","wstring","wstring_view","u8string","u16string","u32string",
    "size_t","ssize_t","ptrdiff_t","intptr_t","uintptr_t","wchar_t","char8_t","char16_t","char32_t",
    "int8_t","int16_t","int32_t","int64_t","uint8_t","uint16_t","uint32_t","uint64_t",
    "vector","map","unordered_map","set","unordered_set","array","list","deque","queue","stack",
    "optional","variant","any","pair","tuple","span","unique_ptr","shared_ptr","weak_ptr",
    "ostream","istream","stringstream","ifstream","ofstream","filesystem","chrono",
    "std","byte","sbyte","short","ushort","uint","ulong","decimal","object","dynamic",
    "int","long","float","double","bool","boolean","char"
});
constexpr auto kCSharpKeywords = std::to_array<std::string_view>({
    "abstract","as","async","await","base","bool","break","byte","case","catch","char",
    "checked","class","const","continue","decimal","default","delegate","do","double","else",
    "enum","event","explicit","extern","false","finally","fixed","float","for","foreach",
    "get","goto","if","implicit","in","init","interface","internal","is","lock","long",
    "namespace","new","null","object","operator","out","override","params","private",
    "protected","public","readonly","record","ref","required","return","sbyte","sealed",
    "set","short","sizeof","stackalloc","static","string","struct","switch","this","throw",
    "true","try","typeof","uint","ulong","unchecked","unsafe","ushort","using","var",
    "virtual","void","volatile","when","where","while","with","yield"
});

constexpr auto kPythonTypes = std::to_array<std::string_view>({
    "str","int","float","bool","bytes","list","dict","set","tuple","object","type"
});
constexpr auto kRustTypes = std::to_array<std::string_view>({
    "str","bool","char","i8","i16","i32","i64","i128","isize",
    "u8","u16","u32","u64","u128","usize","f32","f64"
});
constexpr auto kSwiftTypes = std::to_array<std::string_view>({
    "String","Int","Bool","Double","Float","Array","Dictionary","Set",
    "Character","Data","Date","URL","UUID"
});

bool isPythonStringPrefix(std::string_view code, std::size_t pos, std::size_t &prefixLen) {
    if (pos + 1 >= code.size()) return false;
    const auto isPrefixChar = [](char ch) {
        const char l = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        return l == 'f' || l == 'r' || l == 'b' || l == 'u';
    };
    const auto isQuote = [](char ch) { return ch == '"' || ch == '\''; };
    if (isPrefixChar(code[pos]) && isQuote(code[pos + 1])) {
        prefixLen = 1;
        return true;
    }
    if (pos + 2 < code.size() && isQuote(code[pos + 2])) {
        const char a = static_cast<char>(std::tolower(static_cast<unsigned char>(code[pos])));
        const char b = static_cast<char>(std::tolower(static_cast<unsigned char>(code[pos + 1])));
        if ((a == 'f' && b == 'r') || (a == 'r' && b == 'f') ||
            (a == 'b' && b == 'r') || (a == 'r' && b == 'b')) {
            prefixLen = 2;
            return true;
        }
    }
    return false;
}

bool isTypeLikeIdentifier(std::string_view word, bool isCSharp, bool isCppOrC, bool isJavaLike,
                          bool isPython, bool isRust) {
    if (word.empty()) return false;
    if (isCSharp && (word == "string" || word == "bool" || word == "byte" || word == "sbyte" ||
                     word == "char" || word == "decimal" || word == "double" || word == "float" ||
                     word == "int" || word == "uint" || word == "long" || word == "ulong" ||
                     word == "short" || word == "ushort" || word == "object")) {
        return true;
    }
    if (isPython && std::ranges::contains(kPythonTypes, word)) {
        return true;
    }
    if (isRust && std::ranges::contains(kRustTypes, word)) {
        return true;
    }
    if (isCppOrC && std::ranges::contains(kCommonTypes, word)) {
        return true;
    }
    if (word.size() >= 3 && word.ends_with("_t")) {
        return true;
    }
    // PascalCase identifiers (e.g. ParseOutput, StringBuilder, Task) are usually types.
    // Skip ALL_CAPS constants (e.g. MAX_SIZE, NPOS).
    if (std::isupper(static_cast<unsigned char>(word[0])) && word.size() >= 2) {
        bool hasLower = false;
        for (std::size_t k = 1; k < word.size(); ++k) {
            if (std::islower(static_cast<unsigned char>(word[k]))) {
                hasLower = true;
                break;
            }
        }
        if (hasLower) return true;
    }
    if (isJavaLike && (word == "String" || word == "Object" || word == "List" || word == "Map" || word == "Set")) {
        return true;
    }
    return false;
}

bool isPunctuationChar(unsigned char c) {
    return c == '{' || c == '}' || c == '(' || c == ')' || c == '[' || c == ']' ||
           c == ';' || c == ',' || c == '.' || c == ':' || c == '=' || c == '+' ||
           c == '-' || c == '*' || c == '/' || c == '%' || c == '<' || c == '>' ||
           c == '!' || c == '&' || c == '|' || c == '^' || c == '~' || c == '?';
}

std::vector<Span> collectSyntaxSpans(std::string_view code, std::string language,
                                     std::int64_t clipStart, std::int64_t clipEnd) {
    language = codeLanguageCanonicalId(language);
    if (language.empty() || language == "text") {
        return {};
    }

    const bool isPython = (language == "python");
    const bool isSwift = (language == "swift");
    const bool isJS = (language == "javascript" || language == "typescript");
    const bool isGo = (language == "go");
    const bool isRust = (language == "rust");
    const bool isCSharp = (language == "csharp");
    const bool isJavaLike = (language == "java" || language == "kotlin" || language == "scala" || language == "apex");
    const bool isCppOrC = (language == "cpp" || language == "c");
    const bool isSQL = (language == "sql");
    const bool isShell = (language == "bash" || language == "shell" || language == "powershell");
    const bool isHTML = (language == "html" || language == "xml");
    const bool isCSS = (language == "css");
    const bool isJSON = (language == "json");
    const bool isYAML = (language == "yaml");
    const bool isTOML = (language == "toml");
    const bool isMarkdown = (language == "markdown");
    const bool isPHP = (language == "php");
    const bool isRuby = (language == "ruby");
    const bool isLua = (language == "lua");
    const bool isDart = (language == "dart");
    const bool isZig = (language == "zig");
    const bool isElixir = (language == "elixir");
    const bool isObjC = (language == "objc");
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
    const bool isDataOrMarkup = isHTML || isCSS || isJSON || isYAML || isTOML || isMarkdown;
    const bool supportsRichIdentifiers = !isDataOrMarkup && !isSQL && !isDocker && !isCMake && !isApache && !isAsm;

    const std::span<const std::string_view> keywords =
        isPython ? std::span<const std::string_view>(kPythonKeywords) :
        isSwift ? std::span<const std::string_view>(kSwiftKeywords) :
        isJS ? std::span<const std::string_view>(kJsKeywords) :
        isGo ? std::span<const std::string_view>(kGoKeywords) :
        isRust ? std::span<const std::string_view>(kRustKeywords) :
        isCSharp ? std::span<const std::string_view>(kCSharpKeywords) :
        isJavaLike ? std::span<const std::string_view>(kJavaCSharpKeywords) :
        isSQL ? std::span<const std::string_view>(kSqlKeywords) :
        isShell ? std::span<const std::string_view>(kShellKeywords) :
        isPHP ? std::span<const std::string_view>(kPhpKeywords) :
        isRuby ? std::span<const std::string_view>(kRubyKeywords) :
        isLua ? std::span<const std::string_view>(kLuaKeywords) :
        isDart ? std::span<const std::string_view>(kDartKeywords) :
        isZig ? std::span<const std::string_view>(kZigKeywords) :
        isElixir ? std::span<const std::string_view>(kElixirKeywords) :
        isObjC ? std::span<const std::string_view>(kObjcKeywords) :
        isR ? std::span<const std::string_view>(kRKeywords) :
        isPerl ? std::span<const std::string_view>(kPerlKeywords) :
        isAda ? std::span<const std::string_view>(kAdaKeywords) :
        isGraphQL ? std::span<const std::string_view>(kGraphqlKeywords) :
        isDocker ? std::span<const std::string_view>(kDockerKeywords) :
        isCMake ? std::span<const std::string_view>(kCmakeKeywords) :
        isAsm ? std::span<const std::string_view>(kAsmKeywords) :
        (isJSON || isYAML || isTOML) ? std::span<const std::string_view>(kDataKeywords) :
        std::span<const std::string_view>(kCppKeywords);

    std::vector<Span> spans;
    // Tokens arrive in order, so advance one UTF-16 offset instead of
    // recounting from the start of the block for every token.
    std::size_t countedBytes = 0;
    std::int64_t countedUnits = 0;
    for (std::size_t i = 0; i < code.size();) {
        const auto c = static_cast<unsigned char>(code[i]);
        const std::size_t start = i;
        std::string_view kind;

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
        } else if (isCSharp && ((c == '$' && i + 1 < code.size() && code[i + 1] == '"') ||
                                (c == '@' && i + 1 < code.size() && code[i + 1] == '"') ||
                                (c == '$' && i + 2 < code.size() && code[i + 1] == '@' && code[i + 2] == '"') ||
                                (c == '@' && i + 2 < code.size() && code[i + 1] == '$' && code[i + 2] == '"'))) {
            const bool isVerbatim = (c == '@') || (i + 1 < code.size() && code[i + 1] == '@');
            while (i < code.size() && code[i] != '"') ++i;
            if (i < code.size()) ++i; // opening quote
            while (i < code.size()) {
                if (isVerbatim) {
                    if (code[i] == '"' && i + 1 < code.size() && code[i + 1] == '"') { i += 2; continue; }
                } else if (code[i] == '\\' && i + 1 < code.size()) {
                    i += 2; continue;
                }
                if (code[i++] == '"') break;
            }
            kind = "string";
        } else if (isPython && [&] { std::size_t prefixLen = 0; return isPythonStringPrefix(code, i, prefixLen); }()) {
            std::size_t prefixLen = 0;
            isPythonStringPrefix(code, i, prefixLen);
            i += prefixLen;
            const char quote = code[i++];
            while (i < code.size()) {
                if (code[i] == '\\' && i + 1 < code.size()) { i += 2; continue; }
                if (code[i++] == quote) break;
            }
            kind = "string";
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
        } else if ((isSwift || isPython || isJavaLike || isCSharp || isZig || isObjC || isCSS) && c == '@' &&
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
            kind = "variable";
        } else if ((isRuby || isElixir) && c == ':' &&
                   i + 1 < code.size() && (std::isalpha(static_cast<unsigned char>(code[i + 1])) || code[i + 1] == '_')) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            kind = "builtin";
        } else if ((isCppOrC || isObjC || isCSharp) && c == '#' &&
                   i + 1 < code.size() && std::isalpha(static_cast<unsigned char>(code[i + 1]))) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_')) ++i;
            kind = "control";
        } else if (std::isdigit(c)) {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '.' || code[i] == '%')) ++i;
            kind = "number";
        } else if (std::isalpha(c) || c == '_') {
            ++i;
            while (i < code.size() && (std::isalnum(static_cast<unsigned char>(code[i])) || code[i] == '_' || (isCSS && code[i] == '-'))) ++i;
            const std::string_view word = code.substr(start, i - start);
            std::size_t probe = i;
            while (probe < code.size() && (code[probe] == ' ' || code[probe] == '\t')) ++probe;
            if (isYAML || isTOML || isCSS) {
                if (probe < code.size() && (code[probe] == ':' || (isTOML && code[probe] == '='))) {
                    kind = "builtin";
                }
            } else if (isHTML) {
                if (probe < code.size() && code[probe] == '=') {
                    kind = "builtin";
                }
            }
            if (kind.empty()) {
                std::string foldedStorage;
                std::string_view lookupWord = word;
                if (isSQL || isDocker) {
                    foldedStorage.assign(word);
                    std::transform(foldedStorage.begin(), foldedStorage.end(), foldedStorage.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::toupper(ch)); });
                    lookupWord = foldedStorage;
                } else if (isAda || isCMake || isAsm) {
                    foldedStorage.assign(word);
                    std::transform(foldedStorage.begin(), foldedStorage.end(), foldedStorage.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
                    lookupWord = foldedStorage;
                }
                const bool isKw = std::ranges::contains(keywords, lookupWord);
                const bool isCtrl = !isDataOrMarkup && std::ranges::contains(kControlKeywords, lookupWord);
                const bool followedByParen = (probe < code.size() && code[probe] == '(');
                const bool followedByScope = (probe + 1 < code.size() && code[probe] == ':' && code[probe + 1] == ':');

                if (isCtrl && isKw) {
                    kind = "control";
                } else if (isCSharp && isTypeLikeIdentifier(word, true, false, false, false, false) && !followedByParen) {
                    kind = "type";
                } else if (isKw) {
                    kind = "keyword";
                } else if (followedByScope && supportsRichIdentifiers) {
                    kind = "type";
                } else if (isSwift && std::ranges::contains(kSwiftTypes, word)) {
                    kind = "type";
                } else if (std::ranges::contains(kBuiltinWords, word) ||
                           (lookupWord != word && std::ranges::contains(kBuiltinWords, lookupWord))) {
                    kind = "builtin";
                } else if (followedByParen && (supportsRichIdentifiers || isSQL)) {
                    kind = "function";
                } else if (supportsRichIdentifiers && isTypeLikeIdentifier(word, isCSharp, isCppOrC, isJavaLike, isPython, isRust)) {
                    kind = "type";
                } else if (supportsRichIdentifiers) {
                    kind = "variable";
                }
            }
        } else if (!isMarkdown && !isHTML && isPunctuationChar(c)) {
            ++i;
            kind = "punctuation";
        } else {
            ++i;
        }
        if (!kind.empty()) {
            countedUnits += utf16Length(code.substr(countedBytes, start - countedBytes));
            const auto length = utf16Length(code.substr(start, i - start));
            const auto spanStart = countedUnits;
            const auto spanEnd = countedUnits + length;
            const auto overlapStart = std::max(spanStart, clipStart);
            const auto overlapEnd = std::min(spanEnd, clipEnd);
            if (overlapEnd > overlapStart) {
                appendSpan(spans, overlapStart, overlapEnd - overlapStart, kind);
            }
            countedBytes = i;
            countedUnits = spanEnd;
        }
    }
    return spans;
}

} // namespace

std::vector<Span> syntaxSpans(const std::string &code, const std::string &language) {
    return collectSyntaxSpans(code, language, 0, std::numeric_limits<std::int64_t>::max());
}

std::vector<Span> syntaxSpansInRange(const std::string &code, const std::string &language,
                                     std::int64_t start, std::int64_t length) {
    const auto total = utf16Length(code);
    const auto safeStart = std::clamp<std::int64_t>(start, 0, total);
    const auto safeEnd = std::clamp<std::int64_t>(safeStart + std::max<std::int64_t>(0, length), safeStart, total);
    if (safeEnd <= safeStart) return {};
    return collectSyntaxSpans(code, language, safeStart, safeEnd);
}

LineRange lineRange(const std::string &text, std::int64_t location, std::int64_t length) {
    const std::string_view view = text;
    const auto [startByte, endByte] = lineByteBounds(view, location, length);
    return {utf16Length(view.substr(0, startByte)), utf16Length(view.substr(startByte, endByte - startByte))};
}

LineRange lineContentRange(const std::string &text, std::int64_t location, std::int64_t length) {
    const std::string_view view = text;
    auto [startByte, endByte] = lineByteBounds(view, location, length);
    while (endByte > startByte && (view[endByte - 1] == '\n' || view[endByte - 1] == '\r')) --endByte;
    return {utf16Length(view.substr(0, startByte)), utf16Length(view.substr(startByte, endByte - startByte))};
}

bool slashCodeTrigger(const std::string &textValue, std::int64_t cursor) {
    const std::string_view text = textValue;
    const auto total = utf16Length(text);
    if (cursor < 5 || cursor > total) return false;
    const auto startByte = byteOffset(text, cursor - 5);
    const auto cursorByte = byteOffset(text, cursor);
    if (text.substr(startByte, cursorByte - startByte) != "/code") return false;
    if (cursor - 5 > 0) {
        const auto previous = utf16UnitAt(text, cursor - 5 - 1);
        const bool isBoundary = previous == 10 || previous == 13 || previous == 32 ||
            previous == 9 || previous == 0xFFFC;
        if (!isBoundary) return false;
    }
    if (cursor < total) {
        const auto next = utf16UnitAt(text, cursor);
        // Matches UnicodeScalar(UTF-16 unit): surrogate halves classify nothing.
        if (next < 0xD800 || next > 0xDFFF) {
            if (isAlphanumericScalar(next)) return false;
        }
    }
    return true;
}

namespace {
constexpr std::string_view kWrapOpportunity = "\xe2\x80\x8b"; // U+200B zero-width space
}

std::string withWrapOpportunities(const std::string &text, const std::string &following) {
    const std::string_view view = text;
    const std::string_view next = following;
    std::string result;
    result.reserve(view.size() + 16);
    for (std::size_t index = 0; index < view.size(); ++index) {
        result += view[index];
        if (view[index] != ',') continue;
        const bool alreadyFollowed = index + 1 < view.size()
            ? view.substr(index + 1).starts_with(kWrapOpportunity)
            : next.starts_with(kWrapOpportunity);
        if (!alreadyFollowed) result += kWrapOpportunity;
    }
    return result;
}

std::string strippingWrapOpportunities(const std::string &text) {
    std::string result;
    result.reserve(text.size());
    for (std::size_t index = 0; index < text.size();) {
        if (text.compare(index, kWrapOpportunity.size(), kWrapOpportunity) == 0) {
            index += kWrapOpportunity.size();
            continue;
        }
        result += text[index++];
    }
    return result;
}

bool isWrapOpportunityAt(const std::string &text, std::int64_t utf16Offset) {
    if (utf16Offset < 0) return false;
    const std::string_view view = text;
    if (utf16Offset >= utf16Length(view)) return false;
    return view.substr(byteOffset(view, utf16Offset)).starts_with(kWrapOpportunity);
}

LineRange backspaceWrapRange(const std::string &text, std::int64_t cursor) {
    const std::string_view view = text;
    const auto safeCursor = std::clamp<std::int64_t>(cursor, 0, utf16Length(view));
    const auto cursorByte = byteOffset(view, safeCursor);
    std::size_t start = cursorByte;
    while (start >= kWrapOpportunity.size() &&
           view.substr(start - kWrapOpportunity.size(), kWrapOpportunity.size()) == kWrapOpportunity) {
        start -= kWrapOpportunity.size();
    }
    if (start == cursorByte) return {safeCursor, 0};
    if (start > 0) {
        --start;
        while (start > 0 && (static_cast<unsigned char>(view[start]) & 0xc0) == 0x80) --start;
    }
    const auto units = utf16Length(view.substr(start, cursorByte - start));
    return {safeCursor - units, units};
}

LineRange deleteForwardWrapRange(const std::string &text, std::int64_t cursor) {
    const std::string_view view = text;
    const auto safeCursor = std::clamp<std::int64_t>(cursor, 0, utf16Length(view));
    const auto cursorByte = byteOffset(view, safeCursor);
    std::size_t end = cursorByte;
    while (view.substr(end).starts_with(kWrapOpportunity)) end += kWrapOpportunity.size();
    if (end == cursorByte) return {safeCursor, 0};
    if (end < view.size()) {
        ++end;
        while (end < view.size() && (static_cast<unsigned char>(view[end]) & 0xc0) == 0x80) ++end;
    }
    return {safeCursor, utf16Length(view.substr(cursorByte, end - cursorByte))};
}

bool containsQuoteDelimiter(const std::string &text) {
    return text.find_first_of("\"'`") != std::string::npos;
}

bool containsTokenDelimiter(const std::string &text) {
    return containsQuoteDelimiter(text) || text.find('\\') != std::string::npos ||
           text.find("/*") != std::string::npos || text.find("*/") != std::string::npos ||
           text.find("<!--") != std::string::npos || text.find("-->") != std::string::npos;
}

bool editAffectsTokenState(const std::string &beforeContext, const std::string &afterContext) {
    return containsTokenDelimiter(beforeContext) || containsTokenDelimiter(afterContext);
}

HighlightDecision syntaxHighlightDecision(std::int64_t lineCountValue, std::int64_t textLength,
                                          std::int32_t pendingRangeCount, bool tokenStateDirty) {
    HighlightDecision decision;
    decision.shouldDefer = lineCountValue > 200 || textLength > 12'000;
    decision.fullRecolor = tokenStateDirty || pendingRangeCount > 2;
    decision.debounceMilliseconds = 220;
    return decision;
}

std::int64_t codeBlockLineLimit() {
    return 10'000;
}

bool exceedsLineLimit(const std::string &textValue, std::int64_t location, std::int64_t length,
                      const std::string &replacement, std::int64_t limit) {
    const std::string_view text = textValue;
    const auto total = utf16Length(text);
    const auto safeLocation = std::clamp<std::int64_t>(location, 0, total);
    const auto safeLength = std::clamp<std::int64_t>(length, 0, total - safeLocation);
    const auto startByte = byteOffset(text, safeLocation);
    const auto endByte = byteOffset(text, safeLocation + safeLength);
    const auto countNewlines = [](std::string_view value) {
        return static_cast<std::int64_t>(std::count(value.begin(), value.end(), '\n'));
    };
    const auto currentLines = countNewlines(text) + 1;
    const auto removedLines = countNewlines(text.substr(startByte, endByte - startByte));
    const auto addedLines = countNewlines(replacement);
    const auto newLines = currentLines - removedLines + addedLines;
    // An already oversized block can still be edited down or across lines,
    // just never made longer.
    return newLines > limit && newLines > currentLines;
}

std::int64_t lineCount(const std::string &text) {
    return static_cast<std::int64_t>(std::count(text.begin(), text.end(), '\n')) + 1;
}

std::int64_t lineNumberAt(const std::string &textValue, std::int64_t utf16Offset) {
    const std::string_view text = textValue;
    const auto target = std::clamp<std::int64_t>(utf16Offset, 0, utf16Length(text));
    std::int64_t lines = 1;
    std::int64_t units = 0;
    for (std::size_t i = 0; i < text.size() && units < target;) {
        const auto c = static_cast<unsigned char>(text[i]);
        if (c == '\n') ++lines;
        std::size_t width = c < 0x80 ? 1 : ((c & 0xe0) == 0xc0 ? 2 : ((c & 0xf0) == 0xe0 ? 3 : 4));
        width = std::min(width, text.size() - i);
        units += width == 4 ? 2 : 1;
        i += width;
    }
    return lines;
}

namespace {
constexpr auto kCodeLanguages = std::to_array<std::pair<std::string_view, std::string_view>>({
    {"text", "Plain Text"},
    {"ada", "Ada"},
    {"apache", "Apache"},
    {"apex", "Apex"},
    {"asm", "Assembly language"},
    {"bash", "Bash"},
    {"c", "C"},
    {"csharp", "C#"},
    {"cpp", "C++"},
    {"cmake", "CMake"},
    {"css", "CSS"},
    {"dart", "Dart"},
    {"dockerfile", "Dockerfile"},
    {"elixir", "Elixir"},
    {"go", "Go"},
    {"graphql", "GraphQL"},
    {"html", "HTML"},
    {"java", "Java"},
    {"javascript", "JavaScript"},
    {"json", "JSON"},
    {"kotlin", "Kotlin"},
    {"lua", "Lua"},
    {"markdown", "Markdown"},
    {"objc", "Objective-C"},
    {"perl", "Perl"},
    {"php", "PHP"},
    {"powershell", "PowerShell"},
    {"python", "Python"},
    {"r", "R"},
    {"ruby", "Ruby"},
    {"rust", "Rust"},
    {"scala", "Scala"},
    {"shell", "Shell"},
    {"sql", "SQL"},
    {"swift", "Swift"},
    {"toml", "TOML"},
    {"typescript", "TypeScript"},
    {"yaml", "YAML"},
    {"zig", "Zig"}
});

std::string_view codeLanguageName(std::string_view identifier) {
    for (const auto &[id, name] : kCodeLanguages) {
        if (id == identifier) return name;
    }
    return {};
}
} // namespace

CodeLanguageVector codeLanguageItems() {
    CodeLanguageVector items;
    items.reserve(kCodeLanguages.size());
    for (const auto &[id, name] : kCodeLanguages) {
        items.push_back({std::string(id), std::string(name)});
    }
    return items;
}

std::string codeLanguageCanonicalId(const std::string &raw) {
    std::string lower = raw;
    std::size_t begin = 0;
    std::size_t end = lower.size();
    while (begin < end && std::isspace(static_cast<unsigned char>(lower[begin]))) ++begin;
    while (end > begin && std::isspace(static_cast<unsigned char>(lower[end - 1]))) --end;
    lower = lower.substr(begin, end - begin);
    std::transform(lower.begin(), lower.end(), lower.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (lower.empty() || lower == "plain" || lower == "plaintext") return "text";
    if (lower == "py" || lower == "python3") return "python";
    if (lower == "js") return "javascript";
    if (lower == "ts") return "typescript";
    if (lower == "cs" || lower == "c#") return "csharp";
    if (lower == "c++" || lower == "cc" || lower == "cxx") return "cpp";
    if (lower == "sh" || lower == "zsh") return "bash";
    if (lower == "yml") return "yaml";
    if (lower == "md") return "markdown";
    if (lower == "objective-c" || lower == "objectivec") return "objc";
    return lower;
}

std::string codeLanguageDisplayName(const std::string &raw) {
    std::string lower = raw;
    std::size_t begin = 0;
    std::size_t end = lower.size();
    while (begin < end && std::isspace(static_cast<unsigned char>(lower[begin]))) ++begin;
    while (end > begin && std::isspace(static_cast<unsigned char>(lower[end - 1]))) --end;
    lower = lower.substr(begin, end - begin);
    std::transform(lower.begin(), lower.end(), lower.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (lower.empty() || lower == "text" || lower == "plain" || lower == "plaintext") return "Plain Text";
    if (lower == "py" || lower == "python3") return "Python";
    if (lower == "js") return "JavaScript";
    if (lower == "ts") return "TypeScript";
    if (lower == "cs" || lower == "c#") return "C#";
    if (lower == "c++" || lower == "cc" || lower == "cxx") return "C++";
    if (lower == "sh" || lower == "zsh") return "Bash";
    if (lower == "yml") return "YAML";
    if (lower == "md") return "Markdown";
    if (lower == "objective-c" || lower == "objectivec") return "Objective-C";
    if (const auto name = codeLanguageName(lower); !name.empty()) return std::string(name);
    return raw;
}

ListNewlineEdit listNewlineEdit(const std::string &lineText, std::int64_t cursorOffsetInLine) {
    std::string content;
    content.reserve(lineText.size());
    for (const char c : lineText) {
        if (c != '\n' && c != '\r') content += c;
    }
    const auto contentLength = utf16Length(content);
    // Only continue the list when the caret sits at the end of the line.
    if (cursorOffsetInLine != contentLength) return {};
    if (isMarkerOnlyLine(content)) return {true, 0, contentLength, {}};
    if (std::string_view(content).starts_with("- ")) return {true, cursorOffsetInLine, 0, "\n- "};
    if (std::string_view(content).starts_with("* ")) return {true, cursorOffsetInLine, 0, "\n* "};
    long long number = 0;
    if (numberedLineWithContent(content, number)) {
        return {true, cursorOffsetInLine, 0, "\n" + std::to_string(number + 1) + ". "};
    }
    return {};
}

ListToggleResult toggleListEdits(const std::string &textValue, std::int64_t location, std::int64_t length,
                                 bool numbered) {
    const std::string_view text = textValue;
    const auto total = utf16Length(text);
    const auto safeLocation = std::clamp<std::int64_t>(location, 0, total);
    const auto safeLength = std::clamp<std::int64_t>(length, 0, total - safeLocation);
    const auto blockRange = lineRange(textValue, safeLocation, safeLength);
    const auto blockStartByte = byteOffset(text, blockRange.start);
    const auto blockEndByte = byteOffset(text, blockRange.start + blockRange.length);
    const std::string_view block = text.substr(blockStartByte, blockEndByte - blockStartByte);
    const bool hasTrailingNewline = block.ends_with('\n');

    std::vector<std::string_view> lines;
    for (std::size_t start = 0;;) {
        const auto newline = block.find('\n', start);
        if (newline == std::string_view::npos) {
            lines.push_back(block.substr(start));
            break;
        }
        lines.push_back(block.substr(start, newline - start));
        start = newline + 1;
    }
    if (hasTrailingNewline && !lines.empty() && lines.back().empty()) lines.pop_back();
    if (lines.empty()) lines.emplace_back();

    struct LineInfo {
        std::int64_t start;
        std::string_view text;
    };
    std::vector<LineInfo> lineInfos;
    lineInfos.reserve(lines.size());
    std::int64_t cursorOffset = blockRange.start;
    for (const auto line : lines) {
        lineInfos.push_back({cursorOffset, line});
        cursorOffset += utf16Length(line) + 1;
    }

    bool allAlreadyTarget = true;
    for (const auto &info : lineInfos) {
        const bool hasPrefix = numbered ? numberedPrefixLength(info.text) > 0 : bulletPrefixLength(info.text) > 0;
        if (!hasPrefix) {
            allAlreadyTarget = false;
            break;
        }
    }

    ListToggleResult result;
    result.edits.reserve(lineInfos.size());
    std::int64_t cursorDelta = 0;
    for (std::size_t index = lineInfos.size(); index-- > 0;) {
        const auto &info = lineInfos[index];
        std::int64_t existingPrefixLength = bulletPrefixLength(info.text);
        if (existingPrefixLength == 0) existingPrefixLength = numberedPrefixLength(info.text);
        const std::string newPrefix = allAlreadyTarget
            ? std::string()
            : (numbered ? std::to_string(index + 1) + ". " : std::string("- "));
        result.edits.push_back({info.start, existingPrefixLength, newPrefix});
        if (info.start <= safeLocation) {
            cursorDelta += static_cast<std::int64_t>(newPrefix.size()) - existingPrefixLength;
        }
    }
    result.cursor = std::clamp<std::int64_t>(safeLocation + cursorDelta, blockRange.start, total);
    return result;
}

SpanVector remapSpansAfterEdit(const std::vector<Span> &spans, std::int64_t location, std::int64_t length,
                               std::int64_t replacementLength) {
    const auto changeStart = location;
    const auto changeEnd = location + length;
    const auto delta = replacementLength - length;
    std::vector<Span> mapped;
    mapped.reserve(spans.size() + 2);
    for (const auto &span : spans) {
        const auto spanStart = span.start;
        const auto spanEnd = span.start + span.length;
        if (spanEnd <= changeStart) {
            mapped.push_back(span);
            continue;
        }
        if (spanStart >= changeEnd) {
            mapped.push_back({spanStart + delta, span.length, span.kind, span.value});
            continue;
        }
        if (changeStart >= spanStart && changeEnd <= spanEnd) {
            const auto newLength = span.length + delta;
            if (newLength > 0) mapped.push_back({spanStart, newLength, span.kind, span.value});
            continue;
        }
        if (spanStart < changeStart) {
            const auto leftEnd = std::min(spanEnd, changeStart);
            if (leftEnd > spanStart) {
                const bool includesReplacement = changeStart < spanEnd && replacementLength > 0;
                const auto leftLength = leftEnd - spanStart + (includesReplacement ? replacementLength : 0);
                mapped.push_back({spanStart, leftLength, span.kind, span.value});
            }
        } else if (changeStart >= spanStart && changeStart < spanEnd && replacementLength > 0) {
            mapped.push_back({spanStart, changeStart - spanStart + replacementLength, span.kind, span.value});
        }
        if (spanEnd > changeEnd) {
            const auto rightStart = changeStart + replacementLength;
            const auto rightEnd = spanEnd + delta;
            if (rightEnd > rightStart) mapped.push_back({rightStart, rightEnd - rightStart, span.kind, span.value});
        }
    }
    return mapped;
}

bool linkSpansMatch(std::vector<Span> expected, const std::vector<Span> &actual) {
    std::ranges::stable_sort(expected, [](const Span &a, const Span &b) { return a.start < b.start; });
    std::vector<Span> merged;
    merged.reserve(expected.size());
    for (const auto &span : expected) {
        if (!merged.empty()) {
            auto &last = merged.back();
            if (span.start < last.start + last.length) return false;
            // Attribute runs coalesce equal neighbours, so merge them here too.
            if (span.start == last.start + last.length && span.value == last.value) {
                last.length += span.length;
                continue;
            }
        }
        merged.push_back(span);
    }
    if (merged.size() != actual.size()) return false;
    for (std::size_t index = 0; index < merged.size(); ++index) {
        if (merged[index].start != actual[index].start || merged[index].length != actual[index].length ||
            merged[index].value != actual[index].value) return false;
    }
    return true;
}

namespace {

LineIndentationVector lineIndentationColumnsImpl(std::string_view view, std::int64_t start,
                                                 std::int64_t length, std::int32_t tabWidth,
                                                 bool includeZeroColumns) {
    LineIndentationVector result;
    if (length <= 0) return result;
    tabWidth = std::max<std::int32_t>(1, tabWidth);
    const auto end = length > std::numeric_limits<std::int64_t>::max() - start
        ? std::numeric_limits<std::int64_t>::max()
        : start + length;

    // One forward pass maps the range start to a byte offset; the per-line
    // work (column counting and UTF-16 lengths) is then limited to the lines
    // overlapping [start, end) instead of every line in the text.
    const auto startByte = byteOffset(view, start);
    if (startByte >= view.size()) return result;
    std::size_t lineStartByte = startByte;
    while (lineStartByte > 0 && view[lineStartByte - 1] != '\n') --lineStartByte;
    std::int64_t utf16Offset = start - utf16Length(view.substr(lineStartByte, startByte - lineStartByte));

    std::size_t cursor = lineStartByte;
    while (cursor < view.size() && utf16Offset < end) {
        const auto newline = view.find('\n', cursor);
        const auto lineEnd = newline == std::string_view::npos ? view.size() : newline;
        std::int32_t columns = 0;
        for (std::size_t index = cursor; index < lineEnd; ++index) {
            if (view[index] == ' ') ++columns;
            else if (view[index] == '\t') columns += tabWidth - (columns % tabWidth);
            else break;
        }
        const auto lineLength = utf16Length(view.substr(cursor, lineEnd - cursor)) +
            (newline == std::string_view::npos ? 0 : 1);
        if (columns > 0 || includeZeroColumns) {
            const auto interStart = std::max(utf16Offset, start);
            const auto interEnd = std::min(utf16Offset + lineLength, end);
            if (interEnd > interStart) {
                result.push_back(LineIndentation{interStart, interEnd - interStart, columns});
            }
        }
        utf16Offset += lineLength;
        cursor = newline == std::string_view::npos ? view.size() : newline + 1;
    }
    return result;
}

} // namespace

LineIndentationVector lineIndentationColumns(const std::string &textValue, std::int32_t tabWidth) {
    return lineIndentationColumnsImpl(textValue, 0, std::numeric_limits<std::int64_t>::max(), tabWidth, true);
}

UndoCoalesceDecision undoCoalesceDecision(const UndoCoalesceState &previous, std::int64_t location,
                                          std::int64_t length, std::int64_t replacementLength,
                                          bool replacementHasNewline, double now, double window) {
    const bool isSingleInsert = length == 0 && replacementLength == 1 && !replacementHasNewline;
    const bool isSingleDelete = replacementLength == 0 && length == 1;
    UndoCoalesceMode mode = UndoCoalesceMode::none;
    if (isSingleInsert) mode = UndoCoalesceMode::typing;
    else if (isSingleDelete) mode = UndoCoalesceMode::deleting;

    const bool withinWindow = now - previous.timestamp <= window;
    bool canCoalesce = false;
    switch (mode) {
    case UndoCoalesceMode::typing:
        canCoalesce = previous.mode == UndoCoalesceMode::typing && withinWindow &&
            location == previous.point;
        break;
    case UndoCoalesceMode::deleting:
        canCoalesce = previous.mode == UndoCoalesceMode::deleting && withinWindow &&
            (location + length == previous.point || location == previous.point);
        break;
    case UndoCoalesceMode::none:
        break;
    }

    UndoCoalesceDecision decision;
    decision.registerSnapshot = !canCoalesce;
    decision.actionName = mode == UndoCoalesceMode::deleting ? "Delete" : "Typing";
    decision.state = previous;
    switch (mode) {
    case UndoCoalesceMode::typing:
        decision.state.point = location + replacementLength;
        break;
    case UndoCoalesceMode::deleting:
        decision.state.point = location;
        break;
    case UndoCoalesceMode::none:
        decision.state.point = location + replacementLength;
        break;
    }
    decision.state.mode = mode;
    decision.state.timestamp = now;
    return decision;
}

namespace {

constexpr RgbColor rgb(double r, double g, double b) {
    return {r, g, b};
}

constexpr RgbColor gray(double w) {
    return {w, w, w};
}

std::string lowercaseAscii(std::string_view value) {
    std::string out;
    out.reserve(value.size());
    for (unsigned char ch : value) {
        out.push_back(static_cast<char>(std::tolower(ch)));
    }
    return out;
}

} // namespace

SyntaxPalette syntaxPalette(const std::string &language, bool dark) {
    const std::string lang = codeLanguageCanonicalId(language);
    if (lang == "csharp") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.46, 0.64, 0.85),
                .control     = rgb(0.79, 0.58, 0.76),
                .function    = rgb(0.86, 0.81, 0.63),
                .type        = rgb(0.44, 0.76, 0.69),
                .variable    = rgb(0.63, 0.77, 0.87),
                .builtin     = rgb(0.52, 0.73, 0.83),
                .string      = rgb(0.82, 0.61, 0.51),
                .comment     = rgb(0.47, 0.58, 0.45),
                .number      = rgb(0.70, 0.80, 0.64),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.14, 0.34, 0.66),
                .control     = rgb(0.60, 0.22, 0.56),
                .function    = rgb(0.50, 0.40, 0.14),
                .type        = rgb(0.14, 0.48, 0.44),
                .variable    = rgb(0.18, 0.38, 0.54),
                .builtin     = rgb(0.14, 0.44, 0.58),
                .string      = rgb(0.64, 0.26, 0.16),
                .comment     = rgb(0.34, 0.46, 0.32),
                .number      = rgb(0.18, 0.48, 0.28),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "typescript" || lang == "javascript") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.44, 0.64, 0.83),
                .control     = rgb(0.76, 0.56, 0.75),
                .function    = rgb(0.85, 0.82, 0.65),
                .type        = rgb(0.44, 0.75, 0.68),
                .variable    = rgb(0.62, 0.78, 0.86),
                .builtin     = rgb(0.48, 0.74, 0.82),
                .string      = rgb(0.81, 0.62, 0.52),
                .comment     = rgb(0.46, 0.57, 0.44),
                .number      = rgb(0.69, 0.79, 0.64),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.15, 0.34, 0.65),
                .control     = rgb(0.58, 0.24, 0.58),
                .function    = rgb(0.50, 0.40, 0.14),
                .type        = rgb(0.15, 0.48, 0.44),
                .variable    = rgb(0.18, 0.39, 0.54),
                .builtin     = rgb(0.14, 0.45, 0.58),
                .string      = rgb(0.62, 0.26, 0.18),
                .comment     = rgb(0.35, 0.47, 0.33),
                .number      = rgb(0.18, 0.48, 0.28),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "python") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.47, 0.64, 0.83),
                .control     = rgb(0.75, 0.57, 0.74),
                .function    = rgb(0.84, 0.81, 0.64),
                .type        = rgb(0.48, 0.75, 0.67),
                .variable    = rgb(0.64, 0.78, 0.85),
                .builtin     = rgb(0.50, 0.73, 0.81),
                .string      = rgb(0.73, 0.79, 0.58),
                .comment     = gray(0.50),
                .number      = rgb(0.80, 0.66, 0.50),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.16, 0.36, 0.65),
                .control     = rgb(0.56, 0.24, 0.56),
                .function    = rgb(0.48, 0.39, 0.15),
                .type        = rgb(0.14, 0.48, 0.42),
                .variable    = rgb(0.18, 0.39, 0.53),
                .builtin     = rgb(0.14, 0.44, 0.58),
                .string      = rgb(0.24, 0.49, 0.24),
                .comment     = gray(0.44),
                .number      = rgb(0.62, 0.36, 0.14),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "swift" || lang == "objc") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.48, 0.66, 0.84),
                .control     = rgb(0.78, 0.56, 0.74),
                .function    = rgb(0.56, 0.77, 0.86),
                .type        = rgb(0.50, 0.76, 0.70),
                .variable    = rgb(0.66, 0.78, 0.84),
                .builtin     = rgb(0.48, 0.74, 0.84),
                .string      = rgb(0.83, 0.59, 0.52),
                .comment     = rgb(0.47, 0.52, 0.56),
                .number      = rgb(0.78, 0.74, 0.54),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.16, 0.36, 0.66),
                .control     = rgb(0.56, 0.22, 0.54),
                .function    = rgb(0.14, 0.42, 0.60),
                .type        = rgb(0.15, 0.47, 0.44),
                .variable    = rgb(0.20, 0.38, 0.50),
                .builtin     = rgb(0.12, 0.42, 0.60),
                .string      = rgb(0.68, 0.24, 0.18),
                .comment     = rgb(0.36, 0.42, 0.47),
                .number      = rgb(0.44, 0.36, 0.14),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "html" || lang == "css" || lang == "xml") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.45, 0.64, 0.83),
                .control     = rgb(0.76, 0.56, 0.74),
                .function    = rgb(0.84, 0.81, 0.64),
                .type        = rgb(0.46, 0.74, 0.68),
                .variable    = rgb(0.62, 0.78, 0.86),
                .builtin     = rgb(0.60, 0.78, 0.86),
                .string      = rgb(0.80, 0.62, 0.52),
                .comment     = rgb(0.46, 0.56, 0.44),
                .number      = rgb(0.69, 0.78, 0.64),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.48, 0.16, 0.18),
                .control     = rgb(0.56, 0.22, 0.54),
                .function    = rgb(0.50, 0.40, 0.14),
                .type        = rgb(0.15, 0.48, 0.44),
                .variable    = rgb(0.18, 0.39, 0.54),
                .builtin     = rgb(0.68, 0.24, 0.18),
                .string      = rgb(0.14, 0.32, 0.64),
                .comment     = rgb(0.34, 0.46, 0.32),
                .number      = rgb(0.18, 0.48, 0.28),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "rust" || lang == "go") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.82, 0.60, 0.50),
                .control     = rgb(0.76, 0.56, 0.74),
                .function    = rgb(0.84, 0.81, 0.64),
                .type        = rgb(0.46, 0.76, 0.72),
                .variable    = rgb(0.62, 0.78, 0.86),
                .builtin     = rgb(0.48, 0.74, 0.80),
                .string      = rgb(0.66, 0.79, 0.58),
                .comment     = gray(0.50),
                .number      = rgb(0.78, 0.68, 0.84),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.66, 0.28, 0.18),
                .control     = rgb(0.56, 0.22, 0.54),
                .function    = rgb(0.50, 0.40, 0.14),
                .type        = rgb(0.12, 0.47, 0.46),
                .variable    = rgb(0.18, 0.39, 0.54),
                .builtin     = rgb(0.14, 0.44, 0.54),
                .string      = rgb(0.20, 0.49, 0.22),
                .comment     = gray(0.45),
                .number      = rgb(0.46, 0.24, 0.62),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    if (lang == "json" || lang == "yaml" || lang == "toml" || lang == "sql") {
        return dark
            ? SyntaxPalette{
                .keyword     = rgb(0.46, 0.65, 0.84),
                .control     = rgb(0.76, 0.56, 0.74),
                .function    = rgb(0.84, 0.81, 0.64),
                .type        = rgb(0.46, 0.74, 0.67),
                .variable    = rgb(0.62, 0.78, 0.86),
                .builtin     = rgb(0.58, 0.78, 0.86),
                .string      = rgb(0.80, 0.63, 0.52),
                .comment     = gray(0.50),
                .number      = rgb(0.70, 0.80, 0.62),
                .punctuation = rgb(0.64, 0.66, 0.70),
            }
            : SyntaxPalette{
                .keyword     = rgb(0.14, 0.36, 0.68),
                .control     = rgb(0.56, 0.22, 0.54),
                .function    = rgb(0.50, 0.40, 0.14),
                .type        = rgb(0.14, 0.47, 0.44),
                .variable    = rgb(0.18, 0.39, 0.54),
                .builtin     = rgb(0.12, 0.38, 0.60),
                .string      = rgb(0.62, 0.24, 0.18),
                .comment     = gray(0.45),
                .number      = rgb(0.16, 0.48, 0.30),
                .punctuation = rgb(0.36, 0.38, 0.42),
            };
    }
    // Default (C, C++, Java, Kotlin, etc.) — softened VS Code-inspired palette
    return dark
        ? SyntaxPalette{
            .keyword     = rgb(0.38, 0.59, 0.82),
            .control     = rgb(0.76, 0.56, 0.74),
            .function    = rgb(0.84, 0.82, 0.64),
            .type        = rgb(0.46, 0.74, 0.67),
            .variable    = rgb(0.68, 0.82, 0.90),
            .builtin     = rgb(0.50, 0.74, 0.82),
            .string      = rgb(0.80, 0.62, 0.52),
            .comment     = rgb(0.46, 0.56, 0.44),
            .number      = rgb(0.69, 0.78, 0.64),
            .punctuation = rgb(0.64, 0.66, 0.70),
        }
        : SyntaxPalette{
            .keyword     = rgb(0.16, 0.36, 0.66),
            .control     = rgb(0.58, 0.24, 0.56),
            .function    = rgb(0.52, 0.42, 0.14),
            .type        = rgb(0.15, 0.49, 0.44),
            .variable    = rgb(0.18, 0.40, 0.54),
            .builtin     = rgb(0.14, 0.45, 0.58),
            .string      = rgb(0.64, 0.28, 0.18),
            .comment     = rgb(0.36, 0.46, 0.34),
            .number      = rgb(0.20, 0.50, 0.28),
            .punctuation = rgb(0.36, 0.38, 0.42),
        };
}

namespace {

std::string lowercaseLanguagePrefix(const std::string &tag) {
    std::string prefix;
    prefix.reserve(8);
    for (unsigned char ch : tag) {
        if (ch == '-' || ch == '_') {
            break;
        }
        if (ch >= 'A' && ch <= 'Z') {
            prefix.push_back(static_cast<char>(ch - 'A' + 'a'));
        } else {
            prefix.push_back(static_cast<char>(ch));
        }
        if (prefix.size() >= 8) {
            break;
        }
    }
    return prefix;
}

bool decodeNextUtf8(const std::string &text, std::size_t &index, std::uint32_t &codePoint) {
    if (index >= text.size()) {
        return false;
    }
    const auto b0 = static_cast<unsigned char>(text[index]);
    if (b0 < 0x80) {
        codePoint = b0;
        ++index;
        return true;
    }
    if ((b0 & 0xE0) == 0xC0 && index + 1 < text.size()) {
        const auto b1 = static_cast<unsigned char>(text[index + 1]);
        if ((b1 & 0xC0) == 0x80) {
            codePoint = ((b0 & 0x1F) << 6) | (b1 & 0x3F);
            index += 2;
            return true;
        }
    } else if ((b0 & 0xF0) == 0xE0 && index + 2 < text.size()) {
        const auto b1 = static_cast<unsigned char>(text[index + 1]);
        const auto b2 = static_cast<unsigned char>(text[index + 2]);
        if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80) {
            codePoint = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F);
            index += 3;
            return true;
        }
    } else if ((b0 & 0xF8) == 0xF0 && index + 3 < text.size()) {
        const auto b1 = static_cast<unsigned char>(text[index + 1]);
        const auto b2 = static_cast<unsigned char>(text[index + 2]);
        const auto b3 = static_cast<unsigned char>(text[index + 3]);
        if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80) {
            codePoint = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F);
            index += 4;
            return true;
        }
    }
    codePoint = b0;
    ++index;
    return true;
}

} // namespace

WritingDirection writingDirectionForLanguage(const std::string &languageCode) {
    const std::string prefix = lowercaseLanguagePrefix(languageCode);
    if (prefix == "fa" || prefix == "ar" || prefix == "he" || prefix == "iw" ||
        prefix == "ur" || prefix == "ps" || prefix == "ckb" || prefix == "ku" ||
        prefix == "sd" || prefix == "ug" || prefix == "yi" || prefix == "dv" ||
        prefix == "syr" || prefix == "azb" || prefix == "lrc" || prefix == "mzn" ||
        prefix == "glk" || prefix == "prs" || prefix == "bal") {
        return WritingDirection::rightToLeft;
    }
    return WritingDirection::leftToRight;
}

WritingDirection naturalWritingDirection(const std::string &text) {
    std::size_t index = 0;
    std::uint32_t v = 0;
    while (decodeNextUtf8(text, index, v)) {
        if (v == 0x0A || v == 0x0D || v == 0x20 || v == 0x09 || v == 0xFFFC) {
            continue;
        }
        if ((v >= 0x0590 && v <= 0x08FF) || (v >= 0xFB1D && v <= 0xFDFF) || (v >= 0xFE70 && v <= 0xFEFF)) {
            return WritingDirection::rightToLeft;
        }
        if ((v >= 0x0041 && v <= 0x005A) || (v >= 0x0061 && v <= 0x007A) ||
            (v >= 0x00C0 && v <= 0x024F) || (v >= 0x0370 && v <= 0x03FF) ||
            (v >= 0x0400 && v <= 0x052F) || (v >= 0x3040 && v <= 0x9FFF) ||
            (v >= 0xAC00 && v <= 0xD7AF)) {
            return WritingDirection::leftToRight;
        }
    }
    return WritingDirection::unspecified;
}

bool isParagraphEmpty(const std::string &text) {
    for (unsigned char ch : text) {
        if (ch != '\n' && ch != '\r') {
            return false;
        }
    }
    return true;
}

std::string shortcutKeyForKeyCode(std::uint16_t keyCode) {
    switch (keyCode) {
    case 0:  return "a";
    case 6:  return "z";
    case 7:  return "x";
    case 11: return "b";
    case 14: return "e";
    case 16: return "y";
    case 18: return "1";
    case 19: return "2";
    case 20: return "3";
    case 29: return "0";
    case 31: return "o";
    case 32: return "u";
    case 34: return "i";
    case 35: return "p";
    case 37: return "l";
    case 40: return "k";
    default: return {};
    }
}

ShortcutAction formattingShortcutAction(const std::string &key, bool primary, bool shift, bool option,
                                        bool control) {
    if (!primary || option || control) {
        return ShortcutAction::none;
    }
    const std::string k = lowercaseAscii(key);
    if (k.size() != 1) {
        return ShortcutAction::none;
    }
    switch (k[0]) {
    case 'b': return shift ? ShortcutAction::none : ShortcutAction::toggleBold;
    case 'i': return shift ? ShortcutAction::none : ShortcutAction::toggleItalic;
    case 'u': return shift ? ShortcutAction::none : ShortcutAction::toggleUnderline;
    case 'x': return shift ? ShortcutAction::toggleStrike : ShortcutAction::none;
    case 'e': return shift ? ShortcutAction::none : ShortcutAction::toggleInlineCode;
    case 'k': return shift ? ShortcutAction::none : ShortcutAction::requestLink;
    case '1': return shift ? ShortcutAction::none : ShortcutAction::heading1;
    case '2': return shift ? ShortcutAction::none : ShortcutAction::heading2;
    case '3': return shift ? ShortcutAction::none : ShortcutAction::heading3;
    case '0': return shift ? ShortcutAction::none : ShortcutAction::heading0;
    case 'l': return shift ? ShortcutAction::toggleBulletList : ShortcutAction::none;
    case 'o': return shift ? ShortcutAction::toggleNumberedList : ShortcutAction::none;
    case 'p': return shift ? ShortcutAction::none : ShortcutAction::toggleNotes;
    default:  return ShortcutAction::none;
    }
}

ShortcutAction undoRedoShortcutAction(const std::string &key, bool primary, bool shift, bool option,
                                      bool control) {
    if ((!control && !primary) || option) {
        return ShortcutAction::none;
    }
    const std::string k = lowercaseAscii(key);
    if (k == "z") {
        return shift ? ShortcutAction::redo : ShortcutAction::undo;
    }
    if (k == "y" && !shift) {
        return ShortcutAction::redo;
    }
    return ShortcutAction::none;
}

CodeBlockChromeColors codeBlockChromeColors(bool dark) {
    auto rgb = [](double r, double g, double b) { return RgbColor{r, g, b}; };
    auto gray = [](double w) { return RgbColor{w, w, w}; };
    if (dark) {
        return CodeBlockChromeColors{
            rgb(0.055, 0.055, 0.065),
            gray(0.86),
            gray(0.90),
            gray(0.88),
            gray(0.62),
            rgb(0.36, 0.82, 0.56),
            gray(0.34),
            rgb(1.0, 0.44, 0.44),
            rgb(0.17, 0.06, 0.06),
            rgb(0.50, 0.18, 0.18),
        };
    }
    return CodeBlockChromeColors{
        rgb(0.945, 0.948, 0.960),
        gray(0.14),
        gray(0.14),
        gray(0.18),
        gray(0.38),
        rgb(0.12, 0.58, 0.32),
        gray(0.45),
        rgb(0.74, 0.10, 0.10),
        rgb(1.0, 0.93, 0.93),
        rgb(0.85, 0.52, 0.52),
    };
}

WritingPreferencesDefaults defaultWritingPreferences() {
    return WritingPreferencesDefaults{
        "STIX Two Text",
        24.0,
        6.0,
        1.0,
        820.0,
        "left",
        "system",
        true,
        true,
    };
}

std::string formatBytes(std::int64_t bytes) {
    if (bytes < 0) bytes = 0;
    char buf[64];
    if (bytes < 1024) {
        std::snprintf(buf, sizeof(buf), "%lld B", static_cast<long long>(bytes));
    } else if (bytes < 1024 * 1024) {
        std::snprintf(buf, sizeof(buf), "%.1f KB", static_cast<double>(bytes) / 1024.0);
    } else {
        std::snprintf(buf, sizeof(buf), "%.2f MB", static_cast<double>(bytes) / (1024.0 * 1024.0));
    }
    return std::string(buf);
}

LineIndentationVector lineIndentationColumnsInRange(const std::string &text, std::int64_t startUtf16,
                                                    std::int64_t lengthUtf16, std::int32_t tabWidth) {
    return lineIndentationColumnsImpl(text, std::max<std::int64_t>(0, startUtf16), lengthUtf16, tabWidth, false);
}

double estimateCodeBlockHeight(const std::string &code, double width, double fontLineHeight,
                               double spaceWidth, double digitWidth) {
    std::vector<std::size_t> lineLengths;
    std::size_t currentLen = 0;
    for (char ch : code) {
        if (ch == '\n') {
            lineLengths.push_back(currentLen);
            currentLen = 0;
        } else {
            ++currentLen;
        }
    }
    lineLengths.push_back(currentLen);
    const std::size_t count = std::max<std::size_t>(1, lineLengths.size());
    const std::size_t digits = std::to_string(count).size();
    const double gutter = std::max(38.0, std::ceil(digitWidth * static_cast<double>(digits)) + 20.0);
    const double available = std::max(40.0, width - gutter - 8.0 - 16.0 - 10.0);
    const std::size_t charsPerLine = std::max<std::size_t>(
        8, static_cast<std::size_t>(available / std::max(1.0, spaceWidth)));
    std::size_t visualLines = 0;
    for (const std::size_t len : lineLengths) {
        visualLines += std::max<std::size_t>(1, (len + charsPerLine - 1) / charsPerLine);
    }
    return 36.0 + std::max(38.0, std::ceil(static_cast<double>(std::max<std::size_t>(1, visualLines)) * fontLineHeight + 14.0));
}

RangeSpanVector mergeRangeSpan(RangeSpanVector ranges, RangeSpan incoming) {
    if (incoming.length <= 0) return ranges;
    const std::int64_t incEnd = incoming.start + incoming.length;
    for (auto &existing : ranges) {
        const std::int64_t exEnd = existing.start + existing.length;
        if (incoming.start <= exEnd && incEnd >= existing.start) {
            const std::int64_t newStart = std::min(existing.start, incoming.start);
            const std::int64_t newEnd = std::max(exEnd, incEnd);
            existing.start = newStart;
            existing.length = newEnd - newStart;
            return ranges;
        }
    }
    ranges.push_back(incoming);
    return ranges;
}

BandSpanVector subtractVerticalBands(const BandSpanVector &excluded, double minY, double maxY) {
    if (maxY <= minY) return {};
    BandSpanVector clipped;
    clipped.reserve(excluded.size());
    for (const auto &ex : excluded) {
        const double start = std::max(ex.minY, minY);
        const double end = std::min(ex.maxY, maxY);
        if (end - start > 0.5) {
            clipped.push_back(BandSpan{start, end});
        }
    }
    if (clipped.empty()) {
        return {BandSpan{minY, maxY}};
    }
    std::ranges::sort(clipped, [](const BandSpan &a, const BandSpan &b) {
        return a.minY < b.minY;
    });
    BandSpanVector bands;
    double cursorY = minY;
    for (const auto &ex : clipped) {
        if (ex.minY > cursorY) {
            bands.push_back(BandSpan{cursorY, ex.minY});
        }
        cursorY = std::max(cursorY, ex.maxY);
    }
    if (cursorY < maxY) {
        bands.push_back(BandSpan{cursorY, maxY});
    }
    return bands;
}

SpanVector normalizePastedSpans(const RawPastedSpanVector &rawSpans) {
    SpanVector out;
    out.reserve(rawSpans.size());
    for (const auto &raw : rawSpans) {
        if (raw.length <= 0) continue;
        bool hasLink = false;
        if (!raw.link.empty()) {
            const std::string normalized = normalizedURL(raw.link);
            if (!normalized.empty()) {
                out.push_back(Span{raw.start, raw.length, "link", normalized});
                hasLink = true;
            }
        }
        if (raw.isBold) {
            out.push_back(Span{raw.start, raw.length, "bold", ""});
        }
        if (raw.isItalic) {
            out.push_back(Span{raw.start, raw.length, "italic", ""});
        }
        if (!hasLink && raw.isUnderline) {
            out.push_back(Span{raw.start, raw.length, "underline", ""});
        }
        if (raw.isStrike) {
            out.push_back(Span{raw.start, raw.length, "strike", ""});
        }
    }
    return out;
}

namespace {

struct TextUndoDiff {
    std::size_t prefixBytes{};
    std::string beforeMiddle;
    std::string afterMiddle;
    std::int64_t beforeSelStart{};
    std::int64_t beforeSelLength{};
    std::int64_t afterSelStart{};
    std::int64_t afterSelLength{};
    std::string actionName;

    std::size_t memoryBytes() const {
        return beforeMiddle.size() + afterMiddle.size() + actionName.size() + sizeof(TextUndoDiff);
    }
};

constexpr std::size_t kMaxUndoEntries = 50;
constexpr std::size_t kMaxUndoTotalBytes = 2 * 1024 * 1024;

std::mutex undoMutex;
std::string undoNoteId;
std::vector<TextUndoDiff> undoStack;
std::vector<TextUndoDiff> redoStack;

void ensureUndoNoteLocked(const std::string &noteId) {
    if (undoNoteId != noteId) {
        undoNoteId = noteId;
        std::vector<TextUndoDiff>().swap(undoStack);
        std::vector<TextUndoDiff>().swap(redoStack);
    }
}

void trimUndoStackLocked() {
    while (undoStack.size() > kMaxUndoEntries) {
        undoStack.erase(undoStack.begin());
    }
    std::size_t totalBytes = 0;
    for (const auto &entry : undoStack) {
        totalBytes += entry.memoryBytes();
    }
    while (totalBytes > kMaxUndoTotalBytes && undoStack.size() > 1) {
        totalBytes -= undoStack.front().memoryBytes();
        undoStack.erase(undoStack.begin());
    }
}

TextUndoDiff makeDiff(const std::string &beforeText, const std::string &afterText,
                      std::int64_t beforeSelStart, std::int64_t beforeSelLength,
                      std::int64_t afterSelStart, std::int64_t afterSelLength,
                      const std::string &actionName) {
    std::size_t prefix = 0;
    const std::size_t minLen = std::min(beforeText.size(), afterText.size());
    while (prefix < minLen && beforeText[prefix] == afterText[prefix]) {
        ++prefix;
    }
    std::size_t suffix = 0;
    while (suffix < minLen - prefix &&
           beforeText[beforeText.size() - 1 - suffix] == afterText[afterText.size() - 1 - suffix]) {
        ++suffix;
    }
    return TextUndoDiff{
        prefix,
        beforeText.substr(prefix, beforeText.size() - prefix - suffix),
        afterText.substr(prefix, afterText.size() - prefix - suffix),
        beforeSelStart,
        beforeSelLength,
        afterSelStart,
        afterSelLength,
        actionName,
    };
}

} // namespace

void clearTextUndoHistory(const std::string &noteId) {
    std::scoped_lock lock(undoMutex);
    undoNoteId = noteId;
    std::vector<TextUndoDiff>().swap(undoStack);
    std::vector<TextUndoDiff>().swap(redoStack);
}

void recordTextUndo(const std::string &noteId, const std::string &beforeText,
                    const std::string &afterText, std::int64_t beforeSelectionStart,
                    std::int64_t beforeSelectionLength, std::int64_t afterSelectionStart,
                    std::int64_t afterSelectionLength, const std::string &actionName) {
    std::scoped_lock lock(undoMutex);
    ensureUndoNoteLocked(noteId);
    if (beforeText == afterText) return;
    undoStack.push_back(makeDiff(beforeText, afterText,
                                 beforeSelectionStart, beforeSelectionLength,
                                 afterSelectionStart, afterSelectionLength,
                                 actionName));
    redoStack.clear();
    trimUndoStackLocked();
}

bool canUndoText(const std::string &noteId) {
    std::scoped_lock lock(undoMutex);
    return undoNoteId == noteId && !undoStack.empty();
}

bool canRedoText(const std::string &noteId) {
    std::scoped_lock lock(undoMutex);
    return undoNoteId == noteId && !redoStack.empty();
}

std::string textUndoActionName(const std::string &noteId) {
    std::scoped_lock lock(undoMutex);
    if (undoNoteId != noteId || undoStack.empty()) return "";
    return undoStack.back().actionName;
}

std::string textRedoActionName(const std::string &noteId) {
    std::scoped_lock lock(undoMutex);
    if (undoNoteId != noteId || redoStack.empty()) return "";
    return redoStack.back().actionName;
}

TextUndoResult undoText(const std::string &noteId, const std::string &currentText) {
    std::scoped_lock lock(undoMutex);
    if (undoNoteId != noteId || undoStack.empty()) return {};
    TextUndoDiff diff = std::move(undoStack.back());
    undoStack.pop_back();
    if (diff.prefixBytes + diff.afterMiddle.size() > currentText.size()) {
        return {};
    }
    std::string restored = currentText;
    restored.replace(diff.prefixBytes, diff.afterMiddle.size(), diff.beforeMiddle);
    TextUndoResult result{
        true,
        std::move(restored),
        diff.beforeSelStart,
        diff.beforeSelLength,
        diff.actionName,
    };
    redoStack.push_back(std::move(diff));
    return result;
}

TextUndoResult redoText(const std::string &noteId, const std::string &currentText) {
    std::scoped_lock lock(undoMutex);
    if (undoNoteId != noteId || redoStack.empty()) return {};
    TextUndoDiff diff = std::move(redoStack.back());
    redoStack.pop_back();
    if (diff.prefixBytes + diff.beforeMiddle.size() > currentText.size()) {
        return {};
    }
    std::string restored = currentText;
    restored.replace(diff.prefixBytes, diff.beforeMiddle.size(), diff.afterMiddle);
    TextUndoResult result{
        true,
        std::move(restored),
        diff.afterSelStart,
        diff.afterSelLength,
        diff.actionName,
    };
    undoStack.push_back(std::move(diff));
    return result;
}

EditorThemeColors editorThemeColors(bool dark) {
    auto rgb = [](double r, double g, double b) { return RgbColor{r, g, b}; };
    auto gray = [](double w) { return RgbColor{w, w, w}; };
    if (dark) {
        return EditorThemeColors{
            gray(0.0),
            gray(0.82),
            gray(0.16),
            rgb(0.36, 0.70, 1.0),
        };
    }
    return EditorThemeColors{
        gray(1.0),
        gray(0.14),
        gray(0.92),
        rgb(0.08, 0.44, 0.88),
    };
}

CodeLanguageVector filterCodeLanguages(const std::string &query) {
    auto all = codeLanguageItems();
    const std::string trimmed = [&] {
        std::size_t start = 0;
        while (start < query.size() && std::isspace(static_cast<unsigned char>(query[start]))) ++start;
        std::size_t end = query.size();
        while (end > start && std::isspace(static_cast<unsigned char>(query[end - 1]))) --end;
        return lowercaseAscii(query.substr(start, end - start));
    }();
    if (trimmed.empty()) return all;
    CodeLanguageVector filtered;
    filtered.reserve(all.size());
    for (auto &item : all) {
        if (lowercaseAscii(item.name).find(trimmed) != std::string::npos ||
            lowercaseAscii(item.id).find(trimmed) != std::string::npos) {
            filtered.push_back(std::move(item));
        }
    }
    return filtered;
}

std::string codeBlockLineLimitWarningText() {
    const std::string digits = std::to_string(codeBlockLineLimit());
    std::string grouped;
    grouped.reserve(digits.size() + digits.size() / 3);
    for (std::size_t i = 0; i < digits.size(); ++i) {
        if (i > 0 && (digits.size() - i) % 3 == 0) {
            grouped.push_back(',');
        }
        grouped.push_back(digits[i]);
    }
    return "You can't add more than " + grouped + " lines in a code block";
}

bool logEntryMatchesFilter(std::int32_t entryLevel, const std::string &entryCategory,
                           const std::string &entryMessage, bool showDebug,
                           std::int32_t levelFilter, const std::string &selectedCategory,
                           const std::string &searchQuery) {
    if (!showDebug && entryLevel == 0) return false;
    switch (levelFilter) {
    case 1: // info (includes debug when showDebug is true)
        if (entryLevel != 1 && entryLevel != 0) return false;
        break;
    case 2: // warning
        if (entryLevel != 2) return false;
        break;
    case 3: // error
        if (entryLevel != 3) return false;
        break;
    default: // all
        break;
    }
    if (selectedCategory != "All Categories" && entryCategory != selectedCategory) {
        return false;
    }
    if (searchQuery.empty()) return true;
    const std::string needle = lowercaseAscii(searchQuery);
    return lowercaseAscii(entryMessage).find(needle) != std::string::npos ||
           lowercaseAscii(entryCategory).find(needle) != std::string::npos;
}

} // namespace NeatelleCore
