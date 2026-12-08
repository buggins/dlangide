module dlangide.workspace.workspace;

import dlangide.workspace.project;
import dlangide.workspace.workspacesettings;
import dlangide.ui.frame;
import dlangui.core.logger;
import dlangui.core.settings;
import std.algorithm : map, equal, endsWith;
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
    Upgrade
}

enum BuildConfiguration {
    Debug,
    Release,
    Unittest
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

/// DlangIDE workspace
class Workspace : WorkspaceItem {
    protected Project[] _projects;
    protected SettingsFile _workspaceFile;
    protected WorkspaceSettings _settings;

    protected IDEFrame _frame;

    this(IDEFrame frame, string fname = WORKSPACE_EXTENSION) {
        super(fname);
        _workspaceFile = new SettingsFile(fname);
        _settings = new WorkspaceSettings(fname ? fname ~ WORKSPACE_SETTINGS_EXTENSION : null);
        _frame = frame;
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

    /// the full paths of breakpoints follow their project: one of the workspace's, else a DUB package (also after
    /// an upgrade moved it); breakpoints without a project keep their saved full path (#690)
    private void updateBreakpointFiles(Breakpoint[] breakpoints) {
        foreach(bp; breakpoints) {
            if (!bp.projectName.length)
                continue;
            Project project = findProjectByName(bp.projectName);
            if (!project)
                project = findDependencyByName(bp.projectName);
            if (project)
                bp.fullFilePath = project.relativeToAbsolutePath(bp.projectFilePath);
        }
    }

    /// a DUB package one of the workspace's projects depends on, by its project name, or null
    private Project findDependencyByName(string name) {
        foreach (Project p; _projects)
            foreach (dep; p.dependencies)
                if (dep.name.toUTF8.equal(name))
                    return dep;
        return null;
    }

    /// true if both full paths name the same file (case-insensitive where file names are)
    private static bool sameFile(string a, string b) {
        import std.path : filenameCmp;
        return a.length && b.length && filenameCmp(buildNormalizedPath(a), buildNormalizedPath(b)) == 0;
    }

    /// true if `bp` is in the file `filename` (full path), whose project item is `file` (null: none)
    private static bool isInFile(Breakpoint bp, string filename, ProjectSourceFile file) {
        if (sameFile(bp.fullFilePath, filename))
            return true;
        // by its project and relative path: also before its DUB package is known (#690)
        return file && bp.projectName.length && bp.projectName == toUTF8(file.project.name)
            && bp.projectFilePath == file.projectFilePath;
    }

    private void updateBookmarkFiles(EditorBookmark[] bookmarks) {
        foreach(bp; bookmarks) {
            Project project = findProjectByName(bp.projectName);
            if (project)
                bp.fullFilePath = project.relativeToAbsolutePath(bp.projectFilePath);
        }
    }

    /// the breakpoints in the file `filename` (full path), whose project item is `file` (null: none, e.g. outside
    /// the workspace's projects) (#690)
    Breakpoint[] getFileBreakpoints(string filename, ProjectSourceFile file = null) {
        Breakpoint[] res;
        foreach (bp; getBreakpoints())
            if (isInFile(bp, filename, file))
                res ~= bp;
        return res;
    }

    /// replaces the breakpoints in the file `filename` (full path), whose project item is `file` (null: none),
    /// with `breakpoints`, e.g. its editor's (#690)
    void setFileBreakpoints(string filename, ProjectSourceFile file, Breakpoint[] breakpoints) {
        import std.algorithm : canFind;
        Breakpoint[] res;
        foreach (bp; getBreakpoints())
            if (!isInFile(bp, filename, file) && !breakpoints.canFind!((a, b) => a is b)(bp))
                res ~= bp;
        // they describe this file, also after Save As gave the editor another one
        foreach (bp; breakpoints) {
            bp.fullFilePath = filename;
            bp.file = baseName(filename);
            bp.projectName = file ? toUTF8(file.project.name) : null;
            bp.projectFilePath = file ? file.projectFilePath : null;
        }
        _settings.setBreakpoints(res ~ breakpoints);
    }

    EditorBookmark[] getSourceFileBookmarks(ProjectSourceFile file) {
        EditorBookmark[] res = _settings.getProjectBookmarks(toUTF8(file.project.name), file.projectFilePath);
        updateBookmarkFiles(res);
        return res;
    }

    void setSourceFileBookmarks(ProjectSourceFile file, EditorBookmark[] bookmarks) {
        _settings.setProjectBookmarks(toUTF8(file.project.name), file.projectFilePath, bookmarks);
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
        updateBreakpointFiles(res);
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
        foreach (Project p; _projects) {
            if (projectName && p.name != projectName)
                continue;
            ProjectSourceFile res = p.findSourceFileItem(filename, fullFileName);
            if (res)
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
        _name = toUTF32(_workspaceFile.setting["name"].str);
        _description = toUTF32(_workspaceFile.setting["description"].str);
        Log.d("workspace name: ", _name);
        Log.d("workspace description: ", _description);
        if (_name.empty()) {
            Log.e("empty workspace name");
            return false;
        }
        auto originalStartupProjectName = _settings.startupProjectName;
        Setting projects = _workspaceFile.setting.objectByPath("projects", true);
        foreach(string key, Setting value; projects) {
            string path = value.str;
            Log.d("project: ", key, " path:", path);
            if (!isAbsolute(path))
                path = buildNormalizedPath(_dir, path); //, "dub.json"
            if (findProjectInWorkspace(path))
                continue;
            Project project = new Project(this, path);
            _projects ~= project;
            project.load();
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
