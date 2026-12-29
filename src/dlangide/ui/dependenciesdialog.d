/// The Dependencies dialog (#844): versions and local folders of a project's dependencies
module dlangide.ui.dependenciesdialog;

import dlangui;
import dlangui.dialogs.dialog;
import dlangui.dialogs.filedlg;
import dlangui.widgets.lists : StringListWidget;
import dlangui.widgets.treegrid;
import dlangide.ui.messages : trMsg;
import dlangide.workspace.dependencylist;
import dlangide.workspace.project : dependencyVersionLabel, DubPackageFinder;
import dlangide.workspace.selections;

import std.conv : to;
import std.path : buildNormalizedPath, dirName;
import std.utf : toUTF8, toUTF32;

private enum Column { name, selection, used, note }

private enum DIALOG_WIDTH = 750;
private enum VERSION_DIALOG_WIDTH = 450;

/// a text of several lines. A dialog measures its content without a limit: the text would be one long line
private TextWidget wrappedText(string id, dstring text, int dialogWidth) {
    auto res = new MultilineTextWidget(id, text);
    res.layoutWidth(FILL_PARENT).maxWidth(scaledPixels(dialogWidth - 30));
    return res;
}

/// what is selected, as shown
dstring selectionLabel(ref const Dependency d) {
    if (d.reset || !d.current.name)
        return UIString.fromId("DEPENDENCIES_BY_DUB"c).value;
    final switch (d.current.kind) {
        case DependencySelection.Kind.release:
        case DependencySelection.Kind.path:
            return d.current.value.toUTF32;
        case DependencySelection.Kind.repository:
            return (d.current.repository ~ " " ~ dependencyVersionLabel(d.current.value)).toUTF32;
        case DependencySelection.Kind.other:
            return "?"d;
    }
}

/// `~>1.2.0 (app)`: what the packages ask for
dstring requirementsLabel(const(VersionRequirement)[] requirements) {
    dstring res;
    foreach (ref r; requirements)
        res ~= (res.length ? ", "d : ""d) ~ (r.range ~ " (" ~ r.from ~ ")").toUTF32;
    return res;
}

private dstring noteOf(ref const Dependency d) {
    dstring res = d.changed ? UIString.fromId("DEPENDENCIES_CHANGED"c).value : null;
    if (d.unmet.length)
        res ~= (res.length ? "; "d : ""d) ~ trMsg("DEPENDENCIES_OUT_OF_RANGE", "range", requirementsLabel(d.unmet));
    return res;
}

/// The changes are in `list` until the dialog closes with OK
class DependenciesDialog : Dialog {
    /// called when the dialog closes with OK and something was changed
    void delegate(DependencyList list) apply;

    private DependencyList _list;
    private string _projectDir;
    private TreeGridWidget _grid;
    private TextWidget _hint;
    private Widget[] _buttons; // they need a selected row

    this(Window parent, string projectName, string projectDir, DependencyList list) {
        import dlangide.ui.frame : userDialogPopupFlag;
        super(UIString.fromRaw(trMsg("DEPENDENCIES_TITLE", "project", projectName)), parent,
            DialogFlag.Modal | DialogFlag.Resizable | userDialogPopupFlag, DIALOG_WIDTH, 450);
        _list = list;
        _projectDir = projectDir;
        dialogResult = delegate(Dialog dlg, const Action result) {}; // see `close`
    }

    override void initialize() {
        super.initialize();
        padding(Rect(4, 4, 4, 4));
        _grid = new TreeGridWidget("dependencies");
        _grid.cols = Column.max + 1;
        _grid.treeColumn = Column.name;
        _grid.rowSelect = true;
        _grid.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _grid.setColTitle(Column.name, UIString.fromId("DEPENDENCIES_COL_NAME"c));
        _grid.setColTitle(Column.selection, UIString.fromId("DEPENDENCIES_COL_SELECTION"c));
        _grid.setColTitle(Column.used, UIString.fromId("DEPENDENCIES_COL_USED"c));
        _grid.setColTitle(Column.note, UIString.fromId("DEPENDENCIES_COL_NOTE"c));
        _grid.selectionChange = delegate(TreeItems source, TreeItem item, bool activated) {
            if (activated && item)
                changeVersion();
        };
        addChild(_grid);

        auto row = new HorizontalLayout();
        row.layoutWidth = FILL_PARENT;
        void addButton(string id, string label, void delegate() action) {
            auto button = new Button(id, UIString.fromId(label));
            button.click = delegate(Widget source) {
                action();
                return true;
            };
            row.addChild(button);
            _buttons ~= button;
        }
        addButton("dependency-version", "DEPENDENCIES_CHANGE_VERSION", &changeVersion);
        addButton("dependency-folder", "DEPENDENCIES_LOCAL_FOLDER", &chooseFolder);
        addButton("dependency-reset", "DEPENDENCIES_RESET", &resetSelected);
        addChild(row);

        _hint = wrappedText("dependenciesHint", ""d, DIALOG_WIDTH);
        addChild(_hint);
        addChild(createButtonsPanel([ACTION_OK, ACTION_CANCEL], 0, 0));
        updateList(0);
    }

    override void onShow() {
        super.onShow();
        _grid.setFocus();
    }

    override void close(const Action action) {
        immutable bool ok = action && action.id == StandardAction.Ok && _list.changes.length;
        auto callback = apply;
        auto list = _list;
        super.close(action); // destroys the dialog
        if (ok && callback)
            callback(list);
    }

    /// -1 if no row is selected
    private ptrdiff_t selected() {
        TreeItem item = _grid.items.selectedItem;
        return item ? item.id.to!ptrdiff_t : -1;
    }

    /// shows the list again; `index`: the row to select
    private void updateList(size_t index) {
        _grid.items.clear();
        foreach (i, ref d; _list.items)
            _grid.items.addChild(new TreeGridItem(i.to!string, d.name.toUTF32, [""d, selectionLabel(d),
                UIString.fromId(d.direct ? "DEPENDENCIES_DIRECT"c : "DEPENDENCIES_INDIRECT"c).value, noteOf(d)]));
        _grid.updateRows();
        foreach (column; [Column.selection, Column.used, Column.note])
            _grid.autoFitColumnWidth(column);
        if (index < _grid.items.childCount)
            _grid.selectItem(_grid.items.child(cast(int)index));
        foreach (button; _buttons)
            button.enabled = _grid.items.childCount > 0;
        if (!_grid.items.childCount)
            _hint.text = UIString.fromId("DEPENDENCIES_NONE"c).value;
    }

    private void changeVersion() {
        immutable ptrdiff_t index = selected();
        if (index < 0)
            return;
        const Dependency d = _list.items[index];
        auto finder = new DubPackageFinder(_projectDir);
        scope(exit) destroy(finder);
        auto dlg = new VersionDialog(window, d, finder.downloadedVersions(d.name));
        dlg.chosen = delegate(string ver) {
            void set() {
                _list.set(index, DependencySelection.ofVersion(d.name, ver));
                updateList(index);
            }
            const unmet = d.unmet(ver);
            if (!unmet.length) {
                set();
                return;
            }
            window.showMessageBox(UIString.fromRaw(trMsg("DEPENDENCIES_VERSION_TITLE", "name", d.name)),
                UIString.fromRaw(trMsg("DEPENDENCIES_ASK_OUT_OF_RANGE", "name", d.name, "version", ver, "range", requirementsLabel(unmet))),
                [ACTION_YES, ACTION_NO], 1, delegate(const Action result) {
                    if (result && result.id == StandardAction.Yes)
                        set();
                    return true;
                });
        };
        dlg.show();
    }

    private void chooseFolder() {
        immutable ptrdiff_t index = selected();
        if (index < 0)
            return;
        auto dlg = new FileDialog(UIString.fromRaw(trMsg("DEPENDENCIES_CHOOSE_FOLDER", "name", _list.items[index].name)), window, null,
            DialogFlag.Modal | DialogFlag.Resizable | FileDialogFlag.FileMustExist | FileDialogFlag.SelectDirectory);
        dlg.path = startFolder(_projectDir, _list.items[index].current);
        dlg.dialogResult = delegate(Dialog source, const Action result) {
            if (result && result.id == StandardAction.OpenDirectory)
                setFolder(index, buildNormalizedPath(result.stringParam)); // without the separator at the end
        };
        dlg.show();
    }

    /// takes the dependency from a folder if its package is there; else a message says why not
    package void setFolder(size_t index, string folder) {
        string name = _list.items[index].name;
        string actual;
        dstring error;
        final switch (checkDependencyFolder(folder, name, actual)) {
            case DependencyFolderStatus.ok:
                break;
            case DependencyFolderStatus.noProject:
                error = trMsg("DEPENDENCIES_FOLDER_NO_PROJECT", "folder", folder);
                break;
            case DependencyFolderStatus.noName:
                error = trMsg("DEPENDENCIES_FOLDER_NO_NAME", "folder", folder);
                break;
            case DependencyFolderStatus.otherPackage:
                error = trMsg("DEPENDENCIES_FOLDER_OTHER_PACKAGE", "folder", folder, "actual", actual, "name", name);
                break;
        }
        if (error.length) {
            window.showMessageBox(UIString.fromRaw(trMsg("DEPENDENCIES_CHOOSE_FOLDER", "name", name)), UIString.fromRaw(error));
            return;
        }
        _list.set(index, DependencySelection.ofPath(name, dependencyPath(_projectDir, folder)));
        updateList(index);
        if (isTrackedByGit(_projectDir, "dub.selections.json"))
            _hint.text = UIString.fromId("DEPENDENCIES_TRACKED_HINT"c).value;
    }

    private void resetSelected() {
        immutable ptrdiff_t index = selected();
        if (index < 0)
            return;
        _list.reset(index);
        updateList(index);
    }
}

/// where to look for a local copy: at the current one, else next to the project
private string startFolder(string projectDir, const DependencySelection current) {
    import std.file : exists;
    if (current.kind == DependencySelection.Kind.path && current.value.length) {
        string folder = buildNormalizedPath(projectDir, current.value).dirName;
        if (folder.exists)
            return folder;
    }
    return projectDir.dirName;
}

/// true if git has the file of the folder in its index; false without git
private bool isTrackedByGit(string dir, string file) {
    import std.process : Config, execute;
    try {
        return execute(["git", "ls-files", "--error-unmatch", "--", file], null, Config.suppressConsole, size_t.max, dir).status == 0;
    } catch (Exception e) { // git isn't installed: only a hint is missing
        return false;
    }
}

/// asks for a version: one of the downloaded ones, or any other
private class VersionDialog : Dialog {
    /// called after the dialog closed with OK
    void delegate(string ver) chosen;

    private const Dependency _dependency;
    private string[] _versions;
    private EditLine _edit;
    private TextWidget _status;

    this(Window parent, const Dependency dependency, string[] versions) {
        import dlangide.ui.frame : userDialogPopupFlag;
        super(UIString.fromRaw(trMsg("DEPENDENCIES_VERSION_TITLE", "name", dependency.name)), parent,
            DialogFlag.Modal | DialogFlag.Resizable | userDialogPopupFlag, VERSION_DIALOG_WIDTH, 350);
        _dependency = dependency;
        _versions = versions;
        dialogResult = delegate(Dialog dlg, const Action result) {}; // see `close`
    }

    override void initialize() {
        super.initialize();
        padding(Rect(4, 4, 4, 4));
        if (_dependency.requirements.length) {
            addChild(wrappedText(null, trMsg("DEPENDENCIES_ASKED", "range", requirementsLabel(_dependency.requirements)),
                VERSION_DIALOG_WIDTH));
        }
        immutable bool hasVersion = _dependency.current.kind == DependencySelection.Kind.release;
        _edit = new EditLine("dependencyVersion", hasVersion ? _dependency.current.value.toUTF32 : ""d);
        _edit.layoutWidth = FILL_PARENT;
        // no `enterKey` handler: it would also get the release of the Enter that opened this dialog. The dialog handles Enter
        addChild(_edit);
        addChild(wrappedText(null, trMsg(_versions.length ? "DEPENDENCIES_DOWNLOADED" : "DEPENDENCIES_NOT_DOWNLOADED"),
            VERSION_DIALOG_WIDTH));
        dstring[] labels;
        int current = -1;
        foreach (i, v; _versions) {
            labels ~= v.toUTF32 ~ (_dependency.unmet(v).length ? "   "d ~ trMsg("DEPENDENCIES_DOES_NOT_FIT") : ""d);
            if (hasVersion && v == _dependency.current.value)
                current = cast(int)i;
        }
        auto list = new StringListWidget("dependencyVersions", labels);
        list.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        if (current >= 0)
            list.selectedItemIndex = current;
        list.itemSelected = delegate(Widget source, int index) {
            if (index >= 0 && index < _versions.length)
                _edit.text = _versions[index].toUTF32;
            return true;
        };
        addChild(list);
        _status = wrappedText("dependencyVersionStatus", ""d, VERSION_DIALOG_WIDTH);
        addChild(_status);
        addChild(createButtonsPanel([ACTION_OK, ACTION_CANCEL], 0, 0));
    }

    override void onShow() {
        super.onShow();
        _edit.selectAll();
        _edit.setFocus();
    }

    override void close(const Action action) {
        import std.string : strip;
        string ver;
        if (action && action.id == StandardAction.Ok) {
            ver = _edit.text.toUTF8.strip;
            if (!isSelectableVersion(ver)) {
                _status.text = UIString.fromId("DEPENDENCIES_NOT_A_VERSION"c).value;
                return; // the dialog stays
            }
        }
        auto callback = chosen;
        super.close(action);
        if (ver.length && callback)
            callback(ver);
    }
}

unittest {
    alias S = DependencySelection;
    alias R = VersionRequirement;
    assert(requirementsLabel([R("app", "~>1.0.0"), R("lib", "*")]) == "~>1.0.0 (app), * (lib)"d);
    auto list = new DependencyList([S.ofVersion("a", "1.0.0"), S.ofPath("b", "../b"),
        S("c", S.Kind.repository, "3164e4f22e9b6e718e15799178bbc2f88751bf7e", "git+https://x/c.git")],
        ["a": [R("app", "~>2.0.0")], "d": [R("app", "*")]], null);
    dstring[] labels;
    foreach (ref d; list.items)
        labels ~= selectionLabel(d);
    assert(labels[0 .. 3] == ["1.0.0"d, "../b"d, "git+https://x/c.git 3164e4f2"d]);
    assert(labels[3] == UIString.fromId("DEPENDENCIES_BY_DUB"c).value);
    import std.file : tempDir;
    string project = buildNormalizedPath(tempDir, "nothing", "app");
    assert(startFolder(project, S.ofVersion("a", "1.0.0")) == project.dirName);
    assert(startFolder(project, S.ofPath("a", "../../a")) == buildNormalizedPath(tempDir));
    assert(startFolder(project, S.ofPath("a", "../gone/a")) == project.dirName);
    assert(noteOf(list.items[0]).length && !noteOf(list.items[1]).length);
}
