module dlangide.workspace.idesettings;

import dlangide.workspace.mcpallow : mcpAllowValue;
import dlangide.workspace.settingsmerge;
import dlangui.core.settings;
import dlangui.core.i18n;
import dlangui.core.logger;
import dlangui.graphics.fonts;
import dlangui.widgets.editors : ExternalChangeMode;

import std.algorithm : equal;

const AVAILABLE_THEMES = ["ide_theme_default", "ide_theme_dark"];
const AVAILABLE_LANGUAGES = ["en", "ru", "es", "cs", "de"];

/// the default and the most recently closed files File > Recently closed files keeps (#331)
enum DEFAULT_CLOSED_FILES_COUNT = 10;
/// ditto
enum MAX_CLOSED_FILES_COUNT = 30;

/// where AI agents connect to the IDE (#807)
enum ushort DEFAULT_MCP_PORT = 8765;

/// a program of Debug > Debug another program (#891)
struct DebuggedProgram {
    /// full path
    string file;
    /// the command line, as typed
    string args;
    /// the working directory
    string dir;
}

/// how many of them are kept
enum MAX_DEBUGGED_PROGRAMS = 10;

class IDESettings : SharedSettingsFile {

    this(string filename) {
        super(filename);
    }

    /// in the settings folder
    override protected string lockName() {
        return _filename;
    }

    override protected void setDefaults() {
        // not setStringDef(): something damaged must not become the default, which allows more. First, as the lines below replace
        // what isn't an object
        mcpAllow = unreadable ? "read" : _loaded ? mcpAllowValue(_setting) : "build";
        _setting.objectByPath("mcp", true).setBooleanDef("http", false);
        _setting.objectByPath("mcp", true).setIntegerDef("port", DEFAULT_MCP_PORT);
        Setting ed = editorSettings();
        ed.setBooleanDef("useSpacesForTabs", true);
        ed.setIntegerDef("tabSize", 4);
        ed.setBooleanDef("smartIndents", true);
        ed.setBooleanDef("smartIndentsAfterPaste", true);
        ed.setBooleanDef("autoCloseBrackets", true);
        ed.setBooleanDef("showWhiteSpaceMarks", true);
        ed.setBooleanDef("showTabPositionMarks", true);
        ed.setBooleanDef("autoAutoComplete", true);
        ed.setStringDef("fontFace", "Default");
        ed.setIntegerDef("fontSize", 11);
        ed.setStringDef("externalChanges", "reload");
        ed.setBooleanDef("atomicSave", true);
        _setting.objectByPath("common", true).setBooleanDef("watchProjectFolders", true);
        _setting.objectByPath("common", true).setBooleanDef("autoBuild", false);
        _setting.objectByPath("common", true).setBooleanDef("saveBeforeBuild", false);
        _setting.objectByPath("common", true).setIntegerDef("closedFilesCount", DEFAULT_CLOSED_FILES_COUNT);
        Setting ui = uiSettings();
        ui.setStringDef("theme", "ide_theme_default");
        ui.setStringDef("language", "en");
        ui.setIntegerDef("hintingMode", 1);
        ui.setIntegerDef("minAntialiasedFontSize", 0);
        ui.setFloatingDef("fontGamma", 0.8);
        ui.setStringDef("uiFontFace", "Default");
        ui.setIntegerDef("uiFontSize", 11);
        ui.setBooleanDef("showToolbar", true);
        ui.setBooleanDef("showStatusbar", true);
        ui.setIntegerDef("screenDpiOverride", 0);
        version (Windows) {
            debuggerSettings.setStringDef("executable", "mago-mi");
        } else {
            debuggerSettings.setStringDef("executable", "gdb");
        }
        terminalSettings.setStringDef("executable", "xterm");
        dubSettings.setStringDef("executable", "dub");
        dubSettings.setStringDef("additional_params", "");
        rdmdSettings.setStringDef("executable", "rdmd");
        rdmdSettings.setStringDef("additional_params", "");
        dscannerSettings.setStringDef("executable", "dscanner");
        dmdToolchainSettings.setStringDef("executable", "dmd");
        dmdToolchainSettings.setStringDef("dub_additional_params", "");
        ldcToolchainSettings.setStringDef("executable", "ldc2");
        ldcToolchainSettings.setStringDef("dub_additional_params", "");
        ldmdToolchainSettings.setStringDef("executable", "ldmd2");
        ldmdToolchainSettings.setStringDef("dub_additional_params", "");
        gdcToolchainSettings.setStringDef("executable", "gdc");
        gdcToolchainSettings.setStringDef("dub_additional_params", "");
    }

    /// override to do something after loading - e.g. set defaults
    override void afterLoad() {
    }

    @property Setting editorSettings() {
        Setting res = _setting.objectByPath("editors/textEditor", true);
        return res;
    }

    @property Setting uiSettings() {
        Setting res = _setting.objectByPath("interface", true);
        return res;
    }

    @property Setting debuggerSettings() {
        Setting res = _setting.objectByPath("dlang/debugger", true);
        return res;
    }

    @property Setting terminalSettings() {
        Setting res = _setting.objectByPath("dlang/terminal", true);
        return res;
    }

    @property Setting dubSettings() {
        Setting res = _setting.objectByPath("dlang/dub", true);
        return res;
    }

    @property Setting rdmdSettings() {
        Setting res = _setting.objectByPath("dlang/rdmd", true);
        return res;
    }

    @property Setting dscannerSettings() {
        Setting res = _setting.objectByPath("dlang/dscanner", true);
        return res;
    }

    @property Setting dmdToolchainSettings() {
        Setting res = _setting.objectByPath("dlang/toolchains/dmd", true);
        return res;
    }

    @property Setting ldcToolchainSettings() {
        Setting res = _setting.objectByPath("dlang/toolchains/ldc", true);
        return res;
    }

    @property Setting ldmdToolchainSettings() {
        Setting res = _setting.objectByPath("dlang/toolchains/ldmd", true);
        return res;
    }

    @property Setting gdcToolchainSettings() {
        Setting res = _setting.objectByPath("dlang/toolchains/gdc", true);
        return res;
    }

    /// theme
    @property string uiTheme() {
        return limitString(uiSettings.getString("theme", "ide_theme_default"), AVAILABLE_THEMES);
    }
    /// theme
    @property IDESettings uiTheme(string v) {
        uiSettings.setString("theme", limitString(v, AVAILABLE_THEMES));
        return this;
    }

    /// language
    @property string uiLanguage() {
        return limitString(uiSettings.getString("language", "en"), AVAILABLE_LANGUAGES);
    }
    /// language
    @property IDESettings uiLanguage(string v) {
        uiSettings.setString("language", limitString(v, AVAILABLE_LANGUAGES));
        return this;
    }

    /// to allow overriding detected screen DPI
    @property int screenDpiOverride() {
        return cast(int)uiSettings.getInteger("screenDpiOverride", 0);
    }

    /// to allow overriding detected screen DPI
    @property IDESettings screenDpiOverride(int newDpi) {
        uiSettings.setInteger("screenDpiOverride", newDpi);
        return this;
    }

    /// UI font face
    @property string uiFontFace() {
        return uiSettings.getString("uiFontFace", "Default");
    }

    /// UI font size
    @property int uiFontSize() {
        return pointsToPixels(cast(int)uiSettings.getInteger("uiFontSize", 10));
    }

    /// text editor setting, true if need to insert spaces instead of tabs
    @property bool useSpacesForTabs() {
        return editorSettings.getBoolean("useSpacesForTabs", true);
    }
    /// text editor setting, true if need to insert spaces instead of tabs
    @property IDESettings useSpacesForTabs(bool v) {
        editorSettings.setBoolean("useSpacesForTabs", v);
        return this;
    }

    /// text editor setting, true if need to insert spaces instead of tabs
    @property int tabSize() {
        return limitInt(editorSettings.getInteger("tabSize", 4), 1, 16);
    }
    /// text editor setting, true if need to insert spaces instead of tabs
    @property IDESettings tabSize(int v) {
        editorSettings.setInteger("tabSize", limitInt(v, 1, 16));
        return this;
    }

    /// Text editor setting, true if auto-complete is triggered on each key press
    @property bool autoAutoComplete() {
        return editorSettings.getBoolean("autoAutoComplete", true);
    }
    ///
    @property IDESettings autoAutoComplete(bool v) {
        editorSettings.setBoolean("autoAutoComplete", v);
        return this;
    }

    /// true if smart indents are enabled
    @property bool smartIndents() { return editorSettings.getBoolean("smartIndents", true); }
    /// set smart indents enabled flag
    @property IDESettings smartIndents(bool enabled) { editorSettings.setBoolean("smartIndents", enabled); return this; }

    /// true if white space marks are enabled
    @property bool showWhiteSpaceMarks() { return editorSettings.getBoolean("showWhiteSpaceMarks", true); }
    /// set white space marks enabled flag
    @property IDESettings showWhiteSpaceMarks(bool enabled) { editorSettings.setBoolean("showWhiteSpaceMarks", enabled); return this; }

    /// true if tab position marks are enabled
    @property bool showTabPositionMarks() { return editorSettings.getBoolean("showTabPositionMarks", true); }
    /// set tab position marks enabled flag
    @property IDESettings showTabPositionMarks(bool enabled) { editorSettings.setBoolean("showTabPositionMarks", enabled); return this; }

    /// when true, toolbar is visible
    @property bool showToolbar() { return uiSettings.getBoolean("showToolbar", true); }
    /// when true, toolbar is visible
    @property IDESettings showToolbar(bool enabled) { uiSettings.setBoolean("showToolbar", enabled); return this; }

    /// when true, statusbar is visible
    @property bool showStatusbar() { return uiSettings.getBoolean("showStatusbar", true); }
    /// when true, statusbar is visible
    @property IDESettings showStatusbar(bool enabled) { uiSettings.setBoolean("showStatusbar", enabled); return this; }

    /// string value of font face in text editors
    @property string editorFontFace() { return editorSettings.getString("fontFace", "Default"); }
    /// int value of font size in text editors
    @property int editorFontSize() { return cast(int)editorSettings.getInteger("fontSize", 11); }

    /// true if smart indents are enabled
    @property bool smartIndentsAfterPaste() { return editorSettings.getBoolean("smartIndentsAfterPaste", true); }
    /// set smart indents enabled flag
    @property IDESettings smartIndentsAfterPaste(bool enabled) { editorSettings.setBoolean("smartIndentsAfterPaste", enabled); return this; }

    /// true if a typed opening bracket gets its closing one (#271)
    @property bool autoCloseBrackets() { return editorSettings.getBoolean("autoCloseBrackets", true); }
    /// set the flag for closing brackets automatically
    @property IDESettings autoCloseBrackets(bool enabled) { editorSettings.setBoolean("autoCloseBrackets", enabled); return this; }

    /// what editors do when another program changes their file: "reload" (text without unsaved changes is reloaded
    /// at once), "notify" (always a message) or "ignore" (no checks)
    @property ExternalChangeMode externalChangeMode() {
        switch (editorSettings.getString("externalChanges", "reload")) {
            case "ignore":
                return ExternalChangeMode.ignore;
            case "notify":
                return ExternalChangeMode.notify;
            default:
                return ExternalChangeMode.reloadUnmodified;
        }
    }

    /// true if editors save through a temporary file renamed over the target (EditableContent.atomicSave)
    @property bool atomicSave() { return editorSettings.getBoolean("atomicSave", true); }

    @property double fontGamma() {
        double gamma = uiSettings.getFloating("fontGamma", 1.0);
        if (gamma >= 0.5 && gamma <= 2.0)
            return gamma;
        return 1.0;
    }

    @property HintingMode hintingMode() {
        long mode = uiSettings.getInteger("hintingMode", HintingMode.Normal);
        if (mode >= HintingMode.Normal && mode <= HintingMode.Light)
            return cast(HintingMode)mode;
        return HintingMode.Normal;
    }

    @property int minAntialiasedFontSize() {
        long sz = uiSettings.getInteger("minAntialiasedFontSize", 0);
        if (sz >= 0)
            return cast(int)sz;
        return 0;
    }

    @property string debuggerExecutable() {
        version (Windows) {
            return debuggerSettings.getString("executable", "mago-mi");
        } else {
            return debuggerSettings.getString("executable", "gdb");
        }
    }

    @property string terminalExecutable() {
        return executableOf(terminalSettings, "xterm");
    }

    /// the program set in these settings; `name`, which is looked up in PATH, if the field is empty (#851)
    private static string executableOf(Setting settings, string name) {
        string res = settings.getString("executable", name);
        return res.length ? res : name;
    }

    @property string dubExecutable() {
        return executableOf(dubSettings, "dub");
    }

    @property string dubAdditionalParams() {
        return dubSettings.getString("additional_params", "");
    }

    @property string rdmdExecutable() {
        return executableOf(rdmdSettings, "rdmd");
    }

    @property string dscannerExecutable() {
        return executableOf(dscannerSettings, "dscanner");
    }

    @property string rdmdAdditionalParams() {
        return rdmdSettings.getString("additional_params", "");
    }

    string getToolchainCompilerExecutable(string toolchainName) {
        if (toolchainName.equal("dmd"))
            return executableOf(dmdToolchainSettings, "dmd");
        if (toolchainName.equal("gdc"))
            return executableOf(gdcToolchainSettings, "gdc");
        if (toolchainName.equal("ldc"))
            return executableOf(ldcToolchainSettings, "ldc2");
        if (toolchainName.equal("ldmd"))
            return executableOf(ldmdToolchainSettings, "ldmd2");
        return null;
    }

    string getToolchainAdditionalDubParams(string toolchainName) {
        if (toolchainName.equal("dmd"))
            return dmdToolchainSettings.getString("dub_additional_params", "");
        if (toolchainName.equal("gdc"))
            return gdcToolchainSettings.getString("dub_additional_params", "");
        if (toolchainName.equal("ldc"))
            return ldcToolchainSettings.getString("dub_additional_params", "");
        if (toolchainName.equal("ldmd"))
            return ldmdToolchainSettings.getString("dub_additional_params", "");
        return null;
    }

    /// get recent path for category name, returns null if not found
    @property string getRecentPath(string category = "FILE_OPEN_DLG_PATH") {
        Setting obj = _setting.objectByPath("pathHistory", true);
        return obj.getString(category, null);
    }

    /// set recent path for category name
    @property void setRecentPath(string value, string category = "FILE_OPEN_DLG_PATH") {
        Setting obj = _setting.objectByPath("pathHistory", true);
        obj.setString(category, value);
        save();
    }

    @property string[] recentWorkspaces() {
        import std.file;
        Setting obj = _setting.objectByPath("history", true);
        string[] list = obj.getStringArray("recentWorkspaces");
        string[] res;
        foreach(fn; list) {
            if (exists(fn) && isFile(fn))
                res ~= fn;
        }
        return res;
    }

    /// the workspaces of the file or of this IDE, also those that don't exist
    private static string[] recentWorkspaceList(Setting settings) {
        return settings.objectByPath("history", true).getStringArray("recentWorkspaces");
    }

    void updateRecentWorkspace(string ws) {
        import std.algorithm.searching : canFind;
        import std.file : exists, isFile;
        // before the lock: this can take long for a folder in the network
        bool[string] missing;
        foreach (fn; recentWorkspaceList(new SettingsFile(_filename).setting) ~ recentWorkspaceList(_setting))
            if (fn !in missing)
                missing[fn] = !(exists(fn) && isFile(fn));

        auto _ = lockFile();
        string[] list = [ws];
        // also those that other IDEs have added; the file may be unreadable
        foreach (fn; recentWorkspaceList(new SettingsFile(_filename).setting) ~ recentWorkspaceList(_setting))
            if (!missing.get(fn, false) && !list.canFind(fn))
                list ~= fn;
        _setting.objectByPath("history", true)["recentWorkspaces"] = list;
        forgetSaved("history", "recentWorkspaces"); // written also if this IDE knew the same list: the file's order may differ
        save();
    }

    /// the programs of Debug > Debug another program, the last one first (#891)
    @property DebuggedProgram[] debuggedPrograms() {
        return debuggedProgramList(_setting);
    }

    private static DebuggedProgram[] debuggedProgramList(Setting settings) {
        DebuggedProgram[] res;
        Setting list = settings.settingByPath("history/debuggedPrograms", SettingType.ARRAY, false);
        if (list && list.isArray)
            foreach (item; list.array)
                if (item.isObject && item.getString("file", "").length)
                    res ~= DebuggedProgram(item.getString("file", ""), item.getString("args", ""), item.getString("dir", ""));
        return res;
    }

    /// `program` was started: puts it first
    void rememberDebuggedProgram(DebuggedProgram program) {
        import std.algorithm.searching : canFind;
        auto _ = lockFile();
        auto list = [program];
        // also those that other IDEs have added
        foreach (p; debuggedProgramList(new SettingsFile(_filename).setting) ~ debuggedProgramList(_setting))
            if (list.length < MAX_DEBUGGED_PROGRAMS && !list.canFind(p))
                list ~= p;
        Setting[] items;
        foreach (p; list) {
            auto item = new Setting();
            item.setString("file", p.file);
            item.setString("args", p.args);
            item.setString("dir", p.dir);
            items ~= item;
        }
        _setting.objectByPath("history", true);
        Setting setting = _setting.settingByPath("history/debuggedPrograms", SettingType.ARRAY);
        setting.clear(SettingType.ARRAY);
        setting.array = items;
        forgetSaved("history", "debuggedPrograms"); // as in updateRecentWorkspace()
        save();
    }

    /// update the Workspace Explorer when other programs add or delete files in the source folders (#486)
    @property bool watchProjectFolders() {
        return _setting.objectByPath("common", true).getBoolean("watchProjectFolders", true);
    }

    /// build the startup project in the background when a file of the workspace's projects is saved (#784)
    @property bool autoBuild() {
        return _setting.objectByPath("common", true).getBoolean("autoBuild", false);
    }

    /// save all files before a build the user or an AI agent starts; always on for an IDE started by an agent (#807)
    @property bool saveBeforeBuild() {
        return _setting.objectByPath("common", true).getBoolean("saveBeforeBuild", false);
    }

    /// what an AI agent can do (#807), see McpAllowFile for reading it
    private @property void mcpAllow(string value) {
        _setting.objectByPath("mcp", true).setString("allow", value);
    }

    /// the user has chosen `mcp/allow`: save() writes it also if this IDE didn't know that another one had changed it
    void mcpAllowChosen() {
        forgetSaved("mcp", "allow");
    }

    /// the user has chosen `mcp/http` or `mcp/port`, see mcpAllowChosen()
    void mcpHttpChosen() {
        forgetSaved("mcp", "http");
        forgetSaved("mcp", "port");
    }

    /// another IDE has switched `mcp/http` off
    void mcpHttpSwitchedOff() {
        takeSaved("mcp", "http", false);
    }

    /// the port of localhost where AI agents can connect to an IDE that the user has started; 0: they can't
    @property ushort mcpPort() {
        Setting mcp = _setting.objectByPath("mcp", true);
        if (!mcp.getBoolean("http", false))
            return 0;
        immutable long port = mcp.getInteger("port", DEFAULT_MCP_PORT);
        return port > 0 && port <= ushort.max ? cast(ushort)port : DEFAULT_MCP_PORT;
    }

    /// how many recently closed files File > Recently closed files keeps, 0 to 30; 0 turns it off (#331)
    @property int closedFilesCount() {
        return limitInt(_setting.objectByPath("common", true).getInteger("closedFilesCount", DEFAULT_CLOSED_FILES_COUNT),
            0, MAX_CLOSED_FILES_COUNT);
    }

    @property bool autoOpenLastProject() {
        Setting obj =_setting.objectByPath("common", true);
        return obj.getBoolean("autoOpenLastProject", false);
    }

    @property void autoOpenLastProject(bool value) {
        Setting obj =_setting.objectByPath("common", true);
        obj.setBoolean("autoOpenLastProject", value);
    }

    /// for saving window state, position, and other UI states
    @property Setting uiState() {
        return _setting.objectByPath("uiState", true);
    }
}

// several IDEs with the same file (#850)
unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, readText, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    string dir = buildPath(tempDir, "dlangide-settings-" ~ randomUUID.to!string);
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string fn = buildPath(dir, "settings.json");
    string[] ws;
    foreach (name; ["a", "b", "c"]) {
        ws ~= buildPath(dir, name);
        write(ws[$ - 1], "");
    }
    static IDESettings start(string fn) {
        auto res = new IDESettings(fn);
        res.updateDefaults();
        res.save();
        return res;
    }
    IDESettings first = start(fn);
    IDESettings second = start(fn);
    second.uiLanguage = "ru";
    first.editorSettings.setInteger("tabSize", 7); // not the default
    second.updateRecentWorkspace(ws[1]);
    first.autoOpenLastProject = true;
    first.updateRecentWorkspace(ws[0]);
    second.save();
    IDESettings read = new IDESettings(fn);
    assert(read.uiLanguage == "ru" && read.autoOpenLastProject && read.recentWorkspaces == [ws[0], ws[1]]);
    // opened again: first, though this IDE knew the same order
    second.updateRecentWorkspace(ws[1]);
    first.updateRecentWorkspace(ws[0]);
    assert(new IDESettings(fn).recentWorkspaces == [ws[0], ws[1]]);
    // the file is gone: the list of this IDE is kept
    remove(fn);
    first.updateRecentWorkspace(ws[2]);
    assert(new IDESettings(fn).recentWorkspaces == [ws[2], ws[0], ws[1]]);

    // unreadable at the start, readable later: its settings stay, with what the user has changed since
    string good = readText(fn);
    write(fn, "{ broken");
    IDESettings third = new IDESettings(fn);
    third.updateDefaults();
    write(fn, good);
    third.uiLanguage = "de";
    assert(third.save());
    read = new IDESettings(fn);
    assert(read.autoOpenLastProject && read.uiLanguage == "de" && read.editorSettings.getInteger("tabSize") == 7 && read.recentWorkspaces.length == 3);
    // missing at the start, there when it is saved
    good = readText(fn);
    remove(fn);
    third = new IDESettings(fn);
    third.updateDefaults();
    write(fn, good);
    third.save();
    assert(new IDESettings(fn).editorSettings.getInteger("tabSize") == 7);
    // still unreadable when it is saved: a copy is kept
    write(fn, "{ broken");
    IDESettings fourth = new IDESettings(fn);
    fourth.updateDefaults();
    assert(!exists(fn ~ ".bak") && fourth.save());
    assert(readText(fn ~ ".bak") == "{ broken" && new IDESettings(fn).loaded);
    // what an agent can do: the file couldn't be read, damaged, a newer version's
    assert(mcpAllowValue(new IDESettings(fn).setting) == "read");
    foreach (text, port; [`{}`: 0, `{"mcp": {"port": 1}}`: 0, `{"mcp": {"http": true}}`: 8765, `{"mcp": {"http": true, "port": 99}}`: 99,
            `{"mcp": {"http": true, "port": 65536}}`: 8765, `{"mcp": {"http": true, "port": "x"}}`: 8765, `{"mcp": "http"}`: 0]) {
        write(fn, text);
        assert(new IDESettings(fn).mcpPort == port, text);
    }
    foreach (text, allowed; [`{}`: "build", `[]`: "read", `null`: "read", `{"mcp": "x"}`: "read", `{"mcp": {"allow": 1}}`: "read", `{"mcp": {"allow": "later"}}`: "later"]) {
        write(fn, text);
        start(fn);
        assert(mcpAllowValue(new IDESettings(fn).setting) == allowed, text);
    }
    remove(fn); // the first start
    start(fn);
    assert(mcpAllowValue(new IDESettings(fn).setting) == "build");
    // chosen here, after another IDE had changed it
    write(fn, `{"mcp": {"allow": "build"}}`);
    IDESettings fifth = start(fn);
    write(fn, `{"mcp": {"allow": "read"}}`);
    fifth.mcpAllow = "build";
    fifth.mcpAllowChosen();
    assert(fifth.save() && mcpAllowValue(new IDESettings(fn).setting) == "build");
    // switched off by another IDE, and on again later: what this one saves in between doesn't count
    write(fn, `{"mcp": {"http": true}}`);
    IDESettings sixth = start(fn);
    write(fn, `{"mcp": {"http": false}}`);
    sixth.mcpHttpSwitchedOff();
    assert(!sixth.mcpPort);
    write(fn, `{"mcp": {"http": true}}`);
    assert(sixth.save() && new IDESettings(fn).mcpPort);
    // chosen here, as it was before
    write(fn, `{"mcp": {"http": false}}`);
    sixth.setting.objectByPath("mcp", true).setBoolean("http", true);
    sixth.mcpHttpChosen();
    assert(sixth.save() && new IDESettings(fn).mcpPort);
}

// an empty field in the preferences means the program in PATH (#851)
unittest {
    auto settings = new IDESettings(null);
    scope(exit) destroy(settings);
    settings.dubSettings.setString("executable", "");
    settings.ldcToolchainSettings.setString("executable", "");
    settings.gdcToolchainSettings.setString("executable", "/opt/gdc");
    assert(settings.dubExecutable == "dub");
    assert(settings.getToolchainCompilerExecutable("ldc") == "ldc2");
    assert(settings.getToolchainCompilerExecutable("gdc") == "/opt/gdc");
    assert(settings.getToolchainCompilerExecutable("dmd") == "dmd");
}

// the debugged programs, also of several IDEs (#891)
unittest {
    import std.conv : to;
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    string fn = buildPath(tempDir, "dlangide-programs-" ~ randomUUID.to!string ~ ".json");
    scope(exit) foreach (f; [fn, fn ~ ".lock"]) if (exists(f)) remove(f);
    static IDESettings start(string fn) {
        auto res = new IDESettings(fn);
        res.updateDefaults();
        res.save();
        return res;
    }
    IDESettings first = start(fn), second = start(fn);
    assert(!first.debuggedPrograms.length);
    auto a = DebuggedProgram("/bin/a", "-x \"y z\"", "/tmp"), b = DebuggedProgram("/bin/b", "", "/");
    first.rememberDebuggedProgram(a);
    second.rememberDebuggedProgram(b);
    assert(new IDESettings(fn).debuggedPrograms == [b, a]);
    first.rememberDebuggedProgram(a);
    assert(first.debuggedPrograms == [a, b] && new IDESettings(fn).debuggedPrograms == [a, b]);
    foreach (i; 0 .. MAX_DEBUGGED_PROGRAMS + 2)
        first.rememberDebuggedProgram(DebuggedProgram("/bin/a", i.to!string, "/"));
    auto list = new IDESettings(fn).debuggedPrograms;
    assert(list.length == MAX_DEBUGGED_PROGRAMS && list[0].args == (MAX_DEBUGGED_PROGRAMS + 1).to!string);
}
