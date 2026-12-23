/**
    Quick Outline (#128, Navigate > Quick outline, Ctrl+Shift+F12): a popup with the declarations of the current file
    as a tree, the one at the caret selected; typing filters them by name (as Open Type), Enter goes to the selected
    one (as a double click on an item without children).
*/
module dlangide.ui.quickoutline;

import dlangui;
import dlangui.dialogs.dialog;
import dlangide.tools.d.outline;
import dlangide.ui.messages : trMsg;

import std.conv : to;
import std.utf : toUTF8, toUTF32;

/// the id of a tree item: the path of its symbol in the shown list ("0.6.1")
string outlineItemId(const(size_t)[] path) {
    import std.algorithm : map;
    import std.array : join;
    return path.map!(i => i.to!string).join(".");
}

/// the symbol of an item id in `symbols`, or null
const(OutlineSymbol)* outlineSymbolOf(const(OutlineSymbol)[] symbols, string id) {
    import std.array : split;
    if (!id.length)
        return null;
    const(OutlineSymbol)* res;
    const(OutlineSymbol)[] level = symbols;
    foreach (part; id.split(".")) {
        size_t i;
        try {
            i = part.to!size_t;
        } catch (Exception e) {
            // swallowed: not an id of ours
            return null;
        }
        if (i >= level.length)
            return null;
        res = &level[i];
        level = level[i].children;
    }
    return res;
}

/// adds the items of `symbols` (all expanded) to `parent`, ids from `outlineItemId`
void addOutlineItems(TreeItem parent, const(OutlineSymbol)[] symbols, size_t[] path = null) {
    foreach (i, ref s; symbols) {
        size_t[] p = path ~ i;
        TreeItem item = parent.newChild(outlineItemId(p), s.label.toUTF32, outlineIcon(s.kind));
        addOutlineItems(item, s.children, p);
    }
}

/**
    The tree of Quick Outline and the Outline panel. Selecting an item focuses its row only while the tree has the
    focus: the editor keeps it while the Outline panel follows the caret, the filter while Quick Outline's arrow keys
    move the selection. Enter activates items with children too (a tree row would expand or collapse them).
*/
class OutlineTree : TreeWidget {
    this(string id, ScrollBarMode hscrollbarMode = ScrollBarMode.Visible,
            ScrollBarMode vscrollbarMode = ScrollBarMode.Visible) {
        super(id, hscrollbarMode, vscrollbarMode);
    }

    override void onTreeItemSelected(TreeItems source, TreeItem selectedItem, bool activated) {
        Window w = window;
        Widget focused = w ? w.focusedWidget : null;
        showItem(selectedItem, focused && (focused is this || isChild(focused)));
        if (selectionChange.assigned)
            selectionChange(source, selectedItem, activated);
    }

    override bool onKey(Widget source, KeyEvent event) {
        if (event.action == KeyAction.KeyDown && event.keyCode == KeyCode.RETURN && event.noModifiers) {
            if (TreeItem item = items.selectedItem) {
                items.activateItem(item);
                return true;
            }
        }
        return super.onKey(source, event);
    }
}

class QuickOutlineDialog : Dialog {
    /// called with the chosen symbol after the dialog closes
    void delegate(OutlineSymbol symbol) gotoSymbol;

    protected OutlineSymbol[] _symbols;
    protected int _caretLine;
    protected int _caretColumn;
    protected EditLine _filter;
    protected OutlineTree _tree;
    protected TextWidget _status;
    /// the symbols of the tree
    protected OutlineSymbol[] _shown;

    /// `symbols`: the file's outline; the caret position selects the symbol at it while the filter is empty
    this(Window parent, OutlineSymbol[] symbols, int caretLine, int caretColumn) {
        import dlangide.ui.frame : userDialogPopupFlag;
        super(UIString.fromId("QUICK_OUTLINE_TITLE"c), parent, DialogFlag.Modal | DialogFlag.Resizable
            | userDialogPopupFlag, 600, 450);
        _symbols = symbols;
        _caretLine = caretLine;
        _caretColumn = caretColumn;
        // `close` calls `gotoSymbol`: no result to dispatch
        dialogResult = delegate(Dialog dlg, const Action result) {};
    }

    override void initialize() {
        super.initialize();
        padding(Rect(4, 4, 4, 4));
        _filter = new EditLine("quickOutlineFilter");
        _filter.layoutWidth = FILL_PARENT;
        _filter.contentChange = delegate(EditableContent source) {
            updateTree();
        };
        // Enter goes to the selected symbol; the arrows and page keys move in the tree
        _filter.enterKey = delegate(EditWidgetBase editor) {
            choose();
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
                    _tree.onKeyEvent(event);
                    return true;
                default:
                    return false;
            }
        };
        addChild(_filter);

        _tree = new OutlineTree("quickOutlineTree");
        _tree.layoutWidth = FILL_PARENT;
        _tree.layoutHeight = FILL_PARENT;
        // Enter, or a double click on an item without children, goes to the symbol
        _tree.selectionChange = delegate(TreeItems source, TreeItem item, bool activated) {
            if (activated && item)
                choose();
        };
        addChild(_tree);

        _status = new TextWidget("quickOutlineStatus", ""d);
        _status.layoutWidth = FILL_PARENT;
        addChild(_status);
        updateTree();
    }

    override void onShow() {
        super.onShow();
        _filter.setFocus();
    }

    /// Esc closes the popup (it has no Cancel button)
    override bool onKeyEvent(KeyEvent event) {
        if (event.keyCode == KeyCode.ESCAPE && event.noModifiers) {
            if (event.action == KeyAction.KeyUp)
                close(null);
            return true;
        }
        return super.onKeyEvent(event);
    }

    /// the symbol of the selected item, or null
    protected const(OutlineSymbol)* selectedSymbol() {
        TreeItem item = _tree.items.selectedItem;
        return item ? outlineSymbolOf(_shown, item.id) : null;
    }

    /// closes the popup and goes to the selected symbol; nothing while none is selected
    protected void choose() {
        const(OutlineSymbol)* s = selectedSymbol();
        if (!s)
            return;
        OutlineSymbol chosen = s.withoutChildren;
        void delegate(OutlineSymbol) callback = gotoSymbol;
        close(null);
        if (callback)
            callback(chosen);
    }

    /// fills the tree for the filter: all symbols with the one at the caret selected, or the matches with the
    /// declarations they are in, the best match selected
    protected void updateTree() {
        string filter = _filter.text.toUTF8;
        FilteredOutline f = filterOutline(_symbols, filter);
        _shown = f.symbols;
        _tree.items.clear();
        addOutlineItems(_tree.items, _shown);
        _tree.items.expandAll();
        size_t[] path = filter.length ? f.best : symbolPathAt(_shown, _caretLine, _caretColumn);
        if (!path.length && _shown.length && !filter.length)
            path = [0];
        if (TreeItem item = path.length ? _tree.findItemById(outlineItemId(path)) : null) {
            _tree.selectItem(item);
            _tree.makeItemVisible(item);
        }
        if (!_symbols.length)
            _status.text = UIString.fromId("QUICK_OUTLINE_EMPTY"c).value;
        else if (!filter.length)
            _status.text = UIString.fromId("QUICK_OUTLINE_HINT"c).value;
        else if (!f.matches)
            _status.text = UIString.fromId("QUICK_OUTLINE_NO_MATCH"c).value;
        else
            _status.text = trMsg("QUICK_OUTLINE_MATCHES", "count", f.matches);
    }
}

unittest {
    auto a = OutlineSymbol("A", OutlineKind.class_, null, 1, 6, 9,
        [OutlineSymbol("f", OutlineKind.function_, "()", 2, 9, 4), OutlineSymbol("g", OutlineKind.function_, "()", 5, 9, 8)]);
    auto b = OutlineSymbol("b", OutlineKind.variable, " : int", 10, 4, 10);
    OutlineSymbol[] symbols = [a, b];
    assert(outlineItemId([0, 1]) == "0.1" && outlineItemId([1]) == "1");
    assert(outlineSymbolOf(symbols, "0.1").name == "g");
    assert(outlineSymbolOf(symbols, "1").name == "b");
    assert(outlineSymbolOf(symbols, "0").name == "A");
    assert(outlineSymbolOf(symbols, "2") is null && outlineSymbolOf(symbols, "1.0") is null);
    assert(outlineSymbolOf(symbols, "") is null && outlineSymbolOf(symbols, "x") is null);
}
