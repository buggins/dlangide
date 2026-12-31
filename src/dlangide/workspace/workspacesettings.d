module dlangide.workspace.workspacesettings;

import dlangui.core.settings;
import dlangui.core.i18n;
import ddebug.common.debugger;
import dlangide.workspace.project;
import dlangide.workspace.settingsmerge;

import std.algorithm : equal;

/// local settings for workspace (not supposed to put under source control)
class WorkspaceSettings : SharedSettingsFile {

    this(string filename) {
        super(filename);
    }

    /// a workspace without a file yet keeps its settings in memory: they are saved together with it
    override bool save(string filename = null, bool pretty = true) {
        if (!filename.length && !_filename.length)
            return false;
        return super.save(filename, pretty);
    }

    private Breakpoint[] _breakpoints;
    private EditorBookmark[] _bookmarks;
    /// Last opened files in workspace
    private WorkspaceFile[] _files;

    private string _startupProjectName;
    private int _buildConfiguration;

    @property int buildConfiguration() {
        return _buildConfiguration;
    }
    @property void buildConfiguration(int config) {
        _setting.setInteger("buildConfiguration", config);
        _buildConfiguration = config;
        save();
    }

    @property string startupProjectName() {
        return _startupProjectName;
    }
    @property void startupProjectName(string s) {
        if (!s.equal(_startupProjectName)) {
            _startupProjectName = s;
            _setting["startupProject"] = s;
            save();
        }
    }

    /// Last opened files in workspace    
    @property WorkspaceFile[] files() {
        return _files;
    }
    
    /// Last opened files in workspace
    @property void files(WorkspaceFile[] fs) {
        _files = fs;
        // Save to settings file
        Setting obj = _setting.settingByPath("files", SettingType.ARRAY);
        obj.clear(SettingType.ARRAY);
        int index = 0;
        foreach(file; fs) {
            Setting single = new Setting();
            single.setString("file", file.filename);
            single.setInteger("column", file.column);
            single.setInteger("row", file.row);
            obj[index++] = single;
        }
    }

    /// list of expanded workspace explorer items
    @property string[] expandedItems() {
        Setting obj = _setting.settingByPath("expandedItems", SettingType.ARRAY);
        return obj.strArray;
    }

    /// update list of expanded workspace explorer items
    @property void expandedItems(string[] items) {
        Setting obj = _setting.settingByPath("expandedItems", SettingType.ARRAY);
        obj.strArray = items;
    }

    /// the recently closed files, the last closed first (File > Recently closed files, #331)
    @property string[] closedFiles() {
        Setting obj = _setting.settingByPath("closedFiles", SettingType.ARRAY);
        return obj.strArray;
    }

    /// update the recently closed files (#331)
    @property void closedFiles(string[] files) {
        Setting obj = _setting.settingByPath("closedFiles", SettingType.ARRAY);
        obj.strArray = files;
    }

    /// the debugger's watch expressions (#650)
    @property string[] watchExpressions() {
        Setting obj = _setting.settingByPath("watchExpressions", SettingType.ARRAY);
        return obj.strArray;
    }

    /// update the debugger's watch expressions (#650)
    @property void watchExpressions(string[] expressions) {
        Setting obj = _setting.settingByPath("watchExpressions", SettingType.ARRAY);
        obj.strArray = expressions;
    }

    /// last selected workspace item in workspace explorer
    @property string selectedWorkspaceItem() {
        Setting obj = _setting.settingByPath("selectedWorkspaceItem", SettingType.STRING);
        return obj.str;
    }

    /// update last selected workspace item in workspace explorer
    @property void selectedWorkspaceItem(string item) {
        Setting obj = _setting.settingByPath("selectedWorkspaceItem", SettingType.STRING);
        obj.str = item;
    }

    void setBreakpoints(Breakpoint[] bps) {
        Setting obj = _setting.settingByPath("breakpoints", SettingType.ARRAY);
        obj.clear(SettingType.ARRAY);
        int index = 0;
        foreach(bp; bps) {
            if (bp.isTemporary)
                continue;
            Setting bpObj = new Setting();
            bpObj.setInteger("id", bp.id);
            bpObj.setString("file", bp.file);
            bpObj.setInteger("line", bp.line);
            bpObj.setBoolean("enabled", bp.enabled);
            if (bp.condition.length)
                bpObj.setString("condition", bp.condition); // (#78)
            bpObj.setString("projectName", bp.projectName);
            bpObj.setString("projectFilePath", bp.projectFilePath);
            if (bp.dependencyVersion.length)
                bpObj.setString("dependencyVersion", bp.dependencyVersion); // (#700)
            // a file without a project (the standard library, any file); others follow their project (#690)
            if (!bp.projectName.length && bp.fullFilePath.length)
                bpObj.setString("fullFilePath", bp.fullFilePath);
            obj[index++] = bpObj;
        }
        _breakpoints = bps;
        //save();
    }

    void setBookmarks(EditorBookmark[] bps) {
        Setting obj = _setting.settingByPath("bookmarks", SettingType.ARRAY);
        obj.clear(SettingType.ARRAY);
        int index = 0;
        foreach(bp; bps) {
            Setting bpObj = new Setting();
            bpObj.setString("file", bp.file);
            bpObj.setInteger("line", bp.line);
            bpObj.setString("projectName", bp.projectName);
            bpObj.setString("projectFilePath", bp.projectFilePath);
            if (bp.dependencyVersion.length)
                bpObj.setString("dependencyVersion", bp.dependencyVersion);
            // a file without a project (the standard library, any file); others follow their project (#699)
            if (!bp.projectName.length && bp.fullFilePath.length)
                bpObj.setString("fullFilePath", bp.fullFilePath);
            obj[index++] = bpObj;
        }
        _bookmarks = bps;
        //save();
    }

    Breakpoint[] getBreakpoints() {
        return _breakpoints;
    }

    /// writes the breakpoints to the settings again, e.g. after their enabled state changed (#78)
    void updateBreakpoints() {
        setBreakpoints(_breakpoints);
    }

    /// removes the breakpoints `bps` (the same objects) (#78)
    void removeBreakpoints(Breakpoint[] bps) {
        import std.algorithm : canFind;
        Breakpoint[] rest;
        foreach (bp; _breakpoints)
            if (!bps.canFind!((a, b) => a is b)(bp))
                rest ~= bp;
        setBreakpoints(rest);
    }

    EditorBookmark[] getBookmarks() {
        return _bookmarks;
    }

    /// writes the bookmarks to the settings again, e.g. after their project names were converted (#699)
    void updateBookmarks() {
        setBookmarks(_bookmarks);
    }

    /// override to do something after loading - e.g. set defaults
    override void afterLoad() {
        _startupProjectName = _setting.getString("startupProject");
        // Loading breakpoints
        Setting obj = _setting.settingByPath("breakpoints", SettingType.ARRAY);
        _breakpoints = null;
        int maxBreakpointId = 0;
        for (int i = 0; i < obj.length; i++) {
            Breakpoint bp = new Breakpoint();
            Setting item = obj[i];
            bp.id = cast(int)item.getInteger("id");
            bp.file = item.getString("file");
            bp.projectName = item.getString("projectName");
            bp.projectFilePath = item.getString("projectFilePath");
            bp.fullFilePath = item.getString("fullFilePath"); // (#690)
            bp.dependencyVersion = item.getString("dependencyVersion"); // (#700)
            bp.line = cast(int)item.getInteger("line");
            bp.enabled = item.getBoolean("enabled");
            bp.condition = item.getString("condition");
            if (bp.id > maxBreakpointId)
                maxBreakpointId = bp.id;
            _breakpoints ~= bp;
        }
        // never lower: breakpoints set without a workspace keep their numbers (#891)
        if (_nextBreakpointId <= maxBreakpointId)
            _nextBreakpointId = maxBreakpointId + 1;
        // Loading bookmarks
        obj = _setting.settingByPath("bookmarks", SettingType.ARRAY);
        _bookmarks = null;
        for (int i = 0; i < obj.length; i++) {
            EditorBookmark bp = new EditorBookmark();
            Setting item = obj[i];
            bp.file = item.getString("file");
            bp.projectName = item.getString("projectName");
            bp.projectFilePath = item.getString("projectFilePath");
            bp.fullFilePath = item.getString("fullFilePath"); // (#699)
            bp.dependencyVersion = item.getString("dependencyVersion"); // (#699)
            bp.line = cast(int)item.getInteger("line");
            _bookmarks ~= bp;
        }
        // Loading files
        _files = null;
        obj = _setting.settingByPath("files", SettingType.ARRAY);
        for (int i = 0; i < obj.length; i++) {
            Setting item = obj[i];
            WorkspaceFile file = new WorkspaceFile;
            file.filename(item.getString("file"));
            file.column(cast(int)item.getInteger("column"));
            file.row(cast(int)item.getInteger("row"));
            _files ~= file;
        }
        _buildConfiguration = cast(int)_setting.getInteger("buildConfiguration", 0);
        // another number, e.g. a build type of a later version: Debug
        import dlangide.workspace.workspace : buildType;
        _buildConfiguration = buildType(_buildConfiguration).config;
    }

    override protected void setDefaults() {
    }

}

/// Description for workspace file
class WorkspaceFile {
    /// File name with full path
    private string _filename;
    /// Cursor position column
    private int _column;
    /// Cursor position row
    private int _row;
    
    @property string filename() {
        return _filename;
    }
    @property void filename(string _fn) {
        this._filename = _fn;
    }
    
    @property int column() {
        return _column;
    }
    @property void column(int col) {
        _column = col;
    }
     
    @property int row() {
        return _row;
    }
    @property void row(int r) {
        _row = r;
    }
}

// the breakpoints are removed and written to the settings (#78)
unittest {
    auto settings = new WorkspaceSettings(null);
    Breakpoint bp(int line) {
        Breakpoint b = new Breakpoint();
        b.projectName = "p";
        b.projectFilePath = "source/app.d";
        b.line = line;
        return b;
    }
    auto b1 = bp(1), b2 = bp(2), b3 = bp(3);
    settings.setBreakpoints([b1, b2, b3]);
    settings.removeBreakpoints([b3, b1]);
    assert(settings.getBreakpoints() == [b2]);
    Setting saved = settings.setting.settingByPath("breakpoints", SettingType.ARRAY);
    assert(saved.length == 1 && saved[0].getInteger("line") == 2 && saved[0].getBoolean("enabled"));
    // those of an AI agent's debug session aren't saved (#807)
    b1.isTemporary = true;
    settings.setBreakpoints([b1, b2]);
    assert(settings.getBreakpoints() == [b1, b2] && saved.length == 1 && saved[0].getInteger("line") == 2);
    settings.removeBreakpoints([b1]);
    b2.enabled = false;
    settings.updateBreakpoints();
    assert(!settings.setting.settingByPath("breakpoints", SettingType.ARRAY)[0].getBoolean("enabled", true));
    settings.removeBreakpoints(null);
    assert(settings.getBreakpoints() == [b2]);
    // the condition is saved and loaded (#78 part 2)
    b2.condition = `s == "x"`;
    settings.updateBreakpoints();
    settings.afterLoad();
    Breakpoint[] loaded = settings.getBreakpoints();
    assert(loaded.length == 1 && loaded[0] !is b2 && loaded[0].condition == `s == "x"` && loaded[0].line == 2);
}

// loading a workspace doesn't give out the numbers of breakpoints set without a workspace again (#891)
unittest {
    auto first = new Breakpoint(), second = new Breakpoint();
    auto settings = new WorkspaceSettings(null);
    settings.afterLoad(); // no breakpoints
    auto third = new Breakpoint();
    assert(third.id > second.id && second.id > first.id);
}
