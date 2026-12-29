/// The dependencies of a project with their entries in `dub.selections.json`, and changes of them (#844)
module dlangide.workspace.dependencylist;

import dlangide.workspace.project;
import dlangide.workspace.selections;

/// what became of a change of the dependencies
struct DependenciesChange {
    enum State {
        done,
        /// a build or another task runs
        busy,
        notWritten,
        /// something failed, and the old file couldn't be put back
        undoFailed,
        /// DUB didn't take the change of the packages in `refused`
        refused,
        /// DUB failed, or couldn't be started
        failed,
        cancelled,
        /// another workspace was opened meanwhile
        otherWorkspace,
    }
    State state;
    /// the project's `dub.selections.json`
    string filename;
    const(string)[] refused;
    /// if it is `done`: other packages with another version
    const(string)[] alsoChanged;
    /// ditto: packages without a version now
    const(string)[] removed;
    /// ditto: packages whose version doesn't fit the requirements since the change
    const(string)[] unmet;
}

/// true if git has the file of the folder in its index; false without git
bool isTrackedByGit(string dir, string file) {
    import std.process : Config, execute;
    try {
        return execute(["git", "ls-files", "--error-unmatch", "--", file], null, Config.suppressConsole, size_t.max, dir).status == 0;
    } catch (Exception e) { // git isn't installed: only a hint is missing
        return false;
    }
}

/// a DUB package that a project uses
struct Dependency {
    string name;
    /// named in the project file, not only in that of another dependency
    bool direct;
    /// what `dub.selections.json` says; without a name if it has no entry
    DependencySelection saved;
    /// the same with the change that isn't saved yet
    DependencySelection current;
    /// DUB is to select a version
    bool reset;
    /// the versions that the packages ask for
    VersionRequirement[] requirements;

    @property bool changed() const {
        return reset || current != saved;
    }

    /// those of the requirements that a version doesn't fit
    const(VersionRequirement)[] unmet(string ver) const {
        const(VersionRequirement)[] res;
        foreach (ref r; requirements)
            if (!isInVersionRange(ver, r.range))
                res ~= r;
        return res;
    }

    /// ditto, for the version that is selected; a local folder or a repository can have any version
    const(VersionRequirement)[] unmet() const {
        return !reset && current.kind == DependencySelection.Kind.release && current.name ? unmet(current.value) : null;
    }
}

/// all dependencies of a project, the direct ones first
class DependencyList {
    private Dependency[] _items;

    /// `direct`: the names of the direct ones
    this(const(DependencySelection)[] selections, VersionRequirement[][string] requirements, const(string)[] direct) {
        import std.algorithm : canFind, sort;
        bool[string] names;
        foreach (ref s; selections)
            names[s.name] = true;
        foreach (name, r; requirements)
            names[name] = true;
        foreach (name; direct)
            if (name.length)
                names[name] = true;
        foreach (name, _; names) {
            Dependency d;
            d.name = name;
            d.direct = direct.canFind(name);
            foreach (ref s; selections)
                if (s.name == name)
                    d.saved = s;
            d.current = d.saved;
            d.requirements = requirements.get(name, null);
            _items ~= d;
        }
        sort!((a, b) => a.direct != b.direct ? a.direct : a.name < b.name)(_items);
    }

    /// throws an exception if the project's `dub.selections.json` can't be read or isn't complete
    static void check(Project project) {
        savedSelections(project);
    }

    private static const(DependencySelection)[] savedSelections(Project project) {
        import std.file : exists, readText;
        string filename = new SelectionsUpdate(project.dir).filename;
        return SelectionsText(filename.exists ? readText(filename) : null).entries;
    }

    /// of a loaded project. Throws an exception if its `dub.selections.json` can't be read
    static DependencyList of(Project project) {
        import std.algorithm : filter, findSplitBefore;
        import std.array : array;
        import std.utf : toUTF8;
        // `base` for the subpackage `base:sub`: it and its other subpackages can be named with it
        string own = project.packageName.toUTF8.findSplitBefore(":")[0];
        string[] direct = project.currentDependencyNames.filter!(name => name != own && name.length && name[0] != ':').array;
        return new DependencyList(savedSelections(project), versionRequirements(project), direct);
    }

    @property const(Dependency)[] items() const {
        return _items;
    }

    /// selects a version or a folder
    void set(size_t index, DependencySelection selection)
    in { assert(selection.name == _items[index].name); }
    do {
        _items[index].current = selection;
        _items[index].reset = false;
    }

    /// lets DUB select a version
    void reset(size_t index) {
        Dependency* d = &_items[index];
        d.reset = d.saved.name !is null; // else DUB does it anyway
        d.current = DependencySelection.init;
    }

    /// for an upgrade: lets DUB select all versions again. Local folders and repository commits stay: their names are the result
    string[] resetVersions() {
        string[] kept;
        foreach (i, ref d; _items) {
            if (!d.saved.name)
                continue;
            if (d.saved.kind == DependencySelection.Kind.release)
                reset(i);
            else
                kept ~= d.name;
        }
        return kept;
    }

    /// how many requirements aren't met
    size_t unmetCount() const {
        size_t res;
        foreach (ref d; _items)
            res += d.unmet.length;
        return res;
    }

    /// for `SelectionsUpdate.write()`
    SelectionChange[] changes() const {
        SelectionChange[] res;
        foreach (ref d; _items)
            if (d.changed)
                res ~= d.reset ? SelectionChange(DependencySelection(d.name), true) : SelectionChange(d.current);
        return res;
    }

    /// the packages with a version that doesn't fit the requirements
    string[] unmetNames() const {
        string[] res;
        foreach (ref d; _items)
            if (d.unmet.length)
                res ~= d.name;
        return res;
    }
}

/// Whether the packages of a project's `dub.selections.json` are still used. In doubt they are
struct PackageUse {
    private bool[string] _used;
    private bool _unknown;

    /// by the project, its subpackages, or a package they use; as the project files are now
    this(Project project) {
        // of an embedded subpackage, the main package isn't known here; a package that isn't downloaded could use any
        _unknown = project.embeddedSubpackageName || project.dependencies.length != DependencyList.savedSelections(project).length;
        if (!_unknown)
            visit(project, project);
    }

    private void visit(Project p, Project project) {
        import std.algorithm : findSplitBefore;
        import std.utf : toUTF8;
        void add(const(string)[] names) {
            foreach (name; names) {
                if (!name.length || name in _used)
                    continue;
                _used[name] = true;
                foreach (dependency; project.dependencies)
                    if (dependency.packageName.toUTF8.findSplitBefore(":")[0] == name)
                        visit(dependency, project);
            }
        }
        add(p.currentDependencyNames);
        // also subpackages that aren't used: DUB can have selected versions for them
        size_t inFolders;
        add(p.currentSubpackageDependencyNames(inFolders));
        foreach (sub; p.subPackages) {
            if (!sub.embeddedSubpackageName) {
                visit(sub, project);
                inFolders -= inFolders ? 1 : 0;
            }
        }
        if (inFolders) // one wasn't loaded, or is new
            _unknown = true;
    }

    bool opCall(string name) const {
        return _unknown || name in _used;
    }
}

/// the packages with a version in `dub.selections.json` that nothing uses any more
string[] unusedSelections(Project project) {
    auto isUsed = PackageUse(project);
    string[] res;
    foreach (ref s; DependencyList.savedSelections(project))
        if (s.kind == DependencySelection.Kind.release && !isUsed(s.name))
            res ~= s.name;
    return res;
}

unittest {
    import dlangide.workspace.workspace : Workspace, WORKSPACE_EXTENSION;
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-unused-test-" ~ to!string(thisProcessID));
    scope(exit) rmdirRecurse(dir);
    void project(string name, string text) {
        mkdirRecurse(buildPath(dir, name, "source"));
        write(buildPath(dir, name, "dub.json"), text);
    }
    // the packages as DUB stores them for the project (`DubPackageFinder`)
    void dependency(string name, string text) {
        project(buildPath("app", ".dub", "packages", name, "1.0.0", name), text);
    }
    project("app", `{"name": "app", "dependencies": {"used": "*"}, "subPackages": [{"name": "own", "dependencies": {"insub": "*"}}]}`);
    dependency("used", `{"name": "used", "configurations": [{"name": "c", "dependencies": {"inconfig": "*"}}]}`);
    foreach (name; ["insub", "inconfig", "low"])
        dependency(name, `{"name": "` ~ name ~ `"}`);
    dependency("stale", `{"name": "stale", "dependencies": {"low": "*"}}`);
    void select(string more) {
        write(buildPath(dir, "app", "dub.selections.json"), `{"fileVersion": 1, "versions": {"used": "1.0.0", "insub": "1.0.0",
            "inconfig": "1.0.0", "stale": "1.0.0", "low": "1.0.0"` ~ more ~ `}}`);
    }
    select(null);
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto p = new Project(ws, buildPath(dir, "app", "dub.json"));
    assert(p.load() && p.dependencies.length == 5);
    assert(unusedSelections(p) == ["stale", "low"]);
    // a subpackage that was added after the project was loaded: in the project file, and in a folder
    immutable string subs = `{"name": "app", "dependencies": {"used": "*"}, "subPackages": [{"name": "own", "dependencies": {"insub": "*"}}, `;
    project("app", subs ~ `{"name": "new", "dependencies": {"stale": "*"}}]}`);
    assert(!unusedSelections(p).length);
    project("app", subs ~ `"./folder"]}`);
    assert(!unusedSelections(p).length);
    project("app", subs[0 .. $ - 2] ~ "]}");
    assert(unusedSelections(p) == ["stale", "low"]);
    // not downloaded: it could use the others
    select(`, "dlangide-not-downloaded": "1.0.0"`);
    assert(p.loadSelections() && !unusedSelections(p).length);
}

unittest {
    alias S = DependencySelection;
    alias R = VersionRequirement;
    auto list = new DependencyList([S.ofVersion("low", "2.0.0"), S.ofVersion("lib", "1.0.0"), S.ofPath("local", "../local")],
        ["lib": [R("app", "~>1.0.0"), R("local", "*")], "low": [R("lib", "~>1.0.0")], "absent": [R("app", "*")]],
        ["lib", "local", "absent", ""]);
    string[] names;
    foreach (ref d; list.items)
        names ~= d.name;
    assert(names == ["absent", "lib", "local", "low"] && list.items[1].direct && !list.items[3].direct);
    assert(!list.changes.length && list.unmetNames == ["low"]);
    assert(list.unmetCount == 1);
    assert(list.items[1].unmet("1.1.0") == [R("app", "~>1.0.0")] && !list.items[1].unmet("1.0.5").length);
    // changed, and changed back
    list.set(1, S.ofVersion("lib", "1.1.0"));
    assert(list.changes == [SelectionChange(S.ofVersion("lib", "1.1.0"))] && list.unmetNames == ["lib", "low"]);
    list.set(1, S.ofVersion("lib", "1.0.0"));
    assert(!list.changes.length);
    // a folder can have any version
    list.set(3, S.ofPath("low", "../low"));
    assert(!list.unmetNames.length);
    list.reset(3);
    list.reset(0); // has no entry
    assert(list.changes == [SelectionChange(S("low"), true)] && !list.unmetNames.length);
    list.set(3, S.ofVersion("low", "2.0.0"));
    assert(!list.changes.length);
    assert(list.resetVersions == ["local"]);
    assert(list.changes == [SelectionChange(S("lib"), true), SelectionChange(S("low"), true)]);
}
