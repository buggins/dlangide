/// Sets of keyboard shortcuts as in other IDEs, for the settings page (#818); applied by `ShortcutModel.applyPreset()`
module dlangide.ui.shortcutpresets;

import dlangui.core.logger;

/// The shortcuts of an action in a preset
struct ShortcutPresetItem {
    /// action name
    string action;
    /// as in `shortcuts.json`; empty: none
    string[] keys;
}

/// A set of shortcuts: only those that differ from the default
struct ShortcutPreset {
    /// for the user
    string name;
    /// sorted by action name
    ShortcutPresetItem[] items;
}

/**
    Reads a preset: `{ "name": "...", "shortcuts": { "IDEActions.GotoLine": "Ctrl+L", ... } }`, with the values of
    `shortcuts.json`: a text, an array of texts, or "none" (in any case; an empty text is the same).

    Params:
        text = the file
        defaultName = the name if the file has none

    Throws: `Exception` if it isn't such a file
*/
ShortcutPreset parseShortcutPreset(string text, string defaultName) {
    import dlangui.widgets.appframe : NO_SHORTCUT;
    import std.algorithm.iteration : filter, map;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.json : JSONType, JSONValue, parseJSON;
    import std.string : chompPrefix, strip;
    import std.uni : sicmp;
    immutable JSONValue root = parseJSON(text.chompPrefix("\uFEFF"));
    ShortcutPreset res;
    const name = "name" in root;
    res.name = name && name.str.length ? name.str : defaultName;
    foreach (action, value; root["shortcuts"].object) {
        string[] keys = value.type == JSONType.array ? value.array.map!(v => v.str).array : [value.str];
        res.items ~= ShortcutPresetItem(action, keys.map!(key => key.strip).filter!(key => key.length && sicmp(key, NO_SHORTCUT) != 0).array);
    }
    res.items.sort!((a, b) => a.action < b.action);
    return res;
}

private enum string[] PRESET_FILES = () {
    import std.string : splitLines;
    return import("shortcut_presets.list").splitLines;
}();

/// The presets of DlangIDE: the files in `views/shortcut_presets.list`
ShortcutPreset[] builtInShortcutPresets() {
    ShortcutPreset[] res;
    static foreach (file; PRESET_FILES)
        res ~= parseShortcutPreset(import(file), file);
    return res;
}

/// The user's presets: the `*.json` files in `dir`, which may not exist. Those that can't be read are left out
ShortcutPreset[] userShortcutPresets(string dir) {
    import std.algorithm.sorting : sort;
    import std.file : dirEntries, exists, isDir, readText, SpanMode;
    import std.path : baseName, stripExtension;
    ShortcutPreset[] res;
    string[] files;
    try {
        if (!dir.exists || !dir.isDir)
            return null;
        foreach (e; dirEntries(dir, "*.json", SpanMode.shallow))
            files ~= e.name;
    } catch (Exception e) { // the page works without them
        Log.w("Cannot read the folder of shortcut presets ", dir, ": ", e.msg);
    }
    foreach (file; files.sort) {
        try {
            res ~= parseShortcutPreset(readText(file), file.baseName.stripExtension);
        } catch (Exception e) { // not a preset: the others still work
            Log.w("Cannot read the shortcut preset ", file, ": ", e.msg);
        }
    }
    return res;
}

unittest {
    import std.exception : assertThrown;
    auto preset = parseShortcutPreset(`{"name": "My", "shortcuts": {"B": ["F1", "F2 F3"], "A": "Ctrl+K", "C": "none", "D": " None", "E": ["", "F4 "]}}`, "file");
    assert(preset.name == "My");
    assert(preset.items == [ShortcutPresetItem("A", ["Ctrl+K"]), ShortcutPresetItem("B", ["F1", "F2 F3"]), ShortcutPresetItem("C", null),
        ShortcutPresetItem("D", null), ShortcutPresetItem("E", ["F4"])]);
    assert(parseShortcutPreset("\uFEFF" ~ `{"shortcuts": {}}`, "file") == ShortcutPreset("file", null));
    foreach (text; ["", "[]", "{}", `{"shortcuts": 1}`, `{"shortcuts": {"A": 1}}`, `{"name": 1, "shortcuts": {}}`])
        assertThrown!Exception(parseShortcutPreset(text, "file"), text);
}

/// the user's folder
unittest {
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    immutable dir = buildPath(tempDir, "dlangide-presets-" ~ randomUUID.toString);
    assert(userShortcutPresets(dir) == []);
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    write(buildPath(dir, "b.json"), `{"shortcuts": {"A": "F1"}}`);
    write(buildPath(dir, "a.json"), `{"name": "First", "shortcuts": {}}`);
    write(buildPath(dir, "broken.json"), "{");
    write(buildPath(dir, "latin.json"), cast(ubyte[])[0x7B, 0xE4, 0x7D]);
    write(buildPath(dir, "readme.txt"), `{"shortcuts": {}}`);
    assert(userShortcutPresets(dir) == [ShortcutPreset("First", null), ShortcutPreset("b", [ShortcutPresetItem("A", ["F1"])])]);
}
