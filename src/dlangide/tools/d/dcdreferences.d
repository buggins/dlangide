/**
    Find references (#747): the uses of a symbol in a set of files, with DCD as a library.

    DCD finds the uses of a symbol in one file only (`localUse`). These functions do the same steps for any file:
    lex it, build its scopes once (`generateAutocompleteTrees`), resolve each identifier with the symbol's name
    (`getSymbolsByTokenChain`, plus the UFCS fallback of `localUse`) and keep the ones that resolve to the declaration.
    They run in the DCD thread (`DCDInterface.findReferences`), with its module cache.
*/
module dlangide.tools.d.dcdreferences;

import std.algorithm : any, canFind, filter, map;
import std.array : array;
import std.path : buildNormalizedPath, absolutePath, filenameCmp;
import std.range : assumeSorted;
import std.string : join;

import dparse.ast;
import dparse.lexer;
import dlangide.tools.d.parsecode : codeTokens, parseCode;
import dparse.rollback_allocator : RollbackAllocator;
import dsymbol.conversion : generateAutocompleteTrees, ScopeSymbolPair;
import dsymbol.modulecache : ModuleCache;
import dsymbol.string_interning : internString, istring;
import dsymbol.symbol : DSymbol, CompletionKind;
import dsymbol.ufcs : getUFCSSymbolsForCursor;
import dsymbol.utils : getExpression;
import dcd.common.messages : AutocompleteRequest, AutocompleteResponse, RequestKind, CompletionType;
import dcd.server.autocomplete.symbols : findDeclaration;
import dcd.server.autocomplete.util : getSymbolsByTokenChain;

/// the declaration whose references are searched
struct ReferenceTarget {
    /// the symbol's name
    string name;
    /// the file with the declaration (absolute, normalized)
    string fileName;
    /// byte offset of the declaration in that file
    size_t offset;
    /// the name with its class, struct and function scopes (`Widget.measure`), as the task found it in the
    /// declaration's file; empty if the declaration is not a function
    string qualifiedName;
    /// true if `offset` is in the text given to DCD; false if it is in the file on disk, which can be the same file:
    /// a module it imports can import it again
    bool isInGivenText;
}

/// a use of the target symbol, or an identifier with its name that resolves to nothing (`resolved` false)
struct SymbolReference {
    /// the file (as given to `findReferencesInText`)
    string fileName;
    /// byte offset of the identifier
    size_t offset;
    /// line (0-based) and column (0-based, in code points: as the editor counts) of the identifier
    int line;
    int column;
    /// the text of the line, without leading and trailing white space
    string lineText;
    /// the innermost function, constructor, destructor or unittest containing it, with its class and struct names
    /// (`Widget.measure`); empty at module or class scope
    string enclosingFunction;
    /// the declaration of that function, to search its own callers (call tree, #757): its name and the byte offset
    /// of the name in this file; `callerOffset` is `size_t.max` if it has no callers to search (a constructor, a
    /// destructor, a unittest) or there is no enclosing function
    string callerName;
    size_t callerOffset = size_t.max;
    /// true if the identifier is the name of a declaration (the target itself, an overload of it): no use
    bool isDeclaration;
    /// false for an identifier with the name that resolves to no declaration (an unresolved candidate)
    bool resolved;
}

/// the absolute normalized form of a file name, for comparisons
string normalizedFileName(string fileName) {
    return fileName.length ? buildNormalizedPath(absolutePath(fileName)) : null;
}

/// true if both are the same file (normalized names; case-insensitive where the file system usually is)
bool sameFile(string a, string b) {
    return filenameCmp(a, b) == 0;
}

/// the key of a normalized file name for sets and maps: case-folded where `sameFile` ignores case
string fileKey(string fileName) {
    version (Windows) {
        import std.uni : toLower;
        return fileName.toLower;
    } else version (OSX) {
        import std.uni : toLower;
        return fileName.toLower;
    } else {
        return fileName;
    }
}

/// the tokens of a D source text, for the parser
const(Token)[] lexSource(string content, ref StringCache stringCache) {
    return codeTokens(content, stringCache);
}

/// the index in `tokens` of the identifier at `cursor` (a byte offset in it, or just after its end); -1 if none
ptrdiff_t identifierAt(const(Token)[] tokens, size_t cursor) {
    foreach (i, ref t; tokens) {
        if (t.index > cursor)
            break;
        // also with the cursor just after it: `a.b` with the cursor before the dot is `a`
        if (t.type == tok!"identifier" && cursor <= t.index + t.text.length)
            return i;
    }
    return -1;
}

/**
    The declaration of the identifier at `cursor` (a byte offset) in `content`, the text of `fileName`; false if the
    cursor is not on an identifier or DCD finds no declaration.
*/
bool findReferenceTarget(ref ModuleCache cache, const(string)[] importPaths, string fileName, string content,
        size_t cursor, out ReferenceTarget target) {
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(content, stringCache);
    ptrdiff_t tokenIndex = identifierAt(tokens, cursor);
    if (tokenIndex < 0)
        return false;
    const(Token)* token = &tokens[tokenIndex];
    AutocompleteRequest request;
    request.fileName = fileName;
    request.importPaths = importPaths.dup;
    request.sourceCode = cast(ubyte[])content;
    request.cursorPosition = token.index + 1;
    request.kind = RequestKind.symbolLocation;
    AutocompleteResponse response = findDeclaration(request, cache);
    if (response.symbolFilePath is null)
        return false;
    target.name = token.text.idup;
    // the declarations of the parsed text itself are in the file "stdin"
    target.fileName = response.symbolFilePath == "stdin" ? normalizedFileName(fileName)
        : normalizedFileName(response.symbolFilePath);
    target.offset = response.symbolLocation;
    target.isInGivenText = response.symbolFilePath == "stdin";
    return true;
}

/// true if the declaration at `offset` in `content` (the text of `fileName`) is local to a function (a local
/// variable, a parameter, a nested declaration): its references are in that file only
bool isLocalDeclaration(string content, string fileName, size_t offset) {
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    return FunctionRanges.collect(lexSource(content, stringCache), fileName).isLocal(offset);
}

/// true if `content` may have references to `name`: parsing is skipped for files without the text
bool mayReference(string content, string name) {
    return content.canFind(name);
}

/**
    The references to `target` in `content`, the text of `fileName` (absolute, normalized), sorted by offset: the
    identifiers named `target.name` that resolve to the declaration (any of an overload set), and the ones that
    resolve to nothing (`resolved` false). Identifiers that resolve to other declarations are left out.
*/
SymbolReference[] findReferencesInText(ref ModuleCache cache, string fileName, string content,
        const ref ReferenceTarget target) {
    if (!mayReference(content, target.name))
        return null;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(content, stringCache);
    const(Token)[] hits = tokens.filter!(t => t.type == tok!"identifier" && t.text == target.name).array;
    if (!hits.length)
        return null;

    RollbackAllocator rba;
    ScopeSymbolPair pair = generateAutocompleteTrees(tokens, &rba, -1, cache);
    scope (exit)
        pair.destroy();
    FunctionRanges functions = FunctionRanges.collect(tokens, fileName);
    LineIndex lines = LineIndex(content);
    auto sorted = assumeSorted(tokens);
    istring nameInterned = internString(target.name);

    SymbolReference[] res;
    foreach (ref t; hits) {
        size_t pos = t.index + 1;
        auto before = sorted.lowerBound(pos);
        DSymbol*[] symbols = getSymbolsByTokenChain(pair.scope_, getExpression(before), pos, CompletionType.location);
        if (!symbols.length) {
            // UFCS, as in DCD's localUse
            const(Token)[] beforeTokens = tokens[0 .. before.length];
            foreach (s; getUFCSSymbolsForCursor(pair.scope_, beforeTokens, pos))
                if (s.kind == CompletionKind.functionName && s.name == nameInterned)
                    symbols ~= s;
        }
        bool resolved = symbols.length > 0;
        if (resolved && !symbols.any!(s => isDeclaration(s, fileName, target)))
            continue; // another declaration with the same name
        SymbolReference r;
        r.fileName = fileName;
        r.offset = t.index;
        lines.position(t.index, r.line, r.column);
        r.lineText = lines.lineText(r.line);
        if (const(FunctionRanges.Range)* f = functions.enclosingRange(t.index)) {
            r.enclosingFunction = f.name;
            if (f.followable) {
                r.callerName = f.simpleName;
                r.callerOffset = f.nameOffset;
            }
        }
        r.isDeclaration = (t.index == target.offset && sameFile(fileName, target.fileName))
            || functions.isDeclarationName(t.index);
        r.resolved = resolved;
        res ~= r;
    }
    return res;
}

/// true if `symbol` is the declaration `target`; `fileName` is the file whose own symbols are named "stdin"
private bool isDeclaration(const(DSymbol)* symbol, string fileName, const ref ReferenceTarget target) {
    if (symbol.location != target.offset)
        return false;
    string file = symbol.symbolFile == "stdin" ? fileName : normalizedFileName(symbol.symbolFile);
    return sameFile(file, target.fileName);
}

/// `text` without a UTF-8 byte order mark at its start: DCD's offsets count from after it (libdparse's lexer and
/// DCD's module cache cut it off), and the editor doesn't show it
string withoutByteOrderMark(string text) {
    return text.length >= 3 && text[0 .. 3] == "\xEF\xBB\xBF" ? text[3 .. $] : text;
}

/// the length in bytes of the code point at `pos` of `text`; 1 for a byte that starts no valid UTF-8 sequence (Phobos'
/// replacement decoding would also take the next byte of `caf\xE9"`)
private size_t codePointLength(const(char)[] text, size_t pos) {
    import std.utf : decode, UTFException;
    size_t next = pos;
    try {
        decode(text, next);
    } catch (UTFException e) {
        // swallowed: an invalid byte counts as one code point (U+FFFD in `LineIndex.lineText`)
        return 1;
    }
    return next - pos;
}

/// line starts of a text (without a byte order mark): offsets to line and column
struct LineIndex {
    private string _text;
    private size_t[] _starts;

    this(string text) {
        _text = text;
        _starts ~= 0;
        foreach (i, char c; text)
            if (c == '\n' || (c == '\r' && (i + 1 == text.length || text[i + 1] != '\n'))) // also a single CR, as in the editor
                _starts ~= i + 1;
    }

    /// line (0-based) and column (0-based, in code points) of a byte offset; of the end of the text if it is behind it, as the end
    /// of half-typed code can be (see `parseCode`)
    void position(size_t offset, out int line, out int column) {
        auto upper = assumeSorted(_starts).upperBound(offset);
        size_t index = _starts.length - upper.length - 1;
        line = cast(int)index;
        column = 0;
        for (size_t pos = _starts[index]; pos < offset && pos < _text.length; pos += codePointLength(_text, pos))
            column++;
    }

    /// the byte offset of a line (0-based) and column (0-based, in code points, as `position` counts); a column past
    /// the line's end gives its end, a line past the text the text's end
    size_t offsetOf(int line, int column) {
        if (line < 0 || line >= _starts.length)
            return _text.length;
        size_t pos = _starts[line];
        size_t end = line + 1 < _starts.length ? _starts[line + 1] - 1 : _text.length;
        // the editor's lines have no CR (CRLF line ends)
        if (end > pos && _text[end - 1] == '\r')
            end--;
        for (int i = 0; i < column && pos < end; i++)
            pos += codePointLength(_text, pos);
        return pos < end ? pos : end;
    }

    /// the text of a line, without leading and trailing white space; tabs inside it become spaces, invalid UTF-8
    /// U+FFFD (the UI converts it to UTF-32)
    string lineText(int line) {
        import std.string : strip, replace;
        return wholeLineText(line).strip.replace("\t", " ");
    }

    /// the number of lines; the last one can be empty
    @property int lineCount() const {
        return cast(int)_starts.length;
    }

    /// the text of a line with its white space, without the line end; invalid UTF-8 is U+FFFD
    string wholeLineText(int line) {
        import std.string : chomp;
        size_t start = _starts[line];
        size_t end = line + 1 < _starts.length ? _starts[line + 1] : _text.length;
        string raw = _text[start .. end];
        string res;
        for (size_t pos = 0; pos < raw.length;) {
            size_t n = codePointLength(raw, pos);
            res ~= n == 1 && raw[pos] >= 0x80 ? "\uFFFD" : raw[pos .. pos + n];
            pos += n;
        }
        return res.chomp;
    }
}

/// the functions of a module with the token ranges of their bodies: the enclosing function of a reference
struct FunctionRanges {
    /// a function body: the function's name with its scopes, its own name and the offset of that name, and whether
    /// its callers can be searched by that name (not for constructors, destructors, unittests)
    static struct Range {
        string name;
        size_t start, end;
        string simpleName;
        size_t nameOffset = size_t.max;
        bool followable;
    }
    private Range[] _ranges;
    /// whole declarations of functions and of types, with the offset of their name (size_t.max if none)
    private static struct Declaration {
        size_t start, end, nameOffset;
        bool isFunction;
    }
    private Declaration[] _declarations;
    /// the offsets of the names of all declarations of functions and types (also without a token range: libdparse
    /// gives none to a function without a body)
    private size_t[] _names;

    /// parses the tokens (syntax errors are ignored: their functions are left out)
    static FunctionRanges collect(const(Token)[] tokens, string fileName) {
        RollbackAllocator rba;
        Module mod = parseCode(tokens, fileName, &rba);
        auto collector = new FunctionCollector;
        collector.visit(mod);
        FunctionRanges res;
        res._ranges = collector.ranges;
        res._declarations = collector.declarations;
        res._names = collector.names;
        return res;
    }

    /// true if the innermost declaration around the byte offset (leaving out the one it names) is a function (its
    /// parameters, template parameters or body): a local variable, parameter or nested declaration, visible in that
    /// function only; not the members of a type declared in a function, which other modules reach through a value
    /// the function returns
    bool isLocal(size_t offset) const {
        size_t best = size_t.max;
        bool local;
        foreach (ref d; _declarations) {
            if (offset >= d.start && offset < d.end && offset != d.nameOffset && d.end - d.start < best) {
                best = d.end - d.start;
                local = d.isFunction;
            }
        }
        return local;
    }

    /// the innermost function containing the byte offset; null if none
    string enclosing(size_t offset) const {
        const(Range)* r = enclosingRange(offset);
        return r ? r.name : null;
    }

    /// the body range of the innermost function containing the byte offset; null if none
    const(Range)* enclosingRange(size_t offset) const {
        const(Range)* res;
        size_t best = size_t.max;
        foreach (ref r; _ranges) {
            if (offset >= r.start && offset < r.end && r.end - r.start < best) {
                best = r.end - r.start;
                res = &r;
            }
        }
        return res;
    }

    /// true if the byte offset is the name of a declaration: a function (also without a body), a type, an enum
    bool isDeclarationName(size_t offset) const {
        return _names.canFind(offset);
    }

    /// the name with its scopes (`Widget.measure`) of the function whose name is at the byte offset (also without
    /// a body: libdparse gives it one, the `;`); null if none, and for constructors, destructors and unittests
    string functionNameAt(size_t nameOffset) const {
        foreach (ref r; _ranges)
            if (r.nameOffset == nameOffset && r.followable)
                return r.name;
        return null;
    }

    private static class FunctionCollector : ASTVisitor {
        alias visit = ASTVisitor.visit;
        Range[] ranges;
        Declaration[] declarations;
        size_t[] names;
        string[] scopes;

        private void declaration(const(Token)[] tokens, size_t nameOffset, bool isFunction = true) {
            if (nameOffset != size_t.max)
                names ~= nameOffset;
            if (tokens.length)
                declarations ~= Declaration(tokens[0].index, tokens[$ - 1].index + tokens[$ - 1].text.length + 1,
                        nameOffset, isFunction);
        }
        // an anonymous struct, union or enum has an empty name token
        private static size_t nameOffset(const Token name) {
            return name.text.length ? name.index : size_t.max;
        }
        private void type(T)(const T d) {
            declaration(d.tokens, nameOffset(d.name), false);
            nested(d.name.text, d);
        }

        private void add(string name, const(Token)[] bodyTokens, size_t nameOffset = size_t.max) {
            if (!bodyTokens.length)
                return;
            ranges ~= Range((scopes ~ name).join("."), bodyTokens[0].index,
                    bodyTokens[$ - 1].index + bodyTokens[$ - 1].text.length + 1,
                    // token texts belong to the lexer's string cache, freed after the search of the file
                    name.idup, nameOffset, nameOffset != size_t.max);
        }
        private void addBody(string name, const FunctionBody functionBody, size_t nameOffset = size_t.max) {
            if (functionBody)
                add(name, functionBody.tokens, nameOffset);
        }
        private void nested(T)(string name, const T node) {
            scopes ~= name;
            node.accept(this);
            scopes = scopes[0 .. $ - 1];
        }

        override void visit(const FunctionDeclaration d) {
            declaration(d.tokens, d.name.index);
            addBody(d.name.text, d.functionBody, d.name.index);
            nested(d.name.text, d);
        }
        override void visit(const Constructor d) {
            declaration(d.tokens, d.location);
            addBody("this", d.functionBody);
            nested("this", d);
        }
        override void visit(const Destructor d) {
            declaration(d.tokens, d.index);
            addBody("~this", d.functionBody);
            nested("~this", d);
        }
        override void visit(const Unittest d) {
            declaration(d.tokens, size_t.max);
            if (d.blockStatement)
                add("unittest", d.blockStatement.tokens);
            nested("unittest", d);
        }
        override void visit(const ClassDeclaration d) {
            type(d);
        }
        override void visit(const StructDeclaration d) {
            type(d);
        }
        override void visit(const InterfaceDeclaration d) {
            type(d);
        }
        override void visit(const UnionDeclaration d) {
            type(d);
        }
        override void visit(const TemplateDeclaration d) {
            type(d);
        }
        override void visit(const EnumDeclaration d) {
            declaration(d.tokens, nameOffset(d.name), false);
            d.accept(this);
        }
    }
}

unittest {
    import std.file : mkdirRecurse, rmdirRecurse, write, tempDir, exists;
    import std.path : buildPath;
    import std.conv : to;
    import std.process : thisProcessID;
    import std.string : strIndexOf = indexOf;
    import std.algorithm : startsWith;

    // the offset of `sub` in `s`, which must contain it
    static size_t indexOf(string s, string sub) {
        auto i = s.strIndexOf(sub);
        assert(i >= 0, sub);
        return cast(size_t)i;
    }

    string dir = buildPath(tempDir, "dlangide-refs-test-" ~ thisProcessID.to!string);
    mkdirRecurse(buildPath(dir, "pkg"));
    scope (exit)
        if (exists(dir))
            rmdirRecurse(dir);

    // the declarations
    string baseText = "module pkg.base;\n"
        ~ "class Base {\n"
        ~ "    void foo() {}\n"
        ~ "    void foo(int x) {}\n"
        ~ "    void bar() { foo(); }\n"
        ~ "}\n"
        ~ "int twice(int x) { return x * 2; }\n";
    // the uses: through a derived class, an overload, UFCS, another symbol named foo, an unknown object
    string useText = "module pkg.use;\n"
        ~ "import pkg.base;\n"
        ~ "class Derived : Base {}\n"
        ~ "struct Other { void foo() {} }\n"
        ~ "void run() {\n"
        ~ "\tauto d = new Derived;\n"
        ~ "\td.foo();\n"
        ~ "\td.foo(1);\n"
        ~ "\tOther o;\n"
        ~ "\to.foo();\n"
        ~ "\tunknown.foo();\n"
        ~ "\tint y = 3.twice;\n"
        ~ "}\n";
    string baseFile = normalizedFileName(buildPath(dir, "pkg", "base.d"));
    string useFile = normalizedFileName(buildPath(dir, "pkg", "use.d"));
    write(baseFile, baseText);
    write(useFile, useText);

    auto cache = ModuleCache();
    cache.addImportPaths([dir]);

    // the cursor in "d.foo()" of use.d: the declaration is in base.d
    ReferenceTarget target;
    size_t cursor = indexOf(useText, "d.foo();") + 3;
    assert(findReferenceTarget(cache, [dir], useFile, useText, cursor, target));
    assert(target.name == "foo");
    assert(sameFile(target.fileName, baseFile), target.fileName);
    assert(target.offset == indexOf(baseText, "foo() {}"));

    // no identifier at the cursor
    ReferenceTarget none;
    assert(!findReferenceTarget(cache, [dir], useFile, useText, 0, none)); // "module" is a keyword

    SymbolReference[] inBase = findReferencesInText(cache, baseFile, baseText, target);
    // both overloads count (DCD's limit, as localUse) and the call in bar
    assert(inBase.length == 3, inBase.map!(r => r.line.to!string).join(","));
    assert(inBase[0].line == 2 && inBase[0].column == 9 && inBase[0].resolved);
    assert(inBase[0].lineText == "void foo() {}" && inBase[0].enclosingFunction == "", inBase[0].enclosingFunction);
    assert(inBase[2].line == 4 && inBase[2].enclosingFunction == "Base.bar");
    // the call tree's data (#757): declaration names (the target, its overload), and the caller of a use
    assert(inBase[0].isDeclaration && inBase[1].isDeclaration && !inBase[2].isDeclaration);
    assert(inBase[0].callerOffset == size_t.max && inBase[0].callerName is null);
    assert(inBase[2].callerName == "bar" && inBase[2].callerOffset == indexOf(baseText, "bar()"));

    SymbolReference[] inUse = findReferencesInText(cache, useFile, useText, target);
    // d.foo(), d.foo(1), and unknown.foo() unresolved; Other.foo is another declaration
    assert(inUse.length == 3, inUse.map!(r => r.lineText).join("|"));
    assert(inUse[0].line == 6 && inUse[0].column == 3 && inUse[0].resolved); // a tab counts as one column
    assert(inUse[0].lineText == "d.foo();" && inUse[0].enclosingFunction == "run");
    assert(inUse[1].line == 7 && inUse[1].resolved);
    assert(inUse[2].line == 10 && !inUse[2].resolved && inUse[2].lineText == "unknown.foo();");
    assert(inUse[0].callerName == "run" && inUse[0].callerOffset == indexOf(useText, "run()"));
    assert(!inUse[0].isDeclaration && inUse[2].callerName == "run");
    {
        // the qualified name of a function by the offset of its name; constructors, destructors and unittests
        // have no callers to search
        string ctorText = "struct S {\n"
            ~ "    this(int a) { f(); }\n"
            ~ "    ~this() { f(); }\n"
            ~ "    void m() { void inner() { f(); } }\n"
            ~ "    void decl();\n"
            ~ "}\n"
            ~ "unittest { f(); }\n";
        auto stringCache = StringCache(StringCache.defaultBucketCount);
        FunctionRanges ranges = FunctionRanges.collect(lexSource(ctorText, stringCache), "s.d");
        assert(ranges.functionNameAt(indexOf(ctorText, "m()")) == "S.m");
        assert(ranges.functionNameAt(indexOf(ctorText, "inner")) == "S.m.inner");
        assert(ranges.functionNameAt(indexOf(ctorText, "S {")) is null); // a struct
        assert(ranges.functionNameAt(indexOf(ctorText, "decl")) == "S.decl"); // no body (as in an interface)
        assert(ranges.isDeclarationName(indexOf(ctorText, "decl")), "decl");
        assert(ranges.isDeclarationName(indexOf(ctorText, "m()")), "m");
        assert(!ranges.isDeclarationName(indexOf(ctorText, "f(); }\n    ~")));
        // the calls of f in the constructor, the destructor and the unittest
        foreach (call; [indexOf(ctorText, "a) { f") + 5, indexOf(ctorText, "~this() { f") + 10,
                indexOf(ctorText, "unittest { f") + 11]) {
            assert(ctorText[call] == 'f');
            const(FunctionRanges.Range)* r = ranges.enclosingRange(call);
            assert(r && !r.followable && r.nameOffset == size_t.max, r ? r.name : "none");
        }
        const(FunctionRanges.Range)* inner = ranges.enclosingRange(indexOf(ctorText, "f(); } }"));
        assert(inner.followable && inner.simpleName == "inner" && inner.nameOffset == indexOf(ctorText, "inner"));
    }

    // UFCS: 3.twice
    ReferenceTarget twice;
    assert(findReferenceTarget(cache, [dir], baseFile, baseText, indexOf(baseText, "twice"), twice));
    SymbolReference[] ufcs = findReferencesInText(cache, useFile, useText, twice);
    assert(ufcs.length == 1 && ufcs[0].line == 11 && ufcs[0].resolved);

    // a file without the name isn't parsed
    assert(!findReferencesInText(cache, useFile, "module x;\nvoid f() {}\n", twice).length);

    // a file with a byte order mark and CRLF line ends: the caret's line and column map to offsets in the file as saved
    string crlfText = "\xEF\xBB\xBFmodule pkg.crlf;\r\n"
        ~ "void g() {\r\n"
        ~ "\tint local = 1;\r\n"
        ~ "\tlocal++;\r\n"
        ~ "}\r\n"
        ~ "void h(int param) { param++; }\r\n";
    string crlfFile = normalizedFileName(buildPath(dir, "pkg", "crlf.d"));
    write(crlfFile, crlfText);
    crlfText = withoutByteOrderMark(crlfText); // as the task reads files
    assert(crlfText.startsWith("module"));
    LineIndex crlfLines = LineIndex(crlfText);
    size_t localOffset = crlfLines.offsetOf(2, 5);
    assert(localOffset == indexOf(crlfText, "local ="), localOffset.to!string);
    int line, column;
    crlfLines.position(localOffset, line, column);
    assert(line == 2 && column == 5);
    assert(crlfLines.offsetOf(0, 7) == 7);
    assert(crlfLines.offsetOf(1, 100) == indexOf(crlfText, "\r\n\tint")); // past the end: the line's end
    assert(crlfLines.offsetOf(100, 0) == crlfText.length);
    ReferenceTarget local;
    assert(findReferenceTarget(cache, [dir], crlfFile, crlfText, localOffset, local));
    assert(local.name == "local" && sameFile(local.fileName, crlfFile) && local.offset == localOffset);
    SymbolReference[] inCrlf = findReferencesInText(cache, crlfFile, crlfText, local);
    assert(inCrlf.length == 2 && inCrlf[1].line == 3 && inCrlf[1].column == 1, inCrlf.length.to!string);
    assert(inCrlf[1].lineText == "local++;" && inCrlf[1].enclosingFunction == "g");

    // a file with CR, LF and CRLF line ends: the same lines and columns as in the editor
    string crText = "module pkg.cr; // c\rvoid g() {\n\tint local = 1;\r\r\tlocal++;\r\n}\r";
    string crFile = normalizedFileName(buildPath(dir, "pkg", "cr.d"));
    write(crFile, crText);
    LineIndex crLines = LineIndex(crText);
    assert(crLines.lineCount == 7 && crLines.lineText(2) == "int local = 1;" && crLines.wholeLineText(3) == "");
    assert(crLines.offsetOf(0, 100) == indexOf(crText, "\rvoid") && crLines.offsetOf(4, 100) == indexOf(crText, "\r\n}"));
    assert(crLines.offsetOf(3, 0) == crLines.offsetOf(3, 9));
    immutable size_t crLocal = crLines.offsetOf(4, 1);
    assert(crLocal == indexOf(crText, "local++"));
    ReferenceTarget localInCr;
    assert(findReferenceTarget(cache, [dir], crFile, crText, crLocal, localInCr));
    SymbolReference[] inCr = findReferencesInText(cache, crFile, crText, localInCr);
    assert(inCr.length == 2 && inCr[0].line == 2 && inCr[1].line == 4 && inCr[1].column == 1, inCr.length.to!string);
    assert(inCr[1].lineText == "local++;" && inCr[1].enclosingFunction == "g");

    // local declarations: their own file only
    assert(isLocalDeclaration(crlfText, crlfFile, localOffset));
    assert(isLocalDeclaration(crlfText, crlfFile, indexOf(crlfText, "param)"))); // a parameter
    assert(!isLocalDeclaration(crlfText, crlfFile, indexOf(crlfText, "g()"))); // a function's name
    assert(!isLocalDeclaration(baseText, baseFile, target.offset)); // a method's name
    assert(!isLocalDeclaration(baseText, baseFile, indexOf(baseText, "Base {"))); // a class
    // a type declared in a function: its name is local, its members are not (a value of it can be returned)
    string voldemortText = "module pkg.voldemort;\n"
        ~ "auto makeRange() {\n"
        ~ "    static struct Range { int front; void popFront() { int step = 1; front += step; } }\n"
        ~ "    enum Kind { first }\n"
        ~ "    return Range();\n"
        ~ "}\n";
    string voldemortFile = normalizedFileName(buildPath(dir, "pkg", "voldemort.d"));
    assert(isLocalDeclaration(voldemortText, voldemortFile, indexOf(voldemortText, "Range {"))); // the type's name
    assert(!isLocalDeclaration(voldemortText, voldemortFile, indexOf(voldemortText, "front;"))); // a field
    assert(!isLocalDeclaration(voldemortText, voldemortFile, indexOf(voldemortText, "popFront"))); // a method
    assert(isLocalDeclaration(voldemortText, voldemortFile, indexOf(voldemortText, "step"))); // the method's local
    assert(!isLocalDeclaration(voldemortText, voldemortFile, indexOf(voldemortText, "first"))); // an enum member
    assert(fileKey(crlfFile) == fileKey(crlfFile.dup));
    // a line with invalid UTF-8 (a Latin-1 file): replacement characters, valid for the UI's conversion
    {
        import std.utf : validate;
        string latin1Text = "void f() {}\n\tf(\"caf\xE9\");\n";
        LineIndex latin1Lines = LineIndex(latin1Text);
        string latin1 = latin1Lines.lineText(1);
        validate(latin1);
        assert(latin1 == "f(\"caf\uFFFD\");", latin1);
        // the invalid byte is one column, both ways
        size_t quote = indexOf(latin1Text, "\");");
        assert(latin1Lines.offsetOf(1, 8) == quote);
        int qLine, qColumn;
        latin1Lines.position(quote, qLine, qColumn);
        assert(qLine == 1 && qColumn == 8);
    }
    version (Windows)
        assert(fileKey("C:\\A.d") == fileKey("c:\\a.d"));
}
