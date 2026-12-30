/// The tool `format` of the MCP server (#854): it formats a D file of the workspace's projects with dfmt
module dlangide.mcp.format;

import dlangide.mcp.folders : McpSources;
import dlangide.mcp.server;
import dlangide.mcp.session : McpHost;
import dlangide.mcp.symbols : stringArgument;
import dlangide.tools.d.formatcode;
import std.json;

private enum string INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string", "description": "D source file of a project of the workspace"},
        "firstLine": {"type": "integer", "minimum": 1, "description": "Only the code from this line on, from 1"},
        "lastLine": {"type": "integer", "minimum": 1, "description": "Only the code up to this line"}
    },
    "required": ["file"],
    "additionalProperties": false
}`;

private enum string SCHEMA = `{
    "type": "object",
    "properties": {
        "file": {"type": "string"},
        "changed": {"type": "boolean", "description": "False: it was formatted already"},
        "firstLine": {"type": "integer", "description": "The first line that changed, from 1; missing without a change"},
        "lastLine": {"type": "integer", "description": "The last line that changed, in the new text"},
        "syntaxError": {
            "type": "object",
            "description": "The parser doesn't understand this line, which is one of the new text. The file was formatted, but the code around it can look wrong",
            "properties": {"line": {"type": "integer"}, "message": {"type": "string"}},
            "required": ["line", "message"]
        }
    },
    "required": ["file", "changed"]
}`;

/// used in the UI thread
final class McpFormatTool {
    private McpHost _host;

    this(McpHost host) {
        _host = host;
    }

    @property McpTool[] tools() {
        McpTool format = {name: "format", title: "Format D code",
            description: "Formats a D file, or some of its lines, with dfmt in the style of the project's .editorconfig, else in the style set in"
                ~ " the IDE. Only spaces and line breaks change: if dfmt would change anything else, nothing is changed. The file is"
                ~ " read and saved on the disk.",
            inputSchema: INPUT_SCHEMA, outputSchema: SCHEMA, access: McpAccess.edit, run: &run};
        return [format];
    }

    private void run(McpCall call) {
        import std.conv : to;
        string file = stringArgument(call, "file");
        if (!file)
            return;
        int first = 1, last = int.max;
        if (string error = readLines(call.arguments, first, last)) {
            call.fail(error);
            return;
        }
        McpSources sources;
        string error;
        file = _host.mcpEditableFile(file, sources, error);
        if (!file) {
            call.fail(error);
            return;
        }
        FormattedFile formatted;
        try {
            error = _host.mcpChangeFile(file, (string text) {
                formatted = formatFile(text, file, _host.mcpFormatDefaults, first - 1, last - 1);
                return formatted.text;
            });
        } catch (Exception e) {
            // from dfmt; without an answer the agent would wait
            error = "Not changed: the file can't be formatted: " ~ e.msg;
        }
        if (!error && formatted.lineCount >= 0)
            error = "Not changed: the file has only " ~ formatted.lineCount.to!string ~ " lines";
        immutable string line = formatted.result.line.to!string;
        if (!error && formatted.result.error == FormatError.codeChanged)
            error = "Not changed: dfmt would change more than spaces and line breaks in line " ~ line;
        else if (!error && formatted.result.error)
            error = "Not changed: the code can't be read" ~ (formatted.result.line ? ", line " ~ line ~ ": " ~ formatted.result.message : "");
        if (error) {
            call.fail(error);
            return;
        }
        JSONValue res = ["file": JSONValue(validText(file)), "changed": JSONValue(formatted.text !is null)];
        if (formatted.text) {
            res["firstLine"] = JSONValue(formatted.firstLine + 1);
            res["lastLine"] = JSONValue(formatted.lastLine + 1);
        }
        if (formatted.result.line)
            res["syntaxError"] = JSONValue(["line": JSONValue(formatted.result.line), "message": JSONValue(validText(formatted.result.message))]);
        call.succeed(res);
    }
}

/// `firstLine` and `lastLine` of the call; returns what is wrong with them, null if nothing is
private string readLines(JSONValue arguments, ref int first, ref int last) {
    static bool read(JSONValue arguments, string name, ref int line) {
        const(JSONValue)* value = name in arguments;
        if (!value)
            return true;
        if (value.type != JSONType.integer || value.integer < 1 || value.integer > int.max)
            return false;
        line = cast(int)value.integer;
        return true;
    }
    if (!read(arguments, "firstLine", first) || !read(arguments, "lastLine", last))
        return "firstLine and lastLine must be line numbers, from 1";
    return first > last ? "firstLine must not be greater than lastLine" : null;
}

unittest {
    foreach (schema; [INPUT_SCHEMA, SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");
    int first = 1, last = int.max;
    assert(!readLines(parseJSON(`{}`), first, last) && first == 1 && last == int.max);
    assert(!readLines(parseJSON(`{"firstLine": 2, "lastLine": 2}`), first, last) && first == 2 && last == 2);
    foreach (wrong; [`{"firstLine": 0}`, `{"lastLine": "3"}`, `{"firstLine": 3, "lastLine": 2}`, `{"lastLine": 1.5}`]) {
        first = 1;
        last = int.max;
        assert(readLines(parseJSON(wrong), first, last), wrong);
    }
}
