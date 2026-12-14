module dlangide.ui.watchpanel;

import dlangui;

import std.string : format, indexOf;
import std.utf : toUTF32, toUTF8;
import ddebug.common.debugger;
import dlangide.ui.commands;
import dlangide.ui.memoryview : addressOfExpression;

/// the suffix of the id of the placeholder child shown while a variable's children are requested (#637)
enum LOADING_ITEM_ID_SUFFIX = "\n...";

/// what `updateVariableItems()` leaves to its caller
struct VariableItemsUpdate {
    /// items to expand (they were expanded before, and are lazy now): expanding them requests their children
    TreeItem[] toExpand;
    /// expanded items that keep their children until new ones are received: request their children again
    TreeItem[] toRefresh;
}

/**
    Updates the children of `parent` to `vars` (#637): items are kept by `DebugVariable.id` (their expanded state
    and selection stay), get the variable's name, value and type, and are added, removed or reordered as needed.
    A variable with children gets a lazy item, which gets its children when expanded; one expanded before (its id
    in `expandedIds`) is expanded again if `parentShown`. The children of a variable whose number of children is
    not known yet (-1) are left as they are. A selection below `parent` is cleared when items are reordered: the
    caller restores it by id.

    Values that differ from `previousValues` (by id; the values received at the previous stop for the same place)
    are marked with `GridCellFlag.Changed` (#638). Not marked: variables without a previous value, values not read
    (`{...}`, either one), and ids with `#` (locals with the same name, numbered by their order). Values are
    compared as the debugger prints them: a change past GDB's print limit (200 elements, then "...") isn't marked.

    A short value (`DebugVariable.valueIncomplete`, #641) is not marked; with `keepShownValues` (the variables are
    from the place the items show) an item keeps the value it shows until the full value is read.
*/
VariableItemsUpdate updateVariableItems(TreeItem parent, DebugVariable[] vars, bool[string] expandedIds, bool parentShown,
        const dstring[string] previousValues = null, bool keepShownValues = false) {
    VariableItemsUpdate res;
    TreeItem[string] existing;
    for (int i = 0; i < parent.childCount; i++)
        existing[parent.child(i).id] = parent.child(i);
    TreeItem[] items;
    bool sameOrder = parent.childCount == vars.length;
    foreach (i, v; vars) {
        TreeItem* p = v.id in existing;
        TreeGridItem item = p ? cast(TreeGridItem)*p : null;
        dstring value = toUTF32(v.value);
        // a short value (#641): the one shown is kept until the full value is read (no flicker at each stop)
        if (v.valueIncomplete && keepShownValues && item && item.cell(1).text.value.length)
            value = item.cell(1).text.value;
        uint flags = !v.valueIncomplete && isChangedValue(previousValues, v.id, value) ? GridCellFlag.Changed : 0;
        TreeGridCell[] cells = [TreeGridCell(""d), TreeGridCell(value, flags), TreeGridCell(toUTF32(v.type))];
        if (item) {
            existing.remove(v.id);
            item.text = toUTF32(v.name);
        } else {
            item = new TreeGridItem(v.id, toUTF32(v.name));
        }
        item.cells = cells;
        if (sameOrder && parent.child(cast(int)i) !is item)
            sameOrder = false;
        items ~= item;
    }
    // the same items in the same order, or all removed and the new list added (also when some are gone)
    if (!sameOrder) {
        // cleared at once: removing the selected item would move the selection to another one each time
        if (TreeItems r = parent.root)
            if (r.selectedItem && r.selectedItem !is parent && parent.isAncestorOf(r.selectedItem))
                r.selectItem(null);
        while (parent.childCount)
            parent.removeChild(0);
        foreach (item; items)
            parent.addChild(item);
    }
    foreach (id, item; existing)
        destroy(item); // the items of variables that are gone
    foreach (i, v; vars) {
        TreeItem item = items[i];
        // decided first: making an expanded item lazy collapses it, which may change `expandedIds`
        bool expandAgain = parentShown && (v.id in expandedIds) !is null;
        if (v.numChildren < 0) {
            // not known yet: as it is
        } else if (v.numChildren == 0) {
            item.lazyChildren = false;
            if (item.childCount)
                item.clear();
        } else if (item.expanded && item.childCount && !item.lazyChildren) {
            res.toRefresh ~= item;
        } else {
            item.lazyChildren = true; // drops children read before: they are read again when expanded
            if (expandAgain)
                res.toExpand ~= item;
        }
    }
    return res;
}

/// GDB's value of a compound child that wasn't read
private enum NOT_READ_VALUE = "{...}"d;

/// true if `value` of the variable `id` differs from its value at the previous stop (#638)
bool isChangedValue(const dstring[string] previousValues, string id, dstring value) {
    const(dstring)* previous = id in previousValues;
    return previous && *previous != value && *previous != NOT_READ_VALUE && value != NOT_READ_VALUE
        && id.indexOf('#') < 0;
}

/// the generation of a window after a new stop until the stop's variables arrive: replies to older requests don't match
private enum ulong NO_GENERATION = ulong.max;

/// clears the changed marks of the values below `parent` (#638)
void clearChangedMarks(TreeItem parent) {
    for (int i = 0; i < parent.childCount; i++) {
        TreeItem child = parent.child(i);
        if (auto gridItem = cast(TreeGridItem)child) {
            TreeGridCell value = gridItem.cell(1);
            if (value.flags & GridCellFlag.Changed) {
                value.flags &= ~GridCellFlag.Changed;
                gridItem.setCell(1, value);
            }
        }
        clearChangedMarks(child);
    }
}

/// the column of the values
enum VALUE_COLUMN = 1;

/// the variables of a stack frame as a tree (#637): Name (the tree), Value, Type
class VariablesWindow : TreeGridWidget {
    /// called to request the children of a variable (`DebugVariable.id`) of the variables of a generation
    void delegate(ulong generation, string id) childrenRequested;

    protected ulong _generation;
    /// ids of the items expanded by the user: they are expanded again when the variables are updated
    protected bool[string] _expandedIds;
    /// ids whose children this window requested in the current generation: other replies are not for it
    protected bool[string] _requestedIds;
    /// true while the window updates its items: their expanded states change, not the user's choices
    protected bool _updating;
    /// where the variables shown are from (thread, function, stack depth; null if not known): values are compared
    /// within the same place only (#638)
    protected string _place;
    /// the values received at the current stop, by place and id (#638)
    protected dstring[string][string] _stopValues;
    /// the values received at the previous stop, by place and id: the values that differ are marked (#638)
    protected dstring[string][string] _previousValues;
    /// called to read the full values of variables shown in a short form (#641)
    void delegate(ulong generation, string[] ids) valuesRequested;
    /// the short values (`DebugVariable.valueIncomplete`) of the current generation, by id: shown again if the full
    /// value can't be read
    protected string[string] _shortValues;
    /// ids whose full values this window requested in the current generation
    protected bool[string] _requestedValueIds;
    /// full values received in the current generation, by id (also the ones another window requested: a child
    /// listed later uses them)
    protected string[string] _fullValues;
    /// the variables of the current generation are from the place the items showed before (same run): an item
    /// keeps its value until the full value is read; from another place it would be another variable's (#641)
    protected bool _samePlaceShown;

    this(string ID = null) {
        super(ID);
        cols = 3;
        treeColumn = 0;
        layoutHeight = FILL_PARENT;
        layoutWidth = FILL_PARENT;
        setColTitle(0, UIString.fromId("WATCH_COL_VARIABLE"c));
        setColTitle(1, UIString.fromId("WATCH_COL_VALUE"c));
        setColTitle(2, UIString.fromId("WATCH_COL_TYPE"c));
        childrenNeeded = delegate(TreeItems source, TreeItem item) {
            // a placeholder until the children are received
            item.addChild(new TreeGridItem(item.id ~ LOADING_ITEM_ID_SUFFIX, "..."d));
            requestChildren(item.id);
        };
        expandedChange = delegate(TreeItems source, TreeItem item) {
            if (_updating)
                return;
            if (item.expanded)
                _expandedIds[item.id] = true;
            else
                _expandedIds.remove(item.id);
        };
        initPopupMenu();
        // a new value (#651): F2, a double click on the value or Set value; the debugger assigns it, then the
        // variables are read again (the value shown until then is the old one)
        cellEditStart = delegate(GridWidgetBase source, int col, int row, EditLine editor) {
            if (col != VALUE_COLUMN || !canEditValue(cast(TreeItem)nodeAt(row)))
                return false;
            _editStartText = editor.text;
            return true;
        };
        cellEditEnd = delegate(GridWidgetBase source, int col, int row, dstring text) {
            import std.string : strip;
            auto item = cast(TreeItem)nodeAt(row);
            string expr = toUTF8(text).strip;
            // unchanged: nothing to assign (the value as shown is often no expression: `97 'a'` for a char)
            if (item && expr.length && text.strip != _editStartText.strip && assignRequested)
                assignRequested(_generation, item.id, expr);
            return true;
        };
    }

    /// called to assign an expression to a variable (`DebugVariable.id`) of a generation (#651)
    void delegate(ulong generation, string id, string expression) assignRequested;
    /// ids of the variables that can get a new value (`DebugVariable.editable`)
    protected bool[string] _editable;
    protected bool _paused;
    /// the text of the editor when the edit started
    protected dstring _editStartText;

    /// the program is paused: values can be edited (#651) and read (#641); an open editor is closed when turned off
    @property bool paused() { return _paused; }
    /// ditto
    @property void paused(bool flag) {
        _paused = flag;
        if (!flag)
            cancelEdit();
        else
            invalidate(); // the rows in view request their values when drawn
    }

    /// true if the value of `item` can be edited: not between a new stop and its variables (the rows are the
    /// previous stop's)
    bool canEditValue(TreeItem item) {
        return item && _paused && assignRequested && _generation != NO_GENERATION
            && (item.id in _editable) !is null;
    }

    /// opens the editor on the value of `item`; false if it can't be edited
    bool editValue(TreeItem item) {
        if (!canEditValue(item))
            return false;
        int row = rowOf(item);
        return row >= 0 && editCell(VALUE_COLUMN, row);
    }

    /// F2 edits the value of the selected row (in any column; the Watch tab edits the expression of a watch row)
    override bool onKeyEvent(KeyEvent event) {
        if (event.action == KeyAction.KeyDown && event.keyCode == KeyCode.F2 && !isEditing
                && !(event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Shift))) {
            if (editValue(items.selectedItem))
                return true;
        }
        return super.onKeyEvent(event);
    }

    /// a double click on an editable value edits it, also a pointer's (the expander expands it); elsewhere it
    /// expands or collapses the row
    override bool onMouseEvent(MouseEvent event) {
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left && event.doubleClick
                && !isEditing) {
            int c, r;
            Rect rc;
            if (pointToCell(event.x - _clientRect.left, event.y - _clientRect.top, c, r, rc)
                    && c - _headerCols == VALUE_COLUMN && r >= _headerRows)
                if (editValue(cast(TreeItem)nodeAt(r - _headerRows)))
                    return true;
        }
        return super.onMouseEvent(event);
    }

    protected void requestChildren(string id) {
        if (id in _requestedIds)
            return; // a reply is on its way
        _requestedIds[id] = true;
        if (childrenRequested)
            childrenRequested(_generation, id);
    }

    /**
        The program stopped again (#638): the values received since the previous stop are the ones the values of
        this stop are compared with, and the marks of the previous stop are cleared. Replies to requests of the
        previous stop are ignored from now on. Stops are told apart by the paused state, which arrives before the
        stop's variables: the debugger lists them before it runs the next step command.
    */
    void newStop() {
        _previousValues = _stopValues;
        _stopValues = null;
        _generation = NO_GENERATION;
        _requestedIds = null;
        clearValueRequests();
        clearChangedMarks(items);
    }

    /// the program is started again (#638): nothing to compare the values of its first stop with, and replies to
    /// requests of the old run are ignored
    void resetStops() {
        newStop();
        _previousValues = null;
        _place = null; // the values shown are the old run's
    }

    /**
        Shows the variables of a frame. `place` tells where they are from (thread, function, stack depth; null if
        not known): the values that differ from the ones received for the same place at the previous stop are
        marked until the next stop (#638), also when another frame is selected in between.
    */
    void setFrame(DebugFrame frame, string place = null) {
        DebugVariable[] vars = frame && frame.locals ? frame.locals.variables : null;
        startFrame(frame && frame.locals ? frame.locals.generation : 0, place);
        update(items, vars, true);
    }

    /// the variables of another generation and place will be shown: replies to older requests don't match
    protected void startFrame(ulong generation, string place) {
        if (generation != _generation) {
            _requestedIds = null;
            _samePlaceShown = place !is null && place == _place;
            _place = place;
            clearValueRequests();
        }
        _generation = generation;
    }

    protected void clearValueRequests() {
        _shortValues = null;
        _requestedValueIds = null;
        _fullValues = null;
    }

    /// requests the full values of the rows in view that show a short value (#641): the visible rows only, so an
    /// expanded array costs as many commands as rows are shown, not as it has elements
    protected void requestVisibleValues() {
        if (!_paused || !valuesRequested || _generation == NO_GENERATION || !_shortValues.length)
            return;
        Point ns = nonScrollAreaPixels;
        int first = rowByAbsoluteY(ns.y + _scrollY);
        int last = rowByAbsoluteY(_scrollY + _clientRect.height - 1);
        if (first < _headerRows)
            first = _headerRows;
        string[] ids;
        for (int r = first; r <= last && r < _rows; r++) {
            auto item = cast(TreeItem)nodeAt(r - _headerRows);
            if (item && (item.id in _shortValues) && !(item.id in _requestedValueIds)) {
                _requestedValueIds[item.id] = true;
                ids ~= item.id;
            }
        }
        if (ids.length)
            valuesRequested(_generation, ids);
    }

    /// the rows drawn are the rows in view: their short values are requested (#641)
    override void onDraw(DrawBuf buf) {
        super.onDraw(buf);
        requestVisibleValues();
    }

    /// full values (#641), requested by this window or another one: shown with their changed marks (#638); a
    /// value not read at the previous stop (its row wasn't in view) has nothing to be compared with
    void onVariableValues(ulong generation, string[] ids, string[] values) {
        if (generation != _generation)
            return;
        const(dstring[string])* previous = _place ? _place in _previousValues : null;
        foreach (i, id; ids) {
            if (values[i].length)
                _fullValues[id] = values[i];
            string* shortValue = id in _shortValues;
            if (!shortValue)
                continue;
            string value = values[i].length ? values[i] : *shortValue;
            _shortValues.remove(id);
            auto item = cast(TreeGridItem)items.findItemById(id);
            if (!item)
                continue;
            dstring text = toUTF32(value);
            bool changed = values[i].length && isChangedValue(previous ? *previous : null, id, text);
            TreeGridCell cell = item.cell(VALUE_COLUMN);
            cell.text = UIString.fromRaw(text);
            cell.flags = changed ? cell.flags | GridCellFlag.Changed : cell.flags & ~GridCellFlag.Changed;
            item.setCell(VALUE_COLUMN, cell);
            if (_place && values[i].length)
                _stopValues[_place][id] = text;
        }
    }

    /// called with the expression of a variable to watch (#650)
    void delegate(string expression) addWatchRequested;
    /// called with the expression of a variable's address to show in the Memory tab (#653)
    void delegate(string addressExpression) showMemoryRequested;
    /// the item the popup menu was shown for
    protected TreeItem _menuItem;
    /// the expressions of the variables shown, by id (`DebugVariable.expr`, #650)
    protected string[string] _exprs;

    /// a popup menu with "Add watch" for the variables that have an expression (#650), "Set value" for the ones
    /// that can be assigned (#651) and "Show in memory" for the ones with an expression (#653)
    protected void initPopupMenu() {
        popupMenu = delegate(TreeItems source, TreeItem item) {
            bool watch = addWatchRequested && (item.id in _exprs);
            bool assign = assignRequested && (item.id in _editable);
            bool memory = showMemoryRequested && memoryExpression(item).length;
            if (!watch && !assign && !memory)
                return cast(MenuItem)null;
            _menuItem = item;
            selectItem(item);
            return variableMenuItems(watch, assign, memory);
        };
        menuItemAction = delegate(const Action a) {
            return handleVariableAction(a.id, _menuItem);
        };
    }

    /// the context menu of a variable: Add watch, Set value, Show in memory (a function for the unittest of the access
    /// keys, #630)
    package static MenuItem variableMenuItems(bool watch, bool assign, bool memory) {
        MenuItem menu = new MenuItem(null);
        if (watch)
            menu.add(ACTION_DEBUG_ADD_VARIABLE_WATCH);
        if (assign)
            menu.add(ACTION_DEBUG_SET_VARIABLE_VALUE);
        if (memory)
            menu.add(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
        return menu;
    }

    /// the expression of the variable of `item` for "Show in memory" (#653), null if it has none
    protected string memoryExpression(TreeItem item) {
        return item ? _exprs.get(item.id, null) : null;
    }

    /// Add watch, Set value and Show in memory for `item`
    protected bool handleVariableAction(int actionId, TreeItem item) {
        if (actionId == IDEActions.DebugShowVariableInMemory) {
            string expr = memoryExpression(item);
            if (expr.length && showMemoryRequested && _paused)
                showMemoryRequested(addressOfExpression(expr));
            return true;
        }
        if (actionId == IDEActions.DebugAddVariableWatch && item && addWatchRequested) {
            if (string* expr = item.id in _exprs)
                addWatchRequested(*expr);
            return true;
        }
        if (actionId == IDEActions.DebugSetVariableValue) {
            editValue(item);
            return true;
        }
        return false;
    }

    override bool handleActionStateRequest(const Action a) {
        if (a.id == IDEActions.DebugAddVariableWatch) {
            a.state = ACTION_STATE_ENABLED;
            return true;
        }
        if (a.id == IDEActions.DebugSetVariableValue) {
            a.state = canEditValue(_menuItem) ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
            return true;
        }
        if (a.id == IDEActions.DebugShowVariableInMemory) {
            a.state = _paused && memoryExpression(_menuItem).length ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
            return true;
        }
        return super.handleActionStateRequest(a);
    }

    /// the locals of the current frame again, with their types and numbers of children
    void onVariableInfo(ulong generation, DebugVariable[] variables) {
        if (generation == _generation)
            update(items, variables, true);
    }

    /// the children of a variable, requested with `childrenRequested`
    void onVariableChildren(ulong generation, string id, DebugVariable[] children) {
        if (generation != _generation || !(id in _requestedIds))
            return;
        _requestedIds.remove(id);
        if (TreeItem item = items.findItemById(id))
            update(item, children, item.isFullyExpanded);
    }

    /// updates the children of `parent`, then expands and refreshes the items that were expanded
    protected void update(TreeItem parent, DebugVariable[] vars, bool parentShown) {
        TreeItem selected = items.selectedItem;
        string selectedId = selected ? selected.id : null;
        _updating = true;
        scope(exit)
            _updating = false;
        // short values whose full values were received already (#641); copies: the same variables go to all windows
        vars = vars.dup;
        foreach (ref v; vars) {
            if (!v.valueIncomplete)
                continue;
            if (string* full = v.id in _fullValues) {
                v = new DebugVariable(v);
                v.value = *full;
                v.valueIncomplete = false;
            }
        }
        const(dstring[string])* previous = _place ? _place in _previousValues : null;
        VariableItemsUpdate res = updateVariableItems(parent, vars, _expandedIds, parentShown,
            previous ? *previous : null, _samePlaceShown);
        foreach (v; vars) {
            if (v.valueIncomplete) {
                _shortValues[v.id] = v.value; // its full value is compared when it is received
            } else {
                _shortValues.remove(v.id);
                if (_place)
                    _stopValues[_place][v.id] = toUTF32(v.value);
            }
        }
        foreach (v; vars) {
            if (v.expr.length)
                _exprs[v.id] = v.expr;
            else
                _exprs.remove(v.id);
            if (v.editable)
                _editable[v.id] = true;
            else
                _editable.remove(v.id);
        }
        foreach (item; res.toExpand)
            item.expand(); // a lazy item: requests its children
        foreach (item; res.toRefresh)
            requestChildren(item.id);
        restoreSelection(selectedId);
    }

    protected void restoreSelection(string selectedId) {
        if (!selectedId)
            return;
        TreeItem selected = items.selectedItem;
        if (selected && selected.id == selectedId)
            return;
        if (TreeItem item = items.findItemById(selectedId))
            selectItem(item);
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone) {
            return;
        }
        super.layout(rc);
        // the tree column is as wide as its rows; Value and Type share the rest
        int rest = clientRect.width - colWidth(0);
        int minWidth = scaledPixels(50);
        if (rest < 2 * minWidth)
            rest = 2 * minWidth;
        setColWidth(1, rest * 60 / 100);
        setColWidth(2, rest - rest * 60 / 100);
        super.layout(_pos);
    }
}

/**
    The watch expressions and their values (#650): the Variable column shows the expression. Values are received
    for the expressions as they were when the program stopped; the rows follow the current list: an expression
    added since then shows its previous value or none until it is evaluated.
*/
class WatchExpressionsWindow : VariablesWindow {
    protected string[] _expressions;
    /// the values received last, by id
    protected DebugVariable[string] _values;
    /// called after the user added, edited or removed expressions, with the new list
    void delegate(string[] expressions) expressionsChanged;
    /// false after `destroy()`, which resets the object to its initial state: an input box answered after the
    /// panel was closed (the program exited meanwhile) is ignored
    private bool _alive;

    this(string ID = null) {
        super(ID);
        setColTitle(0, UIString.fromId("WATCH_COL_EXPRESSION"c));
        _alive = true;
    }

    ~this() {
        _alive = false;
    }

    /// the expressions shown
    @property string[] expressions() { return _expressions; }
    /// sets the expressions shown; the values received for them are kept
    @property void expressions(string[] list) {
        _expressions = list.dup;
        showRows();
    }

    /// a new frame: its values arrive with `onWatchValues()`; the rows stay until then
    override void setFrame(DebugFrame frame, string place = null) {
        startFrame(frame && frame.locals ? frame.locals.generation : 0, place);
    }

    /// the locals aren't shown here
    override void onVariableInfo(ulong generation, DebugVariable[] variables) {
    }

    /// the values of the watch expressions in the current frame
    void onWatchValues(ulong generation, DebugVariable[] values) {
        if (generation != _generation)
            return;
        _values = null;
        foreach (v; values)
            _values[v.id] = v;
        showRows();
    }

    protected void showRows() {
        DebugVariable[] rows;
        foreach (expr; _expressions) {
            string id = watchExpressionId(expr);
            if (DebugVariable* p = id in _values) {
                rows ~= *p;
            } else {
                auto v = new DebugVariable();
                v.id = id;
                v.name = expr;
                v.numChildren = 0;
                rows ~= v;
            }
        }
        update(items, rows, true);
    }

    /// the top-level item (a watch expression) of `item`, null if there is none
    protected TreeItem watchItem(TreeItem item) {
        while (item && item.parent && item.parent !is items)
            item = item.parent;
        return item && item.parent is items ? item : null;
    }

    /// the index of the expression of a top-level item, -1 if there is none
    protected ptrdiff_t expressionIndex(TreeItem item) {
        TreeItem w = watchItem(item);
        if (!w)
            return -1;
        foreach (i, expr; _expressions)
            if (watchExpressionId(expr) == w.id)
                return i;
        return -1;
    }

    /// the context menu of the Watch tab (a function for the unittest of the access keys, #630)
    package static MenuItem watchMenuItems(bool assign, bool memory) {
        MenuItem res = new MenuItem(null);
        res.add(ACTION_DEBUG_NEW_WATCH, ACTION_DEBUG_EDIT_WATCH, ACTION_DEBUG_REMOVE_WATCH,
            ACTION_DEBUG_REMOVE_ALL_WATCHES);
        if (assign)
            res.add(ACTION_DEBUG_SET_VARIABLE_VALUE);
        if (memory)
            res.add(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
        return res;
    }

    /// a watch expression's own, its children's from the debugger (#653)
    override protected string memoryExpression(TreeItem item) {
        if (item && item is watchItem(item)) {
            ptrdiff_t i = expressionIndex(item);
            return i >= 0 ? _expressions[i] : null;
        }
        return super.memoryExpression(item);
    }

    override protected void initPopupMenu() {
        MenuItem menu() {
            return watchMenuItems(_menuItem && assignRequested && (_menuItem.id in _editable), // (#651)
                showMemoryRequested && memoryExpression(_menuItem).length); // (#653)
        }
        popupMenu = delegate(TreeItems source, TreeItem item) {
            _menuItem = item;
            selectItem(item);
            return menu();
        };
        // below the rows
        cellPopupMenu = delegate(GridWidgetBase source, int col, int row) {
            _menuItem = null;
            return menu();
        };
        menuItemAction = delegate(const Action a) {
            return handleWatchAction(a.id, _menuItem) || handleVariableAction(a.id, _menuItem);
        };
    }

    override bool handleActionStateRequest(const Action a) {
        switch (a.id) {
            case IDEActions.DebugNewWatch:
                a.state = ACTION_STATE_ENABLED;
                return true;
            case IDEActions.DebugEditWatch:
            case IDEActions.DebugRemoveWatch:
                a.state = expressionIndex(_menuItem) >= 0 ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugRemoveAllWatches:
                a.state = _expressions.length ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            default:
                return super.handleActionStateRequest(a);
        }
    }

    /// Insert adds an expression; F2 edits the selected one, Delete removes it (on its row, not on its children's)
    override bool onKeyEvent(KeyEvent event) {
        if (event.action == KeyAction.KeyDown && !(event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Shift))) {
            TreeItem selected = items.selectedItem;
            bool watchRow = selected && selected.parent is items && expressionIndex(selected) >= 0;
            switch (event.keyCode) {
                case KeyCode.INS:
                    return handleWatchAction(IDEActions.DebugNewWatch, null);
                case KeyCode.F2:
                    if (watchRow)
                        return handleWatchAction(IDEActions.DebugEditWatch, selected);
                    break;
                case KeyCode.DEL:
                    if (watchRow)
                        return handleWatchAction(IDEActions.DebugRemoveWatch, selected);
                    break;
                default:
                    break;
            }
        }
        return super.onKeyEvent(event);
    }

    protected bool handleWatchAction(int actionId, TreeItem item) {
        ptrdiff_t index = expressionIndex(item);
        switch (actionId) {
            case IDEActions.DebugNewWatch:
                askExpression(null, delegate(string expr) {
                    if (!hasExpression(expr))
                        changeExpressions(_expressions ~ expr);
                });
                return true;
            case IDEActions.DebugEditWatch:
                if (index < 0)
                    return true;
                string old = _expressions[index];
                askExpression(old, delegate(string expr) {
                    ptrdiff_t i = expressionIndexOf(old); // the list may have changed meanwhile
                    if (i < 0 || expr == old || hasExpression(expr))
                        return;
                    string[] list = _expressions.dup;
                    list[i] = expr;
                    changeExpressions(list);
                });
                return true;
            case IDEActions.DebugRemoveWatch:
                if (index >= 0)
                    changeExpressions(_expressions[0 .. index] ~ _expressions[index + 1 .. $]);
                return true;
            case IDEActions.DebugRemoveAllWatches:
                changeExpressions(null);
                return true;
            default:
                return false;
        }
    }

    protected bool hasExpression(string expr) {
        return expressionIndexOf(expr) >= 0;
    }

    protected ptrdiff_t expressionIndexOf(string expr) {
        foreach (i, e; _expressions)
            if (e == expr)
                return i;
        return -1;
    }

    /// asks for an expression; `handler` gets it trimmed, not empty
    protected void askExpression(string initial, void delegate(string expr) handler) {
        if (!window)
            return;
        window.showInputBox(UIString.fromId("WATCH_EXPRESSION"c), UIString.fromId("WATCH_EXPRESSION_PROMPT"c),
            toUTF32(initial), delegate(dstring result) {
                import std.string : strip;
                if (!_alive)
                    return;
                string expr = toUTF8(result).strip;
                if (expr.length)
                    handler(expr);
            });
    }

    protected void changeExpressions(string[] list) {
        expressions = list;
        if (expressionsChanged)
            expressionsChanged(_expressions.dup);
    }
}

/**
    The place of a stop: values are compared at stops in the same thread, function and stack depth (#638). The
    function without the code offset mago-mi adds (`D main+0x3a`): the same function at another line is the same
    place (#666).
*/
string stopPlace(ulong threadId, string func, ptrdiff_t depth) {
    return format("%s %s %s", threadId, functionWithoutOffset(func), depth);
}

/// `func` without a `+0x<hex>` code offset at its end (mago-mi: function name and offset, `D main+0x3a`; #666)
string functionWithoutOffset(string func) {
    import std.string : lastIndexOf;
    ptrdiff_t i = func.lastIndexOf("+0x");
    if (i <= 0)
        return func;
    foreach (ch; func[i + 3 .. $])
        if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')))
            return func;
    return i + 3 < func.length ? func[0 .. i] : func;
}

unittest {
    assert(functionWithoutOffset("D main+0x3a") == "D main");
    assert(functionWithoutOffset("D main+0xD5") == "D main");
    assert(functionWithoutOffset("D main") == "D main");
    assert(functionWithoutOffset("app.foo(int)") == "app.foo(int)");
    assert(functionWithoutOffset("f+0x") == "f+0x");
    assert(functionWithoutOffset("f+0xzz") == "f+0xzz");
    assert(functionWithoutOffset("+0x10") == "+0x10");
    assert(functionWithoutOffset(null) is null);
    // two lines of a function are one place with mago-mi (GDB: no offset); another depth or thread is another place
    assert(stopPlace(1, "D main+0x3a", 2) == stopPlace(1, "D main+0xd5", 2));
    assert(stopPlace(1, "D main+0x3a", 2) == stopPlace(1, "D main", 2));
    assert(stopPlace(1, "D main+0x3a", 2) != stopPlace(1, "D main+0x3a", 3));
    assert(stopPlace(1, "D main+0x3a", 2) != stopPlace(2, "D main+0x3a", 2));
    assert(stopPlace(1, "app.foo+0x10", 2) != stopPlace(1, "app.bar+0x10", 2));
}

/// the children requests on their way to the debugger: Locals and Autos show the same frame, and an item expanded in
/// both is requested once (the reply goes to both)
struct PendingChildrenRequests {
    private ulong _generation;
    private bool[string] _ids;
    /// true if the request for `id` is to be sent: none is on its way in this generation
    bool start(ulong generation, string id) {
        if (generation != _generation) {
            _generation = generation;
            _ids = null;
        }
        if (id in _ids)
            return false;
        _ids[id] = true;
        return true;
    }
    /// the reply arrived
    void done(ulong generation, string id) {
        if (generation == _generation)
            _ids.remove(id);
    }
}

unittest {
    PendingChildrenRequests r;
    assert(r.start(1, "p") && !r.start(1, "p") && r.start(1, "q"));
    r.done(1, "p");
    assert(r.start(1, "p"));
    r.done(2, "q"); // another generation: no change
    assert(!r.start(1, "q"));
    assert(r.start(2, "q") && r.start(2, "p")); // a new generation: the old ones won't be answered
}

/// the id of the row of the registers that aren't general (#735): not a register name
enum OTHER_REGISTERS_ID = "\nother";
/// the id of the row with the error when the registers can't be read
enum REGISTERS_ERROR_ID = "\nerror";

/**
    Updates the children of `parent` to `registers` in place (#735), followed by `last` if not null: items are kept
    by register name (their selection stays), added, removed (destroyed) or reordered as needed. Values that differ
    from `previousValues` (by name) are marked with `GridCellFlag.Changed`.
*/
void updateRegisterItems(TreeItem parent, const DebugRegister[] registers, const dstring[string] previousValues,
        TreeItem last = null) {
    TreeItem[string] existing;
    for (int i = 0; i < parent.childCount; i++)
        existing[parent.child(i).id] = parent.child(i);
    TreeItem[] items;
    bool sameOrder = parent.childCount >= registers.length;
    foreach (i, r; registers) {
        TreeItem* p = r.name in existing;
        TreeGridItem item = p ? cast(TreeGridItem)*p : null;
        if (item)
            existing.remove(r.name);
        else
            item = new TreeGridItem(r.name, toUTF32(r.name));
        dstring value = toUTF32(r.value);
        item.cells = [TreeGridCell(""d), TreeGridCell(value, isChangedValue(previousValues, r.name, value)
            ? GridCellFlag.Changed : 0)];
        if (sameOrder && parent.child(cast(int)i) !is item)
            sameOrder = false;
        items ~= item;
    }
    if (last) {
        existing.remove(last.id);
        if (sameOrder && (parent.childCount != registers.length + 1 || parent.child(cast(int)registers.length) !is last))
            sameOrder = false;
        items ~= last;
    } else if (sameOrder && parent.childCount != registers.length) {
        sameOrder = false;
    }
    if (!sameOrder) {
        if (TreeItems root = parent.root)
            if (root.selectedItem && root.selectedItem !is parent && parent.isAncestorOf(root.selectedItem))
                root.selectItem(null);
        while (parent.childCount)
            parent.removeChild(0);
        foreach (item; items)
            parent.addChild(item);
    }
    foreach (id, item; existing)
        destroy(item);
}

/**
    The registers of the frame shown (#735): Register (the tree), Value. The general registers are listed first;
    the others are the children of the last row, read only while it is expanded (a target has hundreds of them,
    vector registers with long values).
*/
class RegistersWindow : TreeGridWidget {
    /// called to read the registers of the frame shown: the general ones, or all of them with `all`; false if they
    /// can't be read now (the program runs)
    bool delegate(bool all) registersRequested;
    /// the other registers' row is expanded (by the user): all registers are read
    protected bool _othersExpanded;
    protected bool _updating;
    /// where the registers shown are from (thread, function, stack depth), as for variables (#638)
    protected string _place;
    /// the values received at the current stop, by place and name
    protected dstring[string][string] _stopValues;
    /// the values received at the previous stop, by place and name: the values that differ are marked
    protected dstring[string][string] _previousValues;

    this(string ID = null) {
        super(ID);
        cols = 2;
        treeColumn = 0;
        layoutHeight = FILL_PARENT;
        layoutWidth = FILL_PARENT;
        setColTitle(0, UIString.fromId("WATCH_COL_REGISTER"c));
        setColTitle(1, UIString.fromId("WATCH_COL_VALUE"c));
        childrenNeeded = delegate(TreeItems source, TreeItem item) {
            // a placeholder until they are received; none if nothing was requested (read at the next stop)
            if (registersRequested && registersRequested(true))
                item.addChild(new TreeGridItem(item.id ~ LOADING_ITEM_ID_SUFFIX, "..."d));
        };
        expandedChange = delegate(TreeItems source, TreeItem item) {
            if (!_updating && item.id == OTHER_REGISTERS_ID)
                _othersExpanded = item.expanded;
        };
    }

    /// all registers are needed: the other registers' row is expanded
    @property bool wantsAll() { return _othersExpanded; }

    /// the program stopped again: the values received since the previous stop are the ones the values of this stop
    /// are compared with (#638)
    void newStop() {
        _previousValues = _stopValues;
        _stopValues = null;
        clearChangedMarks(items);
    }

    /// the program is started again: nothing to compare its first stop with
    void resetStops() {
        newStop();
        _previousValues = null;
    }

    /**
        Shows the registers read at `place` (null if not known), or the error if they couldn't be read. The other
        registers' row is shown if `hasOthers`; it gets its children if `registers` has them (all were read), else
        it is collapsed and lazy.
    */
    void setRegisters(const DebugRegister[] registers, bool hasOthers, string error, string place) {
        _updating = true;
        scope(exit) _updating = false;
        _place = place;
        if (error !is null && !registers.length) {
            items.clear();
            auto item = new TreeGridItem(REGISTERS_ERROR_ID,
                UIString.fromId("WATCH_REGISTERS_NOT_AVAILABLE"c).value ~ ": "d ~ toUTF32(error));
            item.cells = [TreeGridCell(""d), TreeGridCell(""d)];
            items.addChild(item);
            requestLayout();
            return;
        }
        const(dstring[string])* previousPtr = place !is null ? place in _previousValues : null;
        const(dstring[string]) previous = previousPtr ? *previousPtr : null;
        if (place !is null) {
            dstring[string] values;
            foreach (r; registers)
                values[r.name] = toUTF32(r.value);
            _stopValues[place] = values;
        }
        const(DebugRegister)[] general, others;
        foreach (ref r; registers)
            if (r.general)
                general ~= r;
            else
                others ~= r;
        auto otherItem = cast(TreeGridItem)findChild(OTHER_REGISTERS_ID);
        if (hasOthers && !otherItem) {
            otherItem = new TreeGridItem(OTHER_REGISTERS_ID, UIString.fromId("WATCH_REGISTERS_OTHER"c).value);
            otherItem.cells = [TreeGridCell(""d), TreeGridCell(""d)];
        }
        // the general registers, then the other registers' row (removed and destroyed without others), no error row
        updateRegisterItems(items, general, previous, hasOthers ? otherItem : null);
        if (hasOthers) {
            if (others.length) {
                otherItem.lazyChildren = false;
                updateRegisterItems(otherItem, others, previous);
                // a new row starts expanded: collapsed if the user collapsed it meanwhile (expanded, it was expanded
                // when all registers were requested)
                if (!_othersExpanded)
                    otherItem.collapse();
            } else {
                otherItem.lazyChildren = true; // drops the values of an older stop; read again when expanded
                _othersExpanded = false; // collapsed: as shown (all were read, but none was available)
            }
        }
        requestLayout();
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone)
            return;
        super.layout(rc);
        // the tree column is as wide as its rows; Value takes the rest (vector registers' values are long)
        int rest = clientRect.width - colWidth(0);
        int minWidth = scaledPixels(100);
        setColWidth(1, rest < minWidth ? minWidth : rest);
        super.layout(_pos);
    }

    private TreeItem findChild(string id) {
        for (int i = 0; i < items.childCount; i++)
            if (items.child(i).id == id)
                return items.child(i);
        return null;
    }
}

class WatchPanel : DockWindow {

    this(string id) {
        _showCloseButton = false;
        dockAlignment = DockAlignment.Bottom;
        super(id);
    }

    protected TabWidget _tabs;
    protected VariablesWindow _locals;
    protected VariablesWindow _autos;
    protected WatchExpressionsWindow _watches;
    protected RegistersWindow _registers;

    /// called to read the registers of a frame (#735); answered with `onRegisters()` with the same token
    void delegate(ulong threadId, int frame, ulong token, bool all) registersRequested;
    /// the program is paused: registers can be read
    protected bool _paused;
    /// counts the contexts shown (stops, frames selected): the registers shown are from `_registersContext`
    protected ulong _context;
    /// the context of the registers requested last, or shown; 0: none
    protected ulong _registersContext;
    /// the token of the register request whose reply is shown; older replies are ignored
    protected ulong _registersToken;
    /// where the frame shown is from (as for variables, #638)
    protected string _place;

    /// called after the user changed the watch expressions, with the new list (#650)
    void delegate(string[] expressions) watchExpressionsChanged;

    /// the watch expressions shown (#650)
    @property void watchExpressions(string[] list) {
        _watches.expressions = list;
    }

    /// shows the Watch tab (#650)
    void showWatches() {
        _tabs.selectTab("watchWatches");
    }

    override protected Widget createBodyWidget() {
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        _tabs = new TabWidget("WatchPanelTabs", Align.Bottom);
        _tabs.setStyles(null, STYLE_TAB_DOWN_DARK, STYLE_TAB_DOWN_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT);
        _tabs.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tabs.tabHost.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);

        _locals = new VariablesWindow("watchLocals");
        _autos = new VariablesWindow("watchAutos");
        _watches = new WatchExpressionsWindow("watchWatches");
        _locals.childrenRequested = &onChildrenRequested;
        _autos.childrenRequested = &onChildrenRequested;
        _watches.childrenRequested = &onChildrenRequested;
        _locals.addWatchRequested = &onAddWatchRequested;
        _autos.addWatchRequested = &onAddWatchRequested;
        foreach (w; [_locals, _autos, cast(VariablesWindow)_watches])
            w.showMemoryRequested = delegate(string addressExpression) {
                if (showMemoryRequested)
                    showMemoryRequested(addressExpression);
            };
        _locals.valuesRequested = &onValuesRequested;
        _autos.valuesRequested = &onValuesRequested;
        _watches.valuesRequested = &onValuesRequested;
        _locals.assignRequested = &onAssignRequested;
        _autos.assignRequested = &onAssignRequested;
        _watches.assignRequested = &onAssignRequested;
        _watches.expressionsChanged = delegate(string[] list) {
            if (watchExpressionsChanged)
                watchExpressionsChanged(list);
        };
        _tabs.addTab(_locals, UIString.fromId("WATCH_TAB_LOCALS"c));
        _tabs.addTab(_autos, UIString.fromId("WATCH_TAB_AUTOS"c));
        _tabs.addTab(_watches, UIString.fromId("WATCH_TAB_WATCH"c));
        _registers = new RegistersWindow("watchRegisters");
        _registers.registersRequested = delegate(bool all) { return requestRegisters(all); };
        _tabs.addTab(_registers, UIString.fromId("WATCH_TAB_REGISTERS"c));
        _tabs.selectTab("watchAutos");
        // read when the tab is shown (#735): not at each stop while another tab is in front
        _tabs.tabChanged = delegate(string newActiveTabId, string previousTabId) {
            if (newActiveTabId == _registers.id && _registersContext != _context)
                requestRegisters(_registers.wantsAll);
        };

        return _tabs;
    }

    override protected void initialize() {
        //styleId = STYLE_DOCK_WINDOW;
        styleId = null;
        //_caption.text = "Watch"d;
        _bodyWidget = createBodyWidget();
        //_bodyWidget.styleId = STYLE_DOCK_WINDOW_BODY;
        addChild(_bodyWidget);
    }

    protected void onPopupMenuItem(MenuItem item) {
        if (item.action)
            handleAction(item.action);
    }

    /// override to handle specific actions
    override bool handleAction(const Action a) {
        return super.handleAction(a);
    }

    DebugThreadList _debugInfo;
    DebugThread _selectedThread;
    DebugFrame _frame;
    ulong _currentThreadId;
    int _currentThreadIndex;
    int _currentFrame;
    void updateDebugInfo(DebugThreadList data, ulong currentThreadId, int currentFrame) {
        _debugInfo = data;
        if (currentThreadId == 0)
            currentThreadId = data.currentThreadId;
        _currentThreadId = currentThreadId;
        _currentThreadIndex = -1;
        _currentFrame = 0;
        _selectedThread = null;
        _frame = null;

        if (_debugInfo) {
            for (int i = 0; i < _debugInfo.length; i++) {
                if (_debugInfo[i].id == _currentThreadId) {
                    _currentThreadIndex = i;
                    _selectedThread = _debugInfo[i];
                    // no frame for an index the stack doesn't have, e.g. a stale selection after the stack got
                    // shorter (#640: an index equal to the stack depth read past the stack)
                    if (currentFrame >= 0 && currentFrame < _selectedThread.length) {
                        _currentFrame = currentFrame;
                        _frame = _selectedThread[_currentFrame];
                    }
                }
            }
        }
        string place = _frame ? stopPlace(_currentThreadId, _frame.func, _selectedThread.length - _currentFrame) : null;
        _locals.setFrame(_frame, place);
        _autos.setFrame(_frame, place);
        _watches.setFrame(_frame, place);
        _place = place;
        _context++;
        if (registersShown)
            requestRegisters(_registers.wantsAll);
    }

    /// the Registers tab is in front (#735)
    @property bool registersShown() {
        return _tabs && _registers && _tabs.selectedTabId == _registers.id;
    }

    /// reads the registers of the frame shown (#735), while paused; false if not requested
    protected bool requestRegisters(bool all) {
        if (!_paused || !_frame || !registersRequested)
            return false;
        _registersContext = _context;
        registersRequested(_currentThreadId, _currentFrame, ++_registersToken, all);
        return true;
    }

    /// the registers requested last (#735)
    void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {
        // an older request's (another frame, or only the general registers), or for a frame no longer shown (selected
        // while another tab was in front: read again when the tab is shown)
        if (token != _registersToken || _registersContext != _context)
            return;
        _registers.setRegisters(registers, hasOthers, error, _place);
    }

    /// a variable of Locals or Autos to watch (#650)
    /// called with the expression of a variable's address for the Memory tab (#653)
    void delegate(string addressExpression) showMemoryRequested;

    protected void onAddWatchRequested(string expression) {
        string[] list = _watches.expressions;
        foreach (e; list)
            if (e == expression) {
                showWatches();
                return;
            }
        _watches.expressions = list ~ expression;
        showWatches();
        if (watchExpressionsChanged)
            watchExpressionsChanged(_watches.expressions.dup);
    }

    /// the values of the watch expressions (#650)
    void onWatchValues(ulong generation, DebugVariable[] values) {
        _watches.onWatchValues(generation, values);
    }

    /// the program stopped again: changed values are marked compared with the previous stop (#638)
    void newStop() {
        _locals.newStop();
        _autos.newStop();
        _watches.newStop();
        _registers.newStop();
    }

    /// the program is started again: its first stop has nothing to compare with (#638)
    void resetStops() {
        _locals.resetStops();
        _autos.resetStops();
        _watches.resetStops();
        _registers.resetStops();
    }

    /// called to assign an expression to a variable of the current frame (#651)
    void delegate(ulong threadId, int frame, ulong generation, string id, string expression) variableAssignRequested;

    protected void onAssignRequested(ulong generation, string id, string expression) {
        if (variableAssignRequested)
            variableAssignRequested(_currentThreadId, _currentFrame, generation, id, expression);
    }

    /// called to read the full values of variables of the current frame (#641)
    void delegate(ulong threadId, int frame, ulong generation, string[] ids) variableValuesRequested;

    /// ids whose values were requested in the current generation: once (the reply goes to all windows)
    protected PendingChildrenRequests _requestedValues;

    protected void onValuesRequested(ulong generation, string[] ids) {
        string[] toSend;
        foreach (id; ids)
            if (_requestedValues.start(generation, id))
                toSend ~= id;
        if (toSend.length && variableValuesRequested)
            variableValuesRequested(_currentThreadId, _currentFrame, generation, toSend);
    }

    /// full values of variables (#641)
    void onVariableValues(ulong generation, string[] ids, string[] values) {
        _locals.onVariableValues(generation, ids, values);
        _autos.onVariableValues(generation, ids, values);
        _watches.onVariableValues(generation, ids, values);
    }

    /// values can be edited and read while the program is paused (#651, #641)
    @property void paused(bool flag) {
        _paused = flag;
        _locals.paused = flag;
        _autos.paused = flag;
        _watches.paused = flag;
    }

    /// called to request the children of a variable of the current frame (#637)
    void delegate(ulong threadId, int frame, ulong generation, string id) variableChildrenRequested;

    protected PendingChildrenRequests _pendingRequests;

    protected void onChildrenRequested(ulong generation, string id) {
        if (!_pendingRequests.start(generation, id))
            return; // the other window requested it: the reply goes to both
        if (variableChildrenRequested)
            variableChildrenRequested(_currentThreadId, _currentFrame, generation, id);
    }

    /// the children of a variable (#637)
    void onVariableChildren(ulong generation, string id, DebugVariable[] children) {
        _pendingRequests.done(generation, id);
        _locals.onVariableChildren(generation, id, children);
        _autos.onVariableChildren(generation, id, children);
        _watches.onVariableChildren(generation, id, children);
    }

    /// the locals with their types and numbers of children (#637)
    void onVariableInfo(ulong generation, DebugVariable[] variables) {
        _locals.onVariableInfo(generation, variables);
        _autos.onVariableInfo(generation, variables);
    }
}


// variables updated in place by id: kept items, order, lazy children, expanded items refreshed or expanded again (#637)
unittest {
    DebugVariable v(string id, string value, int numChildren = 0) {
        auto res = new DebugVariable();
        res.id = id;
        res.name = id;
        res.value = value;
        res.type = "int";
        res.numChildren = numChildren;
        return res;
    }
    auto root = new TreeItems();
    scope(exit) destroy(root);
    string[] needed;
    root.childrenNeededListener = delegate(TreeItems source, TreeItem item) { needed ~= item.id; };
    string[] ids(TreeItem parent) {
        string[] res;
        for (int i = 0; i < parent.childCount; i++)
            res ~= parent.child(i).id;
        return res;
    }
    bool[string] expandedIds;
    // variables with children get lazy items
    VariableItemsUpdate u = updateVariableItems(root, [v("a", "1"), v("p", "{...}", 2), v("r", "{...}", 2)], expandedIds, true);
    assert(ids(root) == ["a", "p", "r"] && !u.toExpand.length && !u.toRefresh.length);
    TreeGridItem a = cast(TreeGridItem)root.child(0), p = cast(TreeGridItem)root.child(1);
    assert(!a.hasChildren && p.lazyChildren && p.text == "p"d && p.cell(1).text == "{...}"d && p.cell(2).text == "int"d);
    // expanding asks for the children; they replace whatever the item has
    p.expand();
    expandedIds["p"] = true;
    assert(needed == ["p"] && p.expanded);
    updateVariableItems(p, [v("p.x", "1"), v("p.y", "2")], expandedIds, true);
    assert(ids(p) == ["p.x", "p.y"]);
    TreeItem px = p.child(0);

    // the next stop: the same items with new values; the expanded item is refreshed, its children kept meanwhile
    u = updateVariableItems(root, [v("a", "2"), v("p", "{...}", 2), v("r", "{...}", 2)], expandedIds, true);
    assert(root.child(0) is a && root.child(1) is p && a.cell(1).text == "2"d);
    assert(u.toRefresh == [cast(TreeItem)p] && !u.toExpand.length && p.child(0) is px && p.expanded);
    updateVariableItems(p, [v("p.x", "5"), v("p.y", "2")], expandedIds, true);
    assert(p.child(0) is px && (cast(TreeGridItem)px).cell(1).text == "5"d);

    // reordered, added and removed variables: kept items stay the same objects
    u = updateVariableItems(root, [v("r", "{...}", 2), v("b", "3"), v("p", "{...}", 2)], expandedIds, true);
    assert(ids(root) == ["r", "b", "p"] && root.child(2) is p && p.child(0) is px);
    assert(u.toRefresh == [cast(TreeItem)p]);

    // a collapsed item drops its children (read again when expanded); one expanded before is expanded again
    p.collapse();
    u = updateVariableItems(root, [v("r", "{...}", 2), v("b", "3"), v("p", "{...}", 2)], expandedIds, true);
    assert(p.lazyChildren && p.childCount == 0 && u.toExpand == [cast(TreeItem)p] && !u.toRefresh.length);
    // ... only if its parent is shown
    u = updateVariableItems(root, [v("r", "{...}", 2), v("b", "3"), v("p", "{...}", 2)], expandedIds, false);
    assert(!u.toExpand.length);
    expandedIds.remove("p");
    u = updateVariableItems(root, [v("r", "{...}", 2), v("b", "3"), v("p", "{...}", 2)], expandedIds, true);
    assert(!u.toExpand.length);

    // a variable without children any more: its item becomes a leaf
    p.lazyChildren = false;
    p.addChild(new TreeGridItem("p.x", "x"d));
    updateVariableItems(root, [v("r", "{...}", 2), v("b", "3"), v("p", "7")], expandedIds, true);
    assert(!p.hasChildren && !p.lazyChildren);
    // not known yet (-1): children kept; known again: as before
    p.lazyChildren = false;
    p.addChild(new TreeGridItem("p.x", "x"d));
    p.expand();
    u = updateVariableItems(root, [v("r", "{...}", -1), v("b", "3", -1), v("p", "8", -1)], expandedIds, true);
    assert(p.childCount == 1 && p.expanded && !u.toExpand.length && !u.toRefresh.length && p.cell(1).text == "8"d);

    // reordering clears a selection below the parent once, instead of moving it at each removal
    root.selectItem(p.child(0));
    TreeItem[] selections;
    root.selectionListener = delegate(TreeItems source, TreeItem item, bool activated) { selections ~= item; };
    updateVariableItems(root, [v("p", "8", -1), v("r", "{...}", -1)], expandedIds, true);
    assert(ids(root) == ["p", "r"] && root.selectedItem is null && selections == [null]);

    // an item made lazy is collapsed, and a listener may forget it was expanded: it is still expanded again
    root.expandListener = delegate(TreeItems source, TreeItem item) {
        if (!item.expanded)
            expandedIds.remove(item.id);
    };
    expandedIds["q"] = true;
    auto q = new TreeGridItem("q", "q"d); // new items are expanded
    root.addChild(q);
    u = updateVariableItems(root, [v("p", "8", -1), v("r", "{...}", -1), v("q", "{...}", 2)], expandedIds, true);
    assert(q.lazyChildren && u.toExpand == [cast(TreeItem)q]);

    // no variables: no items
    updateVariableItems(root, null, expandedIds, true);
    assert(root.childCount == 0);
}

// the window: expanded variables are expanded again when their items are created again (stepping out of a function
// and back in), and it takes only the replies it requested (#637)
unittest {
    // a theme for the widget (dlangui's useTestTheme is only in its own unittest build); nothing is drawn
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugVariable v(string id, int numChildren) {
        auto res = new DebugVariable();
        res.id = res.name = id;
        res.value = "1";
        res.numChildren = numChildren;
        return res;
    }
    DebugFrame frame(ulong generation, DebugVariable[] vars...) {
        auto f = new DebugFrame();
        f.locals = new DebugVariableList();
        f.locals.generation = generation;
        f.locals.variables = vars.dup;
        return f;
    }
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    string[] requests;
    w.childrenRequested = delegate(ulong generation, string id) { requests ~= id; };
    // the locals first without their numbers of children, then with them
    w.setFrame(frame(1, v("p", -1)));
    TreeItem p = w.items.child(0);
    assert(!p.hasChildren);
    w.onVariableInfo(1, [v("p", 2)]);
    assert(p.lazyChildren);
    // the user expands p: its children are requested; a reply this window didn't request is ignored
    w.items.toggleExpand(p);
    assert(requests == ["p"] && p.expanded && p.childCount == 1); // the placeholder
    w.onVariableChildren(1, "q", [v("q.x", 0)]);
    w.onVariableChildren(1, "p", [v("p.x", 0), v("p.y", 0)]);
    assert(p.childCount == 2 && p.child(0).id == "p.x");
    w.onVariableChildren(1, "p", [v("p.x", 0)]); // a second reply: not requested again
    assert(p.childCount == 2);
    // updated twice while its children are on their way: requested once
    w.onVariableInfo(1, [v("p", 2)]);
    w.onVariableInfo(1, [v("p", 2)]);
    assert(requests == ["p", "p"] && p.childCount == 2);
    w.onVariableChildren(1, "p", [v("p.x", 0), v("p.y", 0)]);

    // out of the function (p gone), back in: p is expanded again and its children requested
    w.setFrame(frame(2));
    assert(w.items.childCount == 0);
    w.setFrame(frame(3, v("p", -1)));
    w.onVariableInfo(3, [v("p", 2)]);
    p = w.items.child(0);
    assert(p.expanded && requests == ["p", "p", "p"]);
    w.onVariableChildren(3, "p", [v("p.x", 0)]);
    // ... and again at the next stop: still remembered as expanded
    w.setFrame(frame(4));
    w.setFrame(frame(5, v("p", -1)));
    w.onVariableInfo(5, [v("p", 2)]);
    assert(w.items.child(0).expanded && requests == ["p", "p", "p", "p"]);
    // info of an older generation is ignored
    w.onVariableInfo(4, [v("p", 0)]);
    assert(w.items.child(0).hasChildren);
    // the request of generation 5 got no reply (a new stop came first): generation 6 requests again
    w.setFrame(frame(6, v("p", -1)));
    w.onVariableInfo(6, [v("p", 2)]);
    assert(requests == ["p", "p", "p", "p", "p"]);
}

// changed values are marked compared with the values received for the same place at the previous stop (#638)
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugVariable v(string id, string value, int numChildren = 0) {
        auto res = new DebugVariable();
        res.id = id;
        res.name = id;
        res.value = value;
        res.numChildren = numChildren;
        return res;
    }
    DebugFrame frame(ulong generation, DebugVariable[] vars...) {
        auto f = new DebugFrame();
        f.locals = new DebugVariableList();
        f.locals.generation = generation;
        f.locals.variables = vars.dup;
        return f;
    }
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    w.childrenRequested = delegate(ulong generation, string id) {};
    uint flags(string id) { return (cast(TreeGridItem)w.items.findItemById(id)).cell(1).flags; }
    bool changed(string id) { return (flags(id) & GridCellFlag.Changed) != 0; }

    enum A = "1 main 1", B = "1 f 2", C = "2 g 1";
    // stop 1 in A: nothing to compare with
    w.newStop();
    w.setFrame(frame(1, v("a", "1"), v("p", "{x = 1, y = 2}", 2), v("q", "{...}", 1), v("d#2", "1")), A);
    assert(!changed("a") && !changed("p") && !changed("q") && !changed("d#2"));
    w.items.toggleExpand(w.items.findItemById("p"));
    w.onVariableChildren(1, "p", [v("p.x", "1"), v("p.y", "2")]);
    assert(!changed("p.x"));
    // another frame selected (B) and back to A in the same stop: still nothing to compare with
    w.setFrame(frame(2, v("a", "100")), B);
    assert(!changed("a"));
    w.setFrame(frame(3, v("a", "1"), v("p", "{x = 1, y = 2}", 2), v("q", "{...}", 1), v("d#2", "1")), A);
    w.onVariableChildren(3, "p", [v("p.x", "1"), v("p.y", "2")]); // p is expanded again
    assert(!changed("a") && !changed("p.x"));

    // stop 2 in A: changed values marked, also in the children read again
    w.newStop();
    w.setFrame(frame(4, v("a", "2"), v("p", "{x = 5, y = 2}", 2), v("q", "{x = 3}", 1), v("d#2", "2"), v("b", "7")), A);
    assert(changed("a") && changed("p"));
    assert(!changed("q")); // not read at the previous stop
    assert(!changed("d#2")); // numbered by order: maybe another variable
    assert(!changed("b")); // new
    w.onVariableChildren(4, "p", [v("p.x", "5"), v("p.y", "2")]);
    assert(changed("p.x") && !changed("p.y"));
    // the types and numbers of children of the same stop: still marked
    w.onVariableInfo(4, [v("a", "2"), v("p", "{x = 5, y = 2}", 2), v("q", "{x = 3}", 1), v("d#2", "2"), v("b", "7")]);
    assert(changed("a") && changed("p") && !changed("b"));
    // another frame selected: compared with its own values of the previous stop; a place not seen: nothing marked
    w.setFrame(frame(5, v("a", "101")), B);
    assert(changed("a"));
    w.setFrame(frame(6, v("a", "1")), C);
    assert(!changed("a"));
    // back to A in the same stop: marked as before
    w.setFrame(frame(7, v("a", "2"), v("p", "{x = 5, y = 2}", 2), v("q", "{x = 3}", 1), v("d#2", "2"), v("b", "7")), A);
    assert(changed("a") && changed("p"));
    w.onVariableChildren(7, "p", [v("p.x", "5"), v("p.y", "2")]);
    assert(changed("p.x"));

    // a new stop clears the marks at once, also of children not read again yet
    w.newStop();
    assert(!changed("a") && !changed("p") && !changed("p.x"));
    // stop 3: q not read now
    w.setFrame(frame(8, v("a", "2"), v("p", "{x = 5, y = 2}", 2), v("q", "{...}", 1), v("b", "7")), A);
    assert(!changed("a") && !changed("q"));
    w.onVariableChildren(8, "p", [v("p.x", "5"), v("p.y", "2")]);
    assert(!changed("p.x"));

    // stop 4: p changed, but its children aren't received (the old ones stay shown)
    w.newStop();
    w.setFrame(frame(9, v("a", "2"), v("p", "{x = 7, y = 2}", 2)), A);
    assert(changed("p") && !changed("p.x"));
    // stop 5: compared with the values received at stop 4 only, not with the old children shown then
    w.newStop();
    w.setFrame(frame(10, v("a", "2"), v("p", "{x = 7, y = 2}", 2)), A);
    w.onVariableChildren(10, "p", [v("p.x", "7"), v("p.y", "2")]);
    assert(!changed("p") && !changed("p.x"));

    // replies to requests of the previous stop that arrive after the new stop began: ignored
    w.newStop();
    w.onVariableChildren(10, "p", [v("p.x", "9"), v("p.y", "2")]);
    w.onVariableInfo(10, [v("a", "9"), v("p", "{x = 9, y = 2}", 2)]);
    assert((cast(TreeGridItem)w.items.findItemById("p.x")).cell(1).text.value == "7"d);
    assert((cast(TreeGridItem)w.items.findItemById("a")).cell(1).text.value == "2"d);
    w.setFrame(frame(11, v("a", "2"), v("p", "{x = 1, y = 2}", 2)), A); // p's children aren't received
    w.newStop();
    w.setFrame(frame(12, v("a", "2"), v("p", "{x = 1, y = 2}", 2)), A);
    w.onVariableChildren(12, "p", [v("p.x", "1"), v("p.y", "2")]);
    assert(!changed("p.x")); // the late 9 wasn't kept as a value of the previous stop

    // the program started again: its first stop isn't compared with the old run
    w.newStop();
    w.setFrame(frame(13, v("a", "3"), v("p", "{x = 1, y = 2}", 2)), A);
    assert(changed("a"));
    w.resetStops();
    assert(!changed("a"));
    w.onVariableInfo(13, [v("a", "4"), v("p", "{x = 1, y = 2}", 2)]); // a late reply of the old run
    assert((cast(TreeGridItem)w.items.findItemById("a")).cell(1).text.value == "3"d);
    w.setFrame(frame(14, v("a", "0"), v("p", "{x = 1, y = 2}", 2)), A);
    assert(!changed("a"));
    w.newStop();
    w.setFrame(frame(15, v("a", "1"), v("p", "{x = 1, y = 2}", 2)), A);
    assert(changed("a")); // compared with the new run's first stop

    // a place that isn't known: nothing marked
    w.newStop();
    w.setFrame(frame(21, v("a", "5")), null);
    w.newStop();
    w.setFrame(frame(22, v("a", "6")), null);
    assert(!changed("a"));
}

// the Watch tab (#650): rows follow the expressions, values come for the current generation only, kept by id
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugVariable value(string expr, string val, int numChildren = 0) {
        auto res = new DebugVariable();
        res.id = watchExpressionId(expr);
        res.name = expr;
        res.value = val;
        res.numChildren = numChildren;
        return res;
    }
    DebugFrame frame(ulong generation) {
        auto f = new DebugFrame();
        f.locals = new DebugVariableList();
        f.locals.generation = generation;
        return f;
    }
    auto w = new WatchExpressionsWindow();
    scope(exit) destroy(w);
    string[] requests;
    w.childrenRequested = delegate(ulong generation, string id) { requests ~= id; };
    string[] changes;
    w.expressionsChanged = delegate(string[] list) { changes ~= list.length ? list[$ - 1] : "-"; };
    string cellText(string expr, int col) {
        auto item = cast(TreeGridItem)w.items.findItemById(watchExpressionId(expr));
        return item ? toUTF8(item.cell(col).text.value) : null;
    }
    string[] rows() {
        string[] res;
        for (int i = 0; i < w.items.childCount; i++)
            res ~= toUTF8(w.items.child(i).text);
        return res;
    }

    w.expressions = ["a", "s"];
    assert(rows() == ["a", "s"] && cellText("a", 1) == "");
    // the locals of a frame aren't shown here
    w.setFrame(frame(3));
    auto local = new DebugVariable();
    local.id = local.name = "x";
    w.onVariableInfo(3, [local]);
    assert(rows() == ["a", "s"]);
    // values of another generation are ignored
    w.onWatchValues(2, [value("a", "1")]);
    assert(cellText("a", 1) == "");
    w.onWatchValues(3, [value("a", "1"), value("s", "{...}", 2)]);
    assert(cellText("a", 1) == "1" && cellText("s", 1) == "{...}");
    TreeItem s = w.items.findItemById(watchExpressionId("s"));
    assert(s.lazyChildren);
    s.expand(); // children of a watch value are requested by its id
    assert(requests == [watchExpressionId("s")]);
    // an expression added keeps the others' values; one removed is gone, also from values received late
    w.expressions = ["s", "b"];
    assert(rows() == ["s", "b"] && cellText("s", 1) == "{...}" && cellText("b", 1) == "");
    w.onWatchValues(3, [value("a", "1"), value("s", "{...}", 2)]);
    assert(rows() == ["s", "b"]);
    // edits through the actions
    w.handleWatchAction(IDEActions.DebugRemoveWatch, w.items.findItemById(watchExpressionId("s")));
    assert(rows() == ["b"] && changes == ["b"]);
    w.handleWatchAction(IDEActions.DebugRemoveAllWatches, null);
    assert(rows() == [] && changes == ["b", "-"]);
}

// Add watch in Locals/Autos only for variables with an expression; an input box answered after the Watch tab was
// destroyed is ignored (#650)
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugVariable v(string id, string expr) {
        auto res = new DebugVariable();
        res.id = res.name = id;
        res.value = "1";
        res.expr = expr;
        return res;
    }
    auto f = new DebugFrame();
    f.locals = new DebugVariableList();
    f.locals.generation = 1;
    f.locals.variables = [v("a", "a"), v("i", null), v("i#2", null)];
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    string[] added;
    w.addWatchRequested = delegate(string expr) { added ~= expr; };
    w.setFrame(f, "place");
    MenuItem menuA = w.popupMenu(w.items, w.items.findItemById("a"));
    assert(menuA !is null && w.popupMenu(w.items, w.items.findItemById("i")) is null);
    assert(w.menuItemAction(ACTION_DEBUG_ADD_VARIABLE_WATCH) && added == ["a"]);

    auto watches = new WatchExpressionsWindow();
    assert(watches._alive);
    destroy(watches);
    assert(!watches._alive);
}

// Show in memory (#653): for variables with an expression, the address of it; in the Watch tab also for the
// expressions themselves; enabled and run only while paused
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugVariable v(string id, string expr, int numChildren = 0) {
        auto res = new DebugVariable();
        res.id = res.name = id;
        res.value = "1";
        res.expr = expr;
        res.numChildren = numChildren;
        return res;
    }
    bool hasShowInMemory(MenuItem menu) {
        if (!menu)
            return false;
        foreach (i; 0 .. menu.subitemCount)
            if (menu.subitem(i).action && menu.subitem(i).action.id == IDEActions.DebugShowVariableInMemory)
                return true;
        return false;
    }
    string[] shown;
    auto f = new DebugFrame();
    f.locals = new DebugVariableList();
    f.locals.generation = 1;
    f.locals.variables = [v("a", "a"), v("i", null), v("s", "s", 1)];
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    w.setFrame(f, "place");
    TreeItem a = w.items.findItemById("a");
    // not connected: no menu
    assert(w.popupMenu(w.items, a) is null);
    w.showMemoryRequested = delegate(string expr) { shown ~= expr; };
    w.paused = true;
    assert(hasShowInMemory(w.popupMenu(w.items, a)) && w.popupMenu(w.items, w.items.findItemById("i")) is null);
    assert(w.menuItemAction(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY) && shown == ["&a"]);
    // a child: its own expression
    TreeItem s = w.items.findItemById("s");
    w.childrenRequested = delegate(ulong generation, string id) {};
    s.expand();
    w.onVariableChildren(1, "s", [v("s.p", "*s.p")]);
    assert(hasShowInMemory(w.popupMenu(w.items, w.items.findItemById("s.p"))));
    w.menuItemAction(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
    assert(shown == ["&a", "&(*s.p)"]);
    // running: disabled, nothing shown
    w.popupMenu(w.items, a);
    w.paused = false;
    Action state = ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY.clone;
    assert(w.handleActionStateRequest(state) && !state.state.enabled);
    w.menuItemAction(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
    assert(shown.length == 2);
    w.paused = true;
    state = ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY.clone;
    assert(w.handleActionStateRequest(state) && state.state.enabled);

    // the Watch tab: an expression's own text
    auto watches = new WatchExpressionsWindow();
    scope(exit) destroy(watches);
    watches.showMemoryRequested = delegate(string expr) { shown ~= expr; };
    watches.paused = true;
    watches.expressions = ["buf[1]", "x + 1"];
    assert(hasShowInMemory(watches.popupMenu(watches.items, watches.items.findItemById(watchExpressionId("buf[1]")))));
    watches.menuItemAction(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
    watches.popupMenu(watches.items, watches.items.findItemById(watchExpressionId("x + 1")));
    watches.menuItemAction(ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY);
    assert(shown[2 .. $] == ["&buf[1]", "&(x + 1)"]);
    // below the rows: no item, not in the menu
    assert(!hasShowInMemory(watches.cellPopupMenu(watches, 0, 5)));
}

// a frame index equal to the stack depth (a stale selection after the stack got shorter) shows no frame (#640: it
// read past the stack)
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugFrame frame(string func, string var) {
        auto f = new DebugFrame();
        f.func = func;
        f.locals = new DebugVariableList();
        f.locals.generation = 1;
        auto v = new DebugVariable();
        v.id = v.name = var;
        v.value = "1";
        f.locals.variables = [v];
        return f;
    }
    auto t = new DebugThread();
    t.id = 1;
    t.stack = new DebugStack();
    t.stack.frames = [frame("app.inner", "a"), frame("D main", "b")];
    auto list = new DebugThreadList();
    list.threads = [t];
    list.currentThreadId = 1;
    auto panel = new WatchPanel("watch");
    scope(exit) destroy(panel);
    panel.updateDebugInfo(list, 1, 1);
    assert(panel._currentFrame == 1 && panel._locals.items.child(0).id == "b");
    panel.updateDebugInfo(list, 1, 2);
    assert(panel._frame is null && panel._locals.items.childCount == 0);
    panel.updateDebugInfo(list, 1, 0);
    assert(panel._frame is t.stack.frames[0] && panel._locals.items.child(0).id == "a");
}

// editing a value (#651): only the values of editable variables, while editing is enabled (paused); Enter assigns
// the trimmed text with the generation and id; empty text assigns nothing; F2 on the selected row; Set value in the
// popup menu; turned off (running): the editor is closed
unittest {
    WatchTestEnv env;
    if (!env.setUp())
        return; // a font manager is set: it would be replaced and destroyed

    DebugVariable v(string id, string value, bool editable, int numChildren = 0) {
        auto res = new DebugVariable();
        res.id = res.name = id;
        res.value = value;
        res.type = "int";
        res.editable = editable;
        res.numChildren = numChildren;
        return res;
    }
    auto f = new DebugFrame();
    f.locals = new DebugVariableList();
    f.locals.generation = 7;
    f.locals.variables = [v("a", "1", true), v("s", "{x = 1}", false, 1)];
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    string[] assigned;
    w.assignRequested = delegate(ulong generation, string id, string expr) {
        assigned ~= format("%s %s %s", generation, id, expr);
    };
    w.setFrame(f, "place");
    TreeItem a = w.items.findItemById("a"), s = w.items.findItemById("s");
    void enter() {
        w.cellEditor.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.RETURN, 0));
        w.cellEditor.onKeyEvent(new KeyEvent(KeyAction.KeyUp, KeyCode.RETURN, 0));
    }
    // not paused: no editing
    assert(!w.canEditValue(a) && !w.editValue(a));
    w.paused = true;
    assert(w.canEditValue(a) && !w.canEditValue(s) && !w.editValue(s));
    // the value column only
    int row = w.rowOf(a);
    assert(row >= 0 && !w.editCell(0, row) && !w.editCell(2, row));
    assert(w.editValue(a) && w.isEditing && w.editCol == VALUE_COLUMN && w.cellEditor.text == "1"d);
    w.cellEditor.text = "  x + 1 "d;
    enter();
    assert(assigned == ["7 a x + 1"] && !w.isEditing);
    // empty or unchanged: nothing assigned
    assert(w.editValue(a));
    w.cellEditor.text = " "d;
    enter();
    assert(assigned.length == 1 && !w.isEditing);
    assert(w.editValue(a));
    enter();
    assert(assigned.length == 1 && !w.isEditing);
    // between a new stop and its variables: the rows are the previous stop's
    w.newStop();
    assert(!w.canEditValue(a) && !w.editValue(a));
    w.setFrame(f, "place");
    // F2 on the selected row
    w.selectItem(a);
    assert(w.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.F2, 0)) && w.isEditing);
    // running: closed, nothing assigned
    w.paused = false;
    assert(!w.isEditing && assigned.length == 1);
    // Set value in the popup menu: for editable variables only
    w.paused = true;
    MenuItem menu = w.popupMenu(w.items, a);
    assert(menu && menu.subitemCount == 1 && menu.subitem(0).action.id == IDEActions.DebugSetVariableValue);
    assert(w.popupMenu(w.items, s) is null); // no expression, not editable
    assert(w.menuItemAction(ACTION_DEBUG_SET_VARIABLE_VALUE) && w.isEditing && w.editRow == row);
    w.cancelEdit();
}

version (unittest) {
    /**
        Unittests of the windows lay out, draw and edit rows, which measure text and the expander's image: a font
        manager with one test font (fixed metrics, no glyphs), empty image and drawable caches and the default
        theme, removed at scope end (in a struct, for the imports).
    */
    package struct WatchTestEnv { // also used by the Breakpoints panel tests
        import dlangui.graphics.fonts : Font, FontManager, FontRef, FontList, FontFamily, FontFaceProps, Glyph;
        import dlangui.graphics.resources : drawableCache, DrawableCache, imageCache, ImageCache;
        import dlangui.widgets.styles : currentTheme, createDefaultTheme;
        import dlangui.core.logger : inGCFinalizer;
        static class TestFont : Font {
            override @property int size() { return 12; }
            override @property int height() { return 14; }
            override @property int weight() { return 400; }
            override @property int baseline() { return 12; }
            override @property bool italic() { return false; }
            override @property string face() { return "Test"; }
            override @property FontFamily family() { return FontFamily.SansSerif; }
            override @property bool isNull() { return false; }
            override Glyph * getCharGlyph(dchar ch, bool withImage = true) { return null; }
            override void checkpoint() {}
            override void cleanup() {}
            override void clearGlyphCache() {}
        }
        static class TestFontManager : FontManager {
            FontList _fonts;
            ~this() {
                if (inGCFinalizer()) return;
                releaseFallbackFonts();
                _fonts.clear();
            }
            override ref FontRef getFont(int size, int weight, bool italic, FontFamily family, string face) {
                if (_fonts.length)
                    return _fonts.get(0);
                return _fonts.add(new TestFont);
            }
            override FontFaceProps[] getFaces() { return [FontFaceProps("Test", FontFamily.SansSerif)]; }
            override void checkpoint() {}
            override protected void forEachFontList(scope void delegate(ref FontList list) callback) { callback(_fonts); }
        }
        private bool _fontManager, _imageCache, _drawableCache, _theme;
        @disable this(this);
        /// false if a font manager is set already (it would be replaced and destroyed): the test returns then
        bool setUp() {
            if (FontManager.instance !is null)
                return false;
            FontManager.instance = new TestFontManager;
            _fontManager = true;
            _imageCache = imageCache is null;
            if (_imageCache)
                imageCache = new ImageCache;
            _drawableCache = drawableCache is null;
            if (_drawableCache)
                drawableCache = new DrawableCache;
            _theme = currentTheme is null;
            if (_theme)
                currentTheme = createDefaultTheme();
            return true;
        }
        ~this() {
            if (inGCFinalizer()) return;
            if (_theme)
                currentTheme = null;
            if (_drawableCache)
                drawableCache = null;
            if (_imageCache)
                imageCache = null;
            if (_fontManager)
                FontManager.instance = null;
        }
    }
}

// full values for the rows in view only (#641): drawn rows with short values are requested once per generation;
// a reply shows the full value (or the short one again if it couldn't be read) and is used for rows listed later;
// at the next stop the value shown is kept until the new one is read, which is compared with the previous stop's
unittest {
    WatchTestEnv env;
    if (!env.setUp())
        return;
    DebugVariable v(int i) {
        auto res = new DebugVariable();
        res.id = res.name = format("v%s", i);
        res.value = "{...}";
        res.type = "S";
        res.valueIncomplete = i != 1; // v1 is complete
        return res;
    }
    DebugFrame frame(ulong generation) {
        auto f = new DebugFrame();
        f.locals = new DebugVariableList();
        f.locals.generation = generation;
        foreach (i; 0 .. 50)
            f.locals.variables ~= v(i);
        return f;
    }
    auto w = new VariablesWindow();
    scope(exit) destroy(w);
    string[][] requests;
    w.valuesRequested = delegate(ulong generation, string[] ids) {
        assert(generation == w._generation);
        requests ~= ids;
    };
    auto buf = new ColorDrawBuf(400, 200);
    scope(exit) destroy(buf);
    void draw() {
        w.measure(400, 200);
        w.layout(Rect(0, 0, 400, 200));
        w.onDraw(buf);
    }
    w.setFrame(frame(7), "place");
    draw();
    assert(requests.length == 0); // not paused
    w.paused = true;
    draw();
    // the rows in view, without the complete v1
    assert(requests.length == 1 && requests[0].length > 2 && requests[0].length < 49);
    assert(requests[0][0] == "v0" && requests[0][1] == "v2");
    size_t shown = requests[0].length + 1;
    draw();
    assert(requests.length == 1); // requested once
    w.selectItem(w.items.findItemById("v49")); // scrolled to the end
    draw();
    assert(requests.length == 2 && requests[1][$ - 1] == "v49" && requests[1].length < 49);
    foreach (id; requests[1])
        assert(id != "v0");
    string valueOf(string id) {
        return toUTF8((cast(TreeGridItem)w.items.findItemById(id)).cell(VALUE_COLUMN).text.value);
    }
    bool changedMark(string id) {
        return ((cast(TreeGridItem)w.items.findItemById(id)).cell(VALUE_COLUMN).flags & GridCellFlag.Changed) != 0;
    }
    w.onVariableValues(6, ["v0"], ["{a = 9}"]); // another generation
    assert(valueOf("v0") == "{...}");
    w.onVariableValues(7, ["v0", "v2", "v3"], ["{a = 1}", null, "{a = 3}"]);
    assert(valueOf("v0") == "{a = 1}" && valueOf("v2") == "{...}" && valueOf("v3") == "{a = 3}");
    assert(!changedMark("v0")); // the first stop: nothing to compare with
    // listed again in the same generation: the received value
    w.setFrame(frame(7), "place");
    assert(valueOf("v0") == "{a = 1}" && valueOf("v3") == "{a = 3}");
    // a value received before its row is listed (another window requested it): shown at once, not requested
    w.onVariableValues(7, ["v0.c"], ["{c = 5}"]);
    auto c = new DebugVariable();
    c.id = "v0.c";
    c.name = "c";
    c.value = "{...}";
    c.valueIncomplete = true;
    w.update(w.items.findItemById("v0"), [c], false);
    assert(valueOf("v0.c") == "{c = 5}" && !("v0.c" in w._shortValues));
    // the next stop: the values shown are kept until the new ones are read; changed ones are marked
    w.newStop();
    w.setFrame(frame(8), "place");
    assert(valueOf("v0") == "{a = 1}" && valueOf("v3") == "{a = 3}" && !changedMark("v0"));
    requests = null;
    w.selectItem(w.items.findItemById("v0"));
    draw();
    assert(requests.length == 1 && requests[0][0] == "v0" && requests[0].length + 1 == shown);
    w.onVariableValues(8, ["v0", "v3"], ["{a = 2}", "{a = 3}"]);
    assert(valueOf("v0") == "{a = 2}" && changedMark("v0") && valueOf("v3") == "{a = 3}" && !changedMark("v3"));
    // another place (e.g. another frame selected): the same ids are other variables, their short values are shown
    w.setFrame(frame(9), "other place");
    assert(valueOf("v0") == "{...}");
    w.onVariableValues(9, ["v0"], ["{a = 7}"]);
    w.setFrame(frame(10), "place");
    assert(valueOf("v0") == "{...}");
    // a restart: the values shown are the old run's, also at the same place
    w.onVariableValues(10, ["v0"], ["{a = 8}"]);
    w.resetStops();
    w.setFrame(frame(11), "place");
    assert(valueOf("v0") == "{...}");
    // running: nothing requested
    w.paused = false;
    w.newStop();
    w.setFrame(frame(9), "place");
    requests = null;
    draw();
    assert(requests.length == 0);
}

// the Registers tab (#735): the general registers, then the other registers' row, filled while it is expanded;
// values changed since the previous stop at the same place marked; the error when they can't be read
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    DebugRegister r(int number, string name, string value, bool general = true) {
        return DebugRegister(number, name, value, general);
    }
    auto w = new RegistersWindow();
    scope(exit) destroy(w);
    bool[] requests;
    bool paused = true;
    w.registersRequested = delegate(bool all) { requests ~= all; return paused; };
    string[] rows(TreeItem parent) {
        string[] res;
        for (int i = 0; i < parent.childCount; i++) {
            auto item = cast(TreeGridItem)parent.child(i);
            res ~= toUTF8(item.text) ~ "=" ~ toUTF8(item.cell(1).text.value)
                ~ (item.cell(1).flags & GridCellFlag.Changed ? "*" : "");
        }
        return res;
    }

    // the labels as the window takes them (no translations in unittests)
    string otherLabel = toUTF8(UIString.fromId("WATCH_REGISTERS_OTHER"c).value);
    string errorLabel = toUTF8(UIString.fromId("WATCH_REGISTERS_NOT_AVAILABLE"c).value);
    // the general registers and a lazy row for the others
    w.setRegisters([r(0, "rax", "0x1"), r(16, "rip", "0x10")], true, null, "a");
    assert(rows(w.items) == ["rax=0x1", "rip=0x10", otherLabel ~ "="]);
    TreeItem rax = w.items.child(0), other = w.items.child(2);
    assert(other.id == OTHER_REGISTERS_ID && other.lazyChildren && !w.wantsAll && !requests.length);
    // a toggle by the user (a click on the expander): expanded, then the tree's listener
    void toggle(TreeItem item) {
        if (item.expanded)
            item.collapse();
        else
            item.expand();
        w.onTreeExpandedStateChange(w.items, item);
    }
    // expanded: all registers are read
    toggle(other);
    assert(requests == [true] && w.wantsAll);
    w.setRegisters([r(0, "rax", "0x1"), r(16, "rip", "0x10"), r(40, "xmm0", "{v2_int64 = {0x0, 0x0}}", false)], true, null, "a");
    assert(w.items.child(2) is other && other.expanded && !other.lazyChildren
        && rows(other) == ["xmm0={v2_int64 = {0x0, 0x0}}"]);

    // the next stop at the same place: changed values marked, the same items
    w.newStop();
    w.setRegisters([r(0, "rax", "0x2"), r(16, "rip", "0x10"), r(40, "xmm0", "{v2_int64 = {0x1, 0x0}}", false)], true, null, "a");
    assert(rows(w.items)[0 .. 2] == ["rax=0x2*", "rip=0x10"] && rows(other) == ["xmm0={v2_int64 = {0x1, 0x0}}*"]);
    assert(w.items.child(0) is rax && w.items.child(2) is other && other.expanded);
    // another place (another frame): nothing marked
    w.setRegisters([r(0, "rax", "0x3"), r(16, "rip", "0x20"), r(40, "xmm0", "{v2_int64 = {0x5, 0x0}}", false)],
        true, null, "b");
    assert(rows(w.items)[0 .. 2] == ["rax=0x3", "rip=0x20"] && rows(other) == ["xmm0={v2_int64 = {0x5, 0x0}}"]);
    // collapsed by the user: the general registers only; the row drops the others' values
    toggle(other);
    assert(!w.wantsAll);
    // ... and back: compared with the previous stop at that place
    w.setRegisters([r(0, "rax", "0x2"), r(16, "rip", "0x11")], true, null, "a");
    assert(rows(w.items)[0 .. 2] == ["rax=0x2*", "rip=0x11*"]);
    assert(w.items.child(2) is other && other.lazyChildren && !other.expanded && other.childCount == 0);
    // after a restart nothing is compared
    w.resetStops();
    w.setRegisters([r(0, "rax", "0x5"), r(16, "rip", "0x11")], true, null, "a");
    assert(rows(w.items)[0 .. 2] == ["rax=0x5", "rip=0x11"]);

    // the debugger can't read them: one row with its error; then registers again
    w.setRegisters(null, false, "Unknown command", "a");
    assert(rows(w.items) == [errorLabel ~ ": Unknown command="]);
    w.setRegisters([r(0, "rax", "0x5")], false, null, "a");
    assert(rows(w.items) == ["rax=0x5"]);
    // the others' row expanded, an error (the row is gone), then all registers: the new row is expanded again
    w.setRegisters([r(0, "rax", "0x5")], true, null, "a");
    toggle(w.items.child(1));
    assert(w.wantsAll);
    w.setRegisters(null, false, "Cannot access memory", "a");
    w.setRegisters([r(0, "rax", "0x5"), r(40, "xmm0", "{v2_int64 = {0x0, 0x0}}", false)], true, null, "a");
    other = w.items.child(1);
    assert(other.id == OTHER_REGISTERS_ID && other.expanded && rows(other) == ["xmm0={v2_int64 = {0x0, 0x0}}"]);
    // all were read, but no other register was available: the row is collapsed and lazy, as asked for
    w.setRegisters([r(0, "rax", "0x5")], true, null, "a");
    assert(other.lazyChildren && !other.expanded && !w.wantsAll);
    // expanded while the program runs: nothing read, no placeholder; read at the next stop
    paused = false;
    toggle(other);
    assert(requests[$ - 1] && w.wantsAll && other.childCount == 0);
    paused = true;
    w.setRegisters([r(0, "rax", "0x5"), r(40, "xmm0", "{v2_int64 = {0x0, 0x0}}", false)], true, null, "a");
    assert(other.expanded && rows(other) == ["xmm0={v2_int64 = {0x0, 0x0}}"]);
    // ... collapsed by the user before the reply: the new row is collapsed
    toggle(other);
    assert(!w.wantsAll);
    w.setRegisters(null, false, "Cannot access memory", "a");
    w.setRegisters([r(0, "rax", "0x5"), r(40, "xmm0", "{v2_int64 = {0x0, 0x0}}", false)], true, null, "a");
    other = w.items.child(1);
    assert(other.id == OTHER_REGISTERS_ID && !other.expanded && other.childCount == 1);
}

// the Watch panel reads the registers only while the Registers tab is shown and the program is paused, again for
// each frame shown, and shows only the reply to its last request (#735)
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    auto panel = new WatchPanel("watch");
    scope(exit) destroy(panel);
    string[] requests;
    panel.registersRequested = delegate(ulong threadId, int frame, ulong token, bool all) {
        requests ~= format("%d/%d #%d%s", threadId, frame, token, all ? " all" : "");
    };
    auto info = new DebugThreadList();
    auto thread = new DebugThread();
    thread.id = 1;
    thread.stack = new DebugStack();
    foreach (i; 0 .. 2) {
        auto f = new DebugFrame();
        f.func = i ? "main" : "foo";
        thread.stack.frames ~= f;
    }
    info.threads ~= thread;
    info.currentThreadId = 1;
    panel.paused = true;
    panel.newStop();
    panel.updateDebugInfo(info, 1, 0);
    assert(!requests.length); // Autos in front
    panel._tabs.selectTab("watchRegisters");
    assert(requests == ["1/0 #1"]);
    panel._tabs.selectTab("watchAutos");
    panel._tabs.selectTab("watchRegisters");
    assert(requests.length == 1); // read for this frame already
    panel.updateDebugInfo(info, 1, 1); // another frame selected
    assert(requests == ["1/0 #1", "1/1 #2"]);
    // the reply to the older request is ignored
    panel.onRegisters(1, [DebugRegister(0, "rax", "0x1", true)], false, null);
    assert(panel._registers.items.childCount == 0);
    panel.onRegisters(2, [DebugRegister(0, "rax", "0x2", true)], false, null);
    assert(panel._registers.items.childCount == 1);
    // a reply for a frame no longer shown (another frame selected with Autos in front): ignored, read again when
    // the tab is shown
    panel.updateDebugInfo(info, 1, 0);
    assert(requests.length == 3);
    panel._tabs.selectTab("watchAutos");
    panel.updateDebugInfo(info, 1, 1);
    panel.onRegisters(3, [DebugRegister(0, "rax", "0x3", true)], false, null);
    assert((cast(TreeGridItem)panel._registers.items.child(0)).cell(1).text == "0x2"d);
    panel._tabs.selectTab("watchRegisters");
    assert(requests[$ - 1] == "1/1 #4");
    // running: nothing read
    panel.paused = false;
    panel.updateDebugInfo(info, 1, 0);
    assert(requests.length == 4);
}
