/// Adds an import to a D file and sorts its imports (#854), as pure functions on the text. Only the imports at module level count, and
/// not those in `version` or `static if`
module dlangide.tools.d.importedit;

import dparse.ast;

/// a changed text
struct ImportEdit {
    /// null: nothing had to be changed
    string text;
    /// the first changed line, 0-based
    int line;
    /// how many lines from there are new or in another order
    int count;
    /// why it isn't possible; null if it is
    string error;
}

/// an import declaration at module level
private struct Import {
    /// of the first module
    string moduleName;
    /// `import a, b;`
    bool severalModules;
    /// it has a name of its own, or is `static`: the module's symbols can't be used by their names alone
    bool isRenamed;
    bool isStatic;
    /// others that import this file get the names, too, maybe only some of them (`package import`)
    bool isPublic;
    /// it is so for all that follows a label: `public:`
    bool isBelowPublic;
    /// `import a : symbols;`
    string[] symbols;
    /// offsets of the symbols, with those that are renamed: `name = original`
    size_t[] symbolBegins;
    /// where the last symbol ends
    size_t symbolsEnd;
    /// offsets of the declaration, with its attributes and semicolon
    size_t begin;
    /// ditto
    size_t end;
    /// its lines, with the comments directly above it, if there is nothing else but a comment after it; else both 0. `linesEnd` is
    /// after the line end
    size_t linesBegin;
    /// ditto
    size_t linesEnd;
    /// before the declaration
    string indentation;

    bool hasOwnLines() const { return linesEnd > linesBegin; }
}

private struct Imports {
    Import[] list;
    /// after the semicolon of the module declaration; 0 without one
    size_t moduleEnd;
    /// the module declaration has no semicolon: what follows can be read wrongly
    bool isModuleBroken;
    /// after `#!...`; 0 without one
    size_t scriptLineEnd;
}

/// `text` without a byte order mark
private Imports findImports(string text) {
    import dlangide.tools.d.parsecode : codeEnd, codeTokens, parseCode;
    import dparse.lexer : StringCache, Token, tok;
    import dparse.rollback_allocator : RollbackAllocator;
    import std.algorithm : any, map;
    import std.array : join;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = codeTokens(text, stringCache);
    RollbackAllocator rba;
    Module m = parseCode(tokens, "", &rba);
    immutable size_t end = codeEnd(tokens);
    Imports res;
    if (text.length > 1 && text[0 .. 2] == "#!")
        res.scriptLineEnd = lineEnd(text, 0);
    if (const ModuleDeclaration declaration = m.moduleDeclaration) {
        const(Token)[] t = declaration.tokens;
        const(Token)[] names = declaration.moduleName ? declaration.moduleName.identifiers : null;
        if (t.length > 1 && names.length && t[$ - 1].type == tok!";" && t[$ - 1].index < end && t[$ - 2].index == names[$ - 1].index)
            res.moduleEnd = t[$ - 1].index + 1;
        else
            res.isModuleBroken = true;
    } else
        foreach (i, ref t; tokens) // `deprecated("") module`, but not `is(x == module)`
            res.isModuleBroken |= t.type == tok!"module" && (!i || tokens[i - 1].type != tok!"==");
    bool isBelowPublic, isBelowStatic;
    foreach (d; m.declarations) {
        if (d && d.attributeDeclaration && d.attributeDeclaration.attribute) {
            void addLabel(const Attribute a) {
                if (isProtection(a.attribute.type))
                    isBelowPublic = a.attribute.type != tok!"private";
                else if (a.attribute.type == tok!"static")
                    isBelowStatic = true;
            }
            foreach (a; d.attributes) // `public @safe:`
                addLabel(a);
            addLabel(d.attributeDeclaration.attribute);
        }
        if (!d || !d.importDeclaration || !d.tokens.length || d.tokens[$ - 1].type != tok!";"
                || d.tokens[$ - 1].index >= end)
            continue;
        const ImportDeclaration declaration = d.importDeclaration;
        const(SingleImport)[] modules = declaration.singleImports;
        Import i;
        if (declaration.importBindings) {
            modules ~= declaration.importBindings.singleImport;
            foreach (b; declaration.importBindings.importBinds) {
                i.symbols ~= b.left.text.idup;
                i.symbolBegins ~= b.left.index;
                const Token last = b.right.text.length ? b.right : b.left;
                i.symbolsEnd = last.index + last.text.length;
            }
        }
        if (!modules.length || modules.any!(s => !s || !s.identifierChain))
            continue;
        i.moduleName = modules[0].identifierChain.identifiers.map!(t => t.text).join(".").idup;
        i.severalModules = modules.length > 1;
        i.isRenamed = modules[0].rename.text.length > 0;
        i.isBelowPublic = i.isPublic = isBelowPublic;
        i.isStatic = isBelowStatic;
        foreach (a; d.attributes) {
            if (isProtection(a.attribute.type))
                i.isPublic = a.attribute.type != tok!"private";
            else if (a.attribute.type == tok!"static")
                i.isStatic = true;
        }
        i.begin = d.tokens[0].index;
        i.end = d.tokens[$ - 1].index + 1;
        size_t begin = i.begin;
        while (begin > 0 && (text[begin - 1] == ' ' || text[begin - 1] == '\t'))
            begin--;
        if ((begin == 0 || text[begin - 1] == '\n') && endsLine(text, i.end)) {
            i.indentation = text[begin .. i.begin];
            i.linesBegin = commentsBegin(text, begin, d.tokens[0], res.scriptLineEnd);
            i.linesEnd = lineEnd(text, i.end);
        }
        res.list ~= i;
    }
    return res;
}

private bool isProtection(imported!"dparse.lexer".IdType type) {
    import dparse.lexer : tok;
    return type == tok!"public" || type == tok!"private" || type == tok!"package" || type == tok!"protected" || type == tok!"export";
}

/// where the comments directly above the line at `pos`, that of `token`, begin; `pos` without any. DUB's recipe isn't one of them
private size_t commentsBegin(string text, size_t pos, const ref imported!"dparse.lexer".Token token, size_t first) {
    import dparse.lexer : tok;
    import std.algorithm : startsWith;
    import std.string : lastIndexOf, strip;
    foreach_reverse (ref t; token.leadingTrivia) {
        if (t.type != tok!"comment" || t.index >= pos)
            continue;
        immutable size_t begin = text[0 .. t.index].lastIndexOf('\n') + 1;
        // alone in its lines, and without an empty line below
        if (begin < first || text[begin .. t.index].strip.length || lineEnd(text, t.index + t.text.length) < pos
                || text[t.index + t.text.length .. pos].strip.length || isRecipe(t.text))
            break;
        pos = begin;
    }
    return pos;
}

private bool isRecipe(string comment) {
    import std.algorithm : startsWith;
    import std.string : stripLeft;
    return comment.length > 2 && (comment[1] == '+' || comment[1] == '*') && comment[2 .. $].stripLeft.startsWith("dub.");
}

/// the offset after the line's end
private size_t lineEnd(string text, size_t pos) {
    while (pos < text.length)
        if (text[pos++] == '\n')
            break;
    return pos;
}

/// there is only white space or a comment to the end of the line
private bool endsLine(string text, size_t pos) {
    import std.algorithm : startsWith;
    import std.string : indexOf, strip;
    string rest = text[pos .. lineEnd(text, pos)].strip;
    if (!rest.length || rest.startsWith("//"))
        return true;
    return rest.startsWith("/*") && rest.indexOf("*/") == rest.length - 2 && rest.length >= 4;
}

private string newLine(string text) {
    import std.string : indexOf;
    ptrdiff_t end = text.indexOf('\n');
    return end > 0 && text[end - 1] == '\r' ? "\r\n" : "\n";
}

/// imports in lines that follow each other, without an empty line between them
private Import[][] blocks(Import[] imports) {
    Import[][] res;
    foreach (n, ref i; imports) {
        if (!i.hasOwnLines)
            continue;
        if (n > 0 && imports[n - 1].hasOwnLines && imports[n - 1].linesEnd == i.linesBegin)
            res[$ - 1] ~= i;
        else
            res ~= [i];
    }
    return res;
}

private ImportEdit insertion(string text, size_t pos, string inserted, int skippedLines = 0) {
    import std.algorithm : count;
    return ImportEdit(text[0 .. pos] ~ inserted ~ text[pos .. $], cast(int)text[0 .. pos].count('\n') + skippedLines, 1);
}

/**
    `text` (without a byte order mark) with an import of `moduleName`: in the block with the modules that have the most of its name,
    at its place if the block is sorted, else at its end.

    `symbol`: the name that is needed. If the module is imported with `: names`, it is added to them; else the import gets only this
    name if `selective`.
*/
ImportEdit addImport(string text, string moduleName, string symbol, bool selective) {
    import std.algorithm : canFind, isSorted, map;
    import std.string : strip;
    Imports imports = findImports(text);
    if (imports.isModuleBroken)
        return ImportEdit(null, 0, 0, BROKEN);
    foreach (ref i; imports.list) {
        if (i.moduleName != moduleName || i.severalModules || i.isRenamed || i.isStatic)
            continue;
        if (!i.symbols.length || i.symbols.canFind(symbol))
            return ImportEdit.init;
    }
    foreach (ref i; imports.list) {
        // not to a public one: it would offer the name to others
        if (i.moduleName != moduleName || i.severalModules || i.isRenamed || i.isStatic || i.isPublic || !i.symbols.length)
            continue;
        if (i.symbols.isSorted)
            foreach (n, s; i.symbols)
                if (s > symbol)
                    return insertion(text, i.symbolBegins[n], symbol ~ ", ");
        return insertion(text, i.symbolsEnd, ", " ~ symbol);
    }
    string line = "import " ~ moduleName ~ (selective ? " : " ~ symbol : "") ~ ";";
    string nl = newLine(text);
    if (Import[][] all = blocks(imports.list)) {
        size_t best = all.length - 1, bestCommon;
        foreach (n, block; all)
            foreach (ref i; block) {
                immutable size_t common = commonNames(i.moduleName, moduleName);
                if (common > bestCommon) {
                    bestCommon = common;
                    best = n;
                }
            }
        Import[] block = all[best];
        string indentation = block[0].indentation;
        if (block[0].isBelowPublic)
            line = "private " ~ line;
        if (block.map!(i => i.moduleName).isSorted)
            foreach (ref i; block)
                if (i.moduleName > moduleName)
                    return insertion(text, i.linesBegin, indentation ~ line ~ nl);
        immutable size_t end = block[$ - 1].linesEnd;
        if (text[end - 1] != '\n')
            return insertion(text, end, nl ~ indentation ~ line, 1);
        return insertion(text, end, indentation ~ line ~ nl);
    }
    if (imports.list.length) // with other code in the same line
        return insertion(text, imports.list[0].begin, (imports.list[0].isBelowPublic ? "private " : "") ~ line ~ " ");
    if (immutable size_t end = imports.moduleEnd) {
        if (!endsLine(text, end))
            return insertion(text, end, " " ~ line);
        immutable size_t next = lineEnd(text, end);
        if (text[next - 1] != '\n')
            return insertion(text, next, nl ~ nl ~ line ~ nl, 2);
        immutable bool emptyLine = next == text.length || !text[next .. lineEnd(text, next)].strip.length;
        return insertion(text, next, nl ~ line ~ nl ~ (emptyLine ? "" : nl), 1);
    }
    return insertion(text, startOfCode(text, imports.scriptLineEnd), line ~ nl ~ nl);
}

/// true if the name at `offset`, or right before it, can't need an import: it is in an import or in the module declaration, a label,
/// the name of an argument, or a word that only D itself knows there: `scope(exit)`, `version(Posix)`, `@safe`
bool needsNoImport(string text, size_t offset) {
    import dparse.lexer : IdType, tok;
    import std.algorithm : among;
    const tokens = tokensOf(text);
    bool isInImport;
    foreach (n, ref t; tokens) {
        if (t.type == tok!"identifier" && offset >= t.index && offset <= t.index + t.text.length) {
            IdType before(size_t count) {
                return n >= count ? tokens[n - count].type : tok!";";
            }
            immutable IdType previous = before(1);
            if (isInImport)
                return true;
            if (previous == tok!"(" && before(2).among(tok!"scope", tok!"version", tok!"debug", tok!"pragma", tok!"extern", tok!"__traits"))
                return true;
            if ((previous == tok!"=" && before(2).among(tok!"version", tok!"debug"))
                    || previous.among(tok!"goto", tok!"break", tok!"continue"))
                return true;
            if (previous == tok!"@" && t.text.among("safe", "trusted", "system", "nogc", "property", "disable", "live"))
                return true;
            return n + 1 < tokens.length && tokens[n + 1].type == tok!":"
                && previous.among(tok!";", tok!"{", tok!"}", tok!"(", tok!",");
        }
        if (t.index >= offset)
            break;
        if (t.type.among(tok!";", tok!"{", tok!"}"))
            isInImport = false;
        else if (t.type == tok!"module" || (t.type == tok!"import" && (n + 1 == tokens.length || tokens[n + 1].type != tok!"("))) // not a file's text
            isInImport = true;
    }
    return false;
}

private auto tokensOf(string text) {
    import dlangide.tools.d.parsecode : codeTokens;
    import dparse.lexer : StringCache;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    auto tokens = codeTokens(text, stringCache);
    foreach (ref t; tokens)
        t.text = t.text.idup; // the cache is gone after this
    return tokens;
}

/// true if an import makes `name` known at `offset`: one at module level, or one before it in the blocks around it, also if it is only
/// for a `version` or `static if`. `offers`: whether a module has the name
bool isImportedAt(string text, size_t offset, string name, scope bool delegate(string moduleName) offers) {
    import dparse.lexer : tok;
    static struct Block {
        bool opensScope;
        bool hasImport;
    }
    const tokens = tokensOf(text);
    Block[] blocks = [Block(true)];
    size_t scopes = 1;
    bool res;
    bool isAfter;
    foreach (n, ref t; tokens) {
        if (!isAfter && t.index >= offset) {
            isAfter = true;
            res = blocks[$ - 1].hasImport;
        }
        if (t.type == tok!"{") {
            immutable bool opensScope = !isConditional(tokens[0 .. n]);
            blocks ~= Block(opensScope, blocks[$ - 1].hasImport);
            scopes += opensScope;
        } else if (t.type == tok!"}" && blocks.length > 1) {
            immutable Block closed = blocks[$ - 1];
            blocks.length--;
            scopes -= closed.opensScope;
            if (!closed.opensScope)
                blocks[$ - 1].hasImport |= closed.hasImport;
        } else if (t.type == tok!"import" && !isStatic(tokens[0 .. n]) && importHas(tokens[n + 1 .. $], name, offers)) {
            if (scopes == 1) // for the whole file
                return true;
            blocks[$ - 1].hasImport = true;
        }
    }
    return isAfter ? res : blocks[$ - 1].hasImport;
}

/// `before`: the tokens before a `{`: those of `version`, `debug`, `static if` and `else` open no scope
private bool isConditional(Token)(const(Token)[] before) {
    import dparse.lexer : tok;
    if (!before.length)
        return false;
    if (before[$ - 1].type == tok!"else" || before[$ - 1].type == tok!"debug")
        return true;
    if (before[$ - 1].type != tok!")")
        return false;
    size_t open;
    foreach_reverse (i, ref t; before) {
        if (t.type == tok!")")
            open++;
        else if (t.type == tok!"(" && --open == 0) {
            if (i > 0 && (before[i - 1].type == tok!"version" || before[i - 1].type == tok!"debug"))
                return true;
            return i > 1 && before[i - 1].type == tok!"if" && before[i - 2].type == tok!"static";
        }
    }
    return false;
}

/// `before`: the tokens before an `import`
private bool isStatic(Token)(const(Token)[] before) {
    import dparse.lexer : tok;
    foreach_reverse (ref t; before) {
        if (t.type == tok!"static")
            return true;
        if (!isProtection(t.type))
            break;
    }
    return false;
}

/// `tokens`: after `import`
private bool importHas(Token)(const(Token)[] tokens, string name, scope bool delegate(string moduleName) offers) {
    import dparse.lexer : tok;
    string moduleName;
    bool isRenamed;
    foreach (i, ref part; tokens) {
        if (part.type == tok!"identifier")
            moduleName ~= part.text;
        else if (part.type == tok!".")
            moduleName ~= ".";
        else if (part.type == tok!"=") { // f = std.file
            isRenamed = true;
            moduleName = null;
        } else if (part.type == tok!":") {
            foreach (k, ref symbol; tokens[i + 1 .. $]) {
                if (symbol.type == tok!";")
                    break;
                // `name = original`: the original isn't known
                if (symbol.type == tok!"identifier" && symbol.text == name && tokens[i + k].type != tok!"=")
                    return true;
            }
            return false;
        } else if (part.type == tok!"," || part.type == tok!";") {
            if (!isRenamed && moduleName.length && offers(moduleName))
                return true;
            if (part.type == tok!";")
                return false;
            moduleName = null;
            isRenamed = false;
        } else
            return false; // import("file")
    }
    return false;
}

/// how many of the first names are the same: 2 for "std.algorithm.sorting" and "std.algorithm"
private size_t commonNames(string a, string b) {
    import std.algorithm : splitter;
    import std.range : zip;
    size_t res;
    foreach (names; zip(a.splitter('.'), b.splitter('.'))) {
        if (names[0] != names[1])
            break;
        res++;
    }
    return res;
}

/// after the comment at the start of a file without a module declaration, if it is the file's and not that of the first declaration:
/// DUB's recipe, or one with an empty line after it
private size_t startOfCode(string text, size_t pos) {
    import std.algorithm : startsWith;
    import std.string : indexOf, strip;
    size_t comment = pos; // empty lines can be before it
    while (comment < text.length && !text[comment .. lineEnd(text, comment)].strip.length)
        comment = lineEnd(text, comment);
    size_t end = comment;
    while (text[end .. $].startsWith("//"))
        end = lineEnd(text, end);
    if (end == comment) {
        string closing = text[comment .. $].startsWith("/*") ? "*/" : text[comment .. $].startsWith("/+") ? "+/" : null;
        if (!closing)
            return pos;
        ptrdiff_t length = text[comment + 2 .. $].indexOf(closing);
        if (length < 0 || !endsLine(text, comment + 2 + length + 2))
            return pos;
        end = lineEnd(text, comment + 2 + length + 2);
        if (isRecipe(text[comment .. end]) && text[end - 1] == '\n')
            return end;
    }
    immutable size_t next = lineEnd(text, end);
    return next > end && text[next - 1] == '\n' && !text[end .. next].strip.length ? next : pos;
}

private enum string BROKEN = "the module declaration has no semicolon";

/// `text` with each block of imports sorted by the modules' names, with the comments directly above them. Imports with an empty line
/// between them are in different blocks, so that groups stay together
ImportEdit sortImports(string text) {
    import std.algorithm : count, isSorted, map, sort, SwapStrategy;
    import std.array : array;
    ImportEdit res;
    string sorted;
    size_t pos;
    Imports imports = findImports(text);
    if (imports.isModuleBroken)
        return ImportEdit(null, 0, 0, BROKEN);
    foreach (block; blocks(imports.list)) {
        if (block.map!(i => i.moduleName).isSorted)
            continue;
        immutable size_t begin = block[0].linesBegin, end = block[$ - 1].linesEnd;
        string nl = newLine(text);
        immutable bool open = text[end - 1] != '\n'; // the end of the file
        sorted ~= text[pos .. begin];
        size_t start = sorted.length;
        foreach (ref i; block.dup.sort!((a, b) => a.moduleName < b.moduleName, SwapStrategy.stable)) {
            string lines = text[i.linesBegin .. i.linesEnd];
            sorted ~= lines ~ (lines[$ - 1] == '\n' ? "" : nl);
        }
        if (open)
            sorted = sorted[0 .. $ - nl.length];
        pos = end;
        immutable int first = cast(int)sorted[0 .. start].count('\n');
        immutable int last = cast(int)sorted[0 .. $ - (open ? 0 : 1)].count('\n');
        if (!res.count)
            res.line = first;
        res.count = last - res.line + 1;
    }
    if (res.count)
        res.text = sorted ~ text[pos .. $];
    return res;
}

unittest {
    static string add(string text, string moduleName, string symbol = "x", bool selective = false) {
        ImportEdit e = addImport(text, moduleName, symbol, selective);
        import std.string : splitLines;
        if (e.text) // the line is the one with the import
            assert(e.text.splitLines[e.line] != (e.line < text.splitLines.length ? text.splitLines[e.line] : null), e.text);
        return e.text;
    }
    // sorted blocks: at its place
    string text = "module m;\n\nimport app.a;\nimport app.c;\n\nimport std.array;\nimport std.string; // for strip\n\nint x;\n";
    assert(add(text, "app.b") == "module m;\n\nimport app.a;\nimport app.b;\nimport app.c;\n\nimport std.array;\nimport std.string; // for strip\n\nint x;\n");
    assert(add(text, "std.uni") == "module m;\n\nimport app.a;\nimport app.c;\n\nimport std.array;\nimport std.string; // for strip\nimport std.uni;\n\nint x;\n");
    assert(add(text, "core.time", "msecs", true) == "module m;\n\nimport app.a;\nimport app.c;\n\nimport core.time : msecs;\nimport std.array;\nimport std.string; // for strip\n\nint x;\n");
    // not sorted: at the end; CRLF stays
    assert(add("module m;\r\nimport b;\r\nimport a;\r\n", "aa") == "module m;\r\nimport b;\r\nimport a;\r\nimport aa;\r\n");
    // the end of the file
    assert(add("import a;", "b") == "import a;\nimport b;");
    // already there
    assert(add(text, "std.array") is null && add("import m : a, x;", "m") is null && add("public import m;", "m") is null);
    // the names of a selective import
    assert(add("import m : a, z;\n", "m") == "import m : a, x, z;\n" && add("import m : a, b;\n", "m") == "import m : a, b, x;\n");
    assert(add("import m : z, a = b;\n", "m") == "import m : z, a = b, x;\n");
    assert(add("import m : z = q;\n", "m") == "import m : x, z = q;\n");
    // others don't give the name
    assert(add("static import m;\n", "m") == "static import m;\nimport m;\n" && add("import n = m;\n", "m") == "import n = m;\nimport m;\n");
    assert(add("public import m : a;\n", "m") == "public import m : a;\nimport m;\n");
    // no import yet
    assert(add("module m;\n\nint x;\n", "a") == "module m;\n\nimport a;\n\nint x;\n");
    assert(add("module m;\nint x;\n", "a") == "module m;\n\nimport a;\n\nint x;\n");
    assert(add("module m;", "a") == "module m;\n\nimport a;\n");
    assert(add("module m; int x;\n", "a") == "module m; import a; int x;\n");
    assert(add("/// doc\nint x;\n", "a") == "import a;\n\n/// doc\nint x;\n");
    assert(add("// license\n// more\n\n/// doc\nint x;\n", "a") == "// license\n// more\n\nimport a;\n\n/// doc\nint x;\n");
    assert(add("#!/usr/bin/env dub\n/+ dub.sdl:\nname \"a\"\n+/\nvoid main() {}\n", "a")
        == "#!/usr/bin/env dub\n/+ dub.sdl:\nname \"a\"\n+/\nimport a;\n\nvoid main() {}\n");
    assert(add("", "a") == "import a;\n\n");
    // other code in the line; imports in functions and versions don't count
    assert(add("import b; void f() {\n}\n", "a") == "import a; import b; void f() {\n}\n");
    assert(add("module m;\nvoid f() {\n    import a;\n}\nversion (X) import a;\n", "a")
        == "module m;\n\nimport a;\n\nvoid f() {\n    import a;\n}\nversion (X) import a;\n");
}

unittest {
    // each block by itself; comments and several lines stay with their import
    string text = "module m;\n\nimport c; // see c\npublic import b;\nimport a :\n    x,\n    y;\n\nimport e;\n// d is needed\nimport d;\nimport b, a;\nint z;\n";
    ImportEdit e = sortImports(text);
    assert(e.text == "module m;\n\nimport a :\n    x,\n    y;\npublic import b;\nimport c; // see c\n\nimport b, a;\n// d is needed\nimport d;\nimport e;\nint z;\n", e.text);
    assert(e.line == 2 && e.count == 10);
    e = sortImports(e.text);
    assert(!e.text && !e.count);
    e = sortImports("import b;\r\nimport a;");
    assert(e.text == "import a;\r\nimport b;" && e.line == 0 && e.count == 2);
    assert(!sortImports("import b; import a;\n").text && !sortImports("").text);
    // comments move with their import, not DUB's recipe
    e = sortImports("module m;\nimport c;\n/* of\n * b */\n// more\nimport b;\n");
    assert(e.text == "module m;\n/* of\n * b */\n// more\nimport b;\nimport c;\n" && e.line == 1 && e.count == 5, e.text);
    e = sortImports("#!x\n/+ dub.sdl:\n+/\nimport c;\nimport b;\n");
    assert(e.text == "#!x\n/+ dub.sdl:\n+/\nimport b;\nimport c;\n", e.text);
    e = addImport("// for d\nimport d;\n", "a", "x", false);
    assert(e.text == "import a;\n// for d\nimport d;\n" && e.line == 0, e.text);

    // comments in comments
    foreach (comment; ["/+\n/+ inner +/\nold +/\n", "/*\n// a\n// b */\n"]) {
        e = addImport("import z;\n" ~ comment ~ "import c;\n", "b", "x", false);
        assert(e.text == "import z;\n" ~ comment ~ "import c;\nimport b;\n", e.text);
        e = sortImports("module m;\nimport z;\n" ~ comment ~ "import c;\n");
        assert(e.text == "module m;\n" ~ comment ~ "import c;\nimport z;\n", e.text);
    }
    // two in a line stay where they are
    e = addImport("import z;\n/* a\n// b\n*/ // c\nimport c;\n", "b", "x", false);
    assert(e.text == "import z;\n/* a\n// b\n*/ // c\nimport b;\nimport c;\n", e.text);
    e = addImport("#!x\n\n/+ dub.sdl:\n+/\nint x;\n", "a", "x", false);
    assert(e.text == "#!x\n\n/+ dub.sdl:\n+/\nimport a;\n\nint x;\n", e.text);

    // `public:` doesn't make the new import public
    static string add(string text) { return addImport(text, "m", "x", false).text; }
    assert(add("public:\nimport m : a;\n") == "public:\nimport m : a;\nprivate import m;\n");
    assert(add("public:\nimport m;\n") is null);
    assert(add("public:\nimport z; int a;\n") == "public:\nprivate import m; import z; int a;\n");
    assert(add("public:\nprivate:\nimport a;\n") == "public:\nprivate:\nimport a;\nimport m;\n");
    assert(add("public:\nprivate import m : a;\n") == "public:\nprivate import m : a, x;\n");
    assert(add("public @safe:\nimport m : a;\n") == "public @safe:\nimport m : a;\nprivate import m;\n");
    assert(add("package import m : a;\n") == "package import m : a;\nimport m;\n");

    // no semicolon
    foreach (broken; ["module foo", "module foo\nint x;\n", "module foo\nimport a;\n", "module foo.\nint x;\n", "module f\n", "module a.b", "deprecated(\"\") module"])
        assert(addImport(broken, "m", "x", false).error && sortImports(broken).error && !add(broken), broken);
    assert(add("enum b = is(x == module);\n") == "import m;\n\nenum b = is(x == module);\n");
    foreach (unfinished; ["import a.b:", "import a : b,", "import a"]) // not a part of the imports
        assert(!sortImports("import c;\n" ~ unfinished).text.length, unfinished);
    assert(!addImport("deprecated(\"x\") module foo /* c */ ;\n", "m", "x", false).error);
}

unittest {
    // `|`: the offset
    static bool noImport(string marked) {
        import std.string : indexOf;
        immutable size_t at = marked.indexOf('|');
        return needsNoImport(marked[0 .. at] ~ marked[at + 1 .. $], at);
    }
    foreach (text; ["module m.|n;", "import |a.b;", "import a, b|;", "import a : na|me;", "void f() { import |d; }", "@safe import e|;",
            "scope(|exit) x();", "version(Po|six) {}", "debug (|a) {}", "pragma(|msg, a);", "extern(|C) int i;", "enum e = __traits(|compiles, a);",
            "version = |X;", "@sa|fe void f() {}", "void f() { |again: g(); }", "void f() { goto |again; }", "auto x = f(|name: 1);", "auto x = f(1, name|: 1);"])
        assert(noImport(text), text);
    foreach (text; ["int |x;", "void |f() {}", "auto s = import(\"file\") ~ |y;", "@|mine int i;", "auto x = a ? |b : c;", "auto x = f(|a, b);", "auto x = [|a: 1];",
            "auto x = __traits(compiles, |a);", "import a; |b c;", "|"])
        assert(!noImport(text), text);

    static bool imports(string marked) {
        import std.string : indexOf;
        immutable size_t at = marked.indexOf('|');
        return isImportedAt(marked[0 .. at] ~ marked[at + 1 .. $], at, "f", m => m == "a.b");
    }
    foreach (text; ["void g() { import a.b; |", "import x, a.b; |", "import a.b, x : y; |", "import q : e, f; |", "|import a.b;", "|version (x) { import a.b; }",
            "struct S { import q : f = g; void h() {} int i() { |", "void g() { version (x) { import a.b; } |", "void g() { debug { import a.b; } |",
            "void g() { static if (a(1)) { } else { import a.b; } |", "version (x) { void g() { import a.b; | } }"])
        assert(imports(text), text);
    foreach (text; ["import a; |", "import a.b.c; |", "import n = a.b; |", "import a.b : e; |", "auto s = import(\"a.b\"); |", "import a.b|", "import|", "|",
            "void g() { import a.b; } void h() { |", "void g() { if (a) { import a.b; } |", "void g() { | import a.b; }", "static import a.b; |",
            "private static import a.b; |", "import q : g = f; |", "} } |"])
        assert(!imports(text), text);
}
