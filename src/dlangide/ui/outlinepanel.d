/**
    The Outline panel (#266, View > Outline): the declarations of the current editor's D file as a tree, in source
    order or sorted by name (title bar toggle); the one at the caret is selected as the caret moves. Selecting an item
    moves the editor's caret to it; Enter or a double click also puts the focus into the editor.
*/
module dlangide.ui.outlinepanel;

import dlangui;
import dlangui.widgets.docks;
import dlangide.tools.d.outline;
import dlangide.ui.quickoutline : OutlineTree;

import std.conv : to;
import std.utf : toUTF32;

/// a symbol with a key that stays the same while the file is edited (for the expanded state), and its children
struct KeyedSymbol {
    /// the labels of the symbol and the symbols it is declared in, "/" between them; "#2" etc. for a label that
    /// repeats among its siblings (overloads)
    string key;
    OutlineSymbol symbol;
    KeyedSymbol[] children;
}

/// the keyed tree of `symbols` (source order)
KeyedSymbol[] keyedSymbols(const(OutlineSymbol)[] symbols, string parentKey = null) {
    KeyedSymbol[] res;
    size_t[string] seen;
    foreach (ref s; symbols) {
        string label = s.label;
        size_t n = seen.get(label, 0);
        seen[label] = n + 1;
        string key = (parentKey.length ? parentKey ~ "/" : "") ~ label ~ (n ? "#" ~ (n + 1).to!string : "");
        res ~= KeyedSymbol(key, s.withoutChildren, keyedSymbols(s.children, key));
    }
    return res;
}

/// `symbols` sorted by name (ignoring case, then by line) at every level
KeyedSymbol[] sortedKeyed(const(KeyedSymbol)[] symbols) {
    import std.algorithm : sort;
    import std.uni : toLower;
    KeyedSymbol[] res;
    foreach (ref s; symbols)
        res ~= KeyedSymbol(s.key, s.symbol.withoutChildren, sortedKeyed(s.children));
    res.sort!((a, b) {
        string x = a.symbol.name.toLower, y = b.symbol.name.toLower;
        if (x != y)
            return x < y;
        if (a.symbol.name != b.symbol.name)
            return a.symbol.name < b.symbol.name;
        return a.symbol.line < b.symbol.line;
    });
    return res;
}

/// the key of the symbol at `path` (child indices) in `symbols`, or null
string keyAtPath(const(KeyedSymbol)[] symbols, const(size_t)[] path) {
    string key;
    foreach (i; path) {
        if (i >= symbols.length)
            return null;
        key = symbols[i].key;
        symbols = symbols[i].children;
    }
    return key;
}

class OutlinePanel : DockWindow {
    /// the user selected a symbol (its item's `key`, see `symbolOf`): the editor's caret goes there; with
    /// `focusEditor` (Enter, double click) the editor gets the focus
    void delegate(string key, OutlineSymbol symbol, bool focusEditor) gotoSymbol;
    /// the user switched "Sort by name"
    void delegate(bool sorted) onSortChange;
    /// the panel was shown or hidden (View > Outline, its Close button)
    void delegate(bool visible) onVisibilityChange;

    protected OutlineTree _tree;
    protected ImageCheckButton _sortButton;
    /// the file shown ("" for none)
    protected string _file;
    /// its symbols, in source order
    protected OutlineSymbol[] _symbols;
    protected KeyedSymbol[] _keyed;
    /// the symbols of the items, by item id (the key)
    protected OutlineSymbol[string] _byKey;
    /// the keys of the collapsed items, per file (this run only)
    protected bool[string][string] _collapsed;
    /// the tree is changed by the panel, not by the user
    protected bool _updating;
    protected int _caretLine = -1;
    protected int _caretColumn;

    this(string id) {
        super(id);
        _caption.text = UIString.fromId("PANEL_OUTLINE"c);
        _sortButton = new ImageCheckButton("OUTLINE_SORT", "sort-by-name");
        _sortButton.tooltipText = UIString.fromId("HINT_OUTLINE_SORT_BY_NAME"c);
        _sortButton.click = delegate(Widget source) {
            fillTree();
            if (onSortChange)
                onSortChange(_sortButton.checked);
            return true;
        };
        _captionLayout.insertChild(_sortButton, _captionLayout.childIndex(_closeButton));
    }

    override protected Widget createBodyWidget() {
        _tree = new OutlineTree("outlineTree", ScrollBarMode.Auto, ScrollBarMode.Auto);
        _tree.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tree.fontSize = WIDGET_STYLE_CONSOLE ? 16 : makePointSize(12); // as Workspace Explorer
        _tree.selectionChange = &onSelection;
        _tree.expandedChange.connect(&onExpandedChange);
        return _tree;
    }

    @property bool sortByName() { return _sortButton.checked; }
    @property void sortByName(bool sorted) {
        if (_sortButton.checked != sorted) {
            _sortButton.checked = sorted;
            fillTree();
        }
    }

    /// the file whose outline is shown, or null
    @property string file() { return _file; }

    /// shows the outline of `file`; the item of the symbol at the caret (`selectAt`) is selected
    void setOutline(string file, OutlineSymbol[] symbols) {
        _file = file;
        _symbols = symbols;
        _keyed = keyedSymbols(symbols);
        fillTree();
    }

    /// shows no outline (no D file in the current editor)
    void clear() {
        setOutline(null, null);
    }

    /// selects the item of the symbol at the caret position (0-based) and shows it; none if there is no symbol there
    void selectAt(int line, int column) {
        _caretLine = line;
        _caretColumn = column;
        string key = keyAtPath(_keyed, symbolPathAt(_symbols, line, column));
        _updating = true;
        scope (exit)
            _updating = false;
        if (TreeItem item = key.length ? _tree.findItemById(key) : null) {
            // a collapsed parent stays collapsed: its item is selected then
            TreeItem shown = item;
            for (TreeItem p = item.parent; p && p !is _tree.items; p = p.parent)
                if (!p.expanded)
                    shown = p;
            _tree.selectItem(shown);
            _tree.makeItemVisible(shown);
        } else {
            _tree.clearSelection();
        }
    }

    /// fills the tree from the symbols, in source order or by name, keeping the collapsed items collapsed
    protected void fillTree() {
        _updating = true;
        scope (exit)
            _updating = false;
        _tree.clearAllItems();
        _byKey = null;
        void add(TreeItem parent, const(KeyedSymbol)[] symbols) {
            foreach (ref s; symbols) {
                TreeItem item = parent.newChild(s.key, s.symbol.label.toUTF32, outlineIcon(s.symbol.kind));
                _byKey[s.key] = s.symbol.withoutChildren;
                add(item, s.children);
            }
        }
        add(_tree.items, _sortButton.checked ? sortedKeyed(_keyed) : _keyed);
        _tree.items.expandAll();
        if (auto collapsed = _file in _collapsed)
            foreach (key, _; *collapsed)
                if (TreeItem item = _tree.findItemById(key))
                    item.collapse();
        if (_caretLine >= 0)
            selectAt(_caretLine, _caretColumn);
    }

    protected void onSelection(TreeItems source, TreeItem item, bool activated) {
        if (_updating || !item)
            return;
        if (auto s = item.id in _byKey)
            if (gotoSymbol)
                gotoSymbol(item.id, *s, activated);
    }

    /// the symbol of an item key in the outline shown, or null
    const(OutlineSymbol)* symbolOf(string key) {
        return key in _byKey;
    }

    protected void onExpandedChange(TreeItems source, TreeItem item) {
        if (_updating || !item || !_file.length)
            return;
        if (item.expanded) {
            if (auto collapsed = _file in _collapsed)
                (*collapsed).remove(item.id);
        } else {
            _collapsed[_file][item.id] = true;
        }
    }

    override protected bool onCloseButtonClick(Widget source) {
        hide();
        return true;
    }

    /// hides the panel
    void hide() {
        visibility = Visibility.Gone;
        parent.layout(parent.pos);
        if (onVisibilityChange)
            onVisibilityChange(false);
    }

    /// shows the panel if it is hidden, and gives it the focus
    void activate() {
        if (visibility == Visibility.Gone) {
            visibility = Visibility.Visible;
            parent.layout(parent.pos);
            if (onVisibilityChange)
                onVisibilityChange(true);
        }
        _tree.setFocus();
    }
}

unittest {
    auto f1 = OutlineSymbol("f", OutlineKind.function_, "()", 2, 9, 3);
    auto f2 = OutlineSymbol("f", OutlineKind.function_, "()", 4, 9, 5);
    auto fi = OutlineSymbol("f", OutlineKind.function_, "(int x)", 6, 9, 7);
    auto b = OutlineSymbol("Bar", OutlineKind.class_, null, 1, 6, 8, [f1, f2, fi]);
    auto a = OutlineSymbol("alpha", OutlineKind.variable, " : int", 9, 4, 9);
    KeyedSymbol[] keyed = keyedSymbols([b, a]);
    assert(keyed[0].key == "Bar" && keyed[1].key == "alpha : int");
    // overloads with the same label are numbered
    assert(keyed[0].children[0].key == "Bar/f()" && keyed[0].children[1].key == "Bar/f()#2"
        && keyed[0].children[2].key == "Bar/f(int x)");
    KeyedSymbol[] sorted = sortedKeyed(keyed);
    assert(sorted[0].symbol.name == "alpha" && sorted[1].symbol.name == "Bar");
    assert(sorted[1].children[0].symbol.line == 2 && sorted[1].children[2].symbol.line == 6);
    assert(keyAtPath(keyed, [0, 1]) == "Bar/f()#2" && keyAtPath(keyed, [1]) == "alpha : int");
    assert(keyAtPath(keyed, [2]) is null && keyAtPath(keyed, null) is null);
}
