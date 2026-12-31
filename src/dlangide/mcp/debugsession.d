/// The tools `debug_start` and `debug_control` of the MCP server (#807): a debug session that the agent has started
module dlangide.mcp.debugsession;

import core.time;
import ddebug.common.debugger;
import dlangide.mcp.buildoptions;
import dlangide.mcp.server;
import dlangide.mcp.tools : BUILD_OPTION_PROPERTIES;
import std.algorithm : among;
import std.json;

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
            if (string error = readPlace(b, place.file, place.line))
                return "breakpoints: " ~ error;
            if (!place.file.length || !place.line)
                return WRONG;
            if (JSONValue* c = "condition" in b) {
                import std.algorithm : any;
                if (c.type != JSONType.string || c.str.any!(ch => ch < ' ')) // it becomes part of a line for the debugger
                    return "breakpoints: condition must be a string in one line";
                import std.algorithm : canFind;
                if (c.str.canFind("$_")) // GDB's own functions: $_shell runs a command
                    return "breakpoints: condition can't use the debugger's functions and variables";
                place.condition = c.str;
            }
            res.breakpoints ~= place;
        }
    }
    return null;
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
    private DebuggingState _state = DebuggingState.loaded;
    private MonoTime _changed;
    private bool _ended;
    private bool _exited;
    private int _exitCode;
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
    @property bool isWaiting() const { return _waiting.length > 0; }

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
            if (_exited && known)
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
    foreach (schema; [DEBUG_SCHEMA, DEBUG_START_INPUT_SCHEMA, DEBUG_CONTROL_INPUT_SCHEMA])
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

    DebugCommand c;
    foreach (i, name; ACTION_NAMES)
        assert(!readDebugCommand(JSONValue(["action": JSONValue(name), "line": JSONValue(7)]), c) && c.action == cast(DebugAction)i && c.line == 7);
    assert(readDebugCommand(parseJSON(`{}`), c) && readDebugCommand(parseJSON(`{"action": "go"}`), c)
        && readDebugCommand(parseJSON(`{"action": "run_to_line"}`), c) && readDebugCommand(parseJSON(`{"action": "wait", "file": 1}`), c));
}

unittest {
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
}
