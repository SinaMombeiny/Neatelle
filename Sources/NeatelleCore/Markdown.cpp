#include "NeatelleCore.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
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
                std::string kind, std::string value = {}) {
    if (length <= 0) return;
    if (!spans.empty() && spans.back().kind == kind && spans.back().value == value &&
        spans.back().start + spans.back().length == start) {
        spans.back().length += length;
    } else {
        spans.push_back({start, length, std::move(kind), std::move(value)});
    }
}

void parseInlineLine(std::string_view input, ParseOutput &result) {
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
        if (next > cursor) result.append(input.substr(cursor, next - cursor));
        if (next == input.size()) break;

        if (next == bold && bold + 2 < input.size() && input[bold + 2] == '*') {
            const auto close = input.find("***", bold + 3);
            if (close != std::string_view::npos && close > bold + 3) {
                const auto value = input.substr(bold + 3, close - bold - 3);
                const auto start = result.length;
                parseInlineLine(value, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "bold");
                appendSpan(result.doc.spans, start, len, "italic");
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
                const auto start = result.length;
                parseInlineLine(value, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "bold");
                cursor = close + 2;
                continue;
            }
        }

        if (next == strike) {
            const auto close = input.find("~~", strike + 2);
            if (close != std::string_view::npos && close > strike + 2) {
                const auto value = input.substr(strike + 2, close - strike - 2);
                const auto start = result.length;
                parseInlineLine(value, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "strike");
                cursor = close + 2;
                continue;
            }
        }

        if (next == underline) {
            const auto close = input.find("</u>", underline + 3);
            if (close != std::string_view::npos && close > underline + 3) {
                const auto value = input.substr(underline + 3, close - underline - 3);
                const auto start = result.length;
                parseInlineLine(value, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "underline");
                cursor = close + 4;
                continue;
            }
        }

        if (next == code && (next + 2 >= input.size() || input.substr(next, 3) != "```")) {
            const auto close = input.find('`', code + 1);
            if (close != std::string_view::npos && close > code + 1) {
                const auto value = input.substr(code + 1, close - code - 1);
                const auto start = result.length;
                result.append(value);
                appendSpan(result.doc.spans, start, utf16Length(value), "inlineCode");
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
                const auto start = result.length;
                parseInlineLine(label, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "link", std::string(destination));
                cursor = closeURL + 1;
                continue;
            }
        }

        if (next == italic && (italic + 1 >= input.size() || input[italic + 1] != '*')) {
            const auto close = input.find('*', italic + 1);
            if (close != std::string_view::npos && close > italic + 1 &&
                (close + 1 >= input.size() || input[close + 1] != '*')) {
                const auto value = input.substr(italic + 1, close - italic - 1);
                const auto start = result.length;
                parseInlineLine(value, result);
                const auto len = result.length - start;
                appendSpan(result.doc.spans, start, len, "italic");
                cursor = close + 1;
                continue;
            }
        }

        result.append(input.substr(next, 1));
        cursor = next + 1;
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
    "return","short","signed","sizeof","static","static_cast","std","string","struct",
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

std::vector<Span> syntaxSpans(const std::string &codeValue, const std::string &languageValue) {
    const std::string_view code = codeValue;
    std::string language = languageValue;
    std::transform(language.begin(), language.end(), language.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (language.empty() || language == "text" || language == "plain" || language == "plaintext") {
        return {};
    }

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

    const std::span<const std::string_view> keywords =
        isPython ? std::span<const std::string_view>(kPythonKeywords) :
        isSwift ? std::span<const std::string_view>(kSwiftKeywords) :
        isJS ? std::span<const std::string_view>(kJsKeywords) :
        isGo ? std::span<const std::string_view>(kGoKeywords) :
        isRust ? std::span<const std::string_view>(kRustKeywords) :
        isJavaCS ? std::span<const std::string_view>(kJavaCSharpKeywords) :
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
            const std::string_view word = code.substr(start, i - start);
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
                std::string lookupWord(word);
                if (isSQL || isDocker) {
                    std::transform(lookupWord.begin(), lookupWord.end(), lookupWord.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::toupper(ch)); });
                } else if (isAda || isCMake || isAsm) {
                    std::transform(lookupWord.begin(), lookupWord.end(), lookupWord.begin(),
                                   [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
                }
                if (std::ranges::contains(keywords, std::string_view(lookupWord))) {
                    kind = "keyword";
                } else if (std::ranges::contains(kBuiltinWords, word) || std::ranges::contains(kBuiltinWords, std::string_view(lookupWord))) {
                    kind = "builtin";
                }
            }
        } else {
            ++i;
        }
        if (!kind.empty()) {
            countedUnits += utf16Length(code.substr(countedBytes, start - countedBytes));
            const auto length = utf16Length(code.substr(start, i - start));
            appendSpan(spans, countedUnits, length, kind);
            countedBytes = i;
            countedUnits += length;
        }
    }
    return spans;
}

} // namespace NeatelleCore
