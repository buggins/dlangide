/// The preview of a definition: the file and some lines of it, shown while Ctrl is held with the mouse over a name (#112)
module dlangide.tools.d.definitionpreview;

import dlangide.tools.d.dcdreferences : findReferenceTarget, LineIndex, ReferenceTarget, withoutByteOrderMark;
import dsymbol.modulecache : ModuleCache;

/// where a name is defined, and the text there
struct DefinitionPreview {
    /// full path
    string fileName;
    /// the line of the name, 0-based
    int line;
    /// the lines to show, without their common indentation; empty if nothing was found
    string[] lines;
}

/// The definition of the name at the byte offset `index` of `content`, the text of `fileName` in the editor; no lines if
/// there is none. `readAgain`: puts a file into `cache` again if it was changed on disk, and returns true then: its
/// declarations can be at other places. `readFile`: the text of a file on disk
DefinitionPreview findDefinitionPreview(ref ModuleCache cache, string[] importPaths, string fileName, string content,
        size_t index, scope bool delegate(string fileName) readAgain, scope string delegate(string fileName) readFile) {
    import dlangide.tools.d.symbollookup : isNameAt;
    DefinitionPreview res;
    ReferenceTarget target;
    if (!findReferenceTarget(cache, importPaths, fileName, content, index, target))
        return res;
    if (!target.isInGivenText && readAgain(target.fileName)
            && !findReferenceTarget(cache, importPaths, fileName, content, index, target))
        return res;
    string text = target.isInGivenText ? content : withoutByteOrderMark(readFile(target.fileName));
    if (!isNameAt(text, target.offset))
        return res;
    res.fileName = target.fileName;
    res.lines = definitionLines(text, target.offset, res.line);
    return res;
}

/// a definition shorter than this is shown with the lines after it
private enum MIN_LINES = 3;
/// a longer declaration is cut; its body doesn't count: it isn't shown further than `MIN_LINES`
private enum MAX_LINES = 6;

/// The lines of `text` to show for the name defined at `offset` (0: a module), without their common indentation:
/// the line before it if it belongs to it (a comment, attributes, a return type), the declaration, and what follows
/// up to an empty line or the end of the block. `line`: the line of the name, 0-based
string[] definitionLines(string text, size_t offset, out int line) {
    import std.algorithm : canFind, min, startsWith;
    import std.array : replace;
    import std.string : stripRight;
    auto index = LineIndex(text);
    string at(int i) {
        return index.wholeLineText(i).replace("\t", "    ").stripRight;
    }
    static size_t indentation(string s) {
        size_t res; // not other white space, e.g. in a string literal: it can have several bytes
        while (res < s.length && s[res] == ' ')
            res++;
        return res;
    }
    int column;
    index.position(min(offset, text.length), line, column);
    if (offset == 0) {
        // DCD gives the start of the file for a module: the license comes first there
        foreach (i; 0 .. index.lineCount)
            if (at(i).startsWith("module ") && at(i).canFind(';')) {
                line = i;
                break;
            }
    }
    string[] res;
    string first = at(line);
    if (line > 0 && belongsToNext(at(line - 1)))
        res ~= at(line - 1);
    res ~= first;
    bool complete = isDeclarationEnd(first);
    foreach (count; 1 .. MAX_LINES) {
        immutable int next = line + count;
        if (next >= index.lineCount || (complete && count >= MIN_LINES))
            break;
        string s = at(next);
        if (!s.length || indentation(s) < indentation(first))
            break;
        res ~= s;
        complete = complete || isDeclarationEnd(s);
    }
    size_t common = size_t.max;
    foreach (s; res)
        if (s.length)
            common = min(common, indentation(s));
    foreach (ref s; res)
        if (s.length)
            s = s[common .. $];
    return res;
}

/// true if the declaration has its end or its body in the line
private bool isDeclarationEnd(string line) {
    import std.algorithm : canFind;
    return line.canFind('{') || line.canFind(';');
}

/// true if a line is a part of the declaration in the next one: a line comment, attributes, a return type
private bool belongsToNext(string line) {
    import std.algorithm : canFind, endsWith, startsWith;
    import std.string : indexOf, strip;
    line = line.strip;
    if (line.startsWith("//"))
        return true;
    immutable ptrdiff_t comment = line.indexOf("//");
    if (comment >= 0)
        line = line[0 .. comment].strip;
    return line.length && !";{}(,:".canFind(line[$ - 1]) && !line.endsWith("*/") && !line.endsWith("+/");
}

/// the text to show: the file with the line, relative to `baseDir` if it is in it, and below it the lines; lines longer
/// than `columns` characters are cut, the file name at its start
string previewText(const DefinitionPreview preview, string baseDir, size_t columns) {
    import dlangide.ui.renamefolder : isInFolder;
    import std.conv : to;
    import std.path : relativePath;
    import std.range : walkLength;
    import std.utf : toUTFindex;
    string file = preview.fileName;
    if (baseDir.length && isInFolder(file, baseDir))
        file = relativePath(file, baseDir);
    file ~= ":" ~ to!string(preview.line + 1);
    immutable size_t length = file.walkLength;
    if (length > columns)
        file = "…" ~ file[file.toUTFindex(length - columns + 1) .. $];
    string res = file;
    foreach (s; preview.lines) {
        res ~= "\n";
        res ~= s.walkLength > columns ? s[0 .. s.toUTFindex(columns - 1)] ~ "…" : s;
    }
    return res;
}

unittest {
    import std.string : indexOf;
    string[] linesOf(string text, string name, int expectedLine) {
        int line;
        immutable ptrdiff_t offset = text.indexOf(name);
        assert(offset >= 0, name);
        string[] res = definitionLines(text, offset, line);
        assert(line == expectedLine, name);
        return res;
    }
    string text = "// license\nmodule a.b;\n\nstruct S {\n    int x; // first\n    int y;\n}\n\n"
        ~ "    /// doc\n    int longOne(int a,\n        int b,\n        int c)\n        if (true)\n    {\n"
        ~ "        return 1;\n    }\n\n@safe\nvoid last() {}";
    assert(linesOf(text, "S {", 3) == ["struct S {", "    int x; // first", "    int y;"]);
    // the end of the block; the line before is another declaration, its comment doesn't matter
    assert(linesOf(text, "y;", 5) == ["int y;"]);
    assert(linesOf(text, "x;", 4) == ["int x; // first", "int y;"]);
    // the whole declaration, but not the body
    assert(linesOf(text, "longOne", 9) == ["/// doc", "int longOne(int a,", "    int b,", "    int c)",
        "    if (true)", "{"]);
    // the last line has no line end
    assert(linesOf(text, "last", 18) == ["@safe", "void last() {}"]);
    // a module: DCD gives the start of the file
    int line;
    assert(definitionLines(text, 0, line) == ["// license", "module a.b;"] && line == 1);
    assert(definitionLines("import x;\n", 0, line) == ["import x;"] && line == 0);
    assert(definitionLines("", 0, line) == [""] && line == 0);
    // CRLF, tabs, invalid UTF-8
    assert(linesOf("struct S\r\n{\r\n\tint a; // caf\xE9\r\n\tint b;\r\n}\r\n", "a;", 2)
        == ["int a; // caf\uFFFD", "int b;"]);
    // only spaces and tabs are indentation
    assert(linesOf("struct S {\n    enum E = `\n\u3000\u3000x`;\n}\n", "E =", 1) == ["enum E = `"]);
    assert(linesOf("struct S {\n  enum E = `\n  \u3000x`;\n}\n", "E =", 1) == ["enum E = `", "\u3000x`;"]);
    // a long declaration is cut
    assert(linesOf("void f(\n a,\n b,\n c,\n d,\n e,\n g,\n h);\n", "f(", 0).length == MAX_LINES);
}

unittest {
    import std.path : buildPath, buildNormalizedPath, absolutePath;
    string dir = buildNormalizedPath(absolutePath("prj"));
    auto preview = DefinitionPreview(buildPath(dir, "src", "a.d"), 11, ["void función() {", "}"]);
    string name = buildPath("src", "a.d") ~ ":12";
    assert(previewText(preview, dir, 80) == name ~ "\nvoid función() {\n}");
    // another folder, also one whose name starts in the same way: the full path
    assert(previewText(preview, dir ~ "2", 1000) == preview.fileName ~ ":12\nvoid función() {\n}");
    assert(previewText(preview, null, 1000) == preview.fileName ~ ":12\nvoid función() {\n}");
    // cut to the width
    assert(previewText(preview, dir, 10) == name ~ "\nvoid func…\n}");
    assert(previewText(preview, dir, 6) == "….d:12\nvoid …\n}");
}

/// the definition in the editor's text, in another file, and in the same file as DCD knows it from the disk
unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, read, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : indexOf, replace;
    import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
    string dir = buildPath(tempDir, "dlangide-preview-test-" ~ thisProcessID.to!string);
    mkdirRecurse(buildPath(dir, "pkg"));
    scope (exit)
        if (exists(dir))
            rmdirRecurse(dir);
    string aFile = normalizedFileName(buildPath(dir, "pkg", "a.d")), bFile = normalizedFileName(buildPath(dir, "pkg", "b.d"));
    string aText = "module pkg.a;\nimport pkg.b;\nclass A {\n    int foo;\n    int bar;\n}\n"
        ~ "void test(B b, A a) {\n    a.bar = 1;\n    b.foo = 1;\n    b.own = 1;\n}\n";
    write(aFile, "\xEF\xBB\xBF" ~ aText.replace("\n", "\r\n"));
    write(bFile, "module pkg.b;\nimport pkg.a;\nclass B : A {\n    int own;\n}\n");
    // with a line that isn't saved yet
    string edited = aText.replace("class A", "int added;\nclass A");
    ModuleCache cache;
    cache.addImportPaths([dir]);
    string[] asked;
    DefinitionPreview find(string name) {
        immutable ptrdiff_t offset = edited.indexOf(name);
        assert(offset >= 0, name);
        return findDefinitionPreview(cache, [dir], aFile, edited, offset + 3,
            (string file) { asked ~= file; return false; }, file => cast(string)read(file));
    }
    auto bar = find("a.bar");
    assert(sameFile(bar.fileName, aFile) && bar.line == 5 && bar.lines == ["int bar;"] && !asked.length);
    auto own = find("b.own");
    assert(sameFile(own.fileName, bFile) && own.line == 3 && own.lines == ["int own;"] && asked.length == 1);
    // through the other module: the place in the saved file, with its byte order mark and line ends
    auto foo = find("b.foo");
    assert(sameFile(foo.fileName, aFile) && foo.line == 3 && foo.lines == ["int foo;", "int bar;"], foo.to!string);
}
