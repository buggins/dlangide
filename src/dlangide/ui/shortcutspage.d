/// Settings > Keyboard shortcuts (#817)
module dlangide.ui.shortcutspage;

import dlangui;
import dlangui.core.settings : Setting;
import dlangui.dialogs.settingsdialog : SettingsPage;
import dlangui.widgets.grid : GridWidgetBase;
import dlangui.widgets.treegrid;
import dlangide.ui.shortcutmodel;
import dlangide.ui.shortcutpresets;

/// the page of the settings dialog; the changes are in `model` until the dialog's result is applied
class ShortcutsPage : SettingsPage {
    private ShortcutModel _model;
    private string _presetDir;

    /// `presetDir`: the folder of the user's presets
    this(string id, UIString label, ShortcutModel model, string presetDir) {
        super(id, label);
        _model = model;
        _presetDir = presetDir;
    }

    override Widget createWidget(Setting settings) {
        return new ShortcutsWidget(_id, _label, _model, builtInShortcutPresets() ~ userShortcutPresets(_presetDir));
    }
}

/// Shows the keys while they are pressed for a shortcut. It has the focus only while it records
private class ShortcutKeyField : TextWidget {
    /// all keys were pressed
    void delegate(Accelerator key) recorded;
    /// recording ended without a shortcut
    void delegate() cancelled;

    private ShortcutRecorder _recorder;
    private bool _recording;
    private dstring _prompt;

    this(string id) {
        super(id, ""d);
        styleId = STYLE_EDIT_LINE;
        layoutWidth = FILL_PARENT;
    }

    /// `heldKey`: the key that starts it, still held; 0 if it isn't a key
    void start(bool twoSteps, dstring prompt, uint heldKey) {
        _recorder = ShortcutRecorder(twoSteps, heldKey);
        _prompt = prompt;
        text = prompt;
        focusable = true;
        _recording = true;
        setFocus();
    }

    private void stop() {
        _recording = false;
        focusable = false;
        text = ""d;
    }

    /// Ctrl+K, say, is for the field, not the first key of a shortcut of the IDE
    override bool handlesShortcutKey(uint keyCode, uint flags) {
        return _recording;
    }

    /// and its keys come as key events, also those that type a character (dlangui #1499)
    override @property bool recordsShortcut() {
        return _recording;
    }

    override bool onKeyEvent(KeyEvent event) {
        if (!_recording)
            return super.onKeyEvent(event);
        _recorder.onKey(event.action, event.keyCode, event.flags);
        if (_recorder.cancelled) {
            stop();
            cancelled();
        } else if (_recorder.done) {
            stop();
            recorded(_recorder.keys);
        } else if (_recorder.keys.keyCode) {
            text = _recorder.keys.label ~ (_recorder.twoSteps && !_recorder.keys.hasSecondStep ? " ..."d : ""d);
        }
        return true;
    }

    override protected void handleFocusChange(bool focused, bool receivedFocusFromKeyboard = false) {
        super.handleFocusChange(focused, receivedFocusFromKeyboard);
        if (!focused && _recording) // a click elsewhere
            stop();
    }
}

/// The content of the page: a filter, the actions with their shortcuts, and the buttons to change them
private class ShortcutsWidget : VerticalLayout {
    private ShortcutModel _model;
    private EditLine _filter;
    private TreeGridWidget _grid;
    private ShortcutKeyField _keys;
    private CheckBox _twoSteps;
    private TextWidget _message;
    private enum NO_MESSAGE = " "d; // keeps the line's height, so that nothing moves when a message appears
    private ShortcutEntry[string] _shown; // by tree item id
    private int _columns; // for shortcuts, one each
    private ComboBox _presetList; // the default, then `_presets`
    private ShortcutPreset[] _presets;
    private uint _gridKey; // the key held in the grid, 0 if it was the mouse last

    this(string id, UIString caption, ShortcutModel model, ShortcutPreset[] presets) {
        super(id);
        _model = model;
        _presets = presets;
        layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        auto title = new TextWidget(null, caption);
        title.styleId = STYLE_SETTINGS_PAGE_TITLE;
        title.layoutWidth = FILL_PARENT;
        addChild(title);

        auto presetRow = new HorizontalLayout();
        presetRow.layoutWidth = FILL_PARENT;
        presetRow.addChild(new TextWidget(null, UIString.fromId("SHORTCUTS_PRESET"c)));
        dstring[] names = [UIString.fromId("SHORTCUTS_DEFAULT"c).value];
        foreach (preset; presets)
            names ~= preset.name.toUTF32;
        _presetList = new ComboBox("shortcuts-preset", names);
        _presetList.selectedItemIndex = 0;
        _presetList.layoutWidth = FILL_PARENT;
        presetRow.addChild(_presetList);
        auto usePresetButton = new Button("shortcuts-use-preset", UIString.fromId("SHORTCUTS_USE_PRESET"c));
        usePresetButton.click = delegate(Widget source) {
            usePreset();
            return true;
        };
        presetRow.addChild(usePresetButton);
        addChild(presetRow);

        auto filterRow = new HorizontalLayout();
        filterRow.layoutWidth = FILL_PARENT;
        filterRow.addChild(new TextWidget(null, UIString.fromId("SHORTCUTS_FILTER"c)));
        _filter = new EditLine("shortcuts-filter");
        _filter.layoutWidth = FILL_PARENT;
        _filter.contentChange = delegate(EditableContent content) { fill(); };
        filterRow.addChild(_filter);
        addChild(filterRow);

        _grid = new TreeGridWidget("shortcuts-grid");
        _grid.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _grid.minHeight = makePointSize(150);
        _grid.minVisibleCols = 3;
        updateColumns();
        _grid.keyEvent = delegate(Widget source, KeyEvent event) {
            _gridKey = event.action == KeyAction.KeyDown ? event.keyCode : 0;
            return false;
        };
        _grid.mouseEvent = delegate(Widget source, MouseEvent event) {
            _gridKey = 0;
            return false;
        };
        _grid.cellActivated = delegate(GridWidgetBase source, int col, int row) { startRecording(false, _gridKey); };
        addChild(_grid);

        auto keysRow = new HorizontalLayout();
        keysRow.layoutWidth = FILL_PARENT;
        _keys = new ShortcutKeyField("shortcuts-keys");
        _keys.recorded = &onRecorded;
        _keys.cancelled = delegate() { _grid.setFocus(); };
        keysRow.addChild(_keys);
        _twoSteps = new CheckBox("shortcuts-two-steps", UIString.fromId("SHORTCUTS_TWO_KEYS"c));
        keysRow.addChild(_twoSteps);
        addChild(keysRow);

        auto buttons = new HorizontalLayout();
        void addButton(string id, string label, void delegate() clicked) {
            auto button = new Button(id, UIString.fromId(label));
            button.click = delegate(Widget source) {
                clicked();
                return true;
            };
            buttons.addChild(button);
        }
        addButton("shortcuts-change", "SHORTCUTS_CHANGE", { startRecording(false); });
        addButton("shortcuts-add", "SHORTCUTS_ADD", { startRecording(true); });
        addButton("shortcuts-remove", "SHORTCUTS_REMOVE", &removeSelected);
        addButton("shortcuts-default", "SHORTCUTS_DEFAULT", &resetSelected);
        addButton("shortcuts-default-all", "SHORTCUTS_DEFAULT_ALL", &resetAll);
        addChild(buttons);

        _message = new TextWidget("shortcuts-message", NO_MESSAGE);
        _message.layoutWidth = FILL_PARENT;
        addChild(_message);
        fill();
    }

    /// columns for all shortcuts of an action
    private void updateColumns() {
        int columns = 3;
        foreach (e; _model.entries) {
            if (e.keys.length > columns)
                columns = cast(int)e.keys.length;
        }
        if (columns <= _columns)
            return;
        _columns = columns;
        _grid.resize(1 + _columns, 0);
        _grid.setColTitle(0, UIString.fromId("SHORTCUTS_COL_ACTION"c));
        foreach (i; 0 .. _columns) {
            _grid.setColTitle(1 + i, UIString.fromId(i ? "SHORTCUTS_COL_OTHER"c : "SHORTCUTS_COL_SHORTCUT"c));
            _grid.setColWidth(1 + i, pointsToPixels(100));
        }
    }

    /// Only the page changes: the dialog saves it, or not. Asks first if shortcuts of the user get lost
    private void usePreset() {
        import std.array : replace;
        _message.text = NO_MESSAGE;
        immutable int index = _presetList.selectedItemIndex;
        if (!_model.customized) {
            usePreset(index);
            return;
        }
        immutable dstring name = index > 0 ? _presets[index - 1].name.toUTF32 : UIString.fromId("SHORTCUTS_DEFAULT"c).value;
        window.showMessageBox(UIString.fromId("OPTION_SHORTCUTS"c),
            UIString.fromRaw(UIString.fromId("SHORTCUTS_PRESET_QUESTION"c).value.replace("%s"d, name)),
            [ACTION_YES, ACTION_NO], 1, delegate bool(const Action result) {
                if (result.id == ACTION_YES.id)
                    usePreset(index);
                return true;
            });
    }

    private void usePreset(int index) {
        import std.array : join, replace;
        if (index <= 0) {
            _model.resetAll();
        } else {
            dstring[] skipped = _model.applyPreset(_presets[index - 1]);
            if (skipped.length)
                _message.text = UIString.fromId("SHORTCUTS_PRESET_SKIPPED"c).value.replace("%s"d, skipped.join(", "d));
        }
        updateColumns();
        fill();
    }

    /// the rows: the actions that the filter finds, by group; the selected action stays selected
    private void fill() {
        ShortcutEntry selected = selectedEntry();
        _grid.items.clear();
        _shown = null;
        TreeItem toSelect;
        TreeGridItem group;
        foreach (e; _model.filtered(_filter.text)) {
            if (!group || group.text != e.group) {
                group = new TreeGridItem("group:" ~ e.name, e.group);
                _grid.items.addChild(group);
            }
            auto item = new TreeGridItem(e.name, e.label);
            item.cells = cellsOf(e);
            group.addChild(item);
            _shown[e.name] = e;
            if (e is selected)
                toSelect = item;
        }
        if (toSelect)
            _grid.selectItem(toSelect);
    }

    private TreeGridCell[] cellsOf(const ShortcutEntry e) {
        auto cells = [TreeGridCell(""d)];
        foreach (key; e.keys)
            cells ~= TreeGridCell(key.label, e.isDefault ? GridCellFlag.None : GridCellFlag.Changed);
        return cells;
    }

    private void updateRows() {
        foreach (name, e; _shown) {
            if (auto item = cast(TreeGridItem)_grid.items.findItemById(name))
                item.cells = cellsOf(e);
        }
    }

    /// the action of the selected row; null for a group or without a selection
    private ShortcutEntry selectedEntry() {
        TreeItem item = _grid.items.selectedItem;
        auto entry = item ? item.id in _shown : null;
        return entry ? *entry : null;
    }

    /// the number of the selected shortcut; the first one if the action's cell is selected
    private size_t selectedIndex() {
        return _grid.col > 0 ? _grid.col - 1 : 0;
    }

    private ShortcutEntry _recordedEntry;
    private size_t _recordedIndex;

    private void startRecording(bool add, uint heldKey = 0) {
        _message.text = NO_MESSAGE;
        _recordedEntry = selectedEntry();
        if (!_recordedEntry) {
            _message.text = UIString.fromId("SHORTCUTS_SELECT_ACTION"c);
            return;
        }
        _recordedIndex = add ? _recordedEntry.keys.length : selectedIndex();
        if (_recordedIndex >= _columns) {
            _message.text = UIString.fromId("SHORTCUTS_NO_MORE"c);
            return;
        }
        _keys.start(_twoSteps.checked, UIString.fromId("SHORTCUTS_PRESS_KEYS"c).value, heldKey);
    }

    private void onRecorded(Accelerator key) {
        import std.array : replace;
        _grid.setFocus();
        ShortcutEntry entry = _recordedEntry;
        string problem;
        final switch (_model.check(entry, key)) {
            case ShortcutCheck.ok:
                break;
            case ShortcutCheck.notAllowed:
                problem = "SHORTCUTS_NOT_ALLOWED";
                break;
            case ShortcutCheck.menuKey:
                problem = "SHORTCUTS_MENU_KEY";
                break;
            case ShortcutCheck.typesCharacter:
                problem = "SHORTCUTS_TYPES_CHARACTER";
                break;
        }
        if (problem) {
            _message.text = UIString.fromId(problem).value.replace("%s"d, key.label);
            return;
        }
        immutable size_t index = _recordedIndex;
        confirmTaking(_model.conflicts(entry, key), key.label, {
            _model.set(entry, index, key);
            updateRows();
        });
    }

    /// asks whether the actions may lose their shortcuts, if there are any, and calls `change`
    private void confirmTaking(ShortcutEntry[] others, dstring key, void delegate() change) {
        import std.algorithm.iteration : map;
        import std.array : join, replace;
        if (!others.length) {
            change();
            return;
        }
        dstring names = others.map!(e => "\""d ~ e.label ~ "\" ("d ~ e.group ~ ")"d).join(", "d);
        dstring text = UIString.fromId("SHORTCUTS_CONFLICT"c).value.replace("%k"d, key).replace("%a"d, names);
        window.showMessageBox(UIString.fromId("OPTION_SHORTCUTS"c), UIString.fromRaw(text), [ACTION_YES, ACTION_NO], 1,
            delegate bool(const Action result) {
                if (result.id == ACTION_YES.id)
                    change();
                return true;
            });
    }

    private void removeSelected() {
        _message.text = NO_MESSAGE;
        if (ShortcutEntry entry = selectedEntry()) {
            _model.remove(entry, selectedIndex());
            updateRows();
        } else {
            _message.text = UIString.fromId("SHORTCUTS_SELECT_ACTION"c);
        }
    }

    private void resetSelected() {
        import std.algorithm.iteration : map;
        import std.array : join;
        _message.text = NO_MESSAGE;
        ShortcutEntry entry = selectedEntry();
        if (!entry) {
            _message.text = UIString.fromId("SHORTCUTS_SELECT_ACTION"c);
            return;
        }
        confirmTaking(_model.resetConflicts(entry), entry.defaults.map!(key => key.label).join(", "d), {
            _model.reset(entry);
            updateRows();
        });
    }

    private void resetAll() {
        _message.text = NO_MESSAGE;
        window.showMessageBox(UIString.fromId("OPTION_SHORTCUTS"c), UIString.fromId("SHORTCUTS_DEFAULT_ALL_QUESTION"c),
            [ACTION_YES, ACTION_NO], 1, delegate bool(const Action result) {
                if (result.id == ACTION_YES.id) {
                    _model.resetAll();
                    updateRows();
                }
                return true;
            });
    }
}
