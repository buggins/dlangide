/// The actions and their keyboard shortcuts as the settings page edits them (#817); no widgets here
module dlangide.ui.shortcutmodel;

import dlangui.core.events;
import dlangui.core.i18n;
import dlangui.core.settings : Setting;
import dlangui.widgets.appframe : NO_SHORTCUT;
import dlangui.widgets.editors : STD_EDITOR_ACTIONS, EditorActions;
import dlangui.widgets.menu : MenuItem, MenuItemType;
import dlangide.ui.commands;

/// Where the keys of an action count
enum ShortcutScope {
    /// in the whole window: menus and editors
    window,
    /// only while the Workspace Explorer has the focus: it gets the key first, so an action of the window can have the
    /// same one (F2: Rename there, Rename symbol in an editor)
    workspaceExplorer,
}

/// Whether a key can be the shortcut of an action
enum ShortcutCheck {
    ok,
    /// typing, moving or deleting in an editor or switching the tabs needs it, or it has no name to save it with
    notAllowed,
}

/// An action with its shortcuts
class ShortcutEntry {
    /// action id
    const int id;
    /// action name, the key in `shortcuts.json`
    const string name;
    /// text for the user
    const dstring label;
    /// ditto, of the group
    const dstring group;
    /// where the shortcuts count
    const ShortcutScope where;
    /// the action's own shortcuts
    const Accelerator[] defaults;
    private Accelerator[] _keys;
    private Accelerator[] _saved; // as they were when the model was made, or applied last

    private this(const Action a, dstring group, dstring label, ShortcutScope where) {
        id = a.id;
        name = actionIdToName(a.id);
        this.label = label;
        this.group = group;
        this.where = where;
        defaults = a.defaultAccelerators.dup;
        _keys = a.accelerators.dup;
        _saved = a.accelerators.dup;
    }

    /// the shortcuts, changed or not
    @property const(Accelerator)[] keys() const { return _keys; }
    /// true if they are the action's own ones
    @property bool isDefault() const { return _keys == defaults; }
    /// true if they were changed in this model
    @property bool changed() const { return _keys != _saved; }
}

/// The text of a menu item without its access key mark and "..."
dstring plainLabel(dstring label) {
    import std.array : replace;
    import std.string : chomp, strip;
    return label.replace("&"d, ""d).chomp("..."d).strip;
}

/// true for keys that only change others, and lock keys
bool isModifierKey(uint keyCode) {
    // X11 keys without a KeyCode: AltGr (ISO_Level3_Shift) and its like, Super, Meta, Mode_switch
    if ((keyCode >= 0x1FE01 && keyCode <= 0x1FE13) || (keyCode >= 0x1FFE1 && keyCode <= 0x1FFEE) || keyCode == 0x1FF7E)
        return true;
    switch (keyCode) {
        case KeyCode.SHIFT, KeyCode.LSHIFT, KeyCode.RSHIFT, KeyCode.CONTROL, KeyCode.LCONTROL, KeyCode.RCONTROL,
                KeyCode.ALT, KeyCode.LALT, KeyCode.RALT, KeyCode.LWIN, KeyCode.RWIN, KeyCode.CAPS,
                KeyCode.NUMLOCK, KeyCode.SCROLL:
            return true;
        default:
            return false;
    }
}

/// key flags without the difference of left and right keys: a shortcut works with both
uint plainKeyFlags(uint flags) {
    return flags & (KeyFlag.Control | KeyFlag.Shift | KeyFlag.Alt | KeyFlag.Menu);
}

private bool sameStep(uint keyCode1, uint flags1, uint keyCode2, uint flags2) {
    return keyCode1 == keyCode2 && (matchKeyFlags(flags1, flags2) || matchKeyFlags(flags2, flags1));
}

/// true if both are pressed with the same keys
bool sameShortcut(const Accelerator a, const Accelerator b) {
    return a.hasSecondStep == b.hasSecondStep && sameStep(a.keyCode, a.keyFlags, b.keyCode, b.keyFlags)
        && (!a.hasSecondStep || sameStep(a.secondKeyCode, a.secondKeyFlags, b.secondKeyCode, b.secondKeyFlags));
}

/// true if one is only the first key of the other: Ctrl+K never runs next to Ctrl+K Ctrl+C
bool hidesShortcut(const Accelerator a, const Accelerator b) {
    return a.hasSecondStep != b.hasSecondStep && sameStep(a.keyCode, a.keyFlags, b.keyCode, b.keyFlags);
}

/// true if an editor needs the key for typing, moving or deleting, or the tabs of the documents for switching: they get
/// it before the menu, so it can't be (the first key of) a shortcut
private bool isEditingKey(uint keyCode, uint flags, ShortcutScope where) {
    version (OSX)
        enum uint editorFlags = KeyFlag.Control | KeyFlag.Menu; // dlangui adds a Cmd variant to each Ctrl shortcut
    else
        enum uint editorFlags = KeyFlag.Control;
    if (where == ShortcutScope.window && (flags & editorFlags) && !(flags & (KeyFlag.Alt | KeyFlag.Menu) & ~editorFlags)) {
        switch (keyCode) {
            case KeyCode.LEFT, KeyCode.RIGHT, KeyCode.UP, KeyCode.DOWN, KeyCode.HOME, KeyCode.END, KeyCode.PAGEUP,
                    KeyCode.PAGEDOWN, KeyCode.TAB:
                return true;
            case KeyCode.BACK, KeyCode.DEL:
                return !(flags & KeyFlag.Shift);
            default:
                break;
        }
    }
    if (flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Menu))
        return false;
    switch (keyCode) {
        case KeyCode.ESCAPE, KeyCode.LEFT, KeyCode.RIGHT, KeyCode.UP, KeyCode.DOWN, KeyCode.HOME, KeyCode.END,
                KeyCode.PAGEUP, KeyCode.PAGEDOWN:
            return true;
        case KeyCode.BACK:
            return where == ShortcutScope.window;
        case KeyCode.DEL: // Shift+Del is Cut
            return where == ShortcutScope.window && !(flags & KeyFlag.Shift);
        case KeyCode.SPACE, KeyCode.ADD, KeyCode.SUB, KeyCode.MUL, KeyCode.DIV:
            return true;
        default:
            break;
    }
    if ((keyCode >= KeyCode.KEY_0 && keyCode <= KeyCode.KEY_9) || (keyCode >= KeyCode.KEY_A && keyCode <= KeyCode.KEY_Z)
            || (keyCode >= KeyCode.NUM_0 && keyCode <= KeyCode.NUM_9))
        return true;
    // the other keys with a character: their names are the characters, or they have none (from SDL and X11)
    return keyCode == KeyCode.DECIMAL || (keyCode & 0xFFFF_0000) == 0x1_0000 || keyName(keyCode).length == 1;
}

/// Checks whether `key` can be a shortcut of an action
ShortcutCheck checkShortcut(const Accelerator key, ShortcutScope where) {
    if (!key.keyCode || isModifierKey(key.keyCode) || isEditingKey(key.keyCode, key.keyFlags, where))
        return ShortcutCheck.notAllowed;
    if (key.hasSecondStep && (isModifierKey(key.secondKeyCode) || key.secondKeyCode == KeyCode.ESCAPE))
        return ShortcutCheck.notAllowed;
    Accelerator saved;
    return saved.parse(key.toString) && saved == key ? ShortcutCheck.ok : ShortcutCheck.notAllowed;
}

/// Records the keys pressed for a shortcut; a key is taken when it is released, so that nobody else gets its release
struct ShortcutRecorder {
    /// two keys, one after the other
    bool twoSteps;
    /// the keys so far
    Accelerator keys;
    private uint _down; // the key held now
    private bool _escape; // it is Esc alone
    private bool _done;
    private bool _cancelled;

    /// all keys were pressed and released
    @property bool done() const { return _done; }
    /// Esc was pressed and released
    @property bool cancelled() const { return _cancelled; }
    /// Processes a key event
    void onKey(KeyAction action, uint keyCode, uint flags) {
        if (_done || _cancelled || !keyCode || isModifierKey(keyCode))
            return;
        if (action == KeyAction.KeyDown) {
            if (_down) // held: repeats; or a second key together with the first
                return;
            _down = keyCode;
            _escape = keyCode == KeyCode.ESCAPE && !plainKeyFlags(flags);
            if (_escape)
                return;
            if (!keys.keyCode)
                keys = Accelerator(keyCode, plainKeyFlags(flags));
            else
                keys = Accelerator(keys.keyCode, keys.keyFlags, keyCode, plainKeyFlags(flags));
        } else if (action == KeyAction.KeyUp && keyCode == _down) {
            _down = 0;
            if (_escape)
                _cancelled = true;
            else
                _done = !twoSteps || keys.hasSecondStep;
        }
    }
}

/// The actions of the IDE with their shortcuts. Changes are kept here until `apply()`
class ShortcutModel {
    private ShortcutEntry[] _entries;

    /// the actions, those of a group one after the other
    @property inout(ShortcutEntry)[] entries() inout { return _entries; }

    /// true if a shortcut was changed
    @property bool changed() const {
        foreach (e; _entries) {
            if (e.changed)
                return true;
        }
        return false;
    }

    /// Adds an action, once per scope; without a name or text (submenus with other items) it is left out
    void add(const Action a, dstring group, dstring label, ShortcutScope where = ShortcutScope.window) {
        if (!actionIdToName(a.id) || !label.length || find(a.id))
            return;
        _entries ~= new ShortcutEntry(a, group, label, where);
    }

    /// the entry of an action, null if it isn't listed
    inout(ShortcutEntry) find(int actionId) inout {
        foreach (e; _entries) {
            if (e.id == actionId)
                return e;
        }
        return null;
    }

    /// The entries whose text, group or shortcut contains `filter`, regardless of the case; all if it is empty
    ShortcutEntry[] filtered(dstring filter) {
        import std.algorithm.searching : canFind;
        import std.string : strip;
        import std.uni : toLower;
        immutable dstring text = filter.strip.toLower;
        if (!text.length)
            return _entries.dup;
        ShortcutEntry[] res;
        foreach (e; _entries) {
            bool found = e.label.toLower.canFind(text) || e.group.toLower.canFind(text);
            foreach (key; e._keys)
                found = found || key.label.toLower.canFind(text);
            if (found)
                res ~= e;
        }
        return res;
    }

    /// The other actions that `key` can't be used next to, as a shortcut of `entry`: they have it too, or one of the
    /// two is only the first key of the other
    ShortcutEntry[] conflicts(const ShortcutEntry entry, const Accelerator key) {
        ShortcutEntry[] res;
        foreach (e; _entries) {
            if (e is entry)
                continue;
            foreach (other; e._keys) {
                if (isConflict(entry, e, key, other)) {
                    res ~= e;
                    break;
                }
            }
        }
        return res;
    }

    private static bool isConflict(const ShortcutEntry a, const ShortcutEntry b, const Accelerator keyA, const Accelerator keyB) {
        // the first key waits for the second one in any scope
        return hidesShortcut(keyA, keyB) || (a.where == b.where && sameShortcut(keyA, keyB));
    }

    /// Sets the shortcut number `index` of `entry`, or adds one if there are fewer; other actions lose those that
    /// conflict with it
    void set(ShortcutEntry entry, size_t index, const Accelerator key) {
        import std.algorithm.mutation : remove;
        foreach (e; _entries) {
            if (e !is entry)
                e._keys = e._keys.dup.remove!(other => isConflict(entry, e, key, other));
        }
        Accelerator[] keys;
        foreach (i, old; entry._keys) {
            if (i == index)
                keys ~= key;
            else if (!sameShortcut(old, key) && !hidesShortcut(old, key))
                keys ~= old;
        }
        if (index >= entry._keys.length)
            keys ~= key;
        entry._keys = keys;
    }

    /// Removes the shortcut number `index` of `entry`
    void remove(ShortcutEntry entry, size_t index) {
        if (index < entry._keys.length)
            entry._keys = entry._keys[0 .. index] ~ entry._keys[index + 1 .. $];
    }

    /// the other actions that `reset()` of `entry` takes shortcuts from
    ShortcutEntry[] resetConflicts(const ShortcutEntry entry) {
        import std.algorithm.searching : canFind;
        ShortcutEntry[] res;
        foreach (key; entry.defaults) {
            foreach (e; conflicts(entry, key)) {
                if (!res.canFind!(other => other is e))
                    res ~= e;
            }
        }
        return res;
    }

    /// Gives `entry` its own shortcuts back; other actions lose those that conflict with them
    void reset(ShortcutEntry entry) {
        entry._keys = null;
        foreach (i, key; entry.defaults)
            set(entry, i, key);
        entry._keys = entry.defaults.dup; // also if they conflict with each other
    }

    /// Gives all actions their own shortcuts back
    void resetAll() {
        foreach (e; _entries)
            e._keys = e.defaults.dup;
    }

    /// Makes the changes work and writes them to `settings` (`shortcuts.json`); what the model doesn't list stays.
    /// Menus and open editors follow. The model has no changes afterwards
    void apply(Setting settings) {
        foreach (e; _entries) {
            if (!e.changed)
                continue;
            // the defaults are set too, as at the start: else further shortcuts that dlangui's editors have for the same
            // action would work again, e.g. Ctrl+Shift+V for Paste
            if (e._keys.length || e.defaults.length)
                setActionAccelerators(e.id, e._keys.dup);
            else
                resetActionAccelerators(e.id);
            if (e._keys.length)
                writeShortcuts(settings, e.name, e._keys);
            else if (e.defaults.length)
                settings[e.name] = NO_SHORTCUT;
            else
                settings.remove(e.name);
            e._saved = e._keys.dup;
        }
    }
}

/// Adds the actions of the main menu, grouped as there; the submenus `skipped` have items that aren't actions of their own
private void addMenu(ShortcutModel model, MenuItem menu, dstring group) {
    foreach (i; 0 .. menu.subitemCount) {
        MenuItem item = menu.subitem(i);
        if (item.type == MenuItemType.Separator)
            continue;
        const Action a = item.action;
        switch (a.id) {
            // lists of files and configurations
            case IDEActions.FileOpenRecent, IDEActions.FileReopenClosed, IDEActions.BuildSetConfiguration,
                    IDEActions.ProjectSetConfiguration:
                continue;
            default:
                break;
        }
        if (item.subitemCount)
            addMenu(model, item, group.length ? group : plainLabel(item.label.value));
        else
            model.add(a, group, plainLabel(item.label.value));
    }
}

/// The actions of the main menu, the editor and the Workspace Explorer with their current shortcuts
ShortcutModel createShortcutModel(MenuItem mainMenu) {
    import std.conv : to;
    auto model = new ShortcutModel();
    addMenu(model, mainMenu, null);
    immutable dstring tabs = UIString.fromId("SHORTCUTS_GROUP_TABS"c).value;
    foreach (i, a; ACTION_WINDOW_SELECT_TABS) {
        model.add(a, tabs, i + 1 < ACTION_WINDOW_SELECT_TABS.length
            ? UIString.fromId("SHORTCUTS_SELECT_TAB"c).value ~ " "d ~ to!dstring(i + 1)
            : UIString.fromId("SHORTCUTS_SELECT_LAST_TAB"c).value);
    }
    immutable dstring editor = UIString.fromId("OPTION_TEXT_EDITORS"c).value;
    foreach (a; STD_EDITOR_ACTIONS) {
        string id = editorActionLabelId(a.id);
        model.add(a, editor, id ? UIString.fromId(id).value : plainLabel(a.label));
    }
    immutable dstring explorer = UIString.fromId("PANEL_WORKSPACE_EXPLORER"c).value;
    foreach (a; WORKSPACE_EXPLORER_ACTIONS)
        model.add(a, explorer, plainLabel(a.label), ShortcutScope.workspaceExplorer);
    return model;
}

/// message ids for editor actions that dlangui has no text for; null for the others
private string editorActionLabelId(int actionId) {
    switch (actionId) {
        case EditorActions.InsertNewLine: return "SHORTCUTS_INSERT_NEW_LINE";
        case EditorActions.PrependNewLine: return "SHORTCUTS_PREPEND_NEW_LINE";
        case EditorActions.AppendNewLine: return "SHORTCUTS_APPEND_NEW_LINE";
        case EditorActions.DeleteLine: return "SHORTCUTS_DELETE_LINE";
        case EditorActions.ToggleReplaceMode: return "SHORTCUTS_TOGGLE_REPLACE_MODE";
        case EditorActions.SelectAll: return "SHORTCUTS_SELECT_ALL";
        default: return null;
    }
}

version (unittest) {
    /// actions with the ids of existing ones, for the tests below
    private ShortcutModel testModel() {
        auto model = new ShortcutModel();
        enum ctrl = KeyFlag.Control;
        // addAccelerator(): the constructor adds a second one with Cmd on macOS
        auto open = (new Action(IDEActions.FileOpen, "o"d)).addAccelerator(KeyCode.KEY_O, ctrl);
        auto save = (new Action(IDEActions.FileSave, "s"d)).addAccelerator(KeyCode.KEY_S, ctrl).addAccelerator(KeyCode.F2, 0);
        auto stop = new Action(IDEActions.DebugStop, "x"d);
        auto rename = new Action(IDEActions.ProjectFolderRenameItem, "r"d, null, KeyCode.F2, 0);
        model.add(open, "File"d, "Open file"d);
        model.add(save, "File"d, "Save file"d);
        model.add(stop, "Debug"d, "Stop"d);
        model.add(rename, "Explorer"d, "Rename"d, ShortcutScope.workspaceExplorer);
        model.add(new Action(1, "submenu"d), "File"d, "Without a name"d);
        model.add(save, "Edit"d, "Save again"d);
        return model;
    }
}

/// Conflicts, setting, removing and defaults
unittest {
    enum ctrl = KeyFlag.Control;
    immutable ctrlK = Accelerator(KeyCode.KEY_K, ctrl);
    immutable ctrlKC = Accelerator(KeyCode.KEY_K, ctrl, KeyCode.KEY_C, ctrl);
    immutable ctrlKR = Accelerator(KeyCode.KEY_K, ctrl, KeyCode.KEY_R, 0);
    immutable f2 = Accelerator(KeyCode.F2, 0);
    auto model = testModel();
    assert(model.entries.length == 4 && !model.changed);
    auto open = model.find(IDEActions.FileOpen), save = model.find(IDEActions.FileSave);
    auto stop = model.find(IDEActions.DebugStop), rename = model.find(IDEActions.ProjectFolderRenameItem);

    // the Workspace Explorer has its own F2
    assert(model.conflicts(rename, f2) == [] && model.conflicts(open, f2) == [save]);
    model.set(stop, 0, f2);
    assert(stop.keys == [f2] && save.keys.length == 1 && rename.keys == [f2] && model.changed && !save.isDefault);
    // back to the defaults: takes F2 from Stop again
    assert(model.resetConflicts(save) == [stop]);
    model.reset(save);
    assert(save.isDefault && save.keys.length == 2 && !stop.keys.length && !model.changed);

    // the first key of two hides the shortcut with only that one, in any scope
    model.set(stop, 0, ctrlKC);
    assert(model.conflicts(open, ctrlK) == [stop] && model.conflicts(rename, ctrlK) == [stop]);
    assert(model.conflicts(open, ctrlKR) == [] && model.conflicts(open, ctrlKC) == [stop]);
    model.set(open, 0, ctrlK);
    assert(open.keys == [ctrlK] && !stop.keys.length);
    // also within one action, and the same one twice
    model.set(open, 1, ctrlKC);
    assert(open.keys == [ctrlKC]);
    model.set(open, 5, ctrlKR);
    model.set(open, 1, ctrlKC);
    assert(open.keys == [ctrlKC]);
    // the left Ctrl key is a Ctrl key
    assert(model.conflicts(save, Accelerator(KeyCode.KEY_K, KeyFlag.LControl, KeyCode.KEY_C, ctrl)) == [open]);

    model.remove(open, 3);
    assert(open.keys.length == 1);
    model.remove(open, 0);
    assert(!open.keys.length && open.changed);
    model.resetAll();
    assert(!model.changed);
}

/// The filter: text, group, shortcut
unittest {
    auto model = testModel();
    size_t found(dstring filter) { return model.filtered(filter).length; }
    assert(found(""d) == 4 && found(" "d) == 4 && found("FILE"d) == 2 && found("ren"d) == 1 && found("xyz"d) == 0);
    version (OSX) {} else
        assert(found("ctrl+o"d) == 1 && found("f2"d) == 2);
}

/// Changes work and are saved, and read again (#817)
unittest {
    scope (exit) {
        foreach (id; [IDEActions.FileOpen, IDEActions.FileSave, IDEActions.DebugStop, IDEActions.ProjectFolderRenameItem])
            resetActionAccelerators(id);
    }
    immutable f4 = Accelerator(KeyCode.F4, 0), f6 = Accelerator(KeyCode.F6, 0);
    auto settings = new Setting();
    settings["Plugin.Action"] = "F1";
    settings["IDEActions.FileSave"] = "Ctrl+S";
    auto model = testModel();
    auto open = model.find(IDEActions.FileOpen), stop = model.find(IDEActions.DebugStop);
    model.set(open, 0, f4);
    model.set(stop, 0, f6);
    model.set(stop, 1, Accelerator(KeyCode.KEY_K, KeyFlag.Control, KeyCode.KEY_X, 0));
    model.remove(model.find(IDEActions.ProjectFolderRenameItem), 0);
    assert(!hasActionAccelerators(IDEActions.FileOpen), "nothing changes before apply()");
    model.apply(settings);
    assert(!model.changed && findActionAccelerators(IDEActions.FileOpen) == [f4]);
    assert(settings["IDEActions.FileOpen"].str == "F4" && settings["IDEActions.DebugStop"].strArray == ["F6", "Ctrl+K X"]);
    assert(settings["IDEActions.ProjectFolderRenameItem"].str == NO_SHORTCUT);
    assert(hasActionAccelerators(IDEActions.ProjectFolderRenameItem));
    // others stay as they were
    assert(settings["Plugin.Action"].str == "F1" && settings["IDEActions.FileSave"].str == "Ctrl+S");

    // a new model has the changed ones, and the defaults
    model = testModel();
    open = model.find(IDEActions.FileOpen);
    assert(open.keys == [f4] && !open.isDefault && !model.changed);
    model.resetAll();
    model.apply(settings);
    // the defaults are set, as at the start; without defaults there is nothing to set
    assert(findActionAccelerators(IDEActions.FileOpen) == [Accelerator(KeyCode.KEY_O, KeyFlag.Control)]);
    assert(findActionAccelerators(IDEActions.ProjectFolderRenameItem) == [Accelerator(KeyCode.F2, 0)]);
    assert(!hasActionAccelerators(IDEActions.DebugStop));
    assert(!settings["IDEActions.DebugStop"] && settings["IDEActions.ProjectFolderRenameItem"].str == "F2");
}

/// A chosen shortcut that was a default once isn't dropped at the next start (#731, #817)
unittest {
    auto settings = new Setting();
    writeShortcuts(settings, "IDEActions.DebugStart", [Accelerator(KeyCode.F5, 0)]);
    auto loaded = new Setting();
    loaded.parseJSON(settings.toJSON);
    updateShortcutSettings(loaded, null);
    assert(loaded["IDEActions.DebugStart"] && loaded["IDEActions.DebugStart"].strArray == ["F5"]);
}

/// Keys that can be shortcuts
unittest {
    bool ok(uint keyCode, uint flags, ShortcutScope where = ShortcutScope.window) {
        return checkShortcut(Accelerator(keyCode, flags), where) == ShortcutCheck.ok;
    }
    enum ctrl = KeyFlag.Control, shift = KeyFlag.Shift, alt = KeyFlag.Alt;
    // the defaults
    assert(ok(KeyCode.F5, 0) && ok(KeyCode.KEY_C, ctrl) && ok(KeyCode.DEL, shift) && ok(KeyCode.LEFT, alt)
        && ok(KeyCode.TAB, 0) && ok(KeyCode.RETURN, shift) && ok(KeyCode.INS, 0) && ok(KeyCode.SPACE, ctrl));
    // typing and moving
    assert(!ok(KeyCode.KEY_G, 0) && !ok(KeyCode.KEY_G, shift) && !ok(KeyCode.KEY_1, 0) && !ok(KeyCode.SPACE, 0)
        && !ok(KeyCode.KEY_COMMA, shift) && !ok(KeyCode.NUM_5, 0) && !ok(KeyCode.LEFT, 0) && !ok(KeyCode.END, shift)
        && !ok(KeyCode.ESCAPE, 0) && !ok(KeyCode.BACK, 0) && !ok(0x1_0444, shift));
    assert(!ok(KeyCode.DEL, 0) && ok(KeyCode.DEL, 0, ShortcutScope.workspaceExplorer));
    assert(!ok(0, ctrl) && !ok(KeyCode.LCONTROL, ctrl));
    // the editors' own keys with Ctrl, and Ctrl+Tab; the Workspace Explorer doesn't need them
    foreach (keyCode; [KeyCode.LEFT, KeyCode.UP, KeyCode.HOME, KeyCode.PAGEDOWN, KeyCode.TAB]) {
        assert(!ok(keyCode, ctrl) && !ok(keyCode, ctrl | shift) && ok(keyCode, ctrl | alt));
        assert(ok(keyCode, ctrl, ShortcutScope.workspaceExplorer));
    }
    assert(!ok(KeyCode.BACK, ctrl) && !ok(KeyCode.DEL, ctrl) && ok(KeyCode.DEL, ctrl | shift));
    // the second key can be any but Esc, which ends the waiting
    bool ok2(uint keyCode) {
        return checkShortcut(Accelerator(KeyCode.KEY_K, ctrl, keyCode, 0), ShortcutScope.window) == ShortcutCheck.ok;
    }
    assert(ok2(KeyCode.KEY_X) && ok2(KeyCode.LEFT) && !ok2(KeyCode.ESCAPE) && !ok2(KeyCode.LSHIFT));
}

/// Recording
unittest {
    enum ctrl = KeyFlag.Control;
    static void press(ref ShortcutRecorder r, uint keyCode, uint flags) {
        r.onKey(KeyAction.KeyDown, keyCode, flags);
        r.onKey(KeyAction.KeyDown, keyCode, flags); // held
        assert(!r.done && !r.cancelled);
        r.onKey(KeyAction.KeyUp, keyCode, flags);
    }
    ShortcutRecorder r;
    r.onKey(KeyAction.KeyUp, KeyCode.RETURN, 0); // the key that started it
    r.onKey(KeyAction.KeyDown, KeyCode.LCONTROL, KeyFlag.LControl);
    assert(!r.done && !r.keys.keyCode);
    press(r, KeyCode.KEY_K, KeyFlag.LControl);
    assert(r.done && r.keys == Accelerator(KeyCode.KEY_K, ctrl));

    r = ShortcutRecorder(true);
    press(r, KeyCode.KEY_K, ctrl);
    assert(!r.done);
    press(r, KeyCode.KEY_K, 0);
    assert(r.done && r.keys == Accelerator(KeyCode.KEY_K, ctrl, KeyCode.KEY_K, 0));

    r = ShortcutRecorder(true);
    press(r, KeyCode.KEY_K, ctrl);
    press(r, KeyCode.ESCAPE, 0);
    assert(r.cancelled && !r.done);
    r = ShortcutRecorder();
    press(r, KeyCode.ESCAPE, KeyFlag.Alt);
    assert(r.done && !r.cancelled);
}
