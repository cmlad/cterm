#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Syntax highlighting (small native tokenizer for `code`, `diff` and md fences)

enum TspSyntaxKind: UInt8 {
    case keyword, string, number, comment, type, function, punctuation, property, tag, constant, macro
    case heading, link, inserted, deleted, escape
}

/// One highlighted run over the UTF-16 view of the highlighted text.
struct TspSyntaxSpan: Equatable {
    var location: Int
    var length: Int
    var kind: TspSyntaxKind
}

enum TspSyntaxLanguage: String {
    case swift, rust, python, javascript, go, json, yaml, toml, bash, c, css, html, sql, diff, markdown
    case java, kotlin, ruby, lua, php, csharp
}

enum TspSyntaxHighlighter {
    // MARK: Palette (muted tints over cterm's monochrome base)

    private static func tint(_ color: TspColor, _ amount: CGFloat) -> TspColor {
        TspPalette.blend(color, withFraction: 1 - amount, of: TspPalette.fg)
    }

    static let keywordColor = tint(TspPalette.number, 0.95)
    static let stringColor = tint(TspPalette.success, 0.55)
    static let numberColor = tint(TspPalette.warning, 0.7)
    static let commentColor = TspPalette.dim
    static let typeColor = tint(TspPalette.srgb(0.45, 0.76, 0.80, 1), 0.7)
    static let functionColor = tint(TspPalette.link, 0.75)
    static let punctuationColor = TspPalette.muted
    static let propertyColor = TspPalette.path
    static let tagColor = tint(TspPalette.error, 0.55)
    static let macroColor = tint(TspPalette.skill, 0.6)

    static func color(for kind: TspSyntaxKind) -> TspColor {
        switch kind {
        case .keyword: return keywordColor
        case .string: return stringColor
        case .number, .constant: return numberColor
        case .comment: return commentColor
        case .type: return typeColor
        case .function: return functionColor
        case .punctuation: return punctuationColor
        case .property: return propertyColor
        case .tag: return tagColor
        case .macro: return macroColor
        case .heading: return keywordColor
        case .link: return TspPalette.link
        case .inserted: return TspPalette.success
        case .deleted: return TspPalette.error
        case .escape: return numberColor
        }
    }

    // MARK: Language resolution

    private static let aliases: [String: TspSyntaxLanguage] = [
        "swift": .swift,
        "rs": .rust, "rust": .rust,
        "py": .python, "python": .python, "python3": .python, "pyi": .python,
        "js": .javascript, "jsx": .javascript, "javascript": .javascript, "mjs": .javascript, "cjs": .javascript,
        "ts": .javascript, "tsx": .javascript, "typescript": .javascript, "mts": .javascript, "cts": .javascript,
        "typescriptreact": .javascript, "javascriptreact": .javascript,
        "go": .go, "golang": .go,
        "json": .json, "jsonc": .json, "json5": .json, "jsonl": .json,
        "yaml": .yaml, "yml": .yaml,
        "toml": .toml, "ini": .toml, "cfg": .toml, "conf": .toml,
        "sh": .bash, "bash": .bash, "zsh": .bash, "shell": .bash, "console": .bash, "fish": .bash,
        "dockerfile": .bash, "docker": .bash, "makefile": .bash, "make": .bash, "just": .bash, "justfile": .bash,
        "c": .c, "h": .c, "cpp": .c, "cc": .c, "cxx": .c, "c++": .c, "hpp": .c, "hh": .c, "hxx": .c,
        "objc": .c, "m": .c, "mm": .c, "cuda": .c, "cu": .c, "metal": .c,
        "css": .css, "scss": .css, "sass": .css, "less": .css,
        "html": .html, "htm": .html, "xml": .html, "svg": .html, "xhtml": .html, "vue": .html, "plist": .html,
        "sql": .sql, "psql": .sql, "mysql": .sql, "sqlite": .sql,
        "diff": .diff, "patch": .diff,
        "md": .markdown, "markdown": .markdown, "mdx": .markdown,
        "java": .java, "kt": .kotlin, "kts": .kotlin, "kotlin": .kotlin, "scala": .kotlin,
        "rb": .ruby, "ruby": .ruby, "lua": .lua, "luau": .lua, "php": .php,
        "cs": .csharp, "csharp": .csharp,
    ]

    private static let basenames: [String: TspSyntaxLanguage] = [
        "dockerfile": .bash, "containerfile": .bash, "makefile": .bash, "gnumakefile": .bash, "justfile": .bash,
        ".bashrc": .bash, ".zshrc": .bash, ".profile": .bash, "cargo.lock": .toml, "go.mod": .go,
    ]

    /// `lang` wins over `path`; unknown names yield nil (plain text).
    static func language(lang: String?, path: String?) -> TspSyntaxLanguage? {
        if let lang = lang?.trimmingCharacters(in: .whitespaces).lowercased(), !lang.isEmpty {
            if let hit = aliases[lang] { return hit }
            return nil
        }
        guard let path, !path.isEmpty else { return nil }
        let base = (path as NSString).lastPathComponent.lowercased()
        if let hit = basenames[base] { return hit }
        if base.hasPrefix("dockerfile") { return .bash }
        let ext = (base as NSString).pathExtension
        return ext.isEmpty ? nil : aliases[ext]
    }

    // MARK: Cache

    private final class SpansBox {
        let spans: [TspSyntaxSpan]
        init(_ spans: [TspSyntaxSpan]) { self.spans = spans }
    }

    // NSCache is internally synchronized.
    private nonisolated(unsafe) static let cache: NSCache<NSString, SpansBox> = {
        let c = NSCache<NSString, SpansBox>()
        c.countLimit = 512
        return c
    }()

    /// Highlight spans for `text`, cached by (language, text).
    static func spans(for text: String, language: TspSyntaxLanguage) -> [TspSyntaxSpan] {
        guard !text.isEmpty, text.utf16.count <= 256 * 1024 else { return [] }
        let key = "\(language.rawValue)\u{0}\(text)" as NSString
        if let hit = cache.object(forKey: key) { return hit.spans }
        let units = Array(text.utf16)
        let spans: [TspSyntaxSpan]
        switch language {
        case .json: spans = scanJSON(units)
        case .yaml: spans = scanYAML(units)
        case .toml: spans = scanTOML(units)
        case .css: spans = scanCSS(units)
        case .html: spans = scanHTML(units)
        case .diff: spans = scanDiff(units)
        case .markdown: spans = scanMarkdown(units)
        default:
            var scanner = Scanner(units: units, grammar: grammar(for: language))
            spans = scanner.run()
        }
        cache.setObject(SpansBox(spans), forKey: key)
        return spans
    }

    /// Colors `attr`'s characters `[offset, offset + text.utf16.count)` with `text`'s spans.
    static func apply(
        _ spans: [TspSyntaxSpan],
        to attr: NSMutableAttributedString,
        offset: Int = 0,
        alpha: CGFloat = 1
    ) {
        let limit = attr.length
        for span in spans {
            let loc = span.location + offset
            guard loc < limit else { break }
            let len = min(span.length, limit - loc)
            guard len > 0 else { continue }
            let color = alpha < 1 ? color(for: span.kind).withAlphaComponent(alpha) : color(for: span.kind)
            attr.addAttribute(.foregroundColor, value: color, range: NSRange(location: loc, length: len))
        }
    }

    // MARK: Grammars

    struct Grammar {
        var lineComments: [[UInt16]] = []
        var blockComment: ([UInt16], [UInt16])?
        var nestedBlockComments = false
        var hashComments = false
        var keywords: Set<String> = []
        var types: Set<String> = []
        var constants: Set<String> = []
        var tripleQuotes = false
        var backtickStrings = false
        var singleQuoteStrings = true
        var caseInsensitive = false
        var dollarVariables = false
        var atAttributes = false
        var rustSyntax = false
        var preprocessor = false
        var pythonPrefixes = false
        var pascalTypes = true
        var dollarInIdentifiers = false
        var functionKeywords: Set<String> = []
        var typeKeywords: Set<String> = []
    }

    private static func u(_ s: String) -> [UInt16] { Array(s.utf16) }
    private static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

    private static let grammars: [TspSyntaxLanguage: Grammar] = {
        var out: [TspSyntaxLanguage: Grammar] = [:]
        let slashes = [u("//")]
        let cBlock = (u("/*"), u("*/"))

        var swift = Grammar(lineComments: slashes, blockComment: cBlock, nestedBlockComments: true)
        swift.keywords = words("associatedtype class deinit enum extension fileprivate func import init inout internal let open operator private precedencegroup protocol public rethrows static struct subscript typealias var break case catch continue default defer do else fallthrough for guard if in repeat return throw switch where while as is try await async throws actor some any self Self super get set willSet didSet mutating nonmutating override final lazy weak unowned required convenience dynamic indirect isolated nonisolated consuming borrowing macro")
        swift.constants = words("true false nil")
        swift.types = words("Int Int8 Int16 Int32 Int64 UInt UInt8 UInt16 UInt32 UInt64 Double Float CGFloat Bool String Character Void Never Any AnyObject")
        swift.tripleQuotes = true
        swift.singleQuoteStrings = false
        swift.atAttributes = true
        swift.functionKeywords = ["func"]
        swift.typeKeywords = words("class struct enum protocol extension typealias actor")
        out[.swift] = swift

        var rust = Grammar(lineComments: slashes, blockComment: cBlock, nestedBlockComments: true)
        rust.keywords = words("as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while yield macro_rules union")
        rust.constants = words("true false None Some Ok Err")
        rust.types = words("i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize f32 f64 bool char str String Vec Option Result Box")
        rust.singleQuoteStrings = false
        rust.rustSyntax = true
        rust.functionKeywords = ["fn"]
        rust.typeKeywords = words("struct enum trait type impl union")
        out[.rust] = rust

        var python = Grammar(hashComments: true)
        python.keywords = words("and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case self cls print")
        python.constants = words("True False None")
        python.types = words("int float str bool list dict set tuple bytes object type")
        python.tripleQuotes = true
        python.atAttributes = true
        python.pythonPrefixes = true
        python.functionKeywords = ["def"]
        python.typeKeywords = ["class"]
        out[.python] = python

        var js = Grammar(lineComments: slashes, blockComment: cBlock)
        js.keywords = words("async await break case catch class const continue debugger default delete do else export extends finally for from function get if import in instanceof let new of return set static super switch this throw try typeof var void while with yield as interface type enum implements namespace declare abstract private protected public readonly keyof satisfies infer is")
        js.constants = words("true false null undefined NaN Infinity")
        js.types = words("string number boolean any unknown never object void bigint symbol")
        js.backtickStrings = true
        js.atAttributes = true
        js.dollarInIdentifiers = true
        js.functionKeywords = ["function"]
        js.typeKeywords = words("class interface type enum extends implements")
        out[.javascript] = js

        var go = Grammar(lineComments: slashes, blockComment: cBlock)
        go.keywords = words("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var")
        go.constants = words("true false nil iota")
        go.types = words("int int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 uintptr float32 float64 complex64 complex128 bool byte rune string error any")
        go.backtickStrings = true
        go.singleQuoteStrings = false
        go.functionKeywords = ["func"]
        go.typeKeywords = ["type"]
        out[.go] = go

        var bash = Grammar(hashComments: true)
        bash.keywords = words("if then else elif fi case esac for while until do done in function return local export readonly declare unset break continue select time source alias set shift exit eval exec trap FROM RUN CMD COPY ADD ENV ARG WORKDIR ENTRYPOINT EXPOSE USER VOLUME LABEL")
        bash.constants = words("true false")
        bash.dollarVariables = true
        bash.pascalTypes = false
        out[.bash] = bash

        var c = Grammar(lineComments: slashes, blockComment: cBlock)
        c.keywords = words("auto break case const continue default do else enum extern for goto if inline register restrict return sizeof static struct switch typedef union volatile while class namespace template typename public private protected virtual override final new delete this operator using friend constexpr noexcept nullptr_t try catch throw explicit mutable static_cast dynamic_cast reinterpret_cast const_cast decltype concept requires co_await co_return co_yield @interface @implementation @end @property")
        c.constants = words("true false NULL nullptr YES NO nil")
        c.types = words("void char short int long float double signed unsigned bool size_t ssize_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t auto std string vector")
        c.singleQuoteStrings = false
        c.preprocessor = true
        c.typeKeywords = words("struct class enum union typename")
        out[.c] = c

        var sql = Grammar(lineComments: [u("--")], blockComment: cBlock)
        sql.keywords = words("select from where and or not insert into values update set delete create table drop alter add column index view join left right inner outer full cross on as group by order having limit offset union all distinct case when then else end is null in like between exists primary key foreign references default unique check constraint begin commit rollback transaction with returning asc desc if replace trigger function procedure returns language cascade")
        sql.constants = words("true false null")
        sql.types = words("int integer bigint smallint text varchar char boolean bool real float double numeric decimal date time timestamp timestamptz json jsonb blob uuid serial")
        sql.caseInsensitive = true
        sql.pascalTypes = false
        out[.sql] = sql

        var java = Grammar(lineComments: slashes, blockComment: cBlock)
        java.keywords = words("abstract assert break case catch class const continue default do else enum extends final finally for goto if implements import instanceof interface native new package private protected public return static strictfp super switch synchronized this throw throws transient try volatile while var record sealed permits yield")
        java.constants = words("true false null")
        java.types = words("void boolean byte char short int long float double String Object")
        java.singleQuoteStrings = false
        java.atAttributes = true
        java.typeKeywords = words("class interface enum record extends implements")
        out[.java] = java
        var csharp = java
        csharp.keywords.formUnion(words("namespace using readonly ref out in params async await get set init virtual override sealed partial struct event delegate operator implicit explicit is as typeof nameof lock base internal"))
        out[.csharp] = csharp

        var kotlin = Grammar(lineComments: slashes, blockComment: cBlock, nestedBlockComments: true)
        kotlin.keywords = words("as break class continue do else for fun if in interface is object package return super this throw try typealias val var when while by catch constructor init companion data enum sealed open override private protected public internal abstract final lateinit suspend inline import def trait extends with match case lazy implicit")
        kotlin.constants = words("true false null")
        kotlin.tripleQuotes = true
        kotlin.singleQuoteStrings = false
        kotlin.atAttributes = true
        kotlin.functionKeywords = ["fun", "def"]
        kotlin.typeKeywords = words("class interface object trait")
        out[.kotlin] = kotlin

        var ruby = Grammar(hashComments: true)
        ruby.keywords = words("alias and begin break case class def defined do else elsif end ensure for if in module next not or redo rescue retry return self super then undef unless until when while yield require require_relative attr_accessor attr_reader puts")
        ruby.constants = words("true false nil")
        ruby.functionKeywords = ["def"]
        ruby.typeKeywords = words("class module")
        out[.ruby] = ruby

        var lua = Grammar(lineComments: [u("--")])
        lua.keywords = words("and break do else elseif end for function goto if in local not or repeat return then until while")
        lua.constants = words("true false nil")
        lua.functionKeywords = ["function"]
        out[.lua] = lua

        var php = Grammar(lineComments: slashes, blockComment: cBlock, hashComments: true)
        php.keywords = words("abstract and array as break case catch class clone const continue declare default do echo else elseif empty enddeclare endfor endforeach endif endswitch endwhile extends final finally fn for foreach function global if implements include instanceof interface isset list match namespace new or print private protected public readonly require return static switch throw trait try unset use var while yield")
        php.constants = words("true false null TRUE FALSE NULL")
        php.dollarVariables = true
        php.functionKeywords = ["function", "fn"]
        php.typeKeywords = words("class interface trait extends implements")
        out[.php] = php
        return out
    }()

    private static func grammar(for language: TspSyntaxLanguage) -> Grammar {
        grammars[language] ?? Grammar()
    }

    // MARK: Character classes

    @inline(__always) static func isIdentStart(_ c: UInt16) -> Bool {
        (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c >= 0x80
    }

    @inline(__always) static func isIdentPart(_ c: UInt16) -> Bool {
        isIdentStart(c) || (c >= 48 && c <= 57)
    }

    @inline(__always) static func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }

    @inline(__always) static func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 13 }

    @inline(__always) static func isPunct(_ c: UInt16) -> Bool {
        (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
    }

    static let newline: UInt16 = 10

    // MARK: Generic scanner

    private struct Scanner {
        let units: [UInt16]
        let grammar: Grammar
        var spans: [TspSyntaxSpan] = []
        var lastWord = ""

        init(units: [UInt16], grammar: Grammar) {
            self.units = units
            self.grammar = grammar
            spans.reserveCapacity(units.count / 4)
        }

        mutating func emit(_ start: Int, _ end: Int, _ kind: TspSyntaxKind) {
            guard end > start else { return }
            if let last = spans.last, last.kind == kind, last.location + last.length == start, kind == .punctuation {
                spans[spans.count - 1].length += end - start
                return
            }
            spans.append(TspSyntaxSpan(location: start, length: end - start, kind: kind))
        }

        func matches(_ token: [UInt16], at i: Int) -> Bool {
            guard i + token.count <= units.count else { return false }
            for (k, t) in token.enumerated() where units[i + k] != t { return false }
            return true
        }

        func lineEnd(from i: Int) -> Int {
            var j = i
            while j < units.count, units[j] != TspSyntaxHighlighter.newline { j += 1 }
            return j
        }

        func atLineStart(_ i: Int) -> Bool {
            var j = i - 1
            while j >= 0, TspSyntaxHighlighter.isSpace(units[j]) { j -= 1 }
            return j < 0 || units[j] == TspSyntaxHighlighter.newline
        }

        /// End (exclusive) of a quoted string opened at `i` with `quote`; stops at EOL unless `multiline`.
        func stringEnd(from i: Int, quote: UInt16, multiline: Bool) -> Int {
            var j = i + 1
            while j < units.count {
                let c = units[j]
                if c == 92 { j += 2; continue }
                if c == quote { return j + 1 }
                if c == TspSyntaxHighlighter.newline && !multiline { return j }
                j += 1
            }
            return units.count
        }

        func tripleEnd(from i: Int, quote: UInt16) -> Int {
            var j = i + 3
            while j + 2 < units.count {
                if units[j] == 92 { j += 2; continue }
                if units[j] == quote && units[j + 1] == quote && units[j + 2] == quote { return j + 3 }
                j += 1
            }
            return units.count
        }

        func nextNonSpace(from i: Int) -> UInt16? {
            var j = i
            while j < units.count, TspSyntaxHighlighter.isSpace(units[j]) { j += 1 }
            return j < units.count ? units[j] : nil
        }

        mutating func run() -> [TspSyntaxSpan] {
            let n = units.count
            var i = 0
            while i < n {
                let c = units[i]
                if TspSyntaxHighlighter.isSpace(c) || c == TspSyntaxHighlighter.newline { i += 1; continue }

                if let (open, close) = grammar.blockComment, matches(open, at: i) {
                    var depth = 1
                    var j = i + open.count
                    while j < n {
                        if grammar.nestedBlockComments, matches(open, at: j) { depth += 1; j += open.count; continue }
                        if matches(close, at: j) {
                            depth -= 1
                            j += close.count
                            if depth == 0 { break }
                            continue
                        }
                        j += 1
                    }
                    emit(i, min(j, n), .comment)
                    i = min(j, n)
                    continue
                }
                if grammar.lineComments.contains(where: { matches($0, at: i) }) {
                    let end = lineEnd(from: i)
                    emit(i, end, .comment)
                    i = end
                    continue
                }
                if c == 35 { // #
                    if grammar.rustSyntax, i + 1 < n, units[i + 1] == 91 || (units[i + 1] == 33 && i + 2 < n && units[i + 2] == 91) {
                        var j = i + 1
                        var depth = 0
                        while j < n {
                            if units[j] == 91 { depth += 1 } else if units[j] == 93 { depth -= 1; if depth == 0 { j += 1; break } }
                            if units[j] == TspSyntaxHighlighter.newline { break }
                            j += 1
                        }
                        emit(i, j, .macro)
                        i = j
                        continue
                    }
                    if grammar.preprocessor, atLineStart(i) {
                        var j = i + 1
                        while j < n, TspSyntaxHighlighter.isSpace(units[j]) { j += 1 }
                        while j < n, TspSyntaxHighlighter.isIdentPart(units[j]) { j += 1 }
                        emit(i, j, .macro)
                        i = j
                        continue
                    }
                    if grammar.hashComments, i == 0 || TspSyntaxHighlighter.isSpace(units[i - 1]) || units[i - 1] == TspSyntaxHighlighter.newline || units[i - 1] == 59 {
                        let end = lineEnd(from: i)
                        emit(i, end, .comment)
                        i = end
                        continue
                    }
                }
                if grammar.tripleQuotes, c == 34 || c == 39, i + 2 < n, units[i + 1] == c, units[i + 2] == c {
                    let end = tripleEnd(from: i, quote: c)
                    emit(i, end, .string)
                    i = end
                    continue
                }
                if c == 34 {
                    let end = stringEnd(from: i, quote: 34, multiline: false)
                    emit(i, end, .string)
                    i = end
                    continue
                }
                if c == 39 {
                    if grammar.singleQuoteStrings {
                        let end = stringEnd(from: i, quote: 39, multiline: grammar.dollarVariables)
                        emit(i, end, .string)
                        i = end
                        continue
                    }
                    // Char literal ('a', '\n', '\u{1F600}'), else a Rust lifetime / label.
                    if i + 2 < n, units[i + 1] != 92, units[i + 2] == 39 {
                        emit(i, i + 3, .string)
                        i += 3
                        continue
                    }
                    if i + 1 < n, units[i + 1] == 92 {
                        var j = i + 2
                        while j < n, j < i + 12, units[j] != 39, units[j] != TspSyntaxHighlighter.newline { j += 1 }
                        if j < n, units[j] == 39 {
                            emit(i, j + 1, .string)
                            i = j + 1
                            continue
                        }
                    }
                    var j = i + 1
                    while j < n, TspSyntaxHighlighter.isIdentPart(units[j]) { j += 1 }
                    emit(i, j, j > i + 1 ? .macro : .punctuation)
                    i = j
                    continue
                }
                if c == 96, grammar.backtickStrings {
                    let end = stringEnd(from: i, quote: 96, multiline: true)
                    emit(i, end, .string)
                    i = end
                    continue
                }
                if c == 36, grammar.dollarVariables, i + 1 < n {
                    let next = units[i + 1]
                    if next == 123 { // ${...}
                        var j = i + 2
                        while j < n, units[j] != 125, units[j] != TspSyntaxHighlighter.newline { j += 1 }
                        let end = min(j + 1, n)
                        emit(i, end, .property)
                        i = end
                        continue
                    }
                    if TspSyntaxHighlighter.isIdentPart(next) || [35, 63, 64, 42, 33, 36].contains(next) {
                        var j = i + 2
                        if TspSyntaxHighlighter.isIdentPart(next) {
                            while j < n, TspSyntaxHighlighter.isIdentPart(units[j]) { j += 1 }
                        }
                        emit(i, j, .property)
                        i = j
                        continue
                    }
                }
                if c == 64, grammar.atAttributes, i + 1 < n, TspSyntaxHighlighter.isIdentStart(units[i + 1]) {
                    var j = i + 1
                    while j < n, TspSyntaxHighlighter.isIdentPart(units[j]) || units[j] == 46 { j += 1 }
                    emit(i, j, .macro)
                    i = j
                    continue
                }
                if TspSyntaxHighlighter.isDigit(c) || (c == 46 && i + 1 < n && TspSyntaxHighlighter.isDigit(units[i + 1]) && (i == 0 || !TspSyntaxHighlighter.isIdentPart(units[i - 1]))) {
                    var j = i + 1
                    while j < n {
                        let d = units[j]
                        if TspSyntaxHighlighter.isIdentPart(d) { j += 1; continue }
                        if d == 46, j + 1 < n, TspSyntaxHighlighter.isDigit(units[j + 1]) { j += 1; continue }
                        if (d == 43 || d == 45), j > 0, units[j - 1] == 101 || units[j - 1] == 69, j + 1 < n, TspSyntaxHighlighter.isDigit(units[j + 1]) { j += 1; continue }
                        break
                    }
                    emit(i, j, .number)
                    i = j
                    continue
                }
                if TspSyntaxHighlighter.isIdentStart(c) || (c == 36 && grammar.dollarInIdentifiers) {
                    var j = i + 1
                    while j < n, TspSyntaxHighlighter.isIdentPart(units[j]) || (units[j] == 36 && grammar.dollarInIdentifiers) { j += 1 }
                    // String prefixes: Rust raw/byte strings, Python f/r/b strings.
                    if j < n, units[j] == 34 || units[j] == 35 || (units[j] == 39 && grammar.pythonPrefixes) {
                        let len = j - i
                        if grammar.rustSyntax, len <= 2, units[i] == 114 || units[i] == 98 {
                            if let end = rustRawStringEnd(prefixEnd: j) {
                                emit(i, end, .string)
                                i = end
                                continue
                            }
                        }
                        if grammar.pythonPrefixes, len <= 2, units[j] != 35 {
                            let prefix = String(utf16CodeUnits: Array(units[i ..< j]), count: len).lowercased()
                            if ["f", "r", "b", "u", "rb", "br", "fr", "rf"].contains(prefix) {
                                let q = units[j]
                                let end = j + 2 < n && units[j + 1] == q && units[j + 2] == q
                                    ? tripleEnd(from: j, quote: q)
                                    : stringEnd(from: j, quote: q, multiline: false)
                                emit(i, end, .string)
                                i = end
                                continue
                            }
                        }
                    }
                    let word = String(utf16CodeUnits: Array(units[i ..< j]), count: j - i)
                    let key = grammar.caseInsensitive ? word.lowercased() : word
                    let kind: TspSyntaxKind?
                    if grammar.keywords.contains(key) {
                        kind = .keyword
                    } else if grammar.constants.contains(key) {
                        kind = .constant
                    } else if grammar.types.contains(key) {
                        kind = .type
                    } else if grammar.functionKeywords.contains(lastWord) {
                        kind = .function
                    } else if grammar.typeKeywords.contains(lastWord) {
                        kind = .type
                    } else if grammar.rustSyntax, j < n, units[j] == 33 {
                        kind = .macro
                        j += 1
                    } else if nextNonSpace(from: j) == 40 {
                        kind = .function
                    } else if grammar.pascalTypes, let first = word.utf16.first, first >= 65, first <= 90 {
                        let hasLower = word.utf16.contains { $0 >= 97 && $0 <= 122 }
                        kind = hasLower ? .type : (word.utf16.count > 1 ? .constant : .type)
                    } else {
                        kind = nil
                    }
                    if let kind { emit(i, j, kind) }
                    lastWord = key
                    i = j
                    continue
                }
                if TspSyntaxHighlighter.isPunct(c) {
                    emit(i, i + 1, .punctuation)
                }
                i += 1
            }
            return spans
        }

        /// `r"…"`, `r#"…"#`, `br"…"`, `b"…"` starting after the prefix identifier.
        func rustRawStringEnd(prefixEnd: Int) -> Int? {
            let n = units.count
            var j = prefixEnd
            var hashes = 0
            while j < n, units[j] == 35 { hashes += 1; j += 1 }
            guard j < n, units[j] == 34 else { return nil }
            j += 1
            while j < n {
                if units[j] == 34 {
                    var k = 0
                    while k < hashes, j + 1 + k < n, units[j + 1 + k] == 35 { k += 1 }
                    if k == hashes { return j + 1 + hashes }
                }
                if hashes == 0, units[j] == 92 { j += 2; continue }
                j += 1
            }
            return n
        }
    }

    // MARK: Data / markup scanners

    private static func scanJSON(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        let n = units.count
        var i = 0
        while i < n {
            let c = units[i]
            if c == 34 {
                var j = i + 1
                while j < n, units[j] != 34, units[j] != newline { j += units[j] == 92 ? 2 : 1 }
                let end = min(j + 1, n)
                var k = end
                while k < n, isSpace(units[k]) { k += 1 }
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: k < n && units[k] == 58 ? .property : .string))
                i = end
            } else if c == 47, i + 1 < n, units[i + 1] == 47 {
                var j = i
                while j < n, units[j] != newline { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .comment))
                i = j
            } else if isDigit(c) || c == 45 {
                var j = i + 1
                while j < n, isDigit(units[j]) || [46, 101, 69, 43, 45].contains(units[j]) { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .number))
                i = j
            } else if isIdentStart(c) {
                var j = i + 1
                while j < n, isIdentPart(units[j]) { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .constant))
                i = j
            } else {
                if isPunct(c) { out.append(TspSyntaxSpan(location: i, length: 1, kind: .punctuation)) }
                i += 1
            }
        }
        return out
    }

    /// Calls `body(start, end)` for each line (end exclusive, newline excluded).
    private static func forEachLine(_ units: [UInt16], _ body: (Int, Int) -> Void) {
        var start = 0
        let n = units.count
        while start <= n {
            var end = start
            while end < n, units[end] != newline { end += 1 }
            body(start, end)
            start = end + 1
        }
    }

    /// Scalars on a YAML/TOML value: strings, numbers, constants, comments.
    private static func scanValue(_ units: [UInt16], _ from: Int, _ to: Int, _ out: inout [TspSyntaxSpan], constants: Set<String>) {
        var i = from
        while i < to {
            let c = units[i]
            if c == 35, i == from || isSpace(units[i - 1]) {
                out.append(TspSyntaxSpan(location: i, length: to - i, kind: .comment))
                return
            }
            if c == 34 || c == 39 {
                var j = i + 1
                while j < to, units[j] != c { j += (units[j] == 92 && c == 34) ? 2 : 1 }
                let end = min(j + 1, to)
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .string))
                i = end
                continue
            }
            if isDigit(c) || ((c == 45 || c == 43) && i + 1 < to && isDigit(units[i + 1])) {
                var j = i + 1
                while j < to, !isSpace(units[j]), units[j] != 44, units[j] != 93, units[j] != 125 { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .number))
                i = j
                continue
            }
            if isIdentStart(c) {
                var j = i + 1
                while j < to, isIdentPart(units[j]) || units[j] == 45 { j += 1 }
                let word = String(utf16CodeUnits: Array(units[i ..< j]), count: j - i)
                if constants.contains(word) {
                    out.append(TspSyntaxSpan(location: i, length: j - i, kind: .constant))
                }
                i = j
                continue
            }
            if c == 38 || c == 42, i + 1 < to, isIdentStart(units[i + 1]) { // YAML anchors/aliases
                var j = i + 1
                while j < to, isIdentPart(units[j]) || units[j] == 45 { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .macro))
                i = j
                continue
            }
            if isPunct(c) { out.append(TspSyntaxSpan(location: i, length: 1, kind: .punctuation)) }
            i += 1
        }
    }

    private static let yamlConstants: Set<String> = ["true", "false", "null", "yes", "no", "on", "off", "True", "False", "Null", "TRUE", "FALSE", "NULL"]

    private static func scanYAML(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        forEachLine(units) { start, end in
            var i = start
            while i < end, isSpace(units[i]) { i += 1 }
            guard i < end else { return }
            if units[i] == 35 {
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .comment))
                return
            }
            if end - i >= 3, units[i] == 45, units[i + 1] == 45, units[i + 2] == 45 {
                out.append(TspSyntaxSpan(location: i, length: 3, kind: .punctuation))
                return
            }
            if units[i] == 45, i + 1 == end || isSpace(units[i + 1]) {
                out.append(TspSyntaxSpan(location: i, length: 1, kind: .punctuation))
                i += 1
                while i < end, isSpace(units[i]) { i += 1 }
            }
            // key: (bare or quoted) followed by `:` + space/EOL
            var j = i
            if j < end, units[j] == 34 || units[j] == 39 {
                let q = units[j]
                j += 1
                while j < end, units[j] != q { j += 1 }
                j += 1
            } else {
                while j < end, units[j] != 58, units[j] != 35, units[j] != 34, units[j] != 39 { j += 1 }
            }
            if j < end, units[j] == 58, j + 1 == end || isSpace(units[j + 1]) {
                var keyEnd = j
                while keyEnd > i, isSpace(units[keyEnd - 1]) { keyEnd -= 1 }
                if keyEnd > i { out.append(TspSyntaxSpan(location: i, length: keyEnd - i, kind: .property)) }
                out.append(TspSyntaxSpan(location: j, length: 1, kind: .punctuation))
                i = j + 1
            }
            scanValue(units, i, end, &out, constants: yamlConstants)
        }
        return out
    }

    private static func scanTOML(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        let constants: Set<String> = ["true", "false"]
        forEachLine(units) { start, end in
            var i = start
            while i < end, isSpace(units[i]) { i += 1 }
            guard i < end else { return }
            let c = units[i]
            if c == 35 || c == 59 {
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .comment))
                return
            }
            if c == 91 {
                var j = i
                while j < end, units[j] != 35 { j += 1 }
                var close = j
                while close > i, isSpace(units[close - 1]) { close -= 1 }
                out.append(TspSyntaxSpan(location: i, length: close - i, kind: .type))
                if j < end { out.append(TspSyntaxSpan(location: j, length: end - j, kind: .comment)) }
                return
            }
            var j = i
            while j < end, units[j] != 61, units[j] != 58 { j += 1 }
            if j < end {
                var keyEnd = j
                while keyEnd > i, isSpace(units[keyEnd - 1]) { keyEnd -= 1 }
                out.append(TspSyntaxSpan(location: i, length: keyEnd - i, kind: .property))
                out.append(TspSyntaxSpan(location: j, length: 1, kind: .punctuation))
                i = j + 1
            }
            scanValue(units, i, end, &out, constants: constants)
        }
        return out
    }

    private static func scanCSS(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        let n = units.count
        var depth = 0
        var i = 0
        while i < n {
            let c = units[i]
            if c == 47, i + 1 < n, units[i + 1] == 42 {
                var j = i + 2
                while j + 1 < n, !(units[j] == 42 && units[j + 1] == 47) { j += 1 }
                let end = min(j + 2, n)
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .comment))
                i = end
                continue
            }
            if c == 47, i + 1 < n, units[i + 1] == 47 {
                var j = i
                while j < n, units[j] != newline { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .comment))
                i = j
                continue
            }
            if c == 34 || c == 39 {
                var j = i + 1
                while j < n, units[j] != c, units[j] != newline { j += units[j] == 92 ? 2 : 1 }
                let end = min(j + 1, n)
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .string))
                i = end
                continue
            }
            if c == 123 { depth += 1 } else if c == 125 { depth = max(0, depth - 1) }
            if c == 64 { // @media, @import
                var j = i + 1
                while j < n, isIdentPart(units[j]) || units[j] == 45 { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .keyword))
                i = j
                continue
            }
            if depth > 0, c == 35 || isDigit(c) || (c == 46 && i + 1 < n && isDigit(units[i + 1])) {
                var j = i + 1
                while j < n, isIdentPart(units[j]) || units[j] == 46 || units[j] == 37 { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .number))
                i = j
                continue
            }
            if isIdentStart(c) || c == 45 || (depth == 0 && (c == 46 || c == 35) && i + 1 < n && isIdentStart(units[i + 1])) {
                var j = i + 1
                while j < n, isIdentPart(units[j]) || units[j] == 45 { j += 1 }
                var k = j
                while k < n, isSpace(units[k]) { k += 1 }
                let kind: TspSyntaxKind
                if depth > 0 {
                    if k < n, units[k] == 58 { kind = .property } else if k < n, units[k] == 40 { kind = .function } else { kind = .constant }
                } else {
                    kind = (c == 46 || c == 35) ? .type : .tag
                }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: kind))
                i = j
                continue
            }
            if isPunct(c) { out.append(TspSyntaxSpan(location: i, length: 1, kind: .punctuation)) }
            i += 1
        }
        return out
    }

    private static func scanHTML(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        let n = units.count
        var i = 0
        func startsWith(_ s: String, at i: Int) -> Bool {
            let t = Array(s.utf16)
            guard i + t.count <= n else { return false }
            for k in 0 ..< t.count where units[i + k] != t[k] { return false }
            return true
        }
        while i < n {
            let c = units[i]
            if startsWith("<!--", at: i) {
                var j = i + 4
                while j < n, !startsWith("-->", at: j) { j += 1 }
                let end = min(j + 3, n)
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .comment))
                i = end
                continue
            }
            if c == 60, i + 1 < n, isIdentStart(units[i + 1]) || units[i + 1] == 47 || units[i + 1] == 33 || units[i + 1] == 63 {
                var j = i + 1
                if units[j] == 47 || units[j] == 33 || units[j] == 63 { j += 1 }
                out.append(TspSyntaxSpan(location: i, length: j - i, kind: .punctuation))
                let nameStart = j
                while j < n, isIdentPart(units[j]) || units[j] == 45 || units[j] == 58 || units[j] == 46 { j += 1 }
                out.append(TspSyntaxSpan(location: nameStart, length: j - nameStart, kind: .tag))
                // attributes until `>`
                while j < n, units[j] != 62 {
                    let a = units[j]
                    if a == 34 || a == 39 {
                        var k = j + 1
                        while k < n, units[k] != a { k += 1 }
                        let end = min(k + 1, n)
                        out.append(TspSyntaxSpan(location: j, length: end - j, kind: .string))
                        j = end
                        continue
                    }
                    if isIdentStart(a) {
                        var k = j + 1
                        while k < n, isIdentPart(units[k]) || units[k] == 45 || units[k] == 58 { k += 1 }
                        out.append(TspSyntaxSpan(location: j, length: k - j, kind: .property))
                        j = k
                        continue
                    }
                    if isPunct(a) { out.append(TspSyntaxSpan(location: j, length: 1, kind: .punctuation)) }
                    j += 1
                }
                if j < n {
                    out.append(TspSyntaxSpan(location: j, length: 1, kind: .punctuation))
                    j += 1
                }
                i = j
                continue
            }
            if c == 38 { // &amp;
                var j = i + 1
                while j < n, j < i + 10, units[j] != 59, !isSpace(units[j]) { j += 1 }
                if j < n, units[j] == 59 {
                    out.append(TspSyntaxSpan(location: i, length: j + 1 - i, kind: .escape))
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        return out
    }

    private static func scanDiff(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        forEachLine(units) { start, end in
            guard end > start else { return }
            let c = units[start]
            let kind: TspSyntaxKind?
            let header = end - start >= 3 && units[start + 1] == c && units[start + 2] == c && (c == 43 || c == 45)
            if header || (c == 64 && end - start >= 2 && units[start + 1] == 64) {
                kind = .keyword
            } else if c == 43 {
                kind = .inserted
            } else if c == 45 {
                kind = .deleted
            } else if c == 100 || c == 105 { // diff --git / index
                kind = .comment
            } else {
                kind = nil
            }
            if let kind { out.append(TspSyntaxSpan(location: start, length: end - start, kind: kind)) }
        }
        return out
    }

    private static func scanMarkdown(_ units: [UInt16]) -> [TspSyntaxSpan] {
        var out: [TspSyntaxSpan] = []
        var inFence = false
        forEachLine(units) { start, end in
            var i = start
            while i < end, isSpace(units[i]) { i += 1 }
            guard i < end else { return }
            if end - i >= 3, (units[i] == 96 && units[i + 1] == 96 && units[i + 2] == 96) || (units[i] == 126 && units[i + 1] == 126 && units[i + 2] == 126) {
                inFence.toggle()
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .punctuation))
                return
            }
            if inFence {
                out.append(TspSyntaxSpan(location: start, length: end - start, kind: .string))
                return
            }
            if units[i] == 35 {
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .heading))
                return
            }
            if units[i] == 62 {
                out.append(TspSyntaxSpan(location: i, length: end - i, kind: .comment))
                return
            }
            if (units[i] == 45 || units[i] == 42 || units[i] == 43), i + 1 < end, isSpace(units[i + 1]) {
                out.append(TspSyntaxSpan(location: i, length: 1, kind: .punctuation))
                i += 1
            }
            while i < end {
                let c = units[i]
                if c == 96 {
                    var j = i + 1
                    while j < end, units[j] != 96 { j += 1 }
                    let e = min(j + 1, end)
                    out.append(TspSyntaxSpan(location: i, length: e - i, kind: .string))
                    i = e
                    continue
                }
                if c == 91 {
                    var j = i + 1
                    while j < end, units[j] != 93 { j += 1 }
                    if j + 1 < end, units[j + 1] == 40 {
                        var k = j + 2
                        while k < end, units[k] != 41 { k += 1 }
                        let e = min(k + 1, end)
                        out.append(TspSyntaxSpan(location: i, length: e - i, kind: .link))
                        i = e
                        continue
                    }
                }
                i += 1
            }
        }
        return out
    }
}
