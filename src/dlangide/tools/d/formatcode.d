/// Formatting of D code with dfmt (#126): the settings, and a check that the code stays the same
module dlangide.tools.d.formatcode;

import dfmt.config : Config;
import dlangide.tools.d.renamesymbol : LinesEdit;
import dlangui.core.editable : TextPosition;

/// what is used if the project's `.editorconfig` doesn't say it
struct FormatDefaults {
    int tabSize = 4;
    bool useSpaces = true;
}

struct FormatResult {
    /// the formatted code, null if there is an `error`
    string text;
    FormatError error;
    /// the place of the error, or of code that can't be read although all was formatted; from 1, 0 if there is none
    int line;
    /// the message of the parser for `line`
    string message;
}

enum FormatError {
    none,
    /// a string without an end, for example
    unreadable,
    /// dfmt would change more than spaces and line breaks: `@safereturn` for `@safe return`
    codeChanged
}

/// `text` has "\n" line ends, and so has the result
FormatResult formatCode(string text, string fileName, FormatDefaults defaults) {
    import std.string : stripRight;
    immutable size_t end = formattedLength(text);
    string code = text[0 .. end].stripRight;
    if (!code.length)
        return FormatResult(text);
    string rest = end < text.length ? text[code.length .. $] : null;
    FormatResult res = formatAll(rest ? code : text, fileName, defaults);
    if (rest && res.text)
        res.text = res.text.stripRight ~ rest;
    if (!res.error) {
        if (immutable int line = changedCodeLine(text, res.text))
            return FormatResult(null, FormatError.codeChanged, line);
    }
    return res;
}

/// The end of the text that dfmt can format. Not what follows `__EOF__`: that isn't code. And no `dfmt off` at the end: dfmt 0.15.2
/// never returns then
private size_t formattedLength(string text) {
    import dparse.lexer : byToken, LexerConfig, StringBehavior, StringCache, tok, WhitespaceBehavior;
    import std.algorithm : canFind;
    LexerConfig config;
    config.stringBehavior = StringBehavior.source;
    config.whitespaceBehavior = WhitespaceBehavior.skip;
    auto cache = StringCache(StringCache.defaultBucketCount);
    size_t res = text.length;
    bool isOff;
    foreach (t; byToken(sourceOf(text), config, &cache)) {
        if (t.type == tok!"__EOF__")
            return isOff ? res : t.index;
        immutable bool turnsOff = t.type == tok!"comment" && t.text.canFind("dfmt off");
        if (turnsOff && !isOff) // of several at the end, the first
            res = t.index;
        isOff = turnsOff;
    }
    return isOff ? res : text.length;
}

/// For the lexer of libdparse: it reads behind the end if a string or character without an end is the last in the text
private ubyte[] sourceOf(string text) {
    return cast(ubyte[])(text ~ "\n").dup;
}

/// As dfmt's `format`, which prints the errors of the parser: that fails in a Windows program without a console
private FormatResult formatAll(string text, string fileName, FormatDefaults defaults) {
    import dfmt.ast_info : ASTInformation, FormatVisitor;
    import dfmt.editorconfig : EOL;
    import dfmt.formatter : generateDepthInfo, TokenFormatter;
    import dparse.lexer : byToken, getTokensForParser, LexerConfig, StringBehavior, StringCache, Token, WhitespaceBehavior;
    import dparse.parser : parseModule;
    import dparse.rollback_allocator : RollbackAllocator;
    import std.array : Appender, appender;
    Config config = formatConfig(fileName, defaults);
    config.end_of_line = EOL.lf;
    LexerConfig lexerConfig;
    lexerConfig.stringBehavior = StringBehavior.source;
    lexerConfig.whitespaceBehavior = WhitespaceBehavior.skip;
    auto cache = StringCache(StringCache.defaultBucketCount);
    ubyte[] source = sourceOf(text);

    auto tokens = appender!(Token[]);
    auto range = byToken(source, lexerConfig, &cache);
    for (; !range.empty; range.popFront())
        tokens ~= range.front;
    if (range.messages.length)
        return FormatResult(null, FormatError.unreadable, firstUnreadLine(text, tokens[], cast(int)range.messages[0].line), range.messages[0].message);

    FormatResult res = incompleteCode(tokens[]);
    if (res.error)
        return res;
    RollbackAllocator allocator;
    ASTInformation info;
    auto visitor = new FormatVisitor(&info);
    // an error can be in correct code, too: the parser doesn't know all of the newest D
    visitor.visit(parseModule(getTokensForParser(source, lexerConfig, &cache), fileName, &allocator,
        (string file, size_t line, size_t column, string message, bool isError) {
            if (isError && !res.line) {
                res.line = cast(int)line;
                res.message = message;
            }
        }));
    info.cleanup();
    auto output = appender!string;
    auto formatter = TokenFormatter!(Appender!string)(source, tokens[], generateDepthInfo(tokens[]), output, &info, &config);
    formatter.format();
    res.text = output[];
    return res;
}

/// The line where the first token begins that the lexer can't read, else `line` of its message. That one is where the token ends, which can
/// be behind the text, and the token itself can have the place of the one before
private int firstUnreadLine(Token)(string text, const(Token)[] tokens, int line) {
    import dparse.lexer : str, tok;
    import std.algorithm : count, countUntil, min;
    import std.string : stripLeft;
    ptrdiff_t i = tokens.countUntil!(t => t.type == tok!"");
    if (i < 0)
        return line;
    size_t start;
    if (i > 0)
        start = min(text.length, tokens[i - 1].index + (tokens[i - 1].text.length ? tokens[i - 1].text.length : str(tokens[i - 1].type).length));
    start = text.length - text[start .. $].stripLeft.length;
    return cast(int)text[0 .. start].count('\n') + 1;
}

/// The brackets must match, and the code must have an end: dfmt and libdparse read behind the last token otherwise, and the
/// indentation would be wrong
private FormatResult incompleteCode(Token)(const(Token)[] tokens) {
    import dparse.lexer : str, tok;
    import std.algorithm : among;
    enum size_t MAX_DEPTH = 60; // dfmt has space for 256 indents, and some brackets have several
    static FormatResult error(const Token token, string message) {
        return FormatResult(null, FormatError.unreadable, cast(int)token.line, message);
    }
    const(Token)[] open;
    size_t last = size_t.max;
    foreach (i, ref t; tokens) {
        if (t.type.among(tok!"comment", tok!"specialTokenSequence", tok!"scriptLine"))
            continue;
        last = i;
        if (t.type.among(tok!"(", tok!"[", tok!"{")) {
            open ~= t;
            if (open.length > MAX_DEPTH)
                return error(t, "too many brackets in each other");
        } else if (t.type.among(tok!")", tok!"]", tok!"}")) {
            immutable opening = t.type == tok!")" ? tok!"(" : t.type == tok!"]" ? tok!"[" : tok!"{";
            if (!open.length || open[$ - 1].type != opening)
                return error(open.length ? open[$ - 1] : t, "`" ~ str(open.length ? open[$ - 1].type : t.type) ~ "` has no counterpart");
            open = open[0 .. $ - 1];
        }
    }
    if (open.length)
        return error(open[$ - 1], "`" ~ str(open[$ - 1].type) ~ "` has no counterpart");
    if (last != size_t.max && !tokens[last].type.among(tok!";", tok!"}", tok!":"))
        return error(tokens[last], "`;` expected");
    return FormatResult();
}

/// the line of `text` where `formatted` has other code or another comment, 0 if only spaces and line breaks are different
private int changedCodeLine(string text, string formatted) {
    import dparse.lexer : byToken, LexerConfig, str, StringBehavior, StringCache, tok, WhitespaceBehavior;
    import std.algorithm : count, equal, filter;
    import std.uni : isWhite;
    LexerConfig config;
    config.stringBehavior = StringBehavior.source;
    config.whitespaceBehavior = WhitespaceBehavior.skip;
    auto cache = StringCache(StringCache.defaultBucketCount);
    auto before = byToken(sourceOf(text), config, &cache);
    auto after = byToken(sourceOf(formatted), config, &cache);
    static auto visible(string s) {
        return s.filter!(ch => !isWhite(ch));
    }
    for (; !before.empty && !after.empty; before.popFront(), after.popFront()) {
        immutable bool same = before.front.type == after.front.type && (before.front.type == tok!"comment"
            ? equal(visible(before.front.text), visible(after.front.text)) : before.front.text == after.front.text);
        if (!same)
            return cast(int)before.front.line;
    }
    if (!before.empty)
        return cast(int)before.front.line;
    // the end after __EOF__ isn't read as tokens
    if (!after.empty || !equal(visible(text), visible(formatted)))
        return cast(int)text.count('\n') + 1;
    return 0;
}

/// dfmt's style with `defaults`, changed by the `.editorconfig` files for `fileName`
package Config formatConfig(string fileName, FormatDefaults defaults) {
    import dfmt.editorconfig : IndentStyle;
    import std.path : isAbsolute;
    Config res;
    res.initializeWithDefaults();
    res.indent_size = res.tab_width = defaults.tabSize;
    res.indent_style = defaults.useSpaces ? IndentStyle.space : IndentStyle.tab;
    if (fileName.isAbsolute) {
        Config found = editorConfigFor(fileName);
        if (found.tab_width == -1)
            found.tab_width = found.indent_size;
        else if (found.indent_size == -1)
            found.indent_size = found.tab_width;
        found.pattern = "*";
        res.merge(found, "x.d");
    }
    if (res.dfmt_soft_max_line_length > res.max_line_length)
        res.dfmt_soft_max_line_length = res.max_line_length;
    return res;
}

/// Not dfmt's `getConfigFor`: that fails for values it doesn't know, such as `max_line_length = off`, in a section for other files, too
private Config editorConfigFor(string fileName) {
    import dlangui.core.logger : Log;
    import std.file : exists, readText;
    import std.path : buildPath, dirName;
    Config[][] sections; // of the nearest directory first
    for (string dir = dirName(fileName);; dir = dirName(dir)) {
        string file = buildPath(dir, ".editorconfig");
        bool isRoot;
        if (exists(file)) {
            try {
                sections ~= readEditorConfig(readText(file), fileName[dir.length .. $], isRoot);
            } catch (Exception e) { // not readable, or not UTF-8: formatted without it
                Log.w("cannot read ", file, ": ", e.msg);
            }
        }
        if (isRoot || dirName(dir) == dir)
            break;
    }
    Config res;
    foreach_reverse (list; sections)
        foreach (ref section; list)
            res.merge(section, "x.d");
    return res;
}

/// the sections for a file; `path`: the file's, from the directory of the `.editorconfig`
private Config[] readEditorConfig(string text, string path, out bool isRoot) {
    import std.algorithm : findSplit, startsWith;
    import std.string : lineSplitter, strip, toLower;
    if (text.startsWith("\uFEFF"))
        text = text["\uFEFF".length .. $];
    path = path.slashes;
    if (path.startsWith("/"))
        path = path[1 .. $];
    Config[] res;
    bool isInSection, isMatch;
    foreach (line; text.lineSplitter) {
        line = line.strip;
        if (!line.length || line[0] == '#' || line[0] == ';')
            continue;
        if (line[0] == '[') {
            isInSection = true;
            isMatch = matches(path, line[1 .. $].withoutComment.untilLast(']'));
            if (isMatch) {
                res ~= Config();
                res[$ - 1].pattern = "*";
            }
            continue;
        }
        auto parts = line.findSplit("=");
        string name = parts[0].strip.toLower;
        string value = parts[2].withoutComment.toLower;
        if (!isInSection)
            isRoot |= name == "root" && value == "true";
        else if (isMatch)
            setValue(res[$ - 1], name, value);
    }
    return res;
}

/// `pattern`: of a section
private bool matches(string path, string pattern) {
    import dfmt.globmatch_editorconfig : globMatchEditorConfig;
    import std.algorithm : any, balancedParens, canFind;
    import std.path : baseName;
    if (!balancedParens(pattern, '[', ']') || !balancedParens(pattern, '{', '}')) // an assert of globMatchEditorConfig
        return false;
    if (pattern.canFind('/'))
        pattern = pattern[0] == '/' ? pattern[1 .. $] : pattern;
    else
        path = path.baseName;
    size_t count;
    return expandBraces(pattern, count).any!(p => path.globMatchEditorConfig(p));
}

/// `{a,{b,c}}d`: ad, bd and cd. globMatchEditorConfig fails for braces in braces
private string[] expandBraces(string pattern, ref size_t count) {
    import std.array : split;
    import std.string : indexOf, lastIndexOf;
    enum size_t MAX_COUNT = 1000;
    immutable ptrdiff_t end = pattern.indexOf('}');
    if (end < 0)
        return ++count > MAX_COUNT ? null : [pattern];
    immutable ptrdiff_t start = pattern[0 .. end].lastIndexOf('{');
    if (start < 0) // `}{`
        return null;
    string[] res;
    foreach (part; pattern[start + 1 .. end].split(",")) {
        if (count > MAX_COUNT)
            break;
        res ~= expandBraces(pattern[0 .. start] ~ part ~ pattern[end + 1 .. $], count);
    }
    return res;
}

private string slashes(string path) {
    import std.array : replace;
    version (Windows)
        return path.replace('\\', '/');
    else
        return path;
}

private string withoutComment(string s) {
    import std.algorithm : findSplit;
    import std.string : strip;
    return s.findSplit(" #")[0].findSplit(" ;")[0].strip;
}

private string untilLast(string s, char ch) {
    import std.string : lastIndexOf;
    immutable ptrdiff_t end = s.lastIndexOf(ch);
    return end >= 0 ? s[0 .. end] : s;
}

/// unknown names and values are ignored
private void setValue(ref Config config, string name, string value) {
    import dfmt.editorconfig : FieldNameTuple, OptionalBoolean;
    import std.conv : ConvException, to;
    static foreach (FIELD; FieldNameTuple!Config) {{
        alias T = typeof(__traits(getMember, config, FIELD));
        static if (FIELD != "pattern" && FIELD != "root") {
            if (name == FIELD) {
                static if (is(T == OptionalBoolean)) {
                    if (value == "true" || value == "false")
                        __traits(getMember, config, FIELD) = value == "true" ? OptionalBoolean.t : OptionalBoolean.f;
                } else {
                    try {
                        T converted = value.to!T;
                        static if (is(T == int)) {
                            if (converted <= 0 || converted > 1000)
                                return;
                        }
                        __traits(getMember, config, FIELD) = converted;
                    } catch (ConvException e) {
                        // e.g. `max_line_length = off`: the default stays
                    }
                }
            }
        }
    }}
}

/// lines of the old text and those that take their place; both begin with the same code
private struct Part {
    int first, next;
    int newFirst, newNext;
}

/// The code of both texts is the same, so they are cut wherever both have a line break
private Part[] partsOf(const(dstring)[] lines, const(dstring)[] newLines) {
    static struct Start {
        int line;
        size_t count; /// visible characters before the line
    }
    static Start[] starts(const(dstring)[] lines) {
        Start[] res;
        size_t count;
        foreach (i, line; lines) {
            immutable size_t visible = visibleCount(line);
            if (visible)
                res ~= Start(cast(int)i, count);
            count += visible;
        }
        return res;
    }
    Start[] before = starts(lines), after = starts(newLines);
    Part[] res = [Part(0, 0, 0, 0)];
    while (before.length && after.length) {
        if (before[0].count == after[0].count) {
            res[$ - 1].next = before[0].line;
            res[$ - 1].newNext = after[0].line;
            res ~= Part(before[0].line, 0, after[0].line, 0);
            before = before[1 .. $];
            after = after[1 .. $];
        } else if (before[0].count < after[0].count)
            before = before[1 .. $];
        else
            after = after[1 .. $];
    }
    res[$ - 1].next = cast(int)lines.length;
    res[$ - 1].newNext = cast(int)newLines.length;
    return res;
}

/// what makes `lines` to `newLines`, from top to bottom, but only for code in the lines from `first` to `last`. The lines of
/// `marks` (breakpoints, bookmarks) begin an edit, as they stay at its first line. `joined`: few edits, for an editor
LinesEdit[] formatEdits(const(dstring)[] lines, const(dstring)[] newLines, int first, int last, const(int)[] marks, bool joined = true) {
    import std.algorithm : any, equal;
    LinesEdit[] res;
    foreach (part; partsOf(lines, newLines)) {
        if (part.first > last)
            continue;
        // empty lines are in the part of the code above them: they don't select it
        if (part.first < first && !lines[first .. part.next > first ? part.next : first].any!(line => visibleCount(line) > 0))
            continue;
        if (equal(lines[part.first .. part.next], newLines[part.newFirst .. part.newNext]))
            continue;
        dstring[] replacement = newLines[part.newFirst .. part.newNext].dup;
        if (joined && res.length && res[$ - 1].lastLine + 1 == part.first && !marks.any!(line => line >= part.first && line < part.next)) {
            res[$ - 1].lastLine = part.next - 1;
            res[$ - 1].lines ~= replacement;
        } else
            res ~= LinesEdit(part.first, part.next - 1, replacement);
    }
    return joined ? joinEdits(res, lines, marks, MAX_EDITS) : res;
}

/// each edit takes some time in a large file
private enum size_t MAX_EDITS = 50;

/// at most about `count` edits: those with the fewest unchanged lines between them become one, but not if a mark would move
private LinesEdit[] joinEdits(LinesEdit[] edits, const(dstring)[] lines, const(int)[] marks, size_t count) {
    import std.algorithm : any, sort;
    if (edits.length <= count)
        return edits;
    // -1: can't be joined with the one before
    int gapBefore(size_t i) {
        immutable int next = edits[i - 1].lastLine + 1;
        return marks.any!(line => line >= next && line <= edits[i].lastLine) ? -1 : edits[i].firstLine - next;
    }
    int[] gaps;
    foreach (i; 1 .. edits.length)
        if (gapBefore(i) >= 0)
            gaps ~= gapBefore(i);
    if (!gaps.length)
        return edits;
    gaps.sort();
    immutable size_t joined = edits.length - count;
    immutable int longest = gaps[joined < gaps.length ? joined - 1 : $ - 1];
    LinesEdit[] res = [edits[0]];
    foreach (i; 1 .. edits.length) {
        immutable int gap = gapBefore(i);
        if (gap >= 0 && gap <= longest) {
            res[$ - 1].lines ~= lines[edits[i].firstLine - gap .. edits[i].firstLine] ~ edits[i].lines;
            res[$ - 1].lastLine = edits[i].lastLine;
        } else
            res ~= edits[i];
    }
    return res;
}

/// a file's text after formatting
struct FormattedFile {
    /// null if nothing had to be changed, or for an error
    string text;
    /// `line` is one of the new text if there is no `error`
    FormatResult result;
    /// the lines from the first change to the last one in the new text, from 0
    int firstLine;
    int lastLine;
    /// the file has only so many lines, none of those to format; -1 if it has them
    int lineCount = -1;
}

/// Formats a file's text (without a byte order mark), or only its code in the lines from `first` to `last`. Lines that stay as they are
/// keep their line ends; new ones get the line end of the first line they replace
FormattedFile formatFile(string text, string fileName, FormatDefaults defaults, int first = 0, int last = int.max) {
    import std.algorithm : endsWith, map, max, min;
    import std.array : array, join, split;
    import std.utf : toUTF32, toUTF8;
    FormattedFile res;
    string[] rawLines = text.length ? text.split('\n') : [""]; // an empty text has a line, too
    immutable bool isCrLf = rawLines.length > 1 && rawLines[0].endsWith('\r');
    static string withoutReturn(string line) {
        return line.endsWith('\r') ? line[0 .. $ - 1] : line;
    }
    string[] oldLines = rawLines.map!withoutReturn.array;
    immutable size_t lineCount = rawLines.length - (rawLines[$ - 1].length ? 0 : 1);
    if (first && first >= lineCount) {
        res.lineCount = cast(int)lineCount;
        return res;
    }
    res.result = formatCode(oldLines.join('\n'), fileName, defaults);
    if (res.result.error)
        return res;
    dstring[] lines = oldLines.map!(line => line.toUTF32).array;
    dstring[] formatted = res.result.text.length ? res.result.text.toUTF32.split('\n') : [""d];
    if (last >= lines.length)
        last = cast(int)lines.length - 1;
    string[] newLines; // with the '\r' at their end
    int next;
    foreach (edit; formatEdits(lines, formatted, first, last, null, false)) {
        newLines ~= rawLines[next .. edit.firstLine];
        immutable bool hasReturn = edit.firstLine + 1 < rawLines.length ? rawLines[edit.firstLine].endsWith('\r') : isCrLf;
        foreach (line; edit.lines)
            newLines ~= line.toUTF8 ~ (hasReturn ? "\r" : "");
        next = edit.lastLine + 1;
    }
    if (!next)
        return res;
    newLines ~= rawLines[next .. $];
    newLines[$ - 1] = withoutReturn(newLines[$ - 1]);
    // an edit can begin and end with lines that stay
    immutable size_t common = min(rawLines.length, newLines.length);
    size_t same, sameAtEnd;
    while (same < common && rawLines[same] == newLines[same])
        same++;
    while (sameAtEnd < common - same && rawLines[$ - 1 - sameAtEnd] == newLines[$ - 1 - sameAtEnd])
        sameAtEnd++;
    if (!sameAtEnd && !newLines[$ - 1].length)
        sameAtEnd = 1; // no line, only what is after the last line end
    // only empty lines at the end were removed: the last line that is left
    immutable size_t lastLeft = newLines.length - (newLines.length > 1 && !newLines[$ - 1].length ? 2 : 1);
    res.firstLine = cast(int)min(same, lastLeft);
    res.lastLine = max(res.firstLine, cast(int)(newLines.length - sameAtEnd) - 1);
    if (res.result.line) {
        immutable int line = res.result.line <= lines.length ? res.result.line - 1 : cast(int)lines.length - 1;
        dstring[] all = newLines.map!(l => withoutReturn(l).toUTF32).array;
        res.result.line = movedPosition(lines, all, TextPosition(line, 0)).line + 1;
    }
    res.text = newLines.join('\n');
    return res;
}

/// true if only spaces and line breaks are different
bool hasSameCode(const(dstring)[] lines, const(dstring)[] newLines) {
    import std.algorithm : equal, filter, joiner, map;
    import std.uni : isWhite;
    static auto visible(const(dstring)[] all) {
        return all.map!(line => line[]).joiner.filter!(ch => !isWhite(ch)); // `map`: DMD 2.100 can't join const strings
    }
    return equal(visible(lines), visible(newLines));
}

/// where `position` of `lines` is in `newLines`, which have the same code
TextPosition movedPosition(const(dstring)[] lines, const(dstring)[] newLines, TextPosition position) {
    import std.uni : isWhite;
    size_t count;
    foreach (line; lines[0 .. position.line])
        count += visibleCount(line);
    dstring line = lines[position.line];
    immutable size_t column = position.pos < line.length ? position.pos : line.length;
    count += visibleCount(line[0 .. column]);
    // right after a character, or in the spaces at the end of the line; else before one
    immutable bool isAfter = visibleCount(line[0 .. column]) && (!isWhite(line[column - 1]) || !visibleCount(line[column .. $]));
    immutable bool isBlank = !visibleCount(line);
    foreach (i, newLine; newLines) {
        immutable size_t visible = visibleCount(newLine);
        if (count > visible || (count == visible && !isAfter)) {
            count -= visible;
            continue;
        }
        foreach (k, ch; newLine) {
            if (isWhite(ch))
                continue;
            if (isAfter && --count == 0)
                return TextPosition(cast(int)i, cast(int)k + 1);
            if (!isAfter && count-- == 0) {
                if (isBlank && i > 0 && !visibleCount(newLines[i - 1]))
                    return TextPosition(cast(int)i - 1, 0);
                return TextPosition(cast(int)i, cast(int)k);
            }
        }
    }
    return TextPosition(cast(int)newLines.length - 1, cast(int)newLines[$ - 1].length);
}

private size_t visibleCount(const(dchar)[] line) {
    import std.algorithm : count;
    import std.uni : isWhite;
    return line.count!(ch => !isWhite(ch));
}

unittest {
    enum string TEXT = "module m;\nint  a ;\nvoid f( ) { a=1; }\n";
    FormatResult r = formatCode(TEXT, "m.d", FormatDefaults(4, true));
    static string formatted(string indent) {
        return "module m;\nint a;\nvoid f()\n{\n" ~ indent ~ "a = 1;\n}\n";
    }
    assert(!r.error && !r.line && r.text == formatted("    "), r.text);
    assert(formatCode(TEXT, "m.d", FormatDefaults(2, true)).text == formatted("  "));
    assert(formatCode(TEXT, "m.d", FormatDefaults(4, false)).text == formatted("\t"));

    r = formatCode("int a;\nauto s = \"x;\n", "m.d", FormatDefaults());
    assert(r.error == FormatError.unreadable && !r.text);
    // where it begins, not where the text ends
    foreach (code; ["int a;\nauto s = \"x;\n\n", "int a;\nauto s = `x\nb\n", "auto s =\n  \"x;\n", "auto s =\n  'ю", "int a;\nauto s = q\"EOS\nb\n",
        "int a;\nauto s = 'ab';\nint b;\n", "\n\"x"])
        assert(formatCode(code, "m.d", FormatDefaults()).line == 2, code);
    assert(formatCode("int a;\nauto x = 1.0e;\nint b;\nint c;\n", "m.d", FormatDefaults()).line == 2);
    r = formatCode("int  a;\nvoid f(int) if {\n}\n", "m.d", FormatDefaults());
    assert(!r.error && r.line == 2 && r.message.length && r.text.length);

    // code that is still typed
    static void incomplete(string code, int line) {
        FormatResult res = formatCode(code, "m.d", FormatDefaults());
        assert(res.error == FormatError.unreadable && res.line == line && res.message.length && !res.text, code);
    }
    incomplete("int a;\nvoid f( {\n}\n", 2);
    incomplete("int a;\nvoid f() {\nif (a) {\n}\n", 2);
    incomplete("int a;\n}\nint b;", 2);
    incomplete("alias f = delegate", 1);
    incomplete("struct A { int a; }\n@A(1)", 2);
    incomplete("auto s = q\"", 1);
    incomplete("auto s = 'ю", 1);

    // not code
    enum string REST = "\n__EOF__\nNotes: it's\n  - a  b\n\n";
    assert(formatCode("int  a;" ~ REST, "m.d", FormatDefaults()).text == "int a;" ~ REST);
    // dfmt doesn't return for these
    foreach (rest; ["\n// dfmt off", " // dfmt off\n", "\n/* dfmt off */\n/+ dfmt off +/\n\n", "\n// dfmt off\n\n__EOF__\n x  y"])
        assert(formatCode("int  a;" ~ rest, "m.d", FormatDefaults()).text == "int a;" ~ rest, rest);
    assert(formatCode("int  a;\n// dfmt off\nint  b;\n// dfmt off\n", "m.d", FormatDefaults()).text == "int a;\n// dfmt off\nint  b;\n// dfmt off\n");
    foreach (all; ["", "\n \n", "// dfmt off", "__EOF__\n x"])
        assert(formatCode(all, "m.d", FormatDefaults()).text == all);

    assert(!changedCodeLine("a  b;\n// c d\n", "a\n b;\n//  c   d"));
    assert(changedCodeLine("int a;\nint f() @safe return {}", "int a;\nint f() @safereturn {}") == 2);
    assert(changedCodeLine("a;\nb", "a;") == 2 && changedCodeLine("a;", "a;\nb") == 1);
    assert(changedCodeLine("a;\n\"b  c\";", "a;\n\"b c\";") == 2);
    assert(changedCodeLine("a;\n__EOF__\nb", "a;\n__EOF__\n"));
}

unittest {
    import dfmt.config : BraceStyle;
    import dfmt.editorconfig : IndentStyle, OptionalBoolean;
    static int size(string text, string path) {
        bool root;
        Config res;
        foreach (ref section; readEditorConfig(text, path, root))
            res.merge(section, "x.d");
        return res.indent_size;
    }
    assert(size("[*]\nindent_size = 3", "/m.d") == 3 && size("[*.d]\r\nindent_size=3 # x\r\n", "/a/m.d") == 3);
    assert(size("[*.{c,d}]\nindent_size = 3\n[*.md]\nindent_size = 5", "/m.d") == 3);
    assert(size("[*.md]\nindent_size = 5\nmax_line_length = off", "/m.d") == -1);
    assert(size("[*]\nindent_size = tab\n", "/m.d") == -1 && size("[*]\nindent_size = 0\n", "/m.d") == -1);
    assert(size("[*]\nindent_size = 3\n[*.{d,di]\nindent_size = 6\n[*.[d]\nindent_size = 6", "/m.d") == 3);
    assert(size("[*.{c,{di,d}}]\nindent_size = 3", "/m.d") == 3 && size("[{src,{a,b}/c}/*.{d,di}]\nindent_size = 3", "/b/c/m.d") == 3);
    assert(size("[*.{c,{di,dd}}]\nindent_size = 3\n[*.}{d]\nindent_size = 3", "/m.d") == -1);
    assert(size("\uFEFF[*]\nindent_size = 3", "/m.d") == 3);
    assert(size("[*.d] ; see [x]\nindent_size = 3", "/m.d") == 3);
    assert(size("[*]\nindent_size = 3\n[src/*.d]\nindent_size = 6", "/src/m.d") == 6);
    assert(size("[*]\nindent_size = 3\n[/src/*.d]\nindent_size = 6", "/m.d") == 3);
    bool isRoot;
    Config[] sections = readEditorConfig("; x\nroot = true\n[*]\nindent_style = tab\ndfmt_brace_style = otbs\ndfmt_space_after_cast = false\n"
        ~ "dfmt_keep_line_breaks = maybe\nunknown = 1\nmax_line_length = off", "/m.d", isRoot);
    assert(isRoot && sections.length == 1 && sections[0].indent_style == IndentStyle.tab && sections[0].dfmt_brace_style == BraceStyle.otbs);
    assert(sections[0].dfmt_space_after_cast == OptionalBoolean.f && sections[0].max_line_length == -1);
    assert(sections[0].dfmt_keep_line_breaks == OptionalBoolean._unspecified);
}

unittest {
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    string dir = buildPath(tempDir, "dlangide-format-" ~ thisProcessID.to!string);
    mkdirRecurse(buildPath(dir, "src"));
    scope (exit)
        rmdirRecurse(dir);
    write(buildPath(dir, ".editorconfig"), "root = true\n[*]\nindent_size = 3\nmax_line_length = 60\n");
    write(buildPath(dir, "src", ".editorconfig"), "[*.d]\nindent_size = 2\n");
    Config config = formatConfig(buildPath(dir, "src", "m.d"), FormatDefaults(8, true));
    assert(config.indent_size == 2 && config.tab_width == 2 && config.max_line_length == 60 && config.dfmt_soft_max_line_length == 60);
    config = formatConfig(buildPath(dir, "m.d"), FormatDefaults(8, true));
    assert(config.indent_size == 3);
    assert(formatConfig(null, FormatDefaults(8, true)).indent_size == 8);
}

unittest {
    import std.array : split;
    static dstring[] applied(const(dstring)[] lines, LinesEdit[] edits) {
        dstring[] res = lines.dup;
        foreach_reverse (e; edits)
            res = res[0 .. e.firstLine] ~ e.lines ~ res[e.lastLine + 1 .. $];
        return res;
    }
    dstring[] lines = "a ;\n\n\nf( x,\n  y);\nb;\nc ;\nd ;"d.split('\n');
    dstring[] formatted = "\na;\n\nf(x, y);\nb;\nc;\nd;\n"d.split('\n');
    LinesEdit[] edits = formatEdits(lines, formatted, 0, 7, null);
    assert(applied(lines, edits) == formatted && edits.length == 2 && edits[1].firstLine == 6);
    // the marked line begins an edit
    edits = formatEdits(lines, formatted, 0, 7, [3, 7]);
    assert(applied(lines, edits) == formatted && edits.length == 4 && edits[1].firstLine == 3 && edits[3].firstLine == 7);
    // a part of the lines: with all of the code that begins there
    assert(applied(lines, formatEdits(lines, formatted, 6, 6, null)) == "a ;\n\n\nf( x,\n  y);\nb;\nc;\nd ;"d.split('\n'));
    assert(applied(lines, formatEdits(lines, formatted, 4, 4, null)) == "a ;\n\n\nf(x, y);\nb;\nc ;\nd ;"d.split('\n'));
    assert(!formatEdits(lines, formatted, 5, 5, null).length && !formatEdits(formatted, formatted, 0, 7, null).length);
    assert(!formatEdits([""d], [""d], 0, 0, null).length);
    // an empty line doesn't select the code above it
    assert(!formatEdits(lines, formatted, 1, 2, null).length && formatEdits(lines, formatted, 1, 3, null)[0].firstLine == 3);

    // few edits
    lines = "a ;\nx;\nb ;\nx;\ny;\nc ;\nx;\nd ;\nx;\ny;\ne ;"d.split('\n');
    formatted = "a;\nx;\nb;\nx;\ny;\nc;\nx;\nd;\nx;\ny;\ne;"d.split('\n');
    edits = formatEdits(lines, formatted, 0, 10, null);
    assert(edits.length == 5);
    edits = joinEdits(edits, lines, null, 3);
    assert(edits.length == 3 && edits[1].firstLine == 5 && edits[1].lastLine == 7 && applied(lines, edits) == formatted);
    foreach (mark; [6, 7]) {
        edits = joinEdits(formatEdits(lines, formatted, 0, 10, null), lines, [mark], 4);
        assert(edits.length == 4 && edits[2].firstLine == 7 && applied(lines, edits) == formatted);
    }
    lines = "a ;\n\n\nf( x,\n  y);\nb;\nc ;\nd ;"d.split('\n');
    formatted = "\na;\n\nf(x, y);\nb;\nc;\nd;\n"d.split('\n');

    static void moves(const(dstring)[] lines, const(dstring)[] formatted, int line, int pos, int newLine, int newPos) {
        import std.conv : text;
        immutable TextPosition p = movedPosition(lines, formatted, TextPosition(line, pos));
        assert(p.line == newLine && p.pos == newPos, text(line, ",", pos, " -> ", p.line, ",", p.pos));
    }
    foreach (m; [[0, 0, 1, 0], [0, 1, 1, 1], [0, 3, 1, 2], [1, 0, 2, 0], [3, 3, 3, 2], [4, 2, 3, 5], [4, 0, 3, 5], [7, 3, 6, 2]])
        moves(lines, formatted, m[0], m[1], m[2], m[3]);
    moves([" "d], [""d], 0, 1, 0, 0);
    moves(["f( ); "d, "  g();"], ["f();"d, "    g();"], 0, 6, 0, 4);
    moves(["f( ); "d, "  g();"], ["f();"d, "    g();"], 1, 1, 1, 4);
}

unittest {
    static FormattedFile format(string text, int first = 0, int last = int.max) {
        return formatFile(text, "m.d", FormatDefaults(), first, last);
    }
    // the line ends stay, also mixed ones
    FormattedFile f = format("int  a;\r\nint b;\nint  c;\nvoid f() {}\r\n\r\n");
    assert(f.text == "int a;\r\nint b;\nint c;\nvoid f()\r\n{\r\n}\r\n", f.text);
    assert(f.firstLine == 0 && f.lastLine == 5);
    f = format("int a;\r\nvoid f() {}\r\n");
    assert(f.text == "int a;\r\nvoid f()\r\n{\r\n}\r\n" && f.firstLine == 1 && f.lastLine == 3, f.text);
    foreach (text; ["", "int a;\r\n", "int a;\n", "\r\n"])
        assert(!format(text).text && !format(text).result.error, text);
    // without a line break at the end
    f = format("int  a;\r\nint  b;");
    assert(f.text == "int a;\r\nint b;\r\n" && f.lastLine == 1, f.text);
    f = format("int a;\nint b;\n\n\n\n");
    assert(f.text == "int a;\nint b;\n" && f.firstLine == 1 && f.lastLine == 1, f.text);
    // lines between many changed ones
    {
        import std.array : replicate;
        f = format("int  a;\r\nint b;\n".replicate(60));
        assert(f.text == "int a;\r\nint b;\n".replicate(60) && f.firstLine == 0 && f.lastLine == 118);
    }
    assert(hasSameCode(["a b"d, "c"d], ["ab"d, ""d, " c"d]) && !hasSameCode(["a"d, "b"d], ["b"d, "a"d]));
    // some lines only
    f = format("int  a;\nint  b;\n", 99);
    assert(!f.text && f.lineCount == 2 && format("int  a;\nint  b;\n", 2).lineCount == 2 && format("int  a;\nint  b;", 1).lineCount == -1);
    f = format("int  a;\nint  b;\nint  c;\n", 1, 1);
    assert(f.text == "int  a;\nint b;\nint  c;\n" && f.firstLine == 1 && f.lastLine == 1);
    assert(!format("int  a;\nint b;\n", 1, 1).text);
    // the line of a message is one of the new text
    f = format("int  a; int  b;\nvoid f(int) if {\n}\n");
    assert(f.result.line == 3 && f.text.length, f.text);
    assert(format("auto s = \"x;\n").result.error == FormatError.unreadable);
}
