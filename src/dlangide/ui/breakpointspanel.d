/// The Breakpoints panel (#78): the workspace's breakpoints, with or without a debug session
module dlangide.ui.breakpointspanel;

import dlangui;
import ddebug.common.debugger : Breakpoint, BreakpointState;
import dlangide.ui.commands;

/**
    A tab of the output panel listing the workspace's breakpoints: one row each with an enabled check box, the
    location (file in its project, line), the condition, and the project. During a debug session the debugger's
    states fill the hit count and the function (or "pending", or the debugger's message). Double click or Enter
    goes to the line, Space switches the check box (so does a click on it), Delete removes the breakpoint, F2 or a
    double click on the condition edits it; the context menu has these and Enable, Disable, Delete for all.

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
    /// set the breakpoint's condition (empty: none)
    void delegate(Breakpoint bp, string condition) conditionRequested;
    /// the Project column's text, e.g. a DUB package with the version in use; null: `projectLabel()`
    string delegate(Breakpoint bp) projectLabelOf;

    /// true if the breakpoint's file isn't known: its project or DUB package isn't in the workspace (#706); its row is
    /// greyed, and Go to does nothing
    static bool isUnresolved(const Breakpoint bp) {
        return !bp.fullFilePath.length;
    }

    /// the project name; a DUB package's with the version the breakpoint was set in (#700)
    static string projectLabel(const Breakpoint bp) {
        return bp.dependencyVersion.length ? bp.projectName ~ " " ~ bp.dependencyVersion : bp.projectName;
    }

    enum COL_CHECK = 0;
    enum COL_LOCATION = 1;
    enum COL_CONDITION = 2;
    enum COL_HITS = 3;
    enum COL_FUNCTION = 4;
    enum COL_PROJECT = 5;
    private enum COLS = 6;

    private Breakpoint[] _items; // the rows, sorted
    private BreakpointState[int] _states; // by Breakpoint.id; empty without a debug session
    private int _popupRow = -1;  // the row of the open context menu

    this() {
        super(ID);
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        showColHeaders = true;
        showRowHeaders = false;
        rowSelect = true;
        customCellAdapter = new CheckBoxCells();
        resize(COLS, 0);
        setColTitle(COL_CHECK, UIString.fromRaw(""d));
        setColTitle(COL_LOCATION, UIString.fromId("BREAKPOINT_COL_LOCATION"c));
        setColTitle(COL_CONDITION, UIString.fromId("BREAKPOINT_COL_CONDITION"c));
        setColTitle(COL_HITS, UIString.fromId("BREAKPOINT_COL_HITS"c));
        setColTitle(COL_FUNCTION, UIString.fromId("BREAKPOINT_COL_FUNCTION"c));
        setColTitle(COL_PROJECT, UIString.fromId("BREAKPOINT_COL_PROJECT"c));
        cellActivated = delegate(GridWidgetBase source, int col, int row) { goTo(item(row)); };
        cellPopupMenu = delegate(GridWidgetBase source, int col, int row) {
            _popupRow = row;
            Breakpoint bp = item(row);
            MenuItem menu = breakpointMenuItems(bp !is null, bp is null || bp.enabled, _items.length > 0,
                bp && !isUnresolved(bp));
            return menu.subitemCount ? menu : null; // no empty popup in an empty panel
        };
        menuItemAction = delegate(const Action a) { return handleBreakpointAction(a.id, item(_popupRow)); };
        // the condition is edited in place; Enter applies it
        cellEditStart = delegate(GridWidgetBase source, int col, int row, EditLine editor) {
            return col == COL_CONDITION && item(row) !is null;
        };
        cellEditEnd = delegate(GridWidgetBase source, int col, int row, dstring text) {
            import std.string : strip;
            import std.conv : to;
            Breakpoint bp = item(row);
            string condition = text.to!string.strip;
            if (bp && condition != bp.condition && conditionRequested)
                conditionRequested(bp, condition);
            return true;
        };
    }

    /// the rows, sorted by project, file and line; the selected breakpoint stays selected
    @property Breakpoint[] breakpoints() { return _items; }
    /// ditto
    @property void breakpoints(Breakpoint[] list) {
        import std.algorithm : sort;
        import std.conv : to;
        Breakpoint selected = item(row);
        // a file outside the workspace's projects by its full path (#690)
        static string shownFile(Breakpoint bp) {
            return bp.projectFilePath.length ? bp.projectFilePath : bp.fullFilePath.length ? bp.fullFilePath : bp.file;
        }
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
        resize(COLS, cast(int)_items.length);
        int newRow = -1;
        foreach (i, bp; _items) {
            setCellText(COL_LOCATION, cast(int)i, UIString.fromRaw((shownFile(bp) ~ ":" ~ bp.line.to!string).to!dstring));
            setCellText(COL_CONDITION, cast(int)i, UIString.fromRaw(bp.condition.to!dstring));
            // a DUB package with its version (#700)
            string project = projectLabelOf ? projectLabelOf(bp) : projectLabel(bp);
            setCellText(COL_PROJECT, cast(int)i, UIString.fromRaw(project.to!dstring));
            fillStateCells(cast(int)i);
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

    /// the debugger's states, by `Breakpoint.id` (null: no debug session): hit counts and functions
    @property void states(BreakpointState[int] states) {
        _states = states;
        foreach (i; 0 .. cast(int)_items.length)
            fillStateCells(i);
        autoFitColumnWidths();
        invalidate();
    }

    private void fillStateCells(int r) {
        import std.conv : to;
        dstring hits, func;
        if (BreakpointState* st = _items[r].id in _states) {
            hits = st.hitCount.to!dstring;
            if (st.message.length)
                func = st.message.to!dstring;
            else if (!st.bound)
                func = UIString.fromId("BREAKPOINT_PENDING"c).value;
            else
                func = st.func.to!dstring;
        } else if (isUnresolved(_items[r]))
            func = UIString.fromId("BREAKPOINT_UNRESOLVED"c).value; // (#706)
        setCellText(COL_HITS, r, UIString.fromRaw(hits));
        setCellText(COL_FUNCTION, r, UIString.fromRaw(func));
    }

    /// opens the editor on the condition of row `r`; false if there is no such row or nothing to send it to
    bool editCondition(int r) {
        return item(r) && conditionRequested && editCell(COL_CONDITION, r);
    }

    /// the breakpoint of row `r`, or null
    Breakpoint item(int r) {
        return r >= 0 && r < _items.length ? _items[r] : null;
    }

    /// the context menu: the items for one row (`hasRow`, Enable or Disable by `enabled`, Go to disabled without
    /// `canGoTo`), then the ones for all
    package static MenuItem breakpointMenuItems(bool hasRow, bool enabled, bool any, bool canGoTo = true) {
        MenuItem menu = new MenuItem(null);
        if (hasRow) {
            menu.add(canGoTo ? ACTION_BREAKPOINT_GO_TO : ACTION_BREAKPOINT_GO_TO.clone().state(ACTION_STATE_DISABLE));
            if (!canGoTo) // also before the menu takes the state of its actions when it opens
                menu.subitem(menu.subitemCount - 1).enabled = false;
            menu.add(enabled ? ACTION_BREAKPOINT_DISABLE : ACTION_BREAKPOINT_ENABLE);
            menu.add(ACTION_BREAKPOINT_EDIT_CONDITION);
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
            case IDEActions.BreakpointEditCondition:
                editCondition(cast(int)rowOf(bp));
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

    private ptrdiff_t rowOf(Breakpoint bp) {
        import std.algorithm : countUntil;
        return bp ? _items.countUntil!(a => a is bp) : -1;
    }

    private void goTo(Breakpoint bp) {
        if (bp && !isUnresolved(bp) && goToRequested)
            goToRequested(bp);
    }

    /// the texts of unresolved breakpoints are greyed (#706)
    override protected void drawCell(DrawBuf buf, Rect rc, int col, int row) {
        Breakpoint bp = item(row);
        if (!bp || !isUnresolved(bp) || (_customCellAdapter && _customCellAdapter.isCustomCell(col, row)))
            return super.drawCell(buf, rc, col, row);
        dstring txt = cellText(col, row);
        if (!txt.length)
            return;
        rc = cellTextRect(rc);
        FontRef fnt = font;
        applyTextAlign(rc, fnt.textSize(txt), Align.Left, Align.VCenter, fnt.get);
        fnt.drawText(buf, rc.left, rc.top, txt, greyed(textColor));
    }

    /// `color` half transparent (dlangui's alpha: 0 opaque, 0xFF transparent)
    static uint greyed(uint color) pure nothrow @nogc @safe {
        uint alpha = color >> 24;
        return ((alpha + (0x100 - alpha) / 2) << 24) | (color & 0xFFFFFF);
    }

    private void toggle(Breakpoint bp) {
        if (bp && enableRequested)
            enableRequested([bp], !bp.enabled);
    }

    override bool onKeyEvent(KeyEvent event) {
        if (event.action == KeyAction.KeyDown && !(event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Shift))
                && !isEditing) {
            if (event.keyCode == KeyCode.F2) {
                editCondition(row); // in any column (the grid would edit the current cell, the check box's)
                return true;
            }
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
        // a double click on the condition edits it
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left && !isEditing) {
            int c, r;
            Rect rc;
            if (pointToCell(event.x - _clientRect.left, event.y - _clientRect.top, c, r, rc) && r >= _headerRows) {
                Breakpoint bp = item(r - _headerRows);
                if (bp && c == _headerCols + COL_CHECK) {
                    if (canFocus && !focused)
                        setFocus();
                    selectCell(c, r);
                    toggle(bp);
                    return true;
                }
                if (bp && c == _headerCols + COL_CONDITION && event.doubleClick && editCondition(r - _headerRows))
                    return true;
            }
        }
        return super.onMouseEvent(event);
    }

    /// the check boxes in the first column (an object of its own: the grid has methods with the adapter's names)
    private class CheckBoxCells : CustomGridCellAdapter {
        bool isCustomCell(int col, int row) {
            return col == COL_CHECK && row >= 0;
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
            // greyed for an unresolved breakpoint; it can still be switched (#706)
            img.drawTo(buf, r, (isUnresolved(bp) ? 0 : State.Enabled) | (bp.enabled ? State.Checked : 0));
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
        b.fullFilePath = file.length ? "/src/" ~ file : null; // resolved: the file is known (#706)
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
    alias W = BreakpointsWidget;
    assert(w.breakpoints == [b4, b1, noPath] && w.cellText(W.COL_LOCATION, 2) == "x.d:5"d);
    w.breakpoints = [b1, b2, b3, b4];
    assert(w.rows == 4 && w.breakpoints == [b4, b3, b2, b1]);
    assert(w.cellText(W.COL_LOCATION, 1) == "source/a.d:3"d && w.cellText(W.COL_PROJECT, 1) == "p"d
        && w.cellText(W.COL_LOCATION, 0) == "z.d:1"d);
    // a DUB package with its version: the one set in, or as the IDE says (the one in use)
    b4.dependencyVersion = "1.2.3";
    w.breakpoints = [b1, b2, b3, b4];
    assert(w.cellText(W.COL_PROJECT, 0) == "lib 1.2.3"d && w.cellText(W.COL_PROJECT, 1) == "p"d);
    w.projectLabelOf = (Breakpoint b) => b is b4 ? "lib 1.2.4" : W.projectLabel(b);
    w.breakpoints = [b1, b2, b3, b4];
    assert(w.cellText(W.COL_PROJECT, 0) == "lib 1.2.4"d && w.cellText(W.COL_PROJECT, 1) == "p"d);
    w.projectLabelOf = null;
    b4.dependencyVersion = null;
    w.breakpoints = [b1, b2, b3, b4];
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
    assert(m.subitemCount == 8 && m.subitem(1).action.id == IDEActions.BreakpointEnable
        && m.subitem(2).action.id == IDEActions.BreakpointEditCondition);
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
    Rect loc = w.cellRect(hc + W.COL_LOCATION, hr);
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

    // conditions (#78 part 2): shown, edited with F2, a double click on the cell or the menu; Enter applies
    string[] conditions;
    b1.condition = "x > 1";
    w.breakpoints = [b1, b2]; // rows: b2, b1
    assert(w.cellText(W.COL_CONDITION, 1) == "x > 1"d && w.cellText(W.COL_CONDITION, 0) == ""d);
    assert(!w.editCondition(1)); // nothing to send it to
    w.conditionRequested = (Breakpoint b, string c) { conditions ~= (b is b1 ? "b1 " : "b2 ") ~ c; };
    w.selectCell(hc, 1 + hr);
    assert(w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.F2, 0)) && w.isEditing);
    assert(w.editCol == W.COL_CONDITION && w.editRow == 1 && w.cellEditor.text == "x > 1"d);
    void enter() {
        w.cellEditor.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.RETURN, 0));
        w.cellEditor.onKeyEvent(new KeyEvent(KeyAction.KeyUp, KeyCode.RETURN, 0));
    }
    w.cellEditor.text = "  x > 2 "d;
    enter();
    assert(conditions == ["b1 x > 2"] && !w.isEditing);
    assert(w.editCondition(1));
    enter(); // unchanged: nothing sent
    assert(conditions.length == 1 && !w.isEditing);
    assert(w.editCondition(1));
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.SPACE, 0)); // keys of the open editor: not the grid's
    assert(disabled.length == 3);
    w.cancelEdit();
    assert(!w.editCell(W.COL_LOCATION, 1) && !w.isEditing); // only the condition
    assert(w.handleBreakpointAction(IDEActions.BreakpointEditCondition, b2) && w.isEditing && w.editRow == 0);
    w.cellEditor.text = "y"d;
    enter();
    assert(conditions == ["b1 x > 2", "b2 y"]);
    Rect cond = w.cellRect(hc + W.COL_CONDITION, hr); // b2's condition
    auto dbl = new MouseEvent(MouseAction.ButtonDown, MouseButton.Left, 0,
        cast(short)(w.clientRect.left + cond.middlex), cast(short)(w.clientRect.top + cond.middley));
    dbl.lbutton.down(dbl.x, dbl.y, 0); // a down, an up and a down: the second down of a double click
    dbl.lbutton.up(dbl.x, dbl.y, 0);
    dbl.lbutton.down(dbl.x, dbl.y, 0);
    assert(dbl.doubleClick && w.onMouseEvent(dbl) && w.isEditing && w.editRow == 0 && !wentTo.length);
    w.cancelEdit();

    // the debugger's states: hits and the function, "pending", or its message; none without a session
    BreakpointState[int] states;
    states[b1.id] = BreakpointState(b1.id, 3, true, "D main", null);
    states[b2.id] = BreakpointState(b2.id, 0, false, null, null);
    w.states = states;
    assert(w.cellText(W.COL_HITS, 1) == "3"d && w.cellText(W.COL_FUNCTION, 1) == "D main"d);
    assert(w.cellText(W.COL_HITS, 0) == "0"d && w.cellText(W.COL_FUNCTION, 0) == UIString.fromId("BREAKPOINT_PENDING"c).value);
    states[b2.id] = BreakpointState(b2.id, 0, false, null, "No symbol \"y\" in current context.");
    w.states = states;
    assert(w.cellText(W.COL_FUNCTION, 0) == "No symbol \"y\" in current context."d);
    w.breakpoints = [b1, b2, b3]; // kept when the list changes
    assert(w.cellText(W.COL_HITS, 2) == "3"d && w.cellText(W.COL_HITS, 0) == ""d); // rows: b3, b2, b1
    w.states = null;
    assert(w.cellText(W.COL_HITS, 2) == ""d && w.cellText(W.COL_FUNCTION, 2) == ""d);
    // drawn without the check box image (none in the test's drawable cache)
    auto buf = new ColorDrawBuf(400, 300);
    scope (exit) destroy(buf);
    w.onDraw(buf);

    // unresolved (#706): its project isn't in the workspace; greyed, with a note, no Go to; can be switched, removed
    auto lost = bp("gone", "source/c.d", 4);
    lost.fullFilePath = null;
    w.breakpoints = [b1, lost]; // rows: lost, b1
    assert(W.isUnresolved(lost) && !W.isUnresolved(b1));
    assert(w.cellText(W.COL_FUNCTION, 0) == UIString.fromId("BREAKPOINT_UNRESOLVED"c).value
        && w.cellText(W.COL_FUNCTION, 1) == ""d && w.cellText(W.COL_LOCATION, 0) == "source/c.d:4"d);
    wentTo = enabled = disabled = removed = null;
    assert(w.handleBreakpointAction(IDEActions.BreakpointGoTo, lost) && !wentTo.length);
    w.selectCell(hc, hr);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.RETURN, 0));
    assert(!wentTo.length);
    MenuItem pm = w.cellPopupMenu(w, 1, 0);
    assert(pm.subitem(0).action.id == IDEActions.BreakpointGoTo && !pm.subitem(0).enabled);
    pm = w.cellPopupMenu(w, 1, 1);
    assert(pm.subitem(0).action.id == IDEActions.BreakpointGoTo && pm.subitem(0).enabled);
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.SPACE, 0));
    w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.DEL, 0));
    assert(disabled == [[lost]] && removed == [[lost]]);
    // the debugger's state, if any, instead of the note
    states = null;
    states[lost.id] = BreakpointState(lost.id, 0, false, null, null);
    w.states = states;
    assert(w.cellText(W.COL_FUNCTION, 0) == UIString.fromId("BREAKPOINT_PENDING"c).value);
    w.states = null;
    // half transparent: dlangui's alpha is 0 for opaque
    assert(W.greyed(0x000000) == 0x80000000 && W.greyed(0x40123456) == 0xA0123456 && W.greyed(0xFF00FF00) == 0xFF00FF00);
    w.onDraw(buf);
}
