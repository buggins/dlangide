/// The tools of the MCP server (#807) for symbols: definition, references, documentation, types, outline. They read the
/// files as they are saved: the agent sees the same, and unsaved changes in the editors don't matter
module dlangide.mcp.symbols;

import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.dcdreferences;
import dlangide.tools.d.outline : OutlineKind, OutlineSymbol;
import dlangide.tools.d.symbollookup : SymbolLookup;
import dlangide.tools.d.typeindex;
import dlangui.core.events : CustomEventTarget;
import std.json;

private enum string SYMBOL_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"},
        "line": {"type": "integer", "minimum": 1, "description": "A line of the file with the symbol's name, from 1"},
        "name": {"type": "string", "description": "The name as it is in that line; if the line has several symbols with it, with the names before the dot: bar.size"}
    },
    "required": ["file", "line", "name"],
    "additionalProperties": false
}`;

private enum string PLACE_PROPERTIES = `
        "file": {"type": "string"},
        "line": {"type": "integer", "description": "From 1"},
        "column": {"type": "integer", "description": "From 1, in characters"},
        "text": {"type": "string", "description": "The text of the line"}`;

private enum string DEFINITION_SCHEMA = `{
    "type": "object",
    "properties": {` ~ PLACE_PROPERTIES ~ `},
    "required": ["file", "line", "column", "text"]
}`;

private enum string DOCUMENTATION_SCHEMA = `{
    "type": "object",
    "properties": {
        "documentation": {"type": "array", "items": {"type": "string"},
            "description": "Documentation comments, several for overloads; empty if there are none"},` ~ PLACE_PROPERTIES ~ `},
    "required": ["documentation", "file", "line", "column", "text"]
}`;

private enum string REFERENCES_SCHEMA = `{
    "type": "object",
    "properties": {
        "definition": ` ~ DEFINITION_SCHEMA ~ `,
        "count": {"type": "integer", "description": "All references that were found"},
        "unresolvedCount": {"type": "integer", "description": "All identifiers with this name whose declaration isn't known"},
        "references": {"type": "array", "description": "At most 200, first the resolved ones", "items": {
            "type": "object",
            "properties": {` ~ PLACE_PROPERTIES ~ `,
                "function": {"type": "string", "description": "The function that contains it"},
                "declaration": {"type": "boolean", "description": "It is the declaration itself or an overload"},
                "resolved": {"type": "boolean", "description": "False: only the name is the same; it can be another symbol"}
            },
            "required": ["file", "line", "column", "text", "declaration", "resolved"]
        }},
        "skippedFiles": {"type": "array", "items": {"type": "string"}, "description": "Files that couldn't be read"}
    },
    "required": ["definition", "count", "unresolvedCount", "references", "skippedFiles"]
}`;

private enum string TYPE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string", "description": "The name, its start, a part of it, or its capitals (STW for SourceTabWidget)"}
    },
    "required": ["name"],
    "additionalProperties": false
}`;

private enum string TYPES_SCHEMA = `{
    "type": "object",
    "properties": {
        "count": {"type": "integer", "description": "All matching types"},
        "types": {"type": "array", "description": "The best matches, at most 50", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "container": {"type": "string", "description": "The module, and the types it is declared in"},
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "column": {"type": "integer", "description": "From 1, in characters"}
            },
            "required": ["name", "kind", "container", "file", "line", "column"]
        }}
    },
    "required": ["count", "types"]
}`;

private enum string FILE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"}
    },
    "required": ["file"],
    "additionalProperties": false
}`;

private enum string OUTLINE_SCHEMA = `{
    "type": "object",
    "properties": {
        "count": {"type": "integer", "description": "All declarations of the file"},
        "declarations": {"type": "array", "description": "In the order of the file, at most 1000", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "detail": {"type": "string", "description": "Parameters and type"},
                "container": {"type": "string", "description": "The declaration it is in, e.g. a class; missing at module level"},
                "line": {"type": "integer", "description": "From 1"},
                "lastLine": {"type": "integer"}
            },
            "required": ["name", "kind", "line", "lastLine"]
        }}
    },
    "required": ["count", "declarations"]
}`;

/// used in the UI thread
final class McpSymbolTools {
    private McpHost _host;
    private CustomEventTarget _uiThread;

    this(McpHost host, CustomEventTarget uiThread) {
        _host = host;
        _uiThread = uiThread;
    }

    @property McpTool[] tools() {
        McpTool tool(string name, string title, string description, string inputSchema, string outputSchema,
                void delegate(McpCall) run) {
            McpTool res = {name: name, title: title, description: description, inputSchema: inputSchema,
                outputSchema: outputSchema, access: McpAccess.read, run: run};
            return res;
        }
        return [
            tool("find_definition", "Find definition", "Where a symbol used in a line of a D file is declared, also in libraries"
                ~ " and the standard library. Files are read as they are saved.", SYMBOL_INPUT_SCHEMA, DEFINITION_SCHEMA,
                &findDefinition),
            tool("find_references", "Find references", "The uses of a symbol in the D files of the workspace and its libraries,"
                ~ " by meaning, not only by name. In templates and mixins, uses can be unresolved or missing. Files are read as they"
                ~ " are saved.", SYMBOL_INPUT_SCHEMA, REFERENCES_SCHEMA, &findReferences),
            tool("get_documentation", "Documentation", "The documentation comments of a symbol used in a line of a D file, and its"
                ~ " declaration.", SYMBOL_INPUT_SCHEMA, DOCUMENTATION_SCHEMA, &getDocumentation),
            tool("find_type", "Find type", "Finds classes, structs, interfaces, unions, enums, templates and aliases by name in the"
                ~ " workspace, its libraries and the standard library. The first call can take some seconds.", TYPE_INPUT_SCHEMA,
                TYPES_SCHEMA, &findType),
            tool("file_outline", "File outline", "The declarations of a D file with their lines: a quick view of a large file.",
                FILE_INPUT_SCHEMA, OUTLINE_SCHEMA, &fileOutline)
        ];
    }

    private void findDefinition(McpCall call) {
        lookup(call, false, (SymbolLookup found, string[] files, string[] importPaths) { call.succeed(definitionJson(found)); });
    }

    private void getDocumentation(McpCall call) {
        lookup(call, true, (SymbolLookup found, string[] files, string[] importPaths) {
            JSONValue res = definitionJson(found);
            JSONValue[] docs;
            foreach (doc; found.documentation)
                docs ~= JSONValue(validText(doc));
            res["documentation"] = JSONValue(docs);
            call.succeed(res);
        });
    }

    private void findReferences(McpCall call) {
        lookup(call, false, (SymbolLookup found, string[] files, string[] importPaths) {
            SymbolReference[] references;
            string[] skipped;
            FindReferencesCallbacks callbacks;
            callbacks.onTarget = (bool ok, ReferenceTarget target, int line) {
                if (!ok)
                    call.fail("The file with the declaration can't be read: " ~ found.target.fileName);
            };
            callbacks.onProgress = (SymbolReference[] some, size_t done, size_t total) {
                references ~= some;
                call.progress(countText(done, total));
            };
            callbacks.onSkipped = (string fileName) { skipped ~= validText(fileName); };
            callbacks.onFinished = () { call.succeed(referencesJson(found, references, skipped)); };
            start(call, _host.mcpDcd.findReferencesTo(_uiThread, importPaths, found.target, files, callbacks));
        });
    }

    /// finds the symbol the call's arguments name; answers the call itself if that fails
    private void lookup(McpCall call, bool withDocumentation,
            void delegate(SymbolLookup, string[] files, string[] importPaths) found) {
        string[] files, importPaths;
        string file = fileArgument(call, files, importPaths);
        if (!file)
            return;
        JSONValue* line = "line" in call.arguments;
        if (!line || line.type != JSONType.integer || line.integer < 1 || line.integer > int.max) {
            call.fail("line must be a number from 1");
            return;
        }
        string name = stringArgument(call, "name");
        if (!name)
            return;
        start(call, _host.mcpDcd.lookupSymbol(_uiThread, importPaths, file, cast(int)line.integer - 1, name, withDocumentation, files,
            (SymbolLookup result) {
                if (result.error)
                    call.fail(result.error);
                else
                    found(result, files, importPaths);
            }));
    }

    private void findType(McpCall call) {
        string name = stringArgument(call, "name");
        if (!name)
            return;
        string[] files, importPaths;
        if (!sourceFiles(call, files, importPaths))
            return;
        IndexedType[] types;
        CollectTypesCallbacks callbacks;
        callbacks.onProgress = (TypeDeclaration[] some, size_t done, size_t total) {
            foreach (type; some) {
                type.name = validText(type.name); // indexed() can throw
                types ~= indexed(type);
            }
            call.progress(countText(done, total));
        };
        callbacks.onFinished = () { call.succeed(typesJson(types, name)); };
        start(call, _host.mcpDcd.listTypes(_uiThread, importPaths, files, callbacks));
    }

    private void fileOutline(McpCall call) {
        import std.file : read;
        string[] files, importPaths;
        string file = fileArgument(call, files, importPaths);
        if (!file)
            return;
        string text;
        try {
            text = withoutByteOrderMark(cast(string)read(file));
        } catch (Exception e) {
            call.fail(e.msg);
            return;
        }
        start(call, _host.mcpDcd.outline(_uiThread, file, text,
            (OutlineSymbol[] symbols) { call.succeed(outlineJson(symbols)); }));
    }

    private static void start(McpCall call, DCDTask task) {
        call.onCancel = () { task.cancel(); };
    }

    private bool sourceFiles(McpCall call, out string[] files, out string[] importPaths) {
        if (!_host.mcpWorkspace) {
            call.fail("No workspace is open in DlangIDE");
            return false;
        }
        _host.mcpSourceFiles(files, importPaths);
        // not those that are links to other places
        import std.algorithm : filter;
        import std.array : array;
        import std.file : isSymlink;
        string[] folders = allowedFolders(importPaths);
        files = files.filter!(f => !isSymlink(f) || fileInFolders(f, folders)).array;
        return true;
    }

    private string[] allowedFolders(string[] importPaths) {
        string[] res = importPaths.dup;
        foreach (project; _host.mcpWorkspace.projects)
            res ~= project.dir;
        return res;
    }

    /// the normalized name of the call's `file`; answers the call and returns null if it isn't a D file of the workspace
    /// or its libraries: the agent can't read other files through the IDE. Also gives the files and import paths to search
    private string fileArgument(McpCall call, out string[] files, out string[] importPaths) {
        import std.algorithm : canFind;
        import std.file : exists, isFile;
        import std.path : absolutePath;
        string file = stringArgument(call, "file");
        if (!file || !sourceFiles(call, files, importPaths))
            return null;
        file = normalizedFileName(absolutePath(file, normalizedFileName(_host.mcpWorkspace.dir)));
        string[] folders = allowedFolders(importPaths);
        if (!exists(file) && isSourceFileIn(file, folders)) {
            call.fail("There is no file " ~ file);
            return null;
        }
        string found = fileInFolders(file, folders);
        if (!found || !isFile(found)) {
            call.fail("Not a D source file of the workspace or of a library it uses: " ~ file);
            return null;
        }
        file = found;
        if (!files.canFind!(f => sameFile(f, file)))
            files ~= file; // a new one, maybe
        return file;
    }

    /// answers the call and returns null if the argument is missing, empty or no string
    private static string stringArgument(McpCall call, string name) {
        JSONValue* value = name in call.arguments;
        if (value && value.type == JSONType.string && value.str.length)
            return value.str;
        call.fail(name ~ " must be a string that isn't empty");
        return null;
    }
}

private bool isSourceFileIn(string file, string[] folders) {
    import dlangide.ui.renamefolder : isInFolder;
    import std.algorithm : any, endsWith;
    return (file.endsWith(".d") || file.endsWith(".di"))
        && folders.any!(folder => folder.length && isInFolder(file, normalizedFileName(folder)));
}

/// `file` if it is a D file in one of the `folders`; symbolic links in both are followed. Its name is the one by its folder's
/// name in `folders`, if it was given by another one; null if it is elsewhere
private string fileInFolders(string file, string[] folders) {
    import dlangide.tools.realpath : realPath;
    import dlangide.ui.renamefolder : movedPath;
    string real_ = realPath(file);
    if (!real_)
        return null;
    foreach (folder; folders) {
        string realFolder = folder.length ? realPath(folder) : null;
        if (realFolder && isSourceFileIn(real_, [realFolder]))
            return isSourceFileIn(file, folders) ? file : movedPath(real_, realFolder, normalizedFileName(folder));
    }
    return null;
}

private string countText(size_t done, size_t total) {
    import std.conv : to;
    return done.to!string ~ " of " ~ total.to!string ~ " files";
}

private JSONValue placeJson(string file, int line, int column, string text) {
    return JSONValue(["file": JSONValue(validText(file)), "line": JSONValue(line + 1), "column": JSONValue(column + 1),
        "text": JSONValue(validText(text))]);
}

private JSONValue definitionJson(SymbolLookup found) {
    return placeJson(found.target.fileName, found.line, found.column, found.lineText);
}

private JSONValue referencesJson(SymbolLookup target, SymbolReference[] references, string[] skipped) {
    enum size_t MAX = 200;
    JSONValue[] list;
    long[2] counts;
    foreach (resolved; [true, false]) {
        foreach (r; references) {
            if (r.resolved != resolved)
                continue;
            counts[resolved]++;
            if (list.length >= MAX)
                continue;
            JSONValue j = placeJson(r.fileName, r.line, r.column, r.lineText);
            if (r.enclosingFunction.length)
                j["function"] = JSONValue(validText(r.enclosingFunction));
            j["declaration"] = JSONValue(r.isDeclaration);
            j["resolved"] = JSONValue(r.resolved);
            list ~= j;
        }
    }
    return JSONValue(["definition": definitionJson(target), "count": JSONValue(counts[true]),
        "unresolvedCount": JSONValue(counts[false]), "references": JSONValue(list), "skippedFiles": JSONValue(skipped)]);
}

private JSONValue typesJson(IndexedType[] types, string name) {
    size_t total;
    JSONValue[] list;
    foreach (i; filterTypes(types, name, 50, total)) {
        TypeDeclaration t = types[i].type;
        list ~= JSONValue(["name": JSONValue(t.name), "kind": JSONValue(kindName(t.kind)), "container": JSONValue(validText(t.qualifier)),
            "file": JSONValue(validText(t.fileName)), "line": JSONValue(t.line + 1), "column": JSONValue(t.column + 1)]);
    }
    return JSONValue(["count": JSONValue(cast(long)total), "types": JSONValue(list)]);
}

private JSONValue outlineJson(OutlineSymbol[] symbols) {
    enum size_t MAX = 1000;
    JSONValue[] list;
    long count;
    void add(OutlineSymbol[] level, string container) {
        foreach (s; level) {
            count++;
            if (list.length < MAX) {
                JSONValue j = ["name": JSONValue(validText(s.name)), "kind": JSONValue(kindName(s.kind)),
                    "line": JSONValue(s.line + 1), "lastLine": JSONValue(s.lastLine + 1)];
                if (s.detail.length)
                    j["detail"] = JSONValue(validText(s.detail));
                if (container.length)
                    j["container"] = JSONValue(validText(container));
                list ~= j;
            }
            add(s.children, container.length ? container ~ "." ~ s.name : s.name);
        }
    }
    add(symbols, null);
    return JSONValue(["count": JSONValue(count), "declarations": JSONValue(list)]);
}

private string kindName(TypeKind kind) {
    final switch (kind) {
        case TypeKind.class_: return "class";
        case TypeKind.interface_: return "interface";
        case TypeKind.struct_: return "struct";
        case TypeKind.union_: return "union";
        case TypeKind.enum_: return "enum";
        case TypeKind.template_: return "template";
        case TypeKind.mixinTemplate: return "mixin template";
        case TypeKind.alias_: return "alias";
    }
}

private string kindName(OutlineKind kind) {
    final switch (kind) {
        case OutlineKind.class_: return "class";
        case OutlineKind.interface_: return "interface";
        case OutlineKind.struct_: return "struct";
        case OutlineKind.union_: return "union";
        case OutlineKind.enum_: return "enum";
        case OutlineKind.enumMember: return "enum member";
        case OutlineKind.template_: return "template";
        case OutlineKind.mixinTemplate: return "mixin template";
        case OutlineKind.function_: return "function";
        case OutlineKind.constructor: return "constructor";
        case OutlineKind.destructor: return "destructor";
        case OutlineKind.variable: return "variable";
        case OutlineKind.alias_: return "alias";
    }
}

unittest {
    foreach (tool; new McpSymbolTools(null, null).tools) // the schemas are JSON
        assert(parseJSON(tool.inputSchema)["type"].str == "object" && parseJSON(tool.outputSchema)["type"].str == "object");
    string base = normalizedFileName("/work/app");
    assert(isSourceFileIn(normalizedFileName("/work/app/source/a.d"), [base]));
    assert(!isSourceFileIn(normalizedFileName("/work/app/source/notes.txt"), [base]));
    assert(!isSourceFileIn(normalizedFileName("/work/application/a.d"), [base, null]));
    assert(!isSourceFileIn(normalizedFileName("/work/app/../other/a.d"), [base]));

    SymbolReference[] references;
    foreach (i; 0 .. 150)
        references ~= SymbolReference("/a.d", 0, i, 2, "x");
    foreach (i; 0 .. 100)
        references ~= SymbolReference("/b.d", 0, i, 2, "x", "f", null, size_t.max, i == 0, true);
    JSONValue r = referencesJson(SymbolLookup.init, references, null);
    assert(r["count"].integer == 100 && r["unresolvedCount"].integer == 150 && r["references"].array.length == 200);
    assert(r["references"][0]["file"].str == "/b.d" && r["references"][0]["declaration"].type == JSONType.true_);
    assert(r["references"][0]["line"].integer == 1 && r["references"][0]["column"].integer == 3);
    assert(r["references"][0]["function"].str == "f" && !("function" in r["references"][199]));

    OutlineSymbol method = {name: "run", kind: OutlineKind.function_, detail: "(int \xFF)", line: 4, lastLine: 6};
    OutlineSymbol type = {name: "App", kind: OutlineKind.class_, line: 2, lastLine: 9, children: [method]};
    r = outlineJson([type]);
    assert(r["count"].integer == 2 && r["declarations"][1]["container"].str == "App");
    assert(r["declarations"][1]["line"].integer == 5 && !("container" in r["declarations"][0]));
    r.toString(); // invalid UTF-8 is replaced
}
