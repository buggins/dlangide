/// Finds declarations by name in all files, for the tools of an AI agent (#854). Runs in the DCD thread (`DCDInterface`)
module dlangide.tools.d.symbolindex;

import dlangide.tools.d.outline;
import dlangide.tools.d.typeindex : MatchRank, matchRank;

/// a declaration of a file
struct IndexedSymbol {
    string name;
    OutlineKind kind;
    /// see OutlineSymbol
    string detail;
    /// the module and the types it is declared in: "std.stdio" or "std.stdio.File"
    string container;
    string fileName;
    /// the position of the name, 0-based
    int line;
    int column;
    /// see OutlineSymbol
    string protection;
    /// ditto
    string attributes;
    /// ditto
    const(string)[] refersTo;
    /// ditto
    const(string)[] parameterTypes;
    /// ditto
    bool isTemplate;

    /// from a const array
    IndexedSymbol copy() const {
        return IndexedSymbol(name, kind, detail, container, fileName, line, column, protection, attributes, refersTo,
            parameterTypes, isTemplate);
    }
}

/// what is kept of a file
struct IndexedFile {
    string name;
    string moduleName;
    const(ImportedModule)[] imports;
    IndexedSymbol[] symbols;
}

///
IndexedFile indexedFile(string fileName, FileOutline outline) {
    return IndexedFile(fileName, outline.moduleName, outline.imports, indexedSymbols(fileName, outline));
}

/// the declarations of a file, without unittests
IndexedSymbol[] indexedSymbols(string fileName, const FileOutline outline) {
    IndexedSymbol[] res;
    void add(const(OutlineSymbol)[] level, string container) {
        foreach (ref s; level) {
            if (s.kind == OutlineKind.unittest_)
                continue;
            res ~= IndexedSymbol(s.name, s.kind, s.detail, container, fileName, s.line, s.column, s.protection, s.attributes,
                s.refersTo, s.parameterTypes, s.isTemplate);
            if (s.children.length)
                add(s.children, container ~ "." ~ s.name);
        }
    }
    add(outline.symbols, outline.moduleName);
    return res;
}

/// the kinds of symbols to search for
enum SymbolGroup : ubyte {
    all,
    type,
    function_,
    value,
}

private bool isIn(OutlineKind kind, SymbolGroup group) {
    final switch (kind) with (OutlineKind) {
        case class_, interface_, struct_, union_, enum_, template_, mixinTemplate, alias_:
            return group == SymbolGroup.all || group == SymbolGroup.type;
        case function_, constructor, destructor:
            return group == SymbolGroup.all || group == SymbolGroup.function_;
        case variable, enumMember:
            return group == SymbolGroup.all || group == SymbolGroup.value;
        case unittest_:
            return false;
    }
}

/// a name to search for: "area", or with names of what it is declared in: "Shape.area", "app.shapes.Shape.area"
struct SymbolQuery {
    private string _owner;
    private string _name;
    private string _lowerName;
    private SymbolGroup _group;

    this(string name, SymbolGroup group = SymbolGroup.all) {
        import std.string : lastIndexOf;
        import std.uni : toLower;
        ptrdiff_t dot = name.lastIndexOf('.');
        _owner = dot > 0 ? name[0 .. dot] : null;
        _name = name[dot + 1 .. $];
        _lowerName = _name.toLower;
        _group = group;
    }

    private bool isOwner(string container) const {
        import std.algorithm : endsWith;
        return !_owner.length || container == _owner
            || (container.length > _owner.length && container.endsWith(_owner) && container[$ - _owner.length - 1] == '.');
    }

    /// the symbol has this name
    bool matches(const ref IndexedSymbol s) const {
        return s.name == _name && s.kind.isIn(_group) && isOwner(s.container);
    }

    /// its last name is that of the symbol, wherever that is declared
    bool hasName(const ref IndexedSymbol s) const {
        return s.name == _name;
    }

    /// how well the name matches, as in Open Type
    MatchRank rank(const ref IndexedSymbol s) const {
        import std.uni : toLower;
        if (!s.kind.isIn(_group) || !isOwner(s.container))
            return MatchRank.none;
        return matchRank(s.name, s.name.toLower, _name, _lowerName);
    }
}

/// the best matches of a search
struct BestSymbols {
    /// best first: by rank, then the shortest name, then as they were added
    IndexedSymbol[] symbols;
    /// all that were found
    size_t count;
    private MatchRank[] _ranks;

    void add(IndexedSymbol s, MatchRank rank, size_t limit) {
        import std.array : insertInPlace;
        if (rank == MatchRank.none)
            return;
        count++;
        size_t i = symbols.length;
        while (i > 0 && (_ranks[i - 1] > rank || (_ranks[i - 1] == rank && symbols[i - 1].name.length > s.name.length)))
            i--;
        if (i >= limit)
            return;
        symbols.insertInPlace(i, s);
        _ranks.insertInPlace(i, rank);
        if (symbols.length > limit) {
            symbols = symbols[0 .. limit];
            _ranks = _ranks[0 .. limit];
        }
    }
}

/// the source of a declaration
struct SymbolSource {
    IndexedSymbol symbol;
    /// whole lines of the file, with the comments above the declaration
    string text;
    /// the first and last line of `text`, 0-based
    int firstLine;
    /// ditto
    int lastLine;
}

/// the declarations of a file that have the name; `text` without a byte order mark
SymbolSource[] symbolSources(string fileName, string text, const SymbolQuery query) {
    import dlangide.tools.d.dcdreferences : LineIndex;
    SymbolSource[] res;
    LineIndex lines = LineIndex(text);
    void add(const(OutlineSymbol)[] level, string container) {
        foreach (ref s; level) {
            auto indexed = IndexedSymbol(s.name, s.kind, s.detail, container, fileName, s.line, s.column);
            if (query.matches(indexed)) {
                size_t begin = s.begin, end = s.end;
                // the first line with its indentation, as the others have it
                while (begin > 0 && (text[begin - 1] == ' ' || text[begin - 1] == '\t'))
                    begin--;
                if (begin > 0 && text[begin - 1] != '\n')
                    begin = s.begin;
                SymbolSource source = {symbol: indexed, text: text[begin .. end]};
                int column;
                lines.position(begin, source.firstLine, column);
                lines.position(end, source.lastLine, column);
                res ~= source;
            }
            add(s.children, container ~ "." ~ s.name);
        }
    }
    FileOutline outline = collectFileOutline(fileName, text);
    add(outline.symbols, outline.moduleName);
    return res;
}

unittest {
    string text = "module app.shapes;\n\nclass Shape {\n    /// The area\n    double area() {\n        return 0;\n    }\n"
        ~ "    double area(int n) { return n; }\n    this() {}\n}\nclass BigShape { int area; }\ndouble areaOf;\nunittest {}\n";
    IndexedSymbol[] all = indexedSymbols("shapes.d", collectFileOutline("shapes.d", text));
    assert(all.length == 7 && all[1].container == "app.shapes.Shape" && all[1].detail == "() : double" && all[1].line == 4);

    size_t count(string name, SymbolGroup group = SymbolGroup.all) {
        size_t res;
        foreach (ref s; all)
            res += SymbolQuery(name, group).matches(s);
        return res;
    }
    assert(count("area") == 3 && count("Shape.area") == 2 && count("app.shapes.Shape.area") == 2 && count("hapes.Shape.area") == 0);
    assert(count("area", SymbolGroup.value) == 1 && count("Shape", SymbolGroup.type) == 1 && count("Shape.this", SymbolGroup.function_) == 1);
    assert(count("Area") == 0 && count("") == 0 && count(".") == 0 && count(".area") == 3);

    BestSymbols best;
    foreach (ref s; all)
        best.add(s, SymbolQuery("shape").rank(s), 2);
    assert(best.count == 2 && best.symbols[0].name == "Shape" && best.symbols[1].name == "BigShape");
    best = BestSymbols.init;
    foreach (ref s; all)
        best.add(s, SymbolQuery("Area").rank(s), 3);
    assert(best.count == 4 && best.symbols.length == 3 && best.symbols[0].line == 4 && best.symbols[2].container == "app.shapes.BigShape");

    SymbolSource[] sources = symbolSources("shapes.d", text, SymbolQuery("Shape.area"));
    assert(sources.length == 2 && sources[0].text == "    /// The area\n    double area() {\n        return 0;\n    }");
    assert(sources[0].firstLine == 3 && sources[0].lastLine == 6 && sources[0].symbol.line == 4);
    sources = symbolSources("shapes.d", text, SymbolQuery("BigShape.area"));
    assert(sources.length == 1 && sources[0].text == "int area;"); // not the start of the line
}
