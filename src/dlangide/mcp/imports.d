/// The tools `add_import` and `sort_imports` of the MCP server (#854): they change D files of the workspace's projects
module dlangide.mcp.imports;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.mcp.symbols : countText, isLinkElsewhere, OUTSIDE, stringArgument, withSkipped;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.importedit;
import dlangide.tools.d.importsearch;
import dlangui.core.events : CustomEventTarget;
import std.json;

private enum string ADD_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of a project of the workspace"},
        "name": {"type": "string", "description": "The name that isn't known in the file, without what it is declared in: strip, SysTime"},
        "module": {"type": "string", "description": "The module to import, if several offer the name"},
        "selective": {"type": "boolean", "description": "True: import only this name (import std.string : strip)"}
    },
    "required": ["file", "name"],
    "additionalProperties": false
}`;

private enum string ADD_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string"},
        "changed": {"type": "boolean", "description": "False: the file imports the name already"},
        "module": {"type": "string", "description": "The imported module that offers the name"},
        "line": {"type": "integer", "description": "The changed or new line, from 1; missing without a change"},
        "text": {"type": "string", "description": "The text of that line now"}` ~ SKIPPED ~ `
    },
    "required": ["file", "changed", "module"]
}`;

private enum string SKIPPED = `,
        "skippedFolders": {"type": "array", "items": {"type": "string"}, "description": "Not searched: folders outside of the projects that were added after the workspace was opened. The user has to open it again first"}`;

private enum string SORT_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of a project of the workspace"}
    },
    "required": ["file"],
    "additionalProperties": false
}`;

private enum string SORT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string"},
        "changed": {"type": "boolean", "description": "False: they were sorted already"},
        "firstLine": {"type": "integer", "description": "The first line that changed, from 1; missing without a change"},
        "lastLine": {"type": "integer", "description": "The last line of the last sorted block"}
    },
    "required": ["file", "changed"]
}`;

/// used in the UI thread
final class McpImportTools {
    private McpHost _host;
    private CustomEventTarget _uiThread;

    this(McpHost host, CustomEventTarget uiThread) {
        _host = host;
        _uiThread = uiThread;
    }

    @property McpTool[] tools() {
        McpTool add = {name: "add_import", title: "Add a missing import",
            description: "Finds the module that offers a name, in the project of the file, its libraries and the standard library, and adds"
                ~ " its import at the right place among the imports of the file. If several modules offer the name, nothing is changed"
                ~ " and they are listed. The file is read and saved on the disk. The first call can take some seconds.",
            inputSchema: ADD_INPUT_SCHEMA, outputSchema: ADD_SCHEMA, access: McpAccess.edit, run: &addImport};
        McpTool sort = {name: "sort_imports", title: "Sort imports",
            description: "Sorts the imports at the start of a D file by the modules' names. Groups with an empty line between them stay"
                ~ " apart, and comments directly above an import move with it. The file is read and saved on the disk.",
            inputSchema: SORT_INPUT_SCHEMA, outputSchema: SORT_SCHEMA, access: McpAccess.edit, run: &sortImports};
        return [add, sort];
    }

    private void addImport(McpCall call) {
        import dlangide.tools.d.renamesymbol : isIdentifierName;
        string name = stringArgument(call, "name");
        if (!name)
            return;
        if (!isIdentifierName(name)) {
            call.fail("name must be a single name, e.g. strip, not std.string.strip or s.strip");
            return;
        }
        string moduleName;
        if ("module" in call.arguments) {
            moduleName = stringArgument(call, "module");
            if (!moduleName)
                return;
        }
        bool selective;
        if (JSONValue* s = "selective" in call.arguments) {
            if (s.type != JSONType.true_ && s.type != JSONType.false_) {
                call.fail("selective must be true or false");
                return;
            }
            selective = s.type == JSONType.true_;
        }
        McpSources sources;
        string file = editableFile(call, sources);
        if (!file)
            return;
        string[] folders = sources.folders;
        FindImportCallbacks callbacks = {isAllowed: (string f) => !isLinkElsewhere(f, folders)};
        callbacks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
        callbacks.onFound = (ImportCandidates found, ImportSearch search) {
            // the user can have changed what is allowed, or opened another workspace since the search began
            McpSources now;
            string error;
            if (call.refused)
                return;
            if (_host.mcpEditableFile(file, now, error) != file) {
                call.fail(error ? error : "Not changed: the workspace has changed meanwhile");
                return;
            }
            error = chooseModule(name, moduleName, found, search);
            if (error) {
                import std.array : join;
                call.fail(error ~ (sources.skippedFolders.length ? ". Not searched: " ~ sources.skippedFolders.join(", ") ~ OUTSIDE : ""));
                return;
            }
            JSONValue res = ["file": JSONValue(validText(file)), "module": JSONValue(moduleName), "changed": JSONValue(false)];
            ImportEdit edit;
            if (found.importedFrom != moduleName
                    && !change(call, file, (string text) => .addImport(text, moduleName, name, selective), edit))
                return;
            if (edit.text) {
                res["changed"] = JSONValue(true);
                res["line"] = JSONValue(edit.line + 1);
                res["text"] = JSONValue(lineOf(edit));
            }
            call.succeed(withSkipped(res, sources));
        };
        DCDTask task = _host.mcpDcd.findImport(_uiThread, sources.importPaths, sources.files ~ sources.libraryFiles, name, file, callbacks);
        call.onCancel = () { task.cancel(); };
    }

    private void sortImports(McpCall call) {
        McpSources sources;
        string file = editableFile(call, sources);
        ImportEdit edit;
        if (!file || !change(call, file, (string text) => .sortImports(text), edit))
            return;
        JSONValue res = ["file": JSONValue(validText(file)), "changed": JSONValue(edit.text !is null)];
        if (edit.text) {
            res["firstLine"] = JSONValue(edit.line + 1);
            res["lastLine"] = JSONValue(edit.line + edit.count);
        }
        call.succeed(res);
    }

    /// the normalized name of the call's `file`; answers the call and returns null if the agent can't change it
    private string editableFile(McpCall call, out McpSources sources) {
        string file = stringArgument(call, "file");
        if (!file)
            return null;
        string error;
        file = _host.mcpEditableFile(file, sources, error);
        if (!file)
            call.fail(error);
        return file;
    }

    /// changes the file with `make`; answers the call and returns false if that fails. `edit.text` is null if nothing had to be changed
    private bool change(McpCall call, string file, scope ImportEdit delegate(string text) make, out ImportEdit edit) {
        ImportEdit made;
        string error;
        try {
            error = _host.mcpChangeFile(file, (string text) {
                made = make(text);
                return made.text;
            });
        } catch (Exception e) {
            // half-typed code that the parser can't read; without an answer the agent would wait
            made = ImportEdit.init;
            error = "Not changed: the file can't be parsed: " ~ e.msg;
        }
        edit = made;
        if (!error && made.error)
            error = "Not changed: " ~ made.error;
        if (error)
            call.fail(error);
        return !error;
    }
}

/// `moduleName`: the one that was asked for, or null; set to the module to import. Returns why there is none, null if there is one
private string chooseModule(string name, ref string moduleName, const ref ImportCandidates found, const ref ImportSearch search) {
    import std.array : join;
    if (found.isDeclared)
        return name ~ " is declared in the file itself, or known in all modules: it needs no import";
    if (moduleName.length) {
        if (search.offers(moduleName))
            return null;
        string error = search.hasModule(moduleName) ? "The module " ~ moduleName ~ " doesn't offer " ~ name
            : "The project of the file has no module " ~ moduleName;
        return error ~ (found.modules.length ? ". These offer it: " ~ limited(found.modules) : "");
    }
    if (found.importedFrom.length) {
        moduleName = found.importedFrom;
        return null;
    }
    if (found.modules.length == 1) {
        moduleName = found.modules[0];
        return null;
    }
    if (found.modules.length)
        return "Nothing was changed: several modules offer " ~ name ~ ". Choose one with the parameter module: " ~ limited(found.modules);
    if (found.hidden.length)
        return name ~ " can't be imported: it is private, or only for its package, in " ~ limited(found.hidden);
    return "No module that the project of the file can import has " ~ name ~ " at module level. Upper and lower case count; find_symbol finds"
        ~ " similar names, and members of types";
}

private string limited(const(string)[] names) {
    import std.array : join;
    enum size_t MAX = 30;
    return names.length > MAX ? names[0 .. MAX].join(", ") ~ "..." : names.join(", ");
}

private string lineOf(const ref ImportEdit edit) {
    import std.string : lineSplitter;
    import std.range : drop;
    auto lines = edit.text.lineSplitter.drop(edit.line);
    return lines.empty ? null : lines.front;
}

unittest {
    foreach (schema; [ADD_INPUT_SCHEMA, ADD_SCHEMA, SORT_INPUT_SCHEMA, SORT_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");

    import dlangide.tools.d.outline : collectFileOutline;
    import dlangide.tools.d.symbolindex : indexedFile;
    import std.algorithm : canFind;
    ImportSearch search = ImportSearch("read", "m.d");
    foreach (f; [["m.d", "module m;"], ["a.d", "module a; void read() {}"], ["b.d", "module b; void read() {}"], ["c.d", "module c;"]])
        search.add(indexedFile(f[0], collectFileOutline(f[0], f[1])));
    string choose(string asked, ImportCandidates found) {
        string error = chooseModule("read", asked, found, search);
        return error ? error : "-> " ~ asked;
    }
    ImportCandidates both = search.find();
    assert(choose(null, both).canFind("module: a, b") && choose("b", both) == "-> b");
    assert(choose("c", both).canFind("doesn't offer read. These offer it: a, b") && choose("d", both).canFind("no module d"));
    assert(choose(null, ImportCandidates(false, "a")) == "-> a" && choose("b", ImportCandidates(false, "a")) == "-> b");
    assert(choose(null, ImportCandidates(false, null, ["a"])) == "-> a" && choose("b", ImportCandidates(true)).canFind("no import"));
    assert(choose(null, ImportCandidates(false, null, null, ["x"])).canFind("private") && choose(null, ImportCandidates.init).canFind("find_symbol"));
    ImportEdit edit = {text: "module m;\r\n\r\nimport a;\r\n", line: 2};
    assert(lineOf(edit) == "import a;");
}
