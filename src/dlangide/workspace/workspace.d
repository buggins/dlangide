module dlangide.workspace.workspace;

import dlangide.workspace.project;
import dlangide.workspace.settingsmerge : SharedSettingsFile;
import dlangide.workspace.workspacesettings;
import dlangide.ui.frame;
import dlangui.core.logger;
import dlangui.core.settings;
import std.algorithm : any, map, equal, endsWith;
import std.array : empty;
import std.conv;
import std.file;
import std.path;
import std.range : array;
import std.utf;

import ddebug.common.debugger;

enum BuildOperation {
    Build,
    Clean,
    Rebuild,
    Run,
    /// `dub upgrade`: it replaces local folders and repository commits in `dub.selections.json`, too
    Upgrade,
    /// selects versions for the dependencies that have none in `dub.selections.json` (#844)
    ResolveDependencies,
    /// `dub test`; it isn't a build of the project: the Errors tab and get_errors don't change
    Test,
    /// builds the test program of `dub test` without running the tests, to debug them (#200)
    BuildTests
}

/// a build type of DUB; the numbers are saved in the workspace settings
enum BuildConfiguration {
    Debug,
    Release,
    Unittest,
    ReleaseDebug,
    Profile,
    ProfileGC
}

struct BuildType {
    BuildConfiguration config;
    /// in the menu and the toolbar
    dstring label;
    /// for `dub --build=`
    string dubName;
    /// for "Run with rdmd"
    string[] rdmdParams;
}

/// all build types, in the order of the menu and the toolbar
immutable BuildType[] BUILD_TYPES = [
    BuildType(BuildConfiguration.Debug, "Debug"d, "debug", ["-debug"]),
    BuildType(BuildConfiguration.Release, "Release"d, "release", ["-release"]),
    BuildType(BuildConfiguration.ReleaseDebug, "Release-debug"d, "release-debug", ["-release", "-g"]),
    BuildType(BuildConfiguration.Unittest, "Unittest"d, "unittest", ["-unittest"]),
    BuildType(BuildConfiguration.Profile, "Profile"d, "profile", ["-profile", "-g"]),
    BuildType(BuildConfiguration.ProfileGC, "Profile-GC"d, "profile-gc", ["-profile=gc", "-g"]),
];

/// the index in BUILD_TYPES; Debug if `config` isn't a build type (it was read from a file)
size_t buildTypeIndex(int config) {
    foreach (i, ref type; BUILD_TYPES)
        if (type.config == config)
            return i;
    return 0;
}

/// the build type for `config`, Debug if it isn't one
ref immutable(BuildType) buildType(int config) {
    return BUILD_TYPES[buildTypeIndex(config)];
}

unittest {
    import std.traits : EnumMembers;
    assert(BUILD_TYPES.length == EnumMembers!BuildConfiguration.length);
    foreach (config; EnumMembers!BuildConfiguration)
        assert(buildType(config).config == config);
    // as saved by earlier versions
    assert(buildType(1).dubName == "release" && buildType(2).dubName == "unittest");
    assert(buildType(-1).config == BuildConfiguration.Debug && buildType(100).config == BuildConfiguration.Debug);
}


/**
    Exception thrown on Workspace errors
*/
class WorkspaceException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, file, line);
    }
}

immutable string WORKSPACE_EXTENSION = ".dlangidews";
immutable string WORKSPACE_SETTINGS_EXTENSION = ".wssettings";

/// return true if filename matches rules for workspace file names
bool isWorkspaceFile(string filename) {
    return filename.endsWith(WORKSPACE_EXTENSION);
}

/// copies a workspace file and its `.wssettings` file (breakpoints, bookmarks, open files) to `<name>.bak`, or
/// `.bak1`, ... if one of the two names is taken, before a new workspace replaces them (#711); missing and empty files
/// are not copied; returns the names of the copies; throws if a copy can't be made
string[] backupWorkspaceFiles(string wsFile) {
    static bool keep(string f) {
        return exists(f) && isFile(f) && getSize(f) > 0;
    }
    string[] both = [wsFile, wsFile ~ WORKSPACE_SETTINGS_EXTENSION];
    string[] files;
    foreach (f; both)
        if (keep(f))
            files ~= f;
    if (!files.length)
        return null;
    // a name free for both files, so that copies with the same suffix belong together
    string suffix = ".bak";
    for (int i = 1; both.any!(f => exists(f ~ suffix)); i++)
        suffix = ".bak" ~ to!string(i);
    string[] copies;
    foreach (f; files) {
        std.file.copy(f, f ~ suffix);
        copies ~= f ~ suffix;
    }
    return copies;
}

/// DlangIDE workspace
class Workspace : WorkspaceItem {
    protected Project[] _projects;
    protected SettingsFile _workspaceFile;
    protected WorkspaceSettings _settings;

    protected IDEFrame _frame;

    /// `fname`: null if the workspace has no file until load() or save(): nothing is read or written before
    this(IDEFrame frame, string fname = null) {
        super(fname);
        _workspaceFile = new SharedSettingsFile(fname);
        _settings = new WorkspaceSettings(fname ? fname ~ WORKSPACE_SETTINGS_EXTENSION : null);
        _frame = frame;
    }

    @property WorkspaceSettings settings() {
        return _settings;
    }

    /// finds a source file by its full path, else by its path relative to a project (startup project first)
    ProjectSourceFile findSourceFile(string projectFileName, string fullFileName) {
        // the full path first, in all projects: a relative path like source/app.d matches in every project that
        // has such a file, so the first project used to win (debugger showed the wrong file, #340)
        if (fullFileName.length) {
            foreach(p; _projects) {
                if (ProjectSourceFile res = p.findSourceFile(null, fullFileName))
                    return res;
            }
        }
        if (projectFileName.length) {
            if (_startupProject) {
                if (ProjectSourceFile res = _startupProject.findSourceFile(projectFileName, null))
                    return res;
            }
            foreach(p; _projects) {
                if (ProjectSourceFile res = p.findSourceFile(projectFileName, null))
                    return res;
            }
        }
        return null;
    }

    @property Setting includePath(){
        Setting res = _workspaceFile.setting.objectByPath("includePath", true);
        return res;
    }

    @property Project[] projects() { return _projects; }

    @property BuildConfiguration buildConfiguration() {
        return cast(BuildConfiguration)_settings.buildConfiguration;
    }

    @property void buildConfiguration(BuildConfiguration config) {
        _settings.buildConfiguration = cast(int)config;
    }

    protected Project _startupProject;

    @property Project startupProject() { return _startupProject; }
    @property void startupProject(Project project) {
        if (_startupProject is project)
            return;
        _startupProject = project;
        _settings.startupProjectName = toUTF8(project.name);
        if (_frame) // null in unittests
            _frame.updateProjectConfigurations();
    }

    /// Last opened files in workspace
    @property WorkspaceFile[] files() {
        return _settings.files();
    }

    /// Last opened files in workspace
    @property void files(WorkspaceFile[] fs) {
        _settings.files(fs);
    }

    /// the recently closed files, the last closed first (#331)
    @property string[] closedFiles() {
        return _settings.closedFiles();
    }

    /// update the recently closed files (#331)
    @property void closedFiles(string[] files) {
        _settings.closedFiles(files);
    }

    /// read list of expanded items from settings
    @property string[] expandedItems() {
        return _settings.expandedItems();
    }

    /// update list of expanded items in settings
    @property void expandedItems(string[] items) {
        _settings.expandedItems(items);
    }

    /// the debugger's watch expressions (#650)
    @property string[] watchExpressions() {
        return _settings.watchExpressions();
    }

    /// update the debugger's watch expressions (#650)
    @property void watchExpressions(string[] expressions) {
        _settings.watchExpressions(expressions);
    }

    /// last selected workspace item in workspace explorer
    @property string selectedWorkspaceItem() {
        return _settings.selectedWorkspaceItem;
    }

    /// update last selected workspace item in workspace explorer
    @property void selectedWorkspaceItem(string item) {
        if (_settings.selectedWorkspaceItem != item)
            _settings.selectedWorkspaceItem = item;
    }

    /// setups currrent project configuration by name
    void setStartupProjectConfiguration(string conf)
    {
        if(_startupProject) {
            _startupProject.projectConfiguration = conf;
        }
    }

    /// the full paths of breakpoints or bookmarks follow their project: a DUB package's (its saved version, else
    /// another one, as after `dub upgrade`), else one of the workspace's (a moved workspace); those without a project
    /// keep their saved full path (#690, #700, #699); those whose project isn't in the workspace get none (#706); true
    /// if some saved with a package's versioned name were converted
    private bool updateFiles(T)(T[] items) {
        bool migrated = false;
        foreach(bp; items) {
            if (!bp.projectName.length)
                continue;
            Project project;
            if (bp.dependencyVersion.length) {
                project = findDependency(bp.projectName, bp.dependencyVersion);
            } else {
                project = findProjectByName(bp.projectName);
                if (!project) {
                    // saved before #700 with a package's name with its version: from now on without it
                    project = findDependencyByVersionedName(bp.projectName);
                    if (project) {
                        setLocationProject(bp, project, bp.projectFilePath);
                        migrated = true;
                    }
                }
            }
            // without its project in the workspace its file isn't known: shown as unresolved in the Breakpoints
            // panel, and not given to the debugger; kept for when the project comes back (#706)
            bp.fullFilePath = project ? project.relativeToAbsolutePath(bp.projectFilePath) : null;
        }
        return migrated;
    }

    /// the Breakpoints panel's project of `bp`: a DUB package's with the version in use (after `dub upgrade`
    /// another than the one it was set in), else its project name
    string breakpointProjectLabel(Breakpoint bp) {
        import dlangide.ui.breakpointspanel : BreakpointsWidget;
        if (bp.dependencyVersion.length)
            if (Project dep = findDependency(bp.projectName, bp.dependencyVersion)) // also a path dependency's
                return dep.dependencyVersion.length ? bp.projectName ~ " " ~ dep.dependencyVersion : bp.projectName;
        return BreakpointsWidget.projectLabel(bp);
    }

    /// the DUB packages the workspace's projects depend on, with their subpackages (`base:sub`, not listed as
    /// dependencies) (#706)
    private Project[] usedPackages() {
        Project[] res;
        void add(Project dep) {
            res ~= dep;
            foreach (sub; dep.subPackages)
                add(sub);
        }
        foreach (Project p; _projects)
            foreach (dep; p.dependencies)
                add(dep);
        return res;
    }

    /// the DUB package `name` (without a version) one of the workspace's projects depends on: version `ver` if
    /// there, else the highest version in use, so that the choice doesn't depend on the order of the projects (#703);
    /// null if none
    private Project findDependency(string name, string ver) {
        Project res;
        foreach (dep; usedPackages())
            if (dep.packageName.equal(name)) { // without converting: once per dependency and breakpoint
                if (dep.dependencyVersion == ver)
                    return dep;
                if (!res)
                    res = dep;
                else if (int c = compareDependencyVersions(dep.dependencyVersion, res.dependencyVersion)) {
                    if (c > 0)
                        res = dep;
                } else if (filenameCmp(dep.filename, res.filename) < 0) // the same label, e.g. path dependencies
                    res = dep;
            }
        return res;
    }

    /// the DUB package of the project name `name` saved with a version (`foo-1.2.3`, `base:sub-1.2.3`): this
    /// version, else another one of the package (the name, `-` and a version starting with a digit) as chosen by
    /// findDependency(); null if none
    private Project findDependencyByVersionedName(string name) {
        import std.ascii : isDigit;
        import std.algorithm : startsWith;
        foreach (dep; usedPackages())
            if (dep.name.toUTF8.equal(name))
                return dep;
        string packageName;
        foreach (dep; usedPackages()) {
            string prefix = toUTF8(dep.packageName) ~ "-";
            // the longest name: `foo-bar-1.0` is foo-bar's, not foo's
            if (name.length > prefix.length && name.startsWith(prefix) && isDigit(name[prefix.length])
                    && prefix.length > packageName.length + 1)
                packageName = prefix[0 .. $ - 1];
        }
        return packageName.length ? findDependency(packageName, name[packageName.length + 1 .. $]) : null;
    }

    /// sets the project of a breakpoint or bookmark in a file of `project` at `projectFilePath`: a DUB package's name
    /// without the version and its version, or a workspace project's name (#700)
    static void setLocationProject(T)(T bp, Project project, string projectFilePath) {
        bool dep = project && project.isDependency;
        bp.projectName = project ? toUTF8(dep ? project.packageName : project.name) : null;
        bp.dependencyVersion = dep ? project.dependencyVersion : null;
        bp.projectFilePath = project ? projectFilePath : null;
    }

    /// true if both full paths name the same file (case-insensitive where file names are)
    private static bool sameFile(string a, string b) {
        import std.path : filenameCmp;
        return a.length && b.length && filenameCmp(buildNormalizedPath(a), buildNormalizedPath(b)) == 0;
    }

    /// true if the breakpoint or bookmark `bp` is in the file `filename` (full path), whose project item is `file`
    /// (null: none)
    private static bool isInFile(T)(T bp, string filename, ProjectSourceFile file) {
        if (sameFile(bp.fullFilePath, filename))
            return true;
        // by its project and relative path: also before its DUB package is known (#690)
        if (!file || !bp.projectName.length || bp.projectFilePath != file.projectFilePath)
            return false;
        Project p = file.project;
        if (bp.dependencyVersion.length) // a DUB package's: never a workspace project of that name (#700)
            return p.isDependency && bp.projectName == toUTF8(p.packageName) && bp.dependencyVersion == p.dependencyVersion;
        return bp.projectName == toUTF8(p.name); // a workspace project's, or a package's name with its version
    }

    /// the items of `all` in the file `filename` (full path), whose project item is `file` (null: none)
    private static T[] fileItems(T)(T[] all, string filename, ProjectSourceFile file) {
        T[] res;
        foreach (bp; all)
            if (isInFile(bp, filename, file))
                res ~= bp;
        return res;
    }

    /// `all` with the items in the file `filename` (full path), whose project item is `file` (null: none), replaced
    /// by `items`, e.g. its editor's; sets their file and project
    private static T[] replaceFileItems(T)(T[] all, string filename, ProjectSourceFile file, T[] items) {
        import std.algorithm : canFind;
        T[] res;
        foreach (bp; all)
            if (!isInFile(bp, filename, file) && !items.canFind!((a, b) => a is b)(bp))
                res ~= bp;
        // they describe this file, also after Save As gave the editor another one
        foreach (bp; items) {
            bp.fullFilePath = filename;
            bp.file = baseName(filename);
            setLocationProject(bp, file ? file.project : null, file ? file.projectFilePath : null);
        }
        return res ~ items;
    }

    /// the breakpoints in the file `filename` (full path), whose project item is `file` (null: none, e.g. outside
    /// the workspace's projects) (#690)
    Breakpoint[] getFileBreakpoints(string filename, ProjectSourceFile file = null) {
        return fileItems(getBreakpoints(), filename, file);
    }

    /// replaces the breakpoints in the file `filename` (full path), whose project item is `file` (null: none),
    /// with `breakpoints`, e.g. its editor's (#690)
    void setFileBreakpoints(string filename, ProjectSourceFile file, Breakpoint[] breakpoints) {
        _settings.setBreakpoints(replaceFileItems(getBreakpoints(), filename, file, breakpoints));
    }

    /// all bookmarks, with the full paths of their files (#699)
    EditorBookmark[] getBookmarks() {
        EditorBookmark[] res = _settings.getBookmarks();
        if (updateFiles(res))
            _settings.updateBookmarks();
        return res;
    }

    /// the bookmarks in the file `filename` (full path), whose project item is `file` (null: none, e.g. outside
    /// the workspace's projects) (#699)
    EditorBookmark[] getFileBookmarks(string filename, ProjectSourceFile file = null) {
        return fileItems(getBookmarks(), filename, file);
    }

    /// replaces the bookmarks in the file `filename` (full path), whose project item is `file` (null: none), with
    /// `bookmarks`, e.g. its editor's (#699)
    void setFileBookmarks(string filename, ProjectSourceFile file, EditorBookmark[] bookmarks) {
        _settings.setBookmarks(replaceFileItems(getBookmarks(), filename, file, bookmarks));
    }

    /// saves the breakpoints' changed states (#78)
    void breakpointsModified() {
        _settings.updateBreakpoints();
    }

    /// removes the breakpoints `bps` (the objects of `getBreakpoints()`) (#78)
    void removeBreakpoints(Breakpoint[] bps) {
        _settings.removeBreakpoints(bps);
    }

    /// returns all workspace breakpoints
    Breakpoint[] getBreakpoints() {
        Breakpoint[] res = _settings.getBreakpoints();
        if (updateFiles(res))
            _settings.updateBreakpoints();
        return res;
    }

    protected void fillStartupProject() {
        string s = _settings.startupProjectName;
        if ((!_startupProject || !_startupProject.name.toUTF8.equal(s)) && _projects.length) {
            if (!s.empty) {
                foreach(p; _projects) {
                    if (p.name.toUTF8.equal(s)) {
                        _startupProject = p;
                    }
                }
            }
            if (!_startupProject) {
                startupProject = _projects[0];
            }
        }
    }

    /// tries to find source file in one of projects, returns found project source file item, or null if not found
    ProjectSourceFile findSourceFileItem(string filename, bool fullFileName=true, dstring projectName = null) {
        // string import folders last: a name like "app.d" means a module, not a template of another project (#348)
        foreach (inStringImports; [false, true])
            foreach (Project p; _projects) {
                if (projectName && p.name != projectName)
                    continue;
                if (ProjectSourceFile res = p.findSourceFileItem(filename, fullFileName, inStringImports))
                    return res;
            }
        return null;
    }

    /// find project in workspace by filename
    Project findProject(string filename) {
        foreach (Project p; _projects) {
            if (p.filename.equal(filename))
                return p;
        }
        return null;
    }

    /// find project in workspace by filename
    Project findProjectByName(string name) {
        foreach (Project p; _projects) {
            if (p.name.toUTF8.equal(name))
                return p;
        }
        return null;
    }

    Project findProjectInWorkspace(Project p) {
        foreach(existing; _projects)
            if (existing is p || existing.filename == p.filename)
                return existing;
        return null;
    }

    Project findProjectInWorkspace(string projectFilename) {
        foreach(existing; _projects)
            if (existing.filename == projectFilename)
                return existing;
        return null;
    }

    void addProject(Project p) {
        if (findProjectInWorkspace(p))
            return;
        Log.d("addProject ", p.filename);
        _projects ~= p;
        p.workspace = this;
        fillStartupProject();
    }

    Project removeProject(int index) {
        if (index < 0 || index > _projects.length)
            return null;
        Project res = _projects[index];
        for (int j = index; j + 1 < _projects.length; j++)
            _projects[j] = _projects[j + 1];
        _projects.length = _projects.length - 1;
        return res;
    }

    bool isDependencyProjectUsed(string filename) {
        foreach(p; _projects)
            if (!p.isDependency && p.findDependencyProject(filename))
                return true;
        return false;
    }

    void cleanupUnusedDependencies() {
        for (int i = cast(int)_projects.length - 1; i >= 0; i--) {
            if (_projects[i].isDependency) {
                if (!isDependencyProjectUsed(_projects[i].filename))
                    removeProject(i);
            }
        }
    }

    bool addDependencyProject(Project p) {
        if (findProjectInWorkspace(p))
            return false;
        addProject(p);
        return true;
    }

    string absoluteToRelativePath(string path) {
        return toForwardSlashSeparator(relativePath(path, _dir));
    }

    override bool save(string fname = null) {
        if (fname.length > 0)
            filename = fname;
        if (_filename.empty) // no file name specified
            return false;
        _settings.save(_filename ~ WORKSPACE_SETTINGS_EXTENSION);
        // If name is null, then compose it from projects
        // If description is null, then compose it from project's descriptions
        immutable auto nf = _name.empty;
        immutable auto df = _description.empty;
        if (nf || df)
        {
            _name = nf ? "" : _name;
            _description = df ? "" : _description;
            foreach (Project p; _projects) {
               if (p.isDependency)
                    continue; // don't add dependency
                if (nf)
                    _name ~= p.name ~ ",";
                if (df)
                    _description ~= p.description ~ " / ";
            }
            if (nf && !_name.empty) // cut off last comma
                _name = _name[ 0 .. $ - 1 ];
            if (df && !_description.empty) // cut off last delimiter
                _description = _description[ 0 .. $ - 3 ];
        }
        _workspaceFile.setting.setString("name", toUTF8(_name));
        _workspaceFile.setting.setString("description", toUTF8(_description));
        Log.d("workspace name: ", _name);
        Log.d("workspace description: ", _description);
        Setting projects = _workspaceFile.setting.objectByPath("projects", true);
        projects.clear(SettingType.OBJECT);
        foreach (Project p; _projects) {
            if (p.isDependency)
                continue; // don't save dependency
            string pname = toUTF8(p.name);
            string ppath = absoluteToRelativePath(p.filename);
            projects[pname] = ppath;
        }
        if (!_workspaceFile.save(_filename, true)) {
            Log.e("Cannot save workspace file");
            return false;
        }
        return true;
    }

    override bool load(string fname = null) {
        if (fname.length > 0)
            filename = fname;
        if (!exists(_filename) || !isFile(_filename))  {
            return false;
        }
        Log.d("Reading workspace from file ", _filename);
        if (!_workspaceFile.load(_filename)) {
            Log.e("Cannot read workspace file");
            return false;
        }
        _settings.load(filename ~ WORKSPACE_SETTINGS_EXTENSION);
        // missing keys (a hand-written file) are null settings: a missing name fails below as an empty one, the
        // description is optional (#764)
        _name = toUTF32(_workspaceFile.setting.getString("name"));
        _description = toUTF32(_workspaceFile.setting.getString("description"));
        Log.d("workspace name: ", _name);
        Log.d("workspace description: ", _description);
        if (_name.empty()) {
            Log.e("empty workspace name");
            return false;
        }
        auto originalStartupProjectName = _settings.startupProjectName;
        // no projects: none (an empty object can't be iterated with dlangui 0.30's Setting: it has no map yet)
        Setting projects = _workspaceFile.setting.objectByPath("projects");
        if (projects && projects.isObject && projects.length) {
            foreach(string key, Setting value; projects) {
                string path = value.str;
                Log.d("project: ", key, " path:", path);
                if (!isAbsolute(path))
                    path = buildNormalizedPath(_dir, path); //, "dub.json"
                if (Project loaded = findProjectInWorkspace(path)) {
                    loaded.becomeWorkspaceProject(); // else it would be missing, and save() would drop it from the file
                    continue;
                }
                Project project = new Project(this, path);
                _projects ~= project;
                project.load();
            }
        }
        _settings.startupProjectName = originalStartupProjectName;
        fillStartupProject();
        return true;
    }
    void close() {
    }

    void refresh() {
        foreach (Project p; _projects) {
            p.refresh();
        }
    }
}

/// global workspace
__gshared Workspace currentWorkspace;

/// a hand-written workspace file (#764): without a description or projects (also an empty object) it loads;
/// without a name, or not an object, it fails without a crash
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-wsload-test-" ~ to!string(thisProcessID));
    mkdirRecurse(buildPath(dir, "first", "source"));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    std.file.write(buildPath(dir, "first", "dub.json"), `{"name": "first"}`);
    std.file.write(buildPath(dir, "first", "source", "app.d"), "void main() {}\n");
    string fn = buildPath(dir, "test" ~ WORKSPACE_EXTENSION);
    std.file.write(fn, `{"name": "test", "projects": {"first": "first/dub.json"}}`);
    auto ws = new Workspace(null);
    assert(ws.load(fn));
    assert(ws.name == "test" && ws.description.length == 0 && ws.projects.length == 1);
    // saving an empty description writes null
    foreach (text; [`{"name": "test", "description": null}`, `{"name": "test", "projects": {}}`]) {
        std.file.write(fn, text);
        ws = new Workspace(null);
        assert(ws.load(fn));
        assert(ws.projects.length == 0);
    }
    foreach (text; [`{"description": "no name", "projects": {"first": "first/dub.json"}}`, `["test"]`]) {
        std.file.write(fn, text);
        assert(!new Workspace(null).load(fn));
    }
}

/// a workspace project that is also a path dependency of one before it stays a project of the workspace (#807)
unittest {
    import std.algorithm : canFind, find;
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-wsdep-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    foreach (name; ["app", "lib", "base"]) {
        mkdirRecurse(buildPath(dir, name, "source"));
        std.file.write(buildPath(dir, name, "source", name ~ ".d"), "module " ~ name ~ ";\n");
    }
    std.file.write(buildPath(dir, "app", "dub.json"), `{"name": "app", "configurations": [{"name": "c",
        "dependencies": {"lib:sub": {"path": "../lib"}}}]}`);
    std.file.write(buildPath(dir, "lib", "dub.json"), `{"name": "lib", "subPackages": [{"name": "sub"}]}`);
    std.file.write(buildPath(dir, "base", "dub.json"), `{"name": "base"}`);
    std.file.write(buildPath(dir, "app", "dub.selections.json"),
        `{"fileVersion": 1, "versions": {"lib": {"path": "../lib"}}}`);
    std.file.write(buildPath(dir, "lib", "dub.selections.json"),
        `{"fileVersion": 1, "versions": {"base": {"path": "../base"}}}`);
    string fn = buildPath(dir, "test" ~ WORKSPACE_EXTENSION);
    std.file.write(fn, `{"name": "test", "projects": {"app": "app/dub.json", "lib": "lib/dub.json"}}`);
    foreach (i; 0 .. 2) { // the second time as it was saved
        auto ws = new Workspace(null);
        assert(ws.load(fn));
        string[] names;
        foreach (p; ws.projects)
            if (!p.isDependency)
                names ~= p.name8;
        assert(names.length == 3 && names.canFind("app") && names.canFind("lib") && names.canFind("lib:sub"));
        Project app = ws.projects.find!(p => p.name8 == "app")[0];
        Project lib = ws.projects.find!(p => p.name8 == "lib")[0];
        assert(app.dependencies == [lib] && !lib.isPathDependency);
        assert(!lib.embeddedSubpackageName);
        assert(ws.projects.find!(p => p.name8 == "lib:sub")[0].embeddedSubpackageName == "sub");
        assert(lib.dependencies.length == 1 && lib.dependencies[0].isDependency); // "base"
        assert(app.directDependencyNames.length == 0 && app.configurationDependencyNames == ["lib"]);
        assert(ws.save());
    }
}

/// source files with the same relative path in two projects are found by their full path (#340)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-findsource-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    Project[] projects;
    foreach (name; ["first", "second"]) {
        mkdirRecurse(buildPath(dir, name, "source"));
        std.file.write(buildPath(dir, name, "dub.json"), `{"name": "` ~ name ~ `"}`);
        std.file.write(buildPath(dir, name, "source", "app.d"), "void main() {}\n");
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    foreach (name; ["first", "second"]) {
        auto p = new Project(ws, buildPath(dir, name, "dub.json"));
        assert(p.load());
        ws.addProject(p);
        projects ~= p;
    }
    string second = buildPath(dir, "second", "source", "app.d");
    string relative = buildPath("source", "app.d");
    ProjectSourceFile f = ws.findSourceFile(relative, second);
    assert(f && f.filename == second && f.project is projects[1]);
    // only the relative path: the startup project first
    ws.startupProject = projects[1];
    f = ws.findSourceFile(relative, null);
    assert(f && f.project is projects[1]);
    ws.startupProject = projects[0];
    f = ws.findSourceFile(relative, null);
    assert(f && f.project is projects[0]);
    assert(ws.findSourceFile(buildPath("source", "missing.d"), buildPath(dir, "missing.d")) is null);
}

/// breakpoints are kept by file, by the full path: also in files outside the workspace's projects, which keep their
/// saved full path, while those of the projects follow their project (#690)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-filebreakpoints-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "first", "source"));
    std.file.write(buildPath(dir, "first", "dub.json"), `{"name": "first"}`);
    std.file.write(buildPath(dir, "first", "source", "app.d"), "void main() {}\n");
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto p = new Project(ws, buildPath(dir, "first", "dub.json"));
    assert(p.load());
    ws.addProject(p);
    string app = buildPath(dir, "first", "source", "app.d");
    ProjectSourceFile appItem = ws.findSourceFileItem(app);
    assert(appItem);
    string outside = buildPath(dir, "lib", "util.d"); // no project's
    Breakpoint bp(int line) {
        auto b = new Breakpoint();
        b.line = line;
        return b;
    }
    auto inApp = bp(3), out1 = bp(5), out2 = bp(8);
    ws.setFileBreakpoints(app, appItem, [inApp]);
    ws.setFileBreakpoints(outside, null, [out1, out2]);
    // set from the file
    assert(inApp.projectName == "first" && inApp.projectFilePath == buildPath("source", "app.d"));
    assert(inApp.fullFilePath == app && inApp.file == "app.d");
    assert(out1.projectName is null && out1.fullFilePath == outside && out1.file == "util.d");
    assert(ws.getFileBreakpoints(app, appItem) == [inApp] && ws.getFileBreakpoints(app) == [inApp]);
    assert(ws.getFileBreakpoints(buildPath(dir, "lib", ".", "util.d")) == [out1, out2]); // the same file
    assert(ws.getBreakpoints().length == 3);
    ws.setFileBreakpoints(outside, null, [out2]); // one removed in the editor
    assert(ws.getFileBreakpoints(outside) == [out2] && ws.getFileBreakpoints(app) == [inApp]);
    // Save As: the editor's breakpoints move to its new file, once
    string renamed = buildPath(dir, "lib", "renamed.d");
    auto out3 = bp(9);
    ws.setFileBreakpoints(renamed, null, [out2, out3]);
    assert(ws.getFileBreakpoints(outside) is null && ws.getFileBreakpoints(renamed) == [out2, out3]);
    assert(ws.getBreakpoints().length == 3 && out2.fullFilePath == renamed && out2.file == "renamed.d");

    // saved and loaded: the outside ones keep their full path (only they save it); the project's follows its
    // project (here a stale path, as after moving the workspace)
    inApp.fullFilePath = buildPath(dir, "old", "app.d");
    ws._settings.updateBreakpoints();
    Setting saved = ws._settings.setting.settingByPath("breakpoints", SettingType.ARRAY);
    assert(saved.length == 3 && saved[0].getString("fullFilePath") is null && saved[1].getString("fullFilePath") == renamed);
    ws._settings.afterLoad();
    Breakpoint[] loaded = ws.getFileBreakpoints(renamed);
    assert(loaded.length == 2 && loaded[0] !is out2 && loaded[0].line == 8 && loaded[0].fullFilePath == renamed);
    loaded = ws.getFileBreakpoints(app);
    assert(loaded.length == 1 && loaded[0].line == 3 && loaded[0].fullFilePath == app);
    assert(ws.getFileBreakpoints(buildPath(dir, "old", "app.d")) is null);
}

/// a breakpoint in a DUB package's file follows the package: found by its project and relative path before the
/// package is known, by the package's path after, also when an upgrade moved it (#690)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-depbreakpoints-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    foreach (name; ["first", "dep"]) {
        mkdirRecurse(buildPath(dir, name, "source"));
        std.file.write(buildPath(dir, name, "dub.json"), `{"name": "` ~ name ~ `"}`);
    }
    string lib = buildPath(dir, "dep", "source", "lib.d");
    std.file.write(lib, "void f() {}\n");
    static class TestProject : Project {
        this(Workspace ws, string fname) { super(ws, fname); }
        void addDependency(Project dep) { _dependencies ~= dep; }
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto p = new TestProject(ws, buildPath(dir, "first", "dub.json"));
    assert(p.load());
    ws.addProject(p);
    auto dep = new Project(ws, buildPath(dir, "dep", "dub.json"));
    assert(dep.load());
    ProjectSourceFile libItem = dep.findSourceFileItem(lib, true);
    assert(libItem);
    auto b = new Breakpoint(); // saved before #690: no full path
    b.projectName = "dep";
    b.projectFilePath = buildPath("source", "lib.d");
    b.line = 4;
    ws._settings.setBreakpoints([b]);
    // the package isn't known yet: its editor finds it by the project item, a toggle replaces it
    assert(ws.getFileBreakpoints(lib) is null && ws.getFileBreakpoints(lib, libItem) == [b]);
    auto b2 = new Breakpoint();
    b2.line = 6;
    ws.setFileBreakpoints(lib, libItem, [b, b2]);
    assert(ws.getBreakpoints() == [b, b2]);
    p.addDependency(dep);
    assert(ws.getFileBreakpoints(lib) == [b, b2] && b.fullFilePath == lib);
    // a path of another version of the package: the package's wins
    b.fullFilePath = buildPath(dir, "dep-1.0", "source", "lib.d");
    assert(ws.getFileBreakpoints(lib) == [b, b2] && b.fullFilePath == lib);
}

/// breakpoints in a DUB package's file keep the package name without the version and the version: they follow the
/// package to another version (`dub upgrade`), prefer their version when several are used, and never go to a
/// workspace project of the same name; names saved with the version are converted when loaded (#700)
unittest {
    import std.process : thisProcessID;
    import std.algorithm : all, canFind, startsWith;
    string dir = buildPath(tempDir, "dlangide-depversion-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    string[string] folders = ["first": "first", "second": "second", "dep": "dep", // dep: a local checkout
            "dep-1.0.0": buildPath("pkg", "dep-1.0.0"), "dep-1.1.0": buildPath("pkg", "dep-1.1.0")];
    foreach (key, folder; folders) {
        mkdirRecurse(buildPath(dir, folder, "source"));
        string name = key.startsWith("dep") ? "dep" : key;
        std.file.write(buildPath(dir, folder, "dub.json"), `{"name": "` ~ name ~ `"}`);
        std.file.write(buildPath(dir, folder, "source", "lib.d"), "void g() {}\n");
    }
    static class TestProject : Project {
        this(Workspace ws, string fname) { super(ws, fname); }
        void setDependencies(Project[] deps) { _dependencies = deps; }
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    TestProject project(string key) {
        auto p = new TestProject(ws, buildPath(dir, folders[key], "dub.json"));
        assert(p.load());
        ws.addProject(p);
        return p;
    }
    auto first = project("first"), second = project("second"), local = project("dep");
    Project dependency(string ver) {
        auto d = new Project(ws, buildPath(dir, folders["dep-" ~ ver], "dub.json"), ver);
        assert(d.load());
        return d;
    }
    auto dep10 = dependency("1.0.0"), dep11 = dependency("1.1.0");
    assert(dep10.name == "dep-1.0.0" && dep10.packageName == "dep" && local.packageName == "dep");
    string lib(string key) { return buildPath(dir, folders[key], "source", "lib.d"); }
    ProjectSourceFile item(Project p, string key) {
        ProjectSourceFile f = p.findSourceFileItem(lib(key), true);
        assert(f);
        return f;
    }
    Breakpoint bp(int line, string projectName = null) {
        auto b = new Breakpoint();
        b.line = line;
        b.projectName = projectName;
        b.projectFilePath = projectName ? buildPath("source", "lib.d") : null;
        return b;
    }
    bool sameSet(Breakpoint[] a, Breakpoint[] b) {
        return a.length == b.length && a.all!(x => b.canFind!(y => x is y));
    }

    // saved before #700 with the version: found by the project item before the package is known
    auto old = bp(1, "dep-1.0.0"), old2 = bp(2, "dep-1.0.0"), old3 = bp(3, "dep-0.9.0"), other = bp(4, "dep-extra-1.0");
    ws._settings.setBreakpoints([old, old2, old3, other]);
    assert(ws.getFileBreakpoints(lib("dep-1.0.0"), item(dep10, "dep-1.0.0")) == [old, old2]);
    assert(ws.getFileBreakpoints(lib("dep-1.0.0")) is null);
    // known: converted when loaded (also from a version no longer used), saved with the version
    first.setDependencies([dep10]);
    ws.getBreakpoints();
    assert(old2.projectName == "dep" && old2.dependencyVersion == "1.0.0" && old2.fullFilePath == lib("dep-1.0.0"));
    assert(old3.projectName == "dep" && old3.dependencyVersion == "1.0.0");
    assert(other.projectName == "dep-extra-1.0" && !other.dependencyVersion.length); // another package's name
    Setting saved = ws._settings.setting.settingByPath("breakpoints", SettingType.ARRAY);
    assert(saved[1].getString("projectName") == "dep" && saved[1].getString("dependencyVersion") == "1.0.0");
    // set in the editor: the package's name and version
    auto b = bp(5);
    ws.setFileBreakpoints(lib("dep-1.0.0"), item(dep10, "dep-1.0.0"), [old, old2, old3, b]);
    assert(b.projectName == "dep" && b.dependencyVersion == "1.0.0");
    // the local checkout named dep: its own breakpoints, never the package's
    auto mine = bp(6);
    ws.setFileBreakpoints(lib("dep"), item(local, "dep"), [mine]);
    assert(mine.projectName == "dep" && !mine.dependencyVersion.length);
    assert(ws.getFileBreakpoints(lib("dep"), item(local, "dep")) == [mine]);
    assert(sameSet(ws.getFileBreakpoints(lib("dep-1.0.0"), item(dep10, "dep-1.0.0")), [old, old2, old3, b]));
    assert(b.fullFilePath == lib("dep-1.0.0") && mine.fullFilePath == lib("dep"));

    assert(ws.breakpointProjectLabel(b) == "dep 1.0.0" && ws.breakpointProjectLabel(mine) == "dep");
    // upgraded: they follow the package; the panel shows the version in use
    first.setDependencies([dep11]);
    assert(sameSet(ws.getFileBreakpoints(lib("dep-1.1.0")), [old, old2, old3, b]) && b.fullFilePath == lib("dep-1.1.0"));
    assert(ws.breakpointProjectLabel(b) == "dep 1.1.0" && b.dependencyVersion == "1.0.0");
    first.setDependencies([local]); // a path dependency, also a workspace project: no version
    assert(ws.breakpointProjectLabel(b) == "dep");
    first.setDependencies(null);
    assert(ws.breakpointProjectLabel(b) == "dep 1.0.0"); // not loaded: the version it was set in
    first.setDependencies([dep11]);
    assert(ws.getFileBreakpoints(lib("dep"), item(local, "dep")) == [mine]);
    // two versions used: their own version first
    second.setDependencies([dep10]);
    auto b11 = bp(7);
    ws.setFileBreakpoints(lib("dep-1.1.0"), item(dep11, "dep-1.1.0"), [old, old2, old3, b, b11]);
    assert(b11.dependencyVersion == "1.1.0" && old.dependencyVersion == "1.1.0"); // moved by the editor
    auto b10 = bp(8);
    ws.setFileBreakpoints(lib("dep-1.0.0"), item(dep10, "dep-1.0.0"), [b10]);
    assert(ws.getFileBreakpoints(lib("dep-1.0.0"), item(dep10, "dep-1.0.0")) == [b10] && b10.dependencyVersion == "1.0.0");
    assert(sameSet(ws.getFileBreakpoints(lib("dep-1.1.0"), item(dep11, "dep-1.1.0")), [old, old2, old3, b, b11]));
    assert(ws.getFileBreakpoints(lib("dep"), item(local, "dep")) == [mine]);
    // saved and loaded: the same files
    ws._settings.updateBreakpoints();
    ws._settings.afterLoad();
    assert(ws.getFileBreakpoints(lib("dep-1.1.0")).length == 5 && ws.getFileBreakpoints(lib("dep-1.0.0")).length == 1);
    assert(ws.getFileBreakpoints(lib("dep")).length == 1);
}

/// bookmarks are kept by file like breakpoints: also in files outside the workspace's projects (saved with their full
/// path) and in DUB packages' files (the package's name and version, following it to another version); names saved
/// with the version are converted (#699)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-filebookmarks-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    string[string] folders = ["first": "first", "dep-1.0.0": buildPath("pkg", "dep-1.0.0"),
            "dep-1.1.0": buildPath("pkg", "dep-1.1.0")];
    foreach (key, folder; folders) {
        mkdirRecurse(buildPath(dir, folder, "source"));
        std.file.write(buildPath(dir, folder, "dub.json"), `{"name": "` ~ (key == "first" ? "first" : "dep") ~ `"}`);
        std.file.write(buildPath(dir, folder, "source", "lib.d"), "void g() {}\n");
    }
    static class TestProject : Project {
        this(Workspace ws, string fname) { super(ws, fname); }
        void setDependencies(Project[] deps) { _dependencies = deps; }
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto first = new TestProject(ws, buildPath(dir, "first", "dub.json"));
    assert(first.load());
    ws.addProject(first);
    Project dependency(string ver) {
        auto d = new Project(ws, buildPath(dir, folders["dep-" ~ ver], "dub.json"), ver);
        assert(d.load());
        return d;
    }
    auto dep10 = dependency("1.0.0"), dep11 = dependency("1.1.0");
    string lib(string key) { return buildPath(dir, folders[key], "source", "lib.d"); }
    ProjectSourceFile item(Project p, string key) {
        ProjectSourceFile f = p.findSourceFileItem(lib(key), true);
        assert(f);
        return f;
    }
    EditorBookmark bm(int line) {
        auto b = new EditorBookmark();
        b.line = line;
        return b;
    }
    string outside = buildPath(dir, "other", "util.d"); // no project's
    auto inApp = bm(2), out1 = bm(3), out2 = bm(4);
    ws.setFileBookmarks(lib("first"), item(first, "first"), [inApp]);
    ws.setFileBookmarks(outside, null, [out1, out2]);
    assert(inApp.projectName == "first" && inApp.projectFilePath == buildPath("source", "lib.d") && inApp.file == "lib.d");
    assert(out1.projectName is null && out1.fullFilePath == outside && out1.file == "util.d");
    assert(ws.getFileBookmarks(lib("first")) == [inApp] && ws.getFileBookmarks(outside) == [out1, out2]);
    ws.setFileBookmarks(outside, null, [bm(4)]); // the editor's: new objects
    assert(ws.getFileBookmarks(outside).length == 1 && ws.getBookmarks().length == 2);
    // in a package's file: its name and version
    first.setDependencies([dep10]);
    auto inDep = bm(5);
    ws.setFileBookmarks(lib("dep-1.0.0"), item(dep10, "dep-1.0.0"), [inDep]);
    assert(inDep.projectName == "dep" && inDep.dependencyVersion == "1.0.0");
    // saved before #699 with the package's name with its version
    auto old = bm(6);
    old.projectName = "dep-1.0.0";
    old.projectFilePath = buildPath("source", "lib.d");
    ws._settings.setBookmarks(ws._settings.getBookmarks() ~ old);

    // saved and loaded: only the outside one keeps its full path; upgraded: the package's follow it
    inApp.fullFilePath = buildPath(dir, "old", "lib.d");
    ws._settings.updateBookmarks();
    Setting saved = ws._settings.setting.settingByPath("bookmarks", SettingType.ARRAY);
    assert(saved.length == 4 && saved[0].getString("fullFilePath") is null && saved[1].getString("fullFilePath") == outside);
    assert(saved[2].getString("projectName") == "dep" && saved[2].getString("dependencyVersion") == "1.0.0");
    ws._settings.afterLoad();
    first.setDependencies([dep11]);
    EditorBookmark[] loaded = ws.getFileBookmarks(outside);
    assert(loaded.length == 1 && loaded[0].line == 4);
    loaded = ws.getFileBookmarks(lib("first"));
    assert(loaded.length == 1 && loaded[0].line == 2 && loaded[0].fullFilePath == lib("first"));
    loaded = ws.getFileBookmarks(lib("dep-1.1.0"));
    assert(loaded.length == 2 && loaded[0].line == 5 && loaded[1].line == 6);
    assert(loaded[1].projectName == "dep" && loaded[1].dependencyVersion == "1.1.0"); // converted: the version found
    saved = ws._settings.setting.settingByPath("bookmarks", SettingType.ARRAY);
    assert(saved[3].getString("projectName") == "dep" && saved[3].getString("dependencyVersion") == "1.1.0");
    assert(ws.getFileBookmarks(lib("dep-1.0.0")) is null);
}

/// a workspace file that a new workspace replaces is copied first, with its .wssettings file; older copies are kept
/// (#711)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-wsbackup-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(dir);
    string ws = buildPath(dir, "test" ~ WORKSPACE_EXTENSION);
    string wss = ws ~ WORKSPACE_SETTINGS_EXTENSION;
    // nothing to keep: no file, an empty file
    assert(backupWorkspaceFiles(ws) is null);
    std.file.write(ws, "");
    assert(backupWorkspaceFiles(ws) is null && !exists(ws ~ ".bak"));
    // both files
    std.file.write(ws, `{"name": "broken"`);
    std.file.write(wss, `{"breakpoints": 1}`);
    assert(backupWorkspaceFiles(ws) == [ws ~ ".bak", wss ~ ".bak"]);
    assert(readText(ws ~ ".bak") == `{"name": "broken"` && readText(wss ~ ".bak") == `{"breakpoints": 1}`);
    // the next copy gets the next free name, for both files, also when only one of the names is taken
    std.file.write(ws, `{"name": "second"`);
    std.file.remove(wss ~ ".bak");
    assert(backupWorkspaceFiles(ws) == [ws ~ ".bak1", wss ~ ".bak1"]);
    assert(readText(ws ~ ".bak") == `{"name": "broken"` && readText(ws ~ ".bak1") == `{"name": "second"`);
    assert(!exists(wss ~ ".bak"));
    // the settings file alone: not next to an older copy of a workspace file
    std.file.remove(ws);
    std.file.write(wss, `{"breakpoints": 2}`);
    assert(backupWorkspaceFiles(ws) == [wss ~ ".bak2"] && readText(wss ~ ".bak2") == `{"breakpoints": 2}`);
    assert(!exists(wss ~ ".bak"));
    // a copy that can't be made throws
    version (Posix) {
        import std.exception : assertThrown;
        import core.sys.posix.unistd : geteuid;
        if (geteuid() != 0) {
            std.file.write(ws, `{"name": "third"`);
            setAttributes(dir, octal!500);
            scope(exit) setAttributes(dir, octal!700);
            assertThrown!Exception(backupWorkspaceFiles(ws));
        }
    }
}

/// a DUB package breakpoint whose version is no longer used goes to the highest version in use, whatever the order of
/// the projects; also one saved with the versioned name; same labels (path dependencies) by file name (#703)
unittest {
    import std.process : thisProcessID;
    import std.algorithm : canFind, reverse, startsWith;
    string dir = buildPath(tempDir, "dlangide-depchoice-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    string[string] folders = ["first": "first", "second": "second", "dep-1.1.0": buildPath("pkg", "dep-1.1.0"),
            "dep-1.2.0": buildPath("pkg", "dep-1.2.0"), "dep-a": buildPath("a", "dep"), "dep-b": buildPath("b", "dep")];
    foreach (key, folder; folders) {
        mkdirRecurse(buildPath(dir, folder, "source"));
        string name = key.startsWith("dep") ? "dep" : key;
        std.file.write(buildPath(dir, folder, "dub.json"), `{"name": "` ~ name ~ `"}`);
        std.file.write(buildPath(dir, folder, "source", "lib.d"), "void g() {}\n");
    }
    static class TestProject : Project {
        this(Workspace ws, string fname) { super(ws, fname); }
        void setDependencies(Project[] deps) { _dependencies = deps; }
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    TestProject project(string key) {
        auto p = new TestProject(ws, buildPath(dir, folders[key], "dub.json"));
        assert(p.load());
        ws.addProject(p);
        return p;
    }
    Project dependency(string key, string ver) {
        auto d = new Project(ws, buildPath(dir, folders[key], "dub.json"), ver);
        assert(d.load());
        return d;
    }
    string lib(string key) { return buildPath(dir, folders[key], "source", "lib.d"); }
    auto first = project("first"), second = project("second");
    auto dep11 = dependency("dep-1.1.0", "1.1.0"), dep12 = dependency("dep-1.2.0", "1.2.0");
    Breakpoint bp(string projectName, string ver) {
        auto b = new Breakpoint();
        b.line = 1;
        b.projectName = projectName;
        b.dependencyVersion = ver;
        b.projectFilePath = buildPath("source", "lib.d");
        return b;
    }
    // set in 1.0.0, saved with the version; and saved before #700 with the versioned name
    foreach (order; 0 .. 2) {
        foreach (deps; [[dep11, dep12], [dep12, dep11]]) {
            first.setDependencies([deps[0]]);
            second.setDependencies([deps[1]]);
            auto b = bp("dep", "1.0.0"), old = bp("dep-1.0.0", null);
            ws._settings.setBreakpoints([b, old]);
            ws.getBreakpoints();
            assert(b.fullFilePath == lib("dep-1.2.0") && ws.breakpointProjectLabel(b) == "dep 1.2.0");
            assert(old.projectName == "dep" && old.dependencyVersion == "1.2.0" && old.fullFilePath == lib("dep-1.2.0"));
            // its own version still wins
            auto b11 = bp("dep", "1.1.0");
            ws._settings.setBreakpoints([b11]);
            ws.getBreakpoints();
            assert(b11.fullFilePath == lib("dep-1.1.0"));
        }
        ws._projects.reverse();
    }
    // a release before other labels; the same label by file name
    auto pathA = dependency("dep-a", "../dep"), pathB = dependency("dep-b", "../dep");
    foreach (deps; [[pathA, dep11], [dep11, pathA], [pathA, pathB], [pathB, pathA]]) {
        first.setDependencies([deps[0]]);
        second.setDependencies([deps[1]]);
        auto b = bp("dep", "1.0.0");
        ws._settings.setBreakpoints([b]);
        ws.getBreakpoints();
        assert(b.fullFilePath == lib(deps.canFind(dep11) ? "dep-1.1.0" : "dep-a"));
    }
}

/// breakpoints and bookmarks of a project removed from the workspace, or of a DUB package no longer used, are kept
/// without a file (unresolved: greyed in the Breakpoints panel, not given to the debugger) and get it back with their
/// project; those outside the projects keep their full path (#706)
unittest {
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-unresolved-test-" ~ to!string(thisProcessID));
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    foreach (folder; ["first", buildPath("pkg", "dep-1.0.0")]) {
        mkdirRecurse(buildPath(dir, folder, "source"));
        std.file.write(buildPath(dir, folder, "dub.json"), folder == "first" ? `{"name": "first"}`
                : `{"name": "dep", "subPackages": ["./sub/"]}`);
        std.file.write(buildPath(dir, folder, "source", "app.d"), "void main() {}\n");
    }
    // a subpackage: loaded with the package, not listed as a dependency
    mkdirRecurse(buildPath(dir, "pkg", "dep-1.0.0", "sub", "source"));
    std.file.write(buildPath(dir, "pkg", "dep-1.0.0", "sub", "dub.json"), `{"name": "sub"}`);
    std.file.write(buildPath(dir, "pkg", "dep-1.0.0", "sub", "source", "app.d"), "void f() {}\n");
    static class TestProject : Project {
        this(Workspace ws, string fname) { super(ws, fname); }
        void setDependencies(Project[] deps) { _dependencies = deps; }
    }
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto p = new TestProject(ws, buildPath(dir, "first", "dub.json"));
    assert(p.load());
    ws.addProject(p);
    auto dep = new Project(ws, buildPath(dir, "pkg", "dep-1.0.0", "dub.json"), "1.0.0");
    assert(dep.load());
    p.setDependencies([dep]);
    assert(dep.subPackages.length == 1);
    Project sub = dep.subPackages[0];
    string app = buildPath(dir, "first", "source", "app.d"), depApp = buildPath(dir, "pkg", "dep-1.0.0", "source", "app.d");
    string subApp = buildPath(dir, "pkg", "dep-1.0.0", "sub", "source", "app.d");
    string outside = buildPath(dir, "lib", "util.d");
    auto inApp = new Breakpoint(), inDep = new Breakpoint(), out1 = new Breakpoint(), inSub = new Breakpoint();
    inApp.line = inDep.line = out1.line = inSub.line = 1;
    auto mark = new EditorBookmark(), depMark = new EditorBookmark();
    ws.setFileBreakpoints(app, ws.findSourceFileItem(app), [inApp]);
    ws.setFileBreakpoints(depApp, dep.findSourceFileItem(depApp, true), [inDep]);
    ws.setFileBreakpoints(outside, null, [out1]);
    ws.setFileBreakpoints(subApp, sub.findSourceFileItem(subApp, true), [inSub]);
    ws.setFileBookmarks(app, ws.findSourceFileItem(app), [mark]);
    ws.setFileBookmarks(depApp, dep.findSourceFileItem(depApp, true), [depMark]);
    assert(inDep.projectName == "dep" && inDep.dependencyVersion == "1.0.0");
    // the subpackage's: found with its package
    assert(inSub.projectName == "dep:sub" && inSub.dependencyVersion == "1.0.0");
    assert(ws.getBreakpoints().length == 4 && inSub.fullFilePath == subApp);
    assert(ws.getFileBreakpoints(subApp) == [inSub] && ws.breakpointProjectLabel(inSub) == "dep:sub 1.0.0");
    // the package no longer used: its marks lose the file
    p.setDependencies(null);
    assert(ws.getBreakpoints().length == 4 && inDep.fullFilePath is null && inApp.fullFilePath == app);
    assert(inSub.fullFilePath is null);
    assert(ws.getBookmarks().length == 2 && depMark.fullFilePath is null && mark.fullFilePath == app);
    assert(ws.getFileBreakpoints(depApp) is null && ws.getFileBookmarks(depApp) is null);
    // the project removed: the same; an editor of its file (no longer a project item) shows none of them
    assert(ws.removeProject(0) is p);
    assert(ws.getBreakpoints().length == 4 && inApp.fullFilePath is null && out1.fullFilePath == outside);
    assert(ws.getBookmarks().length == 2 && mark.fullFilePath is null);
    assert(ws.getFileBreakpoints(app) is null && ws.getFileBookmarks(app) is null);
    // kept in the settings with their project
    Setting saved = ws._settings.setting.settingByPath("breakpoints", SettingType.ARRAY);
    assert(saved.length == 4 && saved[0].getString("projectName") == "first" && saved[0].getString("fullFilePath") is null);
    // back with their project and package
    ws.addProject(p);
    p.setDependencies([dep]);
    assert(ws.getBreakpoints().length == 4 && inApp.fullFilePath == app && inDep.fullFilePath == depApp);
    assert(inSub.fullFilePath == subApp);
    assert(ws.getBookmarks().length == 2 && mark.fullFilePath == app && depMark.fullFilePath == depApp);
    assert(ws.getFileBreakpoints(app, ws.findSourceFileItem(app)) == [inApp] && ws.getFileBookmarks(depApp) == [depMark]);
    // a deleted file's marks are dropped (the Workspace Explorer's Remove)
    ws.setFileBreakpoints(app, ws.findSourceFileItem(app), null);
    ws.setFileBookmarks(app, ws.findSourceFileItem(app), null);
    assert(ws.getBreakpoints().length == 3 && ws.getBookmarks() == [depMark]);
}

/// a new workspace without a file neither reads nor writes files in the current directory
unittest {
    import std.file : chdir, getcwd, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide_newws_" ~ thisProcessID.to!string);
    mkdirRecurse(buildPath(dir, "current"));
    string before = getcwd();
    scope (exit) {
        chdir(before);
        rmdirRecurse(dir);
    }
    chdir(buildPath(dir, "current"));
    string stray = WORKSPACE_EXTENSION ~ WORKSPACE_SETTINGS_EXTENSION;
    write(buildPath(dir, "dub.json"), `{"name": "app"}`);

    static Workspace create(string dir) {
        auto ws = new Workspace(null);
        auto project = new Project(ws, buildPath(dir, "dub.json"));
        assert(project.load());
        ws.name = "test";
        ws.addProject(project);
        ws.startupProject = project;
        return ws;
    }
    auto ws = create(dir);
    assert(!exists(stray));
    string file = buildPath(dir, "app" ~ WORKSPACE_EXTENSION);
    assert(ws.save(file));
    assert(!exists(stray));
    ws = new Workspace(null);
    assert(ws.load(file) && ws.startupProject && ws.startupProject.name == "app"); // the settings came along

    // left by an older version
    write(stray, `{"buildConfiguration": 1}`);
    assert(create(dir).buildConfiguration == BuildConfiguration.Debug);
}
