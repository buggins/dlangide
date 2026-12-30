/**
    Rename Symbol (#759): the edits of a rename, as pure functions on texts, for files on disk and for the lines of
    open editors. The occurrences come from Find References (`dcdreferences`); each is checked to still hold the old
    name before anything is changed.
*/
module dlangide.tools.d.renamesymbol;

import std.algorithm : sort, uniq;
import std.array : array;

import dlangui.core.editable : TextPosition, TextRange;

/// true if `name` is a D identifier and no keyword: lexed, it is exactly one identifier token
bool isIdentifierName(string name) {
    import dparse.lexer : StringCache, tok;
    import dlangide.tools.d.dcdreferences : lexSource;
    if (!name.length)
        return false;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    auto tokens = lexSource(name, stringCache);
    // comments and white space are not tokens for the parser: "a //b" lexes to "a", whose text then differs
    return tokens.length == 1 && tokens[0].type == tok!"identifier" && tokens[0].text == name;
}

/// true if `name` occurs as an identifier in `text` (D source, without a byte order mark): not in comments,
/// strings or token strings
bool hasIdentifier(string text, string name) {
    import std.algorithm : any, canFind;
    import dparse.lexer : StringCache, tok;
    import dlangide.tools.d.dcdreferences : lexSource;
    if (!text.canFind(name))
        return false;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    return lexSource(text, stringCache).any!(t => t.type == tok!"identifier" && t.text == name);
}

/// true for a character that can be part of an identifier; any non-ASCII one counts (universal alphas), so that a
/// name followed by one is not taken for the whole identifier
private bool isIdentifierChar(dchar c) {
    return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c >= 0x80;
}

/// true if `text[pos .. pos + name.length]` is `name` as a whole identifier (not a part of a longer one)
private bool holdsName(T)(const(T)[] text, size_t pos, const(T)[] name) {
    if (pos > text.length || text.length - pos < name.length || text[pos .. pos + name.length] != name)
        return false;
    size_t end = pos + name.length;
    return (pos == 0 || !isIdentifierChar(text[pos - 1])) && (end == text.length || !isIdentifierChar(text[end]));
}

/**
    `text` (a file's content as read, maybe with a UTF-8 byte order mark) with `oldName` at the byte `offsets`
    replaced by `newName`; the offsets count after the byte order mark, as the search gives them. Line ends and the
    byte order mark stay as they are. Returns false, with `badOffset` the first offset that doesn't hold the old
    name as a whole identifier (the file changed after the search), and leaves `result` null.
*/
bool renameInText(string text, const(size_t)[] offsets, string oldName, string newName, out string result,
        out size_t badOffset) {
    size_t bom = text.length >= 3 && text[0 .. 3] == "\xEF\xBB\xBF" ? 3 : 0;
    string body = text[bom .. $];
    size_t[] sorted = offsets.dup.sort.uniq.array;
    foreach (offset; sorted)
        if (!holdsName(body, offset, oldName)) {
            badOffset = offset;
            return false;
        }
    char[] res;
    res.reserve(text.length + sorted.length * newName.length);
    res ~= text[0 .. bom];
    size_t pos = 0;
    foreach (offset; sorted) {
        res ~= body[pos .. offset];
        res ~= newName;
        pos = offset + oldName.length;
    }
    res ~= body[pos .. $];
    result = cast(string)res; // a new array, not used elsewhere
    return true;
}

/// the edit of an open editor's text: lines `firstLine` to `lastLine` (both included) replaced by `lines`
struct LinesEdit {
    int firstLine;
    int lastLine;
    dstring[] lines;

    /// the text that is replaced in `all` lines. Added lines begin at the start of a line, so that bookmarks and breakpoints
    /// below move with their lines
    TextRange range(const(dstring)[] all) const {
        if (lastLine + 1 < all.length)
            return TextRange(TextPosition(firstLine, 0), TextPosition(lastLine + 1, 0));
        if (firstLine < all.length)
            return TextRange(TextPosition(firstLine, 0), TextPosition(lastLine, cast(int)all[$ - 1].length));
        auto end = TextPosition(cast(int)all.length - 1, cast(int)all[$ - 1].length);
        return TextRange(end, end);
    }

    /// for `range`
    dstring[] text(const(dstring)[] all) {
        if (lastLine + 1 < all.length)
            return lines ~ ""d;
        return firstLine < all.length ? lines : ""d ~ lines;
    }
}

/**
    The edit replacing `oldName` at `positions` (line and column in code points, as the editor and the search count)
    of an editor's `lines` by `newName`, as one replacement of the lines from the first to the last occurrence (one
    undo step). Returns false, with `bad` the first position that doesn't hold the old name as a whole identifier.
*/
bool renameInLines(const(dstring)[] lines, const(TextPosition)[] positions, dstring oldName, dstring newName,
        out LinesEdit edit, out TextPosition bad) {
    TextPosition[] sorted = positions.dup.sort.uniq.array;
    if (!sorted.length) {
        edit = LinesEdit(0, -1, null);
        return true;
    }
    foreach (p; sorted)
        if (p.line < 0 || p.line >= lines.length || p.pos < 0 || !holdsName(lines[p.line], p.pos, oldName)) {
            bad = p;
            return false;
        }
    edit.firstLine = sorted[0].line;
    edit.lastLine = sorted[$ - 1].line;
    size_t i = 0;
    foreach (line; edit.firstLine .. edit.lastLine + 1) {
        dstring text = lines[line];
        dchar[] res;
        size_t pos = 0;
        for (; i < sorted.length && sorted[i].line == line; i++) {
            res ~= text[pos .. sorted[i].pos];
            res ~= newName;
            pos = sorted[i].pos + oldName.length;
        }
        res ~= text[pos .. $];
        edit.lines ~= cast(dstring)res; // a new array, not used elsewhere
    }
    return true;
}

/// where a position of the text (the caret) is after `renameInLines`' edit: after renamed names on its line it moves
/// by the change of their length; inside one, it stays inside the new name
TextPosition renamedPosition(TextPosition p, const(TextPosition)[] positions, size_t oldLength, size_t newLength) {
    ptrdiff_t shift = 0;
    foreach (r; positions.dup.sort.uniq) {
        if (r.line != p.line || r.pos >= p.pos)
            continue;
        if (p.pos < r.pos + oldLength) { // inside this name
            size_t inside = p.pos - r.pos; // r.pos < p.pos: checked above
            return TextPosition(p.line, cast(int)(r.pos + shift + (inside < newLength ? inside : newLength)));
        }
        shift += cast(ptrdiff_t)newLength - cast(ptrdiff_t)oldLength;
    }
    return TextPosition(p.line, cast(int)(p.pos + shift));
}

unittest {
    assert(isIdentifierName("foo") && isIdentifierName("_x1") && isIdentifierName("größe"));
    assert(!isIdentifierName("") && !isIdentifierName("int") && !isIdentifierName("1x"));
    assert(!isIdentifierName("a b") && !isIdentifierName("a.b") && !isIdentifierName("a //c"));
    assert(!isIdentifierName("__FILE__") && !isIdentifierName("q{x}"));

    assert(hasIdentifier("int bar; void f() { bar++; }", "bar"));
    assert(!hasIdentifier("// bar\nstring s = \"bar\"; enum e = q{bar}; int barx;", "bar"));
}

unittest {
    string result;
    size_t bad;
    // CRLF line ends and a byte order mark stay; offsets count after the byte order mark
    string text = "\xEF\xBB\xBFvoid foo() {}\r\nvoid bar() { foo(); foo(); }\r\n";
    size_t decl = 5, use1 = 28, use2 = 35;
    assert(text[3 + use1 .. 3 + use1 + 3] == "foo" && text[3 + use2 .. 3 + use2 + 3] == "foo");
    assert(renameInText(text, [use2, decl, use1, use1], "foo", "longerName", result, bad));
    assert(result == "\xEF\xBB\xBFvoid longerName() {}\r\nvoid bar() { longerName(); longerName(); }\r\n", result);
    assert(renameInText("x foo", [2], "foo", "f", result, bad) && result == "x f");
    // a changed file: another text at the offset, or the name as a part of a longer identifier
    assert(!renameInText(text, [decl, 9], "foo", "x", result, bad) && bad == 9 && result is null);
    assert(!renameInText("void fooBar() {}", [5], "foo", "x", result, bad) && bad == 5);
    assert(!renameInText("void xfoo() {}", [6], "foo", "x", result, bad) && bad == 6);
    assert(!renameInText("foo", [2], "foo", "x", result, bad) && bad == 2); // past the end
}

unittest {
    LinesEdit edit;
    TextPosition bad;
    // TextPosition's opEquals takes no rvalues
    static bool at(TextPosition p, int line, int pos) { return p.line == line && p.pos == pos; }
    dstring[] lines = ["void foo() {}"d, "// unchanged"d, "\tfoo(); x.foo(größe);"d, "end"d];
    // columns in code points: a tab is one
    TextPosition[] positions = [TextPosition(2, 10), TextPosition(0, 5), TextPosition(2, 1)];
    assert(renameInLines(lines, positions, "foo"d, "renamed"d, edit, bad));
    assert(edit.firstLine == 0 && edit.lastLine == 2);
    assert(edit.lines == ["void renamed() {}"d, "// unchanged"d, "\trenamed(); x.renamed(größe);"d]);
    // the caret: after names on its line it moves by the length change, inside one it stays inside
    assert(at(renamedPosition(TextPosition(2, 20), positions, 3, 7), 2, 28));
    assert(at(renamedPosition(TextPosition(2, 5), positions, 3, 7), 2, 9));
    assert(at(renamedPosition(TextPosition(2, 2), positions, 3, 1), 2, 2));
    assert(at(renamedPosition(TextPosition(2, 3), positions, 3, 1), 2, 2));
    assert(at(renamedPosition(TextPosition(2, 1), positions, 3, 7), 2, 1)); // at a name's start
    assert(at(renamedPosition(TextPosition(1, 4), positions, 3, 7), 1, 4));
    // changed lines: nothing to do
    assert(!renameInLines(lines, [TextPosition(0, 5), TextPosition(1, 3)], "foo"d, "x"d, edit, bad));
    assert(at(bad, 1, 3));
    assert(!renameInLines(lines, [TextPosition(9, 0)], "foo"d, "x"d, edit, bad) && at(bad, 9, 0));
    assert(renameInLines(lines, null, "foo"d, "x"d, edit, bad) && edit.lines is null);
}
