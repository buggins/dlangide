/**
    The projects a rename or move of a module looks at (#778): those that can be compiled together with the module's
    project. A project that has nothing to do with it can have its own module of the same name.
*/
module dlangide.ui.renamescope;

import dlangide.workspace.project : DubPackageFinder, Project;

/// what a workspace project has to do with other ones, with its subpackages
struct ProjectLinks {
    /// the name of the DUB package, as loaded and as it is in the project file now; of a subpackage also with its
    /// parent's name, and that name
    string[] packageNames;
    /// the DUB packages it depends on, as named in the project file (also in configurations and subpackages), in
    /// `dub.selections.json` and by its path dependencies; for `parent:sub` also `parent`
    string[] dependencyNames;
    /// source folders and source files
    string[] sources;
    /// folders it only imports from
    string[] imports;

    /// true if this project uses `other`: as a dependency, or by importing from its source folders; or if they have
    /// a source folder in common
    bool uses(const ref ProjectLinks other) const {
        import std.algorithm : any, canFind;
        import dlangide.ui.renamefolder : isInFolder;
        return other.packageNames.any!(name => dependencyNames.canFind(name))
            || imports.any!(p => other.sources.any!(s => isInFolder(p, s)))
            || sources.any!(p => other.sources.any!(s => isInFolder(p, s) || isInFolder(s, p)));
    }
}

/**
    For each of `projects`, whether it can be compiled together with the project `owner`: the projects that use it,
    directly or not, and all the projects these use.
*/
bool[] relatedProjects(const(ProjectLinks)[] projects, size_t owner) {
    auto related = new bool[projects.length];
    related[owner] = true;
    void addAll(scope bool delegate(size_t candidate, size_t member) linked) {
        for (bool added = true; added;) {
            added = false;
            foreach (i; 0 .. projects.length) {
                if (related[i])
                    continue;
                foreach (j; 0 .. projects.length)
                    if (related[j] && linked(i, j)) {
                        related[i] = added = true;
                        break;
                    }
            }
        }
    }
    addAll((i, j) => projects[i].uses(projects[j]));
    addAll((i, j) => projects[j].uses(projects[i]));
    return related;
}

/// the links of `project`, a project of the workspace; the project files are read again: they may have been edited since
/// the workspace was opened
ProjectLinks projectLinks(Project project) {
    import std.algorithm : startsWith;
    import std.array : replace, split;
    import std.path : buildNormalizedPath, buildPath, dirName, pathSeparator;
    import std.utf : toUTF8;
    import dlangui.core.settings : Setting, SettingsFile;
    import dlangide.tools.d.dcdreferences : normalizedFileName;
    ProjectLinks res;
    // the settings of a file as it is now, or null
    static SettingsFile readFile(string fileName) {
        auto file = new SettingsFile(fileName);
        return file.load() ? file : null;
    }
    // `parent:sub` and its parent; `:sub` (of the same package) as `sub`
    static string[] packageAndParent(string name) {
        import std.string : indexOf;
        immutable ptrdiff_t colon = name.indexOf(':');
        return colon < 0 ? [name] : colon == 0 ? [name[1 .. $]] : [name, name[0 .. colon]];
    }
    void addPackageName(string name) {
        import std.algorithm : canFind;
        res.packageNames ~= packageAndParent(name);
        if (name.canFind(':'))
            return;
        // a subpackage opened as a project of its own: also with the name of the package in a folder above
        for (string dir = project.dir; dirName(dir) != dir;) {
            dir = dirName(dir);
            string file = DubPackageFinder.findPackageFile(dir);
            if (!file.length)
                continue;
            if (SettingsFile parent = readFile(file))
                res.packageNames ~= parent.setting.getString("name") ~ ":" ~ name;
            break;
        }
    }
    addPackageName(toUTF8(project.packageName));
    bool[string] visited;
    // `namesOnly`: of a path dependency, whose dependencies count, but not its source folders (shared with others)
    void delegate(Setting settings, string dir, bool namesOnly) addSettings;
    void addPackageFile(string dir) {
        string file = DubPackageFinder.findPackageFile(dir);
        if (!file.length || file in visited)
            return;
        visited[file] = true;
        if (SettingsFile dependency = readFile(file))
            addSettings(dependency.setting, dirName(file), true);
    }
    void addNames(Setting packages, string dir) {
        if (!packages.isObject)
            return;
        foreach (string name, Setting ver; packages) {
            res.dependencyNames ~= packageAndParent(name);
            string path = ver.isObject ? ver.getString("path") : null;
            if (path.length)
                addPackageFile(buildNormalizedPath(dir, path));
        }
    }
    void addPath(ref string[] paths, string path, string dir) {
        import std.algorithm : canFind;
        foreach (name; ["PACKAGE_DIR", "ROOT_PACKAGE_DIR"])
            path = path.replace("${" ~ name ~ "}", dir).replace("$" ~ name, dir);
        if (path.length && !path.canFind('$')) // another package's folder: it is a dependency too
            paths ~= normalizedFileName(buildNormalizedPath(dir, path));
    }
    addSettings = delegate(Setting settings, string dir, bool namesOnly) {
        // the objects of an array (dub.json's configurations and subpackages) or of an object by name (build types; an
        // array in dub.sdl)
        void addAll(Setting group) {
            if (group.isArray) {
                foreach (i; 0 .. group.length)
                    if (group[i].isObject)
                        addSettings(group[i], dir, namesOnly);
                    else if (group[i].isString && namesOnly) // the folder of a subpackage; a project's are loaded
                        addPackageFile(buildNormalizedPath(dir, group[i].str));
            } else if (group.isObject) {
                foreach (string name, Setting item; group)
                    if (item.isObject)
                        addSettings(item, dir, namesOnly);
            }
        }
        foreach (string key, Setting value; settings) {
            if (key == "dependencies") {
                addNames(value, dir);
            } else if (key == "configurations" || key == "subPackages" || key == "buildTypes") {
                addAll(value);
            } else if (namesOnly || !value.isArray) {
                continue;
            } else if (key.startsWith("dflags")) {
                foreach (flag; value.strArray)
                    if (flag.startsWith("-I"))
                        foreach (path; flag[(flag.startsWith("-I=") ? 3 : 2) .. $].split(pathSeparator))
                            addPath(res.imports, path, dir);
            } else if (key.startsWith("importPaths")) { // also "importPaths-windows"
                foreach (path; value.strArray)
                    addPath(res.imports, path, dir);
            } else if (key.startsWith("sourcePaths") || key.startsWith("sourceFiles")) {
                foreach (path; value.strArray)
                    addPath(res.sources, path, dir);
            }
        }
    };
    void addProject(Project p) {
        foreach (path; p.sourcePaths)
            res.sources ~= normalizedFileName(path);
        SettingsFile file = readFile(p.filename); // null for a subpackage in its package's file
        Setting settings = (file ? file : p.content).setting;
        if (settings.isObject)
            addSettings(settings, p.dir, false);
        if (file && p is project)
            addPackageName(settings.getString("name"));
        if (SettingsFile selections = readFile(buildPath(p.dir, "dub.selections.json")))
            addNames(selections.setting.objectByPath("versions", true), p.dir);
        foreach (sub; p.subPackages)
            addProject(sub);
    }
    addProject(project);
    return res;
}

/// the projects of the workspace, `projects`, that can be compiled together with `project`; all of them if `project`
/// isn't one of them or one of their subpackages
Project[] projectsRelatedTo(Project project, Project[] projects) {
    static bool isOrHas(Project p, Project other) {
        if (p is other)
            return true;
        foreach (sub; p.subPackages)
            if (isOrHas(sub, other))
                return true;
        return false;
    }
    ProjectLinks[] links;
    ptrdiff_t owner = -1;
    foreach (i, p; projects) {
        links ~= projectLinks(p);
        if (owner < 0 && isOrHas(p, project))
            owner = i;
    }
    if (owner < 0)
        return projects;
    Project[] res;
    foreach (i, related; relatedProjects(links, owner))
        if (related)
            res ~= projects[i];
    return res;
}

unittest {
    import std.path : absolutePath, buildNormalizedPath;
    string path(string p) {
        return buildNormalizedPath(absolutePath(p));
    }
    ProjectLinks project(string name, string[] dependencies = null, string[] sources = null) {
        ProjectLinks res;
        res.packageNames = [name];
        res.dependencyNames = dependencies;
        res.sources = [path(name ~ "/source")];
        foreach (s; sources)
            res.sources ~= path(s);
        return res;
    }
    // app uses gui, gui uses base; tool uses base; other is alone; app also uses extra
    auto projects = [project("app", ["gui", "extra", "vibe-d"]), project("gui", ["base"]), project("base"),
            project("tool", ["base"]), project("other", ["vibe-d"]), project("extra")];
    assert(relatedProjects(projects, 0) == [true, true, true, false, false, true]);
    assert(relatedProjects(projects, 1) == [true, true, true, false, false, true]); // extra: in app with gui
    assert(relatedProjects(projects, 2) == [true, true, true, true, false, true]);
    assert(relatedProjects(projects, 3) == [false, false, true, true, false, false]);
    assert(relatedProjects(projects, 4) == [false, false, false, false, true, false]);
    // imports from the source folder of base: uses it, as tool does, but has nothing to do with tool
    projects[4].imports = [path("base/source")];
    assert(relatedProjects(projects, 2) == [true, true, true, true, true, true]);
    assert(relatedProjects(projects, 3) == [false, false, true, true, false, false]);
    assert(relatedProjects(projects, 4) == [false, false, true, false, true, false]);
    // the same outside folder imported by two projects doesn't connect them
    projects[4].imports = [path("3rdparty"), path(".")];
    projects[3].imports = [path("3rdparty")];
    assert(relatedProjects(projects, 4) == [false, false, false, false, true, false]);
    // a source folder in common, or in one another; not a name with the same start
    projects = [project("a"), project("b", null, ["a/source"]), project("c", null, ["a/source/x/y.d"]),
            project("d", null, ["a/source2"])];
    assert(relatedProjects(projects, 0) == [true, true, true, false]);
    assert(relatedProjects(projects, 1) == [true, true, true, false]);
    assert(relatedProjects(projects, 3) == [false, false, false, true]);
    projects ~= project("e", null, ["a"]); // holds a/source and a/source2: links them
    assert(relatedProjects(projects, 3) == [true, true, true, true, true]);
}

// the links are read from the project files
unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath, pathSeparator;
    import std.process : thisProcessID;
    import dlangide.workspace.workspace : Workspace, WORKSPACE_EXTENSION;
    string dir = buildPath(tempDir, "dlangide-renamescope-test-" ~ to!string(thisProcessID));
    scope (exit)
        if (exists(dir))
            rmdirRecurse(dir);
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    Project project(string name, string settings) {
        mkdirRecurse(buildPath(dir, name, "source"));
        write(buildPath(dir, name, "source", "util.d"), "void f() {}\n");
        write(buildPath(dir, name, "dub.json"), `{"name": "` ~ name ~ `"` ~ settings ~ `}`);
        auto p = new Project(ws, buildPath(dir, name, "dub.json"));
        assert(p.load());
        ws.addProject(p);
        return p;
    }
    auto lib = project("lib", ``);
    // without a dub.selections.json: the names in the project file
    auto app = project("app", `, "dependencies": {"lib": {"path": "../lib"}}`);
    auto config = project("config", `, "configurations": [{"name": "x", "dependencies": {"lib:part": "*"}}]`);
    auto sub = project("sub", `, "subPackages": [{"name": "s", "dependencies": {"lib": "*"}}]`);
    auto embedded = sub.subPackages[0]; // a project of the workspace too, before its package
    auto paths = project("paths", `, "importPaths-posix": ["../lib/source"]`);
    auto flags = project("flags", `, "dflags-ldc": ["-w", "-I=../gen` ~ pathSeparator ~ `../lib/source"]`);
    auto types = project("types", `, "buildTypes": {"x": {"dflags": ["-I$PACKAGE_DIR/../lib/source"]}}`);
    auto alone = project("alone", `, "importPaths": ["import"]`);
    auto user = project("user", `, "dependencies": {"alone": "*"}`);
    assert(projectsRelatedTo(lib, ws.projects) == [lib, app, config, embedded, sub, paths, flags, types]);
    assert(projectsRelatedTo(app, ws.projects) == [lib, app]);
    assert(projectsRelatedTo(embedded, ws.projects) == [lib, embedded, sub]);
    assert(projectsRelatedTo(alone, ws.projects) == [alone, user]);
    auto outside = new Project(ws, buildPath(dir, "outside", "dub.json"));
    assert(projectsRelatedTo(outside, ws.projects) == ws.projects);
    // project files changed since they were loaded
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone", "dependencies": {"app": "*"}}`);
    assert(projectsRelatedTo(alone, ws.projects) == [lib, app, alone, user]);
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone", "importPaths": ["$OTHER/x", "$ROOT_PACKAGE_DIR/y"]}`);
    assert(projectsRelatedTo(alone, ws.projects) == [alone, user]);
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone"}`);
    assert(projectsRelatedTo(alone, ws.projects) == [alone, user]);
    // through a package outside the workspace; a renamed package; a subpackage as a project
    mkdirRecurse(buildPath(dir, "mid", "part"));
    write(buildPath(dir, "mid", "dub.json"),
            `{"name": "mid", "dependencies": {"mid": {"path": "../mid"}}, "subPackages": ["./part"], ` ~
            `"importPaths": ["../lib/source"]}`);
    write(buildPath(dir, "mid", "part", "dub.json"), `{"name": "part", "dependencies": {"types": "*"}}`);
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone", "dependencies": {"mid": {"path": "../mid"}}}`);
    write(buildPath(dir, "types", "dub.json"), `{"name": "types2"}`);
    assert(projectsRelatedTo(types, ws.projects) == [types, alone, user]);
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone", "dependencies": {"types2": "*"}}`);
    assert(projectsRelatedTo(types, ws.projects) == [types, alone, user]);
    write(buildPath(dir, "alone", "dub.json"), `{"name": "alone", "dependencies": {"parent:types2": "*"}}`);
    assert(projectsRelatedTo(types, ws.projects) == [types]); // another package's subpackage
    write(buildPath(dir, "dub.json"), `{"name": "parent"}`);
    assert(projectsRelatedTo(types, ws.projects) == [types, alone, user]);
    // dub.sdl
    mkdirRecurse(buildPath(dir, "sdl", "source"));
    write(buildPath(dir, "sdl", "dub.sdl"),
            "name \"sdl\"\nbuildType \"x\" {\n    dflags \"-I$PACKAGE_DIR/../types/source\"\n}\n");
    auto sdl = new Project(ws, buildPath(dir, "sdl", "dub.sdl"));
    assert(sdl.load());
    ws.addProject(sdl);
    assert(projectsRelatedTo(types, ws.projects) == [types, alone, user, sdl]);
    // with a dub.selections.json: also the dependencies of its dependencies
    write(buildPath(dir, "user", "dub.selections.json"),
            `{"fileVersion": 1, "versions": {"lib": {"path": "../lib"}}}`);
    assert(projectsRelatedTo(lib, ws.projects) == ws.projects[0 .. $ - 1]); // user uses alone, alone types
}
