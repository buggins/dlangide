/// Finds a symbol by its file, line and name instead of a caret (the MCP server's tools, #807): its declaration and
/// documentation. Runs in the DCD thread (`DCDInterface.lookupSymbol`)
module dlangide.tools.d.symbollookup;

import dlangide.tools.d.dcdreferences;
import dsymbol.modulecache : ModuleCache;

/// what `lookupSymbol` found
struct SymbolLookup {
    /// why nothing was found, for the user; null if `target` is set
    string error;
    /// the declaration
    ReferenceTarget target;
    /// its line and column, 0-based, in code points, and the line's text
    int line;
    int column;
    string lineText;
    /// its documentation comments, without decoration: several for overloads
    string[] documentation;
    /// the file of each of them: overloads can be declared in several modules
    string[] documentationFiles;
}

/// the symbol `name` ("size", or "bar.size" to tell it from "foo.size") in the line `line` (0-based) of `content`, the text of
/// `fileName` as saved; an error if it is there several times with different declarations. Its documentation takes as long
/// again as the declaration. `readFile` returns the text of another file
SymbolLookup lookupSymbol(ref ModuleCache cache, string[] importPaths, string fileName, string content, int line,
        string name, bool withDocumentation, string delegate(string fileName) readFile) {
    import dcd.common.messages : AutocompleteRequest, RequestKind;
    import dcd.server.autocomplete : getDoc;
    import dlangide.tools.d.dcdinterface : cleanDocComment;
    import std.conv : to;
    SymbolLookup res;
    content = withoutByteOrderMark(content);
    int[] lines;
    NameInLine[] names = namesInLine(content, line, name, lines);
    if (!names.length) {
        res.error = notInLine(name, line, lines);
        return res;
    }
    size_t offset;
    string others, unlike;
    foreach (n; names) {
        ReferenceTarget target;
        if (!findReferenceTarget(cache, importPaths, fileName, content, n.offset, target))
            continue;
        if (!fitsName(name, n.text, target.fileName)) {
            unlike ~= (unlike.length ? ", " : "") ~ n.text;
            continue;
        }
        string place = n.text ~ " is declared in " ~ target.fileName;
        if (!res.target.fileName.length) {
            res.target = target;
            offset = n.offset;
            others = place;
        } else if (target.offset != res.target.offset || !sameFile(target.fileName, res.target.fileName)) {
            res.error = "Line " ~ to!string(line + 1) ~ " has different symbols with the name " ~ name ~ ": " ~ others ~ ", "
                ~ place ~ ". Give the name with the names before the dot, as in the line";
            return res;
        }
    }
    if (!res.target.fileName.length && unlike.length) {
        res.error = "There is no " ~ name ~ " in line " ~ to!string(line + 1) ~ ", but " ~ unlike;
        return res;
    }
    if (!res.target.fileName.length) {
        res.error = "The declaration of " ~ name ~ " wasn't found";
        return res;
    }
    string text = sameFile(res.target.fileName, normalizedFileName(fileName)) ? content
        : withoutByteOrderMark(readFile(res.target.fileName));
    if (!isNameAt(text, res.target.offset)) {
        res.error = res.target.fileName ~ " was changed, and the place of " ~ name ~ " in it isn't known. Try it again";
        return res;
    }
    LineIndex index = LineIndex(text);
    index.position(res.target.offset, res.line, res.column);
    res.lineText = index.lineText(res.line);
    if (!withDocumentation)
        return res;
    AutocompleteRequest request;
    request.fileName = fileName;
    request.importPaths = importPaths;
    request.sourceCode = cast(ubyte[])content;
    request.cursorPosition = offset + 1;
    request.kind = RequestKind.doc;
    foreach (c; getDoc(request, cache).completions) {
        string doc = cleanDocComment(c.documentation);
        if (doc.length) {
            res.documentation ~= doc;
            // those of `content` are in the file "stdin"
            res.documentationFiles ~= normalizedFileName(c.symbolFilePath == "stdin" ? fileName : c.symbolFilePath);
        }
    }
    return res;
}

/// true if the name `asked` can mean `text` in the line, declared in the file `declaredIn`: it is the end of it, or it has the
/// names of the module before the name ("std.string.strip" for "strip")
private bool fitsName(string asked, string text, string declaredIn) {
    import std.algorithm : endsWith;
    import std.array : replace;
    import std.path : dirName, stripExtension;
    import std.string : lastIndexOf;
    ptrdiff_t dot = asked.lastIndexOf('.');
    if (dot < 0 || text == asked || text.endsWith("." ~ asked))
        return true;
    if (text != asked[dot + 1 .. $])
        return false; // it has other names before it
    string file = declaredIn.stripExtension.replace("\\", "/");
    if (file.endsWith("/package"))
        file = file.dirName;
    return ("/" ~ file).endsWith("/" ~ asked[0 .. dot].replace(".", "/"));
}

/// true if a name can start at `offset` of `text`: a position from before a change of the file is hardly ever one. 0 is a module
package bool isNameAt(string text, size_t offset) {
    static bool isNameChar(char c) {
        import std.ascii : isAlphaNum;
        return isAlphaNum(c) || c == '_' || c >= 0x80;
    }
    if (offset == 0)
        return true;
    return offset < text.length && isNameChar(text[offset]) && !isNameChar(text[offset - 1]);
}

/// an identifier in a line
private struct NameInLine {
    size_t offset;
    /// with the names before it: "bar.size"
    string text;
    /// its index in the file's tokens
    size_t token;
}

/// the identifiers `name` in the line `line` of `content`, those that must be the same symbol once; if `name` has names
/// before a dot, only those with them, or all if there are none; `lines`: all
/// lines that have it (0-based)
private NameInLine[] namesInLine(string content, int line, string name, out int[] lines) {
    import dparse.lexer : StringCache, tok, Token;
    import std.algorithm : any, endsWith, filter;
    import std.array : array;
    import std.string : lastIndexOf;
    string last = name[name.lastIndexOf('.') + 1 .. $];
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    LineIndex index = LineIndex(content);
    NameInLine[] res;
    auto tokens = lexSource(content, stringCache);
    foreach (i, ref t; tokens) {
        if (t.type != tok!"identifier" || t.text != last)
            continue;
        int tokenLine, column;
        index.position(t.index, tokenLine, column);
        if (!lines.length || lines[$ - 1] != tokenLine)
            lines ~= tokenLine;
        if (tokenLine != line)
            continue;
        string text = last;
        size_t k = i;
        bool names = true; // only names before it, no call or index
        while (k >= 1 && tokens[k - 1].type == tok!".") {
            names = k >= 2 && (tokens[k - 2].type == tok!"identifier" || tokens[k - 2].type == tok!"this"
                || tokens[k - 2].type == tok!"super");
            if (!names) {
                text = "(...)." ~ text;
                break;
            }
            k -= 2;
            text = (tokens[k].type == tok!"identifier" ? tokens[k].text : tokens[k].type == tok!"this" ? "this" : "super")
                ~ "." ~ text;
        }
        // the same again is another symbol only in another scope, e.g. a parameter of a second lambda
        static bool endsScope(const Token t) {
            return t.type == tok!"!" || t.type == tok!"=>" || t.type == tok!"{" || t.type == tok!"}" || t.type == tok!";";
        }
        if (names && res.any!(r => r.text == text && !tokens[r.token .. i].any!endsScope))
            continue;
        res ~= NameInLine(t.index, text.idup, i);
    }
    NameInLine[] exact = res.filter!(r => r.text == name).array;
    if (exact.length)
        return exact;
    if (last.length == name.length)
        return res;
    NameInLine[] qualified = res.filter!(r => r.text.endsWith("." ~ name)).array;
    return qualified.length ? qualified : res;
}

/// "x isn't in line 5; the nearest lines with it: 3, 9"
private string notInLine(string name, int line, int[] lines) {
    import std.algorithm : map, min, sort;
    import std.array : join;
    import std.conv : to;
    import std.math : abs;
    if (!lines.length)
        return "There is no identifier " ~ name ~ " in the file";
    lines.sort!((a, b) => abs(a - line) < abs(b - line));
    lines = lines[0 .. min($, 5)];
    lines.sort();
    return "There is no identifier " ~ name ~ " in line " ~ to!string(line + 1) ~ "; the nearest lines with it: "
        ~ lines.map!(l => to!string(l + 1)).join(", ");
}

unittest {
    int[] lines;
    string text = "int a;\r\n/* a */ int b = a + a;\n\"a\";\nint c = a;";
    assert(namesInLine(text, 1, "a", lines) == [NameInLine(24, "a", 6)]); // once
    assert(lines == [0, 1, 3]);
    assert(namesInLine(text, 2, "a", lines).length == 0);
    assert(notInLine("a", 2, lines) == "There is no identifier a in line 3; the nearest lines with it: 1, 2, 4");
    assert(namesInLine(text, 0, "x", lines).length == 0 && notInLine("x", 0, lines) == "There is no identifier x in the file");

    text = "foo.size = pkg.bar.size + f().size + size;";
    string[] found(string name) {
        string[] res;
        foreach (n; namesInLine(text, 0, name, lines))
            res ~= n.text;
        return res;
    }
    assert(found("size") == ["size"]);
    assert(found("bar.size") == ["pkg.bar.size"] && found("pkg.bar.size") == ["pkg.bar.size"]);
    assert(found("other.size") == ["foo.size", "pkg.bar.size", "(...).size", "size"]);
    text = "foo.size = bar.size;";
    assert(found("size") == ["foo.size", "bar.size"]);

    text = "xs.map!(a => a.id).filter!(a => a > 0)";
    assert(found("a").length == 4);
    assert(fitsName("size", "bar.size", "/m.d") && fitsName("bar.size", "pkg.bar.size", "/m.d"));
    assert(fitsName("std.string.strip", "strip", "/d/std/string.d") && fitsName("a.b.f", "f", "/src/a/b/package.d"));
    assert(!fitsName("foo.size", "bar.size", "/src/foo.d") && !fitsName("foo.size", "size", "/src/barfoo.d"));

    assert(isNameAt("int a;", 4) && isNameAt("int a;", 0));
    assert(!isNameAt("int a;", 5) && !isNameAt("int a;", 1) && !isNameAt("int a;", 6));
}

unittest {
    import std.algorithm : canFind;
    string text = "module m;\n/// Twice of it.\nint twice(int n) { return n * 2; }\nint n = twice(twice(3));\nint o = missing(1);\n";
    ModuleCache cache;
    string read(string name) { assert(0, name); }
    SymbolLookup r = lookupSymbol(cache, null, "/m.d", text, 3, "twice", true, &read);
    assert(!r.error && r.line == 2 && r.column == 4, r.error);
    assert(r.lineText == "int twice(int n) { return n * 2; }" && r.documentation == ["Twice of it."] && r.documentationFiles.length == 1);
    assert(r.target.fileName == normalizedFileName("/m.d") && r.target.name == "twice");
    r = lookupSymbol(cache, null, "/m.d", text, 2, "n", true, &read); // the parameter
    assert(!r.error && r.line == 2 && r.column == 14 && !r.documentation.length);
    assert(lookupSymbol(cache, null, "/m.d", text, 4, "missing", false, &read).error.length);
    text = "struct A { int x; }\nstruct B { int y; int x; }\nvoid f(A a, B b) { a.x = b.x; }\n";
    assert(lookupSymbol(cache, null, "/m.d", text, 2, "b.x", false, &read).line == 1);
    assert(lookupSymbol(cache, null, "/m.d", text, 2, "a.x", false, &read).line == 0);
    assert(lookupSymbol(cache, null, "/m.d", text, 2, "c.x", false, &read).error.canFind("a.x, b.x"));
    r = lookupSymbol(cache, null, "/m.d", "void f(int n) {} void g(int n) {}", 0, "n", false, &read);
    assert(r.error.length);
    r = lookupSymbol(cache, null, "/m.d", text, 2, "x", false, &read);
    assert(r.error.length && r.error.canFind("a.x") && r.error.canFind("b.x"), r.error);
    assert(lookupSymbol(cache, null, "/m.d", text, 9, "twice", true, &read).error.length);
}
