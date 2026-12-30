/// The tools `rename_symbol` and `rename_module` of the MCP server (#854): as Rename Symbol (#759) and Move (#328) in the IDE, without
/// their questions
module dlangide.mcp.rename;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.mcp.symbols : countText, isLinkElsewhere, McpSymbolTools, placeJson, stringArgument;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.classhierarchy : RelatedMembers;
import dlangide.tools.d.dcdreferences;
import dlangide.tools.d.renamechecks : RenameChecks;
import dlangide.tools.d.symbollookup : SymbolLookup;
import dlangide.ui.rename : containsDeclaration, occurrenceCount, RenameFile, renameOccurrences;
import dlangui.core.events : CustomEventTarget;
import std.json;

private enum string INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"},
        "line": {"type": "integer", "minimum": 1, "description": "A line of the file with the symbol's name, from 1"},
        "name": {"type": "string", "description": "The name as it is in that line; if the line has several symbols with it, with the names before the dot: bar.size"},
        "newName": {"type": "string"},
        "apply": {"type": "boolean", "description": "True: rename. Without it, nothing is changed: the result says what would be"},
        "ignoreProblems": {"type": "boolean", "description": "True: rename although the result has problems"}
    },
    "required": ["file", "line", "name", "newName"],
    "additionalProperties": false
}`;

private enum string PLACES = `{"type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "column": {"type": "integer", "description": "From 1, in characters"},
                "text": {"type": "string", "description": "The text of the line before the change"}
            },
            "required": ["file", "line", "column", "text"]
        }`;

private enum string SCHEMA = `{
    "type": "object",
    "properties": {
        "renamed": {"type": "boolean", "description": "False: nothing was changed, since apply is missing or there are problems"},
        "count": {"type": "integer", "description": "The places with the symbol's name, with its declaration"},
        "files": {"type": "array", "items": {"type": "string"}, "description": "The files with these places"},
        "places": {"type": "array", "description": "At most 200", "items": ` ~ PLACES ~ `},
        "problems": {"type": "array", "items": {"type": "string"}, "description": "What may be missed or wrong; empty if there is nothing"},
        "unresolved": {"type": "array", "description": "Not renamed: places with the name whose declaration isn't known, e.g. in templates; at most 50",
            "items": ` ~ PLACES ~ `}
    },
    "required": ["renamed", "count", "files", "places", "problems", "unresolved"]
}`;

private enum string MODULE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "path": {"type": "string", "description": "The file of a module, or the folder of a package"},
        "newName": {"type": "string", "description": "The whole new name of the module or package: app.ui.shapes"},
        "apply": {"type": "boolean", "description": "True: rename. Without it, nothing is changed: the result says what would be"},
        "ignoreProblems": {"type": "boolean", "description": "True: rename although the result has problems"}
    },
    "required": ["path", "newName"],
    "additionalProperties": false
}`;

private enum string MODULE_SCHEMA = `{
    "type": "object",
    "properties": {
        "renamed": {"type": "boolean", "description": "False: nothing was changed, since apply is missing or there are problems"},
        "oldName": {"type": "string"},
        "newPath": {"type": "string", "description": "The file or folder after the rename"},
        "count": {"type": "integer", "description": "The places with the name: module declarations, imports, names with the module in front"},
        "files": {"type": "array", "items": {"type": "string"}, "description": "The files with these places, by their old names"},
        "places": {"type": "array", "description": "At most 200", "items": ` ~ PLACES ~ `},
        "problems": {"type": "array", "items": {"type": "string"}, "description": "What isn't changed; empty if there is nothing"}
    },
    "required": ["renamed", "oldName", "newPath", "count", "files", "places", "problems"]
}`;

/// a place with the old name of a module, 0-based
struct ModulePlace {
    string file;
    int line;
    int column;
    string text;
}

/// a checked rename of a module or package
struct ModuleRename {
    /// why it isn't possible; null if it is
    string error;
    string oldName;
    string oldPath;
    string newPath;
    ModulePlace[] places;
    string[] problems;
    /// renames now, all or nothing; returns the error or null
    string delegate() apply;
}

/// used in the UI thread
final class McpRenameTool {
    private McpHost _host;
    private CustomEventTarget _uiThread;
    private McpSymbolTools _symbols;

    this(McpHost host, CustomEventTarget uiThread, McpSymbolTools symbols) {
        _host = host;
        _uiThread = uiThread;
        _symbols = symbols;
    }

    @property McpTool[] tools() {
        McpTool symbol = {name: "rename_symbol", title: "Rename a symbol",
            description: "Renames a symbol and all its uses in the D files of the workspace's projects, by meaning, not only by name. Call it"
                ~ " first without apply to see the places. Changes all files or none. Not renamed: comments and strings, and methods that"
                ~ " override the symbol or that it overrides: the problems name them, rename them, too, with ignoreProblems. For names of variables, functions, types"
                ~ " and their members, not of modules: rename_module. Use check afterwards.",
            inputSchema: INPUT_SCHEMA, outputSchema: SCHEMA, access: McpAccess.edit, run: &run};
        McpTool module_ = {name: "rename_module", title: "Rename or move a module or package",
            description: "Gives a module or a package another name: moves its file or folder to the name's place in the same source folder, and"
                ~ " changes the module declarations, imports and names with the module in front, in the D files of the workspace's projects"
                ~ " that can use it. Call it first without apply to see the places. Changes all or nothing. Not changed: strings, comments"
                ~ " and dub.json. Use check afterwards.",
            inputSchema: MODULE_INPUT_SCHEMA, outputSchema: MODULE_SCHEMA, access: McpAccess.edit, run: &runModule};
        return [symbol, module_];
    }

    private void runModule(McpCall call) {
        string path = stringArgument(call, "path");
        string newName = path ? stringArgument(call, "newName") : null;
        bool apply, ignoreProblems;
        if (!newName || !flagArgument(call, "apply", apply) || !flagArgument(call, "ignoreProblems", ignoreProblems))
            return;
        ModuleRename found = _host.mcpRenameModule(path, newName);
        immutable bool rename = !found.error && apply && (ignoreProblems || !found.problems.length);
        if (rename)
            found.error = found.apply();
        if (found.error)
            call.fail(found.error);
        else
            call.succeed(moduleJson(rename, found));
    }

    private void run(McpCall call) {
        import dlangide.tools.d.renamesymbol : isIdentifierName;
        string newName = stringArgument(call, "newName");
        if (!newName)
            return;
        if (!isIdentifierName(newName)) {
            call.fail("newName must be a D identifier and no keyword: " ~ newName);
            return;
        }
        bool apply, ignoreProblems;
        if (!flagArgument(call, "apply", apply) || !flagArgument(call, "ignoreProblems", ignoreProblems))
            return;
        if (apply && failUnsaved(call))
            return;
        _symbols.lookup(call, false, (SymbolLookup found, McpSources sources) {
            ReferenceTarget target = found.target;
            if (target.name == newName) {
                call.fail("It has this name already");
                return;
            }
            if (!_host.mcpEditableFiles([target.fileName]).length) {
                call.fail("Not changed: " ~ target.name ~ " isn't declared in a project of the workspace, but in " ~ target.fileName);
                return;
            }
            SymbolReference[] references;
            string[] skipped;
            FindReferencesCallbacks callbacks;
            callbacks.onTarget = (bool ok, ReferenceTarget t, int line) {
                if (!ok)
                    call.fail("The file with the declaration can't be read: " ~ target.fileName);
            };
            callbacks.onProgress = (SymbolReference[] some, size_t done, size_t total) {
                references ~= some;
                call.progress(countText(done, total));
            };
            callbacks.onSkipped = (string fileName) { skipped ~= fileName; };
            callbacks.onFinished = () {
                if (call.done)
                    return;
                string[] files;
                bool[string] seen;
                foreach (r; references)
                    if (r.resolved && fileKey(r.fileName) !in seen) {
                        seen[fileKey(r.fileName)] = true;
                        files ~= r.fileName;
                    }
                string[] folders = sources.folders;
                RenameChecksCallbacks checks = {isAllowed: (string file) => !isLinkElsewhere(file, folders)};
                checks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
                checks.onFound = (RenameChecks found) {
                    if (!call.done && !call.refused) // the user can have forbidden it meanwhile
                        rename(call, target, newName, references, skipped, sources.skippedFolders, found, apply, ignoreProblems);
                };
                McpSymbolTools.start(call, _host.mcpDcd.checkRename(_uiThread, sources.importPaths, sources.files, target, found.line,
                    found.column, newName, files, checks));
            };
            McpSymbolTools.start(call, _host.mcpDcd.findReferencesTo(_uiThread, sources.importPaths, target, sources.files, callbacks));
        });
    }

    /// the files are searched as they are saved: uses in unsaved text would be missed
    private bool failUnsaved(McpCall call) {
        string unsaved = _host.mcpUnsavedSource();
        if (unsaved)
            call.fail("Not changed: a D file has unsaved changes in DlangIDE. The user has to save it first: " ~ unsaved);
        return unsaved !is null;
    }

    /// the search has ended
    private void rename(McpCall call, ReferenceTarget target, string newName, SymbolReference[] references, string[] skipped,
            string[] skippedFolders, RenameChecks checks, bool apply, bool ignoreProblems) {
        import dlangide.tools.d.renamesymbol : renameInText;
        import std.algorithm : any, filter;
        import std.array : array;
        if (apply && failUnsaved(call)) // changed since the search began
            return;
        bool[string] editable; // by fileKey
        string[] names;
        bool[string] seen;
        foreach (r; references)
            if (fileKey(r.fileName) !in seen) {
                seen[fileKey(r.fileName)] = true;
                names ~= r.fileName;
            }
        foreach (file; _host.mcpEditableFiles(names))
            editable[fileKey(file)] = true;
        foreach (r; checks.namedArguments)
            if (!references.any!(known => known.offset == r.offset && sameFile(known.fileName, r.fileName)))
                references ~= r;
        size_t unresolved, outside;
        RenameFile[] files = renameOccurrences(references, target, editable, unresolved, outside);
        if (!containsDeclaration(files, target)) {
            call.fail("Not changed: the declaration of " ~ target.name ~ " isn't a name in the source. It is a module, or made by a mixin");
            return;
        }
        files = withoutLinks(files, target.fileName);
        string[] problems = problemsOf(unresolved, outside, skipped ~ checks.skipped, skippedFolders,
            checks.conflicts.filter!(c => fileKey(c) in editable).array, newName) ~ relatedProblems(checks.related, target.name, newName);
        if (string unsaved = _host.mcpUnsavedSource())
            problems ~= "The user has to save this D file first, uses in its unsaved text aren't found: " ~ unsaved;
        immutable bool rename = apply && (ignoreProblems || !problems.length);
        if (rename) {
            size_t[][string] offsets;
            string[] changed;
            foreach (f; files) {
                changed ~= f.fileName;
                foreach (r; f.references)
                    offsets[f.fileName] ~= r.offset;
            }
            string error = _host.mcpChangeFiles(changed, (string file, string text, out string error) {
                string res;
                size_t bad;
                if (!renameInText(text, offsets[file], target.name, newName, res, bad))
                    error = "it has changed since the search. Try again";
                return res;
            });
            if (error) {
                call.fail(error);
                return;
            }
        }
        call.succeed(resultJson(rename, files, references, target, problems));
    }
}

/// files that are found by several names, because of symbolic links, only once: with all places, each once. `preferred`: this name, if it
/// is one of them
private RenameFile[] withoutLinks(RenameFile[] files, string preferred) {
    import dlangide.tools.realpath : realPath;
    import std.algorithm : any;
    RenameFile[] res;
    size_t[string] indexes;
    foreach (f; files) {
        string real_ = realPath(f.fileName);
        string key = fileKey(real_ ? real_ : f.fileName);
        auto index = key in indexes;
        if (!index) {
            indexes[key] = res.length;
            res ~= RenameFile(f.fileName, f.references.dup);
            continue;
        }
        RenameFile* known = &res[*index];
        foreach (r; f.references)
            if (!known.references.any!(k => k.offset == r.offset))
                known.references ~= r;
        if (sameFile(f.fileName, preferred))
            known.fileName = f.fileName;
        foreach (ref r; known.references)
            r.fileName = known.fileName;
    }
    return res;
}

/// false after the call was answered: the argument is there, but not true or false
private bool flagArgument(McpCall call, string name, out bool value) {
    JSONValue* flag = name in call.arguments;
    if (flag && flag.type != JSONType.true_ && flag.type != JSONType.false_) {
        call.fail(name ~ " must be true or false");
        return false;
    }
    value = flag && flag.type == JSONType.true_;
    return true;
}

private string[] problemsOf(size_t unresolved, size_t outside, const string[] skippedFiles, const string[] skippedFolders,
        const string[] conflicts, string newName) {
    import std.array : join;
    import std.conv : to;
    static string names(const string[] list) {
        enum size_t MAX = 20;
        return list.length > MAX ? list[0 .. MAX].join(", ") ~ "..." : list.join(", ");
    }
    string[] res;
    if (unresolved)
        res ~= unresolved.to!string ~ " places have the name, but it isn't known if they mean this symbol. They aren't renamed: see unresolved";
    if (outside)
        res ~= outside.to!string ~ " uses are in files that can't be changed: not in the folder of a project of the workspace";
    if (skippedFiles.length)
        res ~= "These files couldn't be read, uses in them aren't renamed: " ~ names(skippedFiles);
    if (skippedFolders.length)
        res ~= "These folders weren't searched, since they were added after the workspace was opened. The user has to open it again first: "
            ~ names(skippedFolders);
    if (conflicts.length)
        res ~= "The name " ~ newName ~ " is used already in: " ~ names(conflicts);
    return res;
}

private JSONValue moduleJson(bool renamed, const ModuleRename rename) {
    import std.algorithm : canFind, map;
    import std.array : array;
    JSONValue[] places;
    string[] files;
    foreach (ref p; rename.places) {
        if (!files.canFind(p.file))
            files ~= p.file;
        if (places.length < 200)
            places ~= placeJson(p.file, p.line, p.column, p.text);
    }
    return JSONValue(["renamed": JSONValue(renamed), "oldName": JSONValue(rename.oldName), "newPath": JSONValue(validText(rename.newPath)),
        "count": JSONValue(rename.places.length), "files": JSONValue(files.map!(f => validText(f)).array), "places": JSONValue(places),
        "problems": JSONValue(rename.problems.map!(p => validText(p)).array)]);
}

/// the other methods of an override, and clashes in base classes or derived ones
private string[] relatedProblems(const RelatedMembers related, string name, string newName) {
    import dlangide.tools.d.symbolindex : IndexedSymbol;
    import std.array : join;
    import std.conv : to;
    static string places(const IndexedSymbol[] members) {
        enum size_t MAX = 20;
        string[] res;
        foreach (ref m; members[0 .. members.length > MAX ? MAX : $])
            res ~= m.container ~ "." ~ m.name ~ " (" ~ m.fileName ~ ":" ~ to!string(m.line + 1) ~ ")";
        return res.join(", ") ~ (members.length > MAX ? "..." : "");
    }
    string[] res;
    if (related.sameName.length)
        res ~= "Base classes or derived classes have methods with the name " ~ name ~ ", that it can override or that can override it. They"
            ~ " aren't renamed: " ~ places(related.sameName);
    if (related.otherName.length)
        res ~= "Base classes or derived classes have the name " ~ newName ~ " already: " ~ places(related.otherName);
    return res;
}

private JSONValue resultJson(bool renamed, const RenameFile[] files, const SymbolReference[] references, const ReferenceTarget target,
        string[] problems) {
    import std.algorithm : map;
    import std.array : array;
    static JSONValue place(const ref SymbolReference r) {
        return placeJson(r.fileName, r.line, r.column, r.lineText);
    }
    JSONValue[] places, unresolved;
    foreach (f; files)
        foreach (r; f.references)
            if (places.length < 200)
                places ~= place(r);
    foreach (r; references)
        if (!r.resolved && !(r.offset == target.offset && sameFile(r.fileName, target.fileName)) && unresolved.length < 50)
            unresolved ~= place(r);
    return JSONValue(["renamed": JSONValue(renamed), "count": JSONValue(occurrenceCount(files)),
        "files": JSONValue(files.map!(f => validText(f.fileName)).array), "places": JSONValue(places),
        "problems": JSONValue(problems.map!(p => validText(p)).array), "unresolved": JSONValue(unresolved)]);
}

unittest {
    foreach (schema; [INPUT_SCHEMA, SCHEMA, MODULE_INPUT_SCHEMA, MODULE_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");
    assert(!problemsOf(0, 0, null, null, null, "x").length);
    string[] problems = problemsOf(2, 1, ["a.d"], ["/lib"], ["b.d", "c.d"], "x");
    assert(problems.length == 5 && problems[0][0 .. 2] == "2 " && problems[4] == "The name x is used already in: b.d, c.d");

    import dlangide.tools.d.symbolindex : IndexedSymbol;
    import std.algorithm : endsWith;
    IndexedSymbol member = {name: "foo", container: "m.C", fileName: "/p/m.d", line: 3};
    assert(!relatedProblems(RelatedMembers.init, "foo", "bar").length);
    string[] related = relatedProblems(RelatedMembers([member], [member]), "foo", "bar");
    assert(related.length == 2 && related[0].endsWith(": m.C.foo (/p/m.d:4)") && related[1].endsWith("bar already: m.C.foo (/p/m.d:4)"));

    version (Posix) {
        import std.conv : to;
        import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;
        string dir = buildPath(tempDir, "dlangide-rename-" ~ to!string(thisProcessID));
        mkdirRecurse(dir);
        scope(exit) rmdirRecurse(dir);
        string a = buildPath(dir, "a.d"), link = buildPath(dir, "link.d"), other = buildPath(dir, "other.d");
        write(a, "");
        write(other, "");
        symlink(a, link);
        static SymbolReference at(string file, size_t offset) {
            SymbolReference r = {fileName: file, offset: offset};
            return r;
        }
        RenameFile[] merged = withoutLinks([RenameFile(link, [at(link, 3)]), RenameFile(other, [at(other, 3)]),
            RenameFile(a, [at(a, 1), at(a, 3)])], a);
        assert(merged.length == 2 && merged[0].fileName == a && merged[0].references.length == 2 && merged[1].references.length == 1);
        assert(merged[0].references[0].fileName == a && occurrenceCount(merged) == 3);
    }

    ReferenceTarget target = {name: "foo", fileName: "/p/a.d", offset: 5};
    SymbolReference declaration = {fileName: "/p/a.d", offset: 5, line: 1, lineText: "int foo;"};
    SymbolReference unknown = {fileName: "/p/b.d", offset: 7, line: 2, lineText: "x.foo;"};
    JSONValue res = resultJson(false, [RenameFile("/p/a.d", [declaration])], [declaration, unknown], target, problems);
    assert(res["count"].get!long == 1 && res["places"][0]["line"].integer == 2 && res["unresolved"].array.length == 1);
    assert(res["unresolved"][0]["file"].str == "/p/b.d" && res["files"][0].str == "/p/a.d");
}
