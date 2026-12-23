/**
    The outline of a D source file (#128, #266): its declarations as a tree (types with their members), collected with
    libdparse, for the Quick Outline popup and the Outline panel, and the helpers both use (the filter, the symbol at
    a position).
*/
module dlangide.tools.d.outline;

import std.array : appender;
import std.uni : toLower;

import dparse.ast;
import dparse.lexer;
import dparse.parser : parseModule;
import dparse.rollback_allocator : RollbackAllocator;

import dlangide.tools.d.dcdreferences : LineIndex;
import dlangide.tools.d.typeindex : MatchRank, matchRank;

/// the kinds of declarations in an outline
enum OutlineKind : ubyte {
    class_,
    interface_,
    struct_,
    union_,
    enum_,
    enumMember,
    template_,
    mixinTemplate,
    function_,
    constructor,
    destructor,
    variable,
    alias_,
}

/// the icon resource of a kind (the icons of the completion popup)
string outlineIcon(OutlineKind kind) pure nothrow @safe {
    final switch (kind) {
        case OutlineKind.class_: return "symbol-class";
        case OutlineKind.interface_: return "symbol-interface";
        case OutlineKind.struct_: return "symbol-struct";
        case OutlineKind.union_: return "symbol-union";
        case OutlineKind.enum_: return "symbol-enum";
        case OutlineKind.enumMember: return "symbol-enum";
        case OutlineKind.template_: return "symbol-template";
        case OutlineKind.mixinTemplate: return "symbol-mixintemplate";
        case OutlineKind.function_: return "symbol-function";
        case OutlineKind.constructor: return "symbol-function";
        case OutlineKind.destructor: return "symbol-function";
        case OutlineKind.variable: return "symbol-membervar";
        case OutlineKind.alias_: return "symbol-alias";
    }
}

/// a declaration of a file, with the declarations inside it
struct OutlineSymbol {
    /// the name; "this", "~this", "this(this)", "static this" etc. for constructors and destructors
    string name;
    OutlineKind kind;
    /// shown after the name: the parameters of a function ("(int a, string b)"), " : " and the type of a variable or
    /// the return type of a function, the template parameters of a template; on one line
    string detail;
    /// the position of the name, 0-based; the column in code points, as the editor counts
    int line;
    int column;
    /// the last line of the declaration (its body included)
    int lastLine;
    OutlineSymbol[] children;

    /// the text shown for the symbol
    @property string label() const {
        return name ~ detail;
    }

    /// a copy without the children (strings are immutable: shared)
    @property OutlineSymbol withoutChildren() const {
        return OutlineSymbol(name, kind, detail, line, column, lastLine);
    }
}

/**
    The outline of `text` (without a byte order mark), the content of `fileName`: types, templates, functions,
    variables, aliases and enum members, in source order, members inside their types. Declarations inside functions
    and unittests are left out; both branches of `version` and `static if` are listed. Syntax errors are ignored: the
    declarations the parser recovers are listed.
*/
OutlineSymbol[] collectOutline(string fileName, string text) {
    LexerConfig config;
    config.fileName = fileName;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = getTokensForParser(cast(ubyte[])text, config, &stringCache);
    RollbackAllocator rba;
    uint errors;
    Module mod = parseModule(tokens, fileName, &rba, &ignoreParserMessage, &errors);
    auto collector = new OutlineCollector(text);
    collector.visit(mod);
    return collector.levels[0];
}

/// `collectOutline`, or no symbols if parsing throws (logged): the Outline panel parses half-typed code on the DCD
/// thread, which an exception would end, and Quick Outline in a UI handler
OutlineSymbol[] collectOutlineSafely(string fileName, string text) {
    try {
        return collectOutline(fileName, text);
    } catch (Exception e) {
        // swallowed: an empty outline for this text; the next edit parses again
        import dlangui.core.logger : Log;
        Log.w("Outline of ", fileName, " failed: ", e.msg);
        return null;
    }
}

/// the byte after a token: keywords and operators have no text, their spelling is their type's
private size_t tokenEnd(const Token t) {
    return t.index + (t.text.length ? t.text.length : str(t.type).length);
}

private void ignoreParserMessage(string fileName, size_t line, size_t column, string message, bool isError) {
}

private final class OutlineCollector : ASTVisitor {
    alias visit = ASTVisitor.visit;
    /// the symbols of the open declarations, the innermost last; `levels[0]` the file's
    OutlineSymbol[][] levels;
    private string _text;
    private LineIndex _lines;

    this(string text) {
        // here, not as the field's initializer: that array would be shared by all collectors
        levels = [null];
        _text = text;
        _lines = LineIndex(text);
    }

    /// the symbol of a declaration: the name at byte `index`, `node`'s tokens for its last line
    private OutlineSymbol symbol(string name, size_t index, OutlineKind kind, const BaseNode node, string detail) {
        OutlineSymbol s;
        // copies: the token texts belong to the string cache, freed when `collectOutline` returns
        s.name = name.idup;
        s.kind = kind;
        s.detail = detail;
        _lines.position(index, s.line, s.column);
        s.lastLine = s.line;
        if (node && node.tokens.length) {
            int column;
            _lines.position(tokenEnd(node.tokens[$ - 1]), s.lastLine, column);
        }
        return s;
    }

    private void add(OutlineSymbol s) {
        levels[$ - 1] ~= s;
    }

    /// adds a declaration with the declarations inside it
    private void withMembers(OutlineSymbol s, const BaseNode node) {
        levels ~= null;
        node.accept(this);
        s.children = levels[$ - 1];
        levels = levels[0 .. $ - 1];
        add(s);
    }

    private void aggregate(T)(const T d, OutlineKind kind, string detail = null) {
        if (d.name.text.length)
            withMembers(symbol(d.name.text, d.name.index, kind, d, detail), d);
        else
            d.accept(this); // an anonymous struct or union: its members belong to the enclosing type
    }

    /// the source text of a node's tokens on one line, or null: white space runs, line breaks and comments between
    /// them (the parser's tokens have no comments) become one space, none after "(" and "[" and before ",", ")",
    /// "]" and ";"
    private string text(const BaseNode node) {
        if (!node || !node.tokens.length)
            return null;
        auto res = appender!string;
        size_t previousEnd = node.tokens[0].index;
        foreach (ref t; node.tokens) {
            size_t end = tokenEnd(t);
            if (t.index < previousEnd || end > _text.length)
                return null;
            bool space = t.index > previousEnd;
            if (t.type == tok!"," || t.type == tok!")" || t.type == tok!"]" || t.type == tok!";"
                    || (res.data.length && (res.data[$ - 1] == '(' || res.data[$ - 1] == '[')))
                space = false;
            foreach (char c; _text[t.index .. end]) {
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                    space = true; // in a token: a string literal over several lines
                    continue;
                }
                if (space && res.data.length)
                    res ~= ' ';
                space = false;
                res ~= c;
            }
            previousEnd = end;
        }
        return res.data;
    }

    private string typeDetail(const BaseNode type) {
        string t = text(type);
        return t.length ? " : " ~ t : null;
    }

    override void visit(const ClassDeclaration d) { aggregate(d, OutlineKind.class_); }
    override void visit(const InterfaceDeclaration d) { aggregate(d, OutlineKind.interface_); }
    override void visit(const StructDeclaration d) { aggregate(d, OutlineKind.struct_); }
    override void visit(const UnionDeclaration d) { aggregate(d, OutlineKind.union_); }
    override void visit(const TemplateDeclaration d) {
        aggregate(d, OutlineKind.template_, text(d.templateParameters));
    }
    override void visit(const MixinTemplateDeclaration d) {
        // its template declaration only once, as a mixin template
        if (d.templateDeclaration)
            aggregate(d.templateDeclaration, OutlineKind.mixinTemplate, text(d.templateDeclaration.templateParameters));
    }
    /// `enum isX(T) = ...;` and `alias X(T) = ...;`
    override void visit(const EponymousTemplateDeclaration d) {
        add(symbol(d.name.text, d.name.index, OutlineKind.template_, d, text(d.templateParameters)));
    }
    override void visit(const EnumDeclaration d) { aggregate(d, OutlineKind.enum_); }
    override void visit(const EnumMember d) {
        add(symbol(d.name.text, d.name.index, OutlineKind.enumMember, d, null));
    }
    /// the members of an anonymous enum, and manifest constants (`enum x = 1;`)
    override void visit(const AnonymousEnumMember d) {
        if (d.name.text.length)
            add(symbol(d.name.text, d.name.index, OutlineKind.enumMember, d, typeDetail(d.type)));
    }

    override void visit(const FunctionDeclaration d) {
        string detail = text(d.templateParameters) ~ text(d.parameters) ~ typeDetail(d.returnType);
        add(symbol(d.name.text, d.name.index, OutlineKind.function_, d, detail));
        // not into the body: its declarations are local
    }
    override void visit(const Constructor d) {
        add(symbol("this", d.location, OutlineKind.constructor, d, text(d.templateParameters) ~ text(d.parameters)));
    }
    override void visit(const Destructor d) {
        add(symbol("~this", d.index, OutlineKind.destructor, d, null));
    }
    override void visit(const Postblit d) {
        add(symbol("this(this)", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const StaticConstructor d) {
        add(symbol("static this", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const StaticDestructor d) {
        add(symbol("static ~this", d.location, OutlineKind.destructor, d, null));
    }
    override void visit(const SharedStaticConstructor d) {
        add(symbol("shared static this", d.location, OutlineKind.constructor, d, null));
    }
    override void visit(const SharedStaticDestructor d) {
        add(symbol("shared static ~this", d.location, OutlineKind.destructor, d, null));
    }

    override void visit(const VariableDeclaration d) {
        string detail = typeDetail(d.type);
        // manifest constants (`enum int x = 1;`, `enum x = 1;`) as enum members
        OutlineKind kind = isManifest(d.storageClasses) ? OutlineKind.enumMember : OutlineKind.variable;
        foreach (decl; d.declarators)
            add(symbol(decl.name.text, decl.name.index, kind, decl, detail));
        if (d.autoDeclaration) {
            if (isManifest(d.autoDeclaration.storageClasses))
                kind = OutlineKind.enumMember;
            foreach (part; d.autoDeclaration.parts)
                add(symbol(part.identifier.text, part.identifier.index, kind, part, null));
        }
    }

    private static bool isManifest(const(StorageClass)[] storageClasses) {
        foreach (sc; storageClasses)
            if (sc.token.type == tok!"enum")
                return true;
        return false;
    }

    override void visit(const AliasDeclaration d) {
        foreach (init; d.initializers)
            add(symbol(init.name.text, init.name.index, init.templateParameters ? OutlineKind.template_
                    : OutlineKind.alias_, init, text(init.templateParameters)));
        // the old syntax: `alias int Number;`
        if (d.declaratorIdentifierList)
            foreach (name; d.declaratorIdentifierList.identifiers)
                add(symbol(name.text, name.index, OutlineKind.alias_, d, typeDetail(d.type)));
    }

    // not into function bodies, function literals, unittests and invariants: their declarations are local
    override void visit(const FunctionBody d) {}
    override void visit(const FunctionLiteralExpression d) {}
    override void visit(const Unittest d) {}
    override void visit(const Invariant d) {}
}

/**
    The path (child indices from the top level) of the innermost symbol whose declaration covers the position
    `line`, `column` (0-based, as the editor counts), or null if none does. Of several declarations on the line
    (`int a; int b;`, `enum E { a, b }`) the last one whose name starts at or before the column; with the column
    before all of their names, the first (`void f()` at `void`), except on the line of the enclosing declaration's
    name: then the enclosing one (`enum E { a, b }` at `enum`).
*/
size_t[] symbolPathAt(const(OutlineSymbol)[] symbols, int line, int column) {
    size_t[] path;
    const(OutlineSymbol)[] level = symbols;
    int parentLine = -1;
    for (;;) {
        ptrdiff_t found = -1;
        foreach (i, ref s; level) {
            if (s.line > line || line > s.lastLine)
                continue;
            bool started = s.line < line || s.column <= column;
            if (started || (found < 0 && s.line != parentLine))
                found = i;
            if (!started)
                break; // the later ones start later on the line too
        }
        if (found < 0)
            return path;
        parentLine = level[found].line;
        path ~= found;
        level = level[found].children;
    }
}

/// the symbols shown for a filter: the matching ones, with their ancestors, and the best match
struct FilteredOutline {
    OutlineSymbol[] symbols;
    /// the path of the best match in `symbols` (by rank, then the first in source order); null without matches
    size_t[] best;
    size_t matches;
}

/**
    The symbols whose names match `filter` (as Open Type's filter: whole name, start, camel case humps, part; ignoring
    case), with the symbols they are declared in; all symbols for an empty filter.
*/
FilteredOutline filterOutline(const(OutlineSymbol)[] symbols, string filter) {
    FilteredOutline res;
    string lowerFilter = filter.toLower;
    MatchRank bestRank = MatchRank.none;
    size_t[] path;
    OutlineSymbol[] filterLevel(const(OutlineSymbol)[] level) {
        OutlineSymbol[] kept;
        foreach (ref s; level) {
            path ~= kept.length;
            MatchRank rank = filter.length ? matchRank(s.name, s.name.toLower, filter, lowerFilter) : MatchRank.none;
            bool match = !filter.length || rank != MatchRank.none;
            // before its members: of equal matches, the first in source order is the best
            if (match && filter.length) {
                res.matches++;
                if (rank < bestRank) {
                    bestRank = rank;
                    res.best = path.dup;
                }
            }
            OutlineSymbol copy = s.withoutChildren;
            copy.children = filterLevel(s.children);
            if (match || copy.children.length)
                kept ~= copy;
            path = path[0 .. $ - 1];
        }
        return kept;
    }
    res.symbols = filterLevel(symbols);
    return res;
}

unittest {
    import std.array : join;
    string text = "module pkg.mod;\n" ~                                   // 0
        "import std.stdio;\n" ~                                           // 1
        "class Outer(T) : Base {\n" ~                                     // 2
        "    int count, total;\n" ~                                       // 3
        "    this(int a,\n          string b) { int local; }\n" ~         // 4, 5
        "    ~this() {}\n" ~                                              // 6
        "    string name() const { struct Local {} return null; }\n" ~    // 7
        "    struct { int anonymousMember; }\n" ~                         // 8
        "    enum Color { red, green }\n" ~                               // 9
        "}\n" ~                                                           // 10
        "enum limit = 10;\n" ~                                            // 11
        "auto value = 1;\n" ~                                             // 12
        "alias Number = int;\n" ~                                         // 13
        "T twice(T)(T x) { return x; }\n" ~                               // 14
        "version (Posix) { void posixOnly(); } else { void otherOnly(); }\n" ~ // 15
        "unittest { int testLocal; }\n" ~                                 // 16
        "static this() {}\n" ~                                            // 17
        "void broken( {\n";                                               // 18
    OutlineSymbol[] o = collectOutline("mod.d", text);
    string[] top;
    foreach (s; o)
        top ~= s.label;
    assert(top == ["Outer", "limit", "value", "Number", "twice(T)(T x) : T", "posixOnly() : void",
        "otherOnly() : void", "static this"], top.join(" | "));
    const outer = o[0];
    assert(outer.kind == OutlineKind.class_ && outer.line == 2 && outer.column == 6 && outer.lastLine == 10);
    string[] members;
    foreach (s; outer.children)
        members ~= s.label;
    assert(members == ["count : int", "total : int", "this(int a, string b)", "~this", "name() : string",
        "anonymousMember : int", "Color"], members.join(" | "));
    assert(outer.children[2].kind == OutlineKind.constructor && outer.children[2].line == 4
        && outer.children[2].lastLine == 5);
    assert(outer.children[6].children.length == 2 && outer.children[6].children[1].name == "green"
        && outer.children[6].children[1].kind == OutlineKind.enumMember);
    assert(o[1].kind == OutlineKind.enumMember && o[2].kind == OutlineKind.variable && o[3].kind == OutlineKind.alias_);

    // the symbol at a line: the innermost declaration covering it
    assert(symbolPathAt(o, 5, 0) == [0, 2]);
    // "    enum Color { red, green }": before "red" the enum, then its members
    assert(symbolPathAt(o, 9, 4) == [0, 6]);
    assert(symbolPathAt(o, 9, 18) == [0, 6, 0]);
    assert(symbolPathAt(o, 9, 26) == [0, 6, 1]);
    // "    int count, total;"
    assert(symbolPathAt(o, 3, 0) == [0, 0] && symbolPathAt(o, 3, 15) == [0, 1]);
    assert(symbolPathAt(o, 10, 0) == [0]);
    assert(symbolPathAt(o, 1, 0) is null);
    assert(symbolPathAt(o, 14, 0) == [4]);

    // the filter: matches with their ancestors, the best match by rank
    FilteredOutline f = filterOutline(o, "gre");
    assert(f.symbols.length == 1 && f.symbols[0].name == "Outer" && f.symbols[0].children.length == 1
        && f.symbols[0].children[0].name == "Color" && f.symbols[0].children[0].children.length == 1);
    assert(f.matches == 1 && f.best == [0, 0, 0]);
    f = filterOutline(o, "name");
    // "Number" doesn't match; "name" (exact) beats nothing else
    assert(f.matches == 1 && f.best == [0, 0]);
    f = filterOutline(o, "o");
    // prefix matches: Outer, otherOnly; part: Color, count, total, ... the first prefix match in source order wins
    assert(f.best == [0]);
    f = filterOutline(o, "");
    assert(f.symbols.length == o.length && f.best is null && f.matches == 0);
    assert(filterOutline(o, "zzz").symbols is null);
}

// of equal matches, a declaration comes before its members
unittest {
    OutlineSymbol[] o = collectOutline("c.d", "class Outer { void outerHelper() {} }\nvoid other() {}");
    FilteredOutline f = filterOutline(o, "out");
    import std.conv : to;
    assert(f.matches == 2 && f.best == [0], f.best.to!string);
}

// each parse starts empty: the symbols of an earlier file aren't added to the next one's
unittest {
    assert(collectOutline("a.d", "void first() {}").length == 1);
    OutlineSymbol[] second = collectOutline("b.d", "void second() {}");
    assert(second.length == 1 && second[0].name == "second");
}

// comments in a declaration are left out of its label
unittest {
    OutlineSymbol[] o = collectOutline("d.d", "int f(int a, // count\n    int b /* more */, string s = \"x  y\") { return 0; }");
    assert(o.length == 1 && o[0].label == `f(int a, int b, string s = "x y") : int`, o[0].label);
}
