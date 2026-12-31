/// The tool `complete` of the MCP server (#807): what can follow a piece of code, without writing it into a file
module dlangide.mcp.completion;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.mcp.symbols : McpSymbolTools, stringArgument;
import dlangide.tools.d.codecompletion;
import dlangui.core.events : CustomEventTarget;
import std.json;

private enum size_t MAX_ITEMS = 100;

private enum string INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of the workspace or of a library it uses"},
        "line": {"type": "integer", "minimum": 1, "description": "The code is looked at as if it was in front of this line, from 1; the file isn't changed"},
        "code": {"type": "string", "description": "Code that ends where something is to follow: shape. or shape.ar for members, area( for the parameters of a function, import std. for modules. It can have several lines: auto s = makeShape(); s."}
    },
    "required": ["file", "line", "code"],
    "additionalProperties": false
}`;

private enum string SCHEMA = `{
    "type": "object",
    "properties": {
        "signatures": {"type": "boolean", "description": "True: the items are the signatures of what is called; false: names that can follow"},
        "count": {"type": "integer", "description": "All that were found; 0 also if the type of the code before the dot isn't known"},
        "items": {"type": "array", "description": "At most 100: first the members or names of the place itself, then other functions that can be called like a member. A function can have more overloads: code that ends with name( gives all", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "detail": {"type": "string", "description": "Type and name, or the signature"},
                "comment": {"type": "string", "description": "The first paragraph of its documentation"}
            },
            "required": ["name"]
        }},
        "functionsLeftOut": {"type": "integer", "description": "The number of other functions that can be called like a member, e.g. map for an array: give the first letters of a name to see them. Missing if there are none"}
    },
    "required": ["signatures", "count", "items"]
}`;

/// used in the UI thread
final class McpCompletionTool {
    private McpHost _host;
    private CustomEventTarget _uiThread;
    private McpSymbolTools _symbols;

    this(McpHost host, CustomEventTarget uiThread, McpSymbolTools symbols) {
        _host = host;
        _uiThread = uiThread;
        _symbols = symbols;
    }

    @property McpTool tool() {
        McpTool res = {name: "complete", title: "Complete code",
            description: "What can follow a piece of D code at a line of a file: the members of a value or type with their types, the"
                ~ " parameters of a function, names that begin with some letters, modules. For code that isn't written yet: the code is"
                ~ " only looked at, no file is changed. Members can be private. Files are read as they are saved.",
            inputSchema: INPUT_SCHEMA, outputSchema: SCHEMA, access: McpAccess.read, run: &run};
        return res;
    }

    private void run(McpCall call) {
        import std.string : strip;
        McpSources sources;
        string file = _symbols.fileArgument(call, sources);
        int line;
        if (!file || !McpSymbolTools.lineArgument(call, line))
            return;
        string code = stringArgument(call, "code");
        if (!code)
            return;
        if (!code.strip.length) {
            call.fail("code must have more than white space: all names there are would fit");
            return;
        }
        McpSymbolTools.start(call, _host.mcpDcd.completeCode(_uiThread, sources.importPaths, file, line, code, sources.files,
            (CodeCompletions found) {
                if (found.error)
                    call.fail(found.error);
                else
                    call.succeed(resultJson(found, allowed(found.items, sources)));
            }));
    }

    /// without those declared in files that can't be read: an import can lead there by a link
    private static CodeCompletion[] allowed(CodeCompletion[] items, McpSources sources) {
        bool[string] known;
        CodeCompletion[] res;
        foreach (i; items) {
            if (i.fileName.length && i.fileName !in known)
                known[i.fileName] = sources.known.contains(i.fileName);
            if (!i.fileName.length || known[i.fileName])
                res ~= i;
        }
        return res;
    }
}

private JSONValue resultJson(CodeCompletions found, CodeCompletion[] items) {
    JSONValue[] list;
    foreach (i; items[0 .. $ < MAX_ITEMS ? $ : MAX_ITEMS]) {
        JSONValue j = ["name": JSONValue(validText(i.name))];
        void set(string name, string value) {
            if (value.length)
                j[name] = JSONValue(validText(value));
        }
        if (!found.signatures)
            set("kind", kindName(i.kind));
        set("detail", i.detail);
        set("comment", i.comment);
        list ~= j;
    }
    JSONValue res = ["signatures": JSONValue(found.signatures), "count": JSONValue(cast(long)items.length), "items": JSONValue(list)];
    if (found.functionsLeftOut)
        res["functionsLeftOut"] = JSONValue(cast(long)found.functionsLeftOut);
    return res;
}

private string kindName(char kind) {
    import dsymbol.symbol : CompletionKind;
    switch (kind) {
        case CompletionKind.className: return "class";
        case CompletionKind.interfaceName: return "interface";
        case CompletionKind.structName: return "struct";
        case CompletionKind.unionName: return "union";
        case CompletionKind.variableName: return "variable";
        case CompletionKind.memberVariableName: return "member variable";
        case CompletionKind.keyword: return "keyword";
        case PROPERTY_KIND: return "property";
        case CompletionKind.functionName: return "function";
        case CompletionKind.ufcsName: return "function called like a member";
        case CompletionKind.enumName: return "enum";
        case CompletionKind.enumMember: return "enum member";
        case CompletionKind.packageName: return "package";
        case CompletionKind.moduleName: return "module";
        case CompletionKind.aliasName: return "alias";
        case CompletionKind.templateName: return "template";
        case CompletionKind.mixinTemplateName: return "mixin template";
        case CompletionKind.variadicTmpParam:
        case CompletionKind.typeTmpParam: return "template parameter";
        default: return null; // DCD's own ones
    }
}

unittest {
    McpTool tool = new McpCompletionTool(null, null, null).tool; // the schemas are JSON
    assert(parseJSON(tool.inputSchema)["type"].str == "object" && parseJSON(tool.outputSchema)["type"].str == "object");
    CodeCompletion[] items;
    foreach (i; 0 .. MAX_ITEMS + 1)
        items ~= CodeCompletion("a\xFF", 'f', "int a()");
    JSONValue r = resultJson(CodeCompletions(null, false, null, 3), items);
    assert(r["count"].integer == MAX_ITEMS + 1 && r["items"].array.length == MAX_ITEMS && r["functionsLeftOut"].integer == 3);
    assert(r["items"][0]["name"].str == "a\uFFFD" && r["items"][0]["kind"].str == "function" && !("comment" in r["items"][0]));
    r = resultJson(CodeCompletions(null, true), items[0 .. 1]);
    assert(r["signatures"].boolean && !("kind" in r["items"][0]) && !("functionsLeftOut" in r));
}
