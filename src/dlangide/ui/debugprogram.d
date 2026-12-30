/// Debug > Debug another program: a program that no project of the workspace builds (#891)
module dlangide.ui.debugprogram;

import dlangui;
import dlangui.dialogs.dialog;
import dlangui.dialogs.filedlg : DirEditLine, FileNameEditLine;
import dlangide.workspace.idesettings : DebuggedProgram;

import std.path : absolutePath, baseName, buildNormalizedPath, dirName;
import std.string : strip;
import std.utf : toUTF8, toUTF32;

/// `program` as it is started: full paths, the program's folder if there is no working directory. `error`: the id of the
/// message if it can't be started, else null
DebuggedProgram checkedProgram(const DebuggedProgram program, out string error) {
    import std.file : exists, isDir, isFile;
    DebuggedProgram res = program;
    res.file = program.file.strip;
    res.dir = program.dir.strip;
    if (!res.file.length || !exists(res.file) || !isFile(res.file)) {
        error = "ERROR_CANNOT_FIND_EXEC";
        return res;
    }
    res.file = buildNormalizedPath(absolutePath(res.file));
    if (!res.dir.length)
        res.dir = dirName(res.file);
    if (!exists(res.dir) || !isDir(res.dir)) {
        error = "ERROR_CANNOT_FIND_WORKING_DIR";
        return res;
    }
    res.dir = buildNormalizedPath(absolutePath(res.dir));
    return res;
}

/// "app --x (/home/me/project/bin)": an item of the list of programs
private dstring programLabel(const DebuggedProgram program) {
    return (baseName(program.file) ~ (program.args.length ? " " ~ program.args : "") ~ " (" ~ dirName(program.file) ~ ")").toUTF32;
}

/// asks for the program, its arguments and its working directory; the last programs can be chosen
class DebugProgramDialog : Dialog {
    /// called with the checked program when the dialog closes with OK
    void delegate(DebuggedProgram program) start;

    private const(DebuggedProgram)[] _recent;
    private ComboBox _list; // null if there are none
    private bool _filling;
    private FileNameEditLine _file;
    private EditLine _args;
    private DirEditLine _dir;
    private TextWidget _status;

    /// `recent`: the last one first; it is shown
    this(Window parent, const(DebuggedProgram)[] recent) {
        import dlangide.ui.frame : userDialogPopupFlag;
        super(UIString.fromId("DEBUG_PROGRAM_TITLE"c), parent, DialogFlag.Modal | userDialogPopupFlag); // size: measured
        _recent = recent;
        dialogResult = delegate(Dialog dlg, const Action result) {}; // see `close`
    }

    override void initialize() {
        super.initialize();
        layoutWidth = FILL_PARENT;
        padding(Rect(4, 4, 4, 4));
        auto table = new TableLayout("debugProgram");
        table.colCount = 2;
        table.layoutWidth(FILL_PARENT).margins(4.pointsToPixels);
        immutable int fieldWidth = WIDGET_STYLE_CONSOLE ? 50 : 420.scaledPixels;
        void addRow(string label, Widget widget) {
            table.addChild(new TextWidget(null, UIString.fromId(label)));
            // not as wide as the longest path in the list
            widget.layoutWidth(FILL_PARENT).minWidth(fieldWidth).maxWidth(fieldWidth);
            table.addChild(widget);
        }
        if (_recent.length) {
            dstring[] labels;
            foreach (ref program; _recent)
                labels ~= programLabel(program);
            _list = new ComboBox("recentPrograms", labels);
            _list.selectedItemIndex = 0;
            _list.itemClick = delegate(Widget source, int index) {
                if (index >= 0)
                    fill(_recent[index]);
                return true;
            };
            addRow("DEBUG_PROGRAM_RECENT", _list);
        }
        _file = new FileNameEditLine("programFile");
        _file.caption = UIString.fromId("DEBUG_PROGRAM_TITLE"c).value;
        _args = new EditLine("programArgs");
        _dir = new DirEditLine("programDir");
        addRow("DEBUG_PROGRAM_FILE", _file);
        addRow("OPTION_COMMAND_LINE", _args);
        addRow("OPTION_WORKING_DIR", _dir);
        addChild(table);
        _status = new TextWidget("status", UIString.fromId("DEBUG_PROGRAM_DIR_HINT"c));
        _status.layoutWidth(FILL_PARENT).margins(4.pointsToPixels);
        addChild(_status);
        addChild(createButtonsPanel([ACTION_OK, ACTION_CANCEL], 0, 0));

        _file.setDefaultPopupMenu();
        _args.setDefaultPopupMenu();
        _dir.setDefaultPopupMenu();
        // not their enterKey: they call it also for the release of the Enter that opened the dialog from the menu; the
        // dialog handles Enter
        void edited(EditableContent source) {
            if (_list && !_filling)
                _list.text = ""d; // none selected: each item can be chosen again
        }
        _file.contentChange = &edited;
        _args.contentChange = &edited;
        _dir.contentChange = &edited;
        if (_recent.length)
            fill(_recent[0]);
    }

    override void onShow() {
        super.onShow();
        _file.childById("FileNameEditLine_edFileName").setFocus();
    }

    private void fill(const DebuggedProgram program) {
        _filling = true;
        scope (exit) _filling = false;
        _file.text = program.file.toUTF32;
        _args.text = program.args.toUTF32;
        _dir.text = program.dir.toUTF32;
    }

    /// stays open if the program can't be started
    override void close(const Action action) {
        if (!action || action.id != StandardAction.Ok) {
            super.close(action);
            return;
        }
        string error;
        auto program = checkedProgram(DebuggedProgram(_file.text.toUTF8, _args.text.toUTF8, _dir.text.toUTF8), error);
        if (error) {
            _status.text = UIString.fromId(error);
            _status.textColor = 0xFF0000;
            return;
        }
        auto callback = start;
        super.close(action); // destroys the dialog
        if (callback)
            callback(program);
    }
}

unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    string dir = buildNormalizedPath(tempDir, "dlangide-debugprogram-test-" ~ thisProcessID.to!string);
    mkdirRecurse(buildPath(dir, "bin"));
    scope (exit)
        if (exists(dir))
            rmdirRecurse(dir);
    string app = buildPath(dir, "bin", "app");
    write(app, "");
    string error;
    auto program = checkedProgram(DebuggedProgram(" " ~ buildPath(dir, "bin", "..", "bin", "app") ~ " ", " -x 'a b'", ""), error);
    assert(!error && program == DebuggedProgram(app, " -x 'a b'", buildPath(dir, "bin")), program.to!string);
    assert(checkedProgram(DebuggedProgram(app, "", dir), error).dir == dir && !error);
    checkedProgram(DebuggedProgram(app, "", buildPath(dir, "none")), error);
    assert(error == "ERROR_CANNOT_FIND_WORKING_DIR");
    foreach (file; ["", dir, app ~ "2"]) {
        checkedProgram(DebuggedProgram(file, "", ""), error);
        assert(error == "ERROR_CANNOT_FIND_EXEC", file);
    }
    assert(programLabel(DebuggedProgram(app, "-x")) == ("app -x (" ~ buildPath(dir, "bin") ~ ")").toUTF32);
}
