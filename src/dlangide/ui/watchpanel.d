module dlangide.ui.watchpanel;

import dlangui;

import std.string : format;
import std.utf : toUTF32;
import ddebug.common.debugger;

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
*/
VariableItemsUpdate updateVariableItems(TreeItem parent, DebugVariable[] vars, bool[string] expandedIds, bool parentShown) {
    VariableItemsUpdate res;
    TreeItem[string] existing;
    for (int i = 0; i < parent.childCount; i++)
        existing[parent.child(i).id] = parent.child(i);
    TreeItem[] items;
    bool sameOrder = parent.childCount == vars.length;
    foreach (i, v; vars) {
        TreeItem* p = v.id in existing;
        TreeGridItem item = p ? cast(TreeGridItem)*p : null;
        if (item) {
            existing.remove(v.id);
            item.text = toUTF32(v.name);
            item.setCellTexts([""d, toUTF32(v.value), toUTF32(v.type)]);
        } else {
            item = new TreeGridItem(v.id, toUTF32(v.name), [""d, toUTF32(v.value), toUTF32(v.type)]);
        }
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

    this(string ID = null) {
        super(ID);
        cols = 3;
        treeColumn = 0;
        layoutHeight = FILL_PARENT;
        layoutWidth = FILL_PARENT;
        setColTitle(0, "Variable"d);
        setColTitle(1, "Value"d);
        setColTitle(2, "Type"d);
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
    }

    protected void requestChildren(string id) {
        if (id in _requestedIds)
            return; // a reply is on its way
        _requestedIds[id] = true;
        if (childrenRequested)
            childrenRequested(_generation, id);
    }

    void setFrame(DebugFrame frame) {
        DebugVariable[] vars = frame && frame.locals ? frame.locals.variables : null;
        ulong generation = frame && frame.locals ? frame.locals.generation : 0;
        if (generation != _generation)
            _requestedIds = null;
        _generation = generation;
        update(items, vars, true);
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
        VariableItemsUpdate res = updateVariableItems(parent, vars, _expandedIds, parentShown);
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

class WatchPanel : DockWindow {

    this(string id) {
        _showCloseButton = false;
        dockAlignment = DockAlignment.Bottom;
        super(id);
    }

    protected TabWidget _tabs;
    protected VariablesWindow _locals;
    protected VariablesWindow _autos;

    override protected Widget createBodyWidget() {
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        _tabs = new TabWidget("WatchPanelTabs", Align.Bottom);
        _tabs.setStyles(null, STYLE_TAB_DOWN_DARK, STYLE_TAB_DOWN_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT);
        _tabs.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tabs.tabHost.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);

        _locals = new VariablesWindow("watchLocals");
        _autos = new VariablesWindow("watchAutos");
        _locals.childrenRequested = &onChildrenRequested;
        _autos.childrenRequested = &onChildrenRequested;
        _tabs.addTab(_locals, "Locals"d);
        _tabs.addTab(_autos, "Autos"d);
        _tabs.selectTab("watchAutos");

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
                    if (currentFrame <= _selectedThread.length) {
                        _currentFrame = currentFrame;
                        _frame = _selectedThread[_currentFrame];
                    }
                }
            }
        }
        _locals.setFrame(_frame);
        _autos.setFrame(_frame);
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
