/// The preference that says what an AI agent can do (#807), `mcp/allow` in settings.json
module dlangide.workspace.mcpallow;

import dlangide.mcp.server : McpAccess, readMcpAccess;
import dlangui.core.filewatch : FileState;
import dlangui.core.settings : Setting;

/// The preference in the settings `root`: "build" if there is none, "read" if it's something else than a text
string mcpAllowValue(Setting root) {
    if (!root.isObject)
        return "read";
    Setting mcp = root["mcp"];
    if (!mcp)
        return "build";
    if (!mcp.isObject)
        return "read";
    Setting allow = mcp["allow"];
    return !allow ? "build" : allow.isString ? allow.str : "read";
}

/// The preference as it is in a settings file now: another IDE can change it at any time
struct McpAllowFile {
    private string _filename;
    /// the file when `_value` was read
    private FileState _state;
    /// null: nothing was read yet
    private string _value;

    /// `known`: what the file said before, null if that isn't known
    this(string filename, string known = null) {
        _filename = filename;
        _value = known;
    }

    /// as mcpAllowValue()
    string value() {
        FileState state = FileState.read(_filename, true); // with the content's checksum
        if (!state.exists) {
            // Windows: also for a moment while the file is replaced. What it said last counts
            if (_value)
                return _value;
            return state.unknown ? "read" : "build";
        }
        if (_value && _state.exists && _state.sameAs(state))
            return _value;
        if (!state.hasChecksum) // being replaced, or not readable: tried again the next time
            return _value ? _value : "read";
        auto root = new Setting();
        _value = root.load(_filename) ? mcpAllowValue(root) : "read"; // load() logs what is wrong with the file
        _state = state;
        return _value;
    }

    /// a value that this version doesn't know allows only reading
    McpAccess access() {
        McpAccess res;
        return readMcpAccess(value, res) ? res : McpAccess.read;
    }
}

unittest {
    import std.conv : to;
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    string dir = buildPath(tempDir, "dlangide-allow-" ~ randomUUID.to!string);
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string fn = buildPath(dir, "settings.json");
    auto file = McpAllowFile(fn);
    assert(file.access == McpAccess.build);
    foreach (text; [`{}`, `{"mcp": {}}`, `{"mcp": {"allow": "build"}}`]) {
        write(fn, text);
        assert(McpAllowFile(fn).access == McpAccess.build, text);
    }
    assert(file.access == McpAccess.build);
    foreach (text; [`{"mcp": {"allow": "read"}}`, `{"mcp": {"allow": "later"}}`, `{"mcp": "build"}`, `{"mcp": null}`, `{"mcp": ["build"]}`,
            `{"mcp": {"allow": ["build"]}}`, `{"mcp": {"allow": null}}`, `{"mcp": {"allow": true}}`, `{"mcp": {"allow": ""}}`, `[]`, `{ broken`, ``]) {
        write(fn, text);
        assert(McpAllowFile(fn).access == McpAccess.read, text);
    }
    // the same object notices each change; without the file, the last one counts
    write(fn, `{"mcp": {"allow": "read"}}`);
    assert(file.access == McpAccess.read);
    write(fn, `{"mcp": {"allow": "build"}}`);
    assert(file.access == McpAccess.build);
    assert(file.access == McpAccess.build); // not changed
    write(fn, `{"mcp": {"allow": "edit"}}`);
    assert(file.access == McpAccess.edit);
    write(fn, `{"mcp": {"allow": "later"}}`);
    assert(file.access == McpAccess.read && file.value == "later");
    remove(fn);
    assert(file.access == McpAccess.read && McpAllowFile(fn).access == McpAccess.build);
    file = McpAllowFile(fn, "read");
    assert(file.access == McpAccess.read);
    write(fn, `{"mcp": {"allow": "build"}}`);
    assert(file.access == McpAccess.build);
}
