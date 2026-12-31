/// The tools of the MCP server (#807) for symbols: definition, references, documentation, types, outline. They read the
/// files as they are saved: the agent sees the same, and unsaved changes in the editors don't matter
module dlangide.mcp.symbols;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.workspace.project : Project;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.dcdreferences;
import dlangide.tools.d.classhierarchy : DerivedSymbols;
import dlangide.tools.d.outline : FileOutline, OutlineKind, OutlineSymbol;
import dlangide.tools.d.overview : ModuleOverview, shortened, summaryOf, withoutCopies;
import dlangide.tools.d.symbolindex;
import dlangide.tools.d.symbollookup : SymbolLookup;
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
        "skippedFiles": {"type": "array", "items": {"type": "string"}, "description": "Files that couldn't be read"}` ~ SKIPPED_PROPERTY ~ `
    },
    "required": ["definition", "count", "unresolvedCount", "references", "skippedFiles"]
}`;

private enum string SKIPPED_PROPERTY = `,
        "skippedFolders": {"type": "array", "items": {"type": "string"}, "description": "Not searched: folders outside of the projects that were added after the workspace was opened. The user has to open it again first"}`;

private enum string FIND_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string", "description": "The name, its start, a part of it, or its capitals (STW for SourceTabWidget); also with names of what it is declared in: Shape.area"},
        "kind": {"type": "string", "enum": ["type", "function", "value"],
            "description": "Only types, templates and aliases, only functions, or only variables, constants and enum members"}
    },
    "required": ["name"],
    "additionalProperties": false
}`;

private enum string SYMBOL_PROPERTIES = `
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "detail": {"type": "string", "description": "Parameters, type, base classes"},
                "container": {"type": "string", "description": "The module, and the types it is declared in"},
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "The line of the name, from 1"}`;

private enum string FOUND_SCHEMA = `{
    "type": "object",
    "properties": {
        "count": {"type": "integer", "description": "All matching declarations"},
        "symbols": {"type": "array", "description": "The best matches, at most 50", "items": {
            "type": "object",
            "properties": {` ~ SYMBOL_PROPERTIES ~ `},
            "required": ["name", "kind", "container", "file", "line"]
        }}` ~ SKIPPED_PROPERTY ~ `
    },
    "required": ["count", "symbols"]
}`;

private enum string DERIVED_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string", "description": "A class or interface: Shape, or if there are several with that name app.shapes.Shape; or a method with its class: Shape.area"},
        "file": {"type": "string", "description": "The D source file it is declared in, if several have one with the same whole name"}
    },
    "required": ["name"],
    "additionalProperties": false
}`;

private enum string DERIVED_SCHEMA = `{
    "type": "object",
    "properties": {
        "symbol": {"type": "object", "description": "What was asked for",
            "properties": {` ~ SYMBOL_PROPERTIES ~ `},
            "required": ["name", "kind", "container", "file", "line"]
        },
        "count": {"type": "integer", "description": "All that were found"},
        "derived": {"type": "array", "description": "The derived classes and interfaces, or the overriding methods; direct ones first, at most 200", "items": {
            "type": "object",
            "properties": {` ~ SYMBOL_PROPERTIES ~ `,
                "base": {"type": "string", "description": "What it, or the method's class, is derived from"},
                "direct": {"type": "boolean", "description": "False: derived from another class of this list"},
                "uncertain": {"type": "boolean", "description": "True: which class of that name a base class is wasn't found out, or whether a method has the same parameter types as the interface's"}
            },
            "required": ["name", "kind", "container", "file", "line", "base", "direct"]
        }}` ~ SKIPPED_PROPERTY ~ `
    },
    "required": ["symbol", "count", "derived"]
}`;

private enum string SOURCE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string", "description": "The whole name, if needed with names of what it is declared in: area, Shape.area, app.shapes.Shape.area; Shape.this for constructors"},
        "file": {"type": "string", "description": "Look only in this D source file of the workspace or of a library it uses"}
    },
    "required": ["name"],
    "additionalProperties": false
}`;

private enum string SOURCE_SCHEMA = `{
    "type": "object",
    "properties": {
        "count": {"type": "integer", "description": "All declarations with the name"},
        "declarations": {"type": "array", "description": "At most 20, those of the workspace first", "items": {
            "type": "object",
            "properties": {` ~ SYMBOL_PROPERTIES ~ `,
                "firstLine": {"type": "integer", "description": "The first line of the source, from 1"},
                "lastLine": {"type": "integer", "description": "The last line of the source"},
                "source": {"type": "string", "description": "The lines of the declaration with the comments above it"},
                "truncated": {"type": "boolean", "description": "True: the source is too long and goes on in the file"}
            },
            "required": ["name", "kind", "container", "file", "line", "firstLine", "lastLine", "source"]
        }}` ~ SKIPPED_PROPERTY ~ `
    },
    "required": ["count", "declarations"]
}`;

private enum string OUTLINE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"},
        "comments": {"type": "boolean", "description": "Also the first line of each documentation comment"}
    },
    "required": ["file"],
    "additionalProperties": false
}`;

private enum string OUTLINE_SCHEMA = `{
    "type": "object",
    "properties": {
        "module": {"type": "string"},
        "documentation": {"type": "string", "description": "The comment of the module"},
        "count": {"type": "integer", "description": "All declarations of the file"},
        "declarations": {"type": "array", "description": "In the order of the file, at most 1000", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "detail": {"type": "string", "description": "Parameters, type, base classes"},
                "protection": {"type": "string", "description": "Missing if it is public"},
                "attributes": {"type": "string", "description": "Other attributes, e.g. static const"},
                "comment": {"type": "string", "description": "The first line of its documentation, if comments were asked for"},
                "container": {"type": "string", "description": "The declaration it is in, e.g. a class; missing at module level"},
                "line": {"type": "integer", "description": "From 1"},
                "lastLine": {"type": "integer"}
            },
            "required": ["name", "kind", "line", "lastLine"]
        }}
    },
    "required": ["module", "count", "declarations"]
}`;

private enum string OVERVIEW_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "module": {"type": "string", "description": "A module, or a package for all modules in it: std.stdio, std.algorithm, app.shapes"},
        "library": {"type": "string", "description": "Instead: all modules of a project of the workspace or a DUB package it uses, by its name in workspace_info; in the version the project uses. With its subpackages, or only one of them: a:b"}
    },
    "additionalProperties": false
}`;

private enum string OVERVIEW_SCHEMA = `{
    "type": "object",
    "properties": {
        "version": {"type": "string", "description": "Of the library"},
        "content": {"type": "string", "enum": ["all", "without members", "only names", "only modules", "only module names"],
            "description": "What fits into one answer: all public declarations, those at module level, only their names, none, or also no files and comments of the modules. Ask for one of the modules to see more"},
        "truncated": {"type": "boolean", "description": "True: not even the names of all modules fit; ask for a package of them"},
        "count": {"type": "integer", "description": "All modules that were found"},
        "modules": {"type": "array", "description": "Sorted by name", "items": {
            "type": "object",
            "properties": {
                "module": {"type": "string"},
                "file": {"type": "string"},
                "documentation": {"type": "string", "description": "The comment of the module, if there are several only its first paragraph"},
                "publicImports": {"type": "array", "items": {"type": "string"}, "description": "Modules whose declarations it offers, too"},
                "count": {"type": "integer", "description": "All its public declarations, with members"},
                "names": {"type": "array", "items": {"type": "string"}, "description": "Instead of declarations, if only names fit: those at module level, each once"},
                "declarations": {"type": "array", "description": "In the order of the file; members come after their type", "items": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string"},
                        "kind": {"type": "string"},
                        "detail": {"type": "string", "description": "Parameters, type, base classes"},
                        "attributes": {"type": "string", "description": "E.g. static const"},
                        "comment": {"type": "string", "description": "The first paragraph of its documentation"},
                        "container": {"type": "string", "description": "The declaration it is in, e.g. a class; missing at module level"},
                        "members": {"type": "integer", "description": "The number of public members that are left out"},
                        "line": {"type": "integer", "description": "From 1"}
                    },
                    "required": ["name", "kind", "line"]
                }}
            },
            "required": ["module", "count"]
        }}` ~ SKIPPED_PROPERTY ~ `
    },
    "required": ["content", "count", "modules"]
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
            tool("find_symbol", "Find symbol", "Finds types, functions, variables, constants and enum members by name in the"
                ~ " workspace, its libraries and the standard library. The first call can take some seconds.", FIND_INPUT_SCHEMA,
                FOUND_SCHEMA, &findSymbol),
            tool("find_derived", "Derived classes, overriding methods", "The classes and interfaces derived from one, directly or not, or the"
                ~ " methods that override one, in the workspace, its libraries and the standard library. Classes declared in functions or by"
                ~ " mixins aren't found. The first call can take some seconds.", DERIVED_INPUT_SCHEMA, DERIVED_SCHEMA, &findDerived),
            tool("get_source", "Source of a declaration", "The source of a function, type or other declaration by its name, with its"
                ~ " comments and all overloads, without reading the whole file. Also in libraries and the standard library. The first"
                ~ " call without a file can take some seconds.", SOURCE_INPUT_SCHEMA, SOURCE_SCHEMA, &getSource),
            tool("file_outline", "File outline", "The declarations of a D file with their lines, types and attributes, and its unit"
                ~ " tests: often enough without reading the file.", OUTLINE_INPUT_SCHEMA, OUTLINE_SCHEMA, &fileOutline),
            tool("overview", "Overview of a module, package or library", "What a module, a package or a library offers: its modules and their public"
                ~ " declarations with the start of their comments. Also for the standard library. Use get_source for a whole comment. The first"
                ~ " call can take some seconds.", OVERVIEW_INPUT_SCHEMA, OVERVIEW_SCHEMA, &overview)
        ];
    }

    private void findDefinition(McpCall call) {
        lookup(call, false, (SymbolLookup found, McpSources sources) { call.succeed(definitionJson(found)); });
    }

    private void getDocumentation(McpCall call) {
        lookup(call, true, (SymbolLookup found, McpSources sources) {
            JSONValue res = definitionJson(found);
            JSONValue[] docs;
            foreach (i, doc; found.documentation)
                if (sources.known.contains(found.documentationFiles[i]))
                    docs ~= JSONValue(validText(doc));
            res["documentation"] = JSONValue(docs);
            call.succeed(res);
        });
    }

    private void findReferences(McpCall call) {
        lookup(call, false, (SymbolLookup found, McpSources sources) {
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
            callbacks.onFinished = () { call.succeed(withSkipped(referencesJson(found, references, skipped), sources)); };
            start(call, _host.mcpDcd.findReferencesTo(_uiThread, sources.importPaths, found.target, sources.files, callbacks));
        });
    }

    /// finds the symbol the call's arguments name; answers the call itself if that fails
    package void lookup(McpCall call, bool withDocumentation,
            void delegate(SymbolLookup, McpSources) found) {
        McpSources sources;
        string file = fileArgument(call, sources);
        if (!file)
            return;
        int line;
        if (!lineArgument(call, line))
            return;
        string name = stringArgument(call, "name");
        if (!name)
            return;
        start(call, _host.mcpDcd.lookupSymbol(_uiThread, sources.importPaths, file, line, name, withDocumentation, sources.files,
            (SymbolLookup result) {
                if (result.error)
                    call.fail(result.error);
                else if (!sources.known.contains(result.target.fileName)) // an import can lead there by a link
                    call.fail("The declaration is in a file that can't be read: " ~ result.target.fileName ~ OUTSIDE);
                else
                    found(result, sources);
            }));
    }

    /// `line`: 0-based. Answers the call and returns false if the argument is missing or wrong
    package static bool lineArgument(McpCall call, out int line) {
        JSONValue* value = "line" in call.arguments;
        if (!value || value.type != JSONType.integer || value.integer < 1 || value.integer > int.max) {
            call.fail("line must be a number from 1");
            return false;
        }
        line = cast(int)value.integer - 1;
        return true;
    }

    private void findSymbol(McpCall call) {
        import std.algorithm : endsWith;
        string name = stringArgument(call, "name");
        if (!name)
            return;
        if (name.endsWith(".")) {
            call.fail("name must end with a name, not with a dot");
            return;
        }
        SymbolGroup group;
        if (JSONValue* kind = "kind" in call.arguments) {
            switch (kind.type == JSONType.string ? kind.str : null) {
                case "type": group = SymbolGroup.type; break;
                case "function": group = SymbolGroup.function_; break;
                case "value": group = SymbolGroup.value; break;
                default:
                    call.fail("kind must be type, function or value");
                    return;
            }
        }
        McpSources sources;
        if (!findSources(call, sources))
            return;
        string[] folders = sources.folders;
        FindSymbolsCallbacks callbacks = {limit: 50, isAllowed: (string file) => !isLinkElsewhere(file, folders)};
        callbacks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
        callbacks.onFound = (IndexedSymbol[] symbols, size_t count) { call.succeed(withSkipped(foundJson(symbols, count), sources)); };
        start(call, _host.mcpDcd.findSymbols(_uiThread, sources.importPaths, sources.files ~ sources.libraryFiles, SymbolQuery(name, group), callbacks));
    }

    private void findDerived(McpCall call) {
        string name = stringArgument(call, "name");
        if (!name)
            return;
        McpSources sources;
        string file;
        if ("file" in call.arguments) {
            file = fileArgument(call, sources);
            if (!file)
                return;
        } else if (!findSources(call, sources))
            return;
        string[] folders = sources.folders;
        FindDerivedCallbacks callbacks = {isAllowed: (string file) => !isLinkElsewhere(file, folders)};
        callbacks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
        callbacks.onFound = (DerivedSymbols found) {
            if (found.error)
                call.fail(found.error);
            else
                call.succeed(withSkipped(derivedJson(found), sources));
        };
        start(call, _host.mcpDcd.findDerived(_uiThread, sources.importPaths, sources.files ~ sources.libraryFiles, SymbolQuery(name), file, callbacks));
    }

    private void getSource(McpCall call) {
        import std.array : join;
        string name = stringArgument(call, "name");
        if (!name)
            return;
        McpSources sources;
        immutable bool inFile = ("file" in call.arguments) !is null;
        if (inFile) {
            string file = fileArgument(call, sources);
            if (!file)
                return;
            sources = McpSources([file]);
        } else if (!findSources(call, sources))
            return;
        FindSymbolsCallbacks callbacks = {limit: 20};
        if (!inFile) { // one file has been checked
            string[] folders = sources.folders;
            callbacks.isAllowed = (string file) => !isLinkElsewhere(file, folders);
        }
        callbacks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
        callbacks.onSources = (SymbolSource[] found, size_t count) {
            if (count)
                call.succeed(withSkipped(sourcesJson(found, count), sources));
            else
                call.fail("There is no declaration " ~ name ~ (inFile ? " in " ~ sources.files[0] : "")
                    ~ ". Upper and lower case count; find_symbol finds similar names. Local declarations aren't found"
                    ~ (sources.skippedFolders.length ? ". Not searched: " ~ sources.skippedFolders.join(", ") ~ OUTSIDE : ""));
        };
        start(call, _host.mcpDcd.findSymbols(_uiThread, sources.importPaths, sources.files ~ sources.libraryFiles, SymbolQuery(name), callbacks));
    }

    private void fileOutline(McpCall call) {
        import std.file : read;
        McpSources sources;
        string file = fileArgument(call, sources);
        if (!file)
            return;
        bool comments;
        if (JSONValue* c = "comments" in call.arguments) {
            if (c.type != JSONType.true_ && c.type != JSONType.false_) {
                call.fail("comments must be true or false");
                return;
            }
            comments = c.type == JSONType.true_;
        }
        string text;
        try {
            text = validText(withoutByteOrderMark(cast(string)read(file)));
        } catch (Exception e) {
            call.fail(e.msg);
            return;
        }
        start(call, _host.mcpDcd.fileOutline(_uiThread, file, text,
            (FileOutline outline) { call.succeed(outlineJson(outline, comments)); }));
    }

    private void overview(McpCall call) {
        immutable bool ofLibrary = ("library" in call.arguments) !is null;
        if (ofLibrary == (("module" in call.arguments) !is null)) {
            call.fail("Either module or library is needed");
            return;
        }
        string name = stringArgument(call, ofLibrary ? "library" : "module");
        if (!name)
            return;
        McpSources sources;
        if (!findSources(call, sources))
            return;
        string[] files = sources.files ~ sources.libraryFiles, importPaths = sources.importPaths;
        string[] skipped = sources.skippedFolders;
        string libraryVersion;
        if (ofLibrary) {
            string[] names;
            Project library = findLibrary(name, names);
            if (!library) {
                import std.array : join;
                call.fail("The workspace has no project and uses no DUB package " ~ name ~ ". There are: " ~ names.join(", "));
                return;
            }
            filesOf(library, sources, files, importPaths, skipped);
            libraryVersion = library.dependencyVersion;
        }
        string[] folders = sources.folders;
        OverviewCallbacks callbacks = {isAllowed: (string file) => !isLinkElsewhere(file, folders)};
        callbacks.onProgress = (size_t done, size_t total) { call.progress(countText(done, total)); };
        callbacks.onFound = (ModuleOverview[] modules) {
            if (!ofLibrary)
                modules = withoutOtherVersions(modules, sources.files);
            if (!modules.length) {
                import std.array : join;
                call.fail((ofLibrary ? "No D source files of " ~ name ~ " were found"
                    : "There is no module or package " ~ name ~ " in the workspace, its libraries and the standard library. Upper and lower case"
                        ~ " count; for the name of a DUB package use library")
                    ~ (skipped.length ? ". Not searched: " ~ skipped.join(", ") ~ OUTSIDE : ""));
                return;
            }
            JSONValue res = overviewJson(modules);
            if (libraryVersion.length)
                res["version"] = JSONValue(validText(libraryVersion));
            call.succeed(withSkipped(res, sources));
        };
        start(call, _host.mcpDcd.overview(_uiThread, importPaths, files, ofLibrary ? null : name, callbacks));
    }

    private static ModuleOverview[] withoutOtherVersions(ModuleOverview[] modules, string[] workspaceFiles) {
        bool[string] own;
        foreach (f; workspaceFiles)
            own[fileKey(f)] = true;
        return withoutCopies(modules, (string file) => (fileKey(file) in own) !is null);
    }

    /// the project or DUB package `name`, also a subpackage of one, first as the startup project uses it; `names`: all packages there are
    private Project findLibrary(string name, out string[] names) {
        import std.algorithm : canFind;
        import std.utf : toUTF8;
        Project[] projects = _host.mcpWorkspace.projects;
        if (Project startup = _host.mcpWorkspace.startupProject)
            projects = startup ~ projects;
        Project found;
        void find(Project p) {
            if (!found && p.packageName.toUTF8 == name)
                found = p;
            foreach (sub; p.subPackages)
                find(sub);
        }
        void add(Project p) {
            find(p);
            if (!names.canFind(p.packageName.toUTF8))
                names ~= p.packageName.toUTF8;
        }
        foreach (p; projects)
            if (!p.isDependency)
                add(p);
        foreach (p; projects)
            foreach (d; p.dependencies)
                add(d);
        return found;
    }

    /// the D files that belong to a library: `files` and those in `folders`. `skipped`: its folders that can't be read, too
    private static void filesOf(Project library, const ref McpSources sources, out string[] files, out string[] folders,
            ref string[] skipped) {
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any, canFind;
        import std.file : exists;
        import std.path : dirName;
        string[] allFolders, namedFiles;
        library.allSources(allFolders, namedFiles);
        bool isKnown(string folder) {
            if (sources.known.contains(folder))
                return true;
            if (folder.exists && !skipped.any!(s => isInFolder(normalizedFileName(folder), s)))
                skipped ~= normalizedFileName(folder);
            return false;
        }
        foreach (folder; allFolders)
            if (isKnown(folder))
                folders ~= folder;
        foreach (f; sources.files)
            if (folders.any!(p => isInFolder(f, normalizedFileName(p))))
                files ~= f;
        foreach (f; namedFiles)
            if (isKnown(f.dirName) && !files.canFind!(other => sameFile(other, normalizedFileName(f))))
                files ~= normalizedFileName(f);
    }

    package static void start(McpCall call, DCDTask task) {
        call.onCancel = () { task.cancel(); };
    }

    private bool findSources(McpCall call, out McpSources sources) {
        import std.algorithm : filter;
        import std.array : array;
        if (!_host.mcpWorkspace) {
            call.fail("No workspace is open in DlangIDE");
            return false;
        }
        sources = _host.mcpSources;
        string[] folders = sources.folders;
        sources.files = sources.files.filter!(f => !isLinkElsewhere(f, folders)).array;
        return true;
    }

    /// the normalized name of the call's `file`; answers the call and returns null if it isn't a D file of the workspace
    /// or its libraries: the agent can't read other files through the IDE. Also gives what to search
    package string fileArgument(McpCall call, out McpSources sources) {
        import std.algorithm : canFind;
        import std.file : exists, isFile;
        import std.path : absolutePath;
        string file = stringArgument(call, "file");
        if (!file || !findSources(call, sources))
            return null;
        file = normalizedFileName(absolutePath(file, normalizedFileName(_host.mcpWorkspace.dir)));
        string[] folders = sources.folders;
        if (!exists(file) && isSourceFileIn(file, folders)) {
            call.fail("There is no file " ~ file);
            return null;
        }
        string found = fileInFolders(file, folders);
        if (!found || !isFile(found)) {
            call.fail("Not a D source file of the workspace or of a library it uses: " ~ file ~ OUTSIDE);
            return null;
        }
        file = found;
        if (!sources.files.canFind!(f => sameFile(f, file)))
            sources.files ~= file; // a new one, maybe
        return file;
    }

}

/// answers the call and returns null if the argument is missing, empty or no string
package string stringArgument(McpCall call, string name) {
    JSONValue* value = name in call.arguments;
    if (value && value.type == JSONType.string && value.str.length)
        return value.str;
    call.fail(name ~ " must be a string that isn't empty");
    return null;
}

/// the end of a message
package enum string OUTSIDE = ". Folders outside of the projects count only if they belonged to them when the workspace was opened: the user has"
    ~ " to open it again after adding one";

/// a result with the folders that weren't searched, if there are some
package JSONValue withSkipped(JSONValue result, const ref McpSources sources) {
    import std.algorithm : map;
    import std.array : array;
    if (sources.skippedFolders.length)
        result["skippedFolders"] = JSONValue(sources.skippedFolders.map!(f => validText(f)).array);
    return result;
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

/// a symbolic link to a place outside of the `folders`, or one that can't be followed
package bool isLinkElsewhere(string file, string[] folders) {
    import std.file : isSymlink;
    try {
        return isSymlink(file) && !fileInFolders(file, folders);
    } catch (Exception e) {
        return false; // the file is gone: reading it fails, too
    }
}

package string countText(size_t done, size_t total) {
    import std.conv : to;
    return done.to!string ~ " of " ~ total.to!string ~ " files";
}

package JSONValue placeJson(string file, int line, int column, string text) {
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

private JSONValue symbolJson(const IndexedSymbol s) {
    JSONValue res = ["name": JSONValue(validText(s.name)), "kind": JSONValue(kindName(s.kind)),
        "container": JSONValue(validText(s.container)), "file": JSONValue(validText(s.fileName)), "line": JSONValue(s.line + 1)];
    if (s.detail.length)
        res["detail"] = JSONValue(validText(s.detail));
    return res;
}

private JSONValue foundJson(IndexedSymbol[] symbols, size_t count) {
    import std.algorithm : map;
    import std.array : array;
    return JSONValue(["count": JSONValue(cast(long)count), "symbols": JSONValue(symbols.map!symbolJson.array)]);
}

private JSONValue derivedJson(DerivedSymbols found) {
    enum size_t MAX_DERIVED = 200;
    JSONValue[] list;
    foreach (d; found.derived[0 .. $ < MAX_DERIVED ? $ : MAX_DERIVED]) {
        JSONValue j = symbolJson(d.symbol);
        j["base"] = JSONValue(validText(d.base));
        j["direct"] = JSONValue(d.direct);
        if (d.uncertain)
            j["uncertain"] = JSONValue(true);
        list ~= j;
    }
    return JSONValue(["symbol": symbolJson(found.base), "count": JSONValue(cast(long)found.derived.length), "derived": JSONValue(list)]);
}

/// more isn't sent in one answer
private enum size_t MAX_SOURCE = 60_000;

private JSONValue sourcesJson(SymbolSource[] sources, size_t count) {
    import std.array : replace;
    import std.string : lastIndexOf;
    JSONValue[] list;
    size_t left = MAX_SOURCE;
    foreach (s; sources) {
        string text = s.text.replace("\r\n", "\n");
        immutable bool truncated = text.length > left;
        if (truncated) {
            ptrdiff_t end = text[0 .. left].lastIndexOf('\n');
            text = text[0 .. end > 0 ? end : 0];
        }
        left -= text.length;
        JSONValue j = symbolJson(s.symbol);
        j["firstLine"] = JSONValue(s.firstLine + 1);
        j["lastLine"] = JSONValue(s.lastLine + 1);
        j["source"] = JSONValue(validText(text));
        if (truncated)
            j["truncated"] = JSONValue(true);
        list ~= j;
    }
    return JSONValue(["count": JSONValue(cast(long)count), "declarations": JSONValue(list)]);
}

/// the public declarations of the modules, as much as fits into one answer
private JSONValue overviewJson(ModuleOverview[] modules) {
    import std.algorithm : sort, SwapStrategy;
    import std.traits : EnumMembers;
    modules.sort!((a, b) => a.name < b.name, SwapStrategy.stable);
    size_t size;
    JSONValue res;
    foreach (content; EnumMembers!OverviewContent) {
        res = overviewJson(modules, content, size);
        if (size <= MAX_SOURCE)
            break;
    }
    return res;
}

/// from the most to the least; the values are those in the answer
private enum OverviewContent : string {
    all = "all",
    withoutMembers = "without members",
    names = "only names",
    modules = "only modules",
    moduleNames = "only module names",
}

/// `size`: the approximate length of the result's text; it stops soon after `MAX_SOURCE`
private JSONValue overviewJson(ModuleOverview[] modules, OverviewContent content, out size_t size) {
    enum size_t NAMES = 40; // of the properties
    enum size_t MAX_DOCUMENTATION = 5000;
    static long countAll(const(OutlineSymbol)[] symbols) {
        long res = symbols.length;
        foreach (ref s; symbols)
            res += countAll(s.children);
        return res;
    }
    JSONValue[] declarations;
    void set(ref JSONValue j, string name, string value) {
        if (!value.length)
            return;
        j[name] = JSONValue(validText(value));
        size += name.length + value.length + 6;
    }
    void add(const(OutlineSymbol)[] level, string container) {
        foreach (ref s; level) {
            if (size > MAX_SOURCE)
                return;
            JSONValue j = ["line": JSONValue(s.line + 1)];
            size += 12;
            set(j, "name", s.name);
            set(j, "kind", kindName(s.kind));
            set(j, "detail", s.detail);
            set(j, "attributes", s.attributes);
            set(j, "comment", summaryOf(s.documentation));
            set(j, "container", container);
            if (content == OverviewContent.withoutMembers && s.children.length)
                j["members"] = JSONValue(countAll(s.children));
            declarations ~= j;
            if (content == OverviewContent.all)
                add(s.children, container.length ? container ~ "." ~ s.name : s.name);
        }
    }
    string[] names(const(OutlineSymbol)[] symbols) {
        string[] res;
        bool[string] seen; // overloads
        foreach (ref s; symbols)
            if (s.name !in seen) {
                seen[s.name] = true;
                res ~= validText(s.name);
                size += s.name.length + 3;
            }
        return res;
    }
    JSONValue[] list;
    foreach (ref m; modules) {
        if (size > MAX_SOURCE)
            break;
        JSONValue j = ["count": JSONValue(countAll(m.symbols))];
        size += NAMES;
        set(j, "module", m.name);
        if (content == OverviewContent.moduleNames) {
            list ~= j;
            continue;
        }
        set(j, "file", m.fileName);
        set(j, "documentation", modules.length == 1 ? shortened(m.documentation, MAX_DOCUMENTATION) : summaryOf(m.documentation));
        if (m.publicImports.length) {
            j["publicImports"] = JSONValue(m.publicImports);
            foreach (name; m.publicImports)
                size += name.length + 3;
        }
        final switch (content) {
            case OverviewContent.all:
            case OverviewContent.withoutMembers:
                declarations = null;
                add(m.symbols, null);
                j["declarations"] = JSONValue(declarations);
                break;
            case OverviewContent.names:
                j["names"] = JSONValue(names(m.symbols));
                break;
            case OverviewContent.modules:
            case OverviewContent.moduleNames:
                break;
        }
        list ~= j;
    }
    JSONValue res = ["content": JSONValue(cast(string)content), "count": JSONValue(cast(long)modules.length), "modules": JSONValue(list)];
    if (list.length < modules.length)
        res["truncated"] = JSONValue(true);
    return res;
}

private JSONValue outlineJson(FileOutline outline, bool comments) {
    enum size_t MAX = 1000;
    JSONValue[] list;
    long count;
    import std.string : lineSplitter;
    void add(OutlineSymbol[] level, string container) {
        foreach (s; level) {
            count++;
            if (list.length < MAX) {
                JSONValue j = ["name": JSONValue(validText(s.name)), "kind": JSONValue(kindName(s.kind)),
                    "line": JSONValue(s.line + 1), "lastLine": JSONValue(s.lastLine + 1)];
                if (s.detail.length)
                    j["detail"] = JSONValue(validText(s.detail));
                if (s.protection.length)
                    j["protection"] = JSONValue(validText(s.protection));
                if (s.attributes.length)
                    j["attributes"] = JSONValue(validText(s.attributes));
                if (comments && s.documentation.length)
                    j["comment"] = JSONValue(validText(s.documentation.lineSplitter.front));
                if (container.length)
                    j["container"] = JSONValue(validText(container));
                list ~= j;
            }
            add(s.children, container.length ? container ~ "." ~ s.name : s.name);
        }
    }
    add(outline.symbols, null);
    JSONValue res = ["module": JSONValue(validText(outline.moduleName)), "count": JSONValue(count), "declarations": JSONValue(list)];
    if (outline.documentation.length)
        res["documentation"] = JSONValue(validText(outline.documentation));
    return res;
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
        case OutlineKind.unittest_: return "unit test";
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
    type.protection = "private";
    type.documentation = "Runs it.\nMore.";
    r = outlineJson(FileOutline("app", null, [type]), true);
    assert(r["module"].str == "app" && !("documentation" in r) && r["declarations"][0]["protection"].str == "private");
    assert(r["declarations"][0]["comment"].str == "Runs it." && !("comment" in outlineJson(FileOutline("app", null, [type]), false)["declarations"][0]));
    assert(r["count"].integer == 2 && r["declarations"][1]["container"].str == "App");
    assert(r["declarations"][1]["line"].integer == 5 && !("container" in r["declarations"][0]));
    r.toString(); // invalid UTF-8 is replaced

    r = overviewJson([ModuleOverview("b", "/b.d", "B.\n\nMore.", ["c"], [type]), ModuleOverview("a", "/a.d")]);
    assert(r["content"].str == "all" && r["count"].integer == 2 && r["modules"][0]["module"].str == "a" && !r["modules"][0]["declarations"].array.length);
    assert(r["modules"][1]["documentation"].str == "B." && r["modules"][1]["publicImports"][0].str == "c" && r["modules"][1]["count"].integer == 2);
    assert(r["modules"][1]["declarations"][0]["comment"].str == "Runs it. More." && r["modules"][1]["declarations"][1]["container"].str == "App");
    r.toString();
    assert(overviewJson([ModuleOverview("b", "/b.d", "B.\n\nMore.")])["modules"][0]["documentation"].str == "B.\n\nMore.");
    type.children = null;
    foreach (i; 0 .. 2000)
        type.children ~= method;
    r = overviewJson([ModuleOverview("b", "/b.d", null, null, [type])]);
    assert(r["content"].str == "without members" && r["modules"][0]["declarations"].array.length == 1 && r["modules"][0]["count"].integer == 2001);
    assert(r["modules"][0]["declarations"][0]["members"].integer == 2000);
    r = overviewJson([ModuleOverview("b", "/b.d", null, null, type.children)]);
    assert(r["content"].str == "only names" && !("declarations" in r["modules"][0]) && r["modules"][0]["count"].integer == 2000);
    assert(r["modules"][0]["names"].array.length == 1 && r["modules"][0]["names"][0].str == "run");
    ModuleOverview[] many;
    foreach (i; 0 .. 500)
        many ~= ModuleOverview("module", "/a/b/c.d", "Text");
    foreach (ref m; many)
        m.symbols = [type, type, type, method];
    foreach (i, ref m; many)
        foreach (k; 0 .. 30)
            m.symbols ~= OutlineSymbol("name" ~ cast(char)('a' + k));
    r = overviewJson(many);
    assert(r["content"].str == "only modules" && !("names" in r["modules"][0]) && r["modules"][499]["file"].str == "/a/b/c.d" && !("truncated" in r));
    many ~= many;
    r = overviewJson(many);
    assert(r["content"].str == "only module names" && r["modules"].array.length == 1000 && !("file" in r["modules"][0]) && !("truncated" in r));
    foreach (i; 0 .. 3)
        many ~= many;
    r = overviewJson(many);
    assert(r["count"].integer == 8000 && r["modules"].array.length < 2000 && r["modules"].array.length > 1000 && r["truncated"].boolean);

    SymbolSource source = {symbol: IndexedSymbol("f", OutlineKind.function_, "()", "m", "/m.d", 4, 5), text: "/// \xFF\r\nvoid f() {}", firstLine: 3, lastLine: 4};
    r = sourcesJson([source], 7);
    assert(r["count"].integer == 7 && r["declarations"][0]["source"].str == "/// \uFFFD\nvoid f() {}");
    assert(r["declarations"][0]["line"].integer == 5 && r["declarations"][0]["firstLine"].integer == 4 && !("truncated" in r["declarations"][0]));
    source.text = "1234567\n";
    while (source.text.length < MAX_SOURCE)
        source.text ~= source.text;
    r = sourcesJson([source, source], 2);
    assert(r["declarations"][0]["source"].str.length == MAX_SOURCE - 1 && r["declarations"][0]["truncated"].boolean);
    assert(r["declarations"][1]["source"].str.length == 0 && r["declarations"][1]["truncated"].boolean);
}
