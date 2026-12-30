/// What modules offer to others: their public declarations (#854), for the tools of an AI agent
module dlangide.tools.d.overview;

import dlangide.tools.d.outline : FileOutline, OutlineKind, OutlineSymbol;

/// the public declarations of a module
struct ModuleOverview {
    string name;
    string fileName;
    /// the comment of the module
    string documentation;
    /// the names of the modules it imports publicly: their declarations can be used by importing this one
    string[] publicImports;
    OutlineSymbol[] symbols;
}

///
ModuleOverview moduleOverview(string fileName, FileOutline outline) {
    import std.algorithm : canFind;
    auto res = ModuleOverview(outline.moduleName, fileName, outline.documentation, null, publicSymbols(outline.symbols));
    foreach (ref i; outline.imports)
        if (i.isPublic && !i.container.length && !res.publicImports.canFind(i.name))
            res.publicImports ~= i.name;
    return res;
}

private OutlineSymbol[] publicSymbols(OutlineSymbol[] symbols) {
    import std.algorithm : endsWith;
    OutlineSymbol[] res;
    foreach (s; symbols) {
        // nobody can call `static this`
        if ((s.protection.length && s.protection != "export") || s.kind == OutlineKind.unittest_ || s.kind == OutlineKind.destructor
                || s.name.endsWith("static this"))
            continue;
        s.children = publicSymbols(s.children);
        res ~= s;
    }
    return res;
}

/// `modules` without those that are found a second time: in another version of a library or of the standard library. `isOwn`: a file of
/// the workspace, each one counts
ModuleOverview[] withoutCopies(ModuleOverview[] modules, bool delegate(string fileName) isOwn) {
    ModuleOverview[] res;
    bool[string] seen;
    foreach (m; modules) {
        if (m.name in seen && !isOwn(m.fileName))
            continue;
        seen[m.name] = true;
        res ~= m;
    }
    return res;
}

unittest {
    ModuleOverview[] modules = [ModuleOverview("app", "/one/app.d"), ModuleOverview("app", "/two/app.d"), ModuleOverview("app", "/lib/app.d"),
        ModuleOverview("std.stdio", "/ldc/stdio.d"), ModuleOverview("std.stdio", "/dmd/stdio.d")];
    ModuleOverview[] res = withoutCopies(modules, (string file) => file == "/one/app.d" || file == "/two/app.d");
    assert(res == [modules[0], modules[1], modules[3]]);
}

/// `moduleName` is the module `name`, or one in the package `name`
bool isModuleOf(string moduleName, string name) {
    import std.algorithm : startsWith;
    return moduleName == name || (moduleName.length > name.length && moduleName[name.length] == '.' && moduleName.startsWith(name));
}

/// the first paragraph of a documentation comment in one line, at most `maxLength` bytes
string summaryOf(string documentation, size_t maxLength = 300) {
    import std.algorithm : endsWith;
    import std.array : join, split;
    import std.string : lineSplitter, strip;
    string[] words;
    foreach (line; documentation.lineSplitter) {
        string text = line.strip;
        // a paragraph, a section ("Params:") or example code ends it
        if (words.length && (!text.length || text.endsWith(":") || text.isSection || text[0] == '-'))
            break;
        words ~= text.split;
    }
    return shortened(words.join(" "), maxLength);
}

/// `text`, with "..." at its end if it is longer than `maxLength` bytes
string shortened(string text, size_t maxLength) {
    enum string MORE = "...";
    if (text.length <= maxLength)
        return text;
    size_t end = maxLength - MORE.length;
    while (end > 0 && (text[end] & 0xC0) == 0x80) // not in a character
        end--;
    return text[0 .. end] ~ MORE;
}

/// a section of a comment with its text in the same line: "Returns: the sum"
private bool isSection(string line) {
    import std.algorithm : among;
    import std.string : indexOf;
    ptrdiff_t colon = line.indexOf(':');
    return colon > 0 && line[0 .. colon].among("Params", "Returns", "Throws", "Note", "Example", "Examples", "See_Also", "Bugs", "Authors",
        "License", "Copyright", "Date", "Deprecated", "History", "Macros", "Source", "Standards", "Version") != 0;
}

unittest {
    import dlangide.tools.d.outline : collectFileOutline;
    string text = "/// Shapes.\nmodule app.shapes;\n\npublic import app.points;\nimport std.stdio;\nprivate import std.conv;\n"
        ~ "/// A shape.\nclass Shape {\n    this(int n) {}\n    ~this() {}\n    int size;\nprotected:\n    int inner;\nprivate:\n    int secret;\n}\n"
        ~ "private class Hidden { int a; }\npackage int shared_;\nexport void exported() {}\nunittest {}\nstatic this() {}\nshared static this() {}\nstruct S { public import app.local; }\n";
    ModuleOverview o = moduleOverview("shapes.d", collectFileOutline("shapes.d", text));
    assert(o.name == "app.shapes" && o.documentation == "Shapes." && o.publicImports == ["app.points"]);
    assert(o.symbols.length == 3 && o.symbols[0].name == "Shape" && o.symbols[1].name == "exported" && o.symbols[2].name == "S");
    assert(o.symbols[0].children.length == 2 && o.symbols[0].children[0].name == "this" && o.symbols[0].children[1].name == "size");

    assert(isModuleOf("std.stdio", "std.stdio") && isModuleOf("std.stdio", "std") && !isModuleOf("std.stdio", "std.std"));
    assert(!isModuleOf("std", "std.stdio") && !isModuleOf("std.stdio", "stdio"));

    assert(summaryOf("Adds two\n  numbers.\n\nMore.") == "Adds two numbers." && summaryOf(null) == "" && summaryOf("\nText") == "Text");
    assert(summaryOf("Adds.\nParams:\n    a = one") == "Adds." && summaryOf("Adds.\nReturns: the sum") == "Adds.");
    assert(summaryOf("Adds.\n---\nadd();\n---") == "Adds." && summaryOf("Returns: the sum") == "Returns: the sum");
    assert(summaryOf("Note this: it\nadds") == "Note this: it adds");
    assert(summaryOf("ab\u00E9\u00E9cd", 6) == "ab..." && summaryOf("abcdef", 6) == "abcdef" && summaryOf("abcdefg", 6) == "abc...");
}
