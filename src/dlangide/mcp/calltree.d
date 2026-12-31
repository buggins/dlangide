/// The tool `call_tree` of the MCP server (#807): the callers of a function and their callers, as the Call Tree tab (#757) shows them
/// step by step
module dlangide.mcp.calltree;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.mcp.symbols : countText, McpSymbolTools, placeJson, withSkipped;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.dcdreferences;
import dlangide.tools.d.symbollookup : SymbolLookup;
import dlangui.core.events : CustomEventTarget;
import std.json;

private enum int DEFAULT_DEPTH = 2;
private enum int MAX_DEPTH = 10;
/// each search reads all files of the workspace
private enum size_t MAX_SEARCHES = 50;
private enum size_t MAX_CALLERS = 200;
/// in addition to these; common names have many
private enum size_t MAX_UNRESOLVED = 50;

private enum string INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"},
        "line": {"type": "integer", "minimum": 1, "description": "A line of the file with the function's name, from 1"},
        "name": {"type": "string", "description": "The name as it is in that line; if the line has several symbols with it, with the names before the dot: bar.size"},
        "depth": {"type": "integer", "minimum": 1, "maximum": 10, "description": "1: only the callers; 2: also their callers, and so on. 2 if it is missing"}
    },
    "required": ["file", "line", "name"],
    "additionalProperties": false
}`;

private enum string SCHEMA = `{
    "type": "object",
    "properties": {
        "definition": {"type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "column": {"type": "integer", "description": "From 1, in characters"},
                "text": {"type": "string", "description": "The text of the line"}
            },
            "required": ["file", "line", "column", "text"]
        },
        "callers": {"type": "array", "description": "First those of the function that was asked for, then their callers, and so on; last the unresolved ones", "items": {
            "type": "object",
            "properties": {
                "id": {"type": "integer", "description": "From 1"},
                "calls": {"type": "integer", "description": "The id of what it calls; 0: the function that was asked for"},
                "function": {"type": "string", "description": "With its class: Shape.area; missing for a use outside of functions"},
                "file": {"type": "string"},
                "lines": {"type": "array", "items": {"type": "integer"}, "description": "Where it calls it or uses its name, from 1"},
                "text": {"type": "string", "description": "The text of the first of these lines"},
                "resolved": {"type": "boolean", "description": "False: only the name is the same; it can be another function. Such callers are listed only for the function that was asked for, at most 50"},
                "unresolvedCount": {"type": "integer", "description": "How many uses of its own name aren't listed, as their declaration isn't known; find_references shows them. Missing if there are none"},
                "callers": {"type": "string", "enum": ["listed", "none", "repeated", "not searched", "unknown"],
                    "description": "Its own callers: in this list; none were found; it is in this list before, see sameAs; not searched because of depth, the size of the list, or as it isn't resolved; can't be found: constructors, destructors, unit tests, uses outside of functions, a property's setter before its getter"},
                "sameAs": {"type": "integer", "description": "The id of the same function; 0: the one that was asked for, so it is recursive"}
            },
            "required": ["id", "calls", "file", "lines", "text", "resolved", "callers"]
        }},
        "truncated": {"type": "boolean", "description": "True: there are more resolved callers than fit into the list, or than are searched in one call"},
        "unresolvedCount": {"type": "integer", "description": "All uses of the function's name whose declaration isn't known"},
        "skippedFiles": {"type": "array", "items": {"type": "string"}, "description": "Files that couldn't be read"},
        "skippedFolders": {"type": "array", "items": {"type": "string"}, "description": "Not searched: folders outside of the projects that were added after the workspace was opened. The user has to open it again first"}
    },
    "required": ["definition", "callers", "truncated", "unresolvedCount", "skippedFiles"]
}`;

/// what is known about the callers of a caller; the values are those in the answer
private enum CallersState : string {
    listed = "listed",
    none = "none",
    repeated = "repeated",
    notSearched = "not searched",
    unknown = "unknown",
}

/// a function that calls another one, or a use outside of functions
private struct Caller {
    /// the index of the called one in `CallerList.callers` + 1; 0: the root
    size_t calls;
    string functionName;
    string fileName;
    /// 0-based
    int[] lines;
    string text;
    bool resolved;
    CallersState state;
    /// if repeated; as `calls`
    size_t sameAs;
    ReferenceTarget target;
    int depth;
    /// the unresolved uses of its name: not listed, as common names have too many
    size_t unresolvedCount;
}

/// the callers found so far, and which one is searched next: level by level, each function once
private struct CallerList {
    Caller[] callers;
    /// there are more resolved ones
    bool truncated;
    /// uses of the root's name; `addUnresolved` lists them at the end, so that they take no place from the others
    SymbolReference[] unresolved;
    private int _maxDepth;
    private size_t _searches;
    /// as `Caller.calls`
    private size_t _next;
    /// the functions that are searched, or will be
    private size_t[string] _known;

    this(ReferenceTarget root, int maxDepth) {
        _maxDepth = maxDepth;
        _known[keyOf(root)] = 0;
        _searches = 1;
    }

    /// `id`: what the references use, as `Caller.calls`; all of its references
    void add(size_t id, SymbolReference[] references) {
        import std.algorithm : any, filter;
        import std.array : array;
        foreach (r; references)
            if (r.isDeclaration && r.resolved)
                addOverload(id, r);
        auto unresolvedOnes = references.filter!(r => !r.resolved && !r.isDeclaration).array;
        if (id)
            callers[id - 1].unresolvedCount = unresolvedOnes.length;
        else
            unresolved = unresolvedOnes;
        immutable size_t before = callers.length;
        if (!addRows(id, references.filter!(r => r.resolved && !r.isDeclaration).array, MAX_CALLERS))
            truncated = true;
        if (id)
            // DCD leaves out void overloads that come before others: their uses are found for the other ones, and not even their
            // own declaration for them
            callers[id - 1].state = callers.length > before ? CallersState.listed
                : references.any!(r => r.isDeclaration && r.resolved) ? CallersState.none : CallersState.unknown;
    }

    /// when `next` has nothing more
    void addUnresolved() {
        addRows(0, unresolved, callers.length + MAX_UNRESOLVED);
    }

    /// a search finds the uses of all overloads: they are one function
    private void addOverload(size_t id, const SymbolReference declaration) {
        string key = keyOf(ReferenceTarget(null, declaration.fileName, declaration.offset));
        auto known = key in _known;
        if (!known)
            _known[key] = id;
        else if (*known > id && callers[*known - 1].state == CallersState.notSearched) {
            callers[*known - 1].state = CallersState.repeated;
            callers[*known - 1].sameAs = id;
            *known = id;
        }
    }

    /// one row for each function; false if there are more than fit into `maxLength` rows
    private bool addRows(size_t id, SymbolReference[] references, size_t maxLength) {
        import std.conv : to;
        size_t[string] rows;
        bool all = true;
        foreach (r; references) {
            immutable bool followable = r.callerOffset != size_t.max;
            string key = fileKey(r.fileName) ~ (followable ? ":" ~ r.callerOffset.to!string
                : r.enclosingFunction.length ? ":" ~ r.enclosingFunction : "@" ~ r.offset.to!string);
            if (auto row = key in rows) {
                if (callers[*row].lines[$ - 1] != r.line)
                    callers[*row].lines ~= r.line;
                continue;
            }
            if (callers.length >= maxLength) {
                all = false;
                continue;
            }
            rows[key] = callers.length;
            Caller c = {calls: id, functionName: r.enclosingFunction, fileName: r.fileName, lines: [r.line], text: r.lineText,
                resolved: r.resolved, state: followable ? CallersState.notSearched : CallersState.unknown,
                depth: id ? callers[id - 1].depth + 1 : 1};
            if (followable) {
                c.target = ReferenceTarget(r.callerName, r.fileName, r.callerOffset, r.enclosingFunction);
                if (auto same = keyOf(c.target) in _known) {
                    c.state = CallersState.repeated;
                    c.sameAs = *same;
                } else if (r.resolved)
                    _known[keyOf(c.target)] = callers.length + 1;
            }
            callers ~= c;
        }
        return all;
    }

    /// the next caller whose own callers are to be searched, as `Caller.calls`; 0 if there is none
    size_t next() {
        while (_next < callers.length) {
            immutable size_t id = ++_next;
            const c = &callers[id - 1];
            if (c.state != CallersState.notSearched || c.depth >= _maxDepth)
                continue;
            if (_searches >= MAX_SEARCHES || callers.length >= MAX_CALLERS) {
                truncated = true;
                return 0;
            }
            _searches++;
            return id;
        }
        return 0;
    }

    private static string keyOf(const ReferenceTarget target) {
        import std.conv : to;
        return fileKey(target.fileName) ~ ":" ~ target.offset.to!string;
    }
}

/// true if the declaration of `name` is still at `offset` of `text`: the searches of a call take seconds, and each one uses the places
/// that another one found
private bool isStillAt(string text, string name, size_t offset) {
    import std.algorithm : startsWith;
    import std.ascii : isAlphaNum;
    static bool isNameChar(char c) {
        return isAlphaNum(c) || c == '_' || c >= 0x80;
    }
    immutable size_t end = offset + name.length;
    return end <= text.length && text[offset .. $].startsWith(name) && !(offset && isNameChar(text[offset - 1]))
        && !(end < text.length && isNameChar(text[end]));
}

/// used in the UI thread
final class McpCallTreeTool {
    private McpHost _host;
    private CustomEventTarget _uiThread;
    private McpSymbolTools _symbols;

    this(McpHost host, CustomEventTarget uiThread, McpSymbolTools symbols) {
        _host = host;
        _uiThread = uiThread;
        _symbols = symbols;
    }

    @property McpTool tool() {
        McpTool res = {name: "call_tree", title: "Call tree",
            description: "The functions that call a function, those that call them, and so on, in the D files of the workspace and its"
                ~ " libraries, but not in files that a library's dub.json names one by one: what a change can affect. By meaning, not only by name; uses of the name without a call count, too. A call"
                ~ " through a base class or interface is found for the method there, not for the one that overrides it. In templates and"
                ~ " mixins, calls can be unresolved or missing. Files are read as they are saved.",
            inputSchema: INPUT_SCHEMA, outputSchema: SCHEMA, access: McpAccess.read, run: &run};
        return res;
    }

    private void run(McpCall call) {
        int depth = DEFAULT_DEPTH;
        if (JSONValue* d = "depth" in call.arguments) {
            if (d.type != JSONType.integer || d.integer < 1 || d.integer > MAX_DEPTH) {
                call.fail("depth must be a number from 1 to 10");
                return;
            }
            depth = cast(int)d.integer;
        }
        _symbols.lookup(call, false, (SymbolLookup found, McpSources sources) {
            auto search = new Search(call, found, sources, depth);
            search.start(0, found.target);
        });
    }

    /// the searches of one call, one after the other
    private final class Search {
        private McpCall _call;
        private SymbolLookup _root;
        private McpSources _sources;
        private CallerList _list;
        private bool[string] _skipped;

        this(McpCall call, SymbolLookup root, McpSources sources, int depth) {
            _call = call;
            _root = root;
            _sources = sources;
            _list = CallerList(root.target, depth);
        }

        /// `id`: as `Caller.calls`
        void start(size_t id, ReferenceTarget target) {
            SymbolReference[] references;
            FindReferencesCallbacks callbacks;
            callbacks.onTarget = (bool ok, ReferenceTarget t, int line) {
                if (!ok)
                    _call.fail("The file with the declaration can't be read: " ~ target.fileName);
            };
            callbacks.onProgress = (SymbolReference[] some, size_t done, size_t total) {
                references ~= some;
                _call.progress("Callers of " ~ (target.qualifiedName.length ? target.qualifiedName : target.name) ~ ": " ~ countText(done, total));
            };
            callbacks.onSkipped = (string fileName) { _skipped[validText(fileName)] = true; };
            callbacks.onFinished = () {
                if (_call.done)
                    return;
                if (!isUnchanged(id, target)) {
                    _call.fail(target.fileName ~ " was changed during the search. Try it again");
                    return;
                }
                _list.add(id, references);
                if (size_t next = _list.next()) {
                    start(next, _list.callers[next - 1].target);
                    return;
                }
                _list.addUnresolved();
                _call.succeed(withSkipped(resultJson(_root, _list, _skipped.keys), _sources));
            };
            McpSymbolTools.start(_call, _host.mcpDcd.findReferencesTo(_uiThread, _sources.importPaths, target, _sources.files, callbacks));
        }

        /// the declaration is where the search looked for it
        private bool isUnchanged(size_t id, ReferenceTarget target) {
            import std.file : read;
            string text;
            try {
                text = withoutByteOrderMark(cast(string)read(target.fileName));
            } catch (Exception e) {
                return false; // deleted
            }
            if (id)
                return isStillAt(text, target.name, target.offset);
            // the root can be declared by another name: import a : name = other
            if (target.offset > text.length)
                return false;
            int line, column;
            LineIndex index = LineIndex(text);
            index.position(target.offset, line, column);
            return line == _root.line && column == _root.column && index.lineText(line) == _root.lineText;
        }
    }
}

private JSONValue resultJson(SymbolLookup root, const ref CallerList list, string[] skipped) {
    import std.algorithm : map, sort;
    import std.array : array;
    JSONValue[] callers;
    foreach (i, ref c; list.callers) {
        JSONValue j = ["id": JSONValue(cast(long)i + 1), "calls": JSONValue(cast(long)c.calls), "file": JSONValue(validText(c.fileName)),
            "lines": JSONValue(c.lines.map!(line => line + 1).array), "text": JSONValue(validText(c.text)),
            "resolved": JSONValue(c.resolved), "callers": JSONValue(cast(string)c.state)];
        if (c.functionName.length)
            j["function"] = JSONValue(validText(c.functionName));
        if (c.state == CallersState.repeated)
            j["sameAs"] = JSONValue(cast(long)c.sameAs);
        if (c.unresolvedCount)
            j["unresolvedCount"] = JSONValue(cast(long)c.unresolvedCount);
        callers ~= j;
    }
    sort(skipped);
    return JSONValue(["definition": placeJson(root.target.fileName, root.line, root.column, root.lineText), "callers": JSONValue(callers),
        "truncated": JSONValue(list.truncated), "unresolvedCount": JSONValue(cast(long)list.unresolved.length), "skippedFiles": JSONValue(skipped)]);
}

unittest {
    McpTool tool = new McpCallTreeTool(null, null, null).tool; // the schemas are JSON
    assert(parseJSON(tool.inputSchema)["properties"]["depth"]["maximum"].integer == MAX_DEPTH && parseJSON(tool.outputSchema)["type"].str == "object");

    // a use by the function `name`, declared at `callerOffset`
    static SymbolReference use(string name, size_t callerOffset, int line, bool resolved = true) {
        SymbolReference r = {fileName: "/p/a.d", offset: line * 10, line: line, lineText: "f();", enclosingFunction: name,
            callerName: name, callerOffset: callerOffset, resolved: resolved};
        return r;
    }
    static SymbolReference declared(size_t offset) {
        SymbolReference d = {fileName: "/p/a.d", offset: offset, isDeclaration: true, resolved: true};
        return d;
    }
    ReferenceTarget root = {name: "root", fileName: "/p/a.d", offset: 1};
    SymbolReference outside = {fileName: "/p/a.d", offset: 7, line: 90, resolved: true};
    auto list = CallerList(root, 3);
    list.add(0, [declared(1), use("x", 400, 1, false), use("a", 100, 5), use("a", 100, 5), use("a", 100, 6), use("root", 1, 7), use("b", 200, 8),
        use("S.this", size_t.max, 9), outside]);
    assert(list.callers.length == 5 && list.callers[0].lines == [5, 6] && list.unresolved.length == 1);
    assert(list.callers[1].state == CallersState.repeated && list.callers[1].sameAs == 0);
    assert(list.callers[3].state == CallersState.unknown && list.callers[4].state == CallersState.unknown);
    assert(list.next() == 1);
    list.add(1, [use("b", 200, 20), use("c", 300, 21)]); // b is there, but not searched yet
    assert(list.callers[0].state == CallersState.listed && list.callers[5].sameAs == 3 && list.callers[6].calls == 1);
    assert(list.next() == 3);
    list.add(3, [declared(200), use("y", 600, 22, false)]);
    assert(list.callers[2].state == CallersState.none && list.callers[2].unresolvedCount == 1 && list.callers.length == 7);
    assert(list.next() == 7);
    list.add(7, [use("d", 500, 30)]);
    assert(list.next() == 0 && !list.truncated && list.callers[7].state == CallersState.notSearched && list.callers[7].depth == 3);
    list.addUnresolved();
    assert(list.callers.length == 9 && list.callers[8].functionName == "x" && !list.callers[8].resolved && list.callers[8].calls == 0);
    JSONValue r = resultJson(SymbolLookup.init, list, ["b", "a"]);
    assert(r["callers"][0]["lines"][1].integer == 7 && r["callers"][0]["callers"].str == "listed" && !("sameAs" in r["callers"][0]) && !("unresolvedCount" in r["callers"][0]));
    assert(r["callers"][2]["unresolvedCount"].integer == 1 && r["unresolvedCount"].integer == 1);
    assert(r["callers"][1]["sameAs"].integer == 0 && !("function" in r["callers"][4]) && r["callers"][7]["callers"].str == "not searched");
    assert(r["callers"][7]["id"].integer == 8 && r["callers"][7]["calls"].integer == 7 && r["skippedFiles"][0].str == "a");

    // overloads are one function: of the root, and of a caller
    list = CallerList(root, 3);
    list.add(0, [declared(1), declared(50), use("root", 50, 5), use("a", 100, 6), use("a", 120, 7)]);
    assert(list.callers[0].state == CallersState.repeated && list.callers[0].sameAs == 0 && list.next() == 2);
    list.add(2, [declared(100), declared(120), use("b", 200, 8)]);
    assert(list.callers[2].state == CallersState.repeated && list.callers[2].sameAs == 2 && list.next() == 4);

    assert(isStillAt("int run() {}", "run", 4) && isStillAt("int run", "run", 4) && !isStillAt("int runs() {}", "run", 4));
    assert(!isStillAt("int trun() {}", "run", 5) && !isStillAt("int run() {}", "run", 3) && !isStillAt("int", "run", 9));

    // the limits
    SymbolReference[] many;
    foreach (i; 0 .. MAX_CALLERS + 1)
        many ~= use("f", 1000 + i, cast(int)i);
    list = CallerList(root, 3);
    list.add(0, many);
    assert(list.callers.length == MAX_CALLERS && list.truncated && list.next() == 0);
    list = CallerList(root, 3);
    list.add(0, many[0 .. MAX_SEARCHES]);
    foreach (i; 1 .. MAX_SEARCHES) {
        assert(list.next() == i && !list.truncated);
        list.add(i, null);
    }
    assert(list.next() == 0 && list.truncated);
    list = CallerList(root, 1);
    list.add(0, many[0 .. 3]);
    assert(list.next() == 0 && !list.truncated);
    foreach (ref m; many) // take no place from the resolved ones
        m.resolved = false;
    list = CallerList(root, 3);
    list.add(0, many ~ use("a", 100, 5));
    assert(list.callers.length == 1 && list.next() == 1);
    list.add(1, null);
    assert(list.next() == 0 && list.callers[0].state == CallersState.unknown);
    list.addUnresolved();
    assert(list.callers.length == 1 + MAX_UNRESOLVED && !list.truncated && list.unresolved.length == many.length);
}
