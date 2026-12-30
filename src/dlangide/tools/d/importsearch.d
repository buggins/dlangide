/// Finds the module to import for a name, for the tools of an AI agent (#854). Runs in the DCD thread (`DCDInterface`)
module dlangide.tools.d.importsearch;

import dlangide.tools.d.dcdreferences : sameFile;
import dlangide.tools.d.outline : ImportedModule;
import dlangide.tools.d.symbolindex : IndexedFile;

/// what `ImportSearch.find` found
struct ImportCandidates {
    /// the name is declared in the file itself, or in `object`: no import is needed
    bool isDeclared;
    /// a module that the file imports and that offers the name already; null if there is none
    string importedFrom;
    /// the modules to choose from, sorted. Only one if the file imports others of its names
    string[] modules;
    /// modules that declare the name, but only for themselves or for their package
    string[] hidden;
}

/// Add all files that can be imported, and the file itself, then call `find`
struct ImportSearch {
    private static struct Module {
        /// several if there are other versions of the library
        string[] files;
        /// it declares the name for all, or for the package of `_file`
        bool declares;
        /// it declares the name, but not for `_file`
        bool hides;
        const(ImportedModule)[] publicImports;
    }
    private string _name;
    private string _file;
    private string _fileModule;
    private const(ImportedModule)[] _fileImports;
    private bool _isDeclared;
    /// declared with `package`: the module, its name in brackets or null, and if it is a `package.d`
    private static struct ForPackage {
        string moduleName;
        string protection;
        bool isPackageFile;
    }
    private ForPackage[] _forPackages;
    private Module[string] _modules;

    /// `file`: where the name is needed
    this(string name, string file) {
        _name = name;
        _file = file;
    }

    void add(const IndexedFile file) {
        import dlangide.tools.d.renamesymbol : isIdentifierName;
        import std.algorithm : all, splitter, startsWith;
        import std.path : baseName, stripExtension;
        immutable bool isFile = sameFile(file.name, _file);
        Module m;
        m.files = [file.name];
        foreach (ref i; file.imports)
            if (!i.container.length) {
                if (isFile && !i.isConditional)
                    _fileImports ~= i;
                if (i.isPublic)
                    m.publicImports ~= i;
            }
        foreach (ref s; file.symbols) {
            if (s.name != _name || s.container != file.moduleName)
                continue;
            if (isFile)
                _isDeclared = true;
            else if (!s.protection.length || s.protection == "export")
                m.declares = true;
            else if (s.protection.startsWith("package"))
                _forPackages ~= ForPackage(file.moduleName, s.protection, file.name.baseName.stripExtension == "package");
            else
                m.hides = true;
        }
        if (isFile) {
            _fileModule = file.moduleName;
            return;
        }
        if (!file.moduleName.splitter('.').all!isIdentifierName) // the name of a file without a module declaration: my-script.d
            return;
        if (auto known = file.moduleName in _modules) { // another version of the library, or a .di file
            known.files ~= m.files;
            known.declares |= m.declares;
            known.hides |= m.hides;
            known.publicImports ~= m.publicImports;
        } else
            _modules[file.moduleName] = m;
    }

    ImportCandidates find() {
        import std.algorithm : canFind, filter, sort;
        import std.array : array;
        foreach (ref p; _forPackages) {
            Module* m = p.moduleName in _modules;
            if (isForPackageOf(p, _fileModule))
                m.declares = true;
            else
                m.hides = true;
        }
        ImportCandidates res;
        res.isDeclared = _isDeclared || offers("object");
        if (res.isDeclared)
            return res;
        foreach (ref i; _fileImports) {
            if (i.isStatic || i.rename.length)
                continue;
            if (i.symbols.length ? i.symbols.canFind!(s => s.name == _name) : offers(i.name)) {
                res.importedFrom = i.name;
                return res;
            }
        }
        // `import m : other;`: the name belongs there, too
        foreach (ref i; _fileImports)
            if (i.symbols.length && !i.isStatic && !i.rename.length && !i.isPublic && offers(i.name)) {
                res.modules = [i.name];
                return res;
            }
        foreach (name, ref m; _modules) {
            if (m.declares)
                res.modules ~= name;
            else if (m.hides)
                res.hidden ~= name;
        }
        // a library's internal modules only if nothing else has the name
        string[] others = res.modules.filter!(m => !isInternal(m) || firstName(m) == firstName(_fileModule)).array;
        if (!others.length)
            foreach (name, ref m; _modules)
                if (!m.declares && !isInternal(name) && offers(name))
                    others ~= name;
        if (others.length)
            res.modules = others;
        res.modules.sort;
        res.hidden.sort;
        return res;
    }

    /// a file with the name of this module imports it, or could
    bool offers(string moduleName) const {
        bool[string] seen;
        return offers(moduleName, seen);
    }

    /// there is a file with this module, other than the one that needs the name
    bool hasModule(string moduleName) const {
        return (moduleName in _modules) !is null;
    }

    /// the file of a module, or of one of them if there are several versions; null if there is none
    string fileOf(string moduleName) const {
        const m = moduleName in _modules;
        return m ? m.files[0] : null;
    }

    /// `file` declares the name at module level, for the file that needs it, too; false for a member of a type
    bool isDeclaredIn(string file) const {
        import std.algorithm : any;
        foreach (ref m; _modules)
            if (m.declares && m.files.any!(f => sameFile(f, file)))
                return true;
        return false;
    }

    private bool offers(string moduleName, ref bool[string] seen) const {
        import std.algorithm : canFind;
        if (moduleName in seen)
            return false;
        seen[moduleName] = true;
        const m = moduleName in _modules;
        if (!m)
            return false;
        if (m.declares)
            return true;
        foreach (ref i; m.publicImports)
            if (!i.isStatic && !i.rename.length && (i.symbols.length ? i.symbols.canFind!(s => s.name == _name) : offers(i.name, seen)))
                return true;
        return false;
    }
}

private string firstName(string moduleName) {
    import std.algorithm : findSplitBefore;
    return moduleName.findSplitBefore(".")[0];
}

private bool isInternal(string moduleName) {
    import std.algorithm : canFind, splitter;
    return moduleName.splitter('.').canFind("internal");
}

/// a declaration with `package` or `package(name)` can be used in `moduleName`
private bool isForPackageOf(const ref ImportSearch.ForPackage p, string moduleName) {
    import std.algorithm : endsWith, startsWith;
    import std.string : lastIndexOf;
    static string parent(string name) {
        ptrdiff_t dot = name.lastIndexOf('.');
        return dot < 0 ? null : name[0 .. dot];
    }
    string pkg = p.isPackageFile ? p.moduleName : parent(p.moduleName);
    enum string PREFIX = "package(";
    if (p.protection.startsWith(PREFIX) && p.protection.endsWith(")")) {
        string name = p.protection[PREFIX.length .. $ - 1];
        while (pkg.length && pkg != name && !pkg.endsWith("." ~ name))
            pkg = parent(pkg);
    }
    return pkg.length && (moduleName == pkg || moduleName.startsWith(pkg ~ "."));
}

unittest {
    import dlangide.tools.d.outline : collectFileOutline;
    import dlangide.tools.d.symbolindex : indexedFile;
    string[2][] files = [
        ["object.d", "module object; class Object {} alias string = immutable(char)[];"],
        ["std/algorithm/package.d", "module std.algorithm; public import std.algorithm.sorting;\npublic import std.algorithm.searching : find;"],
        ["std/algorithm/sorting.d", "module std.algorithm.sorting; void sort() {} private void help() {}"],
        ["std/algorithm/searching.d", "module std.algorithm.searching; void find() {} void count() {}"],
        ["std/internal/x.d", "module std.internal.x; void sort() {} void inner() {} void shown() {}"],
        ["std/shows.d", "module std.shows; public import std.internal.x : shown; struct S { int member; }"],
        ["std/file.d", "module std.file; void read() {}"],
        ["std/stdio.d", "module std.stdio; void read() {} public import std.file : again = read;"],
        ["app/a.d", "module app.a; package int near; package(app) int alsoNear; private int hidden;"],
        ["app/sub/b.d", "module app.sub.b; package int far; package(app) int wide; package(sub) int narrow;"],
        ["app/internal/io.d", "module app.internal.io; void both() {}"], ["lib/x.d", "module lib.x; void both() {}"],
        ["my-script.d", "void helper() {}"], ["package.d", "void helper() {}"]];
    ImportSearch search(string name, string source) {
        ImportSearch s = ImportSearch(name, "app/m.d");
        string[2] own = ["app/m.d", "module app.m; " ~ source];
        foreach (f; files ~ own)
            s.add(indexedFile(f[0], collectFileOutline(f[0], f[1])));
        return s;
    }
    ImportCandidates find(string name, string source = null) {
        ImportSearch s = search(name, source);
        return s.find();
    }
    // the module that declares it, not an internal one
    assert(find("sort") == ImportCandidates(false, null, ["std.algorithm.sorting"]));
    assert(find("read").modules == ["std.file", "std.stdio"] && find("again").modules == ["std.stdio"]);
    assert(find("inner").modules == ["std.internal.x"] && find("shown").modules == ["std.shows"]);
    assert(find("string").isDeclared && find("own", "int own;").isDeclared && find("missing") == ImportCandidates.init);
    assert(find("member") == ImportCandidates.init); // only at module level
    // already imported, also by a public import; not by a static, renamed or selective one, or one in a function
    assert(find("sort", "import std.algorithm;").importedFrom == "std.algorithm");
    assert(find("find", "import std.algorithm;").importedFrom == "std.algorithm" && !find("count", "import std.algorithm;").importedFrom);
    assert(find("sort", "import q : sort;").importedFrom == "q");
    foreach (source; ["static import std.file;", "import f = std.file;", "import std.file : write;", "struct S { import std.file; }", "version (unittest) import std.file;",
            "static if (x) {} else { import std.file; }"])
        assert(!find("read", source).importedFrom, source);
    // it belongs to an import that has other names of the module
    assert(find("read", "import std.file : write;").modules == ["std.file"] && find("sort", "import std.algorithm : find;").modules == ["std.algorithm"]);
    // the project's own internal modules count; files without a module declaration only if their name can be imported
    assert(find("both").modules == ["app.internal.io", "lib.x"] && find("helper") == ImportCandidates.init);
    // protection
    assert(find("hidden") == ImportCandidates(false, null, null, ["app.a"]) && find("help").hidden == ["std.algorithm.sorting"]);
    assert(find("near").modules == ["app.a"] && find("alsoNear").modules == ["app.a"] && find("wide").modules == ["app.sub.b"]);
    assert(find("far").hidden == ["app.sub.b"] && find("narrow").hidden == ["app.sub.b"]);

    ImportSearch s = search("read", null);
    assert(s.isDeclaredIn("std/file.d") && !s.isDeclaredIn("std/shows.d") && !search("member", null).isDeclaredIn("std/shows.d"));
    assert(s.offers("std.file") && !s.offers("std.shows") && s.hasModule("std.shows") && !s.hasModule("std.none"));
}
