/**
    The References tab of the bottom panel (#747): the references to a symbol, found by DCD in the DCD thread, as a
    tree grid: file (number of references) > one row per reference (line, code, enclosing function); identifiers
    with the name that resolve to nothing in a group of their own at the end.
*/
module dlangide.ui.referencespanel;

import dlangui;
import dlangui.widgets.treegrid;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.dcdreferences : fileKey;
import dlangide.ui.messages : trMsg;

import std.conv : to;
import std.path : baseName, dirName;
import std.utf : toUTF32;

/// the columns
private enum Column { location, code, function_ }

/// the id of the unresolved group's item
private enum UNRESOLVED_ID = "unresolved";

/// the tree of a search's results, without the UI: tested by the unittest
class ReferenceResults {
    /// the references by item id
    protected SymbolReference[string] _references;
    /// the file items by `fileKey` of the file name
    protected TreeGridItem[string] _fileItems;
    protected TreeGridItem _unresolved;
    /// the number of references (resolved) and of files with references
    protected size_t _count;
    protected size_t _unresolvedCount;

    /// the root of the tree: file items, then the unresolved group
    TreeItems root;

    this(TreeItems root) {
        this.root = root;
    }

    @property size_t count() const { return _count; }
    @property size_t unresolvedCount() const { return _unresolvedCount; }
    @property size_t fileCount() const { return _fileItems.length; }

    /// the reference of an item; null for file and group items
    const(SymbolReference)* referenceOf(TreeItem item) const {
        return item ? item.id in _references : null;
    }

    /// add references (of one or more files, in file order)
    void add(SymbolReference[] references) {
        foreach (r; references) {
            string id = "ref:" ~ fileKey(r.fileName) ~ ":" ~ r.offset.to!string;
            if (id in _references)
                continue;
            _references[id] = r;
            dstring[] cells = ["", r.lineText.toUTF32, r.enclosingFunction.toUTF32];
            if (r.resolved) {
                TreeGridItem fileItem = fileItemFor(r.fileName);
                fileItem.newGridChild(id, (r.line + 1).to!dstring, cells);
                _count++;
                updateFileLabel(fileItem);
            } else {
                TreeGridItem group = unresolvedGroup();
                group.newGridChild(id, r.fileName.baseName.toUTF32 ~ ":" ~ (r.line + 1).to!dstring, cells);
                _unresolvedCount++;
                group.text = trMsg("REFERENCES_UNRESOLVED", "count", _unresolvedCount);
            }
        }
    }

    protected TreeGridItem fileItemFor(string fileName) {
        string key = fileKey(fileName);
        if (auto p = key in _fileItems)
            return *p;
        auto item = new TreeGridItem("file:" ~ fileName, fileName.baseName.toUTF32,
                ["", fileName.dirName.toUTF32, ""]);
        // before the unresolved group, which stays last
        int index = _unresolved ? root.childIndex(_unresolved) : -1;
        root.addChild(item, index);
        item.expand();
        _fileItems[key] = item;
        return item;
    }

    protected void updateFileLabel(TreeGridItem fileItem) {
        fileItem.text = fileItem.id["file:".length .. $].baseName.toUTF32 ~ " ("d
            ~ fileItem.childCount.to!dstring ~ ")"d;
    }

    protected TreeGridItem unresolvedGroup() {
        if (!_unresolved) {
            _unresolved = new TreeGridItem(UNRESOLVED_ID, ""d);
            root.addChild(_unresolved);
        }
        return _unresolved;
    }
}

/// the References tab: a status line with a Stop button, and the results
class ReferencesWidget : VerticalLayout {
    /// called to open a file at a reference (line and column 0-based)
    void delegate(string fileName, int line, int column) openReference;

    protected TextWidget _status;
    protected ImageButton _stopButton;
    protected TreeGridWidget _grid;
    protected ReferenceResults _results;
    protected DCDTask _task;
    protected ReferenceTarget _target;
    protected int _declarationLine;
    protected size_t _filesDone;
    protected size_t _filesTotal;
    protected bool _searching;
    /// the search was stopped before it searched all files
    protected bool _stopped;

    this(string ID) {
        super(ID);
        // the look and focus behavior of the other tabs of the bottom panel
        styleId = STYLE_TAB_WIDGET;
        focusGroup = true;
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;

        auto header = new HorizontalLayout();
        header.layoutWidth = FILL_PARENT;
        _status = new TextWidget("referencesStatus", ""d);
        _status.layoutWidth = FILL_PARENT;
        header.addChild(_status);
        _stopButton = new ImageButton("referencesStop", "debug-stop");
        _stopButton.tooltipText = UIString.fromId("REFERENCES_STOP"c);
        _stopButton.styleId = "TOOLBAR_BUTTON";
        _stopButton.enabled = false;
        _stopButton.click = delegate(Widget source) {
            stop();
            return true;
        };
        header.addChild(_stopButton);
        addChild(header);

        _grid = new TreeGridWidget("referencesGrid");
        _grid.cols = 3;
        _grid.treeColumn = Column.location;
        _grid.rowSelect = true;
        _grid.layoutWidth = FILL_PARENT;
        _grid.layoutHeight = FILL_PARENT;
        _grid.setColTitle(Column.location, UIString.fromId("REFERENCES_COL_LOCATION"c));
        _grid.setColTitle(Column.code, UIString.fromId("REFERENCES_COL_CODE"c));
        _grid.setColTitle(Column.function_, UIString.fromId("REFERENCES_COL_FUNCTION"c));
        // Enter or a double click opens the file at the reference
        _grid.selectionChange = delegate(TreeItems source, TreeItem item, bool activated) {
            if (!activated)
                return;
            if (const(SymbolReference)* r = _results.referenceOf(item))
                if (openReference)
                    openReference(r.fileName, r.line, r.column);
        };
        addChild(_grid);
        _results = new ReferenceResults(_grid.items);
    }

    ~this() {
        import dlangui.core.logger : inGCFinalizer;
        if (inGCFinalizer())
            return;
        // a closed tab: the running search delivers nothing more
        cancelTask();
    }

    @property TreeGridWidget grid() { return _grid; }
    @property ReferenceResults results() { return _results; }
    @property bool searching() const { return _searching; }

    /// cancels a running search and clears the results; the callbacks for the new search (`start` gives them to
    /// DCDInterface.findReferences, which returns the task to `searchStarted`)
    FindReferencesCallbacks newSearch() {
        cancelTask();
        _grid.items.clear();
        _results = new ReferenceResults(_grid.items);
        _target = ReferenceTarget.init;
        _filesDone = _filesTotal = 0;
        _searching = true;
        _stopped = false;
        _stopButton.enabled = true;
        _status.text = UIString.fromId("REFERENCES_LOOKING_UP"c).value;
        FindReferencesCallbacks callbacks;
        callbacks.onTarget = &onTarget;
        callbacks.onProgress = &onProgress;
        callbacks.onFinished = &onFinished;
        return callbacks;
    }

    /// a search that couldn't start: no results, the reason in the status line
    void showMessage(dstring message) {
        cancelTask();
        _grid.items.clear();
        _results = new ReferenceResults(_grid.items);
        _target = ReferenceTarget.init;
        endSearch();
        _stopped = false;
        _status.text = message;
    }

    /// replaces the status line, keeping the results: Rename Symbol's result, with the unresolved ones still to see
    /// (#759)
    void showResult(dstring text) {
        if (!_searching)
            _status.text = text;
    }

    /// the task of the search `newSearch` prepared: Stop cancels it
    void searchStarted(DCDTask task) {
        _task = task;
    }

    /// stops the running search; the references found so far stay
    void stop() {
        if (!_searching)
            return;
        cancelTask();
        endSearch();
        _stopped = true;
        if (_target.name.length)
            updateStatus();
        else // stopped while the declaration was looked up
            _status.text = UIString.fromId("REFERENCES_STOPPED_LOOKUP"c).value;
    }

    protected void cancelTask() {
        if (_task) {
            _task.cancel();
            _task = null;
        }
    }

    protected void endSearch() {
        _searching = false;
        _task = null;
        _stopButton.enabled = false;
    }

    protected void onTarget(bool found, ReferenceTarget target, int declarationLine) {
        if (!found) {
            _status.text = UIString.fromId("REFERENCES_NO_DECLARATION"c).value;
            return;
        }
        _target = target;
        _declarationLine = declarationLine;
        updateStatus();
    }

    protected void onProgress(SymbolReference[] references, size_t done, size_t total) {
        _filesDone = done;
        _filesTotal = total;
        _results.add(references);
        updateStatus();
    }

    protected void onFinished() {
        endSearch();
        if (_target.name.length)
            updateStatus();
    }

    /// the status line: the symbol, its declaration, the counts, and the progress while searching
    protected void updateStatus() {
        dstring declaration = _target.fileName.baseName.toUTF32;
        if (_declarationLine >= 0)
            declaration ~= ":"d ~ (_declarationLine + 1).to!dstring;
        dstring text = trMsg("REFERENCES_STATUS", "name", _target.name, "declaration", declaration,
                "count", _results.count, "files", _results.fileCount);
        if (_searching)
            text ~= " \u2014 "d ~ trMsg("REFERENCES_PROGRESS", "done", _filesDone, "total", _filesTotal);
        else if (_stopped)
            text ~= " \u2014 "d ~ trMsg("REFERENCES_STOPPED", "done", _filesDone, "total", _filesTotal);
        _status.text = text;
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone)
            return;
        super.layout(rc);
        // the tree column is as wide as its rows; Code and Function share the rest
        int rest = _grid.clientRect.width - _grid.colWidth(Column.location);
        int minWidth = scaledPixels(50);
        if (rest < 2 * minWidth)
            rest = 2 * minWidth;
        _grid.setColWidth(Column.code, rest * 70 / 100);
        _grid.setColWidth(Column.function_, rest - rest * 70 / 100);
        super.layout(rc);
    }
}

unittest {
    auto root = new TreeItems();
    scope (exit)
        destroy(root);
    auto results = new ReferenceResults(root);
    SymbolReference r1 = {fileName: "/p/a.d", offset: 10, line: 1, column: 4, lineText: "foo();",
        enclosingFunction: "main", resolved: true};
    SymbolReference u1 = {fileName: "/p/a.d", offset: 30, line: 3, column: 2, lineText: "x.foo();", resolved: false};
    SymbolReference r2 = {fileName: "/p/a.d", offset: 50, line: 5, lineText: "foo(1);", resolved: true};
    SymbolReference r3 = {fileName: "/q/b.d", offset: 7, line: 0, lineText: "void foo() {}", resolved: true};
    results.add([r1, u1, r2]);
    results.add([r3]);
    results.add([r1]); // posted twice: added once
    version (Windows) {
        SymbolReference r1Upper = r1;
        r1Upper.fileName = "/P/A.d";
        results.add([r1Upper]); // the same file in another letter case: added once
    }

    assert(results.count == 3 && results.unresolvedCount == 1 && results.fileCount == 2);
    // files in the order found, the unresolved group last
    assert(root.childCount == 3);
    assert(root.child(0).text == "a.d (2)"d && root.child(1).text == "b.d (1)"d);
    assert(root.child(2).id == UNRESOLVED_ID && root.child(2).childCount == 1);
    assert(root.child(2).child(0).text == "a.d:4"d);
    // reference rows: the line (1-based), the code and the function
    auto row = cast(TreeGridItem)root.child(0).child(0);
    assert(row.text == "2"d && row.cell(Column.code).text.value == "foo();"d
        && row.cell(Column.function_).text.value == "main"d);
    assert(root.child(0).expanded);
    assert(results.referenceOf(row).offset == 10);
    assert(results.referenceOf(root.child(0)) is null);
    // the file row shows the folder
    assert((cast(TreeGridItem)root.child(1)).cell(Column.code).text.value == "/q"d);
}
