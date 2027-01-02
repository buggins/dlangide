module dlangide.workspace.project;

import dlangide.workspace.workspace;
import dlangide.workspace.projectsettings;
import dlangui.core.logger;
import dlangui.core.collections;
import dlangui.core.settings;
import std.algorithm;
import std.array : empty;
import std.file;
import std.path;
import std.process;
import std.utf;
import std.ascii : isAlphaNum;
import core.time : Duration, MonoTime, msecs, seconds;

string[] includePath;

/// return true if filename matches rules for workspace file names
bool isProjectFile(in string filename) pure nothrow {
    return filename.baseName.equal("dub.json") || filename.baseName.equal("DUB.JSON") || filename.baseName.equal("package.json") ||
        filename.baseName.equal("dub.sdl") || filename.baseName.equal("DUB.SDL");
}

string toForwardSlashSeparator(in string filename) pure nothrow {
    char[] res;
    foreach(ch; filename) {
        if (ch == '\\')
            res ~= '/';
        else
            res ~= ch;
    }
    return cast(string)res;
}

/// project item
class ProjectItem {
    protected Project _project;
    protected ProjectItem _parent;
    protected string _filename;
    protected dstring _name;

    this(string filename) {
        _filename = buildNormalizedPath(filename);
        _name = toUTF32(baseName(_filename));
    }

    this() {
    }

    @property ProjectItem parent() { return _parent; }

    protected bool _readOnly;
    /// true for files of libraries (DUB packages and the standard library), which are opened read-only (#279)
    @property bool readOnly() {
        // files of DUB packages are read-only, except path dependencies: usually the user's own libraries (#559)
        return _readOnly || (_project && _project.isDependency && !_project.isPathDependency) || (_parent && _parent.readOnly);
    }
    @property void readOnly(bool value) { _readOnly = value; }

    @property Project project() { return _project; }

    @property void project(Project p) { _project = p; }

    @property string filename() { return _filename; }

    @property string directory() {
        import std.path : dirName;
        return _filename.dirName;
    }

    @property dstring name() { return _name; }

    @property string name8() {
        return _name.toUTF8;
    }

    /// returns true if item is folder
    @property const bool isFolder() { return false; }
    /// returns child object count
    @property int childCount() { return 0; }
    /// returns child item by index
    ProjectItem child(int index) { return null; }

    void refresh() {
    }

    ProjectSourceFile findSourceFile(string projectFileName, string fullFileName) {
        if (fullFileName.equal(_filename))
            return cast(ProjectSourceFile)this;
        if (project && projectFileName.equal(project.absoluteToRelativePath(_filename)))
            return cast(ProjectSourceFile)this;
        return null;
    }

    @property bool isDSourceFile() {
        if (isFolder)
            return false;
        return filename.endsWith(".d") || filename.endsWith(".dd") || filename.endsWith(".dd")  || filename.endsWith(".di") || filename.endsWith(".dh") || filename.endsWith(".ddoc");
    }

    @property bool isJsonFile() {
        if (isFolder)
            return false;
        return filename.endsWith(".json") || filename.endsWith(".JSON");
    }

    @property bool isDMLFile() {
        if (isFolder)
            return false;
        return filename.endsWith(".dml") || filename.endsWith(".DML");
    }

    /// an image, shown by the system's program instead of an editor (#348); not SVG and XPM, which are text
    @property bool isImageFile() {
        import std.uni : toLower;
        if (isFolder)
            return false;
        switch (filename.extension.toLower) {
            case ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".ico", ".webp", ".tif", ".tiff":
                return true;
            default:
                return false;
        }
    }

    @property bool isXMLFile() {
        if (isFolder)
            return false;
        return filename.endsWith(".xml") || filename.endsWith(".XML");
    }
}

/// Project folder
class ProjectFolder : ProjectItem {
    protected ObjectList!ProjectItem _children;

    this(string filename) {
        super(filename);
    }

    @property override const bool isFolder() {
        return true;
    }
    @property override int childCount() {
        return _children.count;
    }
    /// returns child item by index
    override ProjectItem child(int index) {
        return _children[index];
    }
    void addChild(ProjectItem item) {
        _children.add(item);
        item._parent = this;
        item._project = _project;
    }
    ProjectItem childByPathName(string path) {
        for (int i = 0; i < _children.count; i++) {
            if (_children[i].filename.equal(path))
                return _children[i];
        }
        return null;
    }
    ProjectItem childByName(dstring s) {
        for (int i = 0; i < _children.count; i++) {
            if (_children[i].name.equal(s))
                return _children[i];
        }
        return null;
    }

    override ProjectSourceFile findSourceFile(string projectFileName, string fullFileName) {
        for (int i = 0; i < _children.count; i++) {
            if (ProjectSourceFile res = _children[i].findSourceFile(projectFileName, fullFileName))
                return res;
        }
        return null;
    }

    bool loadDir(string path) {
        string src = relativeToAbsolutePath(path);
        if (exists(src) && isDir(src)) {
            ProjectFolder existing = cast(ProjectFolder)childByPathName(src);
            if (existing) {
                if (existing.isFolder)
                    existing.loadItems();
                return true;
            }
            auto dir = new ProjectFolder(src);
            addChild(dir);
            Log.d("    added project folder ", src);
            dir.loadItems();
            return true;
        }
        return false;
    }

    bool loadFile(string path) {
        string src = relativeToAbsolutePath(path);
        if (exists(src) && isFile(src)) {
            ProjectItem existing = childByPathName(src);
            if (existing)
                return true;
            auto f = new ProjectSourceFile(src);
            addChild(f);
            Log.d("    added project file ", src);
            return true;
        }
        return false;
    }

    void loadItems() {
        bool[string] loaded;
        string path = _filename;
        if (exists(path) && isFile(path))
            path = dirName(path);
        if (!exists(path) || !isDir(path)) {
            _children.clear(); // the folder was deleted (#486)
            return;
        }
        try {
            foreach(e; dirEntries(path, SpanMode.shallow)) {
                string fn = baseName(e.name);
                if (e.isDir) {
                    loadDir(fn);
                    loaded[fn] = true;
                } else if (e.isFile) {
                    loadFile(fn);
                    loaded[fn] = true;
                }
            }
        } catch (Exception e) { // isDir and isFile throw no FileException
            // swallowed: one folder that can't be read (e.g. a server's cache in views) doesn't keep the project from
            // loading (#348); it shows what is known of it
            Log.w("Cannot read folder ", path, ": ", e.msg);
            sortItems();
            return;
        }
        // removing non-reloaded items
        for (int i = _children.count - 1; i >= 0; i--) {
            if (!(toUTF8(_children[i].name) in loaded)) {
                _children.remove(i);
            }
        }
        sortItems();
    }

    /// predicate for sorting project items
    static bool compareProjectItemsLess(ProjectItem item1, ProjectItem item2) {
        return ((item1.isFolder && !item2.isFolder) || ((item1.isFolder == item2.isFolder) && (item1.name < item2.name)));
    }

    void sortItems() {
        import std.algorithm.sorting : sort;
        sort!compareProjectItemsLess(_children.asArray);
    }

    string relativeToAbsolutePath(string path) {
        if (isAbsolute(path))
            return path;
        string fn = _filename;
        if (exists(fn) && isFile(fn))
            fn = dirName(fn);
        return buildNormalizedPath(fn, path);
    }

    override void refresh() {
        loadItems();
    }
}


/// Project source file
class ProjectSourceFile : ProjectItem {
    this(string filename) {
        super(filename);
    }
    /// file path relative to project directory
    @property string projectFilePath() {
        return project.absoluteToRelativePath(filename);
    }

    void setFilename(string filename) {
        _filename = buildNormalizedPath(filename);
        _name = toUTF32(baseName(_filename));
    }
}

class WorkspaceItem {
    protected string _filename;
    protected string _dir;
    protected dstring _name;
    protected dstring _originalName;
    protected dstring _description;

    /// name from the project file (a dependency's name has its version appended)
    @property dstring originalName() { return _originalName; }

    this(string fname = null) {
        filename = fname;
    }

    /// file name of workspace item
    @property string filename() { return _filename; }

    /// workspace item directory
    @property string dir() { return _dir; }

    /// file name of workspace item
    @property void filename(string fname) {
        if (fname.length > 0) {
            _filename = buildNormalizedPath(fname);
            _dir = dirName(filename);
        } else {
            _filename = null;
            _dir = null;
        }
    }

    /// name
    @property dstring name() { return _name; }

    @property string name8() {
        return _name.toUTF8;
    }

    /// name
    @property void name(dstring s) {  _name = s; }

    /// description
    @property dstring description() { return _description; }
    /// description
    @property void description(dstring s) { _description = s; }

    /// load
    bool load(string fname) {
        // override it
        return false;
    }

    bool save(string fname = null) {
        return false;
    }
}

/// Stores info about project configuration
struct ProjectConfiguration {
    /// name used to build the project
    string name;
    /// type, for libraries one can run tests, for apps - execute them
    Type type;

    /// How to display default configuration in ui
    immutable static string DEFAULT_NAME = "default";
    /// Default project configuration
    immutable static ProjectConfiguration DEFAULT = ProjectConfiguration(DEFAULT_NAME, Type.Default);

    /// Type of configuration
    enum Type {
        Default,
        Executable,
        Library
    }

    private static Type parseType(string s)
    {
        switch(s)
        {
            case "executable": return Type.Executable;
            case "library": return Type.Library;
            case "dynamicLibrary": return Type.Library;
            case "staticLibrary": return Type.Library;
            default: return Type.Default;
        }
    }

    /// parsing from setting file
    static ProjectConfiguration[] load(Setting s)
    {
        ProjectConfiguration[] res;
        Setting configs = s.objectByPath("configurations");
        if(configs is null || configs.type != SettingType.ARRAY) {
            res ~= DEFAULT;
            return res;
        }

        foreach(conf; configs) {
            if(!conf.isObject) continue;
            Type t = Type.Default;
            if(auto typeName = conf.getString("targetType"))
                t = parseType(typeName);
            if (string confName = conf.getString("name")) {
                res ~= ProjectConfiguration(confName, t);
            }
        }
        return res;
    }
}

/// a name as part of a file name: characters not allowed in file names on Windows (and control characters) replaced
/// with '-', e.g. DUB subpackage names `parent:sub` (#634: on NTFS `dlangui:d3d.settings` is a stream of a file
/// `dlangui`; FAT and many network shares refuse it). A Windows device name before the first dot (`nul`, `con.x`:
/// the device, also with an extension) gets a '-' appended (`nul-`, `con-.x`, #679); on all platforms, so a
/// workspace shared between them uses the same names. Names that differ only in these changes map to the same
/// name (`a:b` and `a-b`, `nul` and `nul-`): rare. The result is followed by an extension, so trailing dots and
/// spaces stay (Windows drops them only at the end of a file name).
string fileNamePart(string name) {
    import std.array : appender;
    import std.string : indexOf;
    auto res = appender!(char[]);
    foreach (dchar ch; name)
        res.put(ch < ' ' || `<>:"/\|?*`.indexOf(ch) >= 0 ? '-' : ch);
    char[] s = res.data;
    ptrdiff_t dot = s.indexOf('.');
    size_t baseEnd = dot < 0 ? s.length : cast(size_t)dot;
    if (isWindowsDeviceName(s[0 .. baseEnd]))
        return (s[0 .. baseEnd] ~ "-" ~ s[baseEnd .. $]).idup;
    return s.idup;
}

/// true for a Windows reserved device name (case-insensitive; trailing spaces ignored, as Windows does): CON,
/// PRN, AUX, NUL, CONIN$, CONOUT$, COM0-COM9, LPT0-LPT9, and COM/LPT with a superscript 1-3
bool isWindowsDeviceName(const(char)[] name) pure {
    import std.string : stripRight, toUpper;
    import std.algorithm : canFind;
    string n = name.stripRight(" ").toUpper.idup;
    if (["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].canFind(n))
        return true;
    if (n.length < 4 || (n[0 .. 3] != "COM" && n[0 .. 3] != "LPT"))
        return false;
    string digit = n[3 .. $];
    return (digit.length == 1 && digit[0] >= '0' && digit[0] <= '9') || digit == "\u00B9" || digit == "\u00B2"
        || digit == "\u00B3";
}

/// the project settings from `fileName`, or once from `oldFileName` (the name before #634) if only that file
/// exists; saved to `fileName` with the defaults added
ProjectSettings openProjectSettings(string fileName, string oldFileName) {
    auto res = new ProjectSettings(fileName);
    bool fromOld;
    try {
        fromOld = oldFileName != fileName && !fileName.exists && oldFileName.exists && oldFileName.isFile;
    } catch (Exception e) {
        // a name the file system refuses: no settings of the old name to read
    }
    if (fromOld) {
        res.load(oldFileName);
        res.filename = fileName;
    } else {
        res.load();
    }
    // after load(), which replaces everything: a file saved by an older version doesn't have the newer settings (#852)
    res.updateDefaults();
    res.save();
    return res;
}

/// DLANGIDE D project
class Project : WorkspaceItem {
    import dlangide.workspace.idesettings : IDESettings;
    protected Workspace _workspace;
    protected bool _opened;
    protected ProjectFolder _items;
    protected ProjectSourceFile _mainSourceFile;
    protected SettingsFile _projectFile;
    protected ProjectSettings _settingsFile;
    protected bool _isDependency;
    protected bool _isPathDependency;
    protected bool _isSubproject;
    protected bool _isEmbeddedSubproject;
    protected dstring _baseProjectName;
    protected string _baseProjectFile;
    protected string _dependencyVersion;

    protected string[] _sourcePaths;
    protected ProjectConfiguration[] _configurations;
    protected ProjectConfiguration _projectConfiguration = ProjectConfiguration.DEFAULT;

    @property int projectConfigurationIndex() {
        ProjectConfiguration config = projectConfiguration();
        foreach(i, value; _configurations) {
            if (value.name == config.name)
                return cast(int)i;
        }
        return 0;
    }

    @property ProjectConfiguration projectConfiguration() {
        if (_configurations.length == 0)
            return ProjectConfiguration.DEFAULT;
        string configName = settings.projectConfiguration;
        foreach(config; _configurations) {
            if (configName == config.name)
                return config;
        }
        return _configurations[0];
    }

    @property void projectConfiguration(ProjectConfiguration config) {
        settings.projectConfiguration = config.name;
        settings.save();
    }

    @property void projectConfiguration(string configName) {
        foreach(name, config; _configurations) {
            if (configName == config.name) {
                settings.projectConfiguration = config.name;
                settings.save();
                return;
            }
        }
    }

    this(Workspace ws, string fname = null, string dependencyVersion = null) {
        super(fname);
        _workspace = ws;

        if (_workspace) {
    		foreach(obj; _workspace.includePath.array)
    			includePath ~= obj.str;
        }

        _items = new ProjectFolder(fname.dirName);
        _dependencyVersion = dependencyVersion;
        _isDependency = _dependencyVersion.length > 0;
        _projectFile = new SettingsFile(fname);
    }

    void setBaseProject(Project p) {
        if (p) {
            _isSubproject = true;
            _isDependency = p._isDependency;
            _isPathDependency = p._isPathDependency;
            _baseProjectName = p._originalName;
            _baseProjectFile = p.packageFile;
            _dependencyVersion = p._dependencyVersion;
        } else {
            _isSubproject = false;
        }
    }

    /// a project loaded as a path dependency of another one is also in the workspace itself: with its subpackages, it gets
    /// the name, and reads the dependencies, it would have without the other project
    void becomeWorkspaceProject() {
        if (!_isDependency)
            return;
        _isDependency = false;
        _isPathDependency = false;
        _dependencyVersion = null;
        _name = _packageName;
        loadSelections();
        foreach (p; _subPackages)
            p.becomeWorkspaceProject();
    }

    void setSubprojectJson(Setting s) {
        if (!_projectFile)
            _projectFile = new SettingsFile();
        _isEmbeddedSubproject = true;
        _projectFile.replaceSetting(s.clone);
    }

    @property ProjectSettings settings() {
        if (!_settingsFile)
            _settingsFile = openProjectSettings(settingsFileName, buildNormalizedPath(dir, toUTF8(name) ~ ".settings"));
        return _settingsFile;
    }

    /// `<project dir>/<project name>.settings`, characters not allowed in file names replaced (#634: DUB
    /// subpackages are named `parent:sub`)
    @property string settingsFileName() {
        return buildNormalizedPath(dir, fileNamePart(toUTF8(name)) ~ ".settings");
    }

    @property bool isDependency() { return _isDependency; }
    /// a DUB subpackage
    @property bool isSubproject() { return _isSubproject; }
    /// the project file on disk; `filename` of a subpackage defined in the file of its main package is made up
    /// (`dub.json@sub`)
    @property string packageFile() { return _isEmbeddedSubproject ? _baseProjectFile : _filename; }
    /// the name, without the main package's, of a subpackage defined in the main package's file; null for other projects
    @property string embeddedSubpackageName() { return _isEmbeddedSubproject ? toUTF8(_originalName) : null; }
    /// the name without a dependency's version (`foo`, `base:sub` for `foo-1.2.3`, `base:sub-1.2.3`): the same after
    /// `dub upgrade` changed the version, and the same as a workspace project's name can be; a workspace project's
    /// name (#700)
    @property dstring packageName() { return _isDependency && _packageName.length ? _packageName : name; }
    protected dstring _packageName;
    /// a DUB path dependency (`{"path": "../lib"}`): shown with the DUB packages, but its files are editable (#559)
    @property bool isPathDependency() { return _isPathDependency; }
    /// ditto
    @property void isPathDependency(bool value) { _isPathDependency = value; }
    @property string dependencyVersion() { return _dependencyVersion; }

    /// names of the DUB packages in the "dependencies" of the project file (a sub-package as its package name)
    @property string[] directDependencyNames() {
        return dependencyNames(_projectFile.setting);
    }

    /// ditto, those in its configurations
    @property string[] configurationDependencyNames() {
        return configDependencyNames(_projectFile.setting);
    }

    /// the names of both, as the project file is now (`currentSetting`)
    @property string[] currentDependencyNames() {
        Setting setting = currentSetting;
        return dependencyNames(setting) ~ configDependencyNames(setting);
    }

    /// ditto, of the subpackages in the project file; `inFolders`: how many have a file of their own
    string[] currentSubpackageDependencyNames(out size_t inFolders) {
        string[] res;
        Setting subpackages = currentSetting.objectByPath("subPackages");
        if (subpackages && subpackages.isArray) {
            foreach (i; 0 .. cast(int)subpackages.length) {
                Setting sub = subpackages[i];
                if (sub && sub.isObject)
                    res ~= dependencyNames(sub) ~ configDependencyNames(sub);
                else
                    inFolders++;
            }
        }
        return res;
    }

    private static string[] configDependencyNames(Setting settings) {
        string[] res;
        Setting configs = settings.objectByPath("configurations");
        if (configs && configs.isArray)
            foreach (i; 0 .. cast(int)configs.length)
                if (configs[i] && configs[i].isObject)
                    res ~= dependencyNames(configs[i]);
        return res;
    }

    private static string[] dependencyNames(Setting settings) {
        string[] res;
        Setting deps = settings.objectByPath("dependencies");
        if (deps && deps.isObject) {
            foreach (string key, Setting value; deps) {
                import std.string : indexOf;
                ptrdiff_t colon = key.indexOf(':');
                res ~= colon > 0 ? key[0 .. colon] : key;
            }
        }
        return res;
    }

    /// returns project configurations
    @property const(ProjectConfiguration[]) configurations() const
    {
        return _configurations;
    }

    /// returns project configurations
    @property dstring[] configurationNames() const
    {
        dstring[] res;
        res.assumeSafeAppend;
        foreach(conf; _configurations)
            res ~= conf.name.toUTF32;
        return res;
    }

    /// direct access to project file (json)
    @property SettingsFile content() { return _projectFile; }

    /// name
    override @property dstring name() {
        return super.name();
    }

    /// name
    override @property void name(dstring s) {
        super.name(s);
        _projectFile.setting.setString("name", toUTF8(s));
    }

    /// name
    override @property dstring description() {
        return super.description();
    }

    /// name
    override @property void description(dstring s) {
        super.description(s);
        _projectFile.setting.setString("description", toUTF8(s));
    }

    /// returns project's own source paths
    @property string[] sourcePaths() { return _sourcePaths; }

    protected string[] _stringImportPaths;
    /// the string import folders shown in the tree after the source folders, usually `views` (#348); their files are
    /// read by import("file"): `.d` files there are no modules
    @property string[] stringImportPaths() { return _stringImportPaths; }

    protected string[] _allStringImportPaths;
    /// all string import folders, also those shown as a part of another folder (`source/data`, `views/mail`)
    @property string[] allStringImportPaths() { return _allStringImportPaths; }
    /// returns project's current toolchain import paths
    string[] builderSourcePaths(IDESettings ideSettings) {
        string compilerName = settings.getToolchain(ideSettings);
        if (!compilerName)
            compilerName = "default";
        return compilerImportPathsCache.getImportPathsFor(compilerName);
    }

    /// returns first source folder for project or null if not found
    ProjectFolder firstSourceFolder() {
        for(int i = 0; i < _items.childCount; i++) {
            if (_items.child(i).isFolder)
                return cast(ProjectFolder)_items.child(i);
        }
        return null;
    }

    ProjectSourceFile findSourceFile(string projectFileName, string fullFileName) {
        return _items ? _items.findSourceFile(projectFileName, fullFileName) : null;
    }

    private static void addUnique(ref string[] dst, string[] items) {
        foreach(item; items) {
            if (!canFind(dst, item))
                dst ~= item;
        }
    }
    /// `ideSettings`: null: without the compiler's own ones, which take some ms to find
    @property string[] importPaths(IDESettings ideSettings) {
        string[] res;
        addUnique(res, sourcePaths);
        if (ideSettings)
            addUnique(res, builderSourcePaths(ideSettings));
        foreach(dep; _dependencies) {
            addUnique(res, dep.sourcePaths);
        }
        return res;
    }

    string relativeToAbsolutePath(string path) {
        if (isAbsolute(path))
            return path;
        return buildNormalizedPath(_dir, path);
    }

    string absoluteToRelativePath(string path) {
        if (!isAbsolute(path))
            return path;
        return relativePath(path, _dir);
    }

    @property ProjectSourceFile mainSourceFile() { return _mainSourceFile; }
    @property ProjectFolder items() { return _items; }

    @property Workspace workspace() { return _workspace; }

    @property void workspace(Workspace p) { _workspace = p; }

    @property string defWorkspaceFile() {
        return buildNormalizedPath(_filename.dirName, fileNamePart(toUTF8(name)) ~ WORKSPACE_EXTENSION); // (#634)
    }

    @property bool isExecutable() {
        // TODO: use targetType
        return true;
    }

    /// return executable file name, or null if it's library project or executable is not found
    @property string executableFileName() {
        return executableFileNameOf(projectConfiguration.name);
    }

    /// ditto, for a configuration that needn't be the selected one
    string executableFileNameOf(string configuration) {
        if (!isExecutable)
            return null;
        string exename = targetFile(_projectFile.setting, configuration, toUTF8(packageName));
        version (Windows) {
            exename = exename ~ ".exe";
        }
        return buildNormalizedPath(_filename.dirName, exename);
    }

    /// the program that DUB builds for a configuration, without extension: relative to the package's folder, or absolute.
    /// The configuration's `targetName` and `targetPath` come before those of the package
    private static string targetFile(Setting settings, string configuration, string packageName) {
        import std.array : replace;
        import std.path : buildPath;
        string targetName = settings.getString("targetName", null);
        string targetPath = settings.getString("targetPath", null);
        Setting configs = settings.objectByPath("configurations");
        if (configs && configs.isArray)
            foreach (i; 0 .. cast(int)configs.length)
                if (configs[i] && configs[i].isObject && configs[i].getString("name") == configuration) {
                    targetName = configs[i].getString("targetName", targetName);
                    targetPath = configs[i].getString("targetPath", targetPath);
                    break;
                }
        if (!targetName.length)
            targetName = packageName.replace(":", "_"); // a subpackage
        return buildPath(targetPath, targetName);
    }

    unittest {
        import std.path : buildPath;
        auto settings = new Setting();
        settings.parseJSON(`{"name": "a", "targetName": "main name", "targetPath": "out", "configurations": [{"name": "x",
            "targetName": "other", "targetPath": "bin"}, {"name": "y"}, {"name": "z", "targetName": "last"}]}`);
        assert(targetFile(settings, "x", "a") == buildPath("bin", "other"));
        assert(targetFile(settings, "y", "a") == buildPath("out", "main name"));
        assert(targetFile(settings, "z", "a") == buildPath("out", "last"));
        assert(targetFile(settings, "default", "a") == buildPath("out", "main name"));
        settings = new Setting();
        settings.parseJSON(`{"name": "sub"}`);
        assert(targetFile(settings, "default", "a:sub") == "a_sub");
    }

    /// a program with unit tests, and the folder DUB starts it in
    static struct TestProgram {
        string file; /// null: none
        string dir;
    }

    /// the program that `dub test` has started; `printed`: its path as printed by DUB, relative to the `workingDirectory` of the
    /// configuration it has used. That one isn't printed: it's the first one where the program exists
    TestProgram findTestProgram(string printed) {
        import std.path : absolutePath;
        string base = dir.absolutePath;
        string[] folders = testFolders(_projectFile.setting, base);
        foreach (folder; folders) {
            string file = buildNormalizedPath(folder, printed);
            // the file can be found from a folder that doesn't exist, too: "missing/../a-test"
            if (folder.exists && file.exists && file.isFile)
                return TestProgram(file, folder);
        }
        return TestProgram(buildNormalizedPath(base, printed), base);
    }

    /// the folders `dub test` can start the tests in, in its order: a configuration "unittest" comes first
    private static string[] testFolders(Setting settings, string packageDir) {
        import std.algorithm : all, canFind;
        import std.array : replace;
        string[] res;
        void add(string workingDirectory) {
            string folder = buildNormalizedPath(packageDir, workingDirectory.replace("$PACKAGE_DIR", packageDir));
            if (!res.canFind(folder))
                res ~= folder;
        }
        // DUB doesn't use a configuration whose `platforms` are all other ones
        static bool isUsed(Setting config) {
            Setting platforms = config.objectByPath("platforms");
            return !platforms || !platforms.isArray || !platforms.length || !platforms.strArray.all!(p => isForOtherSystem(p));
        }
        string common = settings.getString("workingDirectory", null);
        Setting configs = settings.objectByPath("configurations");
        if (configs && configs.isArray)
            foreach (unittests; [true, false])
                foreach (i; 0 .. cast(int)configs.length)
                    if (configs[i] && configs[i].isObject && (configs[i].getString("name") == "unittest") == unittests
                            && isUsed(configs[i]))
                        add(configs[i].getString("workingDirectory", common));
        add(common);
        add(null);
        return res;
    }

    unittest {
        import std.path : absolutePath;
        string base = "pkg".absolutePath;
        string[] folders(string json) {
            auto settings = new Setting();
            settings.parseJSON(json);
            return testFolders(settings, base);
        }
        assert(folders(`{"name": "a"}`) == [base]);
        assert(folders(`{"name": "a", "workingDirectory": "run"}`) == [buildNormalizedPath(base, "run"), base]);
        assert(folders(`{"workingDirectory": "$PACKAGE_DIR/run", "configurations": [{"name": "x", "workingDirectory": "x"},
            {"name": "unittest"}]}`) == [buildNormalizedPath(base, "run"), buildNormalizedPath(base, "x"), base]);
        // of another system
        version (Windows)
            enum OTHER = "linux", OWN = "windows-x86_64";
        else
            enum OTHER = "windows", OWN = "posix";
        assert(folders(`{"configurations": [{"name": "o", "platforms": ["` ~ OTHER ~ `"], "workingDirectory": "o"},
            {"name": "x", "platforms": ["` ~ OTHER ~ `", "` ~ OWN ~ `"], "workingDirectory": "x"}]}`)
            == [buildNormalizedPath(base, "x"), base]);
    }

    /// working directory for running and debugging project: from project settings if set
    /// (absolute, or relative to project directory), otherwise project directory
    @property string workingDirectory() {
        string projectDir = _filename.dirName;
        string dir = settings.workingDir;
        if (!dir.length)
            return projectDir;
        return dir.isAbsolute ? buildNormalizedPath(dir) : buildNormalizedPath(projectDir, dir);
    }

    /// commandline parameters for running and debugging project
    @property string runArgs() {
        return settings.runArgs;
    }

    @property bool runInExternalConsole() {
        // TODO
        return settings.runInExternalConsole;
    }

    /// `viewPaths`: the string import folders, shown after the source folders (#348)
    private ProjectFolder findItems(string[] srcPaths, string[] viewPaths) {
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any;
        auto folder = new ProjectFolder(_filename.dirName);
        folder.project = this;
        foreach (path; srcPaths) {
            // one in another source folder is shown there: the tree shows each file once
            if (srcPaths.any!(p => p != path && isInFolder(path, p)) || folder.loadDir(path))
                _sourcePaths ~= path;
        }
        _stringImportPaths = null;
        foreach (path; viewPaths)
            if (folder.loadDir(path))
                _stringImportPaths ~= path;
        return folder;
    }

    void refresh() {
        for (int i = _items._children.count - 1; i >= 0; i--) {
            if (_items._children[i].isFolder)
                _items._children[i].refresh();
        }
    }

    void findMainSourceFile() {
        string n = toUTF8(name);
        string[] mainnames = ["app.d", "main.d", n ~ ".d"];
        foreach(sname; mainnames) {
            _mainSourceFile = findSourceFileItem(buildNormalizedPath(_dir, "src", sname));
            if (_mainSourceFile)
                break;
            _mainSourceFile = findSourceFileItem(buildNormalizedPath(_dir, "source", sname));
            if (_mainSourceFile)
                break;
        }
    }

    /// tries to find source file in project, returns found project source file item, or null if not found
    ProjectSourceFile findSourceFileItem(ProjectItem dir, string filename, bool fullFileName=true) {
        foreach(i; 0 .. dir.childCount) {
            ProjectItem item = dir.child(i);
            if (item.isFolder) {
                ProjectSourceFile res = findSourceFileItem(item, filename, fullFileName);
                if (res)
                    return res;
            } else {
                auto res = cast(ProjectSourceFile)item;
                if(res)
                {
                    if(fullFileName && res.filename.equal(filename))
                        return res;
                    else if (!fullFileName && res.filename.endsWith(filename))
                        return res;
                }
            }
        }
        return null;
    }

    ProjectSourceFile findSourceFileItem(string filename, bool fullFileName=true) {
        return findSourceFileItem(_items, filename, fullFileName);
    }

    /// ditto, only in the string import folders, or only outside them
    ProjectSourceFile findSourceFileItem(string filename, bool fullFileName, bool inStringImports) {
        foreach (i; 0 .. _items.childCount) {
            ProjectItem item = _items.child(i);
            if (_stringImportPaths.canFind(item.filename) != inStringImports)
                continue;
            if (item.isFolder) {
                if (ProjectSourceFile res = findSourceFileItem(item, filename, fullFileName))
                    return res;
            } else if (auto res = cast(ProjectSourceFile)item) {
                if (fullFileName ? res.filename.equal(filename) : res.filename.endsWith(filename))
                    return res;
            }
        }
        return null;
    }

    protected Project[] _subPackages;
    /// the subpackages of the package (`subPackages` of dub.json), loaded with it
    @property Project[] subPackages() { return _subPackages; }

    /// add item to string array ignoring duplicates
    protected static void addUnique(ref string[] list, string item) {
        foreach(s; list)
            if (s == item)
                return;
        list ~= item;
    }

    /// add item to string array ignoring duplicates, also those that differ only in case where the file system ignores it
    protected void addRelativePathIfExists(ref string[] list, string item) {
        import dlangide.tools.d.dcdreferences : sameFile;
        import std.algorithm : any;
        item = relativeToAbsolutePath(item);
        if (item.exists && item.isDir && !list.any!(p => sameFile(p, item)))
            list ~= item;
    }

    /// the source folders of the project: `sourcePaths` of `package_` (the content of dub.json) and its configurations, also those
    /// for one platform (`sourcePaths-posix`, #883), and "src" and "source" if the package has no `sourcePaths` for all
    /// platforms, as DUB does. Those for other systems come last: DCD takes a module from the first folder that has it
    protected string[] findSourcePaths(Setting package_) {
        import std.algorithm : startsWith;
        string[] res;
        string[] others;
        // returns true if there are some for all platforms
        bool addPaths(Setting settings) {
            bool forAll;
            foreach (string key, Setting value; settings) {
                if ((key != "sourcePaths" && !key.startsWith("sourcePaths-")) || !value.isArray)
                    continue;
                forAll |= key == "sourcePaths";
                foreach (path; value.strArray)
                    addRelativePathIfExists(isForOtherSystem(key) ? others : res, buildNormalizedPath(path));
            }
            return forAll;
        }
        void addDefaults() {
            addRelativePathIfExists(res, "src");
            addRelativePathIfExists(res, "source");
        }
        immutable bool forAll = addPaths(package_);
        if (Setting configs = package_.objectByPath("configurations"))
            foreach (i; 0 .. configs.length)
                if (configs[i] && configs[i].isObject)
                    addPaths(configs[i]);
        // also if none of the folders exists: more useful than an empty tree
        if (!forAll || !(res.length + others.length))
            addDefaults();
        foreach (path; others)
            addRelativePathIfExists(res, path);
        return res;
    }

    /// `key` of a dub.json is only for another operating system than this one: "sourcePaths-windows-x86_64" on Linux
    private static bool isForOtherSystem(string key) {
        import std.algorithm : canFind, splitter;
        version (Windows)
            static immutable string[] own = ["windows"];
        else version (OSX)
            static immutable string[] own = ["posix", "osx", "darwin"];
        else version (linux)
            static immutable string[] own = ["posix", "linux"];
        else
            static immutable string[] own = ["posix", "freebsd", "netbsd", "openbsd", "dragonfly", "solaris"];
        static immutable string[] systems = ["windows", "posix", "linux", "osx", "darwin", "freebsd", "netbsd", "openbsd", "dragonfly", "solaris"];
        foreach (part; key.splitter('-'))
            if (systems.canFind(part) && !own.canFind(part))
                return true;
        return false;
    }

    /// the string import folders of the project (#348: templates of vibe.d, resources of dlangui): `stringImportPaths` of
    /// `package_` (the content of dub.json) and its configurations, and "views" if the package itself sets none, as DUB does.
    /// They are no source folders: not in `sourcePaths`. Not those that are, hold or are in one of `sourcePaths`, or in
    /// another string import folder: the tree shows each file once
    protected string[] findStringImportPaths(Setting package_, const(string)[] sourcePaths) {
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any, filter;
        import std.array : array;
        string[] found = _allStringImportPaths = findAllStringImportPaths(package_);
        found = found.filter!(path => !isInFolder(_dir, path)
                && !sourcePaths.any!(p => isInFolder(path, p) || isInFolder(p, path))).array;
        return found.filter!(path => !found.any!(p => p != path && isInFolder(path, p))).array;
    }

    /// ditto, all of them
    private string[] findAllStringImportPaths(Setting package_) {
        import std.algorithm : startsWith;
        string[] found;
        void addPaths(Setting settings) {
            foreach (string key, Setting value; settings)
                if ((key == "stringImportPaths" || key.startsWith("stringImportPaths-")) && value.isArray)
                    foreach (path; value.strArray)
                        addRelativePathIfExists(found, buildNormalizedPath(path));
        }
        addPaths(package_);
        if (!package_.getStringArray("stringImportPaths").length)
            addRelativePathIfExists(found, "views");
        if (Setting configs = package_.objectByPath("configurations"))
            foreach (i; 0 .. configs.length)
                if (configs[i] && configs[i].isObject)
                    addPaths(configs[i]);
        return found;
    }

    /// the source folders as the project file names them now: it can have changed since it was loaded.
    /// `isFragment`: true for the (normalized) name of a D file that is only read by `import("...")`
    string[] currentSourcePaths(out bool delegate(string file) isFragment) {
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any, filter, startsWith;
        import std.array : array;
        Setting package_ = currentSetting;
        string[] sources = findSourcePaths(package_);
        string[] views = findAllStringImportPaths(package_).filter!(v => !sources.any!(s => isInFolder(s, v))).array;
        string[] excluded;
        void addExcluded(Setting settings) {
            foreach (string key, Setting value; settings)
                if ((key == "excludedSourceFiles" || key.startsWith("excludedSourceFiles-")) && value.isArray)
                    foreach (pattern; value.strArray)
                        excluded ~= buildNormalizedPath(pattern);
        }
        addExcluded(package_);
        if (Setting configs = package_.objectByPath("configurations"))
            foreach (i; 0 .. configs.length)
                if (configs[i] && configs[i].isObject)
                    addExcluded(configs[i]);
        // DUB compiles the files in string import folders, too, if they are in a source folder and not excluded
        isFragment = (string file) => views.any!(v => isInFolder(file, v))
            && excluded.any!(pattern => globMatch(isAbsolute(pattern) ? file : relativePath(file, _dir), pattern));
        return sources;
    }

    /// the source folders of the package and its subpackages as their project files name them now, and the D files that are named one
    /// by one (`sourceFiles`), also of a package without a source folder, as arsd-official
    void allSources(out string[] folders, out string[] files) {
        import std.algorithm : canFind;
        string[] allFolders, allFiles;
        void add(Project p) {
            bool delegate(string) isFragment;
            foreach (path; p._isDependency && !p._isPathDependency ? p.sourcePaths : p.currentSourcePaths(isFragment))
                if (!allFolders.canFind(path))
                    allFolders ~= path;
            foreach (file; p.namedSourceFiles)
                if (!allFiles.canFind(file))
                    allFiles ~= file;
            foreach (sub; p._subPackages)
                add(sub);
        }
        add(this);
        folders = allFolders;
        files = allFiles;
    }

    /// the D files in `sourceFiles` of the package and its configurations, those that exist
    private string[] namedSourceFiles() {
        import std.algorithm : canFind, endsWith, startsWith;
        string[] res;
        void addFiles(Setting settings) {
            foreach (string key, Setting value; settings)
                if ((key == "sourceFiles" || key.startsWith("sourceFiles-")) && value.isArray)
                    foreach (name; value.strArray) {
                        string file = buildNormalizedPath(_dir, name);
                        if ((file.endsWith(".d") || file.endsWith(".di")) && !res.canFind(file) && file.exists && file.isFile)
                            res ~= file;
                    }
        }
        Setting package_ = currentSetting;
        addFiles(package_);
        if (Setting configs = package_.objectByPath("configurations"))
            foreach (i; 0 .. configs.length)
                if (configs[i] && configs[i].isObject)
                    addFiles(configs[i]);
        return res;
    }

    void processSubpackages() {
        import dlangui.core.files;
        _subPackages.length = 0;
        Setting subPackages = _projectFile.setting.settingByPath("subPackages", SettingType.ARRAY, false);
        if (subPackages) {
            string p = _projectFile.filename.dirName;
            for(int i = 0; i < subPackages.length; i++) {
                Setting sp = subPackages[i];
                if (sp.isString) {
                    // string
                    string path = convertPathDelimiters(sp.str);
                    string relative = relativePath(path, p);
                    path = buildNormalizedPath(absolutePath(relative, p));
                    //Log.d("Subproject path: ", path);
                    string fn = DubPackageFinder.findPackageFile(path);
                    //Log.d("Subproject file: ", fn);
                    Project prj = new Project(_workspace, fn);
                    prj.setBaseProject(this);
                    if (prj.load()) {
                        Log.d("Loaded subpackage from file: ", fn);
                        _subPackages ~= prj;
                        if (_workspace)
                            _workspace.addDependencyProject(prj);
                    } else {
                        Log.w("Failed to load subpackage from file: ", fn);
                    }
                } else if (sp.isObject) {
                    // object - file inside base project dub.json
                    Log.d("Subpackage is JSON object");
                    string subname = sp.getString("name");
                    if (subname) {
                        Project prj = new Project(_workspace, _filename ~ "@" ~ subname);
                        prj.setBaseProject(this);
                        prj.setSubprojectJson(sp);
                        bool res = prj.processLoadedProject();
                        if (res) {
                            Log.d("Added embedded subpackage ", subname);
                            _subPackages ~= prj;
                            if (_workspace)
                                _workspace.addDependencyProject(prj);
                        } else {
                            Log.w("Error while processing embedded subpackage");
                        }
                    }
                }
            }
        }
    }

    /// parse data from _projectFile after loading
    bool processLoadedProject() {
        //
        _mainSourceFile = null;
        try {
            _name = toUTF32(_projectFile.setting.getString("name"));
            _originalName = _name;
            if (_baseProjectName) {
                _name = _baseProjectName ~ ":" ~ _name;
            }
            _packageName = _name; // (#700)
            if (_isDependency) {
                _name ~= "-"d;
                _name ~= toUTF32(_dependencyVersion.startsWith("~") ? _dependencyVersion[1..$] : _dependencyVersion);
            }
            _description = toUTF32(_projectFile.setting.getString("description"));
            Log.d("  project name: ", _name);
            Log.d("  project description: ", _description);

            processSubpackages();

            string[] srcPaths = findSourcePaths(_projectFile.setting);
            _sourcePaths = null;
            _items = findItems(srcPaths, findStringImportPaths(_projectFile.setting, srcPaths));
            findMainSourceFile();

            Log.i("Project source paths: ", sourcePaths);
            //Log.i("Builder source paths: ", builderSourcePaths(_settings));
            if (!_isDependency)
                loadSelections();

            _configurations = ProjectConfiguration.load(_projectFile.setting);
            Log.i("Project configurations: ", _configurations);


        } catch (Exception e) {
            Log.e("Cannot read project file", e);
            return false;
        }
        _items.loadFile(filename);
        return true;
    }

    override bool load(string fname = null) {
        if (!_projectFile)
            _projectFile = new SettingsFile();
        if (fname.length > 0)
            filename = fname;
        if (!_projectFile.load(_filename)) {
            Log.e("failed to load project from file ", _filename);
            return false;
        }
        Log.d("Reading project from file ", _filename);
        return processLoadedProject();

    }

    /// reads the configurations from the project file again; true if they changed. A file that can't be read, e.g. while it is
    /// written, changes nothing
    bool reloadConfigurations() {
        Setting setting = readSetting();
        if (!setting)
            return false;
        ProjectConfiguration[] configurations = ProjectConfiguration.load(setting);
        if (configurations == _configurations)
            return false;
        _configurations = configurations;
        return true;
    }

    /// what the project file says now: it can have changed since it was loaded. If it can't be read, as it was then
    @property Setting currentSetting() {
        Setting res = !_isDependency || _isPathDependency ? readSetting() : null; // DUB's packages don't change
        return res ? res : _projectFile.setting;
    }

    /// reads the project file again; null if that fails
    private Setting readSetting() {
        auto file = new SettingsFile();
        // without its name it isn't complete: the beginning of a dub.sdl is valid, too
        if (!file.load(packageFile) || !file.setting.getString("name").length)
            return null;
        Setting setting = file.setting;
        if (_isEmbeddedSubproject) {
            setting = null;
            Setting subpackages = file.setting.objectByPath("subPackages");
            if (subpackages && subpackages.isArray)
                foreach (i; 0 .. cast(int)subpackages.length)
                    if (subpackages[i] && subpackages[i].isObject && subpackages[i].getString("name") == embeddedSubpackageName)
                        setting = subpackages[i];
        }
        return setting;
    }

    override bool save(string fname = null) {
        if (_isEmbeddedSubproject)
            return false;
        if (fname !is null)
            filename = fname;
        assert(filename !is null);
        return _projectFile.save(filename, true);
    }

    protected Project[] _dependencies;
    @property Project[] dependencies() { return _dependencies; }

    Project findDependencyProject(string filename) {
        foreach(dep; _dependencies) {
            if (dep.filename.equal(filename))
                return dep;
        }
        return null;
    }

    bool loadSelections() {
        Project[] newdeps;
        _dependencies.length = 0;
        auto finder = new DubPackageFinder(_dir);
        scope(exit) destroy(finder);
        SettingsFile selectionsFile = new SettingsFile(buildNormalizedPath(_dir, "dub.selections.json"));
        if (!selectionsFile.load()) {
            _dependencies = newdeps;
            return false;
        }
        Setting versions = selectionsFile.setting.objectByPath("versions");
        if (!versions || !versions.isObject) {
            _dependencies = newdeps;
            return false;
        }
        foreach(string packageName, ref Setting selection; versions) {
            string packageVersion;
            bool isPath;
            string fn = findSelectedPackage(finder, _dir, packageName, selection, packageVersion, isPath);
            Log.d("dependency ", packageName, " ", packageVersion, " : ", fn ? fn : "NOT FOUND");
            if (fn) {
                Project p = findDependencyProject(fn);
                if (!p && _workspace)
                    p = _workspace.findProjectInWorkspace(fn); // e.g. a path dependency that is a workspace project
                if (p) {
                    Log.d("Found existing dependency project ", fn);
                    newdeps ~= p;
                    continue;
                }
                p = new Project(_workspace, fn, dependencyVersionLabel(packageVersion));
                p.isPathDependency = isPath;
                if (p.load()) {
                    newdeps ~= p;
                    if (_workspace)
                        _workspace.addDependencyProject(p);
                } else {
                    Log.e("cannot load dependency package ", packageName, " ", packageVersion, " from file ", fn);
                    destroy(p);
                }
            }
        }
        _dependencies = newdeps;
        return true;
    }
}

/// the folders of the path dependencies that a package file names, and of those that these packages name: also before DUB has
/// written dub.selections.json. `packageFile` can be missing
string[] pathDependencyFolders(string packageFile) {
    import std.algorithm : canFind;
    string[] res;
    void addPackage(string fileName) {
        auto file = new SettingsFile();
        if (!fileName || !file.load(fileName))
            return;
        void addDependencies(Setting settings) {
            Setting dependencies = settings.objectByPath("dependencies");
            if (dependencies && dependencies.isObject)
                foreach (string name, Setting value; dependencies) {
                    string path = value.isObject ? value.getString("path") : null;
                    if (!path.length)
                        continue;
                    path = buildNormalizedPath(fileName.absolutePath.dirName, path);
                    if (res.canFind(path))
                        continue;
                    res ~= path;
                    addPackage(DubPackageFinder.findPackageFile(path));
                }
            foreach (key; ["configurations", "subPackages"]) {
                Setting list = settings.objectByPath(key);
                if (list && list.isArray)
                    foreach (i; 0 .. cast(int)list.length)
                        if (list[i] && list[i].isObject)
                            addDependencies(list[i]);
            }
        }
        addDependencies(file.setting);
    }
    addPackage(packageFile);
    return res;
}

unittest {
    import std.conv : to;
    import std.path : buildPath;
    string root = buildNormalizedPath(tempDir, "dlangide-path-dependencies-" ~ to!string(thisProcessID));
    scope(exit) if (root.exists) rmdirRecurse(root);
    foreach (name, json; ["app": `{"name": "app", "dependencies": {"a": {"path": "../a"}, "b": "~>1.0", "c": {"version": "1.0"}},
            "configurations": [{"name": "x", "dependencies": {"d": {"path": "../missing"}}}],
            "subPackages": ["./sub", {"name": "s", "dependencies": {"e": {"path": "e"}}}]}`,
            "a": `{"name": "a", "dependencies": {"app": {"path": "../app"}, "f": {"path": "../f/"}}}`, "f": `{"name": "f"}`]) {
        mkdirRecurse(buildPath(root, name));
        std.file.write(buildPath(root, name, "dub.json"), json);
    }
    import std.algorithm : sort;
    import std.array : array;
    assert(pathDependencyFolders(buildPath(root, "app", "dub.json")).sort.array
        == [buildPath(root, "a"), buildPath(root, "app"), buildPath(root, "app", "e"), buildPath(root, "f"), buildPath(root, "missing")]);
    assert(!pathDependencyFolders(buildPath(root, "none.json")).length && !pathDependencyFolders(null).length);
}

/**
    Package file of an entry of the "versions" object of dub.selections.json (#559), null if not found:
    $(UL
        $(LI `"name": "1.2.3"`: a package from the registry, in the DUB package cache)
        $(LI `"name": {"path": "../lib"}`: a path dependency, relative to the project directory)
        $(LI `"name": {"repository": "git+https://...", "version": "<commit>"}`: a repository dependency,
            checked out into the DUB package cache under its version)
    )
    packageVersion is set to the version of the dependency, or the path as written; isPath is set for a path dependency.
*/
string findSelectedPackage(DubPackageFinder finder, string projectDir, string packageName, Setting selection,
        out string packageVersion, out bool isPath) {
    if (selection.isString) {
        packageVersion = selection.str;
        return packageVersion.length ? finder.findPackage(packageName, packageVersion) : null;
    }
    if (!selection.isObject)
        return null;
    string path = selection.getString("path");
    if (path.length) {
        packageVersion = path;
        isPath = true;
        string dir = isAbsolute(path) ? path : buildNormalizedPath(projectDir, path);
        return dir.exists && dir.isDir ? DubPackageFinder.findPackageFile(absolutePath(dir)) : null;
    }
    packageVersion = selection.getString("version");
    return packageVersion.length ? finder.findPackage(packageName, packageVersion) : null;
}

/// version of a dependency as shown (#559): a commit hash of a repository dependency is shortened to 8 characters
string dependencyVersionLabel(string packageVersion) pure {
    import std.ascii : isHexDigit;
    if (packageVersion.length == 40 && packageVersion.all!isHexDigit)
        return packageVersion[0 .. 8];
    return packageVersion;
}

unittest {
    assert(dependencyVersionLabel("3164e4f22e9b6e718e15799178bbc2f88751bf7e") == "3164e4f2");
    assert(dependencyVersionLabel("1.2.3") == "1.2.3");
    assert(dependencyVersionLabel("~master") == "~master");
    assert(dependencyVersionLabel("../mylib") == "../mylib");
    // not a full commit hash
    assert(dependencyVersionLabel("3164e4f2") == "3164e4f2");
}

/// orders version labels of dependencies (#703): versions of releases by SemVer precedence (1.10.0 after 1.9.0,
/// 1.0.0-beta.2 before 1.0.0, build metadata ignored) come after all other labels (branches like `~master`, commit
/// hashes, paths), which are ordered as text; returns < 0, 0 or > 0
int compareDependencyVersions(string a, string b) pure @safe {
    import std.ascii : isDigit;
    import std.array : split;
    static int cmpNumbers(string x, string y) { // digits only, without a limit on their count
        x = x.stripLeft('0');
        y = y.stripLeft('0');
        if (x.length != y.length)
            return x.length < y.length ? -1 : 1;
        return cmp(x, y);
    }
    // MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]
    static bool parse(string v, out string[] numbers, out string[] pre) {
        auto plus = v.countUntil('+');
        if (plus >= 0)
            v = v[0 .. plus];
        auto dash = v.countUntil('-');
        numbers = (dash >= 0 ? v[0 .. dash] : v).split('.');
        if (numbers.length != 3 || !numbers.all!(n => n.length && n.all!isDigit))
            return false;
        if (dash >= 0) {
            pre = v[dash + 1 .. $].split('.');
            if (!pre.length || pre.any!(id => !id.length))
                return false;
        }
        return true;
    }
    string[] na, nb, pa, pb;
    bool sa = parse(a, na, pa), sb = parse(b, nb, pb);
    if (sa != sb)
        return sa ? 1 : -1;
    if (!sa)
        return cmp(a, b);
    foreach (i; 0 .. 3)
        if (int c = cmpNumbers(na[i], nb[i]))
            return c;
    if (!pa.length || !pb.length) // a release after its pre-releases
        return pa.length == pb.length ? 0 : (pa.length ? -1 : 1);
    foreach (i; 0 .. min(pa.length, pb.length)) {
        bool da = pa[i].all!isDigit, db = pb[i].all!isDigit;
        int c = da && db ? cmpNumbers(pa[i], pb[i]) : da != db ? (da ? -1 : 1) : cmp(pa[i], pb[i]);
        if (c)
            return c;
    }
    return pa.length == pb.length ? 0 : (pa.length < pb.length ? -1 : 1);
}

unittest {
    int c(string x, string y) { // also checks the order the other way round
        int r = compareDependencyVersions(x, y);
        int back = compareDependencyVersions(y, x);
        assert((r > 0) == (back < 0) && (r == 0) == (back == 0));
        return r;
    }
    assert(c("1.10.0", "1.9.0") > 0 && c("2.0.0", "1.99.99") > 0 && c("1.0.1", "1.0.0") > 0);
    assert(c("1.2.3", "1.2.3") == 0 && c("1.2.3+build.5", "1.2.3") == 0);
    // pre-releases: before the release; numeric identifiers before others and by value; more identifiers after
    assert(c("1.0.0", "1.0.0-rc.1") > 0 && c("1.0.0-beta.11", "1.0.0-beta.2") > 0);
    assert(c("1.0.0-beta", "1.0.0-alpha.1") > 0 && c("1.0.0-alpha.beta", "1.0.0-alpha.1") > 0);
    assert(c("1.0.0-alpha.1", "1.0.0-alpha") > 0 && c("1.0.0-rc.1", "1.0.0-beta.11") > 0);
    // numbers longer than any integer type
    assert(c("1.0.123456789012345678901234567890", "1.0.99999999999999999999999999999") > 0);
    // other labels: before releases, by text
    assert(c("0.0.1", "~master") > 0 && c("0.0.1", "3164e4f2") > 0 && c("0.0.1", "../mylib") > 0);
    assert(c("~master", "~develop") > 0 && c("1.2", "1.10") > 0 && c("1.0.0-a..b", "1.0.0-") > 0);
    assert(c("1.0.0-", "0.0.1") < 0 && c("", "~master") < 0);
}

class DubPackageFinder {
    /// directories with DUB packages, in search order: project local, user, system
    string[] packageDirs;

    /// projectDir: if not null, <projectDir>/.dub/packages is searched first
    this(string projectDir = null) {
        if (projectDir.length)
            packageDirs ~= buildNormalizedPath(projectDir, ".dub", "packages");
        // user packages: $DUB_HOME/packages or $DPATH/dub/packages override the default location
        string dubHome = environment.get("DUB_HOME");
        if (!dubHome.length && environment.get("DPATH").length)
            dubHome = buildNormalizedPath(environment.get("DPATH"), "dub");
        if (dubHome.length) {
            packageDirs ~= buildNormalizedPath(dubHome, "packages");
        } else {
            version(Windows) {
                // dub >= 1.31 uses %LOCALAPPDATA%, older versions used %APPDATA%
                if (environment.get("LOCALAPPDATA").length)
                    packageDirs ~= buildNormalizedPath(environment.get("LOCALAPPDATA"), "dub", "packages");
                packageDirs ~= buildNormalizedPath(environment.get("APPDATA"), "dub", "packages");
            } else version(Posix) {
                packageDirs ~= buildNormalizedPath(environment.get("HOME"), ".dub", "packages");
            }
        }
        version(Windows) {
            packageDirs ~= buildNormalizedPath(environment.get("ProgramData"), "dub", "packages");
        } else version(Posix) {
            packageDirs ~= "/var/lib/dub/packages";
        }
        foreach (ref dir; packageDirs)
            dir = absolutePath(dir);
    }

    /// find package file (dub.json, package.json) in specified dir; returns absoulute path to found file or null if not found
    static string findPackageFile(string pathName) {
        string fn = buildNormalizedPath(pathName, "dub.json");
        if (fn.exists && fn.isFile)
            return fn;
        fn = buildNormalizedPath(pathName, "dub.sdl");
        if (fn.exists && fn.isFile)
            return fn;
        fn = buildNormalizedPath(pathName, "package.json");
        if (fn.exists && fn.isFile)
            return fn;
        return null;
    }

    /// find package in one packages directory; returns package file name or null
    static string findPackage(string packageDir, string packageName, string packageVersion) {
        // dub >= 1.31: <packages>/<name>/<version>/<name>/ (branch versions keep the '~', e.g. ~master)
        string fn = findPackageDir(buildNormalizedPath(packageDir, packageName, packageVersion, packageName));
        if (fn)
            return fn;
        // older dub: <packages>/<name>-<version>/ or <packages>/<name>-<version>/<name>/
        string fullName = packageVersion.startsWith("~") ? packageName ~ "-" ~ packageVersion[1..$] : packageName ~ "-" ~ packageVersion;
        string pathName = buildNormalizedPath(packageDir, fullName);
        fn = findPackageDir(pathName);
        if (fn)
            return fn;
        return findPackageDir(buildNormalizedPath(pathName, packageName));
    }

    /// find package file in a directory if it exists
    private static string findPackageDir(string pathName) {
        pathName = absolutePath(pathName);
        if (pathName.exists && pathName.isDir)
            return findPackageFile(pathName);
        return null;
    }

    /// the versions of a package that are downloaded, the newest one first; branches like `~master` after them
    string[] downloadedVersions(string packageName) {
        import std.algorithm : canFind, sort;
        string[] res;
        void add(string packageVersion) {
            import dlangide.workspace.selections : isSelectableVersion;
            // the commit of a repository isn't one; `foo-2-1.0.0` is a version of `foo-2`, not of `foo`
            if (isSelectableVersion(packageVersion) && !res.canFind(packageVersion) && findPackage(packageName, packageVersion))
                res ~= packageVersion;
        }
        foreach (dir; packageDirs) {
            // dub >= 1.31: <packages>/<name>/<version>/, older: <packages>/<name>-<version>/
            string versions = buildNormalizedPath(dir, packageName);
            try {
                if (versions.exists && versions.isDir)
                    foreach (DirEntry e; dirEntries(versions, SpanMode.shallow))
                        add(e.name.baseName);
                if (dir.exists && dir.isDir)
                    foreach (DirEntry e; dirEntries(dir, SpanMode.shallow))
                        if (e.name.baseName.startsWith(packageName ~ "-")) {
                            string label = e.name.baseName[packageName.length + 1 .. $];
                            add(label);
                        }
            } catch (Exception e) { // no access: the versions in the other folders
                Log.w("Cannot list the packages in ", dir, ": ", e.msg);
            }
        }
        sort!((a, b) => compareDependencyVersions(a, b) > 0)(res);
        return res;
    }

    /// find package in all package directories; returns package file name or null
    string findPackage(string packageName, string packageVersion) {
        foreach (dir; packageDirs) {
            string res = findPackage(dir, packageName, packageVersion);
            if (res)
                return res;
        }
        return null;
    }
}

unittest {
    import std.conv : to;
    string root = buildNormalizedPath(tempDir, "dlangide-dubfinder-test-" ~ to!string(thisProcessID));
    void addPackage(string dir, string file) {
        mkdirRecurse(buildNormalizedPath(root, dir));
        std.file.write(buildNormalizedPath(root, dir, file), "{}");
    }
    scope(exit) if (root.exists) rmdirRecurse(root);
    addPackage("new/dlangui/0.11.0/dlangui", "dub.json");    // dub >= 1.31
    addPackage("new/dcd/~master/dcd", "dub.sdl");             // branch version
    addPackage("old/inilike-1.2.3", "dub.json");              // old flat layout
    addPackage("old/x11-1.0.21/x11", "package.json");         // old layout with subdirectory
    addPackage("old/x11-master/x11", "dub.json");             // old branch layout
    string p(string s) { return buildNormalizedPath(root, s); }
    assert(DubPackageFinder.findPackage(p("new"), "dlangui", "0.11.0") == p("new/dlangui/0.11.0/dlangui/dub.json"));
    assert(DubPackageFinder.findPackage(p("new"), "dcd", "~master") == p("new/dcd/~master/dcd/dub.sdl"));
    assert(DubPackageFinder.findPackage(p("old"), "inilike", "1.2.3") == p("old/inilike-1.2.3/dub.json"));
    assert(DubPackageFinder.findPackage(p("old"), "x11", "1.0.21") == p("old/x11-1.0.21/x11/package.json"));
    assert(DubPackageFinder.findPackage(p("old"), "x11", "~master") == p("old/x11-master/x11/dub.json"));
    assert(DubPackageFinder.findPackage(p("new"), "dlangui", "0.10.8") is null);
    assert(DubPackageFinder.findPackage(p("missing"), "dlangui", "0.11.0") is null);
    // search order: the first directory that has the package wins
    auto finder = new DubPackageFinder;
    finder.packageDirs = [p("missing"), p("old"), p("new")];
    assert(finder.findPackage("dlangui", "0.11.0") == p("new/dlangui/0.11.0/dlangui/dub.json"));
    assert(finder.findPackage("x11", "1.0.21") == p("old/x11-1.0.21/x11/package.json"));
    // downloaded versions
    addPackage("new/dlangui/0.9.0/dlangui", "dub.json");
    addPackage("new/dlangui/~master/dlangui", "dub.json");
    addPackage("old/dlangui-0.10.1", "dub.json");
    addPackage("old/dlangui-0.11.0", "dub.json");
    addPackage("old/dlangui-extra-1.0.0", "dub.json");
    addPackage("old/dlangui-2-1.0.0", "dub.json");
    addPackage("new/dlangui/49dfb2bf0c25a9d3176088b1b0c333f95e8c1b41/dlangui", "dub.json");
    mkdirRecurse(p("new/dlangui/0.12.0")); // not complete
    assert(finder.downloadedVersions("dlangui") == ["0.11.0", "0.10.1", "0.9.0", "~master"]);
    assert(finder.downloadedVersions("nothing") is null);
}

// entries of dub.selections.json: registry versions, path and repository dependencies (#559)
unittest {
    import std.array : replace;
    import std.conv : to;
    string root = buildNormalizedPath(tempDir, "dlangide-selections-test-" ~ to!string(thisProcessID));
    scope(exit) if (root.exists) rmdirRecurse(root);
    string p(string s) { return buildNormalizedPath(root, s); }
    void addPackage(string dir, string file) {
        mkdirRecurse(p(dir));
        std.file.write(buildNormalizedPath(p(dir), file), "{}");
    }
    addPackage("app", "dub.json");
    addPackage("mylib", "dub.sdl");                                       // path dependency next to the project
    addPackage("libs/other", "dub.json");                                 // path dependency, absolute path
    addPackage("cache/inilike/1.2.3/inilike", "dub.json");               // registry package
    addPackage("cache/dlangui/d88b9d715443b0fb00527a82eee7a79105d770d6/dlangui", "dub.json"); // repository
    auto finder = new DubPackageFinder;
    finder.packageDirs = [p("cache")];
    Setting versions = new Setting();
    versions.parseJSON(`{"inilike": "1.2.3", "mylib": {"path": "../mylib"}, "other": {"path": "` ~ p("libs/other").replace("\\", "/") ~ `"},
        "dlangui": {"repository": "git+https://github.com/buggins/dlangui.git", "version": "d88b9d715443b0fb00527a82eee7a79105d770d6"},
        "missinglib": {"path": "../missing"}, "missingpkg": "0.1.0", "empty": {}}`);
    string ver;
    bool isPath;
    assert(findSelectedPackage(finder, p("app"), "inilike", versions["inilike"], ver, isPath) == p("cache/inilike/1.2.3/inilike/dub.json"));
    assert(ver == "1.2.3" && !isPath);
    assert(findSelectedPackage(finder, p("app"), "mylib", versions["mylib"], ver, isPath) == p("mylib/dub.sdl"));
    assert(ver == "../mylib" && isPath);
    assert(findSelectedPackage(finder, p("app"), "other", versions["other"], ver, isPath) == p("libs/other/dub.json"));
    assert(isPath);
    assert(findSelectedPackage(finder, p("app"), "dlangui", versions["dlangui"], ver, isPath)
        == p("cache/dlangui/d88b9d715443b0fb00527a82eee7a79105d770d6/dlangui/dub.json"));
    assert(ver == "d88b9d715443b0fb00527a82eee7a79105d770d6" && !isPath);
    assert(findSelectedPackage(finder, p("app"), "missinglib", versions["missinglib"], ver, isPath) is null);
    assert(findSelectedPackage(finder, p("app"), "missingpkg", versions["missingpkg"], ver, isPath) is null);
    assert(findSelectedPackage(finder, p("app"), "empty", versions["empty"], ver, isPath) is null);
}

/// split command line into arguments: separated by whitespace, "..." and '...' group (quotes are removed),
/// \" inside "..." is a quote, unless none follows to close it: "C:\my dir\"; other backslashes are kept as is (Windows
/// paths). A quote that nothing closes is an ordinary character: /home/o'brien; also an apostrophe in a word if the next
/// one is in a word, too: -I/home/o'brien/a -I/home/o'brien/b (#877)
string[] splitCommandLine(string s) pure {
    import std.ascii : isAlphaNum, isWhite;
    import std.string : indexOf;
    bool opens(size_t pos) {
        immutable ptrdiff_t length = s[pos + 1 .. $].indexOf(s[pos]);
        if (length < 0)
            return false;
        immutable size_t afterClosing = pos + 1 + length + 1;
        return s[pos] == '"' || !pos || !isAlphaNum(s[pos - 1]) || afterClosing == s.length || isWhite(s[afterClosing]);
    }
    string[] res;
    char[] arg;
    bool inArg = false;
    char quote = 0;
    for (size_t i = 0; i < s.length; i++) {
        char ch = s[i];
        if (quote) {
            if (ch == quote) {
                quote = 0;
            } else if (ch == '\\' && quote == '"' && i + 1 < s.length && s[i + 1] == '"'
                    && s[i + 2 .. $].indexOf('"') >= 0) {
                arg ~= s[++i];
            } else {
                arg ~= ch;
            }
        } else if ((ch == '"' || ch == '\'') && opens(i)) {
            quote = ch;
            inArg = true;
        } else if (isWhite(ch)) {
            if (inArg) {
                res ~= arg.idup;
                arg.length = 0;
                inArg = false;
            }
        } else {
            arg ~= ch;
            inArg = true;
        }
    }
    if (inArg)
        res ~= arg.idup;
    return res;
}

unittest {
    assert(splitCommandLine("") == []);
    assert(splitCommandLine("   ") == []);
    assert(splitCommandLine("a b  c") == ["a", "b", "c"]);
    assert(splitCommandLine(`"hello world" x`) == ["hello world", "x"]);
    assert(splitCommandLine(`--name='a b' --x=1`) == ["--name=a b", "--x=1"]);
    assert(splitCommandLine(`"" a`) == ["", "a"]);
    assert(splitCommandLine(`"q\"uote"`) == [`q"uote`]);
    assert(splitCommandLine(`C:\dir\file.txt "C:\Program Files\x"`) == [`C:\dir\file.txt`, `C:\Program Files\x`]);
    // quotes that nothing closes (#877)
    assert(splitCommandLine(`-I/home/o'brien/lib -g`) == ["-I/home/o'brien/lib", "-g"]);
    assert(splitCommandLine(`-I/home/o'brien/lib -J/home/o'brien/views`) == ["-I/home/o'brien/lib", "-J/home/o'brien/views"]);
    assert(splitCommandLine(`-I'/my dir' 'my dir'/x --y='a b'/c`) == ["-I/my dir", "my dir/x", "--y=a b/c"]);
    assert(splitCommandLine(`"a b c' "`) == ["a b c' "]);
    assert(splitCommandLine(`a "b c`) == ["a", `"b`, "c"]);
    assert(splitCommandLine(`"--cache=C:\my dir\"`) == [`--cache=C:\my dir\`]);
    assert(splitCommandLine(`"`) == [`"`] && splitCommandLine(`x\"`) == [`x\"`]);
}

/// a name for a new project or workspace: letters, digits, '_' and '-'; not a Windows device name (`con`: the
/// directory and files named after it can't be created on Windows, #679)
bool isValidProjectName(in string s) pure {
    if (s.empty || isWindowsDeviceName(s))
        return false;
    return reduce!((a, b) => a && (b == '_' || b == '-' || isAlphaNum(b)))(true, s);
}

bool isValidModuleName(in string s) pure {
    if (s.empty)
        return false;
    return reduce!((a, b) => a && (b == '_' || isAlphaNum(b)))(true, s);
}

bool isValidFileName(in string s) pure {
    if (s.empty)
        return false;
    return reduce!((a, b) => a && (b == '_' || b == '.' || b == '-' || isAlphaNum(b)))(true, s);
}

unittest {
    assert(!isValidProjectName(""));
    assert(isValidProjectName("project"));
    assert(isValidProjectName("cool_project"));
    assert(isValidProjectName("project-2"));
    assert(!isValidProjectName("project.png"));
    assert(!isValidProjectName("[project]"));
    assert(!isValidProjectName("<project/>"));
    assert(!isValidProjectName("con") && !isValidProjectName("NUL") && !isValidProjectName("com1"));
    assert(isValidProjectName("console") && isValidProjectName("com10"));
    assert(!isValidModuleName(""));
    assert(isValidModuleName("module"));
    assert(isValidModuleName("awesome_module2"));
    assert(!isValidModuleName("module-2"));
    assert(!isValidModuleName("module.png"));
    assert(!isValidModuleName("[module]"));
    assert(!isValidModuleName("<module>"));
    assert(!isValidFileName(""));
    assert(isValidFileName("file"));
    assert(isValidFileName("file_2"));
    assert(isValidFileName("file-2"));
    assert(isValidFileName("file.txt"));
    assert(!isValidFileName("[file]"));
    assert(!isValidFileName("<file>"));
}

class EditorBookmark {
    string file;
    string fullFilePath;
    string projectFilePath;
    int line;
    string projectName;
    /// in a file of a DUB package: its version when the bookmark was set, and `projectName` is the package's name
    /// without a version (empty in other files) (#699, as for breakpoints #700)
    string dependencyVersion;
}


string[] splitByLines(string s) {
    string[] res;
    int start = 0;
    for(int i = 0; i <= s.length; i++) {
        if (i == s.length) {
            if (start < i)
                res ~= s[start .. i];
            break;
        }
        if (s[i] == '\r' || s[i] == '\n') {
            if (start < i)
                res ~= s[start .. i];
            start = i + 1;
        }
    }
    return res;
}

struct CompilerImportPathsCache {

    private static class Entry {
        string[] list;
    }
    private Entry[string] _cache;
    /// stopped once: the first run of a compiler can be slow, so it gets a second try (#851)
    private bool[string] _stopped;

    string[] getImportPathsFor(string compiler, Duration timeout = 5.seconds) {
        import dlangui.core.files : findExecutablePath;
        if (!compiler.length)
            return [];
        if (auto p = compiler in _cache) {
            // found in cache
            return p.list;
        }
        Log.d("Searching for compiler path: ", compiler);
        import std.path : isAbsolute;
        string compilerPath = compiler;
        if (compiler == "default") {
            // try to autodetect default compiler (LDC's executables are ldc2 and ldmd2)
            foreach (candidate; ["dmd", "ldc2", "ldmd2", "gdc"]) {
                compilerPath = findExecutablePath(candidate);
                if (compilerPath)
                    break;
            }
        } else if (compilerPath && !compilerPath.isAbsolute)
            compilerPath = findExecutablePath(compiler);
        string[] res;
        bool stopped;
        if (compilerPath)
            res = detectImportPathsForCompiler(compilerPath, stopped, timeout);
        else
            Log.w("Compiler executable not found for `", compiler, "`");
        if (stopped && compiler !in _stopped) {
            _stopped[compiler] = true;
            return null;
        }
        Entry newItem = new Entry();
        newItem.list = res;
        _cache[compiler] = newItem;
        return res;
    }
}

__gshared CompilerImportPathsCache compilerImportPathsCache;

/// The program comes from the preferences and may be anything, e.g. an installer that stays open: it gets no input and is
/// stopped after `timeout` (`stopped` is set) (#851)
private string[] detectImportPathsForCompiler(string compiler, out bool stopped, Duration timeout) {
    import std.process : kill, spawnProcess, tryWait, wait;
    import std.string : startsWith, indexOf;
    import std.conv : text;
    import std.random : uniform;
    import std.stdio : File;
    import core.thread : Thread;
    // names of their own: several IDEs can do this at the same time (#850); only characters of a module name
    string sourcefilename = buildPath(tempDir, text("dlangide_import_paths_", thisProcessID, "_", uniform!ulong, ".d"));
    string outputfilename = sourcefilename.setExtension("txt");
    static void removeFile(string name) {
        try {
            if (name.exists)
                remove(name);
        } catch (Exception e) { // on Windows, a program started by the stopped one can still have it open
            Log.w("Cannot remove ", name, ": ", e.msg);
        }
    }
    scope(exit) {
        removeFile(sourcefilename);
        removeFile(outputfilename);
    }
    try {
        write(sourcefilename, "import module_that_does_not_exist;\n");
        version (Windows)
            enum NO_INPUT = "NUL";
        else
            enum NO_INPUT = "/dev/null";
        // a file for the output: reading from a pipe could wait forever
        auto output = File(outputfilename, "wb");
        auto pid = spawnProcess([compiler, sourcefilename], File(NO_INPUT, "rb"), output, output, null, Config.suppressConsole);
        immutable end = MonoTime.currTime + timeout;
        while (!tryWait(pid).terminated) {
            if (MonoTime.currTime >= end) {
                Log.w("Stopped ", compiler, ": it did not end like a compiler");
                kill(pid, 9); // SIGKILL; on Windows the exit code
                wait(pid);
                stopped = true;
                return null;
            }
            Thread.sleep(5.msecs);
        }
        string s = cast(string)read(outputfilename, 65_536);
        debug Log.d("compiler output:\n", s);
        string[] res;
        foreach(line; splitByLines(s)) {
            if (line.startsWith("import path[")) {
                auto p = line.indexOf("] = ");
                if (p > 0) {
                    line = line[p + 4 .. $];
                    string path = line.buildNormalizedPath;
                    debug Log.d("import path found: `", path, "`");
                    res ~= path;
                }
            }
        }
        return res;
    } catch (Exception e) { // not a program, or its output isn't text: no import paths
        Log.w("Cannot get the import paths of ", compiler, ": ", e.msg);
        return null;
    }
}

version (Posix) unittest {
    import std.conv : octal, to;
    string dir = buildPath(tempDir, "dlangide-test-851-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string program(string name, string commands) {
        string fn = buildPath(dir, name);
        write(fn, "#!/bin/sh\n" ~ commands ~ "\n");
        fn.setAttributes(octal!755);
        return fn;
    }
    bool stopped;
    assert(detectImportPathsForCompiler(program("compiler", "echo 'import path[0] = /a/b/../c'; echo 'import path[1] = /d' >&2; exit 1"),
        stopped, 20.seconds) == ["/a/c", "/d"] && !stopped);
    // waits for input: there is none
    assert(detectImportPathsForCompiler(program("reads", "cat; echo 'import path[0] = /e'"), stopped, 20.seconds) == ["/e"]);
    // stays open
    immutable start = MonoTime.currTime;
    assert(detectImportPathsForCompiler(program("stays", "echo 'import path[0] = /f'; exec sleep 30"), stopped, 200.msecs) is null && stopped);
    assert(MonoTime.currTime - start < 10.seconds);
    assert(detectImportPathsForCompiler(buildPath(dir, "missing"), stopped, 20.seconds) is null && !stopped);
    // stopped the first time: tried again once, not more often
    CompilerImportPathsCache cache;
    string slow = program("slow", "exec sleep 30");
    assert(cache.getImportPathsFor(slow, 200.msecs) is null);
    program("slow", "echo 'import path[0] = /g'");
    assert(cache.getImportPathsFor(slow, 20.seconds) == ["/g"]);
    string never = program("never", "exec sleep 30");
    foreach (_; 0 .. 2)
        assert(cache.getImportPathsFor(never, 200.msecs) is null);
    program("never", "echo 'import path[0] = /h'");
    assert(cache.getImportPathsFor(never, 20.seconds) is null);
}

// settings file names without ':' (#634); settings saved under the old name are read once
unittest {
    import std.conv : to;
    assert(fileNamePart("dlangui:d3d") == "dlangui-d3d");
    assert(fileNamePart("a<b>c\"d/e\\f|g?h*i\tj") == "a-b-c-d-e-f-g-h-i-j");
    assert(fileNamePart("plain-name_1.x") == "plain-name_1.x");
    assert(fileNamePart("ünï") == "ünï");
    // device names and trailing dots and spaces (#679)
    assert(fileNamePart("nul") == "nul-" && fileNamePart("CON") == "CON-" && fileNamePart("Com1") == "Com1-");
    assert(fileNamePart("con.x") == "con-.x" && fileNamePart("lpt9.a.b") == "lpt9-.a.b" && fileNamePart("aux ") == "aux -");
    assert(fileNamePart("conin$") == "conin$-" && fileNamePart("CONOUT$.x") == "CONOUT$-.x" && fileNamePart("aux .x") == "aux -.x");
    assert(fileNamePart("x:nul") == "x-nul" && fileNamePart("nulx") == "nulx" && fileNamePart("com10") == "com10");
    assert(fileNamePart("COM\u00B9") == "COM\u00B9-" && fileNamePart("com") == "com" && fileNamePart("console") == "console");
    // followed by an extension: trailing dots and spaces stay
    assert(fileNamePart("name.") == "name." && fileNamePart("a b ") == "a b " && fileNamePart("") == "");

    string dir = buildPath(tempDir, "dlangide-test-634-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string fn = buildPath(dir, "p-sub.settings");
    string oldFn = buildPath(dir, "p_old.settings"); // (a name every file system takes; ':' in real use)
    // no file: defaults, saved
    auto s1 = openProjectSettings(fn, oldFn);
    assert(fn.exists && s1.buildSettings.getString("toolchain") == "default");
    // a file without a setting gets its default (#852)
    write(fn, `{"debug":{"run_args":"-x"}}`);
    destroy(s1);
    s1 = openProjectSettings(fn, oldFn);
    assert(s1.runArgs == "-x" && s1.debugSettings.getBoolean("inherit_environment", false));
    s1.buildSettings.setString("toolchain", "ldc");
    s1.save(oldFn); // as saved before #634
    remove(fn);
    // only the old file: read, saved under the new name
    auto s2 = openProjectSettings(fn, oldFn);
    assert(s2.filename == fn && fn.exists && s2.buildSettings.getString("toolchain") == "ldc");
    // both: the new file wins
    s2.buildSettings.setString("toolchain", "dmd");
    s2.save();
    auto s3 = openProjectSettings(fn, oldFn);
    assert(s3.buildSettings.getString("toolchain") == "dmd");
}

// source folders: for one platform (#883), of configurations, in each other
unittest {
    import std.algorithm : map;
    import std.array : array, join;
    import std.conv : to;
    string root = buildNormalizedPath(tempDir, "dlangide-sources-test-" ~ to!string(thisProcessID));
    scope(exit) if (root.exists) rmdirRecurse(root);
    foreach (dir; ["source/sub", "posix", "windows", "one"]) {
        mkdirRecurse(buildNormalizedPath(root, dir));
        std.file.write(buildNormalizedPath(root, dir, "mod.d"), "");
    }
    string projectFile = buildNormalizedPath(root, "dub.json");
    // the source folders for a dub.json, then those that the tree shows
    string sources(string json) {
        std.file.write(projectFile, json);
        auto project = new Project(null, projectFile);
        scope(exit) destroy(project);
        assert(project.load());
        bool delegate(string) isFragment;
        assert(project.currentSourcePaths(isFragment) == project.sourcePaths);
        string[] folders;
        foreach (i; 0 .. project.items.childCount)
            if (project.items.child(i).isFolder)
                folders ~= project.items.child(i).filename;
        static string names(string[] paths, string root) {
            import std.array : replace;
            return paths.map!(p => relativePath(p, root).replace(`\`, "/")).array.join(" ");
        }
        return names(project.sourcePaths, root) ~ "; " ~ names(folders, root);
    }
    // as DUB: the default stays without `sourcePaths` for all platforms
    version (Windows)
        enum string both = "windows source posix";
    else
        enum string both = "posix source windows"; // the other system's last
    assert(sources(`{"name": "t", "sourcePaths-posix": ["posix"], "sourcePaths-windows-x86_64": ["windows", "missing"]}`) == both ~ "; " ~ both);
    assert(sources(`{"name": "t", "sourcePaths-windows": ["windows"], "sourcePaths-posix-ldc": ["posix"]}`) == both ~ "; " ~ both);
    assert(sources(`{"name": "t", "sourcePaths": ["one"], "configurations": [{"name": "c", "sourcePaths-x86_64": ["posix/"]}]}`)
        == "one posix; one posix");
    assert(sources(`{"name": "t", "configurations": [{"name": "c", "sourcePaths": ["one"]}]}`) == "one source; one source");
    assert(sources(`{"name": "t", "sourcePaths": [], "sourcePaths-posix": ["posix"]}`) == "posix; posix");
    assert(sources(`{"name": "t", "sourcePaths": ["missing"], "sourcePathsOther": ["one"]}`) == "source; source");
    // in another one: still a source folder, but shown once
    assert(sources(`{"name": "t", "sourcePaths": ["source/sub", "source"]}`) == "source/sub source; source");
    // Windows, macOS: the same folder
    if (filenameCmp("a", "A") == 0)
        assert(sources(`{"name": "t", "configurations": [{"name": "c", "sourcePaths": ["Source"]}]}`) == "Source; Source");
}

// string import folders in the project tree (#348)
unittest {
    import std.conv : octal, to;
    import std.algorithm : map;
    import std.array : array;
    string root = buildNormalizedPath(tempDir, "dlangide-views-test-" ~ to!string(thisProcessID));
    scope(exit) if (root.exists) rmdirRecurse(root);
    string p(string s) { return buildNormalizedPath(root, s); }
    foreach (dir; ["source/data", "views/mail", "res", "winres", "linres"])
        mkdirRecurse(p(dir));
    std.file.write(p("source/app.d"), "");
    std.file.write(p("views/index.dt"), "");
    std.file.write(p("views/part.d"), "");
    // the folders shown for a dub.json, relative to the project
    string[] shown(string json) {
        std.file.write(p("dub.json"), json);
        auto project = new Project(null, p("dub.json"));
        scope(exit) destroy(project);
        assert(project.load());
        assert(project.sourcePaths == [p("source")]); // DCD, module names
        string[] folders;
        foreach (i; 0 .. project.items.childCount)
            if (project.items.child(i).isFolder)
                folders ~= project.items.child(i).filename;
        assert(folders == project.sourcePaths ~ project.stringImportPaths);
        assert((project.findSourceFileItem(p("views/part.d")) !is null)
                == project.stringImportPaths.canFind(p("views")));
        return project.stringImportPaths.map!(f => relativePath(f, root)).array;
    }
    assert(shown(`{"name": "t"}`) == ["views"]); // DUB's default
    assert(shown(`{"name": "t", "stringImportPaths": ["res", "missing", "res/"]}`) == ["res"]);
    // configurations add theirs; the default stays, as in DUB
    assert(shown(`{"name": "t", "configurations": [{"name": "a", "stringImportPaths": ["res"]}, {"name": "b"}]}`)
            == ["views", "res"]);
    // for one platform: the default stays
    assert(shown(`{"name": "t", "stringImportPaths-windows": ["winres"], "stringImportPaths-linux": ["linres"]}`)
            == ["winres", "linres", "views"]);
    // in a folder already shown, a source folder, the project's folder
    assert(shown(`{"name": "t", "stringImportPaths": ["views/mail", "views", "source/data", "source", "."]}`)
            == ["views"]);
    // the project file is read again; files that are only read by import("...") (#854)
    {
        std.file.write(p("dub.json"), `{"name": "t"}`);
        auto project = new Project(null, p("dub.json"));
        scope(exit) destroy(project);
        assert(project.load());
        bool delegate(string) isFragment;
        assert(project.currentSourcePaths(isFragment) == [p("source")] && !isFragment(p("source/data/a.d")));
        std.file.write(p("dub.json"), `{"name": "t", "sourcePaths": ["source", "res"], "stringImportPaths": ["source/data", "."],
            "excludedSourceFiles": ["source/data/a*", "source/app.d"], "configurations": [{"name": "c", "excludedSourceFiles-posix": ["source/data/b.d"]}]}`);
        assert(project.currentSourcePaths(isFragment) == [p("source"), p("res")] && project.sourcePaths == [p("source")]);
        assert(isFragment(p("source/data/a.d")) && isFragment(p("source/data/b.d")));
        // DUB compiles the first one, and the other one is no text for import(): "." holds the source folders
        assert(!isFragment(p("source/data/c.d")) && !isFragment(p("source/app.d")));
        std.file.write(p("dub.json"), `{"name": "t", "sourcePaths": [`); // while it is written
        assert(project.currentSourcePaths(isFragment) == [p("source")]);
    }
    // absolute, not normalized
    import std.array : replace;
    assert(shown(`{"name": "t", "stringImportPaths": ["` ~ p("res").replace(`\`, `\\`) ~ `/"]}`) == ["res"]);

    // a name without its folder is looked up in the source folders of all projects first
    import dlangide.workspace.workspace : Workspace;
    std.file.write(p("views/other.d"), "");
    std.file.write(p("dub.json"), `{"name": "t", "stringImportPaths": ["views/mail", "views"]}`);
    mkdirRecurse(p("second/source"));
    std.file.write(p("second/source/other.d"), "");
    std.file.write(p("second/dub.json"), `{"name": "s"}`);
    auto ws = new Workspace(null, p("t.dlangidews"));
    scope(exit) destroy(ws);
    foreach (file; ["dub.json", "second/dub.json"]) {
        auto project = new Project(ws, p(file));
        assert(project.load());
        ws.addProject(project);
    }
    assert(ws.findSourceFileItem(dirSeparator ~ "other.d", false).filename == p("second/source/other.d"));
    assert(ws.findSourceFileItem(dirSeparator ~ "part.d", false).filename == p("views/part.d"));
    assert(ws.findSourceFileItem(p("views/other.d")).filename == p("views/other.d"));
    assert(ws.projects[0].allStringImportPaths == [p("views/mail"), p("views")]);

    // a folder that can't be read
    version (Posix) {
        import core.sys.posix.sys.stat : chmod;
        import core.sys.posix.sys.types : mode_t; // 16 bits on macOS
        import std.string : toStringz;
        std.file.write(p("views/mail/welcome.dt"), "");
        scope(exit) chmod(p("views/mail").toStringz, octal!755);
        foreach (mode; [mode_t(0), mode_t(octal!444)]) { // 444: its files are listed, but not their types
            chmod(p("views/mail").toStringz, mode);
            assert(shown(`{"name": "t"}`) == ["views"]);
        }
    }
}
