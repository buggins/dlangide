/// Finds derived classes and overriding methods, for the tools of an AI agent (#854). Runs in the DCD thread (`DCDInterface`)
module dlangide.tools.d.classhierarchy;

import dlangide.tools.d.dcdreferences : sameFile;
import dlangide.tools.d.outline : ImportedModule, OutlineKind;
import dlangide.tools.d.symbolindex;

/// a class or interface derived from another one, or a method that overrides another one
struct DerivedSymbol {
    IndexedSymbol symbol;
    /// the full name of the class or interface it, or for a method its class, is derived from
    string base;
    /// derived from the one that was asked for, not from another derived one
    bool direct;
    /// the name of a base class (also of one in between) wasn't found by the imports, only a type with the same name; or a method has
    /// as many parameters as the interface's, but their types are written differently
    bool uncertain;
}

/// what `ClassHierarchy.find` found
struct DerivedSymbols {
    /// why nothing could be searched; null if it could
    string error;
    /// the class, interface or method that was asked for
    IndexedSymbol base;
    /// the direct ones first, each once
    DerivedSymbol[] derived;
}

/// members of the base classes and derived classes of a member's class
struct RelatedMembers {
    /// methods with the same name: they can override it, or be overridden by it
    IndexedSymbol[] sameName;
    /// members of any kind with the other name
    IndexedSymbol[] otherName;
}

/// Add all files, then call `find` or `related`. A base class is looked up as the compiler does it: in the types around the class, in its
/// module, then in the imported modules. Declarations in functions aren't known, neither are those made by mixins
struct ClassHierarchy {
    private static struct Type {
        IndexedSymbol symbol;
        size_t file;
        string fullName() const { return symbol.container ~ "." ~ symbol.name; }
        /// also `alias Base(T) = Shape!T;`
        bool isAlias() const { return symbol.kind != OutlineKind.class_ && symbol.kind != OutlineKind.interface_; }
    }
    private static struct File {
        string name;
        string moduleName;
        const(ImportedModule)[] imports;
    }
    private static struct Edge {
        size_t derived;
        bool uncertain;
    }
    private static struct FileAndName {
        size_t file;
        string name;
    }
    private SymbolQuery _query;
    private string _file;
    private File[] _files;
    private size_t[][string] _modules;
    /// classes, interfaces and aliases
    private Type[] _types;
    private size_t[][string] _byFullName;
    /// without aliases
    private size_t[][string] _byName;
    /// functions with the name that was asked for, of all types
    private Type[] _functions;
    /// for `related`
    private string _otherName;
    private Type[] _others;

    /// `query`: a class or interface, or a method with its class: "Shape.area"; `file`: the one it is declared in, or null
    this(SymbolQuery query, string file = null) {
        _query = query;
        _file = file;
    }

    /// for `related`: `name` is a member's name
    static ClassHierarchy forRelated(string name, string otherName) {
        auto res = ClassHierarchy(SymbolQuery(name));
        res._otherName = otherName;
        return res;
    }

    void add(const IndexedFile file) {
        immutable size_t index = _files.length;
        _files ~= File(file.name, file.moduleName, file.imports);
        _modules[file.moduleName] ~= index;
        foreach (ref s; file.symbols) {
            if (_otherName.length && s.name == _otherName)
                _others ~= Type(s.copy, index);
            if (s.kind == OutlineKind.function_) {
                if (_query.hasName(s))
                    _functions ~= Type(s.copy, index);
                continue;
            }
            auto type = Type(s.copy, index);
            if (type.isAlias && !(s.refersTo.length && (s.kind == OutlineKind.alias_ || s.kind == OutlineKind.template_)))
                continue;
            _byFullName[type.fullName] ~= _types.length;
            if (!type.isAlias)
                _byName[s.name] ~= _types.length;
            _types ~= type;
        }
    }

    DerivedSymbols find() {
        import std.algorithm : canFind;
        DerivedSymbols res;
        size_t[] roots;
        foreach (i, ref t; _types)
            if (!t.isAlias && isAskedFor(t.symbol))
                roots ~= i;
        immutable bool methods = !roots.length;
        Type[] found; // what was asked for
        if (methods) {
            foreach (ref f; _functions)
                foreach (i; isAskedFor(f.symbol) ? typesOf(f) : null) {
                    found ~= f;
                    if (!roots.canFind(i))
                        roots ~= i;
                }
        } else {
            foreach (i; roots)
                found ~= _types[i];
        }
        if (!found.length) {
            res.error = "There is no class, interface or method of one with this name. Upper and lower case count; a method needs its class:"
                ~ " Shape.area. find_symbol finds similar names";
            return res;
        }
        res.error = severalError(found);
        if (res.error)
            return res;
        res.base = found[0].symbol;
        bool isInterface;
        foreach (i; roots)
            if (_types[i].symbol.kind == OutlineKind.interface_)
                isInterface = true;
        DerivedSymbol[] derived;
        size_t[] indexes = derivedFrom(roots, derived);
        if (!methods) {
            res.derived = derived;
            return res;
        }
        size_t[][size_t] functions; // by class
        foreach (i, ref f; _functions)
            foreach (t; typesOf(f))
                functions[t] ~= i;
        auto seen = new bool[_functions.length]; // those of a class that is declared again for another version belong to both
        foreach (n, i; indexes)
            if (auto list = i in functions)
                foreach (f; *list) {
                    // others are overloads; only for an interface's methods, `override` isn't needed
                    bool uncertain;
                    if (seen[f] || (!_functions[f].symbol.attributes.hasWord("override")
                            && !(isInterface && implements(f, *list, found, uncertain))))
                        continue;
                    seen[f] = true;
                    DerivedSymbol d = derived[n];
                    d.symbol = _functions[f].symbol;
                    d.uncertain |= uncertain;
                    res.derived ~= d;
                }
        return res;
    }

    /// `member`: a symbol of one of the files; nothing is found if it isn't in a class or interface
    RelatedMembers related(const IndexedSymbol member) {
        RelatedMembers res;
        size_t[] own;
        foreach (i, ref t; _types)
            if (!t.isAlias && t.fullName == member.container && sameFile(_files[t.file].name, member.fileName))
                own ~= i;
        if (!own.length)
            return res;
        Edge[][] derived = edgesByBase();
        Edge[][] bases = new Edge[][_types.length];
        foreach (base, list; derived)
            foreach (e; list)
                bases[e.derived] ~= Edge(base, e.uncertain);
        auto isRelated = new bool[_types.length];
        foreach (edges; [bases, derived]) {
            auto seen = new bool[_types.length];
            size_t[] queue = own.dup;
            foreach (i; own)
                seen[i] = true;
            for (size_t n; n < queue.length; n++)
                foreach (e; edges[queue[n]])
                    if (!seen[e.derived]) {
                        seen[e.derived] = isRelated[e.derived] = true;
                        queue ~= e.derived;
                    }
        }
        IndexedSymbol[] inRelated(const Type[] symbols) {
            import std.algorithm : any;
            IndexedSymbol[] found;
            foreach (ref s; symbols)
                if (s.symbol.protection != "private" && typesOf(s).any!(t => isRelated[t]))
                    found ~= s.symbol.copy;
            return found;
        }
        if (member.kind == OutlineKind.function_ && member.protection != "private")
            res.sameName = inRelated(_functions);
        res.otherName = inRelated(_others);
        return res;
    }

    private bool isAskedFor(const ref IndexedSymbol s) const {
        return _query.matches(s) && (!_file.length || sameFile(s.fileName, _file));
    }

    /// null if all are the same type, or methods of the same
    private string severalError(const Type[] found) const {
        import std.algorithm : canFind, map;
        import std.array : array, join;
        const(Type)[] different;
        foreach (ref f; found)
            if (!different.canFind!(d => d.file == f.file && d.fullName == f.fullName))
                different ~= f;
        if (different.length < 2)
            return null;
        enum size_t MAX_NAMES = 20;
        bool sameName;
        string[] names;
        foreach (i, ref d; different) {
            if (i < MAX_NAMES)
                names ~= d.fullName;
            foreach (ref other; different[0 .. i])
                sameName |= other.fullName == d.fullName;
        }
        if (sameName)
            foreach (i, ref name; names)
                name ~= " in " ~ _files[different[i].file].name;
        return (sameName ? "There are several with this name, use the whole one and file: " : "There are several with this name, use the whole one: ")
            ~ names.join(", ") ~ (different.length > MAX_NAMES ? "..." : "");
    }

    /// the function `f`, one of its class's `overloads`, has the parameters of a method of an interface
    private bool implements(size_t f, const size_t[] overloads, const Type[] methods, out bool uncertain) const {
        import std.algorithm : any;
        const symbol = &_functions[f].symbol;
        if (symbol.isTemplate)
            return false;
        if (methods.any!(m => m.symbol.parameterTypes == symbol.parameterTypes))
            return true;
        // types can be written in several ways; not if another overload is the right one
        uncertain = methods.any!(m => m.symbol.parameterTypes.length == symbol.parameterTypes.length
            && !overloads.any!(o => _functions[o].symbol.parameterTypes == m.symbol.parameterTypes));
        return uncertain;
    }

    /// the classes and interfaces that a function is declared in: none, or one, or more if a file declares it again for another version
    private size_t[] typesOf(const ref Type f) const {
        size_t[] res;
        if (auto list = f.symbol.container in _byFullName)
            foreach (i; *list)
                if (_types[i].file == f.file && !_types[i].isAlias)
                    res ~= i;
        return res;
    }

    /// also returns the indexes of the types
    private size_t[] derivedFrom(size_t[] roots, out DerivedSymbol[] derived) {
        Edge[][] edges = edgesByBase();
        size_t[] res;
        auto seen = new bool[_types.length];
        auto isUncertain = new bool[_types.length];
        foreach (r; roots)
            seen[r] = true;
        // first without the uncertain ones: a type that is found both ways is certain
        foreach (withUncertain; [false, true]) {
            size_t[] queue = roots ~ res;
            for (size_t n; n < queue.length; n++) {
                immutable size_t base = queue[n];
                foreach (e; edges[base]) {
                    if (seen[e.derived] || (e.uncertain && !withUncertain))
                        continue;
                    seen[e.derived] = true;
                    isUncertain[e.derived] = e.uncertain || isUncertain[base];
                    queue ~= e.derived;
                    res ~= e.derived;
                    derived ~= DerivedSymbol(_types[e.derived].symbol, _types[base].fullName, n < roots.length, isUncertain[e.derived]);
                }
            }
        }
        return res;
    }

    /// the types derived directly from each type
    private Edge[][] edgesByBase() {
        Edge[][] edges = new Edge[][_types.length];
        foreach (i, ref t; _types) {
            if (t.isAlias)
                continue;
            bool hasBaseClass, isUnknown;
            foreach (name; t.symbol.refersTo) {
                bool uncertain;
                size_t[] bases = baseTypes(i, name, uncertain);
                foreach (b; bases) {
                    edges[b] ~= Edge(i, uncertain);
                    hasBaseClass |= _types[b].symbol.kind == OutlineKind.class_;
                }
                isUnknown |= !bases.length;
            }
            // all others are derived from Object, also if the base class isn't known
            if (t.symbol.kind == OutlineKind.class_ && !hasBaseClass && !isOfOtherLanguage(t.symbol.attributes))
                foreach (b; declared("object", "Object", size_t.max, 0))
                    if (b != i)
                        edges[b] ~= Edge(i, isUnknown);
        }
        return edges;
    }

    private size_t[] baseTypes(size_t type, string name, out bool uncertain) {
        import std.algorithm : filter;
        import std.array : array;
        import std.string : lastIndexOf;
        if (!name.length)
            return null;
        const t = &_types[type];
        size_t[] res = resolve(t.file, t.symbol.container, name, 0).filter!(i => i != type).array;
        if (res.length)
            return res;
        uncertain = true; // e.g. a type declared in the base class of the type around this one
        if (auto list = name[name.lastIndexOf('.') + 1 .. $] in _byName)
            res = (*list).filter!(i => i != type).array;
        return res;
    }

    /// what a name used in `container` means
    private size_t[] resolve(size_t file, string container, string name, int depth) {
        import std.string : lastIndexOf;
        if (depth > 10) // aliases that refer to each other
            return null;
        immutable string moduleName = _files[file].moduleName;
        for (string scope_ = container; scope_.length >= moduleName.length;) {
            if (size_t[] res = declared(scope_, name, file, depth))
                return res;
            string inModule = scope_.length > moduleName.length ? scope_[moduleName.length + 1 .. $] : null;
            bool[FileAndName] seen;
            if (size_t[] res = imported(file, inModule, name, false, seen, depth))
                return res;
            immutable ptrdiff_t dot = scope_.lastIndexOf('.');
            if (dot < 0)
                break;
            scope_ = scope_[0 .. dot];
        }
        return declared("object", name, size_t.max, depth);
    }

    /// `container`: a module or type of `file`; or of any file (`size_t.max`), then without private types
    private size_t[] declared(string container, string name, size_t file, int depth, bool isImported = false) {
        auto list = container ~ "." ~ name in _byFullName;
        if (!list)
            return null;
        size_t[] res;
        foreach (i; *list) {
            const t = &_types[i];
            if (file == size_t.max ? t.symbol.protection == "private" : t.file != file || (isImported && t.symbol.protection == "private"))
                continue;
            if (t.isAlias)
                res ~= resolve(t.file, t.symbol.container, t.symbol.refersTo[0], depth + 1);
            else
                res ~= i;
        }
        return res;
    }

    /// looks in the modules imported in `container`, a type of `file`; empty for the module's own imports
    private size_t[] imported(size_t file, string container, string name, bool onlyPublic, ref bool[FileAndName] seen, int depth) {
        import std.algorithm : startsWith;
        import std.string : indexOf;
        if (FileAndName(file, name) in seen)
            return null;
        seen[FileAndName(file, name)] = true;
        size_t[] inModule(string moduleName, string name) {
            foreach (files; nearestFirst(moduleName, file)) {
                size_t[] res;
                foreach (f; files)
                    res ~= declared(moduleName, name, f, depth, true);
                foreach (f; res.length ? null : files)
                    res ~= imported(f, null, name, true, seen, depth);
                if (res.length)
                    return res;
            }
            return null;
        }
        immutable ptrdiff_t dot = name.indexOf('.');
        string first = dot < 0 ? name : name[0 .. dot], rest = dot < 0 ? null : name[dot .. $];
        // `import m : name;` comes before all names of other modules
        foreach (ref i; _files[file].imports)
            foreach (s; i.container != container || (onlyPublic && !i.isPublic) ? null : i.symbols)
                if (s.name == first)
                    if (size_t[] res = inModule(i.name, s.original ~ rest))
                        return res;
        foreach (ref i; _files[file].imports) {
            if (i.container != container || (onlyPublic && !i.isPublic))
                continue;
            size_t[] res;
            if (i.rename.length) {
                if (i.rename == first && rest.length)
                    res = inModule(i.name, rest[1 .. $]);
            } else if (!i.symbols.length) {
                // with the module's name first: also its package can have a public import
                if (name.startsWith(i.name) && name.length > i.name.length + 1 && name[i.name.length] == '.')
                    res = inModule(i.name, name[i.name.length + 1 .. $]);
                if (!res.length && !i.isStatic)
                    res = inModule(i.name, name);
            }
            if (res.length)
                return res;
        }
        return null;
    }

    /// the files with the module; if several projects have one with this name, first those in the nearest folder to `file`
    private size_t[][] nearestFirst(string moduleName, size_t file) const {
        import std.algorithm : commonPrefix, count, sort;
        auto files = moduleName in _modules;
        if (!files)
            return null;
        if (files.length == 1)
            return [(*files).dup];
        size_t[][size_t] byDepth; // the number of folders both are in
        foreach (f; *files)
            byDepth[commonPrefix(_files[f].name, _files[file].name).count!(c => c == '/' || c == '\\')] ~= f;
        size_t[][] res;
        foreach (depth; byDepth.keys.sort!"a > b")
            res ~= byDepth[depth];
        return res;
    }
}

/// `extern (C++) class`: it has no base class `Object`
private bool isOfOtherLanguage(string attributes) {
    import std.algorithm : canFind;
    return attributes.canFind("(C++") || attributes.canFind("(Objective-C");
}

private bool hasWord(string words, string word) {
    import std.algorithm : canFind, splitter;
    return words.splitter(' ').canFind(word);
}

unittest {
    import dlangide.tools.d.outline : collectFileOutline;
    import std.algorithm : canFind, map;
    import std.array : array, join;
    string[2][] files = [
        ["shapes.d", "module app.shapes;\nimport std.stdio;\ninterface Drawable { void draw(); }\n"
            ~ "class Shape : Drawable { double area() { return 0; } void draw() {} double area(int) { return 0; } }\n"
            ~ "class Circle : Shape { override double area() { return 1; } double area(string) { return 1; } }\n"
            ~ "class Outer { class Inner : Shape {} }\n"],
        ["other.d", "module other; class Shape { double area() { return 0; } } class Unrelated : Shape { override double area() { return 0; } }"],
        ["all.d", "module app; public import app.shapes; alias Base = Shape;"],
        // through a public import and an alias; `override` in a block
        ["a.d", "module a; import app; class A(T) : Base { override { double area() { return 2; } } }"],
        // both modules are imported, one with other names
        ["b.d", "module b; import other : OtherShape = Shape; import s = app.shapes; class B : s.Shape {} class B2 : OtherShape {} class B3 : A!int, s.Drawable {}"],
        ["c.d", "module c; static import app.shapes; import a; class C : a.A!(int[]) {} class C2 : app.shapes.Circle { static class Shape {} class C3 : Shape {} }"],
        // a private import isn't visible here; a base class that isn't in the files
        ["d.d", "module d; import e; class D : Shape {} class D2 : Missing {} class D3 : D {}"],
        ["e.d", "module e; import app.shapes; void f() { class Local : Shape {} } alias X = Y; alias Y = X; class E : X {} class Mine : Exception {}"],
        ["object.d", "module object; class Throwable {} class Exception : Throwable {}"]];
    string askedFile;
    DerivedSymbols find(string name) {
        auto hierarchy = ClassHierarchy(SymbolQuery(name), askedFile);
        foreach (f; files)
            hierarchy.add(indexedFile(f[0], collectFileOutline(f[0], f[1])));
        return hierarchy.find();
    }
    string found(string name) {
        DerivedSymbols res = find(name);
        assert(!res.error, res.error);
        return res.derived.map!(d => (d.direct ? "" : "-") ~ d.symbol.container ~ "." ~ d.symbol.name ~ (d.uncertain ? "?" : "")).array.join(" ");
    }
    assert(found("app.shapes.Shape") == "app.shapes.Circle app.shapes.Outer.Inner a.A b.B -c.C2 -c.C d.D? -b.B3? -d.D3?", found("app.shapes.Shape"));
    assert(found("other.Shape") == "other.Unrelated b.B2 d.D? -d.D3?", found("other.Shape"));
    assert(found("C2.Shape") == "c.C2.C3 d.D? -d.D3?", found("C2.Shape"));
    assert(find("Shape").error.canFind("app.shapes.Shape, other.Shape, c.C2.Shape"), find("Shape").error);
    assert(find("Shape.area").error.canFind("app.shapes.Shape.area, other.Shape.area"), find("Shape.area").error);
    assert(find("Nothing").error && find("f").error && find("Base").error && find("C3").derived.length == 0);
    assert(found("Drawable").canFind("app.shapes.Shape b.B3 ") && found("Throwable") == "object.Exception -e.Mine");

    DerivedSymbols area = find("shapes.Shape.area");
    assert(area.base.name == "area" && area.base.container == "app.shapes.Shape");
    assert(area.derived.length == 2 && area.derived[0].symbol.container == "app.shapes.Circle" && area.derived[0].symbol.detail == "() : double");
    assert(area.derived[1].symbol.container == "a.A" && area.derived[1].base == "app.shapes.Shape" && area.derived[1].direct);
    // an interface: also without `override`
    assert(found("Drawable.draw") == "app.shapes.Shape.draw");

    // the module's name in front of a symbol that its package only passes on
    files = [["p.d", "module app; public import app.shapes;"], ["s.d", "module app.shapes; class Shape {}"],
        ["x.d", "module x; import app; class X : app.Shape {} class X2 : app.shapes.Shape {} class X3 : Shape {}"]];
    assert(found("Shape") == "x.X x.X2 x.X3", found("Shape"));

    // a selective import comes first, a static one needs the whole name, private ones of other modules aren't seen
    files = [["a.d", "module a; class Shape {} class Base {}"], ["b.d", "module b; class Shape {} private class Base {} private alias Other = Shape;"],
        ["c.d", "module c; class Other {}"],
        ["x.d", "module x; import a; import b : Shape; class X : Shape {}"],
        ["y.d", "module y; static import a; import b; class Y : Shape {} class Y2 : a.Shape {}"],
        ["z.d", "module z; import b; import a; import c; class Z : Base {} class Z2 : Other {}"],
        ["static.d", "module st; static { import a; } class S : Base {}"]];
    assert(found("a.Shape") == "y.Y2" && found("b.Shape") == "x.X y.Y", found("a.Shape") ~ ", " ~ found("b.Shape"));
    assert(found("a.Base") == "z.Z st.S" && found("b.Base") == "" && found("c.Other") == "z.Z2", found("a.Base"));

    // two projects with the same modules
    files = [["one/app.d", "module app; class App {} class Main : App {}"], ["two/app.d", "module app; class App {} class Main2 : App {}"],
        ["one/x.d", "module x; import app; class X : App {}"], ["two/y.d", "module y; import app; class Y : app.App {}"]];
    assert(find("App").error.canFind("app.App in one/app.d, app.App in two/app.d"), find("App").error);
    askedFile = "one/app.d";
    assert(found("App") == "app.Main x.X", found("App"));
    askedFile = "two/app.d";
    assert(found("app.App") == "app.Main2 y.Y", found("app.App"));
    assert(find("X").error);
    askedFile = null;

    // the parameters of an interface's methods; they can be written differently
    files = [["i.d", "module i; interface I { void put(int a); void put(string s, int n = 1); void one(string s); }"],
        ["x.d", "module x; import i; class X : I { void put(int) {} void put(string text, int) {} void put(double d) {} void put() {} void put(T)(int a) {}"
            ~ " void one(immutable(char)[] s) {} }"],
        ["y.d", "module y; import x; class Y : X { override void put(int b) {} void put(char c) {} }"]];
    DerivedSymbol[] puts = find("I.put").derived;
    assert(puts.map!(d => d.symbol.detail).array == ["(int) : void", "(string text, int) : void", "(int b) : void"] && !puts.canFind!(d => d.uncertain));
    assert(found("I.one") == "x.X.one?");

    files = [["x.d", "module x; interface I { void put(int n); } class X : I { void put(int n = cast(int)(1)) {} }"]];
    assert(found("I.put") == "x.X.put");

    // related members: up and down, but not of a sibling, and no private ones
    files = [["a.d", "module a; class Base { void foo() {} int bar; private void own() {} private void foo(int) {} }"],
        ["b.d", "module b; import a; class Derived : Base { override void foo() {} void own() {} } class Sibling : Base { void bar2() {} }"],
        ["c.d", "module c; import b; class Last : Derived { override void foo() {} void bar2() {} } struct S { void foo() {} } void foo() {}"]];
    string related(string container, string name, string otherName) {
        auto hierarchy = ClassHierarchy.forRelated(name, otherName);
        IndexedSymbol member;
        foreach (f; files) {
            IndexedFile file = indexedFile(f[0], collectFileOutline(f[0], f[1]));
            hierarchy.add(file);
            foreach (ref s; file.symbols)
                if (s.container == container && s.name == name && !member.name)
                    member = s;
        }
        assert(member.name == name);
        RelatedMembers found = hierarchy.related(member);
        return found.sameName.map!(m => m.container).array.join(" ") ~ "; " ~ found.otherName.map!(m => m.container).array.join(" ");
    }
    assert(related("a.Base", "foo", "bar2") == "b.Derived c.Last; b.Sibling c.Last", related("a.Base", "foo", "bar2"));
    assert(related("b.Derived", "foo", "bar") == "a.Base c.Last; a.Base", related("b.Derived", "foo", "bar"));
    assert(related("b.Derived", "foo", "bar2") == "a.Base c.Last; c.Last", related("b.Derived", "foo", "bar2"));
    assert(related("a.Base", "own", "x") == "; " && related("c.S", "foo", "bar") == "; " && related("c", "foo", "bar") == "; ");

    // an import in a type is only for that one, there it comes first
    files = [["a.d", "module a; class Shape {}"], ["b.d", "module b; class Shape {}"],
        ["x.d", "module x; import a : Shape; struct S { import b; class In : Shape {} struct T { class In2 : Shape {} } } class X : Shape {}"]];
    assert(found("a.Shape") == "x.X" && found("b.Shape") == "x.S.In x.S.T.In2", found("a.Shape") ~ ", " ~ found("b.Shape"));

    // through aliases of all kinds
    files = [["a.d", "module a; class Shape {} class List(T) {} alias Shape Old; alias Of(T) = List!T; alias Of2(T) = Of!(T[]);"],
        ["x.d", "module x; import a; class X : Old {} class X2 : Of!int {} class X3 : Of2!(int) {}"]];
    assert(found("Shape") == "x.X" && found("List") == "x.X2 x.X3", found("Shape") ~ ", " ~ found("List"));

    // classes without a base class are derived from Object
    files = [["object.d", "module object; class Object { string toString() { return null; } } class Throwable {}"],
        ["x.d", "module x; interface I {} class X {} class X2 : I { override string toString() { return null; } } class X3 : X {} class M : Missing {}"
            ~ " class T : typeof(X.init) {} extern (C++) class Cpp {} class Cpp2 : Cpp {}"]];
    assert(found("Object") == "object.Throwable x.X x.X2 -x.X3 x.M? x.T?", found("Object"));
    assert(found("Object.toString") == "x.X2.toString");

    // a class declared once per version
    files = [["x.d", "module x; class Shape { void draw() {} }\nversion (Windows) { class A : Shape { override void draw() {} } }"
        ~ " else { class A : Shape { override void draw() {} } }"]];
    assert(found("Shape") == "x.A x.A" && found("Shape.draw") == "x.A.draw x.A.draw", found("Shape.draw"));
}
