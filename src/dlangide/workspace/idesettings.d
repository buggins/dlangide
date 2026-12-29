module dlangide.workspace.idesettings;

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

class IDESettings : SettingsFile {

    /// the settings as they were loaded or last saved: save() writes the differences
    private Setting _saved;

    this(string filename) {
        super(filename);
    }

    /// the last load() couldn't read the file, or there was none
    private bool _loadFailed;
    /// the lock of lockFile() is held
    private bool _locked;
    /// the lock wasn't free in time: the next saves, e.g. while the IDE is closed, don't wait again
    private bool _lockTimedOut;

    override bool load(string filename = null) {
        immutable bool res = super.load(filename);
        _loadFailed = !res;
        _saved = _setting.clone();
        return res;
    }

    /// Writes what was changed in this IDE; what another one has saved in the meantime stays (#850). It isn't used here before
    /// the next start
    override bool save(string filename = null, bool pretty = true) {
        if (filename !is null)
            _filename = filename;
        auto _ = lockFile();
        auto file = new SettingsFile(_filename);
        if (file.loaded && _saved)
            mergeChanges(_saved, _setting, file.setting);
        else // there is no file, or it can't be read: then save() keeps a copy of it
            file.replaceSetting(_setting.clone());
        if (!file.save(null, pretty))
            return false;
        _saved = _setting.clone();
        updateModificationTime();
        afterSave();
        return true;
    }

    /// keeps other IDEs from saving until the result is destroyed, see lockSettingsFile(); waits for them only once
    private auto lockFile() {
        import std.stdio : File;

        static struct Lock {
            private File _file;
            private IDESettings _owner;
            @disable this(this);
            ~this() {
                if (_owner)
                    _owner._locked = false;
            }
        }
        if (_locked) // on Posix, closing a second File would unlock the first one
            return Lock();
        bool free;
        File file = lockSettingsFile(_filename, !_lockTimedOut, free);
        _lockTimedOut = !free;
        _locked = true;
        return Lock(file, this);
    }

    override void updateDefaults() {
        setDefaults();
        // not changes of the user: if the file is there later, save() must not replace its settings with them
        if (_loadFailed)
            _saved = _setting.clone();
        _loadFailed = false;
    }

    private void setDefaults() {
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
        return terminalSettings.getString("executable", "xterm");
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
        // written also if it is the list that this IDE knew: another one may have changed the order
        _saved.objectByPath("history", true).remove("recentWorkspaces");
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
    assert(!first._locked);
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
