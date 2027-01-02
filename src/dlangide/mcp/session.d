/// The MCP server of a running IDE (#807): connects the transport, the protocol and the IDE
module dlangide.mcp.session;

import dlangide.mcp.address : McpAddress;
import dlangide.mcp.folders : McpSources;
import dlangide.mcp.buildoptions;
import dlangide.mcp.calltree : McpCallTreeTool;
import dlangide.mcp.completion : McpCompletionTool;
import dlangide.mcp.debugsession;
import dlangide.mcp.dependencies;
import dlangide.mcp.lint;
import dlangide.mcp.server;
import dlangide.mcp.http : HttpExchange, HttpListener;
import dlangide.mcp.httpclients : McpHttpClients;
import dlangide.mcp.stdio;
import dlangide.mcp.format : McpFormatTool;
import dlangide.mcp.imports : McpImportTools;
import dlangide.mcp.rename : McpRenameTool, ModuleRename;
import dlangide.mcp.symbols : McpSymbolTools;
import dlangide.mcp.token : randomText;
import dlangide.mcp.tools;
import dlangide.tools.d.dcdinterface : DCDInterface;
import dlangide.tools.d.formatcode : FormatDefaults;
import dlangide.workspace.workspace;
import dlangui.core.events : CustomEventTarget;
import std.json;

/// what the server needs from the IDE; called in the UI thread
interface McpHost {
    /// what the user allows now
    @property McpAccess mcpAllowed();
    /// the open workspace, null if there is none
    @property Workspace mcpWorkspace();
    /// reads the projects' configurations again: the agent can have changed their files
    void mcpReadConfigurations();
    /// builds a project (null: the startup project) and answers the call when the build has ended
    void mcpBuild(McpCall call, string projectName, bool rebuild, BuildOptions options);
    /// looks for errors in a project (null: the startup project) or only in `files`, without building; answers the call then
    void mcpCheck(McpCall call, string projectName, string[] files, bool tests, BuildOptions options);
    /// what D-Scanner has to read: a project (null: the startup project) or only `files`. False and `error` if that isn't possible
    bool mcpLint(string projectName, string[] files, out LintRequest request, out string error);
    /// runs the tests of a project (null: the startup project), at most `seconds` with their build
    void mcpTest(McpCall call, string projectName, int seconds, BuildOptions options);
    /// builds a project and debugs its program or its tests; answers the call when that stops, ends or runs for long
    void mcpDebugStart(McpCall call, DebugRequest request);
    /// controls the session that `mcpDebugStart` has started, and answers the call then
    void mcpDebugControl(McpCall call, DebugCommand command);
    /// lists the breakpoints, or adds or removes one of the agent's in its paused session
    void mcpDebugBreakpoints(McpCall call, BreakpointCommand command);
    /// answers with the threads, a stack and the variables of a frame, also of the user's session
    void mcpDebugState(McpCall call, DebugStateQuery query);
    /// the value of an expression in a frame of the paused program
    void mcpDebugEvaluate(McpCall call, DebugExpression query);
    /// selects the options in the IDE, all or none, and answers the call
    void mcpSetBuildOptions(McpCall call, string projectName, BuildOptions options);
    /// answers the call with the dependencies of a project (null: the startup project)
    void mcpListDependencies(McpCall call, string projectName);
    /// changes one and answers the call when DUB has ended
    void mcpSetDependency(McpCall call, string projectName, DependencyArguments arguments);
    /// the compilers set in the preferences, and the one of the startup project (null without a project)
    CompilerInfo[] mcpCompilers(out string selected);
    /// the result of the last build
    JSONValue mcpLastBuild();
    @property DCDInterface mcpDcd();
    /// the files and folders that the agent may read
    McpSources mcpSources();
    /// the normalized name of a D file that the agent may change, and what its projects can import; null and `error` if it may not
    string mcpEditableFile(string file, out McpSources sources, out string error);
    /// changes the text of a file, also in its editor; `change` returns the new one, or null to leave the file as it is. Returns why it
    /// failed, null if it didn't
    string mcpChangeFile(string file, scope string delegate(string text) change);
    /// the style for D code that the project's `.editorconfig` doesn't set
    @property FormatDefaults mcpFormatDefaults();
    /// a D file with unsaved changes in the IDE; null if there is none
    string mcpUnsavedSource();
    /// those of the D files that the agent may change
    string[] mcpEditableFiles(string[] files);
    /// changes all these files or none, as `mcpChangeFile`; `change` can set `error` instead
    string mcpChangeFiles(string[] files, scope string delegate(string file, string text, out string error) change);
    /// checks the rename or move of a module (`path`: its file) or package (its folder) to the full name `newName`; changes nothing yet
    ModuleRename mcpRenameModule(string path, string newName);
    /// what the status line shows of the agent changed: its name, the last tool (null if it isn't known), if a call is running
    void mcpStateChanged(string client, string tool, bool busy);
    /// the client closed the connection
    void onMcpClientGone();
}

/// The tools for one or several clients. Messages are read in threads of their own and handled in the UI thread
abstract class McpSession {
    private McpHost _host;
    private McpTool[] _tools;
    private string _version;
    /// null when the session has ended
    private CustomEventTarget _uiThread;

    private this(McpHost host, CustomEventTarget uiThread, string ideVersion) {
        _host = host;
        _uiThread = uiThread;
        _version = ideVersion;
        addTools();
    }

    abstract void start();

    /// see McpServer.checkAllowed(); to be called in the UI thread
    void checkAllowed() {
    }

    /// the window closes, or agents can't connect any more: to be called in the UI thread. What waits for it doesn't run then
    void stop() {
        synchronized (this)
            _uiThread = null;
    }

    private void post(void delegate() dg) {
        synchronized (this) {
            if (_uiThread)
                _uiThread.executeInUiThread(() {
                    if (!isStopped)
                        dg();
                });
        }
    }

    private bool isStopped() {
        synchronized (this)
            return _uiThread is null;
    }

    /// for a client; `send`: see McpServer
    private McpServer newServer(void delegate(string line) send) {
        auto server = new McpServer("DlangIDE", _version, "DlangIDE is an IDE for the D programming language. The tools work on"
            ~ " the workspace that is open in it. File names are absolute.", send);
        server.allowed = () => _host.mcpAllowed;
        foreach (tool; _tools)
            server.addTool(tool);
        return server;
    }

    private void addTool(McpTool tool) {
        _tools ~= tool;
    }

    private void addTools() {
        McpTool info = {
            name: "workspace_info",
            title: "Workspace information",
            description: "The D workspace open in DlangIDE: its DUB projects with their configurations, source folders,"
                ~ " selected compiler and dependencies (name, version, source folders), and the build types. Use it to find out what belongs to the workspace and where"
                ~ " the sources of a used library are.",
            outputSchema: WORKSPACE_INFO_SCHEMA,
            access: McpAccess.read
        };
        info.run = (McpCall call) {
            _host.mcpReadConfigurations();
            call.succeed(workspaceInfo(_host.mcpWorkspace));
        };
        addTool(info);

        McpTool build = {
            name: "build",
            title: "Build",
            description: "Builds a project of the workspace with DUB in DlangIDE, with the compiler, configuration and build"
                ~ " type selected there unless others are given for this build, and returns the errors, warnings and deprecations with their places in the files. Unsaved changes of the"
                ~ " user are saved first. Runs the commands in the project's dub.json, if any.",
            inputSchema: BUILD_INPUT_SCHEMA,
            outputSchema: BUILD_SCHEMA,
            access: McpAccess.build
        };
        build.run = &runBuild;
        addTool(build);

        McpTool check = {
            name: "check",
            title: "Check for errors",
            description: "Finds the errors, warnings and deprecations in a project of the workspace, or only in some of its files,"
                ~ " without building it: much faster than `build`, and no program is written. Templates that nothing uses and errors of"
                ~ " the linker aren't found, nor errors in other files that use the given ones. Unsaved changes of the user are saved first."
                ~ " Runs the preGenerateCommands in the project's dub.json, if any; if one fails, it isn't reported.",
            inputSchema: CHECK_INPUT_SCHEMA,
            outputSchema: CHECK_SCHEMA,
            access: McpAccess.build
        };
        check.run = &runCheck;
        addTool(check);

        McpTool lint = {
            name: "lint",
            title: "D-Scanner's warnings",
            description: "Looks for suspicious code and style problems in a project of the workspace, or only in some of its files,"
                ~ " with D-Scanner and the project's dscanner.ini. It doesn't find compile errors except wrong syntax: use check for them."
                ~ " Files are read as they are saved.",
            inputSchema: LINT_INPUT_SCHEMA,
            outputSchema: LINT_SCHEMA,
            access: McpAccess.build
        };
        lint.run = &runLint;
        addTool(lint);

        McpTool tests = {
            name: "run_tests",
            title: "Run tests",
            description: "Builds and runs the unit tests of a project of the workspace with `dub test` in DlangIDE, and returns the"
                ~ " failures with their places in the files. A module's tests end at its first failure. Unsaved changes of the user are"
                ~ " saved first.",
            inputSchema: TEST_INPUT_SCHEMA,
            outputSchema: TEST_SCHEMA,
            access: McpAccess.build
        };
        tests.run = &runTests;
        addTool(tests);

        McpTool debugStart = {
            name: "debug_start",
            title: "Start debugging",
            description: "Builds a project of the workspace and runs its program or its unit tests in DlangIDE's debugger, until it stops at a"
                ~ " breakpoint or by a signal, or ends. The answer says where it is and what it has printed; go on with debug_control."
                ~ " Without breakpoints it runs to its end. The build type must have debug information, e.g. debug. Your breakpoints are removed"
                ~ " when the session ends; it also stops at those of the user. The program can't get input from you. Unsaved changes of the"
                ~ " user are saved first.",
            inputSchema: DEBUG_START_INPUT_SCHEMA,
            outputSchema: DEBUG_SCHEMA,
            access: McpAccess.build
        };
        debugStart.run = (McpCall call) {
            string project;
            DebugRequest request;
            if (!projectArgument(call, project))
                return;
            if (string error = readDebugRequest(call.arguments, request)) {
                call.fail(error);
                return;
            }
            request.project = project;
            _host.mcpDebugStart(call, request);
        };
        addTool(debugStart);

        McpTool debugControl = {
            name: "debug_control",
            title: "Control the debugged program",
            description: "Steps, continues, pauses or stops the program started with debug_start, and answers when it stops again or ends."
                ~ " The user sees the session in DlangIDE and can control it, too.",
            inputSchema: DEBUG_CONTROL_INPUT_SCHEMA,
            outputSchema: DEBUG_SCHEMA,
            access: McpAccess.build
        };
        debugControl.run = (McpCall call) {
            DebugCommand command;
            if (string error = readDebugCommand(call.arguments, command))
                call.fail(error);
            else
                _host.mcpDebugControl(call, command);
        };
        addTool(debugControl);

        McpTool debugBreakpoints = {
            name: "debug_breakpoints",
            title: "Breakpoints",
            description: "Lists the breakpoints in DlangIDE, yours and those of the user, with the number of hits in this session; or adds or"
                ~ " removes one of yours while the program that you debug is paused. For the start, give them to debug_start.",
            inputSchema: BREAKPOINTS_INPUT_SCHEMA,
            outputSchema: BREAKPOINTS_SCHEMA,
            access: McpAccess.build
        };
        debugBreakpoints.run = (McpCall call) {
            BreakpointCommand command;
            if (string error = readBreakpointCommand(call.arguments, command))
                call.fail(error);
            else
                _host.mcpDebugBreakpoints(call, command);
        };
        addTool(debugBreakpoints);

        McpTool debugState = {
            name: "debug_state",
            title: "State of the debugged program",
            description: "Shows the threads, the stack, and the parameters and local variables of a frame while the debugged program is"
                ~ " paused, also in a debug session of the user.",
            inputSchema: DEBUG_STATE_INPUT_SCHEMA,
            outputSchema: DEBUG_STATE_SCHEMA,
            access: McpAccess.read
        };
        debugState.run = (McpCall call) {
            DebugStateQuery query;
            if (string error = readDebugStateQuery(call.arguments, query))
                call.fail(error);
            else
                _host.mcpDebugState(call, query);
        };
        addTool(debugState);

        McpTool debugEvaluate = {
            name: "debug_evaluate",
            title: "Value of an expression",
            description: "The value of a variable or a D expression in a frame of the paused program, with its fields or elements down to the"
                ~ " given depth, e.g. shape.points, *p, a.length > 3; also in a debug session of the user. It can't assign or call"
                ~ " functions. For an element of a dynamic array write a.ptr[7] with GDB (Linux, macOS), and (*a)[7] if the type shown is a"
                ~ " pointer to an array, like int[]*, as for parameters on Windows: a[7] is wrong there.",
            inputSchema: DEBUG_EVALUATE_INPUT_SCHEMA,
            outputSchema: DEBUG_EVALUATE_SCHEMA,
            access: McpAccess.build
        };
        debugEvaluate.run = (McpCall call) {
            DebugExpression query;
            if (string error = readDebugExpression(call.arguments, query))
                call.fail(error);
            else
                _host.mcpDebugEvaluate(call, query);
        };
        addTool(debugEvaluate);

        McpTool compilers = {
            name: "list_compilers",
            title: "Compilers",
            description: "The D compilers DlangIDE can build with: whether they are installed, their paths and versions, and the one"
                ~ " selected for the startup project.",
            outputSchema: COMPILERS_SCHEMA,
            access: McpAccess.read
        };
        compilers.run = &listCompilers;
        addTool(compilers);

        McpTool options = {
            name: "set_build_options",
            title: "Select build options",
            description: "Changes the compiler and configuration of a project, and the build type of all projects, that are selected in"
                ~ " DlangIDE, also for the user's builds. What is left out stays. For a single build use the parameters of `build`.",
            inputSchema: BUILD_OPTIONS_INPUT_SCHEMA,
            outputSchema: BUILD_OPTIONS_SCHEMA,
            access: McpAccess.build
        };
        options.run = &setBuildOptions;
        addTool(options);

        McpTool errors = {
            name: "get_errors",
            title: "Errors of the last build",
            description: "The errors, warnings and deprecations of the last build in DlangIDE, also of one the user started, without"
                ~ " building. The lines follow changes saved in DlangIDE since then.",
            outputSchema: LAST_BUILD_SCHEMA,
            access: McpAccess.read
        };
        errors.run = (McpCall call) { call.succeed(_host.mcpLastBuild()); };
        addTool(errors);

        McpTool dependencies = {
            name: "list_dependencies",
            title: "Dependencies",
            description: "The DUB dependencies of a project, direct and indirect: what dub.selections.json selects (a version, a local"
                ~ " folder or a repository commit), which versions the packages ask for, and which are downloaded.",
            inputSchema: LIST_DEPENDENCIES_INPUT_SCHEMA,
            outputSchema: DEPENDENCIES_SCHEMA,
            access: McpAccess.read
        };
        dependencies.run = (McpCall call) {
            string project;
            if (projectArgument(call, project))
                _host.mcpListDependencies(call, project);
        };
        addTool(dependencies);

        McpTool dependency = {
            name: "set_dependency",
            title: "Change a dependency",
            description: "Selects a version or a local folder for a dependency of a project in its dub.selections.json, or lets DUB"
                ~ " select the version (reset). DUB then downloads what is missing and selects versions for new indirect"
                ~ " dependencies. If it fails, the file is put back. The project file (dub.json) isn't changed.",
            inputSchema: SET_DEPENDENCY_INPUT_SCHEMA,
            outputSchema: SET_DEPENDENCY_SCHEMA,
            access: McpAccess.edit
        };
        dependency.run = (McpCall call) {
            string project;
            DependencyArguments arguments;
            if (!projectArgument(call, project))
                return;
            if (string error = readDependencyArguments(call.arguments, arguments))
                call.fail(error);
            else
                _host.mcpSetDependency(call, project, arguments);
        };
        addTool(dependency);

        auto symbols = new McpSymbolTools(_host, _uiThread);
        foreach (tool; symbols.tools ~ new McpImportTools(_host, _uiThread).tools ~ new McpFormatTool(_host).tools
                ~ new McpRenameTool(_host, _uiThread, symbols).tools ~ new McpCallTreeTool(_host, _uiThread, symbols).tool
                ~ new McpCompletionTool(_host, _uiThread, symbols).tool)
            addTool(tool);
    }

    /// the call's `project`, null if it is missing; false if the call was answered: it isn't a string
    private static bool projectArgument(McpCall call, out string project) {
        if (JSONValue* p = "project" in call.arguments) {
            if (p.type != JSONType.string) {
                call.fail("project must be a string: the name of a project");
                return false;
            }
            project = p.str;
        }
        return true;
    }

    /// false if the call was answered: the options are wrong
    private static bool optionArguments(McpCall call, out BuildOptions options) {
        if (string error = readBuildOptions(call.arguments, options)) {
            call.fail(error);
            return false;
        }
        return true;
    }

    private void setBuildOptions(McpCall call) {
        string project;
        BuildOptions options;
        if (projectArgument(call, project) && optionArguments(call, options))
            _host.mcpSetBuildOptions(call, project, options);
    }

    private void listCompilers(McpCall call) {
        import core.thread : Thread;
        string selected;
        CompilerInfo[] compilers = _host.mcpCompilers(selected);
        // starting them can take a while
        auto thread = new Thread(() {
            JSONValue result;
            string error;
            try
                result = compilerList(compilers, selected);
            catch (Exception e) // the call must be answered
                error = "The compilers couldn't be started: " ~ e.msg;
            post(() {
                if (error)
                    call.fail(error);
                else
                    call.succeed(result);
            });
        });
        thread.isDaemon = true;
        thread.start();
    }

    private void runTests(McpCall call) {
        string project;
        BuildOptions options;
        int seconds = 600;
        if (!projectArgument(call, project) || !optionArguments(call, options))
            return;
        if (options.configuration || options.buildType) {
            call.fail("run_tests can't choose a configuration or build type: `dub test` uses its own for the tests");
            return;
        }
        if (JSONValue* t = "timeout" in call.arguments) {
            if (t.type != JSONType.integer || t.integer < 1 || t.integer > MAX_TEST_SECONDS) {
                call.fail("timeout must be a number of seconds from 1 to 3600");
                return;
            }
            seconds = cast(int)t.integer;
        }
        _host.mcpTest(call, project, seconds, options);
    }

    private void runCheck(McpCall call) {
        string project;
        string[] files;
        BuildOptions options;
        if (!projectArgument(call, project) || !optionArguments(call, options))
            return;
        if (!filesArgument(call, files))
            return;
        bool tests;
        if (!flagArgument(call, "tests", tests))
            return;
        _host.mcpCheck(call, project, files, tests, options);
    }

    private void runLint(McpCall call) {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread : Thread;
        string project, error;
        string[] files;
        LintRequest request;
        if (!projectArgument(call, project) || !filesArgument(call, files))
            return;
        if (!_host.mcpLint(project, files, request, error)) {
            call.fail(error);
            return;
        }
        auto cancelled = new shared bool;
        call.onCancel = () { atomicStore(*cancelled, true); }; // also when the window closes
        // no daemon: the program is stopped before the IDE ends
        new Thread(() {
            JSONValue result;
            string message;
            try
                result = lint(request, () => atomicLoad(*cancelled));
            catch (Exception e) // the call must be answered
                message = e.msg;
            post(() {
                if (message)
                    call.fail(message);
                else
                    call.succeed(result);
            });
        }).start();
    }

    /// `files`: null if the argument is missing. Answers the call and returns false if it is wrong
    private static bool filesArgument(McpCall call, out string[] files) {
        import std.algorithm : any;
        if (JSONValue* list = "files" in call.arguments) {
            if (list.type == JSONType.array)
                foreach (ref f; list.array)
                    files ~= f.type == JSONType.string ? f.str : null;
            if (!files.length || files.any!(f => !f.length)) {
                call.fail("files must be a list of file names that isn't empty");
                return false;
            }
        }
        return true;
    }

    /// ditto
    private static bool flagArgument(McpCall call, string name, out bool value) {
        if (JSONValue* v = name in call.arguments) {
            if (v.type != JSONType.true_ && v.type != JSONType.false_) {
                call.fail(name ~ " must be true or false");
                return false;
            }
            value = v.type == JSONType.true_;
        }
        return true;
    }

    private void runBuild(McpCall call) {
        string project;
        bool rebuild;
        BuildOptions options;
        if (!projectArgument(call, project) || !optionArguments(call, options) || !flagArgument(call, "rebuild", rebuild))
            return;
        _host.mcpBuild(call, project, rebuild, options);
    }
}

/// The agent that has started the IDE, on stdin and stdout
final class McpStdioSession : McpSession {
    private McpServer _server;
    private McpStdio _stdio;

    this(McpStreams streams, McpHost host, CustomEventTarget uiThread, string ideVersion) {
        super(host, uiThread, ideVersion);
        _stdio = new McpStdio(streams, (string line) { post(() => _server.receive(line)); }, () {
            leaveClientsStderr(); // at once, not when the UI thread has time
            post(&onClientGone);
        });
        _server = newServer(&_stdio.send);
        _server.onChange = () { _host.mcpStateChanged(_server.clientName, _server.lastTool, _server.busy); };
    }

    override void start() {
        _stdio.start();
    }

    override void checkAllowed() {
        _server.checkAllowed();
    }

    override void stop() {
        super.stop();
        _server.close();
        _stdio.finish();
    }

    private void onClientGone() {
        _server.close();
        _host.onMcpClientGone();
    }
}

/// Agents that connect to the open IDE over HTTP
final class McpHttpSession : McpSession {
    private HttpListener _listener;
    private McpHttpClients _clients;
    /// those with a running call
    private bool[McpServer] _busy;

    /// `token`: see HttpListener. Throws if the port can't be used
    this(McpAddress address, string delegate() token, McpHost host, CustomEventTarget uiThread, string ideVersion) {
        super(host, uiThread, ideVersion);
        _clients = new McpHttpClients(&newClient, () => randomText());
        _listener = new HttpListener(address, token, (HttpExchange e) { post(() => _clients.receive(e)); },
            (HttpExchange e) { post(() => _clients.gone(e)); });
    }

    override void start() {
        _listener.start();
    }

    override void stop() {
        super.stop();
        _clients.close();
        _listener.stop();
    }

    private McpServer newClient() {
        McpServer server = newServer((string line) {}); // nothing comes without a message of the client, see McpServer.canNotify
        server.onChange = () {
            if (server.busy)
                _busy[server] = true;
            else
                _busy.remove(server);
            _host.mcpStateChanged(server.clientName, server.lastTool, _busy.length > 0);
        };
        return server;
    }
}

// a message that waits for the UI thread when the session ends isn't handled any more
unittest {
    import std.typecons : BlackHole;
    static class Queue : BlackHole!CustomEventTarget {
        void delegate()[] waiting;
        override void executeInUiThread(void delegate() runnable) {
            waiting ~= runnable;
        }
    }
    static class TestSession : McpSession {
        this(CustomEventTarget uiThread) {
            super(new BlackHole!McpHost, uiThread, "1");
        }
        override void start() {
        }
    }
    auto queue = new Queue;
    auto session = new TestSession(queue);
    int handled;
    session.post(() { handled++; });
    queue.waiting[0]();
    assert(handled == 1);
    session.post(() { handled++; });
    session.stop();
    queue.waiting[1]();
    session.post(() { handled++; });
    assert(handled == 1 && queue.waiting.length == 2);
}
