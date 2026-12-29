/// The dependencies of a project with their entries in `dub.selections.json`, and changes of them (#844)
module dlangide.workspace.dependencylist;

import dlangide.workspace.project;
import dlangide.workspace.selections;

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
}
