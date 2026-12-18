/**
    Open Type (#750): the types declared in D source files (classes, interfaces, structs, unions, enums, templates,
    mixin templates, aliases), collected with libdparse in the DCD thread, and the filter of the Open Type dialog.
*/
module dlangide.tools.d.typeindex;

import std.algorithm : sort;
import std.path : baseName, stripExtension;
import std.string : join;
import std.uni : toLower;

import dparse.ast;
import dparse.lexer;
import dparse.parser : parseModule;
import dparse.rollback_allocator : RollbackAllocator;

import dlangide.tools.d.dcdreferences : LineIndex;

/// the kinds of declarations listed by Open Type
enum TypeKind : ubyte {
    class_,
    interface_,
    struct_,
    union_,
    enum_,
    template_,
    mixinTemplate,
    alias_,
}

/// the icon resource of a kind (the icons of the completion popup)
string kindIcon(TypeKind kind) pure nothrow @safe {
    final switch (kind) {
        case TypeKind.class_: return "symbol-class";
        case TypeKind.interface_: return "symbol-interface";
        case TypeKind.struct_: return "symbol-struct";
        case TypeKind.union_: return "symbol-union";
        case TypeKind.enum_: return "symbol-enum";
        case TypeKind.template_: return "symbol-template";
        case TypeKind.mixinTemplate: return "symbol-mixintemplate";
        case TypeKind.alias_: return "symbol-alias";
    }
}

/// a declaration found in a file
struct TypeDeclaration {
    string name;
    TypeKind kind;
    /// the module, then the types and templates it is declared in: "std.stdio" or "std.stdio.File"
    string qualifier;
    string fileName;
    /// the position of the name, 0-based; the column in code points, as the editor counts
    int line;
    int column;
}

/**
    The types declared in `text` (without a byte order mark), the content of `fileName`. Declarations inside functions
    and unittests are left out: no other code reaches them by name. Syntax errors are ignored: the declarations the
    parser recovers are listed.
*/
TypeDeclaration[] collectTypes(string fileName, string text) {
    LexerConfig config;
    config.fileName = fileName;
    auto stringCache = StringCache(StringCache.defaultBucketCount);
    const(Token)[] tokens = getTokensForParser(cast(ubyte[])text, config, &stringCache);
    RollbackAllocator rba;
    uint errors;
    Module mod = parseModule(tokens, fileName, &rba, &ignoreParserMessage, &errors);
    auto collector = new TypeCollector(fileName, text);
    if (mod.moduleDeclaration && mod.moduleDeclaration.moduleName) {
        string[] parts;
        foreach (t; mod.moduleDeclaration.moduleName.identifiers)
            parts ~= t.text;
        collector.scopes = [parts.join(".").idup];
    } else {
        collector.scopes = [fileName.baseName.stripExtension];
    }
    collector.visit(mod);
    return collector.types;
}

private void ignoreParserMessage(string fileName, size_t line, size_t column, string message, bool isError) {
}

private final class TypeCollector : ASTVisitor {
    alias visit = ASTVisitor.visit;
    TypeDeclaration[] types;
    string[] scopes;
    private string _fileName;
    private LineIndex _lines;

    this(string fileName, string text) {
        _fileName = fileName;
        _lines = LineIndex(text);
    }

    private void add(const Token name, TypeKind kind) {
        if (!name.text.length)
            return;
        int line, column;
        _lines.position(name.index, line, column);
        // copies: the token texts belong to the string cache, freed when `collectTypes` returns
        types ~= TypeDeclaration(name.text.idup, kind, scopes.join(".").idup, _fileName, line, column);
    }
    /// adds a type and the types declared in it
    private void type(T)(const T d, TypeKind kind) {
        add(d.name, kind);
        scopes ~= d.name.text;
        d.accept(this);
        scopes = scopes[0 .. $ - 1];
    }

    override void visit(const ClassDeclaration d) { type(d, TypeKind.class_); }
    override void visit(const InterfaceDeclaration d) { type(d, TypeKind.interface_); }
    override void visit(const StructDeclaration d) { type(d, TypeKind.struct_); }
    override void visit(const UnionDeclaration d) { type(d, TypeKind.union_); }
    override void visit(const TemplateDeclaration d) { type(d, TypeKind.template_); }
    override void visit(const MixinTemplateDeclaration d) {
        // its template declaration only once, as a mixin template
        if (d.templateDeclaration)
            type(d.templateDeclaration, TypeKind.mixinTemplate);
    }
    /// `enum isX(T) = ...;` and `alias X(T) = ...;` are templates
    override void visit(const EponymousTemplateDeclaration d) {
        add(d.name, TypeKind.template_);
    }
    /// named enums only (members are values, not types); anonymous enums are another node
    override void visit(const EnumDeclaration d) {
        add(d.name, TypeKind.enum_);
    }
    override void visit(const AliasDeclaration d) {
        foreach (init; d.initializers)
            add(init.name, init.templateParameters ? TypeKind.template_ : TypeKind.alias_);
        // the old syntax: `alias int Number;`
        if (d.declaratorIdentifierList)
            foreach (name; d.declaratorIdentifierList.identifiers)
                add(name, TypeKind.alias_);
    }
    // not into function bodies, function literals, unittests and invariants: their declarations are local
    override void visit(const FunctionBody d) {}
    override void visit(const FunctionLiteralExpression d) {}
    override void visit(const Unittest d) {}
    override void visit(const Invariant d) {}
}

/// how well a name matches the filter of Open Type: lower is better
enum MatchRank : ubyte {
    exact,      /// the whole name, ignoring case
    prefix,     /// the start of the name, ignoring case
    camelCase,  /// the capitals: "STW" or "SoTaW" for "SourceTabWidget", "iIR" for "isInputRange"
    substring,  /// a part of the name, ignoring case
    none,
}

/**
    The rank of `name` for `filter`; `MatchRank.none` if it doesn't match or the filter is empty. `lowerName` and
    `lowerFilter` are the two in lower case (computed once per list and per filter by the caller).
*/
MatchRank matchRank(string name, string lowerName, string filter, string lowerFilter) pure @safe {
    import std.algorithm : startsWith, canFind;
    if (!filter.length)
        return MatchRank.none;
    if (lowerName == lowerFilter)
        return MatchRank.exact;
    if (lowerName.startsWith(lowerFilter))
        return MatchRank.prefix;
    if (camelCaseMatch(name, filter))
        return MatchRank.camelCase;
    if (lowerName.canFind(lowerFilter))
        return MatchRank.substring;
    return MatchRank.none;
}

private bool isUpperAscii(char c) pure nothrow @safe @nogc { return c >= 'A' && c <= 'Z'; }

/**
    true if the filter, split before its capitals ("SoTW": "So", "T", "W"), matches the humps of the name in order,
    each part the start of a hump (case-sensitive), starting at the first hump; humps start at a capital and after an
    underscore ("SourceTabWidget": "Source", "Tab", "Widget"; "isInputRange": "is", "Input", "Range"). Humps may be
    left out at the end only: "ST" matches "SourceTabWidget", "SW" doesn't. Needs a capital in the filter after its
    first character, or an all-capital filter of 2 or more.
*/
bool camelCaseMatch(string name, string filter) pure @safe {
    // the parts of the filter
    string[] parts;
    size_t start = 0;
    foreach (i; 1 .. filter.length + 1) {
        if (i == filter.length || isUpperAscii(filter[i])) {
            parts ~= filter[start .. i];
            start = i;
        }
    }
    if (parts.length < 2)
        return false;
    // the humps of the name
    string[] humps;
    size_t h = 0;
    while (h < name.length && name[h] == '_')
        h++;
    foreach (i; h + 1 .. name.length + 1) {
        if (i == name.length || isUpperAscii(name[i]) || name[i] == '_') {
            if (i > h)
                humps ~= name[h .. i];
            h = i;
            while (h < name.length && name[h] == '_')
                h++;
        }
    }
    if (parts.length > humps.length)
        return false;
    foreach (i, part; parts) {
        string hump = humps[i];
        if (part.length > hump.length || hump[0 .. part.length] != part)
            return false;
    }
    return true;
}

/// an Open Type list entry with its name in lower case, for filtering as the user types
struct IndexedType {
    TypeDeclaration type;
    string lowerName;
}

IndexedType indexed(TypeDeclaration t) {
    return IndexedType(t, t.name.toLower);
}

/**
    The indices in `types` of the entries matching `filter`, best first: by rank, then by name ignoring case, then by
    qualifier and file; at most `limit`. `total` is set to the number of matching entries.
*/
size_t[] filterTypes(const(IndexedType)[] types, string filter, size_t limit, out size_t total) {
    static struct Match {
        MatchRank rank;
        size_t index;
    }
    string lowerFilter = filter.toLower;
    Match[] matches;
    foreach (i, ref t; types) {
        MatchRank rank = matchRank(t.type.name, t.lowerName, filter, lowerFilter);
        if (rank != MatchRank.none)
            matches ~= Match(rank, i);
    }
    total = matches.length;
    bool less(const Match a, const Match b) {
        if (a.rank != b.rank)
            return a.rank < b.rank;
        const(IndexedType)* x = &types[a.index];
        const(IndexedType)* y = &types[b.index];
        if (x.lowerName != y.lowerName)
            return x.lowerName < y.lowerName;
        if (x.type.name != y.type.name)
            return x.type.name < y.type.name;
        if (x.type.qualifier != y.type.qualifier)
            return x.type.qualifier < y.type.qualifier;
        if (x.type.fileName != y.type.fileName)
            return x.type.fileName < y.type.fileName;
        return x.type.line < y.type.line;
    }
    matches.sort!less;
    size_t[] res;
    foreach (m; matches[0 .. limit < matches.length ? limit : matches.length])
        res ~= m.index;
    return res;
}

/// the same declaration of the same list: also the line (overloads and `version` branches share everything else)
bool sameDeclaration(const ref TypeDeclaration a, const ref TypeDeclaration b) {
    return sameTypeName(a, b) && a.line == b.line;
}

/// the same name, kind, qualifier and file: maybe the same declaration in a list collected later (its line may have
/// moved), maybe an overload of it
bool sameTypeName(const ref TypeDeclaration a, const ref TypeDeclaration b) {
    return a.name == b.name && a.kind == b.kind && a.qualifier == b.qualifier && a.fileName == b.fileName;
}

/**
    The declaration of `types` that `t`, from an earlier list, is now: the same one if it is there, else the one with
    the same name, kind, qualifier and file nearest to its line (lines moved by an edit); null if there is none.
*/
const(TypeDeclaration)* findCurrent(const ref TypeDeclaration t, const(IndexedType)[] types) {
    const(TypeDeclaration)* best;
    size_t bestDistance = size_t.max;
    foreach (ref c; types) {
        if (!sameTypeName(c.type, t))
            continue;
        size_t distance = c.type.line > t.line ? c.type.line - t.line : t.line - c.type.line;
        if (distance < bestDistance) {
            best = &c.type;
            bestDistance = distance;
        }
    }
    return best;
}

/**
    The recently opened types, most recent first, at most `max`: `opened` moved to the front.
*/
TypeDeclaration[] withRecent(TypeDeclaration[] recent, TypeDeclaration opened, size_t max) {
    TypeDeclaration[] res = [opened];
    foreach (ref t; recent)
        if (!sameDeclaration(t, opened) && res.length < max)
            res ~= t;
    return res;
}

unittest {
    string text = "module pkg.mod;\n" ~
        "class Outer {\n" ~
        "    struct Inner { int x; }\n" ~
        "    alias Number = int, Text = string;\n" ~
        "    alias int OldStyle;\n" ~
        "    void f() { struct Local {} class LocalClass {} }\n" ~
        "    enum Color { red, green }\n" ~
        "    enum { anonymous }\n" ~
        "}\n" ~
        "interface Shape {}\n" ~
        "union U { int a; float b; }\n" ~
        "template Tpl(T) { struct InTpl {} }\n" ~
        "mixin template Mixed() { int m; }\n" ~
        "enum isThing(T) = true;\n" ~
        "alias Pair(T) = T[2];\n" ~
        "unittest { struct InTest {} }\n" ~
        "auto g = () { struct InLambda {} return 1; };\n" ~
        "\tstruct Tabbed {}\n" ~
        "/* é */ struct AfterE {}\n";
    TypeDeclaration[] types = collectTypes("mod.d", text);
    string[] got;
    foreach (t; types)
        got ~= t.qualifier ~ "." ~ t.name;
    assert(got == ["pkg.mod.Outer", "pkg.mod.Outer.Inner", "pkg.mod.Outer.Number", "pkg.mod.Outer.Text",
            "pkg.mod.Outer.OldStyle", "pkg.mod.Outer.Color", "pkg.mod.Shape", "pkg.mod.U", "pkg.mod.Tpl",
            "pkg.mod.Tpl.InTpl", "pkg.mod.Mixed", "pkg.mod.isThing", "pkg.mod.Pair", "pkg.mod.Tabbed",
            "pkg.mod.AfterE"], got.join(", "));
    with (TypeKind)
        assert(types[0].kind == class_ && types[1].kind == struct_ && types[2].kind == alias_
            && types[4].kind == alias_ && types[5].kind == enum_ && types[6].kind == interface_
            && types[7].kind == union_ && types[8].kind == template_ && types[10].kind == mixinTemplate
            && types[11].kind == template_ && types[12].kind == template_);
    // positions: 0-based, the column in code points (a tab counts as one, as in the editor)
    assert(types[0].line == 1 && types[0].column == 6);
    assert(types[1].line == 2 && types[1].column == 11);
    assert(types[13].line == 17 && types[13].column == 8);
    assert(types[14].line == 18 && types[14].column == 15);
    assert(types[0].fileName == "mod.d");

    // no module declaration: the file's name; a syntax error: what the parser recovers
    types = collectTypes("dir/script.d", "struct S {}\nvoid broken( {\nclass C {}\n");
    assert(types.length >= 1 && types[0].qualifier == "script" && types[0].name == "S");
}

unittest {
    assert(camelCaseMatch("SourceTabWidget", "STW"));
    assert(camelCaseMatch("SourceTabWidget", "SoTaW"));
    assert(camelCaseMatch("SourceTabWidget", "ST"));
    assert(!camelCaseMatch("SourceTabWidget", "SW"));
    assert(!camelCaseMatch("SourceTabWidget", "STWX"));
    assert(!camelCaseMatch("SourceTabWidget", "stw"));
    assert(!camelCaseMatch("SourceTabWidget", "S"));
    assert(camelCaseMatch("isInputRange", "iIR"));
    assert(camelCaseMatch("isInputRange", "isIn"));
    assert(camelCaseMatch("my_type_Name", "mtN") == false); // "t" is no capital: parts "mt", "N"
    assert(camelCaseMatch("my_Type_Name", "mTN"));
    assert(camelCaseMatch("_PrivateThing", "PT"));
    assert(camelCaseMatch("HTTPServer", "HTTPS")); // each capital starts a hump: H, T, T, P, Server

    with (MatchRank) {
        assert(matchRank("Widget", "widget", "widget", "widget") == exact);
        assert(matchRank("Widget", "widget", "Wid", "wid") == prefix);
        assert(matchRank("SourceTabWidget", "sourcetabwidget", "STW", "stw") == camelCase);
        assert(matchRank("SourceTabWidget", "sourcetabwidget", "tab", "tab") == substring);
        assert(matchRank("SourceTabWidget", "sourcetabwidget", "xyz", "xyz") == none);
        assert(matchRank("SourceTabWidget", "sourcetabwidget", "", "") == none);
    }

    IndexedType[] list;
    foreach (n; ["TabWidget", "SourceTabWidget", "tabs", "Tab", "StringTable", "Tab"])
        list ~= indexed(TypeDeclaration(n, TypeKind.class_, "m" ~ n, "f.d"));
    list[5].type.qualifier = "a.first"; // two Tab: by qualifier
    size_t total;
    size_t[] res = filterTypes(list, "tab", 10, total);
    string[] names;
    foreach (i; res)
        names ~= list[i].type.qualifier ~ "." ~ list[i].type.name;
    // exact (two, by qualifier), prefix (by name ignoring case), substring
    assert(names == ["a.first.Tab", "mTab.Tab", "mtabs.tabs", "mTabWidget.TabWidget", "mSourceTabWidget.SourceTabWidget",
            "mStringTable.StringTable"], names.join(", "));
    assert(total == 6);
    res = filterTypes(list, "tab", 2, total);
    assert(res.length == 2 && total == 6);
    res = filterTypes(list, "STW", 10, total);
    assert(res.length == 1 && list[res[0]].type.name == "SourceTabWidget");
    res = filterTypes(list, "", 10, total);
    assert(res.length == 0 && total == 0);

    TypeDeclaration a = TypeDeclaration("A", TypeKind.class_, "m", "a.d", 1);
    TypeDeclaration b = TypeDeclaration("B", TypeKind.struct_, "m", "b.d", 2);
    TypeDeclaration c = TypeDeclaration("C", TypeKind.struct_, "m", "c.d", 3);
    TypeDeclaration[] recent = withRecent(null, a, 2);
    recent = withRecent(recent, b, 2);
    assert(recent.length == 2 && recent[0].name == "B" && recent[1].name == "A");
    TypeDeclaration movedA = a;
    movedA.line = 10; // the same type, its line moved
    recent = withRecent(recent, movedA, 2);
    assert(recent.length == 2 && recent[0].name == "A" && recent[0].line == 10 && recent[1].name == "B");
    recent = withRecent(recent, c, 2);
    assert(recent.length == 2 && recent[0].name == "C" && recent[1].name == "A");

    // overloads (same name, kind, qualifier and file): separate entries, each found again at its own moved line
    TypeDeclaration t1 = TypeDeclaration("Foo", TypeKind.template_, "m", "f.d", 10);
    TypeDeclaration t2 = TypeDeclaration("Foo", TypeKind.template_, "m", "f.d", 40);
    recent = withRecent(withRecent(null, t1, 5), t2, 5);
    assert(recent.length == 2 && recent[0].line == 40 && recent[1].line == 10);
    TypeDeclaration t1now = t1, t2now = t2;
    t1now.line = 12;
    t2now.line = 43;
    IndexedType[] now = [indexed(t1now), indexed(t2now), indexed(a)];
    assert(findCurrent(t2, now).line == 43);
    assert(findCurrent(t1, now).line == 12);
    assert(findCurrent(t2now, now).line == 43); // the same declaration
    assert(findCurrent(b, now) is null);
}
