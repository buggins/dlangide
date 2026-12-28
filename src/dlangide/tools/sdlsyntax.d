/// Syntax highlight for SDLang files: dub.sdl
module dlangide.tools.sdlsyntax;

import dlangui.core.editable;
import dlangui.core.syntax;

/// SDLang, as DUB reads it (`dub.internal.sdlang.lexer`)
class SdlSyntaxSupport : SyntaxSupportBase {

    override protected @property dstring lineCommentStart() { return "//"d; }
    override protected @property dstring blockCommentStart() { return "/*"d; }
    override protected @property dstring blockCommentEnd() { return "*/"d; }

    /// the text ends at the caret, for `isCodeBracket()`: a raw string without an end goes on to the end of the text
    bool textIsCut;

    override void updateHighlight(dstring[] lines, TokenPropString[] props, int changeStartLine, int changeEndLine) {
        // a change can affect all following lines; the old marks of unchanged lines are still there
        foreach (ref p; props)
            p[] = TOKEN_UNKNOWN;
        auto scanner = SdlScanner(lines, props);
        scanner.textIsCut = textIsCut;
        scanner.scan();
    }

    override protected TextComment[] findComments(TextRange range) {
        auto scanner = SdlScanner(content.lines.dup);
        scanner.scan();
        TextComment[] res;
        foreach (comment; scanner.comments) {
            // the end of a line counts as a character, so a line comment at the start of `range` can end there
            if (comment.range.start < range.end && (comment.range.end > range.start
                    || (!comment.block && comment.range.end == range.start)))
                res ~= comment;
        }
        return res;
    }

    /// true if `pos` is inside of a string or another value that can have comment characters as its text
    private bool isInsideString(TextPosition pos) {
        auto scanner = SdlScanner(content.lines.dup);
        scanner.scan();
        foreach (range; scanner.strings) {
            if (range.start < pos && pos < range.end)
                return true;
        }
        return false;
    }

    /// not for a part of the lines of a string: they would get the comment characters as text
    override bool canToggleLineComment(TextRange range) {
        if (!super.canToggleLineComment(range))
            return false;
        immutable TextRange r = content.fullLinesRange(range);
        return !isInsideString(r.start) && !isInsideString(r.end);
    }

    /// not from or to the inside of a string, nor around a `*/`, which would end the comment: file patterns in strings can
    /// have it, like `"source/*/test.d"`
    override protected bool canAddBlockComment(TextRange range) {
        import std.algorithm.searching : canFind;
        if (!super.canAddBlockComment(range) || isInsideString(range.start) || isInsideString(range.end))
            return false;
        foreach (line; content.rangeText(range)) {
            if (line.canFind("*/"d))
                return false;
        }
        return true;
    }
}

private struct SdlScanner {
    private const(dstring)[] _lines;
    /// empty: only the comments are needed
    private TokenPropString[] _props;
    /// the comments, in their order
    TextComment[] comments;
    /// the strings, characters and binary values, in their order
    TextRange[] strings;
    /// see `SdlSyntaxSupport.textIsCut`
    bool textIsCut;
    /// a `\` continues the tag: the ends of lines don't end it until the next name or value
    private bool _continued;
    private int _line;
    private int _pos;

    this(const(dstring)[] lines, TokenPropString[] props = null) {
        _lines = lines;
        _props = props;
    }

    /// the rest of the current line
    private @property dstring rest() const {
        return _lines[_line][_pos .. $];
    }

    /// marks characters of the current line and goes behind them
    private void take(size_t count, ubyte category) {
        if (_line < _props.length)
            _props[_line][_pos .. _pos + count] = category;
        _pos += cast(int)count;
    }

    void scan() {
        // the next name is that of a tag, not of an attribute
        bool tagStart = true;
        while (_line < _lines.length) {
            if (_pos >= _lines[_line].length) {
                _line++;
                _pos = 0;
                if (!_continued)
                    tagStart = true;
                continue;
            }
            tagStart = scanToken(tagStart);
        }
    }

    /// marks the token at the current position; returns true if a tag can start behind it
    private bool scanToken(bool tagStart) {
        import std.algorithm.searching : startsWith;
        import std.string : stripLeft;
        import std.uni : isAlpha, isWhite;
        dstring s = rest;
        immutable dchar ch = s[0];
        if (isWhite(ch)) {
            _pos++;
            return tagStart;
        }
        if (startsLineComment(s)) {
            comments ~= TextComment(TextRange(TextPosition(_line, _pos), TextPosition(_line, _pos + cast(int)s.length)));
            take(s.length, TokenCategory.Comment);
            return tagStart;
        }
        if (s.startsWith("/*"d)) {
            scanBlockComment();
            return tagStart;
        }
        _continued = false;
        if (isAlpha(ch) || ch == '_') {
            scanName(tagStart);
            // the name of a namespace, `x:name`: a tag's name follows
            return tagStart && rest.startsWith(":"d);
        }
        switch (ch) {
            case ':':
                take(1, TokenCategory.Op);
                return tagStart;
            case '=':
                take(1, TokenCategory.Op);
                return false;
            case '{', '}', ';':
                take(1, TokenCategory.Op);
                return true;
            case '"':
            case '`':
            case '\'':
            case '[':
                immutable start = TextPosition(_line, _pos);
                scanStringValue(ch);
                strings ~= TextRange(start, TextPosition(_line, _pos));
                return false;
            case '\\': // the tag goes on in the next line with a name or value; a comment can follow
                dstring behind = s[1 .. $].stripLeft;
                _continued = !behind.length || startsLineComment(behind) || behind.startsWith("/*"d);
                take(1, _continued ? TokenCategory.Op : TokenCategory.Error);
                return tagStart;
            default:
                if (numberLength(s))
                    take(numberLength(s), isInteger(s[0 .. numberLength(s)]) ? TokenCategory.Integer : TokenCategory.Float);
                else
                    take(1, TokenCategory.Error);
                return false;
        }
    }

    private static bool startsLineComment(dstring s) {
        import std.algorithm.searching : startsWith;
        return s.startsWith("#"d) || s.startsWith("//"d) || s.startsWith("--"d);
    }

    /// marks a string, character or binary value that starts with `ch`
    private void scanStringValue(dchar ch) {
        if (ch == '"')
            scanString();
        else if (ch == '`')
            scanRawString();
        else if (ch == '[')
            scanBinary();
        else
            scanCharacter();
    }

    private static bool isBlank(dstring s) {
        import std.algorithm.searching : all;
        import std.uni : isWhite;
        return s.all!isWhite;
    }

    private void scanBlockComment() {
        import std.string : indexOf;
        immutable start = TextPosition(_line, _pos);
        take(2, TokenCategory.Comment);
        for (;;) {
            immutable ptrdiff_t end = rest.indexOf("*/"d);
            if (end >= 0) {
                take(end + 2, TokenCategory.Comment);
                comments ~= TextComment(TextRange(start, TextPosition(_line, _pos)), true, true);
                return;
            }
            take(rest.length, TokenCategory.Comment);
            if (_line + 1 >= _lines.length)
                break;
            _line++;
            _pos = 0;
        }
        comments ~= TextComment(TextRange(start, TextPosition(_line, _pos)), true, false);
    }

    private void scanName(bool tagStart) {
        import std.algorithm.searching : startsWith;
        import std.string : stripLeft;
        import std.uni : isAlpha, isNumber;
        dstring s = rest;
        size_t length = 1;
        while (length < s.length && (isAlpha(s[length]) || isNumber(s[length]) || contains("-_.$"d, s[length])))
            length++;
        dstring behind = s[length .. $];
        switch (s[0 .. length]) {
            case "true"d, "false"d, "on"d, "off"d, "null"d:
                take(length, TokenCategory.Keyword);
                return;
            default:
                break;
        }
        if (tagStart)
            take(length, TokenCategory.Keyword);
        else if (behind.startsWith(":"d) || behind.stripLeft.startsWith("="d))
            take(length, TokenCategory.Identifier_Member);
        else
            take(length, TokenCategory.Identifier);
    }

    private static bool contains(dstring s, dchar ch) {
        foreach (c; s) {
            if (c == ch)
                return true;
        }
        return false;
    }

    /// `"text"`; a `\` at the end of a line continues it in the next one
    private void scanString() {
        size_t length = 1;
        for (;;) {
            dstring s = rest;
            while (length < s.length && s[length] != '"') {
                if (s[length] == '\\' && isBlank(s[length + 1 .. $]) && _line + 1 < _lines.length)
                    break;
                length += s[length] == '\\' && length + 1 < s.length ? 2 : 1;
            }
            if (length < s.length && s[length] == '"') {
                take(length + 1, TokenCategory.String);
                return;
            }
            if (length >= s.length) { // no end
                take(s.length, TokenCategory.Error_InvalidString);
                return;
            }
            do { // empty lines behind the `\` are skipped, too
                take(rest.length, TokenCategory.String);
                _line++;
                _pos = 0;
            } while (isBlank(rest) && _line + 1 < _lines.length);
            length = 0;
        }
    }

    /// a text between backquotes, which can have more than one line
    private void scanRawString() {
        import std.string : indexOf;
        int endLine = _line;
        ptrdiff_t end = rest[1 .. $].indexOf('`');
        if (end >= 0)
            end += _pos + 1;
        while (end < 0 && endLine + 1 < _lines.length) {
            endLine++;
            end = _lines[endLine].indexOf('`');
        }
        if (end < 0 && textIsCut) {
            takeLines(endLine, _lines[endLine].length, TokenCategory.String);
            return;
        }
        if (end < 0) { // not all following lines: they would change their colors while the string is typed
            take(rest.length, TokenCategory.Error_InvalidString);
            return;
        }
        takeLines(endLine, end + 1, TokenCategory.String);
    }

    /// marks all up to `endPos` of the line `endLine`
    private void takeLines(int endLine, size_t endPos, ubyte category) {
        while (_line < endLine) {
            take(rest.length, category);
            _line++;
            _pos = 0;
        }
        take(endPos - _pos, category);
    }

    private void scanCharacter() {
        dstring s = rest;
        immutable size_t end = s.length > 1 && s[1] == '\\' ? 3 : 2;
        if (end < s.length && s[end] == '\'')
            take(end + 1, TokenCategory.Character);
        else
            take(1, TokenCategory.Error_InvalidString);
    }

    /// `[base64]`, which can have more than one line
    private void scanBinary() {
        import std.ascii : isAlphaNum;
        import std.uni : isWhite;
        int line = _line;
        size_t pos = _pos + 1;
        for (;;) {
            dstring s = _lines[line];
            while (pos < s.length && (isAlphaNum(s[pos]) || isWhite(s[pos]) || contains("+/="d, s[pos])))
                pos++;
            if (pos < s.length || line + 1 >= _lines.length)
                break;
            line++;
            pos = 0;
        }
        take(1, TokenCategory.Op);
        if (pos < _lines[line].length && _lines[line][pos] == ']') {
            takeLines(line, pos, TokenCategory.String);
            take(1, TokenCategory.Op);
        }
    }

    /// length of the number, date or time span at the start of `s`, 0 if there is none: `-1.5F`, `2026/12/31`, `1d:12:30:00`,
    /// `07:53-GMT+02:10` (the time of a date)
    private static size_t numberLength(dstring s) {
        import std.ascii : isAlphaNum, isDigit;
        import std.uni : isAlpha, isWhite;
        size_t i = s[0] == '-' ? 1 : 0;
        if (i < s.length && s[i] == '.')
            i++;
        if (i >= s.length || !isDigit(s[i]))
            return 0;
        while (i < s.length && (isAlphaNum(s[i]) || contains(".:_"d, s[i])
                || (s[i] == '/' && i + 1 < s.length && isDigit(s[i + 1]))))
            i++;
        if (contains(s[0 .. i], ':') && i + 1 < s.length && s[i] == '-' && isAlpha(s[i + 1])) { // a time zone
            while (i < s.length && !isWhite(s[i]))
                i++;
        }
        return i;
    }

    private static bool isInteger(dstring number) {
        import std.ascii : isDigit;
        foreach (i, ch; number) {
            if (!isDigit(ch) && !(i == 0 && ch == '-') && !(i + 1 == number.length && (ch == 'L' || ch == 'l')))
                return false;
        }
        return true;
    }
}

version (unittest) {
    /// a letter for each character of `text` ('.': not marked, '|': next line): k tag name or keyword, a attribute,
    /// i other name, s string, h character, n integer, f other number, o operator, c comment, E error
    package string syntaxMarks(dstring text, SyntaxSupport syntax) {
        auto content = new EditableContent(true);
        scope (exit)
            destroy(content);
        content.text = text;
        content.syntaxSupport = syntax;
        string res;
        foreach (line; 0 .. content.length) {
            if (line)
                res ~= '|';
            foreach (p; content.lineTokenProps(line)) {
                switch (p) {
                    case TokenCategory.Keyword: res ~= 'k'; break;
                    case TokenCategory.Identifier_Member: res ~= 'a'; break;
                    case TokenCategory.Identifier: res ~= 'i'; break;
                    case TokenCategory.String: res ~= 's'; break;
                    case TokenCategory.Character: res ~= 'h'; break;
                    case TokenCategory.Integer: res ~= 'n'; break;
                    case TokenCategory.Float: res ~= 'f'; break;
                    case TokenCategory.Op: res ~= 'o'; break;
                    case TokenCategory.Comment: res ~= 'c'; break;
                    case TOKEN_UNKNOWN: res ~= '.'; break;
                    default:
                        assert(tokenCategory(p) == TokenCategory.Error);
                        res ~= 'E';
                        break;
                }
            }
        }
        return res;
    }

    package void checkSyntaxMarks(dstring text, SyntaxSupport syntax, string expected, size_t line, string file) {
        import core.exception : AssertError;
        immutable string res = syntaxMarks(text, syntax);
        if (res != expected)
            throw new AssertError(res ~ " instead of " ~ expected, file, line);
    }
}

unittest {
    static void check(dstring text, string expected, size_t line = __LINE__) {
        checkSyntaxMarks(text, new SdlSyntaxSupport(), expected, line, __FILE__);
    }
    check(`name "a b"`, `kkkk.sssss`);
    check(`dep "a" version="~>1.0" optional=true`, `kkk.sss.aaaaaaaosssssss.aaaaaaaaokkkk`);
    check(`x:ddoxTool "a" ns:b = 1`, `kokkkkkkkk.sss.aaoa.o.n`);
    check("a {\n b 1; c 2 }", `k.o|.k.no.k.n.o`);
    check("a b \\\n c=1\nd", `k.i.o|.aon|k`);
    check(`"anonymous" off`, `sssssssssss.kkk`);
    check(`a-b.c$ on.x`, `kkkkkk.iiii`);
    // comments
    check("a 1 // b\n# \"c\n-- /* d\ne-- f", `k.n.cccc|cccc|ccccccc|kkk.i`);
    check("a /* b\n// c\n */ d=1", `k.cccc|cccc|ccc.aon`);
    check("/* a\nb", `cccc|c`);
    check(`s "src/*/a.d" "//"`, `k.sssssssssss.ssss`);
    // strings
    check(`a "b\"c\\" 'd' '\'' '`, `k.ssssssss.hhh.hhhh.E`);
    check("a \"b \\\n c\" 1\nd", `k.ssss|sss.n|k`);
    check("a \"b\nc 1", `k.EE|k.n`);
    check("a `b\\\n\"c` 1", `k.sss|sss.n`);
    check("a `b\nc 1", `k.EE|k.n`);
    // numbers, dates, time spans
    check(`a -5 5L .5 1.5BD 1e 2026/12/31 -1d:12:30:00.5 1//`, `k.nn.nn.ff.fffff.ff.ffffffffff.ffffffffffffff.ncc`);
    check(`a 2013/2/22 07:53-GMT+02:10 b=1`, `k.fffffffff.fffffffffffffff.aon`);
    // continued lines: a comment behind the `\`, comments and empty lines before the next value
    check("a \"b\" \\ // c\n d=1", `k.sss.o.cccc|.aon`);
    check("a 1 \\\n//2 \\\n\n b=1\nc", `k.n.o|ccccc||.aon|k`);
    check("a 1 \\ b\nc", `k.n.E.i|k`);
    check("a \"b \\\n\n  \nc\" d=1", `k.ssss||ss|ss.aon`);
    // binary data
    check("a [YWJj\n ZA==] b=1", `k.ossss|ssssso.aon`);
    check("a [b\nc \"d\"", `k.oi|k.sss`);
    // errors
    check(`a ( - \ b`, `k.E.E.E.i`);
    check(""d, ``);
}

/// comments
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    auto syntax = new SdlSyntaxSupport;
    content.syntaxSupport = syntax;
    static TextRange range(int line, int pos, int endLine, int endPos) {
        return TextRange(TextPosition(line, pos), TextPosition(endLine, endPos));
    }
    content.text = "a 1\nb \"src/*/x\"\nc 2"d;
    syntax.toggleLineComment(range(0, 0, 1, 1), null);
    assert(content.lines == ["//a 1"d, "//b \"src/*/x\"", "c 2"]);
    syntax.toggleLineComment(range(0, 0, 1, 1), null);
    assert(content.lines == ["a 1"d, "b \"src/*/x\"", "c 2"]);
    // a pattern would end the comment
    assert(!syntax.canToggleBlockComment(range(0, 0, 2, 3)) && syntax.canToggleBlockComment(range(2, 0, 2, 3)));
    syntax.toggleBlockComment(range(2, 0, 2, 3), null);
    assert(content.lines[2] == "/*c 2*/"d);
    syntax.toggleBlockComment(range(2, 3, 2, 3), null);
    assert(content.lines[2] == "c 2"d);
    // not a part of a string
    content.text = "a \"bcd\"\nb `c\nd\n` 1"d;
    assert(!syntax.canToggleBlockComment(range(0, 4, 0, 5)) && !syntax.canToggleBlockComment(range(0, 0, 0, 4)));
    assert(syntax.canToggleBlockComment(range(0, 2, 0, 7)) && syntax.canToggleBlockComment(range(1, 0, 3, 1)));
    assert(!syntax.canToggleLineComment(range(2, 0, 2, 1)) && !syntax.canToggleLineComment(range(1, 0, 1, 1)));
    assert(syntax.canToggleLineComment(range(0, 4, 0, 4)) && syntax.canToggleLineComment(range(1, 0, 3, 1)));
    // not inside of a line comment
    content.text = "a // b c"d;
    assert(!syntax.canToggleBlockComment(range(0, 5, 0, 6)));
}
