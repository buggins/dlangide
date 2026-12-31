/// What can follow a piece of code at a place in a file, for the MCP tool `complete` (#807): names or signatures, with types and
/// comments. Runs in the DCD thread (`DCDInterface.completeCode`)
module dlangide.tools.d.codecompletion;

import dlangide.tools.d.dcdreferences : LineIndex, withoutByteOrderMark;
import dsymbol.modulecache : ModuleCache;

/// a name that can follow, or a signature of what is called
struct CodeCompletion {
    string name;
    /// as DCD's `CompletionKind`; char.init for signatures
    char kind;
    /// the declaration as far as DCD knows it: parameters with the result type, or type and name; the whole signature
    string detail;
    /// the first paragraph of the documentation
    string comment;
    /// where it is declared; null in the text itself, or if there is no file
    string fileName;
}

/// what `completeCode` found
struct CodeCompletions {
    /// why it wasn't possible; null if it was
    string error;
    /// the code ends in a list of arguments: `items` are the signatures of what is called
    bool signatures;
    /// sorted: first what the place itself offers, then functions that can be called like a member. Of a member's overloads
    /// DCD gives only one, but all as signatures
    CodeCompletion[] items;
    /// functions that can be called like a member and aren't in `items`: too many as long as no letter of the name is given
    size_t functionsLeftOut;
}

/// a member that every type has, or arrays: length, sizeof. DCD's kind of them is `keyword`
enum char PROPERTY_KIND = '.';

/// what can follow `code` if it is put in front of the line `line` (0-based; the number of lines: at the end) of `content`, the
/// text of `fileName`
CodeCompletions completeCode(ref ModuleCache cache, string[] importPaths, string fileName, string content, int line, string code) {
    import dcd.common.messages : AutocompleteRequest, CompletionType, RequestKind;
    import dcd.server.autocomplete : complete;
    import dlangide.tools.d.dcdinterface : cleanDocComment, isAfterDot;
    import dlangide.tools.d.overview : summaryOf;
    import dsymbol.symbol : CompletionKind;
    import dlangide.mcp.server : validText;
    import std.conv : to;
    CodeCompletions res;
    immutable string original = withoutByteOrderMark(content);
    immutable string start = nameAtEnd(code);
    immutable bool isMember = isAfterDot(code);
    bool[string] leftOut;
    /// adds what DCD finds; false if there is no such line
    bool ask(string code) {
        size_t cursor;
        string text = withCode(original, line, code, cursor);
        if (!text)
            return false;
        AutocompleteRequest request = {fileName: fileName, importPaths: importPaths, kind: RequestKind.autocomplete,
            sourceCode: cast(ubyte[])text, cursorPosition: cursor};
        auto response = complete(request, cache);
        res.signatures = response.completionType == CompletionType.calltips;
        foreach (c; response.completions) {
            string name = c.identifier == "*constructor*" ? "this" : c.identifier;
            // DCD gives all names of a module for `import std.stdio : wri`
            if (!res.signatures && !startsWithIgnoringCase(name, start))
                continue;
            if (isMember && !start.length && c.kind == CompletionKind.ufcsName) {
                leftOut[name] = true;
                continue;
            }
            CodeCompletion item = {name: name, detail: c.definition, comment: summaryOf(cleanDocComment(validText(c.documentation))),
                fileName: c.symbolFilePath == "stdin" ? null : c.symbolFilePath};
            if (!res.signatures)
                item.kind = isMember && c.kind == CompletionKind.keyword ? PROPERTY_KIND : cast(char)c.kind;
            res.items ~= item;
        }
        return true;
    }
    if (!ask(code)) {
        res.error = "The file has no line " ~ to!string(line + 1);
        return res;
    }
    // for the start of an argument, DCD finds only parameters: `scale(numb`. As a statement of its own it finds other names, too
    if (start.length && !isMember && !res.signatures && canStartExpression(code[0 .. $ - start.length], res.items.length > 0))
        ask(code[0 .. $ - start.length] ~ ";" ~ start);
    res.items = sortedOnce(res.items);
    res.functionsLeftOut = leftOut.length;
    return res;
}

/// whether a name after `code` can be the start of an expression in it: not in an import or after `@`. With `onlyArgument`: only
/// the start of an argument
private bool canStartExpression(string code, bool onlyArgument) {
    import dparse.lexer : getTokensForParser, LexerConfig, StringCache, tok;
    import std.algorithm : among;
    LexerConfig config;
    auto cache = StringCache(StringCache.defaultBucketCount);
    auto tokens = getTokensForParser(cast(ubyte[])(code ~ "\n"), config, &cache); // the lexer reads behind `q"` at the end of the text
    if (!tokens.length)
        return !onlyArgument;
    immutable last = tokens[$ - 1].type;
    if (last == tok!"@" || (onlyArgument && last != tok!"(" && last != tok!","))
        return false;
    if (last == tok!"(" && tokens.length > 1 && tokens[$ - 2].type.among(tok!"version", tok!"scope", tok!"extern", tok!"pragma", tok!"__traits"))
        return false; // only DCD's own names fit
    foreach_reverse (i, t; tokens) {
        if (t == tok!";" || t == tok!"{" || t == tok!"}")
            break;
        if (t == tok!"import" && (i + 1 == tokens.length || tokens[i + 1] != tok!"("))
            return false;
    }
    return true;
}

/// DCD's names of attributes have the `@`: `@nogc`
private bool startsWithIgnoringCase(string name, string start) {
    import dlangide.mcp.server : validText;
    import std.algorithm : startsWith;
    import std.uni : toLower;
    if (name.startsWith("@"))
        name = name[1 .. $];
    return !start.length || validText(name).toLower.startsWith(validText(start).toLower);
}

/// the letters of a name at the end of the code
private string nameAtEnd(string code) {
    import std.ascii : isAlphaNum;
    size_t start = code.length;
    while (start && (isAlphaNum(code[start - 1]) || code[start - 1] == '_' || code[start - 1] >= 0x80))
        start--;
    return code[start .. $];
}

/// `content` with `code` in front of the line; `cursor`: its end. Null if there is no such line
private string withCode(string content, int line, string code, out size_t cursor) {
    import std.algorithm : endsWith;
    LineIndex index = LineIndex(content);
    if (line < 0 || line > index.lineCount)
        return null;
    immutable size_t start = line == index.lineCount ? content.length : index.offsetOf(line, 0);
    string before = content[0 .. start];
    if (before.length && !before.endsWith("\n"))
        before ~= "\n";
    cursor = before.length + code.length;
    return before ~ code ~ "\n" ~ content[start .. $];
}

/// without keywords if there is something else, as in the editor
private CodeCompletion[] sortedOnce(CodeCompletion[] items) {
    import dsymbol.symbol : CompletionKind;
    import std.algorithm : any, sort, SwapStrategy;
    import std.typecons : tuple;
    import std.uni : icmp;
    immutable bool names = items.any!(i => i.kind != CompletionKind.keyword);
    static bool isLess(const CodeCompletion a, const CodeCompletion b) {
        immutable bool ufcsA = a.kind == CompletionKind.ufcsName, ufcsB = b.kind == CompletionKind.ufcsName;
        if (ufcsA != ufcsB)
            return ufcsB;
        immutable int order = icmp(a.name, b.name);
        return order ? order < 0 : a.name < b.name;
    }
    items.sort!(isLess, SwapStrategy.stable);
    CodeCompletion[] res;
    bool[typeof(tuple(string.init, string.init))] seen;
    foreach (i; items) {
        auto key = tuple(i.name, i.detail);
        if (key in seen || (names && i.kind == CompletionKind.keyword))
            continue;
        seen[key] = true;
        res ~= i;
    }
    return res;
}

unittest {
    import std.algorithm : canFind, map, startsWith;
    import std.array : array, join;
    size_t cursor;
    assert(withCode("a\nb", 1, "x.", cursor) == "a\nx.\nb" && cursor == 4);
    assert(withCode("a\nb", 2, "x.", cursor) == "a\nb\nx.\n" && cursor == 6 && withCode("a\n", 1, "x", cursor) == "a\nx\n");
    assert(!withCode("a\nb", 3, "x.", cursor) && withCode("a\r\nb", 1, "x", cursor) == "a\r\nx\nb");
    assert(nameAtEnd("a.bc_1") == "bc_1" && nameAtEnd("a.") == "" && nameAtEnd("ab") == "ab");

    string text = "module m;\n/// A shape.\nstruct Shape {\n    /// Scales it.\n    void scale(int factor) {}\n    void scale(double factor) {}\n    int size;\n    /// Gr\xE9y.\n    int shade;\n}\n"
        ~ "void grow(Shape s) {}\nShape make() { return Shape(); }\nvoid main() {\n    int[] numbers;\n\n}\n";
    ModuleCache cache;
    CodeCompletions complete(string code, int line = 14) {
        return completeCode(cache, null, "/m.d", text, line, code);
    }
    CodeCompletions r = complete("Shape s; s.");
    string[] names = r.items.map!(i => i.name).array;
    assert(!r.error && !r.signatures && names.canFind("size") && !names.canFind("grow") && r.functionsLeftOut == 1);
    r = complete("make().sc");
    assert(r.items.length == 1 && r.items[0].detail == "void scale(int factor)" && r.items[0].comment == "Scales it." && r.items[0].kind == 'f');
    r = complete("Shape s;\ns.gr"); // also with several lines
    assert(r.items.length == 1 && r.items[0].name == "grow" && r.items[0].kind == 'F' && !r.items[0].fileName);
    r = complete("make().scale(");
    assert(r.signatures && r.items.length == 2 && r.items[1].detail == "void scale(double factor)" && r.items[1].kind == char.init);
    r = complete("numbers.");
    assert(r.items.canFind!(i => i.name == "length" && i.kind == PROPERTY_KIND));
    assert(complete("numb").items.map!(i => i.name).array == ["numbers"] && !complete("numb", 15).error && complete("missing.").items.length == 0);
    foreach (code; ["make().scale(numb", "make().scale(1, numb", "grow(numb", "missing(numb", "int local = 1; make().scale(loc"])
        assert(complete(code).items.length == 1 && !complete(code).signatures, code);
    string[] namesFor(string code) {
        return complete(code).items.map!(i => i.name).array;
    }
    string[] both = namesFor("int faces; make().scale(fa");
    assert(both.canFind("faces") && both.canFind!(n => n.startsWith("factor")), both.join(" "));
    assert(!namesFor("import object : numb").length && !namesFor("import numb").length);
    assert(namesFor("@nog").canFind("@nogc") && !namesFor("@numb").length);
    assert(!complete("auto s = q\"").error);
    assert(namesFor("foreach (item; numbers) { make().scale(ite") == ["item"] && namesFor("make().scale(1, make().scale(numb") == ["numbers"]);
    assert(namesFor("int exits; scope(exi") == ["exit"] && namesFor("int linuxes; version(linu").canFind("linux"));
    assert(complete("Shape s; s.sha").items[0].comment == "Gr\uFFFDy.");
    assert(complete("numb", 40).error == "The file has no line 41");
}
