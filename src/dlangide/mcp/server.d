/**
    The protocol of the MCP server (Model Context Protocol, #807): JSON-RPC messages in, JSON-RPC messages out. It knows
    nothing about threads, pipes or the IDE: see stdio.d and session.d.

    Two eras of the protocol are supported, in the same connection:
    - 2026-07-28: no handshake, each request has the protocol version in its `_meta`;
    - 2025-11-25 and 2025-06-18: the client starts with `initialize`.
*/
module dlangide.mcp.server;

import std.json;

/// protocol versions without the `initialize` handshake
immutable string[] MCP_VERSIONS = ["2026-07-28"];
/// protocol versions that start with `initialize`, the latest one first
immutable string[] MCP_HANDSHAKE_VERSIONS = ["2025-11-25", "2025-06-18"];

/// JSON-RPC error codes
enum McpError : int {
    Parse = -32700,
    InvalidRequest = -32600,
    MethodNotFound = -32601,
    InvalidParams = -32602,
    Internal = -32603,
    /// HTTP only: a header and the message don't say the same
    HeaderMismatch = -32020,
    UnsupportedProtocolVersion = -32022,
}

/// a JSON object without members
JSONValue emptyJsonObject() {
    JSONValue[string] members;
    return JSONValue(members);
}

/// what the user lets the agent do; a tool needs one of these
enum McpAccess {
    /// it changes nothing
    read,
    /// it also builds, runs programs and changes the build options
    build,
    /// it also changes files of the projects
    edit,
}

/// true for "read", "build" and "edit"
bool readMcpAccess(string name, out McpAccess access) {
    switch (name) {
        case "read": access = McpAccess.read; return true;
        case "build": access = McpAccess.build; return true;
        case "edit": access = McpAccess.edit; return true;
        default: return false;
    }
}

/// as readMcpAccess() reads it
string mcpAccessName(McpAccess access) {
    final switch (access) {
        case McpAccess.read: return "read";
        case McpAccess.build: return "build";
        case McpAccess.edit: return "edit";
    }
}

/// a message to the client, for a transport that has to know to which one of its messages it belongs
struct McpReply {
    /// one line without the line end; null: no answer will come, as the call was cancelled
    string line;
    /// false: others follow, e.g. after a progress notification
    bool last;
    /// an McpError, 0 for anything else
    int error;
}

/// a tool offered to the agent
struct McpTool {
    string name;
    string title;
    string description;
    /// JSON schemas; `outputSchema` can be null
    string inputSchema = `{"type": "object", "additionalProperties": false}`;
    string outputSchema;
    /// `read`: the agent's program needn't ask the user. The highest one if a tool doesn't say it
    McpAccess access = McpAccess.max;
    /// runs the tool; the call can be answered later
    void delegate(McpCall call) run;
}

/// a running tool call; it is answered once, by `succeed` or `fail`
final class McpCall {
    private McpServer _server;
    private JSONValue _id;
    private bool _modern;
    private bool _done;
    private JSONValue _progressToken;
    private int _progress;
    private string _tool;
    private McpAccess _access;
    private void delegate(McpReply) _reply;
    /// always an object
    JSONValue arguments;
    /// called when the client cancels the call or is gone
    void delegate() onCancel;

    private this(McpServer server, JSONValue id, bool modern, JSONValue arguments, JSONValue progressToken, ref McpTool tool) {
        _progressToken = progressToken;
        _tool = tool.name;
        _access = tool.access;
        _reply = server._reply;
        _server = server;
        _id = id;
        _modern = modern;
        this.arguments = arguments;
    }

    /// answered, or cancelled by the client: nothing is sent any more
    @property bool done() const { return _done; }

    /// answers with an object, as the tool's output schema describes it
    void succeed(JSONValue result) {
        import std.utf : validate;
        string text;
        try {
            text = result.toString(JSONOptions.doNotEscapeSlashes);
            validate(text); // toString() doesn't check it, and the client would refuse the whole message
        } catch (Exception e) { // e.g. a file name that isn't valid UTF-8
            fail("The result can't be sent: " ~ e.msg);
            return;
        }
        finish(text, false, &result);
    }

    /// the tool failed: `message` tells the agent why
    void fail(string message) {
        finish(validText(message), true, null);
    }

    /// the user doesn't allow the tool (any more): fails the call then. For a call that has waited, too
    bool refused() {
        if (_server.isAllowed(_access))
            return false;
        fail("The user doesn't allow " ~ _tool ~ " in " ~ _server._name ~ ": only tools that change "
            ~ (_server.isAllowed(McpAccess.build) ? "no files" : "nothing") ~ ". Don't try to"
            ~ " get around it: ask the user");
        return true;
    }

    /// tells a client that asked for it that the call goes on
    void progress(string message) {
        if (_done || _progressToken.isNull)
            return;
        _progress++; // has to grow; how much there is to do isn't known
        JSONValue params = ["progressToken": _progressToken, "progress": JSONValue(_progress),
            "message": JSONValue(validText(message))];
        _server.send(JSONValue(["jsonrpc": JSONValue("2.0"), "method": JSONValue("notifications/progress"),
            "params": params]), _reply, false);
    }

    private void cancel() {
        _done = true;
        if (onCancel)
            onCancel();
        if (_reply)
            _reply(McpReply(null, true));
    }

    private void finish(string text, bool isError, JSONValue* structured) {
        if (_done)
            return;
        _done = true;
        _server.removeCall(this);
        JSONValue result = emptyJsonObject();
        result["content"] = JSONValue([JSONValue(["type": JSONValue("text"), "text": JSONValue(text)])]);
        result["isError"] = JSONValue(isError);
        if (structured)
            result["structuredContent"] = *structured;
        _server.sendResult(_id, _modern, result, _reply);
    }
}

/// `text` with invalid UTF-8 replaced
string validText(string text) {
    import std.array : appender;
    import std.utf : decode, UTFException, validate;
    try {
        validate(text);
        return text;
    } catch (UTFException e) { // replaced below; byte by byte, as byUTF also drops the character after an invalid one
        auto res = appender!string;
        for (size_t i = 0; i < text.length;) {
            immutable size_t start = i;
            try {
                decode(text, i);
                res ~= text[start .. i];
            } catch (UTFException e2) {
                res ~= "\uFFFD";
                i = start + 1;
            }
        }
        return res.data;
    }
}

unittest {
    assert(validText("\xE4rger \u00E4 a\xFF\nb\xC3") == "\uFFFDrger \u00E4 a\uFFFD\nb\uFFFD" && validText("ok") == "ok" && !validText(null).length);
}

/// handles the messages of one client; not thread safe
final class McpServer {
    private string _name;
    private string _version;
    private string _instructions;
    private void delegate(string line) _send;
    private McpTool[] _tools;
    /// what the user allows, asked for each request: tools above it aren't offered. Null: everything
    McpAccess delegate() allowed;
    /// a client with handshake has the list of tools, for `_listedAccess`
    private bool _listed;
    private McpAccess _listedAccess;
    private McpCall[] _calls;
    /// where the answer to the message that is being handled goes; null: to `_send`
    private void delegate(McpReply) _reply;
    /// the client can be told that the tools changed: messages that answer nothing reach it
    bool canNotify = true;
    /// `initialize` was answered: requests without a protocol version are fine
    private bool _initialized;
    private string _clientName;
    private string _lastTool;
    /// the client gave its name, or a call began or ended
    void delegate() onChange;

    /// as the client gives it, null if it doesn't: for the user
    @property string clientName() const { return _clientName; }
    /// the tool called last, null if there was none
    @property string lastTool() const { return _lastTool; }
    /// true while a call isn't answered
    @property bool busy() const { return _calls.length > 0; }

    private void changed() {
        if (onChange)
            onChange();
    }

    private void readClientInfo(const(JSONValue)* info) {
        if (!info || info.type != JSONType.object)
            return;
        foreach (key; ["title", "name"]) {
            if (const(JSONValue)* name = key in *info) {
                if (name.type == JSONType.string && name.str.length) {
                    if (_clientName != name.str) {
                        _clientName = name.str;
                        changed();
                    }
                    return;
                }
            }
        }
    }

    /// `send` gets each message, one line without the line end
    this(string name, string version_, string instructions, void delegate(string line) send) {
        _name = name;
        _version = version_;
        _instructions = instructions;
        _send = send;
    }

    void addTool(McpTool tool) {
        _tools ~= tool;
    }

    private bool isAllowed(McpAccess access) {
        return !allowed || access <= allowed();
    }

    /// to be called now and then: tells the client if the user allows more or less than when it asked for the tools
    void checkAllowed() {
        if (!_listed || !allowed || !canNotify)
            return; // a client without handshake asks again by itself, see addCacheHints()
        McpAccess now = allowed();
        if (now == _listedAccess)
            return;
        _listedAccess = now;
        send(JSONValue(["jsonrpc": JSONValue("2.0"), "method": JSONValue("notifications/tools/list_changed")]));
    }

    /// handles a line received from the client. `reply` gets what belongs to it, also later; null: `send` gets it
    void receive(string line, void delegate(McpReply) reply = null) {
        import std.string : strip;
        import std.utf : UTFException, validate;
        _reply = reply;
        scope(exit) _reply = null;
        JSONValue message;
        try {
            validate(line);
            if (!line.strip.length)
                return;
            message = parseJSON(line, 200);
        } catch (UTFException e) {
            sendError(JSONValue(null), McpError.Parse, "The message isn't valid UTF-8");
            return;
        } catch (Exception e) { // not only JSONException: a number that is too large is a ConvException
            sendError(JSONValue(null), McpError.Parse, "The message isn't valid JSON: " ~ e.msg);
            return;
        }
        if (message.type != JSONType.object) {
            sendError(JSONValue(null), McpError.InvalidRequest, "The message isn't a JSON object");
            return;
        }
        JSONValue* id = "id" in message;
        JSONValue* method = "method" in message;
        if (!method && id && ("result" in message || "error" in message))
            return; // a response: this server sends no requests
        bool validId = id && (id.type == JSONType.string || id.type == JSONType.integer || id.type == JSONType.uinteger);
        if (!method || method.type != JSONType.string || (id && !validId)) {
            sendError(validId ? *id : JSONValue(null), McpError.InvalidRequest, "The message isn't a valid request");
            return;
        }
        JSONValue params = emptyJsonObject();
        if (JSONValue* p = "params" in message) {
            if (p.type != JSONType.object) {
                if (id)
                    sendError(*id, McpError.InvalidParams, "params must be an object");
                return;
            }
            params = *p;
        }
        if (id)
            handleRequest(*id, method.str, params);
        else
            handleNotification(method.str, params);
    }

    /// the client is gone: running calls aren't answered
    void close() {
        McpCall[] calls = _calls;
        _calls = null;
        foreach (call; calls)
            call.cancel();
        changed();
    }

    private void handleNotification(string method, JSONValue params) {
        if (method != "notifications/cancelled")
            return;
        if (JSONValue* id = "requestId" in params) {
            foreach (call; _calls) {
                if (call._id == *id) {
                    removeCall(call);
                    call.cancel();
                    return;
                }
            }
        }
    }

    private void handleRequest(JSONValue id, string method, JSONValue params) {
        import std.algorithm : canFind;
        if (method == "initialize") {
            initialize(id, params);
            return;
        }
        enum VERSION_KEY = "io.modelcontextprotocol/protocolVersion";
        enum CAPABILITIES_KEY = "io.modelcontextprotocol/clientCapabilities";
        JSONValue* meta = "_meta" in params;
        JSONValue* requested = meta && meta.type == JSONType.object ? VERSION_KEY in *meta : null;
        bool modern = requested !is null;
        if (modern) {
            if (requested.type != JSONType.string) {
                sendError(id, McpError.InvalidParams, "_meta: " ~ VERSION_KEY ~ " must be a string");
                return;
            }
            if (!MCP_VERSIONS.canFind(requested.str)) {
                JSONValue data = ["supported": JSONValue(MCP_VERSIONS ~ MCP_HANDSHAKE_VERSIONS), "requested": *requested];
                sendError(id, McpError.UnsupportedProtocolVersion, "Unsupported protocol version", &data);
                return;
            }
            JSONValue* capabilities = CAPABILITIES_KEY in *meta;
            if (!capabilities || capabilities.type != JSONType.object) {
                sendError(id, McpError.InvalidParams, "_meta: " ~ CAPABILITIES_KEY ~ " is missing");
                return;
            }
        } else if (!_initialized && method != "ping") {
            sendError(id, McpError.InvalidParams, "The request has no " ~ VERSION_KEY
                    ~ " in _meta, and the connection wasn't started with initialize");
            return;
        }
        if (modern)
            readClientInfo("io.modelcontextprotocol/clientInfo" in *meta);
        if (method == "server/discover" && modern) {
            JSONValue result = ["supportedVersions": JSONValue(MCP_VERSIONS ~ MCP_HANDSHAKE_VERSIONS),
                "capabilities": JSONValue(["tools": emptyJsonObject()]), "instructions": JSONValue(_instructions)];
            addCacheHints(result, 300_000);
            sendResult(id, modern, result);
        } else if (method == "ping" && !modern) {
            sendResult(id, modern, emptyJsonObject());
        } else if (method == "tools/list") {
            listTools(id, modern);
        } else if (method == "tools/call") {
            callTool(id, modern, params);
        } else {
            sendError(id, McpError.MethodNotFound, "Unknown method: " ~ method);
        }
    }

    private void initialize(JSONValue id, JSONValue params) {
        import std.algorithm : canFind;
        JSONValue* requested = "protocolVersion" in params;
        if (!requested || requested.type != JSONType.string) {
            sendError(id, McpError.InvalidParams, "protocolVersion is missing");
            return;
        }
        // a client that doesn't know the version offered instead disconnects
        string protocol = MCP_HANDSHAKE_VERSIONS.canFind(requested.str) ? requested.str : MCP_HANDSHAKE_VERSIONS[0];
        _initialized = true;
        readClientInfo("clientInfo" in params);
        sendResult(id, false, JSONValue(["protocolVersion": JSONValue(protocol),
            "capabilities": JSONValue(["tools": JSONValue(["listChanged": JSONValue(canNotify)])]),
            "serverInfo": serverInfoJson(), "instructions": JSONValue(_instructions)]));
    }

    private void listTools(JSONValue id, bool modern) {
        JSONValue[] tools;
        immutable McpAccess access = allowed ? allowed() : McpAccess.max;
        if (!modern) {
            _listed = true;
            _listedAccess = access;
        }
        foreach (ref tool; _tools) {
            if (tool.access > access)
                continue;
            JSONValue t = ["name": JSONValue(tool.name), "title": JSONValue(tool.title),
                "description": JSONValue(tool.description), "inputSchema": parseJSON(tool.inputSchema),
                "annotations": JSONValue(["readOnlyHint": JSONValue(tool.access == McpAccess.read)])];
            if (tool.outputSchema)
                t["outputSchema"] = parseJSON(tool.outputSchema);
            tools ~= t;
        }
        JSONValue result = ["tools": JSONValue(tools)];
        if (modern)
            addCacheHints(result, 5000); // the user can allow more or less at any time
        sendResult(id, modern, result);
    }

    private void callTool(JSONValue id, bool modern, JSONValue params) {
        JSONValue* name = "name" in params;
        if (!name || name.type != JSONType.string) {
            sendError(id, McpError.InvalidParams, "The tool's name is missing");
            return;
        }
        JSONValue arguments = emptyJsonObject();
        if (JSONValue* a = "arguments" in params) {
            if (a.type != JSONType.object) {
                sendError(id, McpError.InvalidParams, "arguments must be an object");
                return;
            }
            arguments = *a;
        }
        foreach (ref tool; _tools) {
            if (tool.name != name.str)
                continue;
            JSONValue progressToken = JSONValue(null);
            if (JSONValue* meta = "_meta" in params)
                if (meta.type == JSONType.object)
                    if (JSONValue* token = "progressToken" in *meta)
                        progressToken = *token;
            McpCall call = new McpCall(this, id, modern, arguments, progressToken, tool);
            _calls ~= call;
            _lastTool = tool.name;
            changed();
            // an agent keeps the list of tools it got before the user changed the setting
            if (call.refused)
                return;
            try {
                tool.run(call);
            } catch (Exception e) { // the agent gets the message, the connection goes on
                call.fail("Internal error: " ~ e.msg);
            }
            return;
        }
        sendError(id, McpError.InvalidParams, "Unknown tool: " ~ name.str);
    }

    private void removeCall(McpCall call) {
        import std.algorithm : filter;
        import std.array : array;
        _calls = _calls.filter!(c => c !is call).array;
        changed();
    }

    private JSONValue serverInfoJson() {
        return JSONValue(["name": JSONValue(_name), "version": JSONValue(_version)]);
    }

    /// how long the client can use the result without asking again
    private static void addCacheHints(ref JSONValue result, int milliseconds) {
        result["ttlMs"] = JSONValue(milliseconds);
        result["cacheScope"] = JSONValue("public");
    }

    private void sendResult(JSONValue id, bool modern, JSONValue result) {
        sendResult(id, modern, result, _reply);
    }

    private void sendResult(JSONValue id, bool modern, JSONValue result, void delegate(McpReply) reply) {
        if (modern) {
            result["resultType"] = JSONValue("complete");
            result["_meta"] = JSONValue(["io.modelcontextprotocol/serverInfo": serverInfoJson()]);
        }
        JSONValue message = ["jsonrpc": JSONValue("2.0")];
        message["id"] = id;
        message["result"] = result;
        send(message, reply, true);
    }

    private void sendError(JSONValue id, McpError code, string text, JSONValue* data = null) {
        send(errorJson(&id, code, text, data), _reply, true, code);
    }

    private void send(JSONValue message) {
        send(message, null, false);
    }

    /// line ends inside strings are escaped: the text is one line
    private void send(JSONValue message, void delegate(McpReply) reply, bool last, int error = 0) {
        string line = message.toString(JSONOptions.doNotEscapeSlashes);
        if (reply)
            reply(McpReply(line, last, error));
        else
            _send(line);
    }
}

/// an error message; `id`: null if it answers no certain request
JSONValue errorJson(const(JSONValue)* id, McpError code, string text, const(JSONValue)* data = null) {
    JSONValue error = ["code": JSONValue(cast(int)code), "message": JSONValue(validText(text))];
    if (data)
        error["data"] = *data;
    JSONValue message = ["jsonrpc": JSONValue("2.0")];
    if (id)
        message["id"] = *id;
    message["error"] = error;
    return message;
}

version (unittest) private struct TestClient {
    McpServer server;
    string[] lines;
    McpCall lastCall;

    @disable this(this);

    void start() {
        server = new McpServer("Test", "v1", "Use it", (string line) { lines ~= line; });
        McpTool echo = {name: "echo", title: "Echo", description: "Returns its arguments", access: McpAccess.read,
            outputSchema: `{"type": "object"}`};
        echo.run = (McpCall call) { call.succeed(JSONValue(["got": call.arguments])); };
        server.addTool(echo);
        McpTool later = {name: "later", title: "Later", description: "Is answered later", access: McpAccess.build};
        later.run = (McpCall call) { lastCall = call; };
        server.addTool(later);
        McpTool broken = {name: "broken", title: "Broken", description: "Throws", access: McpAccess.build};
        broken.run = (McpCall call) { throw new Exception("no luck"); };
        server.addTool(broken);
    }

    /// sends a line; returns the answer, a null value if there is none
    JSONValue ask(string line) {
        size_t before = lines.length;
        server.receive(line);
        assert(lines.length <= before + 1);
        return lines.length > before ? parseJSON(lines[$ - 1]) : JSONValue(null);
    }

    /// a request of the version without handshake
    JSONValue askModern(string method, string params = "") {
        return ask(`{"jsonrpc": "2.0", "id": 7, "method": "` ~ method ~ `", "params": {` ~ params ~ (params.length ? "," : "")
            ~ `"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",`
            ~ ` "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    }
}

/// without handshake
unittest {
    TestClient client;
    client.start();
    JSONValue r = client.askModern("server/discover");
    assert(r["id"].integer == 7);
    assert(r["result"]["supportedVersions"][0].str == "2026-07-28");
    assert(r["result"]["resultType"].str == "complete");
    assert(r["result"]["ttlMs"].integer > 0 && r["result"]["cacheScope"].str == "public");
    assert(r["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].str == "Test");

    assert(client.server.clientName is null && client.server.lastTool is null);
    int changes;
    client.server.onChange = () { changes++; };
    client.ask(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "later", "_meta": {`
        ~ `"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {},`
        ~ ` "io.modelcontextprotocol/clientInfo": {"name": "n", "title": "An agent", "version": "1"}}}}`);
    assert(client.server.clientName == "An agent" && client.server.lastTool == "later" && client.server.busy && changes == 2);
    client.lastCall.succeed(emptyJsonObject());
    assert(!client.server.busy && changes == 3);
    client.server.onChange = null;

    r = client.askModern("tools/list");
    assert(r["result"]["tools"].array.length == 3);
    assert(r["result"]["tools"][0]["name"].str == "echo");
    assert(r["result"]["tools"][0]["annotations"]["readOnlyHint"].boolean);
    assert(r["result"]["tools"][0]["inputSchema"]["type"].str == "object");
    assert(!("outputSchema" in r["result"]["tools"][1]));

    r = client.askModern("tools/call", `"name": "echo", "arguments": {"a": "x\ny"}`);
    assert(!r["result"]["isError"].boolean);
    assert(r["result"]["structuredContent"]["got"]["a"].str == "x\ny");
    assert(parseJSON(r["result"]["content"][0]["text"].str) == r["result"]["structuredContent"]);
    foreach (line; client.lines) {
        import std.algorithm : canFind;
        assert(!line.canFind('\n'));
    }

    // removed in this version
    assert(client.askModern("ping")["error"]["code"].integer == McpError.MethodNotFound);
    // another version
    r = client.ask(`{"jsonrpc": "2.0", "id": "a", "method": "tools/list", "params": {"_meta":`
        ~ ` {"io.modelcontextprotocol/protocolVersion": "1900-01-01"}}}`);
    assert(r["id"].str == "a");
    assert(r["error"]["code"].integer == McpError.UnsupportedProtocolVersion);
    assert(r["error"]["data"]["requested"].str == "1900-01-01");
    // no capabilities
    r = client.ask(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta":`
        ~ ` {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}}}`);
    assert(r["error"]["code"].integer == McpError.InvalidParams);
}

/// with handshake
unittest {
    TestClient client;
    client.start();
    enum LIST = `{"jsonrpc": "2.0", "id": 2, "method": "tools/list"}`;
    assert(client.ask(LIST)["error"]["code"].integer == McpError.InvalidParams); // too early
    assert(client.ask(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`)["result"].object.length == 0);

    string init(string v) {
        return `{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "` ~ v
            ~ `", "capabilities": {}, "clientInfo": {"name": "c", "version": "1"}}}`;
    }
    JSONValue r = client.ask(init("2025-06-18"));
    assert(r["result"]["protocolVersion"].str == "2025-06-18");
    assert(r["result"]["serverInfo"]["version"].str == "v1");
    assert(r["result"]["instructions"].str == "Use it");
    assert(client.ask(init("2024-11-05"))["result"]["protocolVersion"].str == "2025-11-25");
    assert(client.ask(`{"jsonrpc": "2.0", "method": "notifications/initialized"}`).isNull);

    r = client.ask(LIST);
    assert(r["result"]["tools"].array.length == 3);
    assert(!("resultType" in r["result"]) && !("ttlMs" in r["result"]));
    r = client.ask(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "echo"}}`);
    assert(r["result"]["structuredContent"]["got"].object.length == 0);
}

/// calls answered later, cancelled, failed
unittest {
    TestClient client;
    client.start();
    enum LATER = `"name": "later"`;
    assert(client.askModern("tools/call", LATER).isNull);
    client.lastCall.fail("it broke");
    assert(client.lines.length == 1);
    JSONValue r = parseJSON(client.lines[0]);
    assert(r["id"].integer == 7 && r["result"]["isError"].boolean);
    assert(r["result"]["content"][0]["text"].str == "it broke");
    client.lastCall.succeed(emptyJsonObject()); // only one answer
    assert(client.lines.length == 1);

    client.askModern("tools/call", LATER);
    client.ask(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 8}}`);
    assert(!client.lastCall.done);
    int cancelled;
    client.lastCall.onCancel = () { cancelled++; };
    client.lastCall.progress("not asked for");
    client.ask(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 7}}`);
    assert(client.lastCall.done && cancelled == 1);
    client.lastCall.succeed(emptyJsonObject());
    assert(client.lines.length == 1);

    client.askModern("tools/call", LATER);
    client.lastCall.succeed(JSONValue("\xFF"));
    assert(parseJSON(client.lines[1])["result"]["isError"].boolean);
    client.askModern("tools/call", LATER);
    client.lastCall.fail("bad \xFF");
    assert(parseJSON(client.lines[2])["result"]["content"][0]["text"].str == "bad \uFFFD");

    client.ask(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}`);
    client.ask(`{"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "later", "_meta": {"progressToken": "t"}}}`);
    client.lastCall.progress("one");
    client.lastCall.progress("two");
    r = parseJSON(client.lines[$ - 1]);
    assert(r["method"].str == "notifications/progress" && !("id" in r));
    assert(r["params"]["progressToken"].str == "t" && r["params"]["message"].str == "two");
    assert(r["params"]["progress"].integer > parseJSON(client.lines[$ - 2])["params"]["progress"].integer);

    client.lastCall.onCancel = () { cancelled++; };
    client.server.close();
    assert(client.lastCall.done && cancelled == 2);
    size_t sent = client.lines.length;
    client.lastCall.progress("three");
    assert(client.lines.length == sent);

    r = client.askModern("tools/call", `"name": "broken"`);
    assert(r["result"]["isError"].boolean);
    assert(client.askModern("tools/call", `"name": "none"`)["error"]["code"].integer == McpError.InvalidParams);
}

/// what the user allows, also when it changes
unittest {
    import std.algorithm : canFind;
    TestClient client;
    client.start();
    McpAccess access = McpAccess.read;
    client.server.allowed = () => access;
    JSONValue r = client.askModern("tools/list");
    assert(r["result"]["tools"].array.length == 1 && r["result"]["tools"][0]["name"].str == "echo");
    assert(!client.askModern("tools/call", `"name": "echo"`)["result"]["isError"].boolean);
    r = client.askModern("tools/call", `"name": "later"`);
    assert(r["result"]["isError"].boolean && r["result"]["content"][0]["text"].str.canFind("doesn't allow later"));
    assert(!client.lastCall && !client.server.busy);
    access = McpAccess.build;
    assert(client.askModern("tools/list")["result"]["tools"].array.length == 3);
    assert(client.askModern("tools/call", `"name": "later"`).isNull && client.lastCall);
    // changed while the call waits
    assert(!client.lastCall.refused && !client.lastCall.done);
    access = McpAccess.read;
    assert(client.lastCall.refused && client.lastCall.done && client.lines[$ - 1].canFind("doesn't allow later"));

    // only a client that has the list with handshake is told, once for each change
    size_t sent = client.lines.length;
    client.server.checkAllowed();
    client.ask(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}`);
    assert(parseJSON(client.lines[$ - 1])["result"]["capabilities"]["tools"]["listChanged"].boolean);
    client.server.checkAllowed();
    client.ask(`{"jsonrpc": "2.0", "id": 2, "method": "tools/list"}`);
    client.server.checkAllowed();
    assert(client.lines.length == sent + 2);
    access = McpAccess.build;
    client.server.checkAllowed();
    client.server.checkAllowed();
    assert(client.lines.length == sent + 3 && parseJSON(client.lines[$ - 1])["method"].str == "notifications/tools/list_changed");
    assert(McpTool.init.access == McpAccess.max);

    assert(readMcpAccess("read", access) && access == McpAccess.read && readMcpAccess("build", access) && access == McpAccess.build);
    foreach (level; [McpAccess.edit, McpAccess.build, McpAccess.read])
        assert(readMcpAccess(mcpAccessName(level), access) && access == level);
    assert(!readMcpAccess("", access) && !readMcpAccess("all", access) && access == McpAccess.read);
}

/// answers that belong to their message, as for HTTP
unittest {
    TestClient client;
    client.start();
    client.server.canNotify = false;
    McpReply[] replies, others;
    void ask(string line, ref McpReply[] to) {
        client.server.receive(line, (McpReply r) { to ~= r; });
    }
    ask(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}`, replies);
    assert(replies.length == 1 && replies[0].last && !replies[0].error);
    assert(!parseJSON(replies[0].line)["result"]["capabilities"]["tools"]["listChanged"].boolean);
    enum LATER = `, "method": "tools/call", "params": {"name": "later", "_meta": {"progressToken": 1}}}`;
    replies = null;
    ask(`{"jsonrpc": "2.0", "id": 2` ~ LATER, replies);
    McpCall first = client.lastCall;
    ask(`{"jsonrpc": "2.0", "id": 3` ~ LATER, others);
    assert(!replies.length && !others.length);
    client.lastCall.succeed(emptyJsonObject());
    first.progress("half");
    first.succeed(emptyJsonObject());
    assert(others.length == 1 && others[0].last && parseJSON(others[0].line)["id"].integer == 3);
    assert(replies.length == 2 && !replies[0].last && replies[1].last && parseJSON(replies[1].line)["id"].integer == 2);

    // cancelled: the one who waits for an answer has to know
    replies = others = null;
    ask(`{"jsonrpc": "2.0", "id": 4` ~ LATER, replies);
    ask(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 4}}`, others);
    assert(!others.length && replies.length == 1 && replies[0].last && replies[0].line is null);
    ask(`{"jsonrpc": "2.0", "id": 5, "method": "nonsense"}`, others);
    assert(others.length == 1 && others[0].last && others[0].error == McpError.MethodNotFound);

    McpAccess access = McpAccess.read;
    client.server.allowed = () => access;
    ask(`{"jsonrpc": "2.0", "id": 6, "method": "tools/list"}`, others);
    access = McpAccess.build;
    client.server.checkAllowed(); // it can't be told
    assert(!client.lines.length);
}

/// messages that aren't valid
unittest {
    TestClient client;
    client.start();
    int code(string line) {
        JSONValue r = client.ask(line);
        assert(r["id"].isNull);
        return cast(int)r["error"]["code"].integer;
    }
    assert(code("{") == McpError.Parse);
    assert(code("\"\xFF\"") == McpError.Parse);
    assert(code(`{"id": 1, "method": "ping", "params": {"n": 99999999999999999999}}`) == McpError.Parse);
    assert(code("[]") == McpError.InvalidRequest);
    assert(code(`{"id": null, "method": "ping"}`) == McpError.InvalidRequest);
    assert(code(`{"jsonrpc": "2.0"}`) == McpError.InvalidRequest);
    assert(client.ask(`{"id": 5, "method": 3}`)["id"].integer == 5);
    assert(client.ask(`{"id": 5, "method": "ping", "params": [1]}`)["error"]["code"].integer == McpError.InvalidParams);
    // no answer
    assert(client.ask("").isNull);
    assert(client.ask(`{"id": 5, "result": {}}`).isNull);
    assert(client.ask(`{"method": "notifications/unknown"}`).isNull);
}
