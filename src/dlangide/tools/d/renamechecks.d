/// What a rename can miss or break, for the tool `rename_symbol` of an AI agent (#854): found in the DCD thread (`DCDInterface`)
module dlangide.tools.d.renamechecks;

import dlangide.tools.d.classhierarchy : RelatedMembers;
import dlangide.tools.d.dcdreferences : LineIndex, lexSource, SymbolReference;
import dparse.lexer : StringCache, tok, Token;

///
struct RenameChecks {
    /// in the base classes and derived classes of the symbol's class
    RelatedMembers related;
    /// `width` in `draw(width: 3)`, if a parameter of `draw` is renamed: DCD doesn't know what it means
    SymbolReference[] namedArguments;
    /// the files to change that have the new name already
    string[] conflicts;
    /// files that couldn't be read
    string[] skipped;
}

/// the function with a parameter
struct ParameterOwner {
    /// false: the declaration isn't a parameter of a function with a name
    bool isParameter;
    /// null for a constructor
    string name;
}

/// `offset`: the name of a declaration in `text`
ParameterOwner ownerOfParameter(string text, size_t offset) {
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(text, stringCache);
    foreach (i, ref t; tokens) {
        if (t.index < offset)
            continue;
        if (t.index > offset)
            break;
        ptrdiff_t open = openingBefore(tokens, i);
        if (open < 1 || tokens[open].type != tok!"(")
            break;
        ptrdiff_t name = open - 1;
        if (tokens[name].type == tok!")") // of a template: f(T)(T x)
            name = openingBefore(tokens, name) - 1;
        if (name < 0)
            break;
        if (tokens[name].type == tok!"this")
            return ParameterOwner(true, null);
        if (tokens[name].type == tok!"identifier")
            return ParameterOwner(true, tokens[name].text.idup);
        break;
    }
    return ParameterOwner.init;
}

/// the named arguments `name` in calls of the function `owner`, in `text`, the content of `fileName`; for a constructor in all calls
SymbolReference[] findNamedArguments(string fileName, string text, string name, const ParameterOwner owner) {
    import std.algorithm : canFind;
    if (!owner.isParameter || !text.canFind(name))
        return null;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = lexSource(text, stringCache);
    SymbolReference[] res;
    LineIndex lines;
    foreach (i, ref t; tokens) {
        if (t.type != tok!"identifier" || t.text != name || i == 0 || i + 1 >= tokens.length || tokens[i + 1].type != tok!":"
                || (tokens[i - 1].type != tok!"(" && tokens[i - 1].type != tok!","))
            continue;
        immutable ptrdiff_t open = openingBefore(tokens, i);
        if (open < 1 || tokens[open].type != tok!"(" || (owner.name.length && calledName(tokens, open) != owner.name))
            continue;
        if (!res.length)
            lines = LineIndex(text);
        SymbolReference r = {fileName: fileName, offset: t.index};
        lines.position(t.index, r.line, r.column);
        r.lineText = lines.lineText(r.line);
        res ~= r;
    }
    return res;
}

/// the bracket around the token `index`; -1 if there is none
private ptrdiff_t openingBefore(const(Token)[] tokens, size_t index) {
    size_t depth;
    for (ptrdiff_t i = cast(ptrdiff_t)index - 1; i >= 0; i--) {
        immutable type = tokens[i].type;
        if (type == tok!")" || type == tok!"]" || type == tok!"}") {
            depth++;
        } else if (type == tok!"(" || type == tok!"[" || type == tok!"{") {
            if (!depth)
                return i;
            depth--;
        }
    }
    return -1;
}

/// the function in front of the bracket `open`: also f!int(1), f!(int, 2)(1); null if it isn't a name
private string calledName(const(Token)[] tokens, size_t open) {
    ptrdiff_t name = cast(ptrdiff_t)open - 1;
    if (name >= 0 && tokens[name].type == tok!")")
        name = openingBefore(tokens, name) - 2;
    else if (name >= 2 && tokens[name - 1].type == tok!"!")
        name -= 2;
    return name >= 0 && tokens[name].type == tok!"identifier" ? tokens[name].text : null;
}

unittest {
    import std.string : indexOf;
    string text = "module a;\nvoid draw(int width, int[] list = [1]) { int local; foreach (n; list) {} }\nauto make(T)(T value) { return value; }\n"
        ~ "class C { this(int size) {} }\nalias F = (int inLambda) => 1;\nint global;\n";
    ParameterOwner owner(string name) { return ownerOfParameter(text, text.indexOf(name)); }
    assert(owner("width") == ParameterOwner(true, "draw") && owner("list") == ParameterOwner(true, "draw"));
    assert(owner("value") == ParameterOwner(true, "make") && owner("size") == ParameterOwner(true, null));
    foreach (name; ["local", "n;", "inLambda", "global", "draw"])
        assert(!owner(name).isParameter, name);

    string calls = "void f() {\n    draw(width: 3);\n    x.draw!int([1, 2], width: g(1));\n    draw!(int, 2)(width: 1);\n    other(width: 1);\n"
        ~ "    draw(a ? width : 1);\n    int[int] m = [width: 1];\n    draw(width);\n    new C(width: 2);\n}\n";
    SymbolReference[] found = findNamedArguments("b.d", calls, "width", ParameterOwner(true, "draw"));
    assert(found.length == 3 && found[0].line == 1 && found[0].column == 9 && found[0].lineText == "draw(width: 3);" && !found[0].resolved);
    assert(found[1].line == 2 && found[2].line == 3);
    assert(findNamedArguments("b.d", calls, "width", ParameterOwner(true, null)).length == 5); // all calls
    assert(!findNamedArguments("b.d", calls, "width", ParameterOwner.init).length);
}
