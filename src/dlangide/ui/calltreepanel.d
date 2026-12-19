/**
    The Call Tree tab of the bottom panel (#757): the callers of the symbol at the caret as a tree grid. The callers
    are its references (found as by Find References, #747) grouped by the function they are in; the callers of a
    caller are searched when its row is first expanded.
*/
module dlangide.ui.calltreepanel;

import dlangui;
import dlangui.widgets.treegrid;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.dcdreferences : fileKey, sameFile;
import dlangide.ui.messages : trMsg;

import std.conv : to;
import std.path : baseName;
import std.utf : toUTF32;

/// the columns
private enum Column { function_, location, code }

/// the id of the root row: the symbol whose callers are shown
enum CALL_TREE_ROOT_ID = "root";
/// the id suffixes of a row's status row (searching, stopped, no callers) and of its group of unresolved callers
private enum STATUS_SUFFIX = "/.status";
private enum UNRESOLVED_SUFFIX = "/.unresolved";

/// what a row of the call tree opens, and whose callers its children are
struct CallNode {
    /// the declaration whose callers are the row's children; `hasTarget` is false for a row whose callers can't be
    /// searched: a use outside functions, in a constructor, a destructor or a unittest, and a recursive call
    ReferenceTarget target;
    bool hasTarget;
    /// where the row opens (line and column 0-based): the first call of the row, or the root's declaration
    string fileName;
    int line;
    int column;
    /// the lines (0-based) of the row's calls (several calls in one function make one row), in file order
    int[] lines;
}

/// the rows of the call tree, without the UI: tested by the unittest
class CallTreeResults {
    /// the root of the tree: the row of the symbol, then its callers below it
    TreeItems root;
    protected CallNode[string] _nodes;
    protected TreeGridItem[string] _items;
    /// the references added, by row and offset: a reference posted twice is added once
    protected bool[string] _added;

    this(TreeItems root) {
        this.root = root;
    }

    /// the row with the id; null if there is none (any more)
    TreeGridItem item(string id) {
        if (auto p = id in _items)
            return *p;
        return null;
    }

    /// what a row opens and searches; null for status rows and groups
    const(CallNode)* nodeOf(TreeItem item) const {
        return item ? item.id in _nodes : null;
    }

    /// the row of the symbol (`declarationLine` 0-based, -1 if unknown); its callers are its children
    TreeGridItem setRoot(ReferenceTarget target, int declarationLine) {
        CallNode node;
        node.target = target;
        node.hasTarget = true;
        node.fileName = target.fileName;
        node.line = declarationLine >= 0 ? declarationLine : 0;
        if (declarationLine >= 0)
            node.lines = [declarationLine];
        string label = target.qualifiedName.length ? target.qualifiedName : target.name;
        auto res = new TreeGridItem(CALL_TREE_ROOT_ID, label.toUTF32,
                ["", location(target.fileName, node.lines), ""],
                target.qualifiedName.length ? "symbol-function" : null);
        root.addChild(res);
        _nodes[res.id] = node;
        _items[res.id] = res;
        return res;
    }

    /**
        Adds the references to the target of `parent` as its callers: one row per function they are in (with the
        lines of its calls), one row per use outside functions; unresolved ones in a group at the end. Rows of
        functions get their own callers when expanded, except recursive calls (a function already above the row).
    */
    void addCallers(TreeItem parent, SymbolReference[] references) {
        foreach (r; references) {
            if (r.isDeclaration)
                continue; // the name of the declaration itself, or of an overload of it
            string addedKey = parent.id ~ "\n" ~ fileKey(r.fileName) ~ ":" ~ r.offset.to!string;
            if (addedKey in _added)
                continue;
            _added[addedKey] = true;
            TreeItem container = r.resolved ? parent : unresolvedGroup(parent);
            string key = r.callerOffset != size_t.max ? fileKey(r.fileName) ~ ":" ~ r.callerOffset.to!string
                : r.enclosingFunction.length ? fileKey(r.fileName) ~ ":" ~ r.enclosingFunction
                : fileKey(r.fileName) ~ "@" ~ r.offset.to!string;
            string id = container.id ~ "/" ~ key;
            if (auto node = id in _nodes) {
                if (node.lines[$ - 1] != r.line) // several calls in a line: the line once
                    node.lines ~= r.line;
                _items[id].setCell(Column.location, TreeGridCell(location(r.fileName, node.lines)));
                continue;
            }
            CallNode node;
            node.fileName = r.fileName;
            node.line = r.line;
            node.column = r.column;
            node.lines = [r.line];
            bool recursive;
            if (r.callerOffset != size_t.max) {
                node.target = ReferenceTarget(r.callerName, r.fileName, r.callerOffset, r.enclosingFunction);
                recursive = isAbove(parent, node.target);
                node.hasTarget = !recursive;
            }
            dstring label = r.enclosingFunction.length ? r.enclosingFunction.toUTF32
                : UIString.fromId("CALL_TREE_OUTSIDE_FUNCTIONS"c).value;
            if (recursive)
                label ~= " "d ~ UIString.fromId("CALL_TREE_RECURSIVE"c).value;
            auto row = new TreeGridItem(id, label, ["", location(r.fileName, node.lines), r.lineText.toUTF32],
                    r.enclosingFunction.length ? "symbol-function" : null);
            if (node.hasTarget)
                row.lazyChildren = true;
            container.addChild(row, insertIndex(container));
            _nodes[id] = node;
            _items[id] = row;
            if (!r.resolved)
                (cast(TreeGridItem)container).text = trMsg("REFERENCES_UNRESOLVED", "count", container.childCount);
        }
    }

    /// shows the state of the search of a row's callers in a row at the end of its children
    void setStatus(TreeItem parent, dstring text) {
        string id = parent.id ~ STATUS_SUFFIX;
        if (TreeGridItem status = item(id)) {
            status.text = text;
            return;
        }
        auto status = new TreeGridItem(id, text);
        parent.addChild(status);
        _items[id] = status;
    }

    /// the search of a row's callers ended: its status row goes, or says that there are no callers
    void searchFinished(TreeItem parent) {
        if (parent.childCount > (item(parent.id ~ STATUS_SUFFIX) ? 1 : 0))
            removeStatus(parent);
        else
            setStatus(parent, UIString.fromId("CALL_TREE_NO_CALLERS"c).value);
    }

    protected void removeStatus(TreeItem parent) {
        string id = parent.id ~ STATUS_SUFFIX;
        if (TreeGridItem status = item(id)) {
            _items.remove(id);
            parent.removeChild(status);
            destroy(status);
        }
    }

    /// true if `target` is the target of `row` or of a row above it: a recursive call
    protected bool isAbove(TreeItem row, const ref ReferenceTarget target) {
        for (TreeItem p = row; p; p = p.parent) {
            if (const(CallNode)* n = nodeOf(p))
                if (n.target.offset == target.offset && n.target.fileName.length
                        && sameFile(n.target.fileName, target.fileName))
                    return true;
        }
        return false;
    }

    /// where new callers of `container` go: before its unresolved group and status row, which stay last
    protected int insertIndex(TreeItem container) {
        foreach (suffix; [UNRESOLVED_SUFFIX, STATUS_SUFFIX])
            if (TreeGridItem last = item(container.id ~ suffix))
                if (last.parent is container)
                    return container.childIndex(last);
        return -1;
    }

    protected TreeItem unresolvedGroup(TreeItem parent) {
        string id = parent.id ~ UNRESOLVED_SUFFIX;
        if (TreeGridItem group = item(id))
            return group;
        auto group = new TreeGridItem(id, ""d);
        TreeGridItem status = item(parent.id ~ STATUS_SUFFIX);
        parent.addChild(group, status ? parent.childIndex(status) : -1);
        group.expand();
        _items[id] = group;
        return group;
    }

    /// the lines shown in a row's location; the others are counted
    enum MAX_LOCATION_LINES = 3;

    /// `file.d:12`, `file.d:12, 40` for several lines (0-based in `lines`), `file.d:12, 40, 41 (+2)` for more than
    /// `MAX_LOCATION_LINES`
    static dstring location(string fileName, const(int)[] lines) {
        dstring res = fileName.baseName.toUTF32;
        foreach (i, line; lines) {
            if (i == MAX_LOCATION_LINES) {
                res ~= " (+"d ~ (lines.length - i).to!dstring ~ ")"d;
                break;
            }
            res ~= (i ? ", "d : ":"d) ~ (line + 1).to!dstring;
        }
        return res;
    }
}

/// the tree grid of the Call Tree tab: Enter and a double click open a row (as `openRow` decides) also when it has
/// children, which the expander and the Left and Right keys show and hide
class CallTreeGrid : TreeGridWidget {
    /// opens the row's item; false for rows it doesn't open (they expand or collapse, or are activated)
    bool delegate(TreeItem item) openRow;

    this(string ID) {
        super(ID);
    }

    override bool activateCell(int col, int row) {
        if (_col != col || _row != row)
            selectCell(col, row, true);
        TreeItem item = currentItem();
        if (item && openRow && openRow(item))
            return true;
        return super.activateCell(col, row);
    }
}

/// the Call Tree tab: a status line with a Stop button, and the tree
class CallTreeWidget : VerticalLayout {
    /// called to open a file at a row's call or declaration (line and column 0-based)
    void delegate(string fileName, int line, int column) openReference;
    /// starts the search of the callers of a declaration, for a row expanded for the first time; the frame searches
    /// the files of the root's search
    DCDTask delegate(ReferenceTarget target, FindReferencesCallbacks callbacks) searchCallers;

    protected TextWidget _status;
    protected ImageButton _stopButton;
    protected CallTreeGrid _grid;
    protected CallTreeResults _results;
    /// the running searches, by the id of the row whose callers they find
    protected DCDTask[string] _tasks;
    /// the last progress of each running search: files searched and files to search
    protected size_t[2][string] _progress;
    protected ReferenceTarget _target;
    protected int _declarationLine;
    /// the declaration lookup was stopped
    protected bool _lookupStopped;

    this(string ID) {
        super(ID);
        // the look and focus behavior of the other tabs of the bottom panel
        styleId = STYLE_TAB_WIDGET;
        focusGroup = true;
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;

        auto header = new HorizontalLayout();
        header.layoutWidth = FILL_PARENT;
        _status = new TextWidget("callTreeStatus", ""d);
        _status.layoutWidth = FILL_PARENT;
        header.addChild(_status);
        _stopButton = new ImageButton("callTreeStop", "debug-stop");
        _stopButton.tooltipText = UIString.fromId("REFERENCES_STOP"c);
        _stopButton.styleId = "TOOLBAR_BUTTON";
        _stopButton.enabled = false;
        _stopButton.click = delegate(Widget source) {
            stop();
            return true;
        };
        header.addChild(_stopButton);
        addChild(header);

        _grid = new CallTreeGrid("callTreeGrid");
        _grid.cols = 3;
        _grid.treeColumn = Column.function_;
        _grid.rowSelect = true;
        _grid.layoutWidth = FILL_PARENT;
        _grid.layoutHeight = FILL_PARENT;
        _grid.setColTitle(Column.function_, UIString.fromId("REFERENCES_COL_FUNCTION"c));
        _grid.setColTitle(Column.location, UIString.fromId("REFERENCES_COL_LOCATION"c));
        _grid.setColTitle(Column.code, UIString.fromId("REFERENCES_COL_CODE"c));
        // Enter or a double click opens the file at the row's first call (the root: at its declaration)
        _grid.openRow = delegate(TreeItem item) {
            const(CallNode)* n = _results.nodeOf(item);
            if (!n)
                return false;
            if (openReference)
                openReference(n.fileName, n.line, n.column);
            return true;
        };
        _grid.childrenNeeded = &onChildrenNeeded;
        addChild(_grid);
        _results = new CallTreeResults(_grid.items);
    }

    ~this() {
        import dlangui.core.logger : inGCFinalizer;
        if (inGCFinalizer())
            return;
        // a closed tab: the running searches deliver nothing more
        cancelTasks();
    }

    @property CallTreeGrid grid() { return _grid; }
    @property CallTreeResults results() { return _results; }
    @property bool searching() const { return _tasks.length > 0; }

    /// cancels the running searches and clears the tree; the callbacks for the search of the symbol at the caret
    /// (`start` gives them to DCDInterface.findReferences, which returns the task to `searchStarted`)
    FindReferencesCallbacks newSearch() {
        clearTree();
        _lookupStopped = false;
        _status.text = UIString.fromId("REFERENCES_LOOKING_UP"c).value;
        FindReferencesCallbacks callbacks = callbacksFor(CALL_TREE_ROOT_ID);
        callbacks.onTarget = &onTarget;
        return callbacks;
    }

    /// the task of the search `newSearch` prepared: Stop cancels it
    void searchStarted(DCDTask task) {
        _tasks[CALL_TREE_ROOT_ID] = task;
        _stopButton.enabled = true;
    }

    /// a search that couldn't start: no tree, the reason in the status line
    void showMessage(dstring message) {
        clearTree();
        _status.text = message;
    }

    /// stops all running searches; the callers found so far stay
    void stop() {
        if (!_tasks.length)
            return;
        foreach (id, task; _tasks) {
            task.cancel();
            if (TreeGridItem row = _results.item(id)) {
                if (size_t[2]* p = id in _progress)
                    _results.setStatus(row, trMsg("REFERENCES_STOPPED", "done", (*p)[0], "total", (*p)[1]));
                else
                    _results.setStatus(row, UIString.fromId("REFERENCES_STOPPED_LOOKUP"c).value);
            }
        }
        if (!_target.name.length) // stopped while the declaration was looked up
            _lookupStopped = true;
        _tasks = null;
        _progress = null;
        updateStatus();
    }

    protected void clearTree() {
        cancelTasks();
        _grid.items.clear();
        _results = new CallTreeResults(_grid.items);
        _target = ReferenceTarget.init;
        _declarationLine = -1;
        _stopButton.enabled = false;
    }

    protected void cancelTasks() {
        foreach (task; _tasks)
            task.cancel();
        _tasks = null;
        _progress = null;
    }

    // the callbacks of the search of a row's callers: they find the row by its id
    protected FindReferencesCallbacks callbacksFor(string id) {
        FindReferencesCallbacks callbacks;
        callbacks.onProgress = delegate(SymbolReference[] references, size_t done, size_t total) {
            onProgress(id, references, done, total);
        };
        callbacks.onFinished = delegate() { onFinished(id); };
        return callbacks;
    }

    protected void onChildrenNeeded(TreeItems source, TreeItem item) {
        const(CallNode)* node = _results.nodeOf(item);
        if (!node || !node.hasTarget || !searchCallers)
            return;
        _results.setStatus(item, UIString.fromId("CALL_TREE_SEARCHING"c).value);
        _tasks[item.id] = searchCallers(node.target, callbacksFor(item.id));
        updateStatus();
    }

    protected void onTarget(bool found, ReferenceTarget target, int declarationLine) {
        if (!found) {
            _status.text = UIString.fromId("REFERENCES_NO_DECLARATION"c).value;
            return;
        }
        _target = target;
        _declarationLine = declarationLine;
        TreeGridItem root = _results.setRoot(target, declarationLine);
        _results.setStatus(root, UIString.fromId("CALL_TREE_SEARCHING"c).value);
        root.expand();
        _grid.selectItem(root);
        updateStatus();
    }

    protected void onProgress(string id, SymbolReference[] references, size_t done, size_t total) {
        TreeGridItem row = _results.item(id);
        if (!row)
            return;
        _progress[id] = [done, total];
        _results.addCallers(row, references);
        _results.setStatus(row, trMsg("REFERENCES_PROGRESS", "done", done, "total", total));
    }

    protected void onFinished(string id) {
        _tasks.remove(id);
        _progress.remove(id);
        if (TreeGridItem row = _results.item(id))
            _results.searchFinished(row);
        updateStatus();
    }

    /// the status line: the symbol and its declaration, and whether searches run
    protected void updateStatus() {
        _stopButton.enabled = _tasks.length > 0;
        if (!_target.name.length) {
            if (_lookupStopped)
                _status.text = UIString.fromId("REFERENCES_STOPPED_LOOKUP"c).value;
            return; // looking up, or no declaration: the text set then stays
        }
        dstring text = trMsg("CALL_TREE_STATUS", "name",
                _target.qualifiedName.length ? _target.qualifiedName : _target.name,
                "declaration", CallTreeResults.location(_target.fileName,
                    _declarationLine >= 0 ? [_declarationLine] : null));
        if (_tasks.length)
            text ~= " — "d ~ UIString.fromId("CALL_TREE_SEARCHING"c).value;
        _status.text = text;
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone)
            return;
        super.layout(rc);
        // the tree column is as wide as its rows, Location as its texts (up to half the grid), Code the rest but at
        // least 150 px (long names: the grid scrolls)
        int width = _grid.clientRect.width;
        _grid.autoFitColumnWidth(Column.location);
        int location = _grid.colWidth(Column.location);
        if (location > width / 2)
            location = width / 2;
        int code = width - _grid.colWidth(Column.function_) - location;
        if (code < scaledPixels(150))
            code = scaledPixels(150);
        _grid.setColWidth(Column.location, location);
        _grid.setColWidth(Column.code, code);
        super.layout(rc);
    }
}

unittest {
    auto root = new TreeItems();
    scope (exit)
        destroy(root);
    auto results = new CallTreeResults(root);
    ReferenceTarget foo = {name: "foo", fileName: "/p/a.d", offset: 20, qualifiedName: "Base.foo"};
    TreeGridItem top = results.setRoot(foo, 2);
    assert(top.text == "Base.foo"d && top.cell(Column.location).text.value == "a.d:3"d);
    assert(results.nodeOf(top).hasTarget && results.nodeOf(top).line == 2);

    // the declaration itself, two calls in run (one line twice), a call in a constructor, a use outside functions,
    // a recursive call in foo itself, an unresolved call in other
    SymbolReference decl = {fileName: "/p/a.d", offset: 20, line: 2, isDeclaration: true, resolved: true};
    SymbolReference run1 = {fileName: "/p/b.d", offset: 100, line: 5, column: 4, lineText: "foo();",
        enclosingFunction: "run", callerName: "run", callerOffset: 80, resolved: true};
    SymbolReference run2 = run1;
    run2.offset = 110;
    run2.column = 12;
    SymbolReference run3 = run1;
    run3.offset = 140;
    run3.line = 7;
    SymbolReference ctor = {fileName: "/p/b.d", offset: 200, line: 10, lineText: "foo();",
        enclosingFunction: "S.this", resolved: true};
    SymbolReference outside = {fileName: "/p/b.d", offset: 300, line: 15, lineText: "enum x = foo();",
        resolved: true};
    SymbolReference self = {fileName: "/p/a.d", offset: 40, line: 3, lineText: "foo();",
        enclosingFunction: "Base.foo", callerName: "foo", callerOffset: 20, resolved: true};
    SymbolReference unknown = {fileName: "/p/c.d", offset: 50, line: 4, lineText: "x.foo();",
        enclosingFunction: "other", callerName: "other", callerOffset: 30, resolved: false};
    results.setStatus(top, "searching"d);
    results.addCallers(top, [decl, self]);
    results.addCallers(top, [run1, run2, unknown, run3, ctor, outside]);
    results.addCallers(top, [run1]); // posted twice: added once

    // the callers in file order, then the unresolved group, then the status row
    assert(top.childCount == 6);
    auto selfRow = cast(TreeGridItem)top.child(0);
    auto runRow = cast(TreeGridItem)top.child(1);
    auto ctorRow = cast(TreeGridItem)top.child(2);
    auto outsideRow = cast(TreeGridItem)top.child(3);
    assert(top.child(4).id == "root" ~ UNRESOLVED_SUFFIX && top.child(4).childCount == 1);
    assert(top.child(5).id == "root" ~ STATUS_SUFFIX && top.child(5).text == "searching"d);
    // the recursive call: no callers to search
    assert(selfRow.text.length > "Base.foo".length && selfRow.text[0 .. 8] == "Base.foo"d);
    assert(!results.nodeOf(selfRow).hasTarget && !selfRow.hasChildren);
    // one row for run: its lines, the code and the position of its first call; its callers when expanded
    assert(runRow.text == "run"d && runRow.cell(Column.location).text.value == "b.d:6, 8"d);
    assert(runRow.cell(Column.code).text.value == "foo();"d && runRow.lazyChildren);
    const(CallNode)* run = results.nodeOf(runRow);
    assert(run.hasTarget && run.line == 5 && run.column == 4);
    assert(run.target.name == "run" && run.target.offset == 80 && run.target.fileName == "/p/b.d");
    // a constructor and a use outside functions: rows without callers
    assert(ctorRow.text == "S.this"d && !results.nodeOf(ctorRow).hasTarget && !ctorRow.lazyChildren);
    assert(!results.nodeOf(outsideRow).hasTarget && outsideRow.cell(Column.location).text.value == "b.d:16"d);
    // the unresolved caller can be followed too
    auto otherRow = top.child(4).child(0);
    assert(otherRow.text == "other"d && otherRow.lazyChildren && results.nodeOf(otherRow).target.offset == 30);
    assert(results.nodeOf(top.child(4)) is null && results.nodeOf(top.child(5)) is null);

    // the search ended: the status row goes
    results.searchFinished(top);
    assert(top.childCount == 5 && !results.item("root" ~ STATUS_SUFFIX));

    // run's callers: a call in main, and one in run itself (recursive through run, not through foo)
    SymbolReference inMain = {fileName: "/p/m.d", offset: 9, line: 1, lineText: "run();", enclosingFunction: "main",
        callerName: "main", callerOffset: 5, resolved: true};
    SymbolReference inRun = {fileName: "/p/b.d", offset: 120, line: 6, lineText: "run();", enclosingFunction: "run",
        callerName: "run", callerOffset: 80, resolved: true};
    results.addCallers(runRow, [inMain, inRun]);
    assert(runRow.childCount == 2);
    assert(results.nodeOf(runRow.child(0)).hasTarget && runRow.child(0).id != top.child(1).id);
    assert(!results.nodeOf(runRow.child(1)).hasTarget);
    // a row with no callers says so
    auto mainRow = runRow.child(0);
    results.setStatus(mainRow, "searching"d);
    results.searchFinished(mainRow);
    assert(mainRow.childCount == 1 && results.nodeOf(mainRow.child(0)) is null);
    assert(CallTreeResults.location("/x/y.d", null) == "y.d"d);
    assert(CallTreeResults.location("/x/y.d", [0, 1, 2]) == "y.d:1, 2, 3"d);
    assert(CallTreeResults.location("/x/y.d", [0, 1, 2, 3, 4]) == "y.d:1, 2, 3 (+2)"d);
}
