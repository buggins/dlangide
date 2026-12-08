/// The Breakpoints panel (#78): the workspace's breakpoints, with or without a debug session
module dlangide.ui.breakpointspanel;

import dlangui;
import ddebug.common.debugger : Breakpoint;
import dlangide.ui.commands;

/**
    A tab of the output panel listing the workspace's breakpoints: one row each with an enabled check box, the
    location (file in its project, line) and the project. Double click or Enter goes to the line, Space switches
    the check box (so does a click on it), Delete removes the breakpoint; the context menu has these and Enable,
    Disable, Delete for all.

    The widget changes no breakpoint itself: it calls the request delegates, and the owner changes the workspace's
    breakpoints and sets `breakpoints` again.
*/
class BreakpointsWidget : StringGridWidget {
    /// the tab's id in the output panel
    enum ID = "breakpoints";

    /// go to the breakpoint's line
    void delegate(Breakpoint bp) goToRequested;
    /// set the breakpoints' enabled state
    void delegate(Breakpoint[] bps, bool enabled) enableRequested;
    /// remove the breakpoints
    void delegate(Breakpoint[] bps) removeRequested;

    private Breakpoint[] _items; // the rows, sorted
    private int _popupRow = -1;  // the row of the open context menu

    this() {
        super(ID);
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        showColHeaders = true;
        showRowHeaders = false;
        rowSelect = true;
        customCellAdapter = new CheckBoxCells();
        resize(3, 0);
        setColTitle(0, UIString.fromRaw(""d));
        setColTitle(1, UIString.fromId("BREAKPOINT_COL_LOCATION"c));
        setColTitle(2, UIString.fromId("BREAKPOINT_COL_PROJECT"c));
        cellActivated = delegate(GridWidgetBase source, int col, int row) { goTo(item(row)); };
        cellPopupMenu = delegate(GridWidgetBase source, int col, int row) {
            _popupRow = row;
            Breakpoint bp = item(row);
            MenuItem menu = breakpointMenuItems(bp !is null, bp is null || bp.enabled, _items.length > 0);
            return menu.subitemCount ? menu : null; // no empty popup in an empty panel
        };
        menuItemAction = delegate(const Action a) { return handleBreakpointAction(a.id, item(_popupRow)); };
    }

    /// the rows, sorted by project, file and line; the selected breakpoint stays selected
    @property Breakpoint[] breakpoints() { return _items; }
    /// ditto
    @property void breakpoints(Breakpoint[] list) {
        import std.algorithm : sort;
        import std.conv : to;
        Breakpoint selected = item(row);
        static string shownFile(Breakpoint bp) { return bp.projectFilePath.length ? bp.projectFilePath : bp.file; }
        int oldRow = row;
        _items = list.dup;
        sort!((a, b) {
            if (a.projectName != b.projectName)
                return a.projectName < b.projectName;
            if (shownFile(a) != shownFile(b))
                return shownFile(a) < shownFile(b);
            if (a.line != b.line)
                return a.line < b.line;
            return a.id < b.id;
        })(_items);
        resize(3, cast(int)_items.length);
        int newRow = -1;
        foreach (i, bp; _items) {
            setCellText(1, cast(int)i, UIString.fromRaw((shownFile(bp) ~ ":" ~ bp.line.to!string).to!dstring));
            setCellText(2, cast(int)i, UIString.fromRaw(bp.projectName.to!dstring));
            if (bp is selected)
                newRow = cast(int)i;
        }
        if (newRow < 0 && _items.length) // the selected one was removed: the row that took its place
            newRow = oldRow < 0 ? 0 : oldRow < _items.length ? oldRow : cast(int)_items.length - 1;
        // scrolled to only when the selection moved: updates while editing (moved lines) keep the scroll position
        if (newRow >= 0)
            selectCell(_headerCols, newRow + _headerRows, newRow != oldRow || _items[newRow] !is selected, null, false);
        autoFitColumnWidths();
        invalidate();
    }

    /// the breakpoint of row `r`, or null
    Breakpoint item(int r) {
        return r >= 0 && r < _items.length ? _items[r] : null;
    }

    /// the context menu: the items for one row (`hasRow`, Enable or Disable by `enabled`), then the ones for all
    package static MenuItem breakpointMenuItems(bool hasRow, bool enabled, bool any) {
        MenuItem menu = new MenuItem(null);
        if (hasRow) {
            menu.add(ACTION_BREAKPOINT_GO_TO);
            menu.add(enabled ? ACTION_BREAKPOINT_DISABLE : ACTION_BREAKPOINT_ENABLE);
            menu.add(ACTION_BREAKPOINT_DELETE);
        }
        if (any) {
            if (hasRow)
                menu.addSeparator();
            menu.add(ACTION_BREAKPOINTS_ENABLE_ALL);
            menu.add(ACTION_BREAKPOINTS_DISABLE_ALL);
            menu.add(ACTION_BREAKPOINTS_DELETE_ALL);
        }
        return menu;
    }

    /// runs a context menu action for `bp` (the row's breakpoint; null for the actions for all)
    protected bool handleBreakpointAction(int actionId, Breakpoint bp) {
        switch (actionId) {
            case IDEActions.BreakpointGoTo:
                goTo(bp);
                return true;
            case IDEActions.BreakpointEnable:
            case IDEActions.BreakpointDisable:
                if (bp && enableRequested)
                    enableRequested([bp], actionId == IDEActions.BreakpointEnable);
                return true;
            case IDEActions.BreakpointDelete:
                if (bp && removeRequested)
                    removeRequested([bp]);
                return true;
            case IDEActions.BreakpointsEnableAll:
            case IDEActions.BreakpointsDisableAll:
                if (_items.length && enableRequested)
                    enableRequested(_items.dup, actionId == IDEActions.BreakpointsEnableAll);
                return true;
            case IDEActions.BreakpointsDeleteAll:
                if (_items.length && removeRequested)
                    removeRequested(_items.dup);
                return true;
            default:
                return false;
        }
    }

    private void goTo(Breakpoint bp) {
        if (bp && goToRequested)
            goToRequested(bp);
    }

    private void toggle(Breakpoint bp) {
        if (bp && enableRequested)
            enableRequested([bp], !bp.enabled);
    }

    override bool onKeyEvent(KeyEvent event) {
        if (event.action == KeyAction.KeyDown && !(event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Shift))) {
            if (event.keyCode == KeyCode.SPACE) {
                toggle(item(row));
                return true;
            }
            if (event.keyCode == KeyCode.DEL) {
                if (Breakpoint bp = item(row))
                    if (removeRequested)
                        removeRequested([bp]);
                return true;
            }
        }
        return super.onKeyEvent(event);
    }

    override bool onMouseEvent(MouseEvent event) {
        // a click on the check box switches it (and selects the row); so does the second click of a double click,
        // which would go to the source elsewhere in the row
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left) {
            int c, r;
            Rect rc;
            if (pointToCell(event.x - _clientRect.left, event.y - _clientRect.top, c, r, rc)
                    && c == _headerCols && r >= _headerRows) {
                if (Breakpoint bp = item(r - _headerRows)) {
                    if (canFocus && !focused)
                        setFocus();
                    selectCell(c, r);
                    toggle(bp);
                    return true;
                }
            }
        }
        return super.onMouseEvent(event);
    }

    /// the check boxes in the first column (an object of its own: the grid has methods with the adapter's names)
    private class CheckBoxCells : CustomGridCellAdapter {
        bool isCustomCell(int col, int row) {
            return col == 0 && row >= 0;
        }

        Point measureCell(int col, int row) {
            DrawableRef img = drawableCache.get("btn_check");
            Point sz = img.isNull ? Point(scaledPixels(16), scaledPixels(16)) : Point(img.width, img.height);
            return Point(sz.x + scaledPixels(6), sz.y + scaledPixels(2));
        }

        void drawCell(DrawBuf buf, Rect rc, int col, int row) {
            Breakpoint bp = item(row);
            DrawableRef img = drawableCache.get("btn_check");
            if (!bp || img.isNull)
                return;
            int w = img.width;
            int h = img.height;
            Rect r = Rect(rc.left + (rc.width - w) / 2, rc.top + (rc.height - h) / 2, 0, 0);
            r.right = r.left + w;
            r.bottom = r.top + h;
            img.drawTo(buf, r, State.Enabled | (bp.enabled ? State.Checked : 0));
        }
    }
}

unittest {
    import dlangide.ui.watchpanel : WatchTestEnv;
    WatchTestEnv env;
    if (!env.setUp())
        return; // a font manager is set already
    Breakpoint bp(string project, string file, int line, bool enabled = true) {
        Breakpoint b = new Breakpoint();
        b.projectName = project;
        b.projectFilePath = file;
        b.file = file;
        b.line = line;
        b.enabled = enabled;
        return b;
    }
    auto b1 = bp("p", "source/b.d", 7);
    auto b2 = bp("p", "source/a.d", 20, false);
    auto b3 = bp("p", "source/a.d", 3);
    auto b4 = bp("lib", "z.d", 1);
    auto w = new BreakpointsWidget();
    scope (exit) destroy(w);
    Breakpoint[][] enabled, disabled, removed, wentTo;
    w.enableRequested = (Breakpoint[] bps, bool on) { if (on) enabled ~= bps; else disabled ~= bps; };
    w.removeRequested = (Breakpoint[] bps) { removed ~= bps; };
    w.goToRequested = (Breakpoint b) { wentTo ~= [b]; };

    // no context menu without breakpoints
    w.breakpoints = null;
    assert(w.cellPopupMenu(w, 1, 0) is null);
    // sorted by project, file (as shown), line
    auto noPath = bp("p", "", 5);
    noPath.file = "x.d"; // after source/b.d by the shown name, before it by the empty path
    w.breakpoints = [noPath, b1, b4];
    assert(w.breakpoints == [b4, b1, noPath] && w.cellText(1, 2) == "x.d:5"d);
    w.breakpoints = [b1, b2, b3, b4];
    assert(w.rows == 4 && w.breakpoints == [b4, b3, b2, b1]);
    assert(w.cellText(1, 1) == "source/a.d:3"d && w.cellText(2, 1) == "p"d && w.cellText(1, 0) == "z.d:1"d);
    assert(w.row == 0);

    // Space switches the selected row's check box, Delete removes it, Enter goes to it
    // grid coordinates count the header row and the (hidden) header column
    int hc = w.headerCols, hr = w.headerRows;
    w.selectCell(hc, 2 + hr); // b2
    assert(w.item(w.row) is b2);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.SPACE, 0));
    assert(enabled == [[b2]] && !disabled.length);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.DEL, 0));
    assert(removed == [[b2]]);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.RETURN, 0));
    assert(wentTo == [[b2]]);

    // the selection follows its breakpoint; a removed one's row goes to the next breakpoint
    w.breakpoints = [b1, b2, b3, b4, bp("a", "x.d", 1)];
    assert(w.item(w.row) is b2);
    w.breakpoints = [b1, b3, b4];
    assert(w.item(w.row) is b1);
    w.breakpoints = [b3, b4];
    assert(w.item(w.row) is b3); // the last row
    w.breakpoints = null;
    assert(w.rows == 0 && w.item(w.row) is null);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.SPACE, 0)); // nothing to switch
    assert(enabled.length == 1);

    // the context menu
    w.breakpoints = [b1, b2];
    MenuItem m = BreakpointsWidget.breakpointMenuItems(true, false, true);
    assert(m.subitemCount == 7 && m.subitem(1).action.id == IDEActions.BreakpointEnable);
    m = BreakpointsWidget.breakpointMenuItems(true, true, true);
    assert(m.subitem(1).action.id == IDEActions.BreakpointDisable);
    assert(BreakpointsWidget.breakpointMenuItems(false, true, false).subitemCount == 0);
    enabled = disabled = removed = null;
    assert(w.handleBreakpointAction(IDEActions.BreakpointDisable, b1) && disabled == [[b1]]);
    assert(w.handleBreakpointAction(IDEActions.BreakpointsEnableAll, null) && enabled == [[b2, b1]]);
    assert(w.handleBreakpointAction(IDEActions.BreakpointsDisableAll, null) && disabled == [[b1], [b2, b1]]);
    assert(w.handleBreakpointAction(IDEActions.BreakpointsDeleteAll, null) && removed == [[b2, b1]]);
    assert(w.handleBreakpointAction(IDEActions.BreakpointDelete, b2) && removed == [[b2, b1], [b2]]);
    assert(w.handleBreakpointAction(IDEActions.BreakpointGoTo, b1) && wentTo == [[b2], [b1]]);
    assert(!w.handleBreakpointAction(IDEActions.DebugAddWatch, b1));

    // a click on a check box switches it; a click elsewhere in the row only selects it
    // wide enough for all columns: a click on a cell partly out of view would scroll the grid
    w.measure(1000, 300);
    w.layout(Rect(0, 0, 1000, 300));
    Rect cb = w.cellRect(hc, 1 + hr); // b1's check box (relative to the client area)
    Rect loc = w.cellRect(hc + 1, hr);
    enabled = disabled = null;
    w.onMouseEvent(new MouseEvent(MouseAction.ButtonDown, MouseButton.Left, 0,
        cast(short)(w.clientRect.left + cb.middlex), cast(short)(w.clientRect.top + cb.middley)));
    assert(disabled == [[b1]] && w.item(w.row) is b1);
    w.onMouseEvent(new MouseEvent(MouseAction.ButtonDown, MouseButton.Left, 0,
        cast(short)(w.clientRect.left + loc.middlex), cast(short)(w.clientRect.top + loc.middley)));
    assert(disabled == [[b1]] && !enabled.length && w.item(w.row) is b2);
    assert(w.cellPopupMenu(w, 1, 0) !is null);
    // a double click on a check box switches it twice and doesn't go to the source
    wentTo = null;
    foreach (dbl; [false, true]) {
        auto e = new MouseEvent(MouseAction.ButtonDown, MouseButton.Left, 0,
            cast(short)(w.clientRect.left + cb.middlex), cast(short)(w.clientRect.top + cb.middley));
        if (dbl) { // a down, an up and a down: the second down of a double click
            e.lbutton.down(e.x, e.y, 0);
            e.lbutton.up(e.x, e.y, 0);
            e.lbutton.down(e.x, e.y, 0);
            assert(e.doubleClick);
        }
        w.onMouseEvent(e);
        w.onMouseEvent(new MouseEvent(MouseAction.ButtonUp, MouseButton.Left, 0,
            cast(short)(w.clientRect.left + cb.middlex), cast(short)(w.clientRect.top + cb.middley)));
    }
    assert(disabled == [[b1], [b1], [b1]] && !wentTo.length); // after the single click above
    // drawn without the check box image (none in the test's drawable cache)
    auto buf = new ColorDrawBuf(400, 300);
    scope (exit) destroy(buf);
    w.onDraw(buf);
}
