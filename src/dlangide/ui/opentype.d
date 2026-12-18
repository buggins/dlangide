/**
    The Open Type dialog (#750, Navigate > Open Type, Ctrl+Shift+T): a filter and the types of the workspace, its
    dependencies and the compiler's imports whose names match, collected in the DCD thread; Enter or a double click
    opens the declaration.
*/
module dlangide.ui.opentype;

import dlangui;
import dlangui.dialogs.dialog;
import dlangui.widgets.treegrid;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.typeindex;
import dlangide.ui.messages : trMsg;

import std.conv : to;
import std.path : baseName;
import std.utf : toUTF8, toUTF32;

/// the columns
private enum Column { name, module_, file }

/// the most rows shown: type more to narrow the list
enum OPEN_TYPE_MAX_SHOWN = 500;
/// the most recently opened types kept (shown while the filter is empty)
enum OPEN_TYPE_MAX_RECENT = 10;

/// the types opened with the dialog in this run, most recent first (UI thread)
private TypeDeclaration[] recentTypes;

/**
    The entries shown for an empty filter: the recently opened types, each as found in `types` (its line may have
    moved, `findCurrent`); when the list is complete (`complete`), a type no longer found is left out.
*/
TypeDeclaration[] currentRecentTypes(const(TypeDeclaration)[] recent, const(IndexedType)[] types, bool complete) {
    TypeDeclaration[] res;
    foreach (ref r; recent) {
        if (const(TypeDeclaration)* t = findCurrent(r, types)) {
            // two entries can end up at the same declaration (one of two overloads deleted): once
            bool listed;
            foreach (ref x; res)
                listed = listed || sameDeclaration(x, *t);
            if (!listed)
                res ~= *t;
        } else if (!complete) {
            res ~= r;
        }
    }
    return res;
}

/// true if two lists of rows show the same declarations in the same order
bool sameRows(const(TypeDeclaration)[] a, const(TypeDeclaration)[] b) {
    if (a.length != b.length)
        return false;
    foreach (i; 0 .. a.length)
        if (!sameDeclaration(a[i], b[i]))
            return false;
    return true;
}

class OpenTypeDialog : Dialog {
    /// called with the chosen type when the dialog closes with Open
    void delegate(TypeDeclaration type) openType;

    protected DCDInterface _dcd;
    protected string[] _importPaths;
    protected string[] _files;
    protected EditLine _filter;
    protected TreeGridWidget _grid;
    protected TextWidget _status;
    protected DCDTask _task;
    /// all types received so far
    protected IndexedType[] _types;
    /// the rows of the grid
    protected TypeDeclaration[] _shown;
    protected bool _loading;
    protected size_t _filesDone;
    protected size_t _filesTotal;
    /// the user selected a row (arrows, click) since the filter changed: the list keeps it selected while it grows;
    /// else the first row, the best match, is selected
    protected bool _userSelected;
    /// `updateList` is filling the grid (its selection changes are not the user's)
    protected bool _updating;

    this(Window parent, DCDInterface dcd, string[] importPaths, string[] files) {
        import dlangide.ui.frame : userDialogPopupFlag;
        super(UIString.fromId("OPEN_TYPE_TITLE"c), parent, DialogFlag.Modal | DialogFlag.Resizable | userDialogPopupFlag,
            700, 450);
        _dcd = dcd;
        _importPaths = importPaths;
        _files = files;
        // `close` calls `openType`: the result isn't dispatched to the main window (its Open would mean a file)
        dialogResult = delegate(Dialog dlg, const Action result) {};
    }

    ~this() {
        if (inGCFinalizer())
            return;
        cancelTask();
    }

    override void initialize() {
        super.initialize();
        padding(Rect(4, 4, 4, 4));
        _filter = new EditLine("openTypeFilter");
        _filter.layoutWidth = FILL_PARENT;
        _filter.contentChange = delegate(EditableContent source) {
            _userSelected = false;
            updateList();
        };
        // Enter opens the selected type; the arrows and page keys move in the list
        _filter.enterKey = delegate(EditWidgetBase editor) {
            close(_buttonActions[0]);
            return true;
        };
        _filter.keyEvent = delegate(Widget source, KeyEvent event) {
            if (!event.noModifiers)
                return false;
            switch (event.keyCode) {
                case KeyCode.UP:
                case KeyCode.DOWN:
                case KeyCode.PAGEUP:
                case KeyCode.PAGEDOWN:
                    _grid.onKeyEvent(event);
                    return true;
                default:
                    return false;
            }
        };
        addChild(_filter);

        _grid = new TreeGridWidget("openTypeList");
        _grid.cols = 3;
        _grid.treeColumn = Column.name;
        _grid.rowSelect = true;
        _grid.layoutWidth = FILL_PARENT;
        _grid.layoutHeight = FILL_PARENT;
        _grid.setColTitle(Column.name, UIString.fromId("OPEN_TYPE_COL_NAME"c));
        _grid.setColTitle(Column.module_, UIString.fromId("OPEN_TYPE_COL_MODULE"c));
        _grid.setColTitle(Column.file, UIString.fromId("OPEN_TYPE_COL_FILE"c));
        // Enter or a double click in the list opens the type
        _grid.selectionChange = delegate(TreeItems source, TreeItem item, bool activated) {
            if (activated && item)
                close(_buttonActions[0]);
            else if (!_updating)
                _userSelected = true;
        };
        addChild(_grid);

        _status = new TextWidget("openTypeStatus", ""d);
        _status.layoutWidth = FILL_PARENT;
        addChild(_status);

        addChild(createButtonsPanel([ACTION_OPEN, ACTION_CANCEL], 0, 0));
        startLoading();
        updateList();
    }

    override void onShow() {
        super.onShow();
        _filter.setFocus();
    }

    /// the type of the selected row; false if no row is selected
    bool selectedType(out TypeDeclaration type) {
        TreeItem item = _grid.items.selectedItem;
        if (!item)
            return false;
        size_t index = item.id.to!size_t;
        if (index >= _shown.length)
            return false;
        type = _shown[index];
        return true;
    }

    override void close(const Action action) {
        TypeDeclaration chosen;
        void delegate(TypeDeclaration) callback;
        if (action && action.id == StandardAction.Open) {
            if (!selectedType(chosen))
                return; // nothing to open yet: the dialog stays
            callback = openType;
        }
        cancelTask();
        super.close(action);
        if (callback) {
            // the entries at their current lines first, so the chosen one replaces its own entry
            recentTypes = withRecent(currentRecentTypes(recentTypes, _types, !_loading), chosen, OPEN_TYPE_MAX_RECENT);
            callback(chosen);
        }
    }

    protected void startLoading() {
        _loading = true;
        CollectTypesCallbacks callbacks;
        callbacks.onProgress = &onTypes;
        callbacks.onFinished = &onLoaded;
        _task = _dcd.listTypes(_parentWindow, _importPaths, _files, callbacks);
    }

    protected void cancelTask() {
        if (_task) {
            _task.cancel();
            _task = null;
        }
        _loading = false;
    }

    protected void onTypes(TypeDeclaration[] types, size_t done, size_t total) {
        foreach (t; types)
            _types ~= indexed(t);
        _filesDone = done;
        _filesTotal = total;
        updateList();
    }

    protected void onLoaded() {
        _task = null;
        _loading = false;
        updateList();
    }

    /**
        Fills the list for the filter. The grid is filled again only if its rows change (a rebuild resets the scroll
        position and can split a double click); the row the user selected stays selected if it is still shown, else
        the first row is selected.
    */
    protected void updateList() {
        TypeDeclaration selected;
        bool keepSelection = _userSelected && _shown.length && selectedType(selected);
        string filter = _filter.text.toUTF8;
        size_t total;
        TypeDeclaration[] rows;
        if (filter.length) {
            foreach (i; filterTypes(_types, filter, OPEN_TYPE_MAX_SHOWN, total))
                rows ~= _types[i].type;
        } else {
            rows = currentRecentTypes(recentTypes, _types, !_loading);
            total = rows.length;
        }
        if (sameRows(rows, _shown) && (_userSelected || !_shown.length || _grid.items.selectedItem is _grid.items.child(0))) {
            updateStatus(filter, total);
            return;
        }
        _shown = rows;
        _updating = true;
        scope (exit)
            _updating = false;
        _userSelected = false;
        _grid.items.clear();
        TreeItem toSelect;
        foreach (i, ref t; _shown) {
            // a cell per column: the tree column's cell is unused (the item's label is shown there)
            auto item = new TreeGridItem(i.to!string, t.name.toUTF32,
                [""d, t.qualifier.toUTF32, t.fileName.baseName.toUTF32 ~ ":" ~ (t.line + 1).to!dstring],
                kindIcon(t.kind));
            _grid.items.addChild(item);
            if (keepSelection && !toSelect && sameDeclaration(t, selected))
                toSelect = item;
        }
        // the tree column follows its widest row; the others are measured (at most OPEN_TYPE_MAX_SHOWN rows), after
        // the grid takes the new rows (else it would measure the old ones)
        _grid.updateRows();
        _grid.autoFitColumnWidth(Column.module_);
        _grid.autoFitColumnWidth(Column.file);
        // the user's row, still shown: still the user's choice
        _userSelected = toSelect !is null;
        if (!toSelect && _shown.length)
            toSelect = _grid.items.child(0);
        if (toSelect)
            _grid.selectItem(toSelect);
        updateStatus(filter, total);
    }

    protected void updateStatus(string filter, size_t total) {
        dstring text;
        if (_loading)
            text = _filesTotal ? trMsg("OPEN_TYPE_LOADING", "done", _filesDone, "total", _filesTotal)
                : UIString.fromId("OPEN_TYPE_LISTING"c).value;
        else if (!filter.length)
            text = UIString.fromId(_shown.length ? "OPEN_TYPE_RECENT"c : "OPEN_TYPE_HINT"c).value;
        else if (!total)
            text = UIString.fromId("OPEN_TYPE_NO_MATCH"c).value;
        else if (total > _shown.length)
            text = trMsg("OPEN_TYPE_MATCHES_LIMITED", "shown", _shown.length, "count", total);
        else
            text = trMsg("OPEN_TYPE_MATCHES", "count", total);
        _status.text = text;
    }
}

unittest {
    auto a = TypeDeclaration("A", TypeKind.class_, "m", "a.d", 1);
    auto b = TypeDeclaration("B", TypeKind.struct_, "m", "b.d", 2);
    auto movedB = b;
    movedB.line = 7;
    IndexedType[] loaded = [indexed(movedB)];
    // while loading: B as found now, A as remembered
    TypeDeclaration[] res = currentRecentTypes([a, b], loaded, false);
    assert(res.length == 2 && res[0].name == "A" && res[0].line == 1 && res[1].name == "B" && res[1].line == 7);
    // complete: A is gone
    res = currentRecentTypes([a, b], loaded, true);
    assert(res.length == 1 && res[0].name == "B" && res[0].line == 7);
    // two overloads, one deleted: listed once
    auto c1 = TypeDeclaration("C", TypeKind.template_, "m", "c.d", 10);
    auto c2 = TypeDeclaration("C", TypeKind.template_, "m", "c.d", 40);
    res = currentRecentTypes([c2, c1], [indexed(c1)], true);
    assert(res.length == 1 && res[0].line == 10);

    assert(sameRows([a, b], [a, b]));
    assert(!sameRows([a, b], [b, a]));
    assert(!sameRows([a], [a, b]));
    assert(!sameRows([b], [movedB]));
}
