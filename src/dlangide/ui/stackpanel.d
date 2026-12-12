module dlangide.ui.stackpanel;

import dlangui;

import std.string : format;
import ddebug.common.debugger;

interface StackFrameSelectedHandler {
    void onStackFrameSelected(ulong threadId, int frame);
}

class StackPanel : DockWindow, OnItemSelectedHandler, CellActivatedHandler {

    Signal!StackFrameSelectedHandler stackFrameSelected;

    this(string id) {
        super(id);
        _caption.text = UIString.fromId("PANEL_STACK"c);
    }

    override protected Widget createBodyWidget() {
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        VerticalLayout root = new VerticalLayout();
        root.layoutWidth = FILL_PARENT;
        root.layoutHeight = FILL_PARENT;
        _comboBox = new ComboBox("threadComboBox", ["Thread1"d]);
        _comboBox.layoutWidth = FILL_PARENT;
        _comboBox.selectedItemIndex = 0;
        _comboBox.itemClick = this;
        _grid = new StringGridWidget("stackGrid");
        _grid.cellActivated = this;
        _grid.resize(2, 0);
        _grid.showColHeaders = true;
        _grid.showRowHeaders = false;
        _grid.layoutHeight = FILL_PARENT;
        _grid.layoutWidth = FILL_PARENT;
        _grid.setColTitle(0, UIString.fromId("STACK_COL_FUNCTION"c));
        _grid.setColTitle(1, UIString.fromId("STACK_COL_ADDRESS"c));
        _grid.layoutWidth = FILL_PARENT;
        _grid.layoutHeight = FILL_PARENT;
        root.addChild(_comboBox);
        root.addChild(_grid);
        return root;
    }

    StringGridWidget _grid;
    ComboBox _comboBox;
    DebugThreadList _debugInfo;
    DebugThread _selectedThread;
    ulong _currentThreadId;
    int _currentThreadIndex;
    int _currentFrame;
    /// true while updateDebugInfo() fills the thread combo box: its item selection is not a user's choice (#500)
    private bool _updatingThreads;
    void updateDebugInfo(DebugThreadList data, ulong currentThreadId, int currentFrame) {
        import std.path;
        _updatingThreads = true;
        scope(exit) _updatingThreads = false;
        _debugInfo = data;
        if (currentThreadId == 0)
            currentThreadId = data.currentThreadId;
        _currentThreadId = currentThreadId;
        _currentThreadIndex = -1;
        _currentFrame = 0;
        _selectedThread = null;
        if (_debugInfo) {
            _comboBox.enabled = true;
            dstring[] threadNames;
            for (int i = 0; i < _debugInfo.length; i++) {
                threadNames ~= _debugInfo[i].displayName.toUTF32;
                if (_debugInfo[i].id == _currentThreadId) {
                    _currentThreadIndex = i;
                    _selectedThread = _debugInfo[i];
                    if (currentFrame >= 0 && currentFrame < _selectedThread.length) // (#640)
                        _currentFrame = currentFrame;
                }
            }
            _comboBox.items = threadNames;
            if (_currentThreadIndex >= 0 && _selectedThread.length > 0) {
                _comboBox.selectedItemIndex = _currentThreadIndex;
                _grid.resize(2, _selectedThread.length);
                for (int i = 0; i < _selectedThread.length; i++) {
                    if (_selectedThread[i].func)
                        _grid.setCellText(0, i, UIString.fromRaw(_selectedThread[i].func.toUTF32));
                    else if (_selectedThread[i].from)
                        _grid.setCellText(0, i, UIString.fromRaw(baseName(_selectedThread[i].from.toUTF32)));
                    else
                        _grid.setCellText(0, i, UIString.fromRaw(_selectedThread[i].file.toUTF32));
                    _grid.setCellText(1, i, UIString.fromRaw(_selectedThread[i].formattedAddress.toUTF32));
                }
                selectFrameRow(_grid, _currentFrame); // the frame shown (#673)
            } else {
                _grid.resize(2, 1);
                _grid.setCellText(0, 0, UIString.fromId("STACK_NO_INFO"c));
                _grid.setCellText(1, 0, UIString.fromRaw(""d));
            }
        } else {
            _comboBox.enabled = false;
        }
    }

    void onCellActivated(GridWidgetBase source, int col, int row) {
        if (_debugInfo && _selectedThread && row < _selectedThread.length) {
            if (stackFrameSelected.assigned)
                stackFrameSelected(_currentThreadId, row);
        }
    }

    bool onItemSelected(Widget source, int itemIndex) {
        // assigning the combo box items selects item 0, which would switch to the first thread
        if (_updatingThreads)
            return true;
        if (_debugInfo && itemIndex < _debugInfo.length && _currentThreadId != _debugInfo[itemIndex].id) {
            // the row is selected when the thread's context arrives (#673)
            if (stackFrameSelected.assigned)
                stackFrameSelected(_debugInfo[itemIndex].id, 0);
        }
        return true;
    }

    protected void onPopupMenuItem(MenuItem item) {
        if (item.action)
            handleAction(item.action);
    }

    /// override to handle specific actions
    override bool handleAction(const Action a) {
        return super.handleAction(a);
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone) {
            return;
        }
        super.layout(rc);
        _grid.autoFitColumnWidth(2);
        int w = _grid.clientRect.width - _grid.colWidth(2);
        if (w < _grid.clientRect.width * 2 / 3)
            w = _grid.clientRect.width * 2 / 3;
        _grid.setColWidth(1, w);
        _grid.layout(_grid.pos);
    }
}


/// selects the row of frame `index` in the Stack panel's grid, without a notification (#673)
void selectFrameRow(GridWidgetBase grid, int index) {
    if (grid.row == index && grid.col == 0) {
        // selectCell() of the current cell clears the selection and keeps the position (as clicking the selected
        // row or Up on the top row do): selected here
        if (Point(0, index) !in grid.selection) {
            grid.selection.insert(Point(0, index));
            grid.invalidate();
        }
        return;
    }
    // positions with the header row and column; no scrolling before the grid is laid out (it would scroll against
    // an empty visible area)
    grid.selectCell(grid.headerCols, grid.headerRows + index, !grid.clientRect.empty, null, false);
}

// the row of the frame shown is selected (#673), also again and after the stack got shorter (the panel itself can't be
// created here: its combo box measures text, and there is no font manager)
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    auto grid = new StringGridWidget("stackGrid");
    scope(exit) destroy(grid);
    grid.showRowHeaders = false;
    grid.resize(2, 4);
    selectFrameRow(grid, 2);
    assert(grid.row == 2 && grid.col == 0 && Point(0, 2) in grid.selection);
    selectFrameRow(grid, 2); // the same row again: still selected
    assert(Point(0, 2) in grid.selection);
    // the selection cleared at the same position (dlangui's selectCell() of the current cell, e.g. clicking the
    // selected row): selected again
    grid.selection.clear();
    selectFrameRow(grid, 2);
    assert(Point(0, 2) in grid.selection);
    grid.resize(2, 2); // a shorter stack: the frame shown is the top one (frameOrTop)
    selectFrameRow(grid, 0);
    assert(grid.row == 0 && Point(0, 0) in grid.selection);
}
