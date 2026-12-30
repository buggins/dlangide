/**
    Renaming a module (#761) or a package (#289): the edits that follow a D file's or a folder's rename, found with the
    lexer (imports are syntax: no DCD needed), as pure functions on texts. The flows are in `dlangide.ui.renamefile`
    and `dlangide.ui.renamefolder`.
*/
module dlangide.tools.d.renamemodule;

import std.algorithm : canFind, sort;
import std.array : array, join, split;

import dparse.lexer;

import dlangide.tools.d.dcdreferences : lexSource;

/// a replacement in a text: `oldText` at the byte `offset` becomes `newText`
struct TextEdit {
    size_t offset;
    string oldText;
    string newText;
}

/// the edits of one text, and the mentions of the old name left as they are
struct ModuleEdits {
    TextEdit[] edits;
    /// string literals (string mixins, `__traits` arguments) with the old name, and module names split over lines
    size_t notChanged;
}

/// the module name declared by `text` (D source without a byte order mark), or null if it has no module declaration
string declaredModuleName(string text) {
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(text, stringCache);
    foreach (i, ref t; tokens) {
        if (t.type != tok!"module")
            continue;
        string[] chain;
        size_t end;
        if (readChain(tokens, i + 1, chain, end))
            return chain.join(".");
        return null;
    }
    return null;
}

/// the module name of a file without a module declaration: its path under the source folder `sourcePath`, without
/// the extension, with dots for the separators; null if the file is not under it
string implicitModuleName(string sourcePath, string fileName) {
    import dlangide.tools.d.dcdreferences : sameFile;
    import std.path : buildNormalizedPath, pathSplitter, stripExtension;
    string dir = buildNormalizedPath(sourcePath);
    string file = buildNormalizedPath(fileName);
    if (file.length <= dir.length || !sameFile(file[0 .. dir.length], dir)
            || (file[dir.length] != '/' && file[dir.length] != '\\'))
        return null;
    return file[dir.length + 1 .. $].stripExtension.pathSplitter.array.join(".");
}

/// true if `name` is a module name: identifiers (no keywords) joined by dots
bool isModuleName(string name) {
    import dlangide.tools.d.renamesymbol : isIdentifierName;
    if (!name.length)
        return false;
    foreach (part; name.split("."))
        if (!isIdentifierName(part))
            return false;
    return true;
}

/**
    True if the modules or packages `a` and `b` can't both exist: the same name, or one is a package of the other
    (D doesn't allow a module `a` next to a package `a`, #328). With `aIsPackageFile`, `a` is the name of a
    `package.d` (declared, or its path's with `.package` at the end): the package `a`, so `b` may be inside it.
*/
bool moduleNamesClash(string a, string b, bool aIsPackageFile = false) {
    import std.algorithm : endsWith, startsWith;
    if (aIsPackageFile && a.endsWith(".package"))
        a = a[0 .. $ - ".package".length];
    if (!a.length || !b.length)
        return false;
    return a == b || a.startsWith(b ~ ".") || (!aIsPackageFile && b.startsWith(a ~ "."));
}

/**
    True if `name` can be a file's new name in its folder: not empty, no path separators, not `.` or `..`, none of the
    characters Windows forbids, no control characters, and not a Windows device name (`con.d`).
*/
bool isFileName(string name) {
    import std.path : stripExtension;
    import std.uni : toLower;
    if (!name.length || name == "." || name == "..")
        return false;
    foreach (dchar c; name)
        if (c < 0x20 || `/\<>:"|?*`.canFind(c))
            return false;
    string base = name.stripExtension.toLower;
    if (["con", "prn", "aux", "nul"].canFind(base))
        return false;
    if (base.length == 4 && (base[0 .. 3] == "com" || base[0 .. 3] == "lpt") && base[3] >= '1' && base[3] <= '9')
        return false;
    return true;
}

/// reads `identifier (. identifier)*` from `tokens[start]`; `end` is the index after it; false if there is no
/// identifier at `start`
private bool readChain(const(Token)[] tokens, size_t start, out string[] chain, out size_t end) {
    size_t i = start;
    while (i < tokens.length && tokens[i].type == tok!"identifier") {
        chain ~= tokens[i].text;
        i++;
        if (i + 1 < tokens.length && tokens[i].type == tok!"." && tokens[i + 1].type == tok!"identifier")
            i++;
        else
            break;
    }
    end = i;
    return chain.length > 0;
}

/// the text of `tokens[first .. end]` in `text`: from the first token's start to the last one's end
private string spanText(string text, const(Token)[] tokens, size_t first, size_t end) {
    const(Token)* last = &tokens[end - 1];
    return text[tokens[first].index .. last.index + last.text.length];
}

/**
    The edits renaming the module `oldName` to `newName` in `text` (D source without a byte order mark):
    - imports of it, in every form (`static`, `public`, renamed, in lists, selective: not the imported symbols);
    - with `moduleDeclaration`, the text's own `module` declaration of it (only in the renamed file itself);
    - with `qualifiedUses`, fully qualified uses (`a.b.old.f`) when the name has a package: a lone `old.f` could be a
      variable.
    Module names split over lines are left as they are (counted in `notChanged`, as string literals with the name).
*/
ModuleEdits moduleRenameEdits(string text, string oldName, string newName, bool moduleDeclaration,
        bool qualifiedUses) {
    return renameEdits(text, oldName, newName, moduleDeclaration, qualifiedUses, false);
}

/**
    The edits renaming the package `oldName` to `newName` in `text` (#289), as `moduleRenameEdits` for each module in
    it: the start of the names of its modules (and of the package itself, its `package.d`) in imports, with
    `moduleDeclarations` in `module` declarations (the files in the package's folder), with `qualifiedUses` in fully
    qualified uses when the package's name has a parent package.
*/
ModuleEdits packageRenameEdits(string text, string oldName, string newName, bool moduleDeclarations,
        bool qualifiedUses) {
    return renameEdits(text, oldName, newName, moduleDeclarations, qualifiedUses, true);
}

/// the edits of `moduleRenameEdits`, or with `prefix` of `packageRenameEdits`: names that start with `oldName`
private ModuleEdits renameEdits(string text, string oldName, string newName, bool moduleDeclaration,
        bool qualifiedUses, bool prefix) {
    ModuleEdits res;
    string last = oldName.split(".")[$ - 1];
    if (!text.canFind(last))
        return res;
    string[] oldChain = oldName.split(".");
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(text, stringCache);

    // a module (package) name of the old name: the whole chain, or with `prefix` its start
    bool matches(const(string)[] chain) {
        return prefix ? chain.length >= oldChain.length && chain[0 .. oldChain.length] == oldChain : chain == oldChain;
    }
    // the tokens of the old name from `first`: its last identifier is token first + 2 * (length - 1)
    size_t oldNameEnd(size_t first) {
        return first + 2 * (oldChain.length - 1) + 1;
    }

    void add(size_t first, size_t end) {
        string old = spanText(text, tokens, first, end);
        if (old.canFind('\n')) {
            res.notChanged++;
            return;
        }
        res.edits ~= TextEdit(tokens[first].index, old, newName);
    }

    size_t i = 0;
    while (i < tokens.length) {
        const(Token)* t = &tokens[i];
        if (t.type == tok!"module") {
            // the declared name is no qualified use, also where the declaration is not to be changed
            string[] chain;
            size_t end;
            if (readChain(tokens, i + 1, chain, end) && moduleDeclaration && matches(chain))
                add(i + 1, oldNameEnd(i + 1));
            i = end > i ? end : i + 1;
        } else if (t.type == tok!"import" && !(i + 1 < tokens.length && tokens[i + 1].type == tok!"(")) {
            // import declaration: (alias =)? chain, ... (: bindings)? ;
            i++;
            while (i < tokens.length) {
                if (i + 1 < tokens.length && tokens[i].type == tok!"identifier" && tokens[i + 1].type == tok!"=")
                    i += 2; // a renamed import
                string[] chain;
                size_t end;
                if (!readChain(tokens, i, chain, end))
                    break;
                if (matches(chain))
                    add(i, oldNameEnd(i));
                i = end;
                if (i < tokens.length && tokens[i].type == tok!",") {
                    i++;
                    continue;
                }
                break;
            }
            // the bindings of a selective import are symbols, not modules
            while (i < tokens.length && tokens[i].type != tok!";")
                i++;
        } else if (t.type == tok!"identifier" && qualifiedUses && oldChain.length > 1
                && (i == 0 || tokens[i - 1].type != tok!".")) {
            string[] chain;
            size_t end;
            readChain(tokens, i, chain, end);
            if (chain.length >= oldChain.length && chain[0 .. oldChain.length] == oldChain) {
                add(i, oldNameEnd(i)); // the module's (package's) part of the chain

            }
            i = end;
        } else {
            if ((t.type == tok!"stringLiteral" || t.type == tok!"wstringLiteral" || t.type == tok!"dstringLiteral")
                    && t.text.canFind(oldName))
                res.notChanged++;
            i++;
        }
    }
    return res;
}

/**
    `text` with the edits applied (byte offsets in it, any order). Returns false, leaving `result` null, if an
    edit's old text is not at its offset (the text changed since the edits were found) or two edits overlap.
*/
bool applyTextEdits(string text, const(TextEdit)[] edits, out string result) {
    TextEdit[] sorted = edits.dup;
    sorted.sort!((a, b) => a.offset < b.offset);
    size_t pos = 0;
    char[] res;
    foreach (e; sorted) {
        if (e.offset < pos || e.offset > text.length || text.length - e.offset < e.oldText.length
                || text[e.offset .. e.offset + e.oldText.length] != e.oldText)
            return false;
        res ~= text[pos .. e.offset];
        res ~= e.newText;
        pos = e.offset + e.oldText.length;
    }
    res ~= text[pos .. $];
    result = cast(string)res; // a new array, not used elsewhere
    return true;
}

/// the lines (0-based) from the first to the last one an edit touches in `text`, as `first` and `last`; false if
/// there are no edits
bool editedLines(string text, const(TextEdit)[] edits, out int first, out int last) {
    if (!edits.length)
        return false;
    first = int.max;
    last = -1;
    foreach (e; edits) {
        int line = cast(int)text[0 .. e.offset].count('\n');
        if (line < first)
            first = line;
        if (line > last)
            last = line;
    }
    return true;
}

private size_t count(string s, char c) {
    size_t n;
    foreach (ch; s)
        if (ch == c)
            n++;
    return n;
}

unittest {
    assert(declaredModuleName("// header\nmodule a.b . c;\nimport x;") == "a.b.c");
    assert(declaredModuleName("deprecated(\"old\") module m;") == "m");
    assert(declaredModuleName("import x; void f() {}") is null);
    version (Posix) {
        assert(implicitModuleName("/p/source", "/p/source/pkg/sub/mod.d") == "pkg.sub.mod");
        assert(implicitModuleName("/p/source/", "/p/source/app.d") == "app");
        assert(implicitModuleName("/p/source", "/p/sourcex/app.d") is null);
        import dlangide.tools.d.dcdreferences : sameFile;
        assert(implicitModuleName("/p/Source", "/p/source/app.d") == (sameFile("a", "A") ? "app" : null)); // Windows, macOS
        assert(implicitModuleName("/p/source", "/p/other/app.d") is null);
    }
    assert(isModuleName("a.b.c") && isModuleName("app") && !isModuleName("a..b") && !isModuleName("a.int")
        && !isModuleName("") && !isModuleName("my-mod"));
    assert(moduleNamesClash("geom.util", "geom.util") && moduleNamesClash("geom", "geom.util")
        && moduleNamesClash("geom.util.x", "geom.util"));
    assert(!moduleNamesClash("geom.utils", "geom.util") && !moduleNamesClash("geo", "geom.util")
        && !moduleNamesClash(null, "geom") && !moduleNamesClash("geom.a", "geom.b"));
    // a package.d: modules may go into its package, not take its name or contain it
    assert(!moduleNamesClash("geom", "geom.util", true) && !moduleNamesClash("geom.package", "geom.util", true));
    assert(moduleNamesClash("geom", "geom", true) && moduleNamesClash("geom.package", "geom", true)
        && moduleNamesClash("geom.shapes", "geom", true) && !moduleNamesClash("geometry", "geom", true));
    assert(isFileName("util.d") && isFileName("my file.txt") && isFileName("console.d"));
    assert(!isFileName("") && !isFileName("..") && !isFileName("a/b.d") && !isFileName("a\\b.d")
        && !isFileName("a:b") && !isFileName("con.d") && !isFileName("COM1") && !isFileName("a\tb"));
}

unittest {
    string text = "module app;\n"
        ~ "import std.stdio, a.b.old;\n"
        ~ "static import a.b.old;\n"
        ~ "public import x = a.b.old : old, f;\n"
        ~ "import a.b.older, a.b.old.sub, a.b . old;\n"
        ~ "// import a.b.old;\n"
        ~ "enum s = import(\"a.b.old\");\n"
        ~ "void g() { a.b.old.f(); old.f(); c.a.b.old.f(); auto v = a.b.old; }\n"
        ~ "auto w = get().a.b.old;\n"
        ~ "mixin(\"import a.b.old;\");\n"
        ~ "import a.b.\nold;\n";
    ModuleEdits e = moduleRenameEdits(text, "a.b.old", "a.b.renamed", false, true);
    string result;
    assert(applyTextEdits(text, e.edits, result));
    assert(result == "module app;\n"
        ~ "import std.stdio, a.b.renamed;\n"
        ~ "static import a.b.renamed;\n"
        ~ "public import x = a.b.renamed : old, f;\n"
        ~ "import a.b.older, a.b.old.sub, a.b.renamed;\n"
        ~ "// import a.b.old;\n"
        ~ "enum s = import(\"a.b.old\");\n"
        ~ "void g() { a.b.renamed.f(); old.f(); c.a.b.old.f(); auto v = a.b.renamed; }\n"
        ~ "auto w = get().a.b.old;\n"
        ~ "mixin(\"import a.b.old;\");\n"
        ~ "import a.b.\nold;\n", result);
    // the import(" ") and mixin strings, and the split name
    assert(e.notChanged == 3);
    int first, last;
    assert(editedLines(text, e.edits, first, last) && first == 1 && last == 7);

    // a module without a package: imports only; its own declaration only when asked
    string single = "module util;\nimport util;\nvoid f() { util.g(); }\n";
    e = moduleRenameEdits(single, "util", "tools", true, true);
    assert(applyTextEdits(single, e.edits, result)
        && result == "module tools;\nimport tools;\nvoid f() { util.g(); }\n");
    e = moduleRenameEdits(single, "util", "tools", false, true);
    assert(applyTextEdits(single, e.edits, result)
        && result == "module util;\nimport tools;\nvoid f() { util.g(); }\n");
    assert(moduleRenameEdits("import other;", "util", "tools", false, true).edits is null);

    // a changed text: nothing is applied
    e = moduleRenameEdits(single, "util", "tools", true, true);
    assert(!applyTextEdits("module util;\n\nimport util;\n", e.edits, result) && result is null);
    assert(!editedLines(single, null, first, last));
}

/// a package rename (#289): the start of its modules' names, in imports, declarations and qualified uses
unittest {
    import std.algorithm : startsWith;
    string text = "module a.pkg.mod;\n"
        ~ "import a.pkg, a.pkg.x, a.pkgs.y, b.a.pkg.z;\n"
        ~ "import r = a.pkg.sub.deep : pkg;\n"
        ~ "void f() { a.pkg.x.g(); pkg.x.g(); a.pkgs.y.g(); }\n"
        ~ "enum s = \"a.pkg.x\";\n";
    ModuleEdits e = packageRenameEdits(text, "a.pkg", "a.lib", true, true);
    string result;
    assert(applyTextEdits(text, e.edits, result));
    assert(result == "module a.lib.mod;\n"
        ~ "import a.lib, a.lib.x, a.pkgs.y, b.a.pkg.z;\n"
        ~ "import r = a.lib.sub.deep : pkg;\n"
        ~ "void f() { a.lib.x.g(); pkg.x.g(); a.pkgs.y.g(); }\n"
        ~ "enum s = \"a.pkg.x\";\n", result);
    assert(e.notChanged == 1);
    // a file outside the package's folder: its own declaration stays
    e = packageRenameEdits(text, "a.pkg", "a.lib", false, true);
    assert(applyTextEdits(text, e.edits, result) && result.startsWith("module a.pkg.mod;\nimport a.lib,"));
    // a top-level package: imports and declarations, no qualified uses (`pkg.x` could be a variable's field)
    string top = "module pkg.mod;\nimport pkg.x;\nvoid f() { pkg.x.g(); }\n";
    e = packageRenameEdits(top, "pkg", "lib", true, true);
    assert(applyTextEdits(top, e.edits, result)
        && result == "module lib.mod;\nimport lib.x;\nvoid f() { pkg.x.g(); }\n", result);
    // the module rename doesn't change the modules of a package with the module's name
    assert(moduleRenameEdits("import a.pkg.x;", "a.pkg", "a.lib", false, true).edits is null);
}
