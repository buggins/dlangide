/// The debugger tools of the MCP server (#807), `debug_start` etc.: the session that the agent has started, arguments and answers
module dlangide.mcp.debugsession;

import core.time;
import ddebug.common.debugger;
import dlangide.mcp.buildoptions;
import dlangide.mcp.server;
import dlangide.mcp.tools : BUILD_OPTION_PROPERTIES;
import std.algorithm : among, startsWith;
import std.json;
import std.string : stripRight;

/// what a running debug session tells; called in the UI thread
interface DebugObserver {
    void onState(DebuggingState state, StateChangeReason reason, DebugFrame location);
    /// the debugger refused to start or continue the program
    void onRefused(string message);
    /// a text of the debugger for the user
    void onMessage(string message);
    void onBreakpointStates(BreakpointState[] states);
    /// The session has ended; can be called again. `exited`: the program ended by itself, with `exitCode`; `failed`: it wasn't started
    void onEnded(bool exited, bool failed, int exitCode);
}

/// what `debug_control` does
enum DebugAction {
    continue_,
    stepOver,
    stepInto,
    stepOut,
    runToLine,
    pause,
    wait,
    stop,
}

private immutable string[DebugAction.max + 1] ACTION_NAMES
    = ["continue", "step_over", "step_into", "step_out", "run_to_line", "pause", "wait", "stop"];

/// what `debug_start` is called with
struct DebugRequest {
    static struct Place {
        string file;
        int line;
        string condition;
    }
    /// null: the startup project
    string project;
    /// the unit tests instead of the program
    bool tests;
    /// used instead of the ones in the project's settings if `hasArguments`
    string[] arguments;
    bool hasArguments;
    Place[] breakpoints;
    int seconds;
    BuildOptions options;
}

/// what `debug_control` is called with
struct DebugCommand {
    DebugAction action;
    /// of `runToLine`; `file` is null for the one where the program is
    string file;
    int line;
    int seconds;
}

private enum int DEFAULT_SECONDS = 30;
private enum int MAX_SECONDS = 600;

private enum string TIMEOUT_PROPERTY = `
        "timeout": {"type": "integer", "minimum": 1, "maximum": 600, "description": "Seconds to wait until the program stops or ends; 30 if it`
    ~ ` is missing. After that the answer is \"running\", and the program goes on"}`;

/// what `debug_breakpoints` is called with
struct BreakpointCommand {
    enum Action {
        list,
        add,
        remove,
    }
    Action action;
    /// of `add` and `remove`
    DebugRequest.Place place;
}

/// which frame `debug_state` shows
struct DebugStateQuery {
    /// 0: the one that has stopped
    ulong thread;
    int frame;
}

/// what `debug_evaluate` is called with
struct DebugExpression {
    string expression;
    /// 0: the one that has stopped
    ulong thread;
    int frame;
    /// how many levels of fields and elements are read
    int depth = 1;
    /// the most fields or elements of one value
    int maxChildren = 50;
}

private enum int MAX_DEPTH = 5;
private enum int MAX_CHILDREN = 500;

/// output schema of the tool `debug_evaluate`
enum string DEBUG_EVALUATE_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string", "description": "The expression, the name of the field, or [index]"},
        "type": {"type": "string"},
        "value": {"type": "string", "description": "Missing if the children say it all"},
        "cut": {"type": "boolean", "description": "true: the value is longer"},
        "childCount": {"type": "integer", "description": "The number of fields or elements, if it is known and not all of them are in children"},
        "childrenCut": {"type": "boolean", "description": "true: there are more fields or elements than in children"},
        "children": {"type": "array", "items": {"type": "object"}, "description": "Fields or elements, with the same properties"}
    },
    "required": ["name"]
}`;

/// input schema of the tool `debug_evaluate`
enum string DEBUG_EVALUATE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "expression": {"type": "string", "description": "A variable or a D expression without assignments and function calls"},
        "depth": {"type": "integer", "minimum": 0, "maximum": 5, "description": "How many levels of fields and elements are listed; 1 if it is missing, 0: only the value"},
        "maxChildren": {"type": "integer", "minimum": 1, "maximum": 500, "description": "The most fields or elements listed of one value; 50 if it is missing. At most 1000 are listed in all"},
        "thread": {"type": "integer", "minimum": 1, "description": "The id of a thread; the one that has stopped if it is missing"},
        "frame": {"type": "integer", "minimum": 0, "description": "The number of a frame in the stack; 0, the innermost, if it is missing"}
    },
    "required": ["expression"],
    "additionalProperties": false
}`;

/// output schema of the tool `debug_breakpoints`
enum string BREAKPOINTS_SCHEMA = `{
    "type": "object",
    "properties": {
        "breakpoints": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer"},
                "condition": {"type": "string"},
                "owner": {"type": "string", "enum": ["agent", "user"]},
                "enabled": {"type": "boolean"},
                "set": {"type": "boolean", "description": "false: the program doesn't stop there; missing if no program is debugged"},
                "hits": {"type": "integer", "description": "How often the program has stopped there in this session"},
                "function": {"type": "string"},
                "message": {"type": "string"}
            },
            "required": ["file", "line", "owner", "enabled"]
        }}
    },
    "required": ["breakpoints"]
}`;

/// input schema of the tool `debug_breakpoints`
enum string BREAKPOINTS_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "action": {"type": "string", "enum": ["list", "add", "remove"], "description": "list if it is missing"},
        "file": {"type": "string", "description": "For add and remove: absolute, or relative to the project's folder"},
        "line": {"type": "integer", "minimum": 1, "description": "For add and remove"},
        "condition": {"type": "string", "description": "For add: stop only if this expression is true"}
    },
    "additionalProperties": false
}`;

/// output schema of the tool `debug_state`
enum string DEBUG_STATE_SCHEMA = `{
    "type": "object",
    "properties": {
        "state": {"type": "string", "enum": ["paused", "running", "ended"]},
        "owner": {"type": "string", "enum": ["agent", "user"], "description": "Who has started the session"},
        "thread": {"type": "integer", "description": "The one that stack and variables belong to"},
        "frame": {"type": "integer", "description": "The one that source and variables belong to; 0 is the innermost"},
        "source": {"type": "string", "description": "The lines around the frame's place; > marks it"},
        "threads": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "id": {"type": "integer"},
                "name": {"type": "string"},
                "function": {"type": "string"},
                "file": {"type": "string"},
                "line": {"type": "integer"}
            },
            "required": ["id", "name"]
        }},
        "stack": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "frame": {"type": "integer"},
                "function": {"type": "string"},
                "file": {"type": "string"},
                "line": {"type": "integer"}
            },
            "required": ["frame"]
        }},
        "variables": {"type": "array", "description": "Parameters and local variables. One that has no value yet can show anything", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "type": {"type": "string"},
                "value": {"type": "string"},
                "cut": {"type": "boolean", "description": "true: the value is longer"}
            },
            "required": ["name", "value"]
        }},
        "cut": {"type": "boolean", "description": "true: there are more threads, frames or variables than shown"}
    },
    "required": ["state"]
}`;

/// input schema of the tool `debug_state`
enum string DEBUG_STATE_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "thread": {"type": "integer", "minimum": 1, "description": "The id of a thread; the one that has stopped if it is missing"},
        "frame": {"type": "integer", "minimum": 0, "description": "The number of a frame in the stack; 0, the innermost, if it is missing"}
    },
    "additionalProperties": false
}`;

/// output schema of the tools `debug_start` and `debug_control`
enum string DEBUG_SCHEMA = `{
    "type": "object",
    "properties": {
        "state": {"type": "string", "enum": ["paused", "running", "ended"]},
        "reason": {"type": "string", "enum": ["breakpoint", "step", "signal", "pause", "other", "exited", "stopped", "debugger_failed"],
            "description": "Why it is paused or has ended; stopped: by you or the user, before its end"},
        "message": {"type": "string", "description": "What the debugger has said, for debugger_failed"},
        "signal": {"type": "string", "description": "E.g. SIGSEGV"},
        "file": {"type": "string", "description": "Where it is paused; missing without debug information"},
        "line": {"type": "integer"},
        "function": {"type": "string"},
        "source": {"type": "string", "description": "The lines around it, with their numbers; > marks the line that comes next"},
        "exitCode": {"type": "integer", "description": "Missing if it isn't known, e.g. after a signal"},
        "output": {"type": "string", "description": "What the program has printed since the last answer; missing if nothing"},
        "outputCut": {"type": "boolean", "description": "true: the beginning of output is missing, it was too long"},
        "breakpoints": {"type": "array", "description": "Only from debug_start: the ones you gave", "items": {
            "type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "The debugger can stop at a later line, if there is no code in this one"},
                "set": {"type": "boolean", "description": "false: the program doesn't stop there"},
                "message": {"type": "string"}
            },
            "required": ["file", "line", "set"]
        }}
    },
    "required": ["state"]
}`;

/// input schema of the tool `debug_start`
enum string DEBUG_START_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "tests": {"type": "boolean", "description": "Debug the unit tests instead of the program"},
        "breakpoints": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "file": {"type": "string", "description": "Absolute, or relative to the project's folder"},
                "line": {"type": "integer", "minimum": 1},
                "condition": {"type": "string", "description": "Stop only if this expression is true"}
            },
            "required": ["file", "line"],
            "additionalProperties": false
        }},
        "arguments": {"type": "array", "items": {"type": "string"},
            "description": "Command line arguments of the program for this session, without redirections and line breaks; the ones in the project's settings if it is missing"},`
    ~ TIMEOUT_PROPERTY ~ `,`
    ~ BUILD_OPTION_PROPERTIES ~ `
    },
    "additionalProperties": false
}`;

/// input schema of the tool `debug_control`
enum string DEBUG_CONTROL_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "action": {"type": "string", "enum": ["continue", "step_over", "step_into", "step_out", "run_to_line", "pause", "wait", "stop"],
            "description": "wait: only waits until the running program stops; stop: ends the program and the session"},
        "file": {"type": "string", "description": "For run_to_line: absolute, or relative to the project's folder; the file where the program is if it is missing"},
        "line": {"type": "integer", "minimum": 1, "description": "For run_to_line"},`
    ~ TIMEOUT_PROPERTY ~ `
    },
    "required": ["action"],
    "additionalProperties": false
}`;

/// reads the arguments of `debug_start` except `project`; returns what is wrong, null if nothing is
string readDebugRequest(JSONValue arguments, out DebugRequest res) {
    if (string error = readBuildOptions(arguments, res.options))
        return error;
    if (string error = readSeconds(arguments, res.seconds))
        return error;
    if (JSONValue* v = "tests" in arguments) {
        if (v.type != JSONType.true_ && v.type != JSONType.false_)
            return "tests must be true or false";
        res.tests = v.type == JSONType.true_;
        if (res.tests && (res.options.configuration || res.options.buildType))
            return "tests can't be used with a configuration or build type: `dub test` uses its own for the tests";
    }
    if (JSONValue* list = "arguments" in arguments) {
        enum string WRONG = "arguments must be a list of strings";
        if (list.type != JSONType.array)
            return WRONG;
        foreach (ref a; list.array) {
            import std.algorithm : canFind;
            if (a.type != JSONType.string || a.str.canFind('\0'))
                return WRONG;
            // the debugger can't pass them on as they are (GDBInterface.programArguments)
            if (a.str.canFind('\n') || a.str.canFind('\r'))
                return "arguments can't contain line breaks";
            version (Posix) {
                if (["<", ">", ">>", "2>", "2>>", "2>&1"].canFind(a.str))
                    return "arguments can't contain " ~ a.str ~ ": the output can't be redirected";
            }
            res.arguments ~= a.str;
        }
        res.hasArguments = true;
    }
    if (JSONValue* list = "breakpoints" in arguments) {
        enum string WRONG = "breakpoints must be a list of objects with file and line, and maybe condition";
        if (list.type != JSONType.array)
            return WRONG;
        foreach (ref b; list.array) {
            if (b.type != JSONType.object)
                return WRONG;
            DebugRequest.Place place;
            if (string error = readBreakpoint(b, place))
                return "breakpoints: " ~ error;
            if (!place.file.length || !place.line)
                return WRONG;
            res.breakpoints ~= place;
        }
    }
    return null;
}

private string readBreakpoint(JSONValue arguments, out DebugRequest.Place place) {
    import std.algorithm : any, canFind;
    if (string error = readPlace(arguments, place.file, place.line))
        return error;
    if (JSONValue* c = "condition" in arguments) {
        if (c.type != JSONType.string || c.str.any!(ch => ch < ' ')) // it becomes part of a line for the debugger
            return "condition must be a string in one line";
        if (c.str.canFind("$_")) // GDB's own functions: $_shell runs a command
            return "condition can't use the debugger's functions and variables";
        place.condition = c.str;
    }
    return null;
}

/// reads the arguments of `debug_breakpoints`; returns what is wrong, null if nothing is
string readBreakpointCommand(JSONValue arguments, out BreakpointCommand res) {
    if (JSONValue* a = "action" in arguments) {
        string name = a.type == JSONType.string ? a.str : null;
        if (name == "add")
            res.action = BreakpointCommand.Action.add;
        else if (name == "remove")
            res.action = BreakpointCommand.Action.remove;
        else if (name != "list")
            return "action must be list, add or remove";
    }
    if (string error = readBreakpoint(arguments, res.place))
        return error;
    if (res.action != BreakpointCommand.Action.list && (!res.place.file.length || !res.place.line))
        return "add and remove need file and line";
    return null;
}

/// reads the arguments of `debug_state`; returns what is wrong, null if nothing is
string readDebugStateQuery(JSONValue arguments, out DebugStateQuery res) {
    return readFrame(arguments, res.thread, res.frame);
}

private string readFrame(JSONValue arguments, out ulong thread, out int frame) {
    if (JSONValue* t = "thread" in arguments) {
        if (t.type != JSONType.integer || t.integer < 1)
            return "thread must be the id of a thread";
        thread = t.integer;
    }
    if (JSONValue* f = "frame" in arguments) {
        if (f.type != JSONType.integer || f.integer < 0 || f.integer > int.max)
            return "frame must be a number from 0";
        frame = cast(int)f.integer;
    }
    return null;
}

/// reads the arguments of `debug_evaluate`; returns what is wrong, null if nothing is
string readDebugExpression(JSONValue arguments, out DebugExpression res) {
    import std.string : strip;
    JSONValue* e = "expression" in arguments;
    if (!e || e.type != JSONType.string || !e.str.strip.length)
        return "expression is missing";
    res.expression = e.str.strip;
    if (string error = expressionProblem(res.expression))
        return error;
    if (JSONValue* d = "depth" in arguments) {
        if (d.type != JSONType.integer || d.integer < 0 || d.integer > MAX_DEPTH)
            return "depth must be a number from 0 to 5";
        res.depth = cast(int)d.integer;
    }
    if (JSONValue* m = "maxChildren" in arguments) {
        if (m.type != JSONType.integer || m.integer < 1 || m.integer > MAX_CHILDREN)
            return "maxChildren must be a number from 1 to 500";
        res.maxChildren = cast(int)m.integer;
    }
    return readFrame(arguments, res.thread, res.frame);
}

/**
    Why an expression isn't given to the debugger, null if it is: debuggers do assign and call functions, which would change
    the program, and a function may never return. What looks like it is refused, too, e.g. `a--b`.
*/
private string expressionProblem(string text) {
    import std.algorithm : any, endsWith;
    import std.ascii : isAlphaNum;
    enum string ASSIGNS = "The expression would change the program: =, ++ and -- aren't allowed";
    if (text.length > 1000)
        return "The expression is too long";
    if (text.any!(ch => ch < ' ' || ch == 0x7F))
        return "The expression must be a single line";
    /// before the current place: something that can be called
    bool callable;
    /// for each open bracket: it is the one of `cast(`, or another one that no value ends with
    bool[] casts;
    for (size_t i = 0; i < text.length;) {
        immutable char ch = text[i];
        if (ch == ' ') {
            i++;
            continue;
        }
        // Each debugger reads these in its own way: what is a string for one can be an assignment for another
        if (ch == '\\' || ch == '`')
            return "The expression has a \\ or a `: that isn't allowed, also not in a string";
        if (ch == '/' && i + 1 < text.length && text[i + 1].among('/', '*', '+'))
            return "The expression has a comment: that isn't allowed";
        if (ch == '"' || ch == '\'') {
            if (i > 0 && (isAlphaNum(text[i - 1]) || text[i - 1] == '_' || text[i - 1] >= 0x80))
                return "The expression has a string with a prefix: that isn't allowed";
            size_t end = i + 1;
            while (end < text.length && text[end] != ch && text[end] != '\\')
                end++;
            if (end < text.length && text[end] == '\\')
                return "The expression has a \\ or a `: that isn't allowed, also not in a string";
            if (end >= text.length)
                return "The expression has a string without an end";
            i = end + 1;
            callable = true; // GDB: 'function'(1)
            continue;
        }
        if (isAlphaNum(ch) || ch == '_' || ch == '$' || ch >= 0x80) {
            immutable size_t start = i;
            while (i < text.length && (isAlphaNum(text[i]) || text[i] == '_' || text[i] == '$' || text[i] >= 0x80))
                i++;
            callable = !text[start .. i].among("cast", "sizeof", "typeof", "is", "in");
            continue;
        }
        immutable string rest = text[i .. $];
        if (ch == '(' || ch == '[' || ch == '{') {
            if (ch == '(' && callable)
                return "The expression would call a function: that isn't allowed";
            if (ch == '{' && callable)
                return "The expression has a string with a prefix: that isn't allowed"; // q{...}
            casts ~= ch == '(' && text[0 .. i].stripRight.endsWith("cast");
            callable = false;
        } else if (ch == ')' || ch == ']' || ch == '}') {
            // cast(int)(x) isn't a call
            callable = !casts.length || !casts[$ - 1];
            if (ch == '}') // GDB: {int}(address)
                callable = false;
            if (casts.length)
                casts = casts[0 .. $ - 1];
        } else {
            if (rest.startsWith("<<=") || rest.startsWith(">>="))
                return ASSIGNS;
            if (rest.length > 1 && rest[1] == '=' && ch.among('=', '!', '<', '>')) {
                i += 2;
                callable = false;
                continue;
            }
            if (ch == '=' || (rest.length > 1 && rest[1] == ch && ch.among('+', '-')))
                return ASSIGNS;
            callable = false;
        }
        i++;
    }
    return null;
}

/// the debugger's error, with a hint if it doesn't say enough
string expressionError(string error) {
    import std.algorithm : canFind;
    return error.canFind("Invalid binary operation")
        ? error ~ " With GDB, write a.ptr[7] instead of a[7] for an element of a dynamic array" : error;
}

/// true if a value has `...` outside its texts: `"abc"...`, `{1, 2...}`, `{...}`
private bool isCutByDebugger(string value) {
    bool inText;
    for (size_t i = 0; i < value.length; i++) {
        if (value[i] == '"')
            inText = !inText;
        else if (inText && value[i] == '\\')
            i++;
        else if (!inText && value[i .. $].startsWith("..."))
            return true;
    }
    return false;
}

/// The answer of `debug_evaluate`. `value`: from `DebuggerCallback.onExpression`
JSONValue expressionResult(DebugVariable value) {
    // the whole answer, whatever the number of values
    size_t left = 60_000;
    JSONValue convert(DebugVariable v, size_t maxLength) {
        string limited(string text, size_t limit, ref bool cut) {
            text = validText(text);
            if (limit > left)
                limit = left;
            if (text.length > limit) {
                text = validText(text[0 .. limit]);
                cut = true;
            }
            left -= text.length < left ? text.length : left;
            return text;
        }
        bool cutName;
        JSONValue res = ["name": limited(v.name, 1000, cutName)];
        // (a template instance's name can be very long)
        if (v.type.length && left)
            res["type"] = limited(v.type, 300, cutName);
        // GDB's `{...}` and `[3]` say less than the children
        if (!v.children.length || !(v.value.startsWith("{") || v.value.startsWith("["))) {
            bool cut = isCutByDebugger(v.value);
            res["value"] = limited(v.value, maxLength, cut);
            if (cut)
                res["cut"] = true;
        }
        if (v.numChildren > 0 && v.numChildren > v.children.length)
            res["childCount"] = v.numChildren;
        if (v.children.length) {
            if (v.numChildren != v.children.length)
                res["childrenCut"] = true;
            JSONValue[] list;
            foreach (child; v.children)
                list ~= convert(child, 1000);
            res["children"] = list;
        }
        return res;
    }
    return convert(value, 8000);
}

/// reads the arguments of `debug_control`; returns what is wrong, null if nothing is
string readDebugCommand(JSONValue arguments, out DebugCommand res) {
    import std.algorithm : countUntil;
    JSONValue* action = "action" in arguments;
    ptrdiff_t index = action && action.type == JSONType.string ? ACTION_NAMES[].countUntil(action.str) : -1;
    if (index < 0) {
        import std.array : join;
        return "action must be one of " ~ ACTION_NAMES[].join(", ");
    }
    res.action = cast(DebugAction)index;
    if (string error = readPlace(arguments, res.file, res.line))
        return error;
    if (res.action == DebugAction.runToLine && !res.line)
        return "run_to_line needs a line";
    return readSeconds(arguments, res.seconds);
}

private string readPlace(JSONValue arguments, out string file, out int line) {
    if (JSONValue* f = "file" in arguments) {
        import std.algorithm : any;
        if (f.type != JSONType.string || !f.str.length || f.str.any!(ch => ch < ' '))
            return "file must be the name of a file";
        file = f.str;
    }
    if (JSONValue* l = "line" in arguments) {
        if (l.type != JSONType.integer || l.integer < 1 || l.integer > int.max)
            return "line must be a number from 1";
        line = cast(int)l.integer;
    }
    return null;
}

private string readSeconds(JSONValue arguments, out int seconds) {
    seconds = DEFAULT_SECONDS;
    if (JSONValue* t = "timeout" in arguments) {
        if (t.type != JSONType.integer || t.integer < 1 || t.integer > MAX_SECONDS)
            return "timeout must be a number of seconds from 1 to 600";
        seconds = cast(int)t.integer;
    }
    return null;
}

/// A debug session that the agent has started. Used in the UI thread
final class AgentDebugSession : DebugObserver {
    /// the program's output and other results of a stop can come shortly after it
    enum Duration SETTLE_TIME = 150.msecs;
    /// more output isn't sent in one answer
    enum size_t MAX_OUTPUT = 8000;
    private enum size_t MAX_KEPT = 64 * 1024;

    /// the folder that files are relative to
    immutable string projectDir;
    /// what the agent asked for; null for a place where the user has a breakpoint already
    Breakpoint[] breakpoints;
    /// lets the debugger stop the running program
    void delegate() pauseProgram;
    /// called when the session ends
    void delegate() whenEnded;

    private static struct Waiting {
        McpCall call;
        MonoTime end;
        bool first;
    }
    private Waiting[] _waiting;

    private static struct AddedBreakpoint {
        McpCall call;
        MonoTime end;
        Breakpoint bp;
        string note;
    }
    private AddedBreakpoint[] _added;
    /// the debugger says at once if it has set a breakpoint, but a slow one mustn't block the agent
    private enum Duration BREAKPOINT_TIME = 5.seconds;
    private DebuggingState _state = DebuggingState.loaded;
    private MonoTime _changed;
    private bool _ended;
    private bool _exited;
    private int _exitCode;
    /// `_exitCode` is the program's
    private bool _exitCodeKnown;
    /// why the program couldn't be started
    private string _failure;
    private string _lastMessage;
    private StateChangeReason _reason;
    private DebugFrame _location;
    private bool _pauseRequested;
    private bool _pauseWhenRunning;
    /// the last stop was the requested one
    private bool _pausedOnRequest;
    /// the debugger has said that the program runs, since its last stop
    private bool _runs;
    /// what the debugger has said at its end, if it ended before the program
    private string _debuggerFailure;
    private string _output;
    private bool _outputCut;
    private BreakpointState[int] _breakpointStates;
    private DebugRequest.Place[] _places;
    private string[] _notes;

    /// `places`: with absolute names of files
    this(string projectDir, DebugRequest.Place[] places) {
        this.projectDir = projectDir;
        _places = places;
        breakpoints.length = places.length;
        _notes.length = places.length;
    }

    @property bool ended() const { return _ended; }
    @property bool paused() const { return !_ended && _state == DebuggingState.paused; }
    /// where the program is, null if it isn't paused or that isn't known
    @property const(DebugFrame) location() const { return paused ? _location : null; }
    /// a call waits for an answer: `update` has to be called now and then
    @property bool isWaiting() const { return _waiting.length > 0 || _added.length > 0; }

    /// the call is answered when the debugger has said if it has set `bp`
    void waitForBreakpoint(McpCall call, Breakpoint bp, string note) {
        _added ~= AddedBreakpoint(call, MonoTime.currTime + BREAKPOINT_TIME, bp, note);
    }

    private void updateAdded(MonoTime now) {
        AddedBreakpoint[] rest;
        foreach (a; _added) {
            const(BreakpointState)* state = a.bp.id in _breakpointStates;
            if (a.call.done)
                continue;
            if (_ended)
                a.call.fail("The debug session has ended, and the breakpoint with it");
            else if ((state && !state.unanswered) || now >= a.end)
                a.call.succeed(JSONValue(["breakpoints": [breakpointResult(a.bp, state, true,
                    (state && !state.unanswered) || a.note.length ? a.note : "The debugger hasn't answered yet")]]));
            else
                rest ~= a;
        }
        _added = rest;
    }

    /// the breakpoint `index` isn't the agent's own: why
    void setNote(size_t index, string note) {
        _notes[index] = note;
    }

    /// The call is answered when the program stops or ends, or in `seconds`. `first`: that of `debug_start`
    void wait(McpCall call, int seconds, bool first = false) {
        call.onCancel = () { // the session goes on
            import std.algorithm : filter;
            import std.array : array;
            _waiting = _waiting.filter!(w => w.call !is call).array;
        };
        _waiting ~= Waiting(call, MonoTime.currTime + seconds.seconds, first);
    }

    /// the program will go on: the last stop is over
    void resuming() {
        _state = DebuggingState.running;
        _runs = false;
        _pauseRequested = _pauseWhenRunning = false;
    }

    /// lets it stop now, and again as soon as it runs if the debugger hasn't said yet that it does
    void pause() {
        _pauseRequested = true;
        _pauseWhenRunning = !_runs;
        if (_state != DebuggingState.loaded)
            pauseProgram();
    }

    /// text that the program has printed
    void addOutput(string text) {
        _output ~= text;
        if (_output.length > MAX_KEPT) {
            _output = _output[$ - MAX_KEPT / 2 .. $];
            _outputCut = true;
        }
        if (_ended || _state == DebuggingState.paused)
            _changed = MonoTime.currTime; // more can come
    }

    override void onState(DebuggingState state, StateChangeReason reason, DebugFrame location) {
        if (_ended)
            return;
        if (state == DebuggingState.stopped) {
            // onEnded() comes with the exit code
            _exited = reason == StateChangeReason.exited;
            if (!_exited)
                _debuggerFailure = _lastMessage.length ? _lastMessage : "The debugger ended unexpectedly";
            return;
        }
        _state = state;
        _runs = state == DebuggingState.running;
        if (_runs) {
            if (_pauseWhenRunning) {
                _pauseWhenRunning = false;
                pauseProgram();
            }
            return;
        }
        // GDB says SIGINT, lldb-mi SIGSTOP, mago-mi this text; any other one is the program's own
        _pausedOnRequest = _pauseRequested && ((reason == StateChangeReason.exception
            && (!location || location.signal.among("", "SIGINT", "SIGSTOP", "DebugProcess has triggered a breakpoint.")))
            || reason == StateChangeReason.unknown);
        _pauseRequested = _pauseWhenRunning = false;
        _reason = reason;
        _location = location;
        _changed = MonoTime.currTime;
    }

    override void onRefused(string message) {
        if (_ended || _runs) // the user was faster, and the program runs: the calls wait for its next stop
            return;
        _state = DebuggingState.paused; // it didn't go on: it is where it was
        foreach (w; takeWaiting())
            w.call.fail("The debugger refused it: " ~ message);
    }

    override void onMessage(string message) {
        _lastMessage = message;
    }

    override void onBreakpointStates(BreakpointState[] states) {
        foreach (s; states)
            _breakpointStates[s.id] = s;
    }

    override void onEnded(bool exited, bool failed, int exitCode) {
        if (_ended)
            return;
        _ended = true;
        _exited = _exited || exited;
        _exitCode = exitCode;
        _exitCodeKnown = exited; // else the session was ended before the code came
        _changed = MonoTime.currTime;
        if (failed)
            _failure = "The program couldn't be debugged" ~ (_lastMessage.length ? ": " ~ _lastMessage : ". See the log in DlangIDE");
        if (whenEnded)
            whenEnded();
    }

    private Waiting[] takeWaiting() {
        Waiting[] res = _waiting;
        _waiting = null;
        return res;
    }

    /// answers the calls that have waited long enough
    void update(MonoTime now) {
        import std.algorithm : filter, partition;
        import std.array : array;
        updateAdded(now);
        immutable bool stopped = _ended || _state == DebuggingState.paused;
        if (stopped && now - _changed >= SETTLE_TIME) {
            answer(takeWaiting());
            return;
        }
        Waiting[] over = _waiting.filter!(w => now >= w.end).array;
        if (over.length) {
            _waiting = _waiting.filter!(w => now < w.end).array;
            answer(over);
        }
    }

    private void answer(Waiting[] calls) {
        if (!calls.length)
            return;
        if (_failure) {
            foreach (w; calls)
                w.call.fail(_failure);
            return;
        }
        JSONValue res = result();
        foreach (w; calls) {
            if (w.first && _places.length) {
                JSONValue first = res;
                first["breakpoints"] = breakpointResults();
                w.call.succeed(first);
            } else
                w.call.succeed(res);
        }
    }

    private JSONValue result() {
        JSONValue res = ["state": _ended ? "ended" : _state == DebuggingState.paused ? "paused" : "running"];
        if (_ended) {
            res["reason"] = _exited ? "exited" : _debuggerFailure ? "debugger_failed" : "stopped";
            if (_debuggerFailure)
                res["message"] = _debuggerFailure;
            version (Windows)
                immutable bool known = true;
            else
                immutable bool known = _exitCode != -1 && _exitCode != -2; // not known, or a signal (GDBInterface)
            if (_exited && _exitCodeKnown && known)
                res["exitCode"] = _exitCode;
        } else if (_state == DebuggingState.paused) {
            res["reason"] = _pausedOnRequest ? "pause" : reasonName(_reason);
            if (_location) {
                if (!_pausedOnRequest && _location.signal.length)
                    res["signal"] = _location.signal;
                if (_location.func.length)
                    res["function"] = _location.func;
                string file = _location.fullFilePath.length ? _location.fullFilePath : _location.file;
                if (file.length && _location.line > 0) {
                    res["file"] = file;
                    res["line"] = _location.line;
                    string source = sourceAround(file, _location.line);
                    if (source.length)
                        res["source"] = source;
                }
            }
        }
        string output = plainOutput(_output);
        bool cut = _outputCut;
        if (output.length > MAX_OUTPUT) {
            output = validText(output[$ - MAX_OUTPUT .. $]);
            cut = true;
        }
        if (output.length)
            res["output"] = output;
        if (cut)
            res["outputCut"] = true;
        _output = null;
        _outputCut = false;
        return res;
    }

    private static string reasonName(StateChangeReason reason) {
        final switch (reason) {
            case StateChangeReason.breakpointHit: return "breakpoint";
            case StateChangeReason.endSteppingRange: return "step";
            case StateChangeReason.exception: return "signal";
            case StateChangeReason.unknown:
            case StateChangeReason.exited:
                return "other";
        }
    }

    private JSONValue breakpointResults() {
        JSONValue[] res;
        foreach (i, place; _places) {
            JSONValue b = ["file": JSONValue(place.file), "line": JSONValue(place.line)];
            const(BreakpointState)* state = breakpoints[i] ? breakpoints[i].id in _breakpointStates : null;
            b["set"] = state && state.bound;
            string message = _notes[i].length ? _notes[i] : state ? state.message : null;
            if (message.length)
                b["message"] = message;
            res ~= b;
        }
        return JSONValue(res);
    }
}

/// The answer of `debug_state` for a paused program. `threads`: from `DebuggerCallback.onFrameInfo`
JSONValue debugStateResult(DebugThreadList threads, ulong threadId, int frameId) {
    enum size_t MAX_ITEMS = 100;
    enum size_t MAX_VALUE = 1000;
    bool cut;
    static void addPlace(ref JSONValue item, DebugFrame frame) {
        if (frame.func.length)
            item["function"] = frame.func;
        string file = frame.fullFilePath.length ? frame.fullFilePath : frame.file;
        if (file.length && frame.line > 0) {
            item["file"] = file;
            item["line"] = frame.line;
        }
    }
    JSONValue res = ["state": JSONValue("paused"), "thread": JSONValue(cast(long)threadId), "frame": JSONValue(frameId)];
    JSONValue[] list;
    foreach (t; threads.threads) {
        if (list.length >= MAX_ITEMS) {
            cut = true;
            break;
        }
        JSONValue item = ["id": JSONValue(cast(long)t.id), "name": JSONValue(t.name)];
        if (t[0])
            addPlace(item, t[0]);
        list ~= item;
    }
    res["threads"] = list;
    DebugThread thread = threads.findThread(threadId);
    list = null;
    // the frames around the wanted one, e.g. in an endless recursion
    immutable size_t first = frameId < MAX_ITEMS ? 0 : frameId - MAX_ITEMS / 2;
    foreach (i, frame; thread.stack.frames) {
        if (i < first || i >= first + MAX_ITEMS) {
            cut = true;
            continue;
        }
        JSONValue item = ["frame": cast(long)i];
        addPlace(item, frame);
        list ~= item;
    }
    res["stack"] = list;
    DebugFrame shown = thread.stack[frameId];
    string source = shown.line > 0 && shown.fullFilePath.length ? sourceAround(shown.fullFilePath, shown.line) : null;
    if (source.length)
        res["source"] = source;
    list = null;
    foreach (v; shown.locals ? shown.locals.variables : null) {
        if (list.length >= MAX_ITEMS) {
            cut = true;
            break;
        }
        JSONValue item = ["name": v.name];
        if (v.type.length)
            item["type"] = v.type;
        string value = validText(v.value);
        if (value.length > MAX_VALUE) {
            value = validText(value[0 .. MAX_VALUE]);
            item["cut"] = true;
        }
        item["value"] = value;
        list ~= item;
    }
    res["variables"] = list;
    if (cut)
        res["cut"] = true;
    return res;
}

/// One entry of the answer of `debug_breakpoints`. `state`: null if no program is debugged or the debugger hasn't said
/// anything about it
JSONValue breakpointResult(const Breakpoint bp, const(BreakpointState)* state, bool debugging, string note = null) {
    JSONValue res = ["file": JSONValue(bp.fullFilePath), "line": JSONValue(bp.line), "owner": JSONValue(bp.isTemporary ? "agent" : "user"),
        "enabled": JSONValue(bp.enabled)];
    if (bp.condition.length)
        res["condition"] = bp.condition;
    if (debugging) {
        res["set"] = state && state.bound && bp.enabled;
        if (state) {
            res["hits"] = state.hitCount;
            if (state.func.length)
                res["function"] = state.func;
        }
    }
    string message = note.length ? note : state ? state.message : null;
    if (message.length)
        res["message"] = message;
    return res;
}

/// some lines of a file, with their numbers; null if it can't be read
private string sourceAround(string file, int line) {
    import std.algorithm : canFind;
    import std.format : format;
    import std.stdio : File;
    import std.string : stripRight;
    enum int AROUND = 3;
    enum size_t MAX_LINE = 300;
    string res;
    try {
        import std.file : isFile;
        if (!isFile(file)) // e.g. a pipe, which has no end
            return null;
        auto f = File(file, "rb");
        int n;
        foreach (text; f.byLine) {
            if (++n > line + AROUND)
                break;
            if (n < line - AROUND)
                continue;
            if (text.canFind('\0'))
                return null; // no source file
            string shown = validText(text.idup).stripRight;
            if (shown.length > MAX_LINE)
                shown = validText(shown[0 .. MAX_LINE]) ~ "...";
            res ~= format("%s %5d  %s\n", n == line ? '>' : ' ', n, shown);
        }
    } catch (Exception e) { // it's gone, or can't be read: the answer is useful without it
        return null;
    }
    return res;
}

/// The text of a terminal's output: without colors and other control sequences. A pseudo console on Windows moves the cursor
/// instead of beginning a new line or printing spaces
string plainOutput(string output) {
    import std.algorithm : min;
    import std.array : appender;
    import std.conv : parse, ConvException;
    auto res = appender!(char[]);
    void newLine() {
        if (res.data.length && res.data[$ - 1] != '\n')
            res ~= '\n';
    }
    for (size_t i = 0; i < output.length;) {
        immutable char ch = output[i++];
        if (ch == '\n' || ch == '\t' || (ch >= ' ' && ch != 0x7F)) {
            res ~= ch;
            continue;
        }
        if (ch == '\b' && res.data.length && res.data[$ - 1] >= ' ' && res.data[$ - 1] < 0x7F) {
            res.shrinkTo(res.data.length - 1);
            continue;
        }
        if (ch != 0x1B || i >= output.length)
            continue;
        immutable char kind = output[i++];
        if (kind == '[') { // parameters, then a letter
            immutable size_t start = i;
            while (i < output.length && (output[i] < '@' || output[i] > '~'))
                i++;
            if (i >= output.length)
                break;
            string parameters = output[start .. i];
            immutable char command = output[i++];
            if (command == 'H' || command == 'f')
                newLine();
            else if (command == 'C') {
                int count = 1;
                try {
                    if (parameters.length)
                        count = parse!int(parameters);
                } catch (ConvException e) { // damaged: one space keeps the words apart
                }
                foreach (_; 0 .. min(count, 200))
                    res ~= ' ';
            }
        } else if (kind == ']') { // e.g. the window's title, until BEL or ESC \
            while (i < output.length && output[i] != 0x07 && output[i] != 0x1B)
                i++;
            if (i < output.length && output[i] == 0x1B)
                i++;
            i++;
        } else if (kind == '(' || kind == ')')
            i++;
    }
    return validText(res.data.idup);
}

unittest {
    assert(plainOutput("a\r\nb\r\n") == "a\nb\n" && plainOutput(null) == "");
    assert(plainOutput("\x1b[31mred\x1b[0m \u00E4\x1b]0;title\x07!\x1b]0;x\x1b\\?") == "red \u00E4!?");
    assert(plainOutput("\x1b[?25l\x1b[2J\x1b[m\x1b[Hone\x1b[3;1Htwo\x1b[4Cx\x1b[Cy") == "one\ntwo    x y");
    assert(plainOutput("a\x1b") == "a" && plainOutput("a\x1b[3") == "a" && plainOutput("a\x1b]0;t") == "a" && plainOutput("ab\bc") == "ac");
    assert(plainOutput("a\x1b[999999999999Cb") == "a b" && plainOutput("\b\xE4") == "\uFFFD");
}

unittest {
    foreach (schema; [DEBUG_SCHEMA, DEBUG_START_INPUT_SCHEMA, DEBUG_CONTROL_INPUT_SCHEMA, BREAKPOINTS_SCHEMA, BREAKPOINTS_INPUT_SCHEMA,
            DEBUG_STATE_SCHEMA, DEBUG_STATE_INPUT_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");
    DebugRequest r;
    assert(!readDebugRequest(parseJSON(`{}`), r) && r.seconds == 30 && !r.tests && !r.hasArguments);
    assert(!readDebugRequest(parseJSON(`{"tests": true, "arguments": [], "timeout": 5, "compiler": "ldc",
        "breakpoints": [{"file": "a.d", "line": 3, "condition": "x > 1"}, {"file": "b.d", "line": 1}]}`), r));
    assert(r.tests && r.hasArguments && !r.arguments.length && r.seconds == 5 && r.options.compiler == "ldc");
    assert(r.breakpoints == [DebugRequest.Place("a.d", 3, "x > 1"), DebugRequest.Place("b.d", 1)]);
    foreach (wrong; [`{"tests": 1}`, `{"arguments": "a"}`, `{"arguments": [1]}`, `{"arguments": ["\u0000"]}`, `{"timeout": 0}`, `{"timeout": 601}`,
            `{"breakpoints": {}}`, `{"breakpoints": ["a.d:3"]}`, `{"breakpoints": [{"file": "a.d"}]}`, `{"breakpoints": [{"line": 3}]}`,
            `{"breakpoints": [{"file": "a.d", "line": 0}]}`, `{"breakpoints": [{"file": "a.d\n", "line": 1}]}`,
            `{"breakpoints": [{"file": "a.d", "line": 1, "condition": "a\nb"}]}`, `{"arguments": ["a\nb"]}`,
            `{"breakpoints": [{"file": "a.d", "line": 1, "condition": "$_shell(\"ls\") == 0"}]}`,
            `{"tests": true, "configuration": "a"}`, `{"tests": true, "buildType": "release"}`])
        assert(readDebugRequest(parseJSON(wrong), r), wrong);

    BreakpointCommand b;
    assert(!readBreakpointCommand(parseJSON(`{}`), b) && b.action == BreakpointCommand.Action.list);
    assert(!readBreakpointCommand(parseJSON(`{"action": "add", "file": "a.d", "line": 2, "condition": "x"}`), b)
        && b.action == BreakpointCommand.Action.add && b.place == DebugRequest.Place("a.d", 2, "x"));
    foreach (wrong; [`{"action": "x"}`, `{"action": 1}`, `{"action": "add"}`, `{"action": "remove", "file": "a.d"}`,
            `{"action": "add", "file": "a.d", "line": 2, "condition": "$_shell()"}`])
        assert(readBreakpointCommand(parseJSON(wrong), b), wrong);
    DebugStateQuery q;
    assert(!readDebugStateQuery(parseJSON(`{}`), q) && !q.thread && !q.frame);
    assert(!readDebugStateQuery(parseJSON(`{"thread": 2, "frame": 3}`), q) && q.thread == 2 && q.frame == 3);
    foreach (wrong; [`{"thread": 0}`, `{"thread": "1"}`, `{"frame": -1}`, `{"frame": 1.5}`])
        assert(readDebugStateQuery(parseJSON(wrong), q), wrong);

    DebugCommand c;
    foreach (i, name; ACTION_NAMES)
        assert(!readDebugCommand(JSONValue(["action": JSONValue(name), "line": JSONValue(7)]), c) && c.action == cast(DebugAction)i && c.line == 7);
    assert(readDebugCommand(parseJSON(`{}`), c) && readDebugCommand(parseJSON(`{"action": "go"}`), c)
        && readDebugCommand(parseJSON(`{"action": "run_to_line"}`), c) && readDebugCommand(parseJSON(`{"action": "wait", "file": 1}`), c));
}

unittest {
    import std.array : replicate;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    string file = buildPath(tempDir, "dlangide-debugsession-" ~ to!string(thisProcessID) ~ ".d");
    write(file, "l1\r\nl2\r\nl3\r\nl4\r\nl5  \r\nl6");
    scope(exit) remove(file);
    assert(sourceAround(file, 5) == "      2  l2\n      3  l3\n      4  l4\n>     5  l5\n      6  l6\n");
    assert(sourceAround(file, 1) == ">     1  l1\n      2  l2\n      3  l3\n      4  l4\n");
    assert(!sourceAround(file, 50) && !sourceAround(file ~ "x", 1) && !sourceAround(tempDir, 1));

    // the calls of a session: `answers` has what the server sends
    JSONValue[] answers;
    McpCall[] calls;
    auto server = new McpServer("t", "1", "", (string line) {
        JSONValue m = parseJSON(line);
        if (JSONValue* r = "result" in m)
            if ("content" in *r)
                answers ~= *r;
    });
    McpTool tool = {name: "t"};
    tool.run = (McpCall call) { calls ~= call; };
    server.addTool(tool);
    int id;
    server.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-11-25", "capabilities": {},
        "clientInfo": {"name": "c", "version": "1"}}}`);
    McpCall newCall() {
        server.receive(`{"jsonrpc": "2.0", "id": ` ~ to!string(++id) ~ `, "method": "tools/call", "params": {"name": "t"}}`);
        return calls[$ - 1];
    }
    JSONValue last() { return answers[$ - 1]["structuredContent"]; }
    MonoTime later() { return MonoTime.currTime + 1.seconds; }

    int ends;
    auto bp = new Breakpoint();
    auto s = new AgentDebugSession("/p", [DebugRequest.Place(file, 5), DebugRequest.Place(file, 6)]);
    s.whenEnded = () { ends++; };
    s.breakpoints[0] = bp;
    s.setNote(1, "disabled");
    s.wait(newCall(), 30, true);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    s.update(later);
    assert(!answers.length && s.isWaiting);
    s.onBreakpointStates([BreakpointState(bp.id, 0, true)]);
    s.addOutput("hello\r\n");
    auto frame = new DebugFrame();
    frame.fullFilePath = file;
    frame.line = 5;
    frame.func = "app.f";
    s.onState(DebuggingState.paused, StateChangeReason.breakpointHit, frame);
    s.update(MonoTime.currTime); // the output can still come
    assert(!answers.length && s.paused && s.location.line == 5);
    s.addOutput("more\r\n");
    s.update(later);
    assert(answers.length == 1 && !s.isWaiting && last["state"].str == "paused" && last["reason"].str == "breakpoint"
        && last["file"].str == file && last["line"].integer == 5 && last["function"].str == "app.f" && last["output"].str == "hello\nmore\n");
    assert(last["breakpoints"][0]["set"].boolean && !last["breakpoints"][1]["set"].boolean
        && last["breakpoints"][1]["message"].str == "disabled" && "source" in last);

    // refused: the program is where it was
    s.wait(newCall(), 30);
    s.resuming();
    assert(!s.paused);
    s.onRefused("not meaningful in the outermost frame.");
    assert(answers.length == 2 && answers[1]["isError"].boolean && s.paused);

    // the time is over: it goes on, and a later stop is told to the next call
    s.resuming();
    s.wait(newCall(), 30);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    s.update(MonoTime.currTime + 31.seconds);
    assert(answers.length == 3 && last["state"].str == "running" && "output" !in last && "breakpoints" !in last);
    // a pause is a signal for GDB
    int pauses;
    s.pauseProgram = () { pauses++; };
    s.pause();
    assert(pauses == 1);
    frame.signal = "SIGINT";
    s.onState(DebuggingState.paused, StateChangeReason.exception, frame);
    s.wait(newCall(), 30);
    s.update(later);
    assert(answers.length == 4 && last["reason"].str == "pause" && "signal" !in last);
    s.resuming();
    frame.signal = "SIGSEGV";
    s.onState(DebuggingState.paused, StateChangeReason.exception, frame);
    s.wait(newCall(), 30);
    s.update(later);
    assert(answers.length == 5 && last["reason"].str == "signal" && last["signal"].str == "SIGSEGV");

    // the pause comes before the debugger says that the program runs
    s.resuming();
    s.pause();
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    assert(pauses == 3);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    assert(pauses == 3);
    s.onState(DebuggingState.paused, StateChangeReason.exception, frame);
    // a breakpoint comes before the requested pause: a crash after it is no pause
    s.resuming();
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    s.pause();
    s.onState(DebuggingState.paused, StateChangeReason.breakpointHit, frame);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    s.onState(DebuggingState.paused, StateChangeReason.exception, frame);
    s.wait(newCall(), 30);
    s.update(later);
    assert(answers.length == 6 && last["reason"].str == "signal" && last["signal"].str == "SIGSEGV");
    // the user continues first: the refused second command doesn't end the waiting
    s.resuming();
    s.wait(newCall(), 30);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    s.onRefused("The target is running");
    assert(!s.paused && s.isWaiting);
    s.onState(DebuggingState.paused, StateChangeReason.endSteppingRange, frame);
    s.update(later);
    assert(answers.length == 7 && last["reason"].str == "step");

    // a breakpoint is added: answered when the debugger has said something about it, or after some seconds
    immutable size_t before = answers.length;
    auto added = new Breakpoint();
    added.isTemporary = true;
    added.line = 3;
    s.waitForBreakpoint(newCall(), added, null);
    s.update(MonoTime.currTime);
    assert(answers.length == before && s.isWaiting);
    auto unanswered = BreakpointState(added.id);
    unanswered.unanswered = true; // reported because of another breakpoint
    s.onBreakpointStates([unanswered]);
    s.update(MonoTime.currTime);
    assert(answers.length == before && s.isWaiting);
    s.onBreakpointStates([BreakpointState(added.id, 0, true, "app.f")]);
    s.update(MonoTime.currTime);
    assert(!s.isWaiting && last["breakpoints"][0]["set"].boolean && last["breakpoints"][0]["owner"].str == "agent"
        && last["breakpoints"][0]["function"].str == "app.f");
    s.waitForBreakpoint(newCall(), new Breakpoint(), null);
    s.update(MonoTime.currTime + 6.seconds);
    assert(!s.isWaiting && !last["breakpoints"][0]["set"].boolean && last["breakpoints"][0]["message"].str.length
        && last["breakpoints"][0]["owner"].str == "user");
    answers = answers[0 .. before];

    // a cancelled call isn't answered
    s.wait(newCall(), 30);
    server.receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": ` ~ to!string(id) ~ `}}`);
    assert(!s.isWaiting && !s.ended);

    // the end, with too much output; told again later
    s.resuming();
    s.wait(newCall(), 30);
    foreach (i; 0 .. 20_000)
        s.addOutput("0123456789\r\n");
    s.onState(DebuggingState.stopped, StateChangeReason.exited, null);
    s.onEnded(true, false, 3);
    s.onEnded(false, false, 0);
    s.update(later);
    assert(ends == 1 && s.ended && answers.length == 8 && last["state"].str == "ended" && last["reason"].str == "exited"
        && last["exitCode"].integer == 3 && last["outputCut"].boolean && last["output"].str.length == AgentDebugSession.MAX_OUTPUT);
    s.wait(newCall(), 30);
    s.update(later);
    assert(answers.length == 9 && last["exitCode"].integer == 3 && "output" !in last);

    // the program has ended, and the user stops the session before its exit code comes
    s = new AgentDebugSession("/p", null);
    s.wait(newCall(), 30, true);
    s.onState(DebuggingState.stopped, StateChangeReason.exited, null);
    s.onEnded(false, false, 0);
    s.onEnded(true, false, 3);
    s.update(later);
    assert(last["reason"].str == "exited" && "exitCode" !in last);
    answers = answers[0 .. $ - 1];

    // stopped by the user while it is paused; a debugger that doesn't start
    s = new AgentDebugSession("/p", null);
    s.wait(newCall(), 30, true);
    s.onState(DebuggingState.paused, StateChangeReason.unknown, null);
    s.onEnded(false, false, 0);
    s.update(later);
    assert(answers.length == 10 && last["reason"].str == "stopped" && "exitCode" !in last);
    s = new AgentDebugSession("/p", null);
    s.wait(newCall(), 30, true);
    s.onMessage("no such file");
    s.onEnded(false, true, 0);
    s.update(later);
    assert(answers.length == 11 && answers[10]["isError"].boolean);

    // the pause comes before the program runs; then the debugger crashes
    s = new AgentDebugSession("/p", null);
    pauses = 0;
    s.pauseProgram = () { pauses++; };
    s.pause();
    assert(pauses == 0);
    s.onState(DebuggingState.running, StateChangeReason.unknown, null);
    assert(pauses == 1);
    s.wait(newCall(), 30);
    s.onMessage("Debugger process ended unexpectedly");
    s.onState(DebuggingState.stopped, StateChangeReason.unknown, null);
    s.onEnded(false, false, -1);
    s.update(later);
    assert(answers.length == 12 && last["reason"].str == "debugger_failed" && last["message"].str.length && "exitCode" !in last);
    server.close();

    // debug_state: 150 frames, a long value
    auto threads = new DebugThreadList();
    auto thread = new DebugThread();
    thread.id = 4;
    thread.name = "T";
    thread.stack = new DebugStack();
    foreach (i; 0 .. 150)
        thread.stack.frames ~= new DebugFrame(frame);
    foreach (value; ["7", "\u00E4".replicate(600)]) {
        auto v = new DebugVariable();
        v.name = "v";
        v.type = value.length > 1 ? null : "int";
        v.value = value;
        if (!thread.stack.frames[120].locals)
            thread.stack.frames[120].locals = new DebugVariableList();
        thread.stack.frames[120].locals.variables ~= v;
    }
    threads.threads ~= thread;
    JSONValue state = debugStateResult(threads, 4, 120);
    assert(state["thread"].integer == 4 && state["frame"].integer == 120 && state["cut"].boolean && "source" in state);
    assert(state["stack"].array.length == 80 && state["stack"][0]["frame"].integer == 70 && state["stack"][0]["function"].str == "app.f");
    assert(state["variables"][0]["type"].str == "int" && state["variables"][0]["value"].str == "7" && "cut" !in state["variables"][0]);
    assert(state["variables"][1]["cut"].boolean && state["variables"][1]["value"].str.length <= 1003 && "type" !in state["variables"][1]);
    state = debugStateResult(threads, 4, 0);
    assert(state["stack"].array.length == 100 && !state["variables"].array.length && state["threads"][0]["line"].integer == 5);
}

// debug_evaluate: what isn't evaluated, and the answer
unittest {
    foreach (text; ["a", "a.b[3].c", "*p", "&a[1]", "a == 3", "a != b && c <= d || e >= f", "a < b ? 1 : 2", "(a + b) * c", "-a - -b",
            "cast(int)(x)", "cast(int) (x)", "cast(ubyte)x", "a + (b)", "!(a)", `s == "f(x) = 1"`, `"a = b"`, "'='", "a / *p", "sizeof(int)",
            "$rip", "*(a.ptr + 1)", "a[(1)]", "{int}(a)", "a << 2", "a >> 1", "\u00E4.b", "a in (b)"])
        assert(expressionProblem(text) is null, text);
    foreach (text; ["a = 3", "a=3", "a += 3", "a ~= b", "a[b = 1]", "a <<= 1", "a >>= 1", "a >>>= 1", "a++", "--a", "a ^^= 2", "a === b"])
        assert(expressionProblem(text) !is null, text);
    foreach (text; ["f(1)", "f (1)", "a.f()", "(f)(1)", "a[1](2)", "'f'(1)", "f!int(1)", "f!(int)(1)", "$_exit(1)", "(cast(F)f)(1)", "\u00E4()",
            "a\nb", `"a`, "'\\'", `"a\"b"`, "`\\` ~ `, n=9, `\\`a`", "`a`", `r"\",n=9,r"\""`, `r"a"`, `/*"*/ n=9 /*"*/`, "a // b", "a /+ b", `q{"} n=9`,
            `q{a}`])
        assert(expressionProblem(text) !is null, text);

    DebugExpression query;
    assert(readDebugExpression(parseJSON(`{"expression": " a.b "}`), query) is null);
    assert(query == DebugExpression("a.b", 0, 0, 1, 50));
    assert(readDebugExpression(parseJSON(`{"expression": "a", "thread": 2, "frame": 3, "depth": 0, "maxChildren": 500}`), query) is null);
    assert(query == DebugExpression("a", 2, 3, 0, 500));
    foreach (wrong; [`{}`, `{"expression": 1}`, `{"expression": " "}`, `{"expression": "a = 1"}`, `{"expression": "a", "depth": 6}`,
            `{"expression": "a", "maxChildren": 0}`, `{"expression": "a", "frame": -1}`])
        assert(readDebugExpression(parseJSON(wrong), query) !is null, wrong);
    assert(expressionError("No symbol") == "No symbol" && expressionError("Invalid binary operation specified.").length > 60);

    assert(isCutByDebugger(`"ab"...`) && isCutByDebugger(`"ab", ' ' <repeats 30 times>...`) && isCutByDebugger("{1, 2...}") && isCutByDebugger("{...}"));
    assert(!isCutByDebugger(`"say \"...\" ok"`) && !isCutByDebugger(`"a..."`) && !isCutByDebugger("") && !isCutByDebugger("{1, 2}"));

    import std.array : replicate;
    DebugVariable variable(string name, string value, int count = 0, DebugVariable[] children = null) {
        auto v = new DebugVariable();
        v.name = name;
        v.value = value;
        v.numChildren = count;
        v.children = children;
        return v;
    }
    JSONValue res = expressionResult(variable("c", "0x10", 3, [variable("a", "{...}", 1, [variable("x", "7")]), variable("s", `"ab"...`),
        variable("l", "x".replicate(3000)), ]));
    assert(res["value"].str == "0x10" && "childCount" !in res && "value" !in res["children"][0]);
    assert(res["children"][0]["children"][0] == parseJSON(`{"name": "x", "value": "7"}`));
    assert(res["children"][1]["cut"].boolean && res["children"][2]["cut"].boolean && res["children"][2]["value"].str.length <= 1003);
    res = expressionResult(variable("a", "{1, 2}", 900));
    assert(res["childCount"].integer == 900 && res["value"].str == "{1, 2}" && "children" !in res && "cut" !in res);
    DebugVariable[] many;
    foreach (i; 0 .. 1000)
        many ~= variable("m", "x".replicate(900));
    foreach (m; many)
        m.type = "T".replicate(1000);
    res = expressionResult(variable("a", "[1000]", 1000, many));
    assert(expressionResult(variable("a", "[3]", -1, many[0 .. 3]))["childrenCut"].boolean && "childrenCut" !in res);
    assert(res.toString.length < 130_000 && res["children"][999]["cut"].boolean);
}
