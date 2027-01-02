module dlangide.ui.frame;

import dlangui.widgets.menu;
import dlangui.widgets.statusline : StatusLineTextPanel;
import dlangui.widgets.tabs;
import dlangui.widgets.layouts;
import dlangui.widgets.editors;
import dlangui.widgets.srcedit;
import dlangui.widgets.controls;
import dlangui.widgets.appframe;
import dlangui.widgets.docks;
import dlangui.widgets.toolbars;
import dlangui.widgets.combobox;
import dlangui.widgets.popup;
import dlangui.dialogs.dialog;
import dlangui.dialogs.filedlg;
import dlangui.dialogs.settingsdialog;
import dlangui.core.stdaction;
import dlangui.core.files;

import dlangide.ui.buildchanges;
import dlangide.ui.errorspanel;
import dlangide.ui.commands;
import dlangide.ui.disassemblyview;
import dlangide.ui.memoryview;
import dlangide.ui.breakpointspanel;
import dlangide.ui.wspanel;
import dlangide.ui.outlinepanel;
import dlangide.tools.d.outline : OutlineSymbol, collectOutlineSafely;
import dlangide.ui.outputpanel;
import dlangide.ui.newfile;
import dlangide.ui.newfolder;
import dlangide.ui.newproject;
import dlangide.ui.dsourceedit;
import dlangide.ui.messages;
import dlangide.ui.homescreen;
import dlangide.tools.d.formatcode : FormatDefaults;
import dlangide.ui.format : formatText;
import dlangide.ui.imports : ImportCommands, ImportSources;
import dlangide.tools.executables : executableExists, toolPath;
import dlangide.ui.settings;
import dlangide.ui.shortcutmodel : checkShortcut, createShortcutModel, ShortcutCheck, ShortcutModel;
import dlangide.ui.stepstatus : ShortcutStepStatus;
import dlangide.ui.debuggerui;
import dlangide.ui.debugprogram;
import ddebug.common.programenv : EnvironmentVariable;

import dlangide.workspace.dependencylist : DependenciesChange, DependencyList, isTrackedByGit, PackageUse, unusedSelections;
import dlangide.workspace.selections : SelectionsUpdate;
import dlangide.workspace.workspace;
import dlangide.workspace.settingsmerge : lockOpenWorkspace;
import dlangide.workspace.project;
import dlangide.builders.builder;
import dlangide.mcp.folders : KnownFolders, McpSources;
import dlangide.mcp.rename : ModulePlace, ModuleRename;
import dlangide.mcp.lint : LintRequest;
import dlangide.builders.check : CheckRequest, describeParameters, ProjectCheck;
import dlangide.tools.editortool;

import ddebug.common.execution;
import ddebug.common.nodebug;
import ddebug.common.debugger;
import ddebug.gdb.gdbinterface;
import dlangide.tools.d.dmdtrace;

import std.datetime.systime : SysTime;
import std.conv;
import std.utf;
import std.algorithm : among, equal, endsWith;
import std.array : empty;
import std.string : split;
import std.path;
import dlangide.mcp.buildoptions : BuildChoice, BuildOptions, CompilerInfo, resolve;
import dlangide.mcp.debugsession : AgentDebugSession, BreakpointCommand, breakpointResult, DebugAction, DebugCommand,
    DebugExpression, DebugObserver, DebugRequest, DebugStateQuery, debugStateResult, expressionError, expressionResult;
import dlangide.mcp.dependencies : changeDependency, changeFailedText, dependencyJson, DependencyArguments;
import dlangide.mcp.address : McpAddress;
import dlangide.mcp.server : emptyJsonObject, mcpAccessName, McpAccess, McpCall, readMcpAccess, validText;
import dlangide.mcp.session;
import dlangide.ui.mcpstatus : McpStatusPanel;
import dlangide.workspace.mcpallow : McpAllowFile, mcpAllowValue, McpHttpFile;
import dlangide.mcp.stdio : McpStreams, surviveTermination;
import dlangide.mcp.token : accessToken, currentToken, TOKEN_FILE;
import dlangide.mcp.tools : buildResult, endOfLog, testResult;
import std.json : JSONValue;
import core.time : MonoTime, msecs, seconds;

// TODO: get version from GIT commit
//version is now stored in file views/VERSION
immutable dstring DLANGIDE_VERSION = toUTF32(import("VERSION"));

/// DialogFlag.Popup when DlangIDE's own dialogs are shown as popups in the main window (console build), else 0 (#567)
@property uint userDialogPopupFlag() {
    return Platform.instance.uiDialogDisplayMode & DialogDisplayMode.userDialogInPopup ? DialogFlag.Popup : 0;
}

bool isSupportedSourceTextFileFormat(string filename) {
    return (filename.endsWith(".d") || filename.endsWith(".di") || filename.endsWith(".dt") || filename.endsWith(".txt") || filename.endsWith(".cpp") || filename.endsWith(".h") || filename.endsWith(".c")
        || filename.endsWith(".json") || filename.endsWith(".sdl") || filename.endsWith(".dd") || filename.endsWith(".ddoc") || filename.endsWith(".xml") || filename.endsWith(".html")
        || filename.endsWith(".html") || filename.endsWith(".css") || filename.endsWith(".log") || filename.endsWith(".hpp"));
}

class BackgroundOperationWatcherTest : BackgroundOperationWatcher {
    this(AppFrame frame) {
        super(frame);
    }
    int _counter;
    /// returns description of background operation to show in status line
    override @property dstring description() { return "Test progress: "d ~ to!dstring(_counter); }
    /// returns icon of background operation to show in status line
    override @property string icon() { return "folder"; }
    /// update background operation status
    override void update() {
        _counter++;
        if (_counter >= 100)
            _finished = true;
        super.update();
    }
}

/// DIDE app frame
class IDEFrame : AppFrame, ProgramExecutionStatusListener, BreakpointListChangeListener, BookmarkListChangeListener,
        McpHost {

    private ToolBarComboBox _projectConfigurationCombo;
    
    MenuItem mainMenuItems;
    WorkspacePanel _wsPanel;
    OutputPanel _logPanel;
    DockHost _dockHost;
    TabWidget _tabs;
    // Is any workspace already opened?
    private auto openedWorkspace = false;

    ///Cache for parsed D files for autocomplete and symbol finding
    import dlangide.tools.d.dcdinterface;
    private DCDInterface _dcdInterface;
    @property DCDInterface dcdInterface() {
        if (!_dcdInterface)
            _dcdInterface = new DCDInterface();
        return _dcdInterface; 
    }

    IDESettings _settings;
    ProgramExecution _execution;

    dstring frameWindowCaptionSuffix = "DLangIDE"d;

    /// `settingsFolder`: null for the default one
    this(Window window, string settingsFolder = null) {
        if (settingsFolder)
            _settingsDir = settingsFolder;
        super();
        window.mainWidget = this;
        window.onFilesDropped = &onFilesDropped;
        window.onCanClose = &onCanClose;
        window.onClose = &onWindowClose;
        window.shortcutStep.connect(&onShortcutStep);
        window.windowStateChanged.connect(&onWindowStateChanged);
        applySettings(_settings);
        // after applySettings: the messages are translated when written, in the UI language from the settings
        _logPanel.logLine(trMsg("MSG_IDE_STARTED"));
        _logPanel.logLine(trMsg("MSG_HINT_OPEN_PROJECT"));
        dumpCompilerPaths();
        caretHistory = new CaretHistory;
    }

    private ShortcutStepStatus _shortcutStepStatus;
    /// the first key of a shortcut with two steps was pressed, or the waiting for the second one is over
    private void onShortcutStep(Window window, Accelerator firstStep, bool waiting) {
        _shortcutStepStatus.update(_statusLine, firstStep, waiting);
    }

    ~this() {
        if (_dcdInterface) {
            destroy(_dcdInterface);
            _dcdInterface = null;
        }
    }

    @property DockHost dockHost() { return _dockHost; }
    @property OutputPanel logPanel() { return _logPanel; }

    /// stop current program execution
    void stopExecution() {
        cancelRestart(); // another program starts, or the window closes (#728)
        if (_execution) {
            _logPanel.logLine(trMsg("MSG_STOPPING_PROGRAM"));
            Log.d("Stopping execution");
            _execution.stop();
            //destroy(_execution);
            _execution = null;
            // its end is reported later, as not current (#663): the next program sets its own text (#668)
            _statusLine.setStatusText(trMsg("MSG_STATUS_STOPPED"));
        }
        if (_debugHandler) {
            // the stopped session reports its end later, maybe while the next program runs (#663): its execution
            // line and panels go now, its callbacks until then are ignored
            _debugHandler.endSession();
            _debugHandler = null;
        }
    }

    /// returns true if program execution or debugging is active
    @property bool isExecutionActive() {
        return _execution !is null;
    }
    
    /// Is any workspace already opened?
    @property bool isOpenedWorkspace() {
        return openedWorkspace;
    }
    
    /// Is any workspace already opened?
    @property void isOpenedWorkspace(bool opened) {
        openedWorkspace = opened;    
    }

    /// called when program execution is stopped
    protected void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {
        executeInUiThread(delegate() {
                Log.d("onProgramExecutionStatus process: ", process.executableFile, " status: ", status, " exitCode: ", exitCode);
                // a program stopped by stopExecution() reports its end later, maybe while another one runs (#663)
                bool current = _execution is process || _execution is null;
                if (current)
                    _execution = null;
                requestActionsUpdate(); // Stop disabled, Run and Debug enabled again (#647)
                // TODO: update state
                switch(status) {
                    case ExecutionStatus.Error:
                        string error;
                        if (auto noDebug = cast(ProgramExecutionNoDebug)process)
                            error = noDebug.errorMessage;
                        _logPanel.logLine(error.length
                            ? trMsg("MSG_CANNOT_RUN_PROGRAM_ERROR", "file", process.executableFile, "error", error)
                            : trMsg("MSG_CANNOT_RUN_PROGRAM", "file", process.executableFile));
                        _logPanel.activateLogTab();
                        break;
                    case ExecutionStatus.Finished:
                        _logPanel.logLine(trMsg("MSG_PROGRAM_EXIT_CODE", "file", process.executableFile, "code", exitCode));
                        break;
                    case ExecutionStatus.Killed:
                        _logPanel.logLine(trMsg("MSG_PROGRAM_KILLED", "file", process.executableFile));
                        break;
                    default:
                        _logPanel.logLine(trMsg("MSG_PROGRAM_FINISHED", "file", process.executableFile));
                        break;
                }
                if (current)
                    showExecutionEnded(status);
            });
    }

    /// the status line after the current program or debug session ended: "Stopped", or nothing if it couldn't
    /// start; the end of a debug session doesn't always come with a stopped state (Debug > Stop while paused,
    /// #664), plain runs have none (#668)
    private void showExecutionEnded(ExecutionStatus status) {
        _statusLine.setBackgroundOperationStatus(null, null);
        _statusLine.setStatusText(status == ExecutionStatus.Error ? ""d : trMsg("MSG_STATUS_STOPPED"));
    }

    /// opens the first error of the failed build (the first warning if it has no error with a position)
    protected void handleBuildError(int result, Project project) {
        _currentBuildIssue = null;
        goToBuildIssue(true);
    }

    /// `tests`: the unit tests instead of the program, also of a library (#200)
    protected void buildAndDebugProject(Project project, bool tests = false) {
        if (!currentWorkspace)
            return;
        if (!project)
            project = currentWorkspace.startupProject;
        if (!project) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_DEBUG_PROJECT"c), UIString.fromId("ERROR_STARTUP_PROJECT_ABSENT"c));
            return;
        }
        buildProject(tests ? BuildOperation.BuildTests : BuildOperation.Build, project, delegate(int result) {
                if (!result) {
                    Log.i("Build completed successfully. Starting debug for project.");
                    debugProject(project, tests ? builtTests(project) : Project.TestProgram.init);
                } else {
                    handleBuildError(result, project);
                }
            });
    }

    /// the test program that the last build has written, from the log; without a file if it wasn't built
    private Project.TestProgram builtTests(Project project) {
        import dlangide.builders.testresults : builtTestProgram;
        string file = builtTestProgram(to!string(_logPanel.compilerLogText));
        return file ? project.findTestProgram(file) : Project.TestProgram.init;
    }

    void debugFinished(ProgramExecution process, ExecutionStatus status, int exitCode) {
        // a session stopped by stopExecution() reports its end later, maybe while another execution runs (#663):
        // its end is logged, the other execution goes on
        bool current = _execution is process || _execution is null;
        if (current) {
            _execution = null;
            _debugHandler = null;
        }
        switch(status) {
            case ExecutionStatus.Error:
                _logPanel.logLine(trMsg("MSG_CANNOT_RUN_PROGRAM", "file", process.executableFile));
                _logPanel.activateLogTab();
                break;
            case ExecutionStatus.Finished:
                _logPanel.logLine(trMsg("MSG_PROGRAM_EXIT_CODE", "file", process.executableFile, "code", exitCode));
                break;
            case ExecutionStatus.Killed:
                _logPanel.logLine(trMsg("MSG_PROGRAM_KILLED", "file", process.executableFile));
                break;
            default:
                _logPanel.logLine(trMsg("MSG_PROGRAM_FINISHED", "file", process.executableFile));
                break;
        }
        // the next program's status stays (#663)
        if (current)
            showExecutionEnded(status);
        requestActionsUpdate(); // Stop disabled, Run and Debug enabled again (#647)
        if (_restartAfter && process is _restartAfter) {
            // Restart (#728): the stopped session has ended
            _restartAfter = null;
            _restartWaits = 0;
            if (tryStartRestart())
                _restartTimer = setTimer(RESTART_WAIT_INTERVAL);
        }
    }

    /**
        Restart (#728): starts the new session for the project to restart once the stopped program no longer holds
        its executable (on Windows the OS ends it after its debugger, asynchronously), or after `RESTART_MAX_WAITS`
        checks: the build reports the executable in use then. Dropped if another program or a build started
        meanwhile, or the project is no longer in the workspace. Returns true to check again.
    */
    private bool tryStartRestart() {
        import std.file : exists, isFile;
        if (_restartProgram.file) {
            auto program = _restartProgram;
            _restartProgram = DebuggedProgram.init;
            // nothing is built: the file needn't be free
            if (!isExecutionActive && !_currentBackgroundOperation)
                debugProgram(program);
            return false;
        }
        Project project = _restartProject;
        if (!project)
            return false;
        project = currentWorkspace ? currentWorkspace.findProjectInWorkspace(project) : null;
        if (!project || isExecutionActive || _currentBackgroundOperation) {
            Log.d("Restart skipped: another program or a build started, or the workspace changed");
            _restartProject = null;
            return false;
        }
        string exe = _debugTests.file ? _debugTests.file : project.executableFileName;
        if (exe.length && exe.exists && exe.isFile && !canWrite(exe) && _restartWaits++ < RESTART_MAX_WAITS)
            return true;
        _restartProject = null;
        buildAndDebugProject(project, _debugTests.file !is null);
        return false;
    }

    override bool onTimer(ulong timerId) {
        if (timerId == _outlineTimer) {
            _outlineTimer = 0;
            updateOutline();
            return false;
        }
        if (timerId == _restartTimer) {
            if (tryStartRestart())
                return true;
            _restartTimer = 0;
            return false;
        }
        if (timerId == _mcpCloseTimer) {
            _mcpCloseTimer = 0;
            onMcpClientGone();
            return false;
        }
        if (timerId == _mcpAllowTimer) {
            if (switchedOffElsewhere) {
                _mcpAllowTimer = 0;
                _settings.mcpHttpSwitchedOff();
                updateMcpServer();
                return false;
            }
            _mcpSession.checkAllowed();
            return true;
        }
        if (timerId == _mcpBuildTimer) {
            if (updateMcpBuilds())
                return true;
            _mcpBuildTimer = 0;
            return false;
        }
        if (timerId == _agentDebugTimer) {
            if (updateAgentDebug())
                return true;
            _agentDebugTimer = 0;
            return false;
        }
        if (timerId == _mcpChangeTimer) {
            if (updateMcpChange())
                return true;
            _mcpChangeTimer = 0;
            return false;
        }
        if (timerId == _autoBuildTimer) {
            if (autoBuildWaits())
                return true;
            _autoBuildTimer = 0;
            startAutoBuild();
            return false;
        }
        if (timerId == _autoBuilderTimer) {
            _autoBuilder.update();
            if (!_autoBuilder.finished)
                return true;
            _autoBuilderTimer = 0;
            autoBuildEnded();
            return false;
        }
        return super.onTimer(timerId);
    }

    /// drops a pending restart (#728): another program started, the workspace changed, the window closes
    private void cancelRestart() {
        _restartAfter = null;
        _restartProject = null;
        _restartProgram = DebuggedProgram.init;
        if (_restartTimer) {
            cancelTimer(_restartTimer);
            _restartTimer = 0;
        }
    }

    DebuggerUIHandler _debugHandler;
    /// the project of the current debug session (#728)
    private Project _debugProject;
    /// its test program if it debugs the unit tests (#200)
    private Project.TestProgram _debugTests;
    /// the program of the current session if no project builds it (#891), else without a file
    private DebuggedProgram _debugProgram;
    /// Restart (#728): the stopped session whose end starts the new one, null if none; the project to debug again
    private ProgramExecution _restartAfter;
    private Project _restartProject;
    /// ditto; a program that no project builds (#891)
    private DebuggedProgram _restartProgram;
    /// Restart (#728): the timer of the checks for the executable, 0 if none; the checks done
    private ulong _restartTimer;
    private int _restartWaits;
    enum RESTART_WAIT_INTERVAL = 100;
    enum RESTART_MAX_WAITS = 30;

    /**
        Debug > Restart (#728): stops the debug session and starts a new one as Debug > Start debugging does
        (build, then debug the same project) once the stopped one has ended and its program no longer holds the
        executable, which the build would refuse to overwrite on Windows (`tryStartRestart()`).
    */
    void restartDebugging() {
        if (!_debugHandler || !_execution)
            return;
        ProgramExecution stopped = _execution;
        Project project = _debugProject;
        auto program = _debugProgram;
        stopExecution();
        _restartAfter = stopped;
        _restartProject = project;
        _restartProgram = program;
    }

    /// `tests`: the unit tests, debugged instead of the project's program if there is a file
    protected void debugProject(Project project, Project.TestProgram tests = Project.TestProgram.init) {
        import std.file;
        stopExecution();
        if (!project) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_DEBUG_PROJECT"c), UIString.fromId("ERROR_STARTUP_PROJECT_ABSENT"c));
            return;
        }
        string executableFileName = tests.file ? tests.file : project.executableFileName;
        if (!executableFileName || !exists(executableFileName) || !isFile(executableFileName)) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_DEBUG_PROJECT"c), UIString.fromId("ERROR_CANNOT_FIND_EXEC"c));
            return;
        }
        if (startDebugger(executableFileName, programOptions(project, tests), "ERROR_CANNOT_DEBUG_PROJECT")) {
            _debugProject = project;
            _debugTests = tests;
        }
    }

    /// Debug > Debug another program: asks for a program that no project builds (#891)
    void askForProgramToDebug() {
        auto dlg = new DebugProgramDialog(window, _settings.debuggedPrograms);
        dlg.start = &debugProgram;
        dlg.show();
    }

    /// debugs a program that no project builds, as `checkedProgram` returns it (#891). It works without a workspace, too
    protected void debugProgram(DebuggedProgram program) {
        stopExecution();
        ProgramOptions options;
        options.args = splitCommandLine(program.args);
        options.dir = program.dir;
        if (startDebugger(program.file, options, "ERROR_CANNOT_DEBUG_PROGRAM")) {
            _debugProgram = program;
            _settings.rememberDebuggedProgram(program);
        }
    }

    /// how a program is started
    private static struct ProgramOptions {
        string[] args;
        /// the working directory
        string dir;
        bool externalConsole;
        EnvironmentVariable[] variables;
        bool inheritEnvironment = true;
    }

    /// `tests`: a test program: started as by DUB, without the arguments and the working directory of the project's program
    private static ProgramOptions programOptions(Project project, Project.TestProgram tests = Project.TestProgram.init) {
        ProgramOptions res;
        res.args = tests.file ? null : splitCommandLine(project.runArgs);
        res.dir = tests.file ? tests.dir : project.workingDirectory;
        res.externalConsole = project.runInExternalConsole;
        res.variables = project.settings.environmentVariables;
        res.inheritEnvironment = project.settings.inheritEnvironment;
        return res;
    }

    /// starts the debug session; false if there is no debugger: a message box with the title `errorTitle` (an id) says so
    private bool startDebugger(string executableFileName, ProgramOptions options, string errorTitle, DebugObserver observer = null) {
        string debuggerExecutable = _settings.debuggerExecutable;
        if (debuggerExecutable.empty) {
            window.showMessageBox(UIString.fromId(errorTitle), UIString.fromId("ERROR_NO_DEBUGGER"c));
            return false;
        }

        GDBInterface program = new GDBInterface();
        DebuggerProxy debuggerProxy = new DebuggerProxy(program, &executeInUiThread);
        debuggerProxy.setDebuggerExecutable(debuggerExecutable);
        setExecutableParameters(debuggerProxy, options, executableFileName);
        _execution = debuggerProxy;
        _debugProject = null; // set by the callers
        _debugTests = Project.TestProgram.init;
        _debugProgram = DebuggedProgram.init;
        _debugHandler = new DebuggerUIHandler(this, debuggerProxy, observer);
        _debugHandler.onBreakpointListUpdated(debugMarks.getBreakpoints());
        _debugHandler.setWatchExpressions(debugMarks.watchExpressions);
        _debugHandler.run();
        return true;
    }

    /// keeps the breakpoints and watch expressions while no workspace is open, until the IDE ends (#891)
    private Workspace _marksWithoutWorkspace;

    /// the workspace the breakpoints and watch expressions are kept in: the open one, else one without a file
    private Workspace debugMarks() {
        if (currentWorkspace)
            return currentWorkspace;
        if (!_marksWithoutWorkspace)
            _marksWithoutWorkspace = new Workspace(null);
        return _marksWithoutWorkspace;
    }

    /// the workspace's source file of a place in the debugger, null if there is none
    ProjectSourceFile findSourceFile(string projectFilePath, string fullFilePath) {
        if (_debugProgram.file)
            projectFilePath = null; // source/app.d of another program isn't the one of the workspace's project (#891)
        return currentWorkspace ? currentWorkspace.findSourceFile(projectFilePath, fullFilePath) : null;
    }

    protected void buildAndRunProject(Project project) {
        if (!currentWorkspace)
            return;
        if (!project)
            project = currentWorkspace.startupProject;
        if (!project) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_RUN_PROJECT"c), UIString.fromId("ERROR_CANNOT_RUN_PROJECT"c));
            return;
        }
        buildProject(BuildOperation.Build, project, delegate(int result) {
                if (!result) {
                    Log.i("Build completed successfully. Running program...");
                    runProject(project);
                } else {
                    handleBuildError(result, project);
                }
            });
    }

    protected void runProject(Project project) {
        import std.file;
        stopExecution();
        if (!project) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_RUN_PROJECT"c), UIString.fromId("ERROR_STARTUP_PROJECT_ABSENT"c));
            return;
        }
        string executableFileName = project.executableFileName;
        if (!executableFileName || !exists(executableFileName) || !isFile(executableFileName)) {
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_RUN_PROJECT"c), UIString.fromId("ERROR_CANNOT_FIND_EXEC"c));
            return;
        }
        auto program = new ProgramExecutionNoDebug;
        setExecutableParameters(program, programOptions(project), executableFileName);
        program.setProgramExecutionStatusListener(this);
        _execution = program;
        _statusLine.setStatusText(trMsg("MSG_STATUS_RUNNING")); // (#668)
        program.run();
    }

    private void setExecutableParameters(ProgramExecution program, ProgramOptions options, string executableFileName) {
        string externalConsoleExecutable = null;
        string tty = _logPanel.terminalDeviceName;
        _logPanel.resetTerminalMode();
        version(Windows) {
            // mago-mi runs the program in the terminal's pseudo console if it supports it (GDBInterface asks it,
            // #508), else in a console window; without an internal terminal (no pseudo console before Windows 10
            // 1809) the program gets a console window
            if (program.isMagoDebugger && (options.externalConsole || tty.empty))
                tty = "external-console";
            else if (options.externalConsole)
                tty = null; // a console program started by the IDE gets its own console window
        } else {
            if (options.externalConsole) {
                externalConsoleExecutable = toolPath(_settings.terminalExecutable);
                if (externalConsoleExecutable)
                    tty = null; // it's used if there is one (#861)
                else
                    _logPanel.logLine(trMsg("MSG_TERMINAL_NOT_FOUND", "tool", _settings.terminalExecutable));
            }
        }
        if (!program.isDebugger)
            _logPanel.logLine(UIString.fromId("MSG_STARTING"c).value ~ " "d ~ toUTF32(executableFileName));
        else
            _logPanel.logLine(UIString.fromId("MSG_STARTING_DEBUGGER"c).value ~ " "d ~ toUTF32(executableFileName));
        const auto status =  program.isDebugger ?  UIString.fromId("DEBUGGING"c).value : UIString.fromId("RUNNING"c).value;
        _statusLine.setBackgroundOperationStatus("debug-start", status);
        import ddebug.common.programenv : gdbEnvironmentCommands, programEnvironment;
        import std.process : environment;
        foreach (ref variable; options.variables)
            if (!variable.valid)
                _logPanel.logLine(trMsg("MSG_INVALID_ENVIRONMENT_VARIABLE", "name", variable.name));
        auto programVariables = programEnvironment(options.variables, options.inheritEnvironment, environment.toAA);
        import std.algorithm.searching : canFind;
        if (program.isDebugger && !program.isMagoDebugger && !_settings.debuggerExecutable.canFind("lldb-mi")) {
            string[] notExact;
            gdbEnvironmentCommands(programVariables, environment.toAA, notExact);
            foreach (name; notExact)
                _logPanel.logLine(trMsg("MSG_GDB_ENVIRONMENT", "name", name));
        }
        program.setExecutableParams(executableFileName, options.args, options.dir, programVariables);
        if (!tty.empty) {
            Log.d("Terminal window device name: ", tty);
            program.setTerminalTty(tty);
            // with mago-mi, the Output panel activates the terminal when mago-mi uses it (#508)
            if (tty != "external-console" && !program.isMagoDebugger)
                _logPanel.activateTerminalTab(true);
        } else
            program.setTerminalExecutable(externalConsoleExecutable);
    }

    void runWithRdmd(string filename) {
        if (!savedBeforeBuild(delegate() { runWithRdmd(filename); }))
            return;
        if (_autoBuilder) {
            if (!_afterAutoBuild) {
                _afterAutoBuild = delegate() { runWithRdmd(filename); };
                requestActionsUpdate();
            }
            return;
        }
        stopExecution();

        string rdmdExecutable = _settings.rdmdExecutable;

        auto program = new ProgramExecutionNoDebug;
        string sourceFileName = baseName(filename);
        string workingDirectory = dirName(filename);
        string[] args;
        {
            args ~= splitCommandLine(_settings.rdmdAdditionalParams);
            auto buildConfig = currentWorkspace ? currentWorkspace.buildConfiguration : BuildConfiguration.Debug;
            args ~= buildType(buildConfig).rdmdParams;
            args ~= sourceFileName;
        }
        _logPanel.logLine(trMsg("MSG_STARTING_RDMD", "file", sourceFileName));
        _statusLine.setBackgroundOperationStatus("run-rdmd", UIString.fromId("RUNNING"c).value);
        program.setExecutableParams(rdmdExecutable, args, workingDirectory, ProgramEnvironment());
        // run in the internal terminal (Output panel) like Run project; external terminal only if there is none
        string tty = _logPanel.terminalDeviceName;
        _logPanel.resetTerminalMode();
        if (!tty.empty) {
            program.setTerminalTty(tty);
            _logPanel.activateTerminalTab(true);
        } else {
            version(Windows) {
            } else {
                program.setTerminalExecutable(_settings.terminalExecutable);
            }
        }
        program.setProgramExecutionStatusListener(this);
        _execution = program;
        _statusLine.setStatusText(trMsg("MSG_STATUS_RUNNING")); // (#668)
        program.run();
    }

    override protected void initialize() {
        _appName = "dlangide";
        //_editorTool = new DEditorTool(this);
        _settings = new IDESettings(buildNormalizedPath(settingsDir, "settings.json"));
        _settings.load();
        _settings.updateDefaults();
        _settings.save();
        super.initialize();
    }

    /// move focus to editor in currently selected tab
    void focusEditor(string id) {
        Widget w = _tabs.tabBody(id);
        if (w) {
            if (w.visible)
                w.setFocus();
        }
    }

    /// source file selected in workspace tree
    bool onSourceFileSelected(ProjectSourceFile file, bool activate) {
        Log.d("onSourceFileSelected ", file.filename, " activate=", activate);
        if (activate)
            return openProjectFile(file);
        return false;
    }

    /// opens a file of the Workspace Explorer: an image (in string import folders, #348) in the system's program, other
    /// files in an editor
    protected bool openProjectFile(ProjectItem file) {
        if (file.isImageFile)
            return openInSystemProgram(file.filename);
        return openSourceFile(file.filename, cast(ProjectSourceFile)file);
    }

    protected bool openInSystemProgram(string filename) {
        version (Windows) {
            return Platform.instance.openURL(filename);
        } else {
            // not openURL(): if the program is missing, Phobos' browse() goes on in the forked process, a second IDE
            import std.process : Config, spawnProcess;
            version (OSX)
                enum program = "open";
            else
                enum program = "xdg-open";
            try {
                spawnProcess([program, filename], null, Config.detached);
                return true;
            } catch (Exception e) {
                // swallowed: reported
                window.showMessageBox(UIString.fromId("ERROR"c), UIString.fromRaw(
                        trMsg("MSG_CANNOT_RUN_PROGRAM_ERROR", "file", program, "error", e.msg)));
                return false;
            }
        }
    }

    /// returns global IDE settings
    @property IDESettings settings() { return _settings; }

    ///
    bool onCompilerLogIssueClick(dstring projectname, dstring filename, int line, int column, ColumnUnit columnUnit)
    {
        Log.d("onCompilerLogIssueClick project=", projectname, " file=", filename, " line=", line, " column=", column);

        import std.conv:to;
        string fname = to!string(filename);
        //import std.path : isAbsolute;
        ProjectSourceFile sourceFile = _wsPanel.findSourceFileItem(fname, isAbsolute(fname) ? true : false, projectname);
        if (openSourceFile(fname, sourceFile)) {
            Log.d("found source file");
            if (sourceFile && _wsPanel.linkWithEditor)
                _wsPanel.selectItem(sourceFile);
            caretHistory.pushNewPosition();
            currentEditor().setCaretPos(line, 0);
            if (line < currentEditor().content.length)
                column = columnToIndex(column, columnUnit, currentEditor().content[line]);
            currentEditor().setCaretPos(line, column);
            caretHistory.pushNewPosition();
        }
        return true;
    }

    void onModifiedStateChange(Widget source, bool modified) {
        //
        Log.d("onModifiedStateChange ", source.id, " modified=", modified);
        int index = _tabs.tabIndex(source.id);
        if (index >= 0) {
            dstring name = toUTF32((modified ? "* " : "") ~ baseName(source.id));
            _tabs.renameTab(index, name);
        }
        _wsPanel.setFileMark(source.id, FileMark.Unsaved, modified);
        if (!modified) {
            // the saved file has U+FFFD instead of the invalid bytes (not on undo to the loaded state)
            if (DSourceEdit ed = cast(DSourceEdit)source) {
                if (!ed.content.invalidCharCount)
                    ed.hideMessage(INVALID_CHARS_MESSAGE);
            }
        }
    }

    bool tryOpenSourceFile(string filename) {
        if (isSupportedSourceTextFileFormat(filename)) {
            return openSourceFile(filename, null, true);
        }
        return false;
    }
    
    /// true if the file is in an import folder of the standard library of the startup project's compiler; for files
    /// opened by name (go to definition, restored tabs), which have no project item (#279)
    protected bool isStandardLibraryFile(string filename) {
        import std.path : buildNormalizedPath, filenameCmp;
        Project project = currentWorkspace ? currentWorkspace.startupProject : null;
        if (!project)
            return false;
        string fn = buildNormalizedPath(filename);
        foreach (dir; project.builderSourcePaths(_settings)) {
            string d = buildNormalizedPath(dir);
            if (fn.length > d.length && filenameCmp(fn[0 .. d.length], d) == 0 && (fn[d.length] == '/' || fn[d.length] == '\\'))
                return true;
        }
        return false;
    }

    bool openSourceFile(string filename, ProjectSourceFile file = null, bool activate = true) {
        if (!file && !filename)
            return false;

        if (!file)
            file = _wsPanel.findSourceFileItem(filename, false);

        //if(!file)
        //    return false;

        if (file)
            filename = file.filename;

        Log.d("openSourceFile ", filename);
        int index = _tabs.tabIndex(filename);
        if (index >= 0) {
            // file is already opened in tab
            if (activate)
                _tabs.selectTab(index, true);
        } else {
            // open new file
            DSourceEdit editor = new DSourceEdit(filename);
            Log.d("trying to open source file ", filename);
            if (file ? editor.load(file) : editor.load(filename)) {
                Log.d("file ", filename, " is opened ok");
                // the first tab is selected inside addTab(), before the editor is in the tab host: its tabChanged
                // finds no editor, and selectTab() below does nothing (#266)
                immutable bool selectedByAdd = _tabs.tabControl.selectedTabId is null;
                _tabs.addTab(editor, toUTF32(baseName(filename)), null, true, filename.toUTF32);
                forgetClosedFile(filename); // open again: no longer in File > Recently closed files (#331)
                index = _tabs.tabIndex(filename);
                TabItem tab = _tabs.tab(filename);
                tab.objectParam = file;
                editor.modifiedStateChange = &onModifiedStateChange;
                editor.messageAction = &onEditorMessageAction;
                editor.deletedFileKeptOpen = &onDeletedFileKeptOpen;
                // by the full path: also in files outside the workspace's projects (#690, #699), and without one (#891)
                editor.breakpointListChanged = this; //onBreakpointListChanged
                editor.setBreakpointList(debugMarks.getFileBreakpoints(filename, file));
                if (currentWorkspace) {
                    editor.bookmarkListChanged = this; //onBookmarkListChanged
                    editor.setBookmarkList(currentWorkspace.getFileBookmarks(filename, file));
                }
                editor.setBuildIssues(buildIssuesOfFile(filename)); // (#27)
                rememberTextForBuild(editor); // it can be edited before a running build ends (#785)
                editor.textSaved = &onTextSaved;
                editor.buildIssueLinesChanged = delegate() {
                    if (ErrorsWidget panel = cast(ErrorsWidget)_logPanel.getTabs.tabBody(ErrorsWidget.ID))
                        panel.updatePositions();
                };
                applySettings(editor, settings);
                if (file ? file.readOnly : isStandardLibraryFile(filename)) {
                    // a file of a DUB package or of the standard library (#279)
                    editor.readOnly = true;
                    editor.showMessage("library-read-only", UIString.fromId("MSG_LIBRARY_FILE_READ_ONLY"c).value);
                }
                showInvalidCharsMessage(editor);
                if (activate)
                    _tabs.selectTab(index, true);
                if( filename.endsWith(".d") || filename.endsWith(".di") )
                    editor.editorTool = new DEditorTool(this);
                else
                    editor.editorTool = new DefaultEditorTool(this);
                _tabs.layout(_tabs.pos);
                editor.editorStateChange = _statusLine;
                // the Outline panel follows the editor's text and caret (#266)
                editor.editorStateChange.connect(delegate(Widget source, ref EditorStateInfo info) {
                    onEditorCaretMoved(editor);
                });
                editor.contentChange.connect(delegate(EditableContent content) {
                    onEditorContentChanged(editor);
                });
                if (selectedByAdd)
                    updateOutline();
            } else {
                Log.d("file ", filename, " cannot be opened");
                destroy(editor);
                if (window)
                    window.showMessageBox(UIString.fromId("ERROR_OPEN_FILE"c), UIString.fromId("ERROR_OPENING_FILE"c) ~ " " ~ toUTF32(filename));
                return false;
            }
        }
        if (activate) {
            focusEditor(filename);
        }
        requestLayout();
        return true;
    }

    /// id of the editor message bar shown when a file was loaded with invalid characters (#532)
    enum INVALID_CHARS_MESSAGE = "invalid-chars";

    /// warns that invalid characters (byte sequences) were replaced by U+FFFD when the file of the editor was
    /// loaded (#532): saving writes U+FFFD instead of the original bytes
    protected void showInvalidCharsMessage(DSourceEdit editor) {
        import std.array : replace;
        uint count = editor.content.invalidCharCount;
        if (!count)
            return;
        dstring position;
        auto positions = editor.content.invalidCharPositions;
        if (positions.length)
            position = ", "d ~ UIString.fromId("MSG_INVALID_CHARS_FIRST_AT"c).value
                .replace("{line}"d, to!dstring(positions[0].line)).replace("{column}"d, to!dstring(positions[0].pos));
        dstring text = UIString.fromId("MSG_INVALID_CHARS_REPLACED"c).value
            .replace("{count}"d, to!dstring(count)).replace("{position}"d, position);
        editor.showMessage(INVALID_CHARS_MESSAGE, text, EditorMessageKind.Warning, null,
            EditorPanelPosition.Top, true).dismissOnEscape = true;
        _logPanel.logLine(toUTF32(editor.filename) ~ ": "d ~ text);
    }

    void showWorkspaceExplorer() {
        _wsPanel.activate();
    }

    static immutable HOME_SCREEN_ID = "HOME_SCREEN";
    void showHomeScreen() {
        int index = _tabs.tabIndex(HOME_SCREEN_ID);
        if (index >= 0) {
            _tabs.selectTab(index, true);
        } else {
            HomeScreen home = new HomeScreen(HOME_SCREEN_ID, this);
            _tabs.addTab(home, UIString.fromId("HOME"c), null, true);
            _tabs.selectTab(HOME_SCREEN_ID, true);
            auto _settings = new IDESettings(buildNormalizedPath(settingsDir, "settings.json"));
            // Auto open last workspace, if no workspace specified in command line and autoOpen flag set to true
            const auto recentWorkspaces = settings.recentWorkspaces;
            if (!openedWorkspace && recentWorkspaces.length > 0 && _settings.autoOpenLastProject())
            {
                Action a = ACTION_FILE_OPEN_WORKSPACE.clone();
                a.stringParam = recentWorkspaces[0];
                handleAction(a);
            }
        }
    }

    void hideHomeScreen() {
        _tabs.removeTab(HOME_SCREEN_ID);
    }

    static immutable DISASSEMBLY_ID = "DISASSEMBLY";
    /// the Disassembly tab (#652), null if it isn't open
    @property DisassemblyView disassemblyView() {
        return cast(DisassemblyView)_tabs.tabBody(DISASSEMBLY_ID);
    }
    /// opens the Disassembly tab if it isn't open; selects it if `activate`
    DisassemblyView showDisassembly(bool activate) {
        DisassemblyView view = disassemblyView;
        if (!view) {
            view = new DisassemblyView(DISASSEMBLY_ID);
            view.applySettings(settings);
            _tabs.addTab(view, UIString.fromId("TAB_DISASSEMBLY"c), null, true);
        }
        if (activate)
            _tabs.selectTab(DISASSEMBLY_ID, true);
        return view;
    }
    /// true if the Disassembly tab is the selected tab
    @property bool disassemblyActive() {
        return _tabs.selectedTabId == DISASSEMBLY_ID;
    }
    void closeDisassembly() {
        if (_tabs.tabIndex(DISASSEMBLY_ID) >= 0)
            closeTab(DISASSEMBLY_ID);
    }

    static immutable MEMORY_ID = "MEMORY";
    /// the Memory tab (#653), null if it isn't open
    @property MemoryPanel memoryView() {
        return cast(MemoryPanel)_tabs.tabBody(MEMORY_ID);
    }
    /// opens the Memory tab if it isn't open, and selects it
    MemoryPanel showMemory() {
        MemoryPanel view = memoryView;
        if (!view) {
            view = new MemoryPanel(MEMORY_ID);
            view.applySettings(settings);
            _tabs.addTab(view, UIString.fromId("TAB_MEMORY"c), null, true);
        }
        _tabs.selectTab(MEMORY_ID, true);
        return view;
    }
    /// true if the Memory tab is the selected tab
    @property bool memoryActive() {
        return _tabs.selectedTabId == MEMORY_ID;
    }
    void closeMemory() {
        if (_tabs.tabIndex(MEMORY_ID) >= 0)
            closeTab(MEMORY_ID);
    }

    /// uiState key: the Workspace Explorer follows the active editor (#341)
    enum LINK_WITH_EDITOR = "workspaceLinkWithEditor";

    /// "Link with Editor" switched on or off in the Workspace Explorer title bar
    /// the Outline panel is shown (uiState; hidden by default)
    enum OUTLINE_VISIBLE = "outlineVisible";
    /// its "Sort by name" toggle (uiState)
    enum OUTLINE_SORT_BY_NAME = "outlineSortByName";
    /// the outline is collected again this long after the last edit (ms)
    enum OUTLINE_UPDATE_DELAY = 500;

    protected OutlinePanel _outlinePanel;
    /// the outline being collected (DCD thread)
    protected DCDTask _outlineTask;
    protected ulong _outlineTimer;
    /// the editor whose outline is shown
    protected DSourceEdit _outlineEditor;
    /// the item chosen in the panel while its outline was out of date (after an edit): the caret goes to its symbol in
    /// the new outline
    protected string _outlineJumpKey;
    protected bool _outlineJumpFocus;

    /// collects the outline of the current editor's D file for the Outline panel, if it is shown; no outline for
    /// other tabs
    protected void updateOutline() {
        if (_outlineTimer) {
            cancelTimer(_outlineTimer);
            _outlineTimer = 0;
        }
        if (_outlineTask) {
            _outlineTask.cancel();
            _outlineTask = null;
        }
        if (_outlinePanel.visibility != Visibility.Visible)
            return;
        DSourceEdit ed = currentEditor;
        if (ed && !ed.isDSourceFile)
            ed = null; // no outline for other files, also for a D file saved under another extension
        if (ed !is _outlineEditor) {
            // another editor (or none): its outline follows; the old one's is not shown meanwhile
            _outlineEditor = null;
            _outlineJumpKey = null;
            _outlinePanel.clear();
        }
        if (!ed)
            return;
        string fileName = ed.filename;
        _outlineTask = dcdInterface.outline(window, fileName, std.utf.toUTF8(ed.text), delegate(OutlineSymbol[] symbols) {
            _outlineTask = null;
            if (currentEditor !is ed)
                return; // another tab since: its own update follows
            _outlineEditor = ed;
            _outlinePanel.setOutline(fileName, symbols);
            _outlinePanel.selectAt(ed.caretPos.line, ed.caretPos.pos);
            if (_outlineJumpKey.length) {
                string key = _outlineJumpKey;
                _outlineJumpKey = null;
                if (const(OutlineSymbol)* s = _outlinePanel.symbolOf(key))
                    gotoOutlineSymbol(ed, s.withoutChildren, _outlineJumpFocus);
            }
        });
    }

    /// the tab of `ed` was removed: the Outline panel must not keep showing its outline when no tab change followed
    /// (the last tab closed); after a tab change it shows the new tab's already
    protected void outlineEditorRemoved(DSourceEdit ed) {
        if (ed && ed is _outlineEditor)
            updateOutline();
    }

    /// an edit in an editor: its outline is collected again when the typing pauses
    protected void onEditorContentChanged(DSourceEdit ed) {
        if (ed !is currentEditor || _outlinePanel.visibility != Visibility.Visible)
            return;
        if (_outlineTimer)
            cancelTimer(_outlineTimer);
        _outlineTimer = setTimer(OUTLINE_UPDATE_DELAY);
    }

    /// the caret moved in an editor: the Outline panel selects the declaration at it
    protected void onEditorCaretMoved(DSourceEdit ed) {
        if (_outlineTimer || _outlineTask)
            return; // the positions are from before the last edit: the new outline selects the caret's symbol
        if (ed is _outlineEditor && ed is currentEditor && _outlinePanel.visibility == Visibility.Visible)
            _outlinePanel.selectAt(ed.caretPos.line, ed.caretPos.pos);
    }

    /// moves the current editor's caret to a declaration of its outline (Outline panel, Quick Outline); with `focus`
    /// (Quick Outline, Enter or a double click in the panel) the editor gets the focus and the jump goes into the
    /// caret history (Go to previous position), not while the panel's selection only follows clicks and arrow keys
    protected void gotoOutlineSymbol(DSourceEdit ed, OutlineSymbol symbol, bool focus) {
        if (!ed || ed !is currentEditor)
            return;
        if (focus)
            caretHistory.pushNewPosition();
        ed.setCaretPos(symbol.line, symbol.column, true, true);
        if (focus) {
            ed.setFocus();
            caretHistory.pushNewPosition();
        }
    }

    /// Quick Outline (#128): the declarations of the current D file in a popup; the chosen one gets the caret
    void showQuickOutline() {
        import dlangide.ui.quickoutline : QuickOutlineDialog;
        DSourceEdit ed = currentEditor;
        if (!ed || !ed.isDSourceFile)
            return;
        // parsed here: the popup needs the outline at once (a large file takes some tens of ms)
        OutlineSymbol[] symbols = collectOutlineSafely(ed.filename, std.utf.toUTF8(ed.text));
        auto dlg = new QuickOutlineDialog(window, symbols, ed.caretPos.line, ed.caretPos.pos);
        dlg.gotoSymbol = delegate(OutlineSymbol symbol) {
            // after the popup is gone: the editor gets the focus
            window.executeInUiThread(delegate() { gotoOutlineSymbol(ed, symbol, true); });
        };
        dlg.show();
    }

    protected void onLinkWithEditorChange(bool linked) {
        _settings.uiState.setBoolean(LINK_WITH_EDITOR, linked);
        // switched on: select the file of the active editor, as Eclipse does
        if (linked) {
            if (DSourceEdit ed = currentEditor)
                if (ed.projectSourceFile)
                    _wsPanel.selectItem(ed.projectSourceFile);
        }
    }

    void onTabChanged(string newActiveTabId, string previousTabId) {
        // the popups of the editor left behind would stay over the new tab (Ctrl+Tab, Ctrl+1..9, #141)
        if (DSourceEdit previous = cast(DSourceEdit)_tabs.tabBody(previousTabId))
            previous.closePopups();
        int index = _tabs.tabIndex(newActiveTabId);
        if (index >= 0) {
            TabItem tab = _tabs.tab(index);
            ProjectSourceFile file = cast(ProjectSourceFile)tab.objectParam;
            if (file) {
                //setCurrentProject(file.project);
                // tab is source file editor
                if (_wsPanel.linkWithEditor)
                    _wsPanel.selectItem(file);
                focusEditor(file.filename);
            }
            //window.windowCaption(tab.text.value ~ " - "d ~ frameWindowCaptionSuffix);
        } else {
            //window.windowCaption(frameWindowCaptionSuffix);
        }
        updateOutline();
        requestActionsUpdate();
    }

    /// the ids of all tabs in the order of the tab bar, including those that don't fit and are only in its "more" menu
    /// (between the shown ones, where they were opened); with `shownOnly`, only the tabs shown (#141)
    protected string[] tabBarIds(bool shownOnly) {
        string[] ids;
        TabControl control = _tabs.tabControl;
        foreach (i; 0 .. control.childCount) {
            auto item = cast(TabItemWidget)control.child(i); // the first child is the "more" button
            if (item && (!shownOnly || item.visibility == Visibility.Visible))
                ids ~= item.tabItem.id;
        }
        return ids;
    }

    /// selects the tab `id` and focuses its content; nothing for null. `onTabChanged` focuses only editors of project
    /// files: the focus would stay in the editor just hidden, e.g. going to a file from outside the projects
    protected void selectTabById(string id) {
        if (!id.length)
            return;
        _tabs.selectTab(id, true);
        _tabs.focusSelectedTab();
    }

    // returns DSourceEdit from currently active tab (if it's editor), null if current tab is not editor or no tabs open
    DSourceEdit currentEditor() {
        return cast(DSourceEdit)_tabs.selectedTabBody();
    }

    /// the editor and line (0-based) of Run to cursor (#727): the editor's context menu passes both (the line where
    /// it was opened), the Debug menu means the caret's line in the current editor; null if it isn't a D source file
    private DSourceEdit runToCursorTarget(const Action a, out int line) {
        DSourceEdit editor = a.objectParam ? cast(DSourceEdit)a.objectParam : currentEditor;
        if (!editor || !editor.isDSourceFile || !editor.filename.length)
            return null;
        line = a.longParam >= 0 ? cast(int)a.longParam : editor.caretPos.line;
        return editor;
    }

    /// close tab w/o confirmation
    void closeTab(string tabId) {
        // changes not saved are discarded: breakpoints and bookmarks go back to their lines in the file (#708)
        DSourceEdit closed = cast(DSourceEdit)_tabs.tabBody(tabId);
        if (closed) {
            closed.discardMarkChanges();
            closed.closePopups(); // the window would lay them out beside the destroyed editor
        }
        _wsPanel.setFileMark(tabId, FileMark.Unsaved, false); // closed, changes saved or discarded
        if (_wsPanel.linkWithEditor)
            _wsPanel.selectItem(null);
        _tabs.removeTab(tabId);
        outlineEditorRemoved(closed);
        _statusLine.hideEditorState();
        _tabs.focusSelectedTab();
    }

    /// closes a tab without asking, as `closeTab`; an editor's file goes to File > Recently closed files (#331): for
    /// the user closing a tab, not for tabs closed with the workspace or because their file was deleted
    protected void closeEditorTab(string tabId) {
        immutable bool editor = cast(DSourceEdit)_tabs.tabBody(tabId) !is null;
        closeTab(tabId);
        if (editor)
            rememberClosedFiles([tabId]);
    }

    void renameTab(string oldfilename, string newfilename) {
        int index = _tabs.tabIndex(newfilename);
        if (index >= 0) {
            // file is already opened in tab - close it
            DSourceEdit replaced = cast(DSourceEdit)_tabs.tabBody(newfilename);
            if (replaced) { // as in closeTab (#708)
                replaced.discardMarkChanges();
                replaced.closePopups();
            }
            _tabs.removeTab(newfilename);
            outlineEditorRemoved(replaced);
        }
        int oldindex = _tabs.tabIndex(oldfilename);
        if (oldindex >= 0) {
            _tabs.renameTab(oldindex, newfilename, UIString.fromRaw(newfilename.baseName));
        }
        forgetClosedFile(newfilename); // open now (Save As, Rename): no longer a recently closed file (#331)
    }

    /// close all editor tabs
    void closeAllDocuments() {
        for (int i = _tabs.tabCount - 1; i >= 0; i--) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (ed) {
                closeTab(ed.id);
            }
        }
    }

    /// returns array of all opened source editors
    DSourceEdit[] allOpenedEditors() {
        DSourceEdit[] res;
        for (int i = _tabs.tabCount - 1; i >= 0; i--) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (ed) {
                res ~= ed;
            }
        }
        return res;
    }

    /// save all modified documents (File -> Save all)
    void saveAllDocuments() {
        foreach (ed; allOpenedEditors()) {
            if (ed.content.modified && !saveDocument(ed))
                return; // stop instead of showing one message per file
        }
    }

    /// saves an editor's text (DSourceEdit.saveChecked); if it isn't saved (an error is shown, or the editor asks
    /// whether to overwrite a file changed on disk), its tab is selected and false is returned; afterSaveQuestion
    /// runs if the user then chooses Overwrite (and the text is saved) or Reload
    protected bool saveDocument(DSourceEdit ed, void delegate() afterSaveQuestion = null) {
        if (ed.saveChecked(afterSaveQuestion))
            return true;
        _tabs.selectTab(ed.id);
        return false;
    }

    /**
    Workspace > Refresh: closes editor tabs of files removed from the file system that have no unsaved changes, and
    checks the other editors for changes by other programs (reload or message bar, as set in Preferences > Editors;
    the editors also check their file when they get the focus).
    */
    void closeRemovedDocuments() {
        import std.file;
        for (int i = _tabs.tabCount - 1; i >= 0; i--) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (!ed)
                continue;
            bool missing = !exists(ed.id) || !isFile(ed.id);
            FileChangeKind kind = ed.checkExternalChange();
            // not when the user chose Keep for the deleted file: the check then reports no change
            if (!ed.content.modified && missing
                    && (kind == FileChangeKind.deleted || ed.externalChangeMode == ExternalChangeMode.ignore))
                closeTab(ed.id);
        }
    }

    /// the "file deleted" message appeared in an editor with unsaved changes
    protected void onDeletedFileKeptOpen(DSourceEdit ed) {
        _logPanel.logLine(trMsg("MSG_FILE_DELETED_KEPT_OPEN", "file", ed.id));
    }

    /// buttons of editor message bars
    protected bool onEditorMessageAction(EditBox source, string messageId, const Action action) {
        DSourceEdit ed = cast(DSourceEdit)source;
        if (!ed || messageId != EditBox.EXTERNAL_CHANGE_MESSAGE_ID || action.id != IDEActions.WindowCloseDocument)
            return false; // the editor handles the other buttons of its external change message
        // Close on the "file deleted" bar: close the tab, asking about the unsaved changes as usual; posted, because
        // closing the tab destroys the editor and the bar, which is still handling the click
        string tabId = ed.id;
        window.executeInUiThread(delegate() { onTabClose(tabId); });
        return true;
    }

    /// the first editor of a D source file with unsaved changes, or null
    protected DSourceEdit unsavedDSourceEditor() {
        foreach (ed; allOpenedEditors())
            if (ed.isDSourceFile && ed.content.modified)
                return ed;
        return null;
    }

    /**
    Find References (#747): the uses of the symbol at the caret of the current editor in the workspace, in the
    References tab. DCD reads the files from disk: D files with unsaved changes are saved first, after asking.
    */
    void findReferences() {
        searchFromCaret(SearchKind.references);
    }

    /**
    Call Tree (#757): the callers of the symbol at the caret of the current editor in the workspace, in the Call
    Tree tab; the callers of a caller are searched when its row is expanded. Saves first, as Find References.
    */
    void showCallTree() {
        searchFromCaret(SearchKind.callTree);
    }

    /**
    Rename Symbol (#759): asks for the new name of the symbol at the caret, searches its references as Find
    References does (in the References tab), then asks before renaming them in the files of the workspace's
    projects. Saves first, as Find References.
    */
    void renameSymbol() {
        import dlangide.tools.d.renamesymbol : isIdentifierName;
        import std.string : strip;
        DSourceEdit ed = currentEditor;
        if (!ed || !ed.isDSourceFile)
            return;
        dstring oldName = ed.identifierAtCaret();
        string tabId = ed.id;
        window.showInputBox(UIString.fromId("RENAME_SYMBOL_TITLE"c),
            UIString.fromRaw(trMsg("RENAME_NEW_NAME", "name", oldName)), oldName, delegate(dstring text) {
                string newName = std.utf.toUTF8(text.strip);
                if (newName == std.utf.toUTF8(oldName))
                    return;
                if (!isIdentifierName(newName)) {
                    window.showMessageBox(UIString.fromId("RENAME_SYMBOL_TITLE"c),
                        UIString.fromRaw(trMsg("RENAME_INVALID_NAME", "name", newName)));
                    return;
                }
                // the input box is gone: the editor may be too
                if (auto editor = cast(DSourceEdit)_tabs.tabBody(tabId))
                    searchFromCaret(SearchKind.rename, editor, newName);
            });
    }

    /// what `searchFromCaret` starts
    protected enum SearchKind { references, callTree, rename }

    /// Find References, Call Tree or Rename Symbol from the caret of the current editor
    protected void searchFromCaret(SearchKind kind) {
        DSourceEdit ed = currentEditor;
        if (ed && ed.isDSourceFile)
            searchFromCaret(kind, ed, null);
    }

    /// Find References, Call Tree or Rename Symbol (to `newName`) from the caret of `ed`, after saving the modified D
    /// files (asked)
    protected void searchFromCaret(SearchKind kind, DSourceEdit ed, string newName) {
        if (!unsavedDSourceEditor()) {
            startFindReferences(ed, kind, newName);
            return;
        }
        string tabId = ed.id;
        string titleId, messageId;
        final switch (kind) {
            case SearchKind.references:
                titleId = "FIND_REFERENCES";
                messageId = "MSG_SAVE_BEFORE_FIND_REFERENCES";
                break;
            case SearchKind.callTree:
                titleId = "CALL_TREE";
                messageId = "MSG_SAVE_BEFORE_CALL_TREE";
                break;
            case SearchKind.rename:
                titleId = "RENAME_SYMBOL_TITLE";
                messageId = "MSG_SAVE_BEFORE_RENAME";
                break;
        }
        window.showMessageBox(UIString.fromId(titleId), UIString.fromId(messageId),
            [ACTION_SAVE_ALL, ACTION_CANCEL], 0, delegate(const Action result) {
                if (result.id != StandardAction.SaveAll)
                    return true;
                // stops at a failed save or a file changed on disk (its question is shown): then no search
                saveAllDocuments();
                auto editor = cast(DSourceEdit)_tabs.tabBody(tabId);
                if (editor && !unsavedDSourceEditor())
                    startFindReferences(editor, kind, newName);
                return true;
            });
    }

    /// starts the search of `findReferences` (or of `showCallTree`, or of `renameSymbol` with `newName`) in the DCD
    /// thread: the D files and import paths of all projects
    protected void startFindReferences(DSourceEdit ed, SearchKind search, string newName) {
        import dlangide.ui.referencespanel;
        import dlangide.ui.calltreepanel;
        import dlangide.ui.rename : SymbolRename;
        bool callTree = search == SearchKind.callTree;
        // the task maps the caret onto the file as saved: the editor reacts to a change on disk first (reloads its
        // text or shows its message, as set in the options); then no search: the text isn't the file's, or the
        // caret's line and column now point into the reloaded text, maybe at another symbol. No check when the
        // editors ignore changes: the text can't be reloaded then, so the search runs on the file as it is
        FileChangeKind kind = ed.checkExternalChange();
        if (kind != FileChangeKind.unchanged) {
            bool reloaded = ed.content.checkExternalChange() == FileChangeKind.unchanged;
            dstring message = UIString.fromId(reloaded ? "REFERENCES_FILE_RELOADED"c
                : "REFERENCES_FILE_CHANGED"c).value;
            if (callTree)
                callTreePanel().showMessage(message);
            else
                referencesPanel().showMessage(message);
            return;
        }
        string[] files;
        string[] importPaths;
        workspaceSourceFiles(ed, files, importPaths);
        if (callTree) {
            CallTreeWidget tree = callTreePanel();
            FindReferencesCallbacks treeCallbacks = tree.newSearch();
            // a row's callers: in the files of this search, read when the row is expanded
            tree.searchCallers = delegate(ReferenceTarget target, FindReferencesCallbacks callbacks) {
                return dcdInterface.findReferencesTo(window, importPaths, target, files, callbacks);
            };
            tree.searchStarted(dcdInterface.findReferences(window, importPaths, ed.filename, ed.caretPos.line,
                    ed.caretPos.pos, files, treeCallbacks));
            return;
        }
        ReferencesWidget panel = referencesPanel();
        FindReferencesCallbacks callbacks = panel.newSearch();
        if (search == SearchKind.rename) {
            // only the files of the workspace's projects are written, not `ed`'s file if it is outside them
            string[] workspaceFiles;
            string[] unused;
            workspaceSourceFiles(null, workspaceFiles, unused);
            auto rename = new SymbolRename(window, newName, workspaceFiles);
            rename.editorOf = delegate(string fileName) { return editorOfFile(fileName); };
            rename.showResult = delegate(dstring text) {
                // the tab may be closed by now (`panel` destroyed): then the result goes nowhere
                if (_logPanel.getTabs.tabBody("references") is panel)
                    panel.showResult(text);
            };
            callbacks = rename.callbacks(callbacks);
        }
        // the task reads the saved file: the caret's line and column, not an offset in the editor's text
        panel.searchStarted(dcdInterface.findReferences(window, importPaths, ed.filename, ed.caretPos.line,
                ed.caretPos.pos, files, callbacks));
    }

    /**
        The D files of the workspace's projects and the import paths of all projects, each once (for Find References
        and Open Type); `ed`'s import paths and file first, if given; with `projects`, only of these projects
    */
    protected void workspaceSourceFiles(DSourceEdit ed, out string[] files, out string[] importPaths,
            Project[] projects = null, bool compilers = true) {
        import std.algorithm : canFind;
        import dlangide.tools.d.dcdreferences : normalizedFileName, fileKey;
        bool[string] seenFiles;
        bool[string] seenPaths;
        void addPaths(string[] paths) {
            foreach (p; paths)
                if (p !in seenPaths) {
                    seenPaths[p] = true;
                    importPaths ~= p;
                }
        }
        void addFile(string fileName) {
            string fn = normalizedFileName(fileName);
            string key = fileKey(fn);
            if (key !in seenFiles) {
                seenFiles[key] = true;
                files ~= fn;
            }
        }
        void addSourceFiles(ProjectItem item) {
            if (item.isFolder) {
                for (int i = 0; i < item.childCount; i++)
                    addSourceFiles(item.child(i));
            } else if (item.filename.endsWith(".d") || item.filename.endsWith(".di")) {
                addFile(item.filename);
            }
        }
        // DCD's module cache is shared: it keeps import paths in the order they were first added (the workspace's
        // warm-up adds them all), so a module found in two paths resolves to the same copy for every project
        if (ed) {
            addPaths(ed.importPaths(settings));
            addFile(ed.filename);
        }
        if (currentWorkspace) {
            foreach (project; projects.length ? projects : currentWorkspace.projects) {
                addPaths(project.importPaths(compilers ? settings : null));
                foreach (i; 0 .. project.items.childCount)
                    if (!project.stringImportPaths.canFind(project.items.child(i).filename)) // no modules (#348)
                        addSourceFiles(project.items.child(i));
            }
        }
    }

    /// Open Type (#750): a dialog listing the types of the workspace, its dependencies and the compiler's imports by
    /// name; the chosen one's declaration opens in an editor
    void showOpenType() {
        import dlangide.ui.opentype;
        if (!currentWorkspace)
            return;
        string[] files;
        string[] importPaths;
        workspaceSourceFiles(null, files, importPaths);
        auto dlg = new OpenTypeDialog(window, dcdInterface, importPaths, files);
        dlg.openType = delegate(TypeDeclaration type) {
            // after the dialog is gone: the editor gets the focus
            window.executeInUiThread(delegate() { openReference(type.fileName, type.line, type.column); });
        };
        dlg.show();
    }

    /// the editor of an open D file (any letter case where the file system ignores it), or null
    protected DSourceEdit editorOfFile(string fileName) {
        import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
        foreach (ed; allOpenedEditors())
            if (ed.filename.length && sameFile(normalizedFileName(ed.filename), fileName))
                return ed;
        return null;
    }

    /// the References tab, created and selected (#747)
    protected auto referencesPanel() {
        import dlangide.ui.referencespanel;
        _logPanel.ensureLogVisible();
        TabWidget tabs = _logPanel.getTabs;
        ReferencesWidget panel = cast(ReferencesWidget)tabs.tabBody("references");
        if (!panel) {
            panel = new ReferencesWidget("references");
            panel.openReference = &openReference;
            tabs.addTab(panel, UIString.fromId("OUTPUT_TAB_REFERENCES"c), null, true);
        }
        tabs.selectTab("references");
        return panel;
    }

    /// the Call Tree tab, created and selected (#757)
    protected auto callTreePanel() {
        import dlangide.ui.calltreepanel;
        _logPanel.ensureLogVisible();
        TabWidget tabs = _logPanel.getTabs;
        CallTreeWidget panel = cast(CallTreeWidget)tabs.tabBody("calltree");
        if (!panel) {
            panel = new CallTreeWidget("calltree");
            panel.openReference = &openReference;
            tabs.addTab(panel, UIString.fromId("OUTPUT_TAB_CALL_TREE"c), null, true);
        }
        tabs.selectTab("calltree");
        return panel;
    }

    /// opens a file at a reference of the References tab (line and column 0-based)
    protected void openReference(string fileName, int line, int column) {
        openPosition(fileName, line, column, ColumnUnit.character);
    }

    /// opens a file at a position (0-based)
    protected void openPosition(string fileName, int line, int column, ColumnUnit columnUnit) {
        if (currentEditor) // the tab stays when all editors are closed
            caretHistory.pushNewPosition();
        if (!openSourceFile(fileName))
            return;
        if (currentEditor.parent)
            currentEditor.parent.layout(currentEditor.parent.pos);
        if (line < currentEditor.content.length)
            column = columnToIndex(column, columnUnit, currentEditor.content[line]);
        currentEditor.setCaretPos(line, column, true, true);
        currentEditor.setFocus();
        caretHistory.pushNewPosition();
    }

    /// returns first unsaved document
    protected DSourceEdit hasUnsavedEdits() {
        for (int i = _tabs.tabCount - 1; i >= 0; i--) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (ed && ed.content.modified) {
                return ed;
            }
        }
        return null;
    }

    /// Save all when closing: saves the modified editors, then closes all tabs and calls onConfirm; stops at a failed
    /// save (or this would never end, #212) and at a file changed on disk (goes on if the user chooses Overwrite)
    protected void saveAllAndClose(void delegate() onConfirm) {
        for (;;) {
            DSourceEdit editor = hasUnsavedEdits();
            if (!editor)
                break;
            if (!saveDocument(editor, delegate() { saveAllAndClose(onConfirm); }))
                return;
        }
        closeAllDocuments();
        onConfirm();
    }

    protected void askForUnsavedEdits(void delegate() onConfirm) {
        DSourceEdit ed = hasUnsavedEdits();
        if (!ed) {
            // no unsaved edits
            onConfirm();
            return;
        }
        string tabId = ed.id;
        // tab content is modified - ask for confirmation
        auto header = UIString.fromId("HEADER_CLOSE_FILE"c);
        window.showMessageBox(header ~ " " ~ toUTF32(baseName(tabId)), UIString.fromId("MSG_FILE_CONTENT_CHANGED"c), 
            [ACTION_SAVE, ACTION_SAVE_ALL, ACTION_DISCARD_CHANGES, ACTION_DISCARD_ALL, ACTION_CANCEL], 
            0, delegate(const Action result) {
                if (result == StandardAction.Save) {
                    // save and close; if saving fails, the error is shown and nothing is closed (#212); if the file
                    // was changed on disk, the editor asks whether to overwrite it
                    if (!saveDocument(ed, delegate() { askForUnsavedEdits(onConfirm); }))
                        return true;
                    askForUnsavedEdits(onConfirm);
                } else if (result == StandardAction.DiscardChanges) {
                    // close, don't save
                    closeTab(tabId);
                    closeAllDocuments();
                    onConfirm();
                } else if (result == StandardAction.SaveAll) {
                    saveAllAndClose(onConfirm);
                } else if (result == StandardAction.DiscardAll) {
                    // close, don't save
                    closeAllDocuments();
                    onConfirm();
                }
                // else ignore
                return true;
            });
    }

    protected void onTabClose(string tabId) {
        Log.d("onTabClose ", tabId);
        int index = _tabs.tabIndex(tabId);
        if (index >= 0) {
            DSourceEdit d = cast(DSourceEdit)_tabs.tabBody(tabId);
            if (d && d.content.modified) {
                // tab content is modified - ask for confirmation
                window.showMessageBox(UIString.fromId("HEADER_CLOSE_TAB"c), UIString.fromId("MSG_TAB_CONTENT_CHANGED"c) ~ ": " ~ toUTF32(baseName(tabId)), 
                    [ACTION_SAVE, ACTION_DISCARD_CHANGES, ACTION_CANCEL], 
                    0, delegate(const Action result) {
                        if (result == StandardAction.Save) {
                            // save and close; keep the tab open if saving fails (the error is shown) or the
                            // editor asks whether to overwrite a file changed on disk
                            if (saveDocument(d, delegate() { closeEditorTab(tabId); }))
                                closeEditorTab(tabId);
                        } else if (result == StandardAction.DiscardChanges) {
                            // close, don't save
                            closeEditorTab(tabId);
                        }
                        // else ignore
                        return true;
                    });
            } else {
                closeEditorTab(tabId);
            }
        }
        requestActionsUpdate();
    }

    /// create app body widget
    override protected Widget createBody() {
        _dockHost = new DockHost();
        _dockHost.layoutPriority = DEVELOP_DOCK_LAYOUT;
        // workspace and output panels start at 25% of the window width/height (default 20%)
        _dockHost.setInitialSpace(DockAlignment.Left, 25);
        _dockHost.setInitialSpace(DockAlignment.Bottom, 25);
        // sizes saved on last exit
        restoreDockSizes();

        //=============================================================
        // Create body - Tabs

        // editor tabs
        _tabs = new TabWidget("TABS");
        _tabs.hiddenTabsVisibility = Visibility.Gone;
        //_tabs.setStyles(STYLE_DOCK_HOST_BODY, STYLE_TAB_UP_DARK, STYLE_TAB_UP_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT);
        _tabs.setStyles(STYLE_DOCK_WINDOW, STYLE_TAB_UP_DARK, STYLE_TAB_UP_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT, STYLE_DOCK_HOST_BODY);
        _tabs.tabChanged = &onTabChanged;
        _tabs.tabClose = &onTabClose;

        _dockHost.bodyWidget = _tabs;

        //=============================================================
        // Create workspace docked panel
        _wsPanel = new WorkspacePanel("workspace");
        _wsPanel.sourceFileSelectionListener = &onSourceFileSelected;
        _wsPanel.workspaceActionListener = &handleAction;
        _wsPanel.sourceFilesChanged = &rebindEditorSourceFiles;
        _wsPanel.standardLibraryPaths = delegate(Project project) { return project.builderSourcePaths(_settings); };
        _wsPanel.linkWithEditor = _settings.uiState.getBoolean(LINK_WITH_EDITOR, true);
        _wsPanel.onLinkWithEditorChange = &onLinkWithEditorChange;
        _wsPanel.dockAlignment = DockAlignment.Left;
        _dockHost.addDockedWindow(_wsPanel);
        _wsPanel.visibility = Visibility.Gone;

        // the Outline panel (#266), right of the editors
        _outlinePanel = new OutlinePanel("outline");
        _outlinePanel.dockAlignment = DockAlignment.Right;
        _outlinePanel.sortByName = _settings.uiState.getBoolean(OUTLINE_SORT_BY_NAME, false);
        _outlinePanel.onSortChange = delegate(bool sorted) {
            _settings.uiState.setBoolean(OUTLINE_SORT_BY_NAME, sorted);
        };
        _outlinePanel.onVisibilityChange = delegate(bool visible) {
            _settings.uiState.setBoolean(OUTLINE_VISIBLE, visible);
            updateOutline();
            // the hidden panel's tree must not keep the focus: the keys would go nowhere
            Widget focused = window ? window.focusedWidget : null;
            if (!visible && focused && (focused is _outlinePanel || _outlinePanel.isChild(focused)))
                _tabs.focusSelectedTab();
        };
        _outlinePanel.gotoSymbol = delegate(string key, OutlineSymbol symbol, bool focus) {
            if (_outlineTimer || _outlineTask) {
                // the positions are from before the last edit: the jump waits for the new outline, collected now
                _outlineJumpKey = key;
                _outlineJumpFocus = focus;
                if (_outlineTimer)
                    updateOutline();
                return;
            }
            gotoOutlineSymbol(_outlineEditor, symbol, focus);
        };
        _dockHost.addDockedWindow(_outlinePanel);
        if (!_settings.uiState.getBoolean(OUTLINE_VISIBLE, false))
            _outlinePanel.visibility = Visibility.Gone;

        _logPanel = new OutputPanel("output");
        _logPanel.compilerLogIssueClickHandler = &onCompilerLogIssueClick;

        _dockHost.addDockedWindow(_logPanel);

        return _dockHost;
    }

    /// the compilers and DUB as set in the preferences: names in the order of the output, and executables
    private string[2][] tools() {
        string[2][] res = [["dub", _settings.dubExecutable], ["rdmd", _settings.rdmdExecutable]];
        foreach (ref t; TOOLCHAINS)
            if (t.id != "default")
                res ~= [t.id, _settings.getToolchainCompilerExecutable(t.id)];
        return res;
    }

    /// what the user has to install (#851)
    void findMissingTools(out bool compiler, out bool dub) {
        dub = !toolPath(_settings.dubExecutable);
        compiler = true;
        foreach (ref t; TOOLCHAINS)
            if (t.id != "default" && toolPath(_settings.getToolchainCompilerExecutable(t.id)))
                compiler = false;
    }

    private void dumpCompilerPaths() {
        foreach (tool; tools()) {
            immutable string name = tool[0];
            string path = toolPath(tool[1]);
            immutable bool isCompiler = name != "dub" && name != "rdmd";
            _logPanel.logLine(path ? trMsg("MSG_TOOL_PATH", "tool", name, "path", path)
                : name == "dub" ? trMsg("MSG_DUB_NOT_FOUND")
                : trMsg(isCompiler ? "MSG_COMPILER_NOT_FOUND" : "MSG_TOOL_NOT_FOUND", "tool", name));
            if (isCompiler)
                dumpCompilerPath(name, path);
        }
        bool compiler, dub;
        findMissingTools(compiler, dub);
        if (!compiler && !dub)
            return;
        import dlangide.tools.installhelp : DMD_DOWNLOAD_URL, installCommand;
        _logPanel.logLine(trMsg(compiler ? "MSG_INSTALL_COMPILER" : "MSG_INSTALL_DUB"));
        if (string command = installCommand(!compiler))
            _logPanel.logLine("    "d ~ command.toUTF32);
        _logPanel.logLine("    "d ~ DMD_DOWNLOAD_URL.toUTF32);
        _logPanel.logLine(trMsg("MSG_INSTALL_THEN"));
    }

    /// looks for the compilers again if the preferences have other ones than `before`
    private void updateTools(string[2][] before) {
        if (tools() == before)
            return;
        dumpCompilerPaths();
        immutable int index = _tabs.tabIndex(HOME_SCREEN_ID);
        if (auto home = index >= 0 ? cast(HomeScreen)_tabs.tabBody(index) : null)
            home.updateMissingTools();
    }

    private void dumpCompilerPath(string compilerName, string compiler) {
        if (!compiler)
            return;
        if (compiler) {
            string[] imports = compilerImportPathsCache.getImportPathsFor(compiler);
            if (imports.length > 0) {
                Log.d(compilerName, " imports:", imports);
                _logPanel.logLine(trMsg("MSG_COMPILER_IMPORTS", "tool", compilerName));
                foreach(s; imports)
                    _logPanel.appendText(null, "    "d ~ to!dstring(s) ~ "\n"d);
            }
        }
    }

    private MenuItem _projectConfigurationMenuItem;
    /// File > Open recent (#119)
    private MenuItem _recentWorkspacesMenuItem;
    /// File > Recently closed files (#331)
    private MenuItem _closedFilesMenuItem;
    /// the recently closed files of the workspace (kept in its .wssettings), or of this session without a workspace,
    /// the last closed first (#331)
    private string[] _closedFiles;
    /// create main menu
    override protected MainMenu createMainMenu() {
        mainMenuItems = createMainMenuItems(_projectConfigurationMenuItem, _recentWorkspacesMenuItem,
            _closedFilesMenuItem);
        updateRecentWorkspacesMenu();
        updateClosedFilesMenu();
        return new IDEMainMenu(mainMenuItems, &_fullscreenKey);
    }

    /// fills File > Recently closed files: at most `closedFilesCount` of the recently closed files, each with its
    /// project and its path in the project's source folder (#331)
    private void updateClosedFilesMenu() {
        import std.algorithm : min;
        if (!_closedFilesMenuItem)
            return;
        ClosedFileItem[] items;
        foreach (fn; _closedFiles[0 .. min($, _settings.closedFilesCount)]) {
            ClosedFileItem item = ClosedFileItem(fn);
            if (ProjectSourceFile file = currentWorkspace ? currentWorkspace.findSourceFile(null, fn) : null) {
                if (file.project) {
                    item.projectName = file.project.name;
                    item.sourcePaths = file.project.sourcePaths;
                }
            }
            items ~= item;
        }
        fillClosedFilesMenu(_closedFilesMenuItem, items);
    }

    /// replaces the recently closed files, also in the workspace's settings (saved with the workspace) (#331)
    protected void setClosedFiles(string[] files) {
        _closedFiles = files;
        if (currentWorkspace)
            currentWorkspace.closedFiles = files;
        updateClosedFilesMenu();
    }

    /// the editors of `filenames` were closed: their files go first in File > Recently closed files (#331)
    protected void rememberClosedFiles(string[] filenames) {
        if (filenames.length)
            setClosedFiles(withClosedFiles(_closedFiles, filenames, _settings.closedFilesCount));
    }

    /// `filename` was opened: no longer a recently closed file (#331)
    protected void forgetClosedFile(string filename) {
        string[] files = withoutClosedFile(_closedFiles, filename);
        if (files.length != _closedFiles.length)
            setClosedFiles(files);
    }

    /// File > Recently closed files and Reopen closed file: opens `filename` again (and so drops it from the list);
    /// a file deleted since is dropped from the list, with a line in the log (#331); so is a file that can't be opened
    /// (`openSourceFile` shows the error): it would stay first, and Reopen closed file would fail on it each time
    protected void reopenClosedFile(string filename) {
        import std.file : exists, isFile;
        if (!exists(filename) || !isFile(filename)) {
            _logPanel.logLine(trMsg("MSG_FILE_NOT_REOPENED", "file", filename));
            setClosedFiles(withoutClosedFile(_closedFiles, filename));
            return;
        }
        if (!openSourceFile(filename))
            setClosedFiles(withoutClosedFile(_closedFiles, filename));
    }

    /// fills File > Open recent from the settings: at start, when a workspace is opened and after a click on one of
    /// its items (#119). Not each time the menu opens: listing the recent workspaces checks that each file exists, on
    /// the UI thread, which can take long for a path on a network share that can't be reached.
    private void updateRecentWorkspacesMenu() {
        if (_recentWorkspacesMenuItem)
            fillRecentWorkspacesMenu(_recentWorkspacesMenuItem, _settings.recentWorkspaces);
    }

    /// override it
    override protected void updateShortcuts() {
        const(Action)[] actions;
        actions ~= STD_IDE_ACTIONS;
        actions ~= STD_EDITOR_ACTIONS;
        // the file is written once: old defaults dropped, later actions added before it is applied (#731)
        bool updated = shortcutSettings.loaded && updateShortcutSettings(shortcutSettings.setting, actions);
        if (applyShortcutsSettings()) {
            Log.d("Shortcut actions loaded");
            if (updated) {
                Log.i("Shortcut settings updated: old defaults dropped, new actions added");
                shortcutSettings.save();
            }
        } else {
            Log.d("Saving default shortcuts");
            saveShortcutsSettings(actions);
            // set them as at the next starts, see ShortcutModel.apply()
            if (shortcutSettings.load())
                applyShortcutsSettings();
        }
        // not in the main menu, so here: after the saved shortcuts are applied, the map is keyed by them (#141)
        acceleratorMap.add(ACTION_WINDOW_SELECT_TABS);
        acceleratorMap.add([ACTION_DEBUG_START_OR_CONTINUE]); // in no menu either
    }

    private ToolBarComboBox _cbBuildConfiguration;
    /// create app toolbars
    override protected ToolBarHost createToolbars() {
        ToolBarHost res = new ToolBarHost();
        ToolBar tb;
        tb = res.getOrAddToolbar("Standard");
        tb.addButtons(ACTION_FILE_OPEN, ACTION_FILE_SAVE, ACTION_SEPARATOR);

        // run the project, with or without the debugger; Run with rdmd is in the Build menu (#511)
        tb.addButtons(ACTION_DEBUG_START_NO_DEBUG, ACTION_DEBUG_START);
        
        _projectConfigurationCombo = new ToolBarComboBox("projectConfig", [ProjectConfiguration.DEFAULT_NAME.to!dstring]);//Updateable
        _projectConfigurationCombo.action = ACTION_PROJECT_CONFIGURATIONS;
        tb.addControl(_projectConfigurationCombo);
        
        _cbBuildConfiguration = new ToolBarComboBox("buildConfig", buildTypeLabels());
        _cbBuildConfiguration.itemClick = delegate(Widget source, int index) {
            if (currentWorkspace && index >= 0 && index < BUILD_TYPES.length)
                setBuildType(BUILD_TYPES[index].config);
            return true;
        };
        _cbBuildConfiguration.action = ACTION_BUILD_CONFIGURATIONS;
        tb.addControl(_cbBuildConfiguration);

        tb.addButtons(ACTION_PROJECT_BUILD);

        tb = res.getOrAddToolbar("Edit");
        tb.addButtons(ACTION_EDIT_COPY, ACTION_EDIT_PASTE, ACTION_EDIT_CUT, ACTION_SEPARATOR,
            ACTION_EDIT_UNDO, ACTION_EDIT_REDO, ACTION_EDIT_INDENT, ACTION_EDIT_UNINDENT);
        tb = res.getOrAddToolbar("Debug");
        tb.addButtons(ACTION_DEBUG_STOP, ACTION_DEBUG_CONTINUE, ACTION_DEBUG_PAUSE,
            ACTION_DEBUG_RESTART,
            ACTION_DEBUG_STEP_INTO,
            ACTION_DEBUG_STEP_OVER,
            ACTION_DEBUG_STEP_OUT,
            );
        return res;
    }

    /// override to handle specific actions state (e.g. change enabled state for supported actions)
    override bool handleActionStateRequest(const Action a) {
        switch (a.id) {
            case IDEActions.EditPreferences:
                return true;
            case IDEActions.WindowShowBreakpoints:
                a.state = ACTION_STATE_ENABLED; // there can be some without a workspace, too (#891)
                return true;
            case IDEActions.WindowShowWorkspaceExplorer:
            case IDEActions.WindowShowErrors:
                a.state = currentWorkspace !is null ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.UpdateProjectDependencies:
            case IDEActions.ProjectDependencies:
                // DUB uses only the selections of the main project: for a library, its package would be changed for nothing
                a.state = currentWorkspace && currentWorkspace.startupProject && buildActionsEnabled
                    && !isDependencyProject(a.objectParam) ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.GotoNextError:
            case IDEActions.GotoPrevError:
                a.state = _buildIssues.length ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FileExit:
            case IDEActions.FileOpen:
            case IDEActions.WindowShowHomeScreen:
            case IDEActions.FileOpenWorkspace:
                // disable when background operation in progress
                if (!_currentBackgroundOperation)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FileReopenClosed:
            case IDEActions.FileReopenLastClosed:
                // the submenu (no stringParam) and Reopen closed file while the submenu has items (#331)
                a.state = a.stringParam.length || (_closedFilesMenuItem && _closedFilesMenuItem.subitemCount > 0)
                    ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FileOpenRecent:
                // as Open workspace (#119); the submenu itself (no stringParam) only while it has items: dlangui opens
                // only an item with subitems as a submenu
                a.state = !_currentBackgroundOperation && (a.stringParam.length
                    || (_recentWorkspacesMenuItem && _recentWorkspacesMenuItem.subitemCount > 0))
                    ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FileNew:
                a.state = (currentWorkspace && currentWorkspace.startupProject) ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.HelpAbout:
            case StandardAction.OpenUrl:
                // always enabled
                a.state = ACTION_STATE_ENABLED;
                return true;
            case IDEActions.BuildProject:
            case IDEActions.BuildWorkspace:
            case IDEActions.RebuildProject:
            case IDEActions.RebuildWorkspace:
            case IDEActions.CleanProject:
            case IDEActions.CleanWorkspace:
            case IDEActions.RefreshProject:
            case IDEActions.SetStartupProject:
            case IDEActions.ProjectSettings:
            case IDEActions.RevealProjectInExplorer:
                // enable when project exists
                if (currentWorkspace && currentWorkspace.startupProject && buildActionsEnabled)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.BuildSetConfiguration:
                // enable when project exists
                if (currentWorkspace && currentWorkspace.startupProject && !_currentBackgroundOperation)
                    a.state = currentWorkspace.buildConfiguration == a.longParam ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.ProjectSetToolchain:
                Project built = currentWorkspace ? currentWorkspace.startupProject : null;
                // the parent item has no toolchain
                a.state = ActionState(built && !_currentBackgroundOperation && (!a.stringParam || toolchainFound(a.stringParam)),
                    true, built && a.stringParam && built.settings.toolchain == a.stringParam);
                return true;
            case IDEActions.ProjectSetConfiguration:
                // enable when project exists
                if (currentWorkspace && currentWorkspace.startupProject && !_currentBackgroundOperation)
                    a.state = currentWorkspace.startupProject.projectConfiguration.name == a.stringParam ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.RunWithRdmd:
                // enable when D source file is in current tab
                if (currentEditor && buildActionsEnabled && currentEditor.id.endsWith(".d"))
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugStop:
                a.state = isExecutionActive ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugStartOrContinue:
                if (_debugHandler)
                    return _debugHandler.handleActionStateRequest(a);
                goto case;
            case IDEActions.DebugStart:
            case IDEActions.DebugStartNoDebug:
            case IDEActions.DebugUnittests:
                if (!isExecutionActive && currentWorkspace && currentWorkspace.startupProject && buildActionsEnabled)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugProgram:
                a.state = !isExecutionActive && buildActionsEnabled ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugContinue:
            case IDEActions.DebugPause:
            case IDEActions.DebugStepInto:
            case IDEActions.DebugStepOver:
            case IDEActions.DebugStepOut:
            case IDEActions.DebugStepIntoInstruction:
            case IDEActions.DebugStepOverInstruction:
            case IDEActions.DebugShowDisassembly:
            case IDEActions.DebugShowMemory:
                if (_debugHandler)
                    return _debugHandler.handleActionStateRequest(a);
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugRunToCursor: {
                // while paused, with a D source file to run to (#727)
                int line;
                if (_debugHandler && runToCursorTarget(a, line))
                    return _debugHandler.handleActionStateRequest(a);
                a.state = ACTION_STATE_DISABLE;
                return true;
            }
            case IDEActions.DebugRestart:
                // not while a build runs (#728): the new session would be skipped, as Start debugging is disabled
                if (_debugHandler && !_currentBackgroundOperation)
                    return _debugHandler.handleActionStateRequest(a);
                a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugAddWatch:
                // the editor's expression at the caret (#650)
                a.state = currentEditor && currentEditor.isDSourceFile
                    ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.QuickOutline:
                a.state = currentEditor && currentEditor.isDSourceFile ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FindInFiles:
            case IDEActions.OpenType:
                a.state = currentWorkspace !is null ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.CloseWorkspace:
                a.state = (currentWorkspace !is null && !_currentBackgroundOperation) ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.WindowNextTab:
            case IDEActions.WindowPreviousTab:
                a.state = _tabs.tabCount > 1 ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.WindowSelectTab1: .. case IDEActions.WindowSelectTab9:
                a.state = _tabs.tabCount > 0 ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.WindowCloseDocument:
            case IDEActions.WindowCloseAllDocuments:
            case IDEActions.FileSaveAll:
            case IDEActions.FileSaveAs:
            case IDEActions.GotoLine:
            case IDEActions.GotoPrevPosition:
            case IDEActions.GotoNextPosition:
            case EditorActions.Find:
            case EditorActions.FindNext:
            case EditorActions.FindPrev:
            case EditorActions.Replace:
                a.state = (currentEditor !is null && !_currentBackgroundOperation) ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.ViewToggleWhitespaceMarks:
                a.state = _settings.showWhiteSpaceMarks ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                return true;
            case IDEActions.ViewToggleTabPositionMarks:
                a.state = _settings.showTabPositionMarks ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                return true;
            case IDEActions.ViewToggleToolbar:
                a.state = _settings.showToolbar ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                return true;
            case IDEActions.ViewToggleStatusbar:
                a.state = _settings.showStatusbar ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                return true;
            case IDEActions.ViewToggleFullscreen:
                a.state = isFullscreen ? ACTION_STATE_CHECKED : ACTION_STATE_ENABLED;
                return true;
            case IDEActions.ProjectFolderExpandAll:
            case IDEActions.ProjectFolderCollapseAll:
                a.state = currentWorkspace !is null ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            default:
                return super.handleActionStateRequest(a);
        }
    }

    static immutable TRACE_LOG_ID = "TRACE_LOG";
    void showDMDTraceLog(DMDTraceLogParser data) {
        import dlangide.ui.dmdprofilerview;
        int index = _tabs.tabIndex(TRACE_LOG_ID);
        if (index >= 0) {
            _tabs.removeTab(TRACE_LOG_ID);
        }
        DMDProfilerView home = new DMDProfilerView(TRACE_LOG_ID, this, data);
        _tabs.addTab(home, UIString.fromId("PROFILER_WINDOW"c), null, true);
        _tabs.selectTab(TRACE_LOG_ID, true);
    }

    //void showDMDTraceLog()
    void openDMDTraceLog(string filename) {
        DMDProfilerLogParserOperation op = new DMDProfilerLogParserOperation(this, filename, _logPanel,
            delegate(DMDTraceLogParser parser) {
                if (parser) {
                    Log.d("Trace log is ready");
                    showDMDTraceLog(parser);
                } else {
                    Log.e("Trace log is failed");
                    window.showMessageBox(UIString.fromId("ERROR"c), UIString.fromId("ERROR_FAILED_TO_PARSE_TRACE_LOG_FILE"c));
                }
            }
            );
        setBackgroundOperation(op);
    }

    void openDMDTraceLog() {
        UIString caption;
        caption = UIString.fromId("HEADER_OPEN_DMD_PROFILER_LOG"c);
        FileDialog dlg = createFileDialog(caption);
        dlg.addFilter(FileFilterEntry(UIString.fromId("PROFILER_LOG_FILES"c), "*.log"));
        dlg.path = _settings.getRecentPath("FILE_OPEN_PATH");
        dlg.dialogResult = delegate(Dialog d, const Action result) {
            if (result.id == ACTION_OPEN.id) {
                string filename = result.stringParam;
                _settings.setRecentPath(dlg.path, "FILE_OPEN_PATH");
                openDMDTraceLog(filename);
            }
        };
        dlg.show();
    }

    FileDialog createFileDialog(UIString caption, int fileDialogFlags = DialogFlag.Modal | DialogFlag.Resizable | FileDialogFlag.FileMustExist) {
        FileDialog dlg = new FileDialog(caption, window, null, fileDialogFlags);
        dlg.filetypeIcons[".d"] = "text-d";
        dlg.filetypeIcons["dub.json"] = "project-d";
        dlg.filetypeIcons["dub.sdl"] = "project-d";
        dlg.filetypeIcons["package.json"] = "project-d";
        dlg.filetypeIcons[".dlangidews"] = "project-development";
        return dlg;
    }

    /// override to handle specific actions
    override bool handleAction(const Action a) {
        if (a) {
            switch (a.id) {
                case IDEActions.FileExit:
                    if (onCanClose())
                        window.close();
                    return true;
                case IDEActions.HelpViewHelp:
                    Platform.instance.openURL(HELP_PAGE_URL);
                    return true;
                case IDEActions.HelpDonate:
                    Platform.instance.openURL(HELP_DONATION_URL);
                    return true;
                case IDEActions.ToolsOpenDMDTraceLog:
                    openDMDTraceLog();
                    return true;
                case IDEActions.HelpAbout:
                    //debug {
                    //    testDCDFailAfterThreadCreation();
                    //}
                    dstring msg = "DLangIDE\n(C) Vadim Lopatin, 2014-2026\nhttp://github.com/buggins/dlangide\n" 
                        ~ "IDE for D programming language written in D\nUses DlangUI library " 
                            ~ DLANGUI_VERSION ~ " for GUI"d;
                    window.showMessageBox(UIString.fromId("ABOUT"c) ~ " " ~ DLANGIDE_VERSION,
                        UIString.fromRaw(msg));
                    return true;
                case IDEActions.BuildSetConfiguration:
                    // set build configuration
                    if (currentWorkspace && a.longParam >= BuildConfiguration.min && a.longParam <= BuildConfiguration.max) {
                        setBuildType(cast(BuildConfiguration)a.longParam);
                    }
                    return true;
                case IDEActions.ProjectSetToolchain:
                    if (currentWorkspace && currentWorkspace.startupProject && a.stringParam)
                        setToolchain(currentWorkspace.startupProject, a.stringParam);
                    return true;
                case IDEActions.ProjectSetConfiguration:
                    if (currentWorkspace && currentWorkspace.startupProject && a.stringParam) {
                        currentWorkspace.startupProject.projectConfiguration = a.stringParam;
                        updateProjectConfigurations();
                    }
                    return true;
                case IDEActions.ProjectFolderOpenItem:
                    ProjectItem item = cast(ProjectItem)a.objectParam;
                    if (item && !item.isFolder) {
                        openProjectFile(item);
                    }
                    return true;
                case StandardAction.OpenUrl:
                    platform.openURL(a.stringParam);
                    return true;
                case IDEActions.FileSaveAll:
                    saveAllDocuments();
                    return true;
                case IDEActions.FileSaveAs:
                    DSourceEdit ed = currentEditor;
                    UIString caption;
                    caption = UIString.fromId("HEADER_SAVE_FILE_AS"c);
                    FileDialog dlg = createFileDialog(caption, DialogFlag.Modal | DialogFlag.Resizable | FileDialogFlag.Save);
                    dlg.addFilter(FileFilterEntry(UIString.fromId("SOURCE_FILES"c), "*.d;*.dd;*.ddoc;*.di;*.dt;*.dh;*.json;*.sdl;*.xml;*.ini"));
                    dlg.addFilter(FileFilterEntry(UIString.fromId("ALL_FILES"c), "*.*"));
                    dlg.path = ed.filename.dirName;
                    dlg.filename = ed.filename;
                    dlg.dialogResult = delegate(Dialog d, const Action result) {
                        if (result.id == ACTION_SAVE.id) {
                            import dlangide.tools.d.dcdreferences : fileKey;
                            string oldfilename = ed.filename;
                            string filename = result.stringParam;
                            // the same file: ask if it was changed on disk (and go on with nothing else to do)
                            if (oldfilename == filename ? !saveDocument(ed) : !ed.save(filename))
                                return; // the error is shown; the tab keeps the old file
                            if (oldfilename == filename)
                                return;
                            if (fileKey(oldfilename) != fileKey(filename)) // not if only the letter case changed
                                dropBuildIssues(filename); // of the file that was replaced (#27)
                            editorFileChanged(ed, filename);
                            _settings.setRecentPath(dlg.path, "FILE_OPEN_PATH");
                        }
                    };
                    dlg.show();
                    return true;
                case IDEActions.FileOpen:
                    UIString caption;
                    caption = UIString.fromId("HEADER_OPEN_TEXT_FILE"c);
                    FileDialog dlg = createFileDialog(caption);
                    dlg.addFilter(FileFilterEntry(UIString.fromId("SOURCE_FILES"c), "*.d;*.dd;*.ddoc;*.di;*.dt;*.dh;*.json;*.sdl;*.xml;*.ini"));
                    dlg.addFilter(FileFilterEntry(UIString.fromId("ALL_FILES"c), "*.*"));
                    dlg.path = _settings.getRecentPath("FILE_OPEN_PATH");
                    dlg.dialogResult = delegate(Dialog d, const Action result) {
                        if (result.id == ACTION_OPEN.id) {
                            string filename = result.stringParam;
                            openSourceFile(filename);
                            _settings.setRecentPath(dlg.path, "FILE_OPEN_PATH");
                        }
                    };
                    dlg.show();
                    return true;
                case IDEActions.BuildProject:
                case IDEActions.BuildWorkspace:
                    buildProject(BuildOperation.Build, cast(Project)a.objectParam);
                    return true;
                case IDEActions.RebuildProject:
                case IDEActions.RebuildWorkspace:
                    buildProject(BuildOperation.Rebuild, cast(Project)a.objectParam);
                    return true;
                case IDEActions.CleanProject:
                case IDEActions.CleanWorkspace:
                    buildProject(BuildOperation.Clean, cast(Project)a.objectParam);
                    return true;
                case IDEActions.RunWithRdmd:
                    runWithRdmd(currentEditor.id);
                    return true;
                case IDEActions.DebugStartNoDebug:
                    buildAndRunProject(cast(Project)a.objectParam);
                    return true;
                case IDEActions.DebugStartOrContinue:
                    if (_debugHandler)
                        return _debugHandler.handleAction(a);
                    goto case;
                case IDEActions.DebugStart:
                    buildAndDebugProject(cast(Project)a.objectParam);
                    return true;
                case IDEActions.DebugUnittests:
                    buildAndDebugProject(cast(Project)a.objectParam, true);
                    return true;
                case IDEActions.DebugProgram:
                    askForProgramToDebug();
                    return true;
                case IDEActions.DebugPause:
                case IDEActions.DebugStepInto:
                case IDEActions.DebugStepOver:
                case IDEActions.DebugStepOut:
                case IDEActions.DebugStepIntoInstruction:
                case IDEActions.DebugStepOverInstruction:
                case IDEActions.DebugShowDisassembly:
                case IDEActions.DebugShowMemory:
                    if (_debugHandler)
                        return _debugHandler.handleAction(a);
                    return true;
                case IDEActions.DebugRestart:
                    restartDebugging();
                    return true;
                case IDEActions.DebugRunToCursor: {
                    int line;
                    if (_debugHandler)
                        if (DSourceEdit editor = runToCursorTarget(a, line))
                            _debugHandler.runToLine(editor.filename, line + 1);
                    return true;
                }
                case IDEActions.DebugContinue:
                    if (_debugHandler)
                        return _debugHandler.handleAction(a);
                    else
                        buildAndRunProject(cast(Project)a.objectParam);
                    return true;
                case IDEActions.DebugStop:
                    if (_debugHandler)
                        return _debugHandler.handleAction(a);
                    else
                        stopExecution();
                    return true;
                case IDEActions.UpdateProjectDependencies:
                    upgradeDependencies(cast(Project)a.objectParam);
                    return true;
                case IDEActions.ProjectDependencies:
                    showDependencies(cast(Project)a.objectParam);
                    return true;
                case IDEActions.RefreshProject:
                    // re-read all project folders from disk, not only rebuild the tree
                    refreshProjectItem(currentWorkspace);
                    return true;
                case IDEActions.RevealProjectInExplorer:
                    // project, or a source folder/file from the Workspace Explorer context menu
                    if (Project project = cast(Project)a.objectParam)
                        revealProjectInExplorer(project);
                    else if (ProjectItem item = cast(ProjectItem)a.objectParam)
                        Platform.instance.showInFileManager(item.filename);
                    return true;
                case IDEActions.WindowCloseDocument:
                    onTabClose(_tabs.selectedTabId);
                    return true;
                case IDEActions.WindowCloseAllDocuments:
                    // their files go to File > Recently closed files in the order of the tab bar, the first tab
                    // first: reopening them one by one puts them back in that order (#331)
                    string[] closedFiles;
                    foreach_reverse (ed; allOpenedEditors())
                        closedFiles ~= ed.id;
                    askForUnsavedEdits(delegate() {
                            closeAllDocuments();
                            rememberClosedFiles(closedFiles);
                        });
                    return true;
                case IDEActions.WindowNextTab:
                case IDEActions.WindowPreviousTab:
                    selectTabById(adjacentTabId(tabBarIds(false), _tabs.selectedTabId,
                        a.id == IDEActions.WindowNextTab ? 1 : -1));
                    return true;
                case IDEActions.WindowSelectTab1: .. case IDEActions.WindowSelectTab9:
                    selectTabById(tabIdAtPlace(tabBarIds(true), a.id - IDEActions.WindowSelectTab1 + 1));
                    return true;
                case IDEActions.WindowShowHomeScreen:
                    showHomeScreen();
                    return true;
                case IDEActions.WindowShowWorkspaceExplorer:
                    showWorkspaceExplorer();
                    return true;
                case IDEActions.WindowShowLogWindow:
                    _logPanel.activateLogTab();
                    return true;
                case IDEActions.WindowShowBreakpoints:
                    showBreakpoints();
                    return true;
                case IDEActions.WindowShowErrors:
                    showErrors();
                    return true;
                case IDEActions.GotoNextError:
                case IDEActions.GotoPrevError:
                    goToBuildIssue(a.id == IDEActions.GotoNextError);
                    return true;
                case IDEActions.ViewToggleWhitespaceMarks:
                    _settings.showWhiteSpaceMarks = !_settings.showWhiteSpaceMarks;
                    _settings.save();
                    applySettings(_settings);
                    return true;
                case IDEActions.ViewToggleTabPositionMarks:
                    _settings.showTabPositionMarks = !_settings.showTabPositionMarks;
                    _settings.save();
                    applySettings(_settings);
                    return true;
                case IDEActions.ViewToggleToolbar:
                    _settings.showToolbar = !_settings.showToolbar;
                    _settings.save();
                    applySettings(_settings);
                    return true;
                case IDEActions.ViewToggleStatusbar:
                    _settings.showStatusbar = !_settings.showStatusbar;
                    _settings.save();
                    applySettings(_settings);
                    return true;
                case IDEActions.ViewToggleFullscreen:
                    if (_fullscreenKey.accept(MonoTime.currTime))
                        toggleFullscreen();
                    return true;
                case IDEActions.FileReopenClosed:
                    // a file of File > Recently closed files (#331); the submenu itself opens no file
                    if (a.stringParam.length)
                        reopenClosedFile(a.stringParam);
                    return true;
                case IDEActions.FileReopenLastClosed:
                    if (_closedFilesMenuItem && _closedFilesMenuItem.subitemCount > 0)
                        reopenClosedFile(_closedFilesMenuItem.subitem(0).action.stringParam);
                    return true;
                case IDEActions.FileOpenRecent:
                    // a workspace of File > Open recent (#119); the submenu itself opens no file. Filled again
                    // afterwards: a file deleted since the list was filled is left out once it fails to open.
                    if (a.stringParam.length) {
                        openFileOrWorkspace(a.stringParam);
                        updateRecentWorkspacesMenu();
                    }
                    return true;
                case IDEActions.FileOpenWorkspace:
                    // Already specified workspace
                    if (!a.stringParam.empty) {
                        openFileOrWorkspace(a.stringParam);
                        return true;
                    }
                    // Ask user for workspace to open
                    UIString caption = UIString.fromId("HEADER_OPEN_WORKSPACE_OR_PROJECT"c);
                    FileDialog dlg = createFileDialog(caption);
                    dlg.addFilter(FileFilterEntry(UIString.fromId("WORKSPACE_AND_PROJECT_FILES"c), "*.dlangidews;dub.json;dub.sdl;package.json"));
                    dlg.path = _settings.getRecentPath("FILE_OPEN_WORKSPACE_PATH");
                    dlg.dialogResult = delegate(Dialog d, const Action result) {
                        if (result.id == ACTION_OPEN.id) {
                            string filename = result.stringParam;
                            if (filename.length) {
                                openFileOrWorkspace(filename);
                                _settings.setRecentPath(dlg.path, "FILE_OPEN_WORKSPACE_PATH");
                            }
                        }
                    };
                    dlg.show();
                    return true;
                case IDEActions.DebugAddWatch:
                    // the editor's popup menu passes the expression where it was opened
                    if (a.stringParam.length)
                        addWatchExpression(a.stringParam);
                    else if (currentEditor)
                        addWatchExpression(currentEditor.watchExpressionAtCaret());
                    return true;
                case IDEActions.GoToDefinition:
                    if (currentEditor) {
                        Log.d("Trying to go to definition.");
                        caretHistory.pushNewPosition();
                        currentEditor.editorTool.goToDefinition(currentEditor(), currentEditor.caretPos);
                    }
                    return true;
                case IDEActions.FindReferences:
                    findReferences();
                    return true;
                case IDEActions.CallTree:
                    showCallTree();
                    return true;
                case IDEActions.RenameSymbol:
                    renameSymbol();
                    return true;
                case IDEActions.OrganizeImports:
                    if (DSourceEdit ed = currentEditor)
                        importCommands.organize(ed);
                    return true;
                case IDEActions.AddMissingImport:
                    if (DSourceEdit ed = currentEditor)
                        importCommands.addMissing(ed);
                    return true;
                case IDEActions.SortImports:
                    if (DSourceEdit ed = currentEditor)
                        importCommands.sort(ed);
                    return true;
                case IDEActions.FormatDocument:
                case IDEActions.FormatSelection:
                    if (DSourceEdit ed = currentEditor)
                        formatText(ed, a.id == IDEActions.FormatSelection, mcpFormatDefaults);
                    return true;
                case IDEActions.QuickOutline:
                    showQuickOutline();
                    return true;
                case IDEActions.WindowShowOutline:
                    _outlinePanel.activate(); // shown: its outline is collected (onVisibilityChange)
                    return true;
                case IDEActions.OpenType:
                    showOpenType();
                    return true;
                case IDEActions.GotoLine:
                    // Go to line without editor is meaningless command
                    if (currentEditor) {
                        Log.d("Go to line");
                        // Ask user for line
                        window.showInputBox(UIString.fromId("GO_TO_LINE"c), UIString.fromId("GO_TO_LINE"c), ""d, delegate(dstring s) {
                                try {
                                    auto num = to!uint(s);
                                    // Check line existence
                                    if (num < 1 || num > currentEditor.content.length) {
                                        currentEditor.setFocus();
                                        window.showMessageBox(UIString.fromId("ERROR"c), UIString.fromId("ERROR_NO_SUCH_LINE"c));
                                        return;
                                    }
                                    // Go to line
                                    caretHistory.pushNewPosition();
                                    currentEditor.setCaretPos(num - 1, 0);
                                    currentEditor.setFocus();
                                    caretHistory.pushNewPosition();
                                }
                                catch (ConvException e) {
                                    currentEditor.setFocus();
                                    window.showMessageBox(UIString.fromId("ERROR"c), UIString.fromId("ERROR_INVALID_NUMBER"c));
                                }
                            });
                    }
                    return true;
                case IDEActions.GotoPrevPosition:
                    if (currentEditor) {
                        Log.d("Go to prev position");
                        caretHistory.moveToPrev();
                    }
                    return true;
                case IDEActions.GotoNextPosition:
                    if (currentEditor) {
                        Log.d("Go to next position");
                        caretHistory.moveToNext();
                    }
                    return true;
                case IDEActions.GetDocComments:
                    Log.d("Trying to get doc comments.");
                    currentEditor.editorTool.getDocComments(currentEditor, currentEditor.caretPos, delegate(string[] results) {
                            if (results.length)
                                currentEditor.showDocCommentsPopup(results);
                        });
                    return true;
                case IDEActions.GetParenCompletion:
                    Log.d("Trying to get paren completion.");
                    //auto results = currentEditor.editorTool.getParenCompletion(currentEditor, currentEditor.caretPos);
                    return true;
                case IDEActions.GetCompletionSuggestions: {
                    Log.d("Getting auto completion suggestions.");
                    DSourceEdit editor = currentEditor;
                    if (!editor)
                        return true;
                    immutable DSourceEdit.CompletionContext context = editor.completionContext;
                    editor.editorTool.getCompletions(editor, context.caretPos, delegate(dstring[] results, string[] icons, CompletionTypes type) {
                            // only in the editor that asked, at the same place (#603): the user may have switched
                            // tabs, moved the caret or edited the text before it in the meantime. currentEditor first:
                            // the editor may have been closed
                            if (currentEditor !is editor || !editor.isCompletionContextCurrent(context))
                                return;
                            // the popup takes the focus, which would end the waiting for the second key of a shortcut
                            if (window && window.waitsForShortcutStep)
                                return;
                            editor.showCompletionPopup(results, icons, type);
                        });
                    return true;
                }
                case IDEActions.EditPreferences:
                    showPreferences();
                    return true;
                case IDEActions.ProjectSettings:
                    showProjectSettings(cast(Project)a.objectParam);
                    return true;
                case IDEActions.SetStartupProject:
                    setStartupProject(cast(Project)a.objectParam);
                    return true;
                case IDEActions.FindInFiles:
                    Log.d("Opening Search In Files panel");
                    if (!currentWorkspace) {
                        Log.d("No workspace is opened");
                        return true;
                    }
                    import dlangide.ui.searchPanel;
                    _logPanel.ensureLogVisible();
                    int searchPanelIndex = _logPanel.getTabs.tabIndex("search");
                    SearchWidget searchPanel = null;
                    if(searchPanelIndex == -1) {
                        searchPanel = new SearchWidget("search", this);
                        _logPanel.getTabs.addTab(searchPanel, UIString.fromId("OUTPUT_TAB_SEARCH"c), null, true);
                    }
                    else {
                        searchPanel = cast(SearchWidget) _logPanel.getTabs.tabBody(searchPanelIndex);
                    }
                    _logPanel.getTabs.selectTab("search");
                    if(searchPanel !is null) { 
                        searchPanel.focus();
                        dstring selectedText;
                        if (currentEditor)
                            selectedText = currentEditor.getSelectedText();
                        searchPanel.setSearchText(selectedText);
                        searchPanel.checkSearchMode();
                    }
                    return true;
                case IDEActions.FileNewWorkspace:
                    createNewProject(true);
                    return true;
                case IDEActions.FileNewProject:
                    createNewProject(false);
                    return true;
                case IDEActions.FileNew:
                    addFile(cast(Object)a.objectParam);
                    return true;
                case IDEActions.FileNewDirectory:
                    addDirectory(cast(Object)a.objectParam);
                    return true;
                case IDEActions.ProjectFolderRemoveItem:
                    removeProjectItem(a.objectParam);
                    return true;
                case IDEActions.ProjectFolderRenameItem:
                    renameProjectItem(a.objectParam);
                    return true;
                case IDEActions.ProjectFolderMoveItem:
                    moveProjectItem(a.objectParam);
                    return true;
                case IDEActions.ProjectFolderRefresh:
                    refreshProjectItem(a.objectParam);
                    return true;
                case IDEActions.ProjectFolderExpandAll:
                    _wsPanel.expandAll(a);
                    return true;
                case IDEActions.ProjectFolderCollapseAll:
                    _wsPanel.collapseAll(a);
                    return true;
                case IDEActions.CloseWorkspace:
                    closeWorkspace();
                    return true;
                default:
                    return super.handleAction(a);
            }
        }
        return false;
    }

    @property ProjectSourceFile currentEditorSourceFile() {
        TabItem tab = _tabs.selectedTab;
        if (tab) {
            return cast(ProjectSourceFile)tab.objectParam;
        }
        return null;
    }

    void closeWorkspace() {
        if (currentWorkspace) {
            saveListOfOpenedFiles();
            currentWorkspace.save();
        }
        askForUnsavedEdits(delegate() {
                setWorkspace(null);
                showHomeScreen();
            });
    }

    /// sets the debugger's watch expressions (#650): kept in the workspace, evaluated while debugging
    void setWatchExpressions(string[] expressions, bool showWatches = false) {
        debugMarks.watchExpressions = expressions;
        if (_debugHandler)
            _debugHandler.setWatchExpressions(expressions, showWatches);
    }

    /// adds a watch expression (#650), if it isn't watched yet
    void addWatchExpression(string expression) {
        if (!expression.length)
            return;
        string[] list = debugMarks.watchExpressions;
        foreach (e; list)
            if (e == expression) {
                setWatchExpressions(list, true); // shows the Watch tab
                return;
            }
        setWatchExpressions(list ~ expression, true);
    }

    void onBreakpointListChanged(ProjectSourceFile sourcefile, string filename, Breakpoint[] breakpoints) {
        debugMarks.setFileBreakpoints(filename, sourcefile, breakpoints);
        if (_debugHandler)
            _debugHandler.onBreakpointListUpdated(debugMarks.getBreakpoints());
        updateBreakpointsPanel();
    }

    /// the Breakpoints tab of the output panel (#78), or null if it isn't open
    protected BreakpointsWidget breakpointsWidget() {
        return _logPanel ? cast(BreakpointsWidget)_logPanel.getTabs.tabBody(BreakpointsWidget.ID) : null;
    }

    /// opens the Breakpoints tab (#78)
    void showBreakpoints() {
        _logPanel.ensureLogVisible();
        BreakpointsWidget w = breakpointsWidget();
        if (!w) {
            w = new BreakpointsWidget();
            w.goToRequested = &goToBreakpoint;
            w.enableRequested = &enableBreakpoints;
            w.removeRequested = &removeBreakpoints;
            w.conditionRequested = &setBreakpointCondition;
            w.projectLabelOf = (Breakpoint bp) => debugMarks.breakpointProjectLabel(bp);
            _logPanel.getTabs.addTab(w, UIString.fromId("BREAKPOINTS_TAB"c), null, true);
            updateBreakpointsPanel();
        }
        _logPanel.getTabs.selectTab(BreakpointsWidget.ID);
        w.setFocus();
    }

    /// shows the workspace's breakpoints in the Breakpoints tab, if it is open
    protected void updateBreakpointsPanel() {
        if (BreakpointsWidget w = breakpointsWidget()) {
            w.breakpoints = debugMarks.getBreakpoints();
            w.states = _breakpointStates;
        }
    }

    /// what the debugger reports about the breakpoints (#78), by `Breakpoint.id`; null without a session
    private BreakpointState[int] _breakpointStates;

    /// the breakpoints' states from the debugger (null: the session ended)
    void setBreakpointStates(BreakpointState[] states) {
        _breakpointStates = null;
        foreach (st; states)
            _breakpointStates[st.id] = st;
        if (BreakpointsWidget w = breakpointsWidget())
            w.states = _breakpointStates;
    }

    protected void setBreakpointCondition(Breakpoint bp, string condition) {
        bp.condition = condition;
        debugMarks.breakpointsModified();
        onBreakpointsChangedByPanel();
    }

    /// after the panel changed the workspace's breakpoints: the editors, the debugger and the panel follow (#78)
    protected void onBreakpointsChangedByPanel() {
        foreach (ed; allOpenedEditors()) {
            ed.setBreakpointList(debugMarks.getFileBreakpoints(ed.filename, ed.projectSourceFile));
            ed.invalidate();
        }
        if (_debugHandler)
            _debugHandler.onBreakpointListUpdated(debugMarks.getBreakpoints());
        updateBreakpointsPanel();
    }

    protected void enableBreakpoints(Breakpoint[] bps, bool enabled) {
        foreach (bp; bps)
            bp.enabled = enabled;
        debugMarks.breakpointsModified();
        onBreakpointsChangedByPanel();
    }

    protected void removeBreakpoints(Breakpoint[] bps) {
        debugMarks.removeBreakpoints(bps);
        onBreakpointsChangedByPanel();
    }

    protected void goToBreakpoint(Breakpoint bp) {
        // through its own project: another project can have a file with the same relative path
        // a DUB package's breakpoint never by a workspace project of the same name (#700)
        Project project = bp.projectName.length && !bp.dependencyVersion.length
            ? debugMarks.findProjectByName(bp.projectName) : null;
        // else by its full path: a DUB package's file, one without a project (#690)
        string filename = project ? project.relativeToAbsolutePath(bp.projectFilePath) : bp.fullFilePath;
        if (!filename.length)
            return; // its project is no longer in the workspace, and its full path isn't known
        ProjectSourceFile file = project ? project.findSourceFileItem(filename, true) : null;
        if (openSourceFile(filename, file, true)) {
            caretHistory.pushNewPosition();
            currentEditor().setCaretPos(bp.line - 1, 0, true, true);
            currentEditor().setFocus();
            caretHistory.pushNewPosition();
        }
    }

    void onBookmarkListChanged(ProjectSourceFile sourcefile, string filename, EditorBookmark[] bookmarks) {
        if (!currentWorkspace)
            return;
        currentWorkspace.setFileBookmarks(filename, sourcefile, bookmarks);
    }

    void refreshProjectItem(const Object obj) {
        if (currentWorkspace is null)
            return;
        Project project;
        ProjectFolder folder;
        if (cast(Workspace)obj) {
            Workspace ws = cast(Workspace)obj;
            ws.refresh();
            updateTreeGraph();
        } else if (cast(Project)obj) {
            project = cast(Project)obj;
        } else if (cast(ProjectFolder)obj) {
            folder = cast(ProjectFolder)obj;
            project = folder.project;
        } else if (cast(ProjectSourceFile)obj) {
            ProjectSourceFile srcfile = cast(ProjectSourceFile)obj;
            folder = cast(ProjectFolder)srcfile.parent;
            project = srcfile.project;
        } else {
            ProjectSourceFile srcfile = currentEditorSourceFile;
            if (srcfile) {
                folder = cast(ProjectFolder)srcfile.parent;
                project = srcfile.project;
            }
        }
        if (folder && project && folder is project.items)
            folder = null; // root of the project items: refresh source folders only, not the whole project directory
        if (folder) {
            // only the selected folder (or the folder of the selected file)
            folder.refresh();
            updateTreeGraph();
        } else if (project) {
            project.refresh();
            updateTreeGraph();
        }
    }

    /// the editor `ed` has the file `filename` now (Save As; a renamed file, #761): its tab, syntax support, editor
    /// tool and project item follow, and the project tree is updated
    protected void editorFileChanged(DSourceEdit ed, string filename) {
        ed.checkExternalChange(); // hides a message about the old file
        renameTab(ed.id, filename);
        ed.id = filename;
        ed.setSyntaxSupport();
        if (filename.endsWith(".d") || filename.endsWith(".di"))
            ed.editorTool = new DEditorTool(this);
        else
            ed.editorTool = new DefaultEditorTool(this);
        updateTreeGraph();
        ed.projectSourceFile = _wsPanel.findSourceFileItem(filename, false); // null if it is in no project
        ed.setBuildIssues(buildIssuesOfFile(filename)); // (#27)
        if (ed is currentEditor)
            updateOutline(); // the outline of the new file name, or none for another extension (#266)
    }

    /**
    Workspace Explorer's Rename for a file (#761): asks for the new name; a D module's declaration and its imports in
    the workspace's D files follow (asked first, after saving the modified files). For a folder (#289), a package:
    the names of its modules follow in the same way.
    */
    void renameProjectItem(const Object obj) {
        import std.file : exists;
        import std.string : strip;
        import dlangide.tools.d.renamemodule : isFileName;
        auto srcfile = cast(ProjectSourceFile)obj;
        auto folder = cast(ProjectFolder)obj;
        ProjectItem item = srcfile ? srcfile : folder;
        // not a library's file or folder (F2 reaches every item of the tree; the context menu isn't shown for them)
        if (!currentWorkspace || !item || !item.project || item.readOnly)
            return;
        string oldPath = item.filename;
        dstring oldName = toUTF32(oldPath.baseName);
        string title = folder ? "RENAME_FOLDER_TITLE" : "RENAME_FILE_TITLE";
        void error(dstring message) {
            window.showMessageBox(UIString.fromId(title), UIString.fromRaw(message));
        }
        void startRename(string newPath) {
            if (folder)
                startFolderRename(folder, newPath);
            else
                startFileRename(srcfile, newPath);
        }
        window.showInputBox(UIString.fromId(title),
            UIString.fromRaw(trMsg("RENAME_FILE_NEW_NAME", "name", oldName)), oldName, delegate(dstring text) {
                dstring newName = text.strip;
                if (newName == oldName)
                    return;
                if (!isFileName(std.utf.toUTF8(newName))) {
                    error(trMsg("RENAME_FILE_INVALID_NAME", "name", newName));
                    return;
                }
                // a name differing only in letter case is the same file where the file system ignores case
                string newPath = buildPath(oldPath.dirName, std.utf.toUTF8(newName));
                if (exists(newPath)) {
                    error(trMsg("RENAME_FILE_EXISTS", "name", newName));
                    return;
                }
                afterSavingForRename(title, oldPath, () { startRename(newPath); });
            });
    }

    /// an editor with unsaved changes of the file `oldPath`, of a file in the folder `oldPath`, or of a project file (the projects'
    /// links are read from them, #778); or null
    private DSourceEdit unsavedForRename(string oldPath) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : among;
        foreach (ed; allOpenedEditors())
            if (ed.content.modified && ed.filename.length
                    && (ed.filename.baseName.among("dub.json", "dub.sdl", "package.json", "dub.selections.json")
                    || isInFolder(normalizedFileName(ed.filename), normalizedFileName(oldPath))))
                return ed;
        return null;
    }

    /**
        Runs `start` (a rename or move of the file or folder `oldPath`, which reads and writes the files on disk) at
        once, or, if D files, project files or the item's files have unsaved changes, after asking to save them all and saving
        them; `title` is the question's title.
    */
    protected void afterSavingForRename(string title, string oldPath, void delegate() start) {
        bool ownUnsaved() {
            return unsavedForRename(oldPath) !is null;
        }
        if (!unsavedDSourceEditor() && !ownUnsaved()) {
            start();
            return;
        }
        window.showMessageBox(UIString.fromId(title), UIString.fromId("MSG_SAVE_BEFORE_RENAME_FILE"c),
            [ACTION_SAVE_ALL, ACTION_CANCEL], 0, delegate(const Action result) {
                if (result.id != StandardAction.SaveAll)
                    return true;
                // stops at a failed save or a file changed on disk (its question is shown): then no rename
                saveAllDocuments();
                if (!unsavedDSourceEditor() && !ownUnsaved())
                    start();
                return true;
            });
    }

    /**
    Workspace Explorer's Move for a D module or a package (#328): asks for the new full name (`a.b.mod`, `a.b`); the
    file or folder moves to the name's path in its source folder (the folders are created), and the declarations and
    imports follow, as for a rename.
    */
    void moveProjectItem(const Object obj) {
        import std.string : strip;
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : innermostSourcePath;
        auto srcfile = cast(ProjectSourceFile)obj;
        auto folder = cast(ProjectFolder)obj;
        ProjectItem item = srcfile ? srcfile : folder;
        string oldName = WorkspacePanel.movableItemName(item); // null for a library's item or a plain file
        if (!currentWorkspace || !oldName.length)
            return;
        string oldPath = normalizedFileName(item.filename);
        // the innermost of all the workspace's source folders, as for the offered name (another project's source
        // folder may be nested in this one's)
        string sourcePath = innermostSourcePath(oldPath, allWorkspaceSourcePaths());
        string title = folder ? "MOVE_PACKAGE_TITLE" : "MOVE_MODULE_TITLE";
        void error(dstring message) {
            window.showMessageBox(UIString.fromId(title), UIString.fromRaw(message));
        }
        window.showInputBox(UIString.fromId(title),
            UIString.fromRaw(trMsg(folder ? "MOVE_PACKAGE_NEW_NAME" : "MOVE_MODULE_NEW_NAME", "name", oldName)),
            toUTF32(oldName), delegate(dstring text) {
                string newName = std.utf.toUTF8(text.strip);
                if (newName == oldName)
                    return;
                string newPath;
                dstring message = cannotMove(oldName, oldPath, sourcePath, allWorkspaceSourcePaths(), folder !is null, newName, newPath);
                if (message.length) {
                    error(message);
                    return;
                }
                afterSavingForRename(title, oldPath, delegate() {
                    if (folder)
                        startFolderRename(folder, newPath, newName, sourcePath);
                    else
                        startFileRename(srcfile, newPath, newName, sourcePath);
                });
            });
    }

    /// why the module or package `oldName` at `oldPath` in the source folder `sourcePath` can't be moved to `newName`; null, and its new
    /// path, if it can
    private dstring cannotMove(string oldName, string oldPath, string sourcePath, const(string)[] allSourcePaths, bool folder,
            string newName, out string newPath) {
        import dlangide.tools.d.dcdreferences : sameFile;
        import dlangide.tools.d.renamemodule : isModuleName;
        import dlangide.ui.renamefolder : caseMismatch, innermostSourcePath, isInFolder, modulePath;
        import std.file : exists;
        if (!isModuleName(newName))
            return trMsg("MOVE_INVALID_NAME", "name", newName);
        newPath = modulePath(sourcePath, newName, folder, oldPath.extension);
        // a folder on the way exists with other letters' case (a file system that ignores case): the module would declare a name whose
        // case isn't its path's
        string existing = caseMismatch(sourcePath, newPath);
        if (existing.length)
            return trMsg("MOVE_CASE_MISMATCH", "name", newName, "existing", toUTF32(relativePath(existing, sourcePath)));
        // in a source folder nested in this one (of any project): the name wouldn't be the path's under it
        string newSource = innermostSourcePath(newPath, allSourcePaths);
        if (!sameFile(newSource, sourcePath))
            return trMsg("MOVE_OTHER_SOURCE_FOLDER", "name", newName, "folder", toUTF32(relativePath(newSource, sourcePath)));
        if (folder && isInFolder(newPath, oldPath))
            return trMsg("MOVE_INTO_ITSELF", "name", oldName, "newName", newName);
        // a name differing only in letter case is the same file where the file system ignores case
        if (exists(newPath))
            return trMsg("MOVE_EXISTS", "name", toUTF32(relativePath(newPath, sourcePath)));
        return null;
    }

    /// for a rename in `project` (#778): the D files of the workspace's projects that can be compiled together with it,
    /// and those of the other projects
    protected void renameSourceFiles(Project project, out string[] files, out string[] otherFiles) {
        import std.algorithm : filter;
        import std.array : array;
        import dlangide.tools.d.dcdreferences : fileKey;
        import dlangide.ui.renamescope : projectsRelatedTo;
        string[] unused;
        workspaceSourceFiles(null, files, unused, projectsRelatedTo(project, currentWorkspace.projects));
        bool[string] taken;
        foreach (f; files)
            taken[fileKey(f)] = true;
        string[] all;
        workspaceSourceFiles(null, all, unused);
        otherFiles = all.filter!(f => fileKey(f) !in taken).array;
    }

    /// renames `srcfile` to `newPath` (see renameProjectItem): the D files of the workspace's projects are scanned
    /// for the imports of its module; with `movedName`, moves the module (see moveProjectItem, #328)
    protected void startFileRename(ProjectSourceFile srcfile, string newPath, string movedName = null,
            string sourcePath = null) {
        Project project = srcfile.project;
        string[] files;
        string[] otherFiles;
        renameSourceFiles(project, files, otherFiles);
        auto rename = newFileRename(project, srcfile.filename, newPath);
        rename.otherFiles = otherFiles;
        if (movedName.length)
            rename.moveAs(movedName, sourcePath, allWorkspaceSourcePaths());
        rename.editorOf = delegate(string fileName) { return editorOfFile(fileName); };
        rename.start(project.sourcePaths, project.filename, files);
    }

    /// a rename of a file of `project`; the IDE follows it
    private auto newFileRename(Project project, string oldFile, string newPath) {
        import dlangide.ui.renamefile : FileRename;
        auto rename = new FileRename(window, oldFile, newPath);
        rename.fileRenamed = delegate(string oldPath, string renamedPath, DSourceEdit ed) {
            // marks of the old file, before its project item is gone
            ProjectSourceFile oldItem = _wsPanel.findSourceFileItem(oldPath, false);
            Breakpoint[] breakpoints = currentWorkspace.getFileBreakpoints(oldPath, oldItem);
            EditorBookmark[] bookmarks = currentWorkspace.getFileBookmarks(oldPath, oldItem);
            project.refresh();
            buildIssuesMoved(oldPath, renamedPath); // (#27)
            if (ed)
                editorFileChanged(ed, renamedPath); // also updates the tree
            else
                updateTreeGraph();
            ProjectSourceFile newItem = _wsPanel.findSourceFileItem(renamedPath, false);
            currentWorkspace.setFileBreakpoints(renamedPath, newItem, breakpoints);
            currentWorkspace.setFileBookmarks(renamedPath, newItem, bookmarks);
            if (_debugHandler)
                _debugHandler.onBreakpointListUpdated(currentWorkspace.getBreakpoints());
            updateBreakpointsPanel();
            if (newItem)
                _wsPanel.selectItem(newItem);
        };
        return rename;
    }

    /// renames the folder `folder` to `newPath` (see renameProjectItem, #289): a package's modules follow; open
    /// editors, breakpoints, bookmarks, the explorer's expanded folders and the recently closed files take the new
    /// paths; with `movedName`, moves the package (see moveProjectItem, #328)
    protected void startFolderRename(ProjectFolder folder, string newPath, string movedName = null,
            string sourcePath = null) {
        import std.algorithm : map;
        import std.array : array;
        Project project = folder.project;
        string[] files;
        string[] otherFiles;
        renameSourceFiles(project, files, otherFiles);
        if (hasStringImports(folder.filename)) {
            window.showMessageBox(UIString.fromId("RENAME_FOLDER_TITLE"c),
                    UIString.fromRaw(trMsg("RENAME_FOLDER_STRING_IMPORTS", "name", folder.name)));
            return;
        }
        auto rename = newFolderRename(project, folder.filename, newPath);
        rename.otherFiles = otherFiles;
        if (movedName.length)
            rename.moveAs(movedName, sourcePath, allWorkspaceSourcePaths());
        rename.editorOf = delegate(string fileName) { return editorOfFile(fileName); };
        rename.editorsIn = delegate(string dir) { return editorsIn(dir); };
        rename.startFolder(project.sourcePaths, allWorkspaceSourcePaths(), currentWorkspace.projects.map!(p => p.filename).array, files);
    }

    /// a string import folder can't follow a rename of `folder`: dub.json or DUB's default name it (#348)
    private bool hasStringImports(string folder) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any;
        return currentWorkspace.projects.any!(p => p.allStringImportPaths.any!(path => isInFolder(normalizedFileName(path),
            normalizedFileName(folder))));
    }

    /// the editors of `dir`, a file, or of the files in the folder `dir`
    private DSourceEdit[] editorsIn(string dir) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : isInFolder;
        DSourceEdit[] res;
        foreach (ed; allOpenedEditors())
            if (ed.filename.length && isInFolder(normalizedFileName(ed.filename), dir))
                res ~= ed;
        return res;
    }

    /// a rename of a folder of `project`; the IDE follows it
    private auto newFolderRename(Project project, string oldFolder, string newPath) {
        import std.algorithm : canFind, map;
        import std.array : array;
        import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
        import dlangide.ui.renamefolder : FolderRename, isInFolder, movedPath;
        auto rename = new FolderRename(window, oldFolder, newPath);
        rename.folderRenamed = delegate(string oldDir, string newDir, DSourceEdit[] editors) {
            // the marks of the files in the folder, before their project items are gone
            string[] marked;
            void addMarked(string fileName) {
                string fn = normalizedFileName(fileName);
                if (fn.length && isInFolder(fn, oldDir) && !marked.canFind!((a, b) => sameFile(a, b))(fn))
                    marked ~= fn;
            }
            foreach (bp; currentWorkspace.getBreakpoints())
                addMarked(bp.fullFilePath);
            foreach (bm; currentWorkspace.getBookmarks())
                addMarked(bm.fullFilePath);
            Breakpoint[][] breakpoints;
            EditorBookmark[][] bookmarks;
            foreach (fn; marked) {
                ProjectSourceFile oldItem = _wsPanel.findSourceFileItem(fn, false);
                breakpoints ~= currentWorkspace.getFileBreakpoints(fn, oldItem);
                bookmarks ~= currentWorkspace.getFileBookmarks(fn, oldItem);
            }
            _wsPanel.folderMoved(oldDir, newDir); // its expanded folders stay expanded
            // every project showing the folder (projects can share a source folder)
            foreach (p; currentWorkspace.projects)
                if (p is project || (p.sourcePaths ~ p.stringImportPaths).canFind!(sp =>
                        isInFolder(oldDir, normalizedFileName(sp))))
                    p.refresh();
            buildIssuesMoved(oldDir, newDir); // (#27)
            foreach (ed; editors)
                editorFileChanged(ed, movedPath(normalizedFileName(ed.id), oldDir, newDir));
            updateTreeGraph();
            foreach (i, fn; marked) {
                string moved = movedPath(fn, oldDir, newDir);
                ProjectSourceFile newItem = _wsPanel.findSourceFileItem(moved, false);
                currentWorkspace.setFileBreakpoints(moved, newItem, breakpoints[i]);
                currentWorkspace.setFileBookmarks(moved, newItem, bookmarks[i]);
            }
            if (_debugHandler)
                _debugHandler.onBreakpointListUpdated(currentWorkspace.getBreakpoints());
            updateBreakpointsPanel();
            setClosedFiles(_closedFiles.map!(f => movedPath(normalizedFileName(f), oldDir, newDir)).array);
            _wsPanel.selectPath(newDir);
        };
        return rename;
    }

    /// the source folders of all the workspace's projects
    protected string[] allWorkspaceSourcePaths() {
        string[] res;
        foreach (p; currentWorkspace.projects)
            res ~= p.sourcePaths;
        return res;
    }

    void removeProjectItem(const Object obj) {
        if (currentWorkspace is null)
            return;
        ProjectSourceFile srcfile = cast(ProjectSourceFile)obj;
        if (!srcfile)
            return;
        Project project = srcfile.project;
        if (!project)
            return;
        window.showMessageBox(UIString.fromId("HEADER_REMOVE_FILE"c), 
            UIString.fromId("QUESTION_REMOVE_FILE"c) ~ " " ~ srcfile.name ~ "?", 
            [ACTION_YES, ACTION_NO], 
            1, delegate(const Action result) {
                if (result == StandardAction.Yes) {
                    // save and close
                    import std.file : remove;
                    closeTab(srcfile.filename);
                    bool removed;
                    try {
                        remove(srcfile.filename);
                        removed = true;
                    } catch (Exception e) {
                        Log.e("Cannot remove file");
                    }
                    if (removed) {
                        dropFileMarks(srcfile.filename, srcfile);
                        dropBuildIssues(srcfile.filename);
                    }
                    project.refresh();
                    updateTreeGraph();
                }
                // else ignore
                return true;
            });

    }

    /// the breakpoints and bookmarks of a deleted file go with it (#706); after its editor was closed, which can put
    /// back marks deleted with their lines (#708)
    protected void dropFileMarks(string filename, ProjectSourceFile file) {
        currentWorkspace.setFileBreakpoints(filename, file, null);
        currentWorkspace.setFileBookmarks(filename, file, null);
        if (_debugHandler)
            _debugHandler.onBreakpointListUpdated(currentWorkspace.getBreakpoints());
        updateBreakpointsPanel();
    }

    private void addFile(Object obj) {
        Dialog createNewFileDialog(Project project, ProjectFolder folder) {
            NewFileDlg dialog = new NewFileDlg(this, project, folder);
            dialog.dialogResult = delegate(Dialog dlg, const Action result) {
                if (result.id == ACTION_FILE_NEW_SOURCE_FILE.id) {
                    FileCreationResult res = cast(FileCreationResult)result.objectParam;
                    if (res) {
                        //res.project.reload();
                        res.project.refresh();
                        updateTreeGraph();
                        tryOpenSourceFile(res.filename);
                    }
                }
            };
            return dialog;
        }
        addProjectItem(&createNewFileDialog, obj);
    }

    private void addDirectory(Object obj) {
        Dialog createNewDirectoryDialog(Project project, ProjectFolder folder) {
            NewFolderDialog dialog = new NewFolderDialog(this, project, folder);
            dialog.dialogResult = delegate(Dialog dlg, const Action result) {
                if(result.id == ACTION_FILE_NEW_DIRECTORY.id) {
                    FileCreationResult res = cast(FileCreationResult)result.objectParam;
                    if (res) {
                        ProjectFolder newFolder = new ProjectFolder(res.filename);
                        if(folder) {
                            folder.addChild(newFolder);
                            folder.sortItems;
                            newFolder.refresh();
                            if(newFolder.childCount > 0){
                                tryOpenSourceFile(newFolder.child(0).filename);
                            }
                        }
						updateTreeGraph();
						_wsPanel.selectItem(newFolder);
					}
                }
            };
            return dialog;
        }
        addProjectItem(&createNewDirectoryDialog, obj);
    }

    /// add new file to project
    private void addProjectItem(Dialog delegate(Project, ProjectFolder) dialogFactory, Object obj) {
        if (currentWorkspace is null)
            return;
        if (obj is null && _wsPanel !is null && !currentEditorSourceFile) {
            obj = _wsPanel.selectedProjectItem;
            if (!obj)
                obj = currentWorkspace.startupProject;
        }
        Project project;
        ProjectFolder folder;
        if (cast(Project)obj) {
            project = cast(Project)obj;
            folder = project.items;
            import std.stdio;
            writeln("Root filename:", folder.filename);
            for(int i = 0; i < folder.childCount; i++) {
                writeln("Child [", i, "]: ", folder.child(i).filename);
            }
        } else if (cast(ProjectFolder)obj) {
            folder = cast(ProjectFolder)obj;
            project = folder.project;
        } else if (cast(ProjectSourceFile)obj) {
            ProjectSourceFile srcfile = cast(ProjectSourceFile)obj;
            folder = cast(ProjectFolder)srcfile.parent;
            project = srcfile.project;
        } else {
            ProjectSourceFile srcfile = currentEditorSourceFile;
            if (srcfile) {
                folder = cast(ProjectFolder)srcfile.parent;
                project = srcfile.project;
            }
        }
        if (project && project.workspace is currentWorkspace) {
            Dialog dlg = dialogFactory(project, folder);
            dlg.show();
        }
    }

    void createNewProject(bool newWorkspace) {
        if (currentWorkspace is null)
            newWorkspace = true;
        string location = _settings.getRecentPath("FILE_OPEN_WORKSPACE_PATH");
        if (newWorkspace && location)
            location = location.dirName;
        NewProjectDlg dlg = new NewProjectDlg(this, newWorkspace, currentWorkspace, location);
        dlg.dialogResult = delegate(Dialog dlg, const Action result) {
            if (result.id == ACTION_FILE_NEW_PROJECT.id || result.id == ACTION_FILE_NEW_WORKSPACE.id) {
                //Log.d("settings after edit:\n", s.toJSON(true));
                ProjectCreationResult res = cast(ProjectCreationResult)result.objectParam;
                if (res) {
                    // open workspace/project
                    if (currentWorkspace is null || res.workspace !is currentWorkspace) {
                        // open new workspace
                        setWorkspace(res.workspace);
                        updateTreeGraph();
                        hideHomeScreen();
                    } else {
                        // project added to current workspace
                        loadProject(res.project);
                        addKnownFolders(res.project);
                        updateTreeGraph();
                        hideHomeScreen();
                    }
                }
            }
        };
        dlg.show();
    }

    void showPreferences() {
        //Log.d("settings before copy:\n", _settings.setting.toJSON(true));
        Setting s = _settings.copySettings();
        //Log.d("settings after copy:\n", s.toJSON(true));
        // what counts is in the file, as another IDE can have changed it, or was chosen here and couldn't be saved
        auto allowFile = McpAllowFile(_settings.filename, mcpAllowValue(_settings.setting));
        immutable string shownAllow = _mcpNotSaved < allowFile.access ? mcpAccessName(_mcpNotSaved) : allowFile.value;
        s.objectByPath("mcp", true).setString("allow", shownAllow);
        auto httpFile = savedMcpHttp(s);
        if (!_mcpHttpNotSaved)
            setMcpHttp(s, httpFile);
        immutable bool shownHttp = s.objectByPath("mcp", true).getBoolean("http", false);
        immutable long shownPort = s.objectByPath("mcp", true).getInteger("port", DEFAULT_MCP_PORT);
        ShortcutModel shortcuts = createShortcutModel(mainMenuItems);
        SettingsDialog dlg = new SettingsDialog(UIString.fromId("HEADER_SETTINGS"c), window, s,
            createSettingsPages(shortcuts, buildNormalizedPath(settingsDir, "shortcuts"),
                mcpTokenFile, mcpFixedAddress));
        dlg.dialogResult = delegate(Dialog dlg, const Action result) {
            if (result.id == ACTION_APPLY.id) {
                //Log.d("settings after edit:\n", s.toJSON(true));
                string[2][] before = tools();
                immutable bool allowChosen = mcpAllowValue(s) != shownAllow || _mcpNotSaved != McpAccess.max;
                if (!allowChosen) // another IDE can have changed it while the dialog was open
                    s.objectByPath("mcp", true).setString("allow", allowFile.value);
                immutable bool httpChosen = s.objectByPath("mcp", true).getBoolean("http", false) != shownHttp
                    || s.objectByPath("mcp", true).getInteger("port", DEFAULT_MCP_PORT) != shownPort || _mcpHttpNotSaved;
                if (!httpChosen)
                    setMcpHttp(s, httpFile);
                _settings.applySettings(s);
                applySettings(_settings);
                if (allowChosen)
                    _settings.mcpAllowChosen();
                if (httpChosen)
                    _settings.mcpHttpChosen();
                immutable bool saved = _settings.save();
                _mcpHttpNotSaved = httpChosen && !saved;
                McpAccess allow;
                if (allowChosen)
                    _mcpNotSaved = saved ? McpAccess.max : readMcpAccess(mcpAllowValue(s), allow) ? allow : McpAccess.read;
                if (shortcuts.changed) {
                    // the file may have been edited since the start: only the changed actions are replaced. If it can't
                    // be read, save() backs it up
                    auto file = new SettingsFile(shortcutSettings.filename);
                    if (!file.loaded)
                        file.replaceSetting(shortcutSettings.setting);
                    shortcuts.apply(file.setting);
                    if (!file.save()) {
                        Log.e("Cannot save the shortcuts to ", file.filename);
                        import std.array : replace;
                        dstring message = UIString.fromId("SHORTCUTS_SAVE_FAILED"c).value.replace("{file}"d, file.filename.toUTF32);
                        window.showMessageBox(UIString.fromId("ERROR_CANNOT_SAVE_FILE"c), UIString.fromRaw(message));
                    }
                    shortcutSettings.replaceSetting(file.setting);
                }
                updateMcpServer();
                updateTools(before); // last: it can take some seconds
            }
        };
        dlg.show();
    }

    void setStartupProject(Project project) {
        if (!currentWorkspace)
            return;
        if (!project)
            return;
        currentWorkspace.startupProject = project;
        warmUpImportPaths(project);
        if (_wsPanel)
            _wsPanel.updateDefault();
    }

    void showProjectSettings(Project project) {
        if (!currentWorkspace)
            return;
        if (!project)
            project = currentWorkspace.startupProject;
        if (!project)
            return;
        Setting s = project.settings.copySettings();
        SettingsDialog dlg = new SettingsDialog(UIString.fromRaw(project.name ~ " - "d ~ UIString.fromId("HEADER_PROJECT_SETTINGS"c)), window, s, createProjectSettingsPages());
        dlg.dialogResult = delegate(Dialog dlg, const Action result) {
            if (result.id == ACTION_APPLY.id) {
                //Log.d("settings after edit:\n", s.toJSON(true));
                immutable string toolchain = project.settings.toolchain;
                project.settings.applySettings(s);
                project.settings.save();
                if (toolchain != project.settings.toolchain)
                    onToolchainChanged(project);
            }
        };
        dlg.show();
    }

    // Applying settings to tabs/sources and it's opening
    void applySettings(IDESettings settings) {
        _toolbarHost.visibility = _settings.showToolbar ? Visibility.Visible : Visibility.Gone;
        _statusLine.visibility = _settings.showStatusbar ? Visibility.Visible : Visibility.Gone;
        scope(exit) updateBuildChoices(); // the toolbar can have been hidden, or the language changed
        for (int i = _tabs.tabCount - 1; i >= 0; i--) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (ed) {
                applySettings(ed, settings);
            } else if (auto view = cast(DisassemblyView)_tabs.tabBody(i)) {
                view.applySettings(settings);
            } else if (auto memory = cast(MemoryPanel)_tabs.tabBody(i)) {
                memory.applySettings(settings);
            }
        }
        FontManager.fontGamma = settings.fontGamma;
        FontManager.hintingMode = settings.hintingMode;
        FontManager.minAnitialiasedFontSize = settings.minAntialiasedFontSize;
        Platform.instance.uiLanguage = settings.uiLanguage;
        Platform.instance.uiTheme = settings.uiTheme;
        if (_wsPanel)
            _wsPanel.watchFolders = settings.watchProjectFolders;
        updateClosedFilesMenu(); // the number of recently closed files may have changed (#331)
        bool needUpdateTheme = false;
        string oldFontFace = currentTheme.fontFace;
        string newFontFace = settings.uiFontFace;
        if (newFontFace == "Default")
            newFontFace = "Segoe UI,Helvetica Neue,Verdana,Arial,DejaVu Sans,Liberation Sans,Helvetica,Roboto,Droid Sans"; // as dlangui's theme_default (#529)
        int oldFontSize = currentTheme.fontSize;
        if (oldFontFace != newFontFace) {
            currentTheme.fontFace = newFontFace;
            needUpdateTheme = true;
        }
        if (overrideScreenDPI != settings.screenDpiOverride) {
            overrideScreenDPI = settings.screenDpiOverride;
            needUpdateTheme = true;
        }
        if (oldFontSize != settings.uiFontSize) {
            currentTheme.fontSize = settings.uiFontSize;
            needUpdateTheme = true;
        }
        if (needUpdateTheme) {
            Log.d("updating theme after UI font change");
            Platform.instance.onThemeChanged();
        }
        requestLayout();
    }

    void applySettings(DSourceEdit editor, IDESettings settings) {
        editor.settings(settings).applySettings();
    }

    private bool loadProject(Project project) {
        if (!project.load()) {
            _logPanel.logLine(trMsg("MSG_CANNOT_READ_PROJECT", "file", project.filename));
            window.showMessageBox(UIString.fromId("ERROR_OPEN_PROJECT"c).value, UIString.fromId("ERROR_OPENING_PROJECT"c).value ~ toUTF32(project.filename));
            return false;
        }
        _logPanel.logLine(trMsg("MSG_PROJECT_OPENED", "file", project.filename));
        
        warmUpImportPaths(project);
        return true;
    }

    public void warmUpImportPaths(Project project) {
        dcdInterface.warmUp(project.importPaths(_settings));
    }

    void restoreListOfOpenedFiles() {
        import std.file : exists, isFile;
        // All was opened, attempt to restore files
        WorkspaceFile[] files = currentWorkspace.files();
        WorkspaceFile[] kept;
        for (int i; i < files.length; i++) 
            with (files[i])
        {
            // a file deleted since the last session is not an error (#495): no message box, a line in the log
            if (!exists(filename) || !isFile(filename)) {
                _logPanel.logLine(trMsg("MSG_FILE_NOT_REOPENED", "file", filename));
                continue;
            }
            kept ~= files[i];
            // Opening file
            if (openSourceFile(filename))
            {
                auto index = _tabs.tabIndex(filename);
                if (index < 0)
                    continue;
                // file is opened in tab
                auto source = cast(DSourceEdit)_tabs.tabBody(filename);
                if (!source)
                    continue;
                // Caret position
                source.setCaretPos(column, row, true, true);
            }
        }
        if (kept.length < files.length)
            currentWorkspace.files(kept); // drop missing files from the saved list
    }

    void saveListOfOpenedFiles() {
        WorkspaceFile[] files;
        for (auto i = 0; i < _tabs.tabCount(); i++)
        {
            auto edit = cast(DSourceEdit)_tabs.tabBody(i);
            if (edit !is null) {
                auto file = new WorkspaceFile();
                file.filename = edit.filename();
                file.row = edit.caretPos.pos;
                file.column = edit.caretPos.line;
                files ~= file;
            }
        }
        currentWorkspace.files(files);
        // saving workspace
        currentWorkspace.save();
    }

    /// make a loaded workspace current: add it to the recent workspaces and reopen its files
    protected void openLoadedWorkspace(Workspace ws, string filename) {
        askForUnsavedEdits(delegate() {
                setWorkspace(ws);
                hideHomeScreen();
                // Write workspace to recent workspaces list
                _settings.updateRecentWorkspace(filename);
                updateRecentWorkspacesMenu();
                restoreListOfOpenedFiles();
            });
    }

    /// returns true if the workspace contains a project with this project file
    protected static bool workspaceHasProject(Workspace ws, string projectFile) {
        import std.path : absolutePath, buildNormalizedPath, filenameCmp;
        string normalized = buildNormalizedPath(absolutePath(projectFile));
        foreach (p; ws.projects)
            if (filenameCmp(buildNormalizedPath(absolutePath(p.filename)), normalized) == 0)
                return true;
        return false;
    }

    /**
        For a directory: the file to open in it (#505) -- a workspace file (`<dirname>.dlangidews` preferred,
        else the first in name order), else `dub.json`, `dub.sdl` or `package.json`; null if there is none.
    */
    protected string findWorkspaceOrProjectInDir(string dir) {
        import std.file : dirEntries, SpanMode, exists, isFile;
        import std.path : baseName, buildPath, buildNormalizedPath, filenameCmp;
        import std.algorithm : sort;
        string[] workspaces;
        try {
            foreach (e; dirEntries(dir, "*" ~ WORKSPACE_EXTENSION, SpanMode.shallow))
                if (e.isFile)
                    workspaces ~= e.name;
        } catch (Exception e) {
            Log.e("Cannot list directory ", dir, ": ", e.msg);
        }
        if (workspaces.length) {
            sort!((a, b) => filenameCmp(a, b) < 0)(workspaces);
            string preferred = buildPath(dir, baseName(buildNormalizedPath(dir)) ~ WORKSPACE_EXTENSION);
            string res = workspaces[0];
            foreach (ws; workspaces)
                if (filenameCmp(ws, preferred) == 0)
                    res = ws;
            if (workspaces.length > 1)
                _logPanel.logLine(trMsg("MSG_SEVERAL_WORKSPACES", "dir", dir, "file", baseName(res)));
            return res;
        }
        return findProjectInDir(dir);
    }

    private static string findProjectInDir(string dir) {
        import std.file : exists, isFile;
        import std.path : buildPath;
        foreach (name; ["dub.json", "dub.sdl", "package.json"]) {
            string f = buildPath(dir, name);
            if (exists(f) && isFile(f))
                return f;
        }
        return null;
    }

    /// creates and opens the workspace `file`, which doesn't exist, with the DUB project in its folder if there is one (#850)
    void createWorkspaceFile(string file) {
        import std.path : dirName;
        Project project;
        if (string projectFile = findProjectInDir(file.dirName)) {
            project = new Project(null, projectFile);
            if (!loadProject(project))
                return; // reported; an empty workspace would be opened from now on, also when the project is repaired
        }
        createWorkspace(file, project);
    }

    void openFileOrWorkspace(string filename) {
        import std.file : exists, isDir;
        // a directory: its workspace or DUB project file (#505)
        if (exists(filename) && isDir(filename)) {
            string found = findWorkspaceOrProjectInDir(filename);
            if (!found) {
                _logPanel.logLine(trMsg("MSG_NO_WS_OR_PROJECT_IN_DIR", "dir", filename));
                window.showMessageBox(UIString.fromId("ERROR_INVALID_WORKSPACE_FILE"c), UIString.fromId("ERROR_NO_WS_OR_PROJECT_IN_DIR"c));
                return;
            }
            filename = found;
        }
        // Open DlangIDE workspace file
        if (filename.isWorkspaceFile) {
            Workspace ws = new Workspace(this);
            if (ws.load(filename)) {
                openLoadedWorkspace(ws, filename);
            } else {
                window.showMessageBox(UIString.fromId("ERROR_OPEN_WORKSPACE"c).value, UIString.fromId("ERROR_OPENING_WORKSPACE"c).value);
                return;
            }
        } else if (filename.isProjectFile) { // Open non-DlangIDE project file or DlangIDE project
            if (!_autoBuilder) // its messages are read from the log when it ends (#784)
                _logPanel.clear();
            const auto msg = UIString.fromId("MSG_TRY_OPEN_PROJECT"c).value;
            _logPanel.logLine(msg ~ toUTF32(" " ~ filename));
            Project project = new Project(currentWorkspace, filename);
            if (!loadProject(project)) {
                //window.showMessageBox(UIString.fromId("MSG_OPEN_PROJECT"c), UIString.fromId("ERROR_INVALID_WS_OR_PROJECT_FILE"c));
                //_logPanel.logLine("File is not recognized as DlangIDE project or workspace file");
                return;
            }
            string defWsFile = project.defWorkspaceFile;
            if (currentWorkspace) {
                Project existing = currentWorkspace.findProject(project.filename);
                if (existing) {
                    _logPanel.logLine(trMsg("MSG_PROJECT_ALREADY_OPENED"));
                    window.showMessageBox(UIString.fromId("MSG_OPEN_PROJECT"c), UIString.fromId("MSG_PROJECT_ALREADY_OPENED"c));
                    return;
                }
                window.showMessageBox(UIString.fromId("MSG_OPEN_PROJECT"c), UIString.fromId("QUESTION_NEW_WORKSPACE"c),

                    [ACTION_ADD_TO_CURRENT_WORKSPACE, ACTION_CREATE_NEW_WORKSPACE, ACTION_CANCEL], 0, delegate(const Action result) {
                        if (result.id == IDEActions.CreateNewWorkspace) {
                            // new ws
                            if (createNewWorkspaceForExistingProject(project))
                                hideHomeScreen();
                        } else if (result.id == IDEActions.AddToCurrentWorkspace) {
                            // add to current
                            currentWorkspace.addProject(project);
                            loadProject(project);
                            addKnownFolders(project);
                            currentWorkspace.save();
                            updateTreeGraph();
                            hideHomeScreen();
                        }
                        return true;
                    });
            } else {
                // a workspace saved for this project before is opened, not overwritten:
                // it keeps the breakpoints, bookmarks and open files (#503)
                import std.file : exists, isFile;
                if (exists(defWsFile) && isFile(defWsFile)) {
                    Workspace ws = new Workspace(this);
                    if (!ws.load(defWsFile))
                        _logPanel.logLine(trMsg("MSG_WORKSPACE_NOT_LOADED", "file", defWsFile));
                    else if (workspaceHasProject(ws, project.filename)) {
                        _logPanel.logLine(trMsg("MSG_OPENING_WORKSPACE", "file", defWsFile));
                        openLoadedWorkspace(ws, defWsFile);
                        return;
                    } else
                        _logPanel.logLine(trMsg("MSG_WORKSPACE_WITHOUT_PROJECT", "file", defWsFile));
                }
                // new workspace file; the existing one is copied first (#711)
                createNewWorkspaceForExistingProject(project);
            }
        } else {
            _logPanel.logLine(trMsg("MSG_NOT_WS_OR_PROJECT_FILE"));
            window.showMessageBox(UIString.fromId("ERROR_INVALID_WORKSPACE_FILE"c), UIString.fromId("ERROR_INVALID_WS_OR_PROJECT_FILE"c));
        }
    }

    void updateTreeGraph(bool showLog = true) {
        _logPanel.appendText(null, trMsg("MSG_REFRESHING_WORKSPACE") ~ "\n", showLog);
        _wsPanel.reloadItems();
        rebindEditorSourceFiles();
        closeRemovedDocuments();
    }

    /// open editors use the current project item of their file: reloading a folder makes new items for files that
    /// were deleted and created again, and code compares the items (#486)
    void rebindEditorSourceFiles() {
        if (!currentWorkspace)
            return;
        for (int i = 0; i < _tabs.tabCount; i++) {
            DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(i);
            if (!ed || !ed.projectSourceFile)
                continue;
            ProjectSourceFile item = currentWorkspace.findSourceFileItem(ed.projectSourceFile.filename);
            if (item && item !is ed.projectSourceFile)
                ed.projectSourceFile = item;
        }
    }

    /// creates the project's workspace file next to it and opens the workspace; an existing file of that name (one
    /// that can't be loaded, or without the project) and its .wssettings file are copied first, and the user is told
    /// where the copies are, and if the new workspace can't be saved; if they can't be copied, nothing is replaced and
    /// false is returned (#711)
    bool createNewWorkspaceForExistingProject(Project project) {
        return createWorkspace(project.defWorkspaceFile, project);
    }

    /// creates the workspace file `defWsFile` and opens it; `project`: null for an empty workspace
    private bool createWorkspace(string defWsFile, Project project) {
        import std.algorithm : map;
        import std.array : join;
        string[] copies;
        try {
            copies = backupWorkspaceFiles(defWsFile);
        } catch (Exception e) {
            Log.e("Cannot copy workspace file ", defWsFile, ": ", e.msg);
            dstring msg = trMsg("MSG_WORKSPACE_NOT_REPLACED", "file", defWsFile, "error", e.msg);
            _logPanel.logLine(msg);
            window.showMessageBox(UIString.fromId("ERROR_OPEN_WORKSPACE"c), UIString.fromRaw(msg));
            return false;
        }
        _logPanel.logLine(trMsg("MSG_CREATING_WORKSPACE", "file", defWsFile));
        // new ws
        Workspace ws = new Workspace(this);
        if (project) {
            ws.name = project.name;
            ws.description = project.description;
            Log.d("workspace name: ", project.name);
            Log.d("workspace description: ", project.description);
            ws.addProject(project);
            // Load project data
            loadProject(project);
        } else {
            ws.name = defWsFile.baseName.stripExtension.toUTF32;
        }
        bool saved = ws.save(defWsFile);
        setWorkspace(ws);
        _logPanel.logLine(trMsg("MSG_DONE"));
        if (copies.length || !saved) {
            // the workspace is open either way; a failed save is reported, not the replaced file
            dstring msg = saved ? trMsg("MSG_WORKSPACE_REPLACED", "file", defWsFile)
                : trMsg("MSG_WORKSPACE_NOT_SAVED", "file", defWsFile);
            if (copies.length)
                msg ~= " "d ~ trMsg("MSG_WORKSPACE_COPIES", "copy",
                    copies.map!(f => baseName(f)).join(", ")); // in the same folder
            _logPanel.logLine(msg);
            window.showMessageBox(UIString.fromId("MSG_OPEN_PROJECT"c), UIString.fromRaw(msg));
        }
        return true;
    }

    //bool loadWorkspace(string path) {
    //    // testing workspace loader
    //    Workspace ws = new Workspace();
    //    ws.load(path);
    //    setWorkspace(ws);
    //    //ws.save(ws.filename ~ ".bak");
    //    return true;
    //}

    /// the IDE was started by an AI agent (`--mcp`); set before a workspace is opened
    bool startedByAgent;

    /// see lockOpenWorkspace()
    private imported!"std.stdio".File _workspaceLock;

    /// tells the user if `ws` is open in another of the user's IDEs (#850); null: none is opened. An agent's IDE neither tells nor
    /// counts, and yields to the user's one in the settings that both have changed
    private void checkOpenedTwice(Workspace ws) {
        _workspaceLock.close(); // first: closing it would release a new one for the same workspace, too
        if (!ws || !ws.filename.length)
            return;
        ws.settings.yields = startedByAgent;
        if (startedByAgent)
            return;
        bool first;
        _workspaceLock = lockOpenWorkspace(ws.filename.toAbsolutePath, first);
        Log.i("Workspace opened, first: ", first);
        if (first)
            return;
        dstring message = trMsg("MSG_WORKSPACE_OPEN_TWICE", "file", ws.filename);
        _logPanel.logLine(message);
        // later: the main window isn't shown yet if the workspace is from the command line
        window.executeInUiThread(delegate() {
            window.showMessageBox(UIString.fromId("MSG_OPEN_PROJECT"c), UIString.fromRaw(message));
        });
    }

    void setWorkspace(Workspace ws) {
        Workspace old = currentWorkspace;
        // its breakpoints and watch expressions are those of `old`, or those without a workspace (#891)
        if (_debugHandler && old !is ws)
            stopExecution();
        closeAllDocuments();
        // saved again: closing the editors put back the breakpoints and bookmarks of discarded changes (#708)
        if (old && old !is ws) {
            old.save();
            if (ws && ws.filename == old.filename)
                ws.settings.load(); // what was just saved isn't another IDE's change
        }
        checkOpenedTwice(ws);
        cancelRestart(); // its project is the old workspace's (#728)
        cancelAutoBuild(); // (#784)
        currentWorkspace = ws;
        _knownFolders = KnownFolders.init;
        addKnownFolders(null);
        _wsPanel.workspace = ws;
        _closedFiles = ws ? ws.closedFiles : null; // File > Recently closed files of this workspace (#331)
        updateClosedFilesMenu();
        updateBreakpointsPanel();
        setBuildIssues(null); // (#27)
        _lastBuiltProject = null;
        requestActionsUpdate();
        // Open main file for project
        if (ws && ws.startupProject && ws.startupProject.mainSourceFile 
            && (currentWorkspace.files == null || currentWorkspace.files.length == 0)) {
            openSourceFile(ws.startupProject.mainSourceFile.filename);
            _tabs.setFocus();
        }
        if (ws) {
            _wsPanel.activate();
            _settings.updateRecentWorkspace(ws.filename);
            updateRecentWorkspacesMenu();
            _settings.setRecentPath(ws.dir, "FILE_OPEN_WORKSPACE_PATH");
            if (ws.startupProject) {
                warmUpImportPaths(ws.startupProject);
            }
            window.windowCaption(ws.name ~ " - "d ~ frameWindowCaptionSuffix);
            _cbBuildConfiguration.enabled = true;
            _cbBuildConfiguration.selectedItemIndex = cast(int)buildTypeIndex(currentWorkspace.buildConfiguration);
            updateProjectConfigurations();
        } else {
            _cbBuildConfiguration.enabled = false;
            window.windowCaption(frameWindowCaptionSuffix);
            _wsPanel.hide();
            updateProjectConfigurations();
        }

    }

    /// `showLog`: opens the output panel if it is closed (not after an automatic build, #784)
    void refreshProject(Project project, bool showLog = true) {
        if (currentWorkspace && project.loadSelections()) {
            _shownSelections[project.filename] = selectedVersions(project);
            currentWorkspace.cleanupUnusedDependencies();
            updateTreeGraph(showLog);
            updateBreakpointsPanel(); // the versions of DUB packages in use (after Upgrade)
        }
    }

    void revealProjectInExplorer(Project project) {
        Platform.instance.showInFileManager(project.items.filename);
    }

    static bool canWrite(string filename) {
        import std.stdio : File;
        try {
            File f = File(filename, "a");
            scope(exit) f.close();
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    void buildProject(BuildOperation buildOp, Project project, BuildResultListener listener = null) {
        if (!currentWorkspace) {
            _logPanel.logLine(trMsg("MSG_NO_WORKSPACE_OPENED"));
            return;
        }
        if (!project)
            project = currentWorkspace.startupProject;
        if (!project) {
            _logPanel.logLine(trMsg("MSG_NO_PROJECT_OPENED"));
            return;
        }
        if (_afterAutoBuild)
            return; // another command waits already (its actions are disabled meanwhile)
        if (buildOp.among(BuildOperation.Build, BuildOperation.Rebuild, BuildOperation.Run, BuildOperation.BuildTests)
                && !savedBeforeBuild(delegate() { buildProject(buildOp, project, listener); }))
            return;
        _logPanel.activateLogTab();
        if (_autoBuilder) {
            // after the automatic build (#784): two builds at once would write the same files
            _afterAutoBuild = delegate() { buildProject(buildOp, project, listener); };
            requestActionsUpdate();
            return;
        }
        if (project is currentWorkspace.startupProject
                && (buildOp == BuildOperation.Build || buildOp == BuildOperation.Rebuild))
            dropAutoBuildRequest(); // this build has the saved changes
        startBuild(buildOp, project, listener, false);
    }

    private static bool isDependencyProject(const Object obj) {
        auto project = cast(Project)cast()obj;
        return project && project.isDependency;
    }

    /// the change of dependencies that DUB works on; null if there is none
    private SelectionsUpdate _dependenciesUpdate;

    /// the IDE closes: DUB is stopped and the old file put back
    private void undoDependenciesUpdate() {
        import core.time : seconds;
        if (!_dependenciesUpdate)
            return;
        if (Builder builder = cast(Builder)_currentBackgroundOperation)
            if (!builder.killAndWait(3.seconds))
                Log.w("DUB still runs");
        _dependenciesUpdate.restore();
        _dependenciesUpdate = null;
    }

    /// the dependencies of a project as its files are now. Throws an exception if they can't be read. `reload`: also shows them
    /// in the IDE if the file was changed; without it, the requirements can be older than the file
    private DependencyList loadDependencies(Project project, bool reload = true) {
        string text = selectedVersions(project);
        if (reload && text.length && _shownSelections.get(project.filename, null) != text) { // changed since it was loaded
            DependencyList.check(project); // a file that isn't complete would leave the project without dependencies
            refreshProject(project, false);
        }
        return DependencyList.of(project);
    }

    /// ditto; null after a message if they can't be read
    private DependencyList readDependencies(Project project) {
        try {
            return loadDependencies(project);
        } catch (Exception e) { // no access, or it isn't JSON
            Log.e("Cannot read the dependencies of ", project.filename, ": ", e.msg);
            window.showMessageBox(UIString.fromRaw(trMsg("DEPENDENCIES_TITLE", "project", project.packageName)),
                UIString.fromRaw(trMsg("DEPENDENCIES_CANNOT_READ")));
            return null;
        }
    }

    /// Project > Upgrade dependencies: the newest versions; local folders and repository commits stay (#844). null: the startup project
    private void upgradeDependencies(Project project) {
        if (!project && currentWorkspace)
            project = currentWorkspace.startupProject;
        DependencyList list = project ? readDependencies(project) : null;
        if (!list)
            return;
        string[] kept = list.resetVersions();
        changeDependencies(project, list, true, kept);
    }

    /// the Dependencies dialog (#844); null: the startup project
    private void showDependencies(Project project) {
        import dlangide.ui.dependenciesdialog : DependenciesDialog;
        if (!project && currentWorkspace)
            project = currentWorkspace.startupProject;
        DependencyList list = project ? readDependencies(project) : null;
        if (!list)
            return;
        auto dlg = new DependenciesDialog(window, project.packageName.to!string, project.dir, list);
        Workspace workspace = currentWorkspace;
        dlg.apply = delegate(DependencyList changed) {
            if (currentWorkspace is workspace)
                changeDependencies(project, changed);
        };
        dlg.show();
    }

    /// writes the changes to `dub.selections.json`, and lets DUB select the other versions; the file is put back if that fails.
    /// `upgrade`: all versions are selected again; `kept`: the packages without a version, which stay as they are.
    /// `done` gets the result; null: messages for the user
    private void changeDependencies(Project project, DependencyList list, bool upgrade = false, string[] kept = null,
            void delegate(DependenciesChange) done = null) {
        alias State = DependenciesChange.State;
        import std.algorithm : canFind, filter;
        import std.array : array, join;
        auto update = new SelectionsUpdate(project.dir);
        void report(DependenciesChange change) {
            change.filename = update.filename;
            if (done)
                done(change);
            else
                showDependenciesChange(project, change);
        }
        if (_autoBuilder) { // as in buildProject()
            _afterAutoBuild = delegate() {
                if (upgrade)
                    upgradeDependencies(project); // reads the files again: they can have changed meanwhile
                else
                    changeDependencies(project, list, false, null, done);
            };
            requestActionsUpdate();
            return;
        }
        if (!buildActionsEnabled) { // started while the dialog was open
            report(DependenciesChange(State.busy));
            return;
        }
        // without packages to keep, `dub upgrade` does it all, also for optional packages and those only a subpackage uses
        immutable bool plainUpgrade = upgrade && !kept.length;
        if (!update.write(plainUpgrade ? null : list.changes)) {
            report(DependenciesChange(update.undoFailed ? State.undoFailed : State.notWritten));
            return;
        }
        Workspace workspace = currentWorkspace;
        string[] known = list.unmetNames;
        Builder builder;
        void ended(int exitCode) {
            _dependenciesUpdate = null;
            string[] refused;
            immutable bool ok = update.finish(exitCode, refused);
            if (currentWorkspace !is workspace) {
                if (ok && upgrade && !plainUpgrade) {
                    Log.w("Another workspace was opened during the upgrade: it is undone, since DUB can have dropped versions");
                    update.restore();
                }
                report(DependenciesChange(State.otherWorkspace));
                return;
            }
            if (!ok) {
                if (!update.undoFailed)
                    refreshProject(project, false); // it can have been loaded while DUB worked on the file
                report(DependenciesChange(update.undoFailed ? State.undoFailed : refused.length ? State.refused
                    : builder && builder.cancelRequested ? State.cancelled : State.failed, null, refused));
                return;
            }
            project.loadSelections();
            bool written = true;
            try {
                if (plainUpgrade) { // DUB leaves the packages in the file that aren't used any more
                    string[] unused = unusedSelections(project);
                    written = !unused.length || update.takeOut(unused);
                } else if (upgrade) {
                    written = putBackNeeded(project, update, kept);
                }
            } catch (Exception e) { // the versions of DUB stay; the message below names the packages without one
                Log.w("Cannot check the dependencies after the upgrade: ", e.msg);
            }
            refreshProject(project);
            if (!written) {
                report(DependenciesChange(update.undoFailed ? State.undoFailed : State.notWritten));
                return;
            }
            if (kept.length)
                _logPanel.logLine(trMsg("DEPENDENCIES_KEPT", "packages", kept.join(", ")));
            DependenciesChange change;
            if (!plainUpgrade)
                change.alsoChanged = update.alsoChanged;
            change.removed = update.removed;
            try {
                auto now = DependencyList.of(project);
                change.unmet = now.unmetNames.filter!(name => !known.canFind(name)).array;
                if (upgrade) { // new versions can do without a package: nothing to tell
                    auto isUsed = PackageUse(project);
                    change.removed = change.removed.filter!(name => isUsed(name)).array;
                }
            } catch (Exception e) { // only a hint is missing
                Log.w("Cannot check the versions of the dependencies: ", e.msg);
            }
            report(change);
        }
        _logPanel.activateLogTab();
        // no listener: the result is known only after finish()
        _dependenciesUpdate = update;
        if (startBuild(plainUpgrade ? BuildOperation.Upgrade : BuildOperation.ResolveDependencies, project, null, false, &ended)) {
            builder = cast(Builder)_currentBackgroundOperation;
        } else {
            _dependenciesUpdate = null;
            update.restore();
            report(DependenciesChange(update.undoFailed ? State.undoFailed : State.failed));
        }
    }

    private void showDependenciesChange(Project project, DependenciesChange change) {
        import std.array : join;
        dstring[] messages;
        final switch (change.state) {
            case DependenciesChange.State.done:
                if (change.alsoChanged.length)
                    messages ~= trMsg("DEPENDENCIES_ALSO_CHANGED", "packages", change.alsoChanged.join(", "));
                if (change.removed.length)
                    messages ~= trMsg("DEPENDENCIES_REMOVED", "packages", change.removed.join(", "));
                if (change.unmet.length)
                    messages ~= trMsg("DEPENDENCIES_NOT_FITTING", "packages", change.unmet.join(", "));
                break;
            case DependenciesChange.State.busy:
                messages ~= trMsg("DEPENDENCIES_BUSY");
                break;
            case DependenciesChange.State.notWritten:
                messages ~= trMsg("DEPENDENCIES_NOT_WRITTEN", "file", change.filename);
                break;
            case DependenciesChange.State.undoFailed:
                messages ~= trMsg("DEPENDENCIES_UNDO_FAILED", "file", change.filename);
                break;
            case DependenciesChange.State.refused:
                messages ~= trMsg("DEPENDENCIES_REFUSED", "packages", change.refused.join(", "));
                break;
            case DependenciesChange.State.failed:
                messages ~= trMsg("DEPENDENCIES_FAILED");
                break;
            case DependenciesChange.State.cancelled:
            case DependenciesChange.State.otherWorkspace:
                break;
        }
        if (messages.length)
            window.showMessageBox(UIString.fromRaw(trMsg("DEPENDENCIES_TITLE", "project", project.packageName)),
                UIString.fromRaw(messages.join("\n"d)));
    }

    /// After an upgrade that kept packages: DUB selects no version for an optional package, or for one that only a subpackage uses.
    /// They get their old ones again if they are still used and fit the others; their names are added to `kept`. Returns false if
    /// the file couldn't be written, see `SelectionsUpdate.putBack()`
    private bool putBackNeeded(Project project, SelectionsUpdate update, ref string[] kept) {
        import std.algorithm : canFind, filter;
        import std.array : array;
        string[] tried;
        while (true) { // again: a package that was put back can use others
            auto now = DependencyList.of(project);
            auto isUsed = PackageUse(project);
            const(string)[] needed = update.removed.filter!(name => isUsed(name) && !tried.canFind(name)).array;
            if (!needed.length)
                return true;
            string name = needed[0];
            tried ~= name;
            if (!update.putBack(name))
                return false;
            project.loadSelections();
            if (DependencyList.of(project).unmetCount <= now.unmetCount) {
                kept ~= name;
                continue;
            }
            if (!update.takeOut([name])) // it stays without a version
                return false;
            project.loadSelections();
        }
    }

    /// `IDESettings.saveBeforeBuild`: saves all files; false if one couldn't be saved. If it was changed on disk too, its
    /// editor asks what to do, and `afterQuestion` runs after Overwrite and Reload
    private bool savedBeforeBuild(void delegate() afterQuestion) {
        if (!_settings.saveBeforeBuild && !startedByAgent)
            return true;
        string failed = saveAllForBuild(delegate() {
            if (buildActionsEnabled) // the question can be answered while another task runs: two would write the same files
                afterQuestion();
        });
        if (!failed)
            return true;
        _logPanel.logLine(trMsg("MSG_BUILD_NOT_SAVED", "file", failed));
        return false;
    }

    /// saves the modified files up to the first one that can't be saved; returns its name, null if all are saved
    private string saveAllForBuild(void delegate() afterQuestion) {
        foreach (ed; allOpenedEditors())
            // with external changes ignored in Preferences saveDocument() would overwrite them
            if (ed.content.modified && ((_settings.externalChangeMode == ExternalChangeMode.ignore && ed.changedOnDisk())
                    || !saveDocument(ed, afterQuestion)))
                return ed.filename;
        return null;
    }

    /// ditto, without questions and message boxes: for a build of an AI agent
    private string saveAllForAgent() {
        foreach (ed; allOpenedEditors())
            if (ed.content.modified && !ed.saveQuietly())
                return ed.filename;
        return null;
    }

    /// true if the project's executable for the configuration exists and can't be written: it runs (Windows)
    private static bool executableInUse(Project project, string configuration) {
        import std.file : exists, isFile;
        string exeFile = project.executableFileNameOf(configuration);
        return exeFile && exeFile.exists && exeFile.isFile && !canWrite(exeFile);
    }

    /// `automatic`: a build in the background (#784): it leaves the tabs, the focus and the last build's messages alone
    /// until its own are known. `ended` is called with dub's exit code when the build is over, int.min if it was cancelled
    /// or dub didn't start. `other`: used instead of the selected compiler, configuration and build type. Returns false if the
    /// build isn't started
    private bool startBuild(BuildOperation buildOp, Project project, BuildResultListener listener, bool automatic,
            void delegate(int exitCode) ended = null, const(BuildChoice)* other = null) {
        if (!listener) {
            if (buildOp == BuildOperation.Build || buildOp == BuildOperation.Rebuild) {
                listener = delegate(int result) {
                    if (!result) {
                        // success: update workspace
                        refreshProject(project);
                    } else {
                        handleBuildError(result, project);
                    }
                };
            }
        }
        ProjectSettings projectSettings = project.settings;
        immutable BuildChoice choice = other ? *other
            : BuildChoice(projectSettings.toolchain, project.projectConfiguration, currentWorkspace.buildConfiguration);
        string toolchain = projectSettings.getToolchain(_settings, choice.toolchain);
        string arch = projectSettings.getArch(_settings);
        string dubExecutable = _settings.dubExecutable;
        string[] dubAdditionalParams = projectSettings.getDubAdditionalParams(_settings, choice.toolchain);

        if ((buildOp == BuildOperation.Build || buildOp == BuildOperation.Rebuild || buildOp == BuildOperation.Clean || buildOp == BuildOperation.Run)
                && executableInUse(project, choice.configuration.name)) {
            if (automatic) { // locked since autoBuildWaits() looked: try again
                _autoBuildTimer = setTimer(AUTO_BUILD_DELAY);
                return false;
            }
            _logPanel.clear();
            _logPanel.logLine(trMsg("MSG_EXECUTABLE_IN_USE"));
            return false;
        }
        string baseDirectory = project.dir;
        Log.d("build: base directory is ", baseDirectory);
        _logPanel.setLogWidgetBaseDirectory(baseDirectory); // after the check: the log keeps its messages until then

        bool resultShown;
        void delegate() restoreIssues; // if the build was cancelled or didn't start: the messages of the last one
        // build errors / warnings marks in the Workspace Explorer: cleared when a build starts, set from the log when it ends
        if (buildOp.among(BuildOperation.Build, BuildOperation.Rebuild, BuildOperation.Run, BuildOperation.Clean,
                BuildOperation.BuildTests)) {
            // messages of packages that aren't compiled again stay (#810), if they are built in the same way
            import std.array : join;
            import std.conv : to;
            import std.datetime.systime : Clock;
            immutable string params = [project.filename, choice.configuration.name,
                buildOp == BuildOperation.BuildTests ? "tests" : choice.type.to!string, toolchain, arch, dubAdditionalParams.join("\n"),
                textOfFile(project.filename)].join("\n"); // (its versions etc. also apply to its dependencies)
            // with the dependencies' versions and folders, which dub can write
            string buildSettings() { return params ~ "\n" ~ selectedVersions(project); }
            SysTime started = Clock.currTime;
            BuildIssue[] shown;
            foreach (issue; _buildIssues)
                shown ~= issue.copy; // with the lines in the files as they are now, like _buildChanges' texts
            BuildIssue[] previous = buildSettings() == _buildIssueSettings ? shown : null;
            if (!automatic) {
                _wsPanel.replaceFileMarks(FileMark.Error | FileMark.Warning, null);
                setBuildIssues(null); // the Errors tab and the editors' marks (#27)
            }
            Workspace workspace = currentWorkspace;
            _buildChanges.start();
            foreach (ed; allOpenedEditors())
                rememberTextForBuild(ed);
            if (buildOp != BuildOperation.Clean) {
                BuildResultListener resultListener = listener;
                listener = delegate(int result) {
                    if (currentWorkspace is workspace) { // a folder dropped on the window can open another one
                        updateBuildIssues(result, previous, started, !automatic);
                        _lastBuiltProject = project.name8;
                        _buildIssueSettings = buildSettings();
                    }
                    if (resultListener)
                        resultListener(result);
                };
            } else {
                BuildResultListener resultListener = listener;
                listener = delegate(int result) {
                    // dub cleans the project's own package: the messages of the others stay
                    import std.algorithm : any, filter, startsWith;
                    import std.array : array;
                    dstring name = project.originalName ~ " "d;
                    showBuildIssues(null, previous.filter!(i => !i.isError
                            && i.targets.any!(t => !t.startsWith(name))).array, false);
                    if (resultListener)
                        resultListener(result);
                };
            }
            BuildResultListener issuesListener = listener;
            listener = delegate(int result) {
                resultShown = true;
                issuesListener(result);
            };
            immutable bool succeeded = _buildSucceeded;
            immutable string lastProject = _lastBuiltProject;
            if (!automatic)
                _lastBuiltProject = null;
            restoreIssues = delegate() {
                if (!resultShown && !automatic && currentWorkspace is workspace) {
                    if (shown.length)
                        showBuildIssues(null, shown, succeeded);
                    else
                        _buildSucceeded = succeeded;
                    _lastBuiltProject = lastProject;
                }
            };
        }

        if (buildOp == BuildOperation.BuildTests) {
            // DUB fails, as the test program ends at once: it's built if DUB has started it. The outermost listener: the others
            // get the result of the build
            import dlangide.builders.testresults : dubTookOption, testsRan;
            BuildResultListener testsListener = listener;
            listener = delegate(int result) {
                string file = builtTests(project).file;
                string log = to!string(_logPanel.compilerLogText);
                if (file)
                    _logPanel.logLine(testsRan(log, result) ? trMsg("MSG_TESTS_RAN") : trMsg("MSG_TESTS_BUILT", "file", file));
                else if (dubTookOption(log))
                    _logPanel.logLine(trMsg("MSG_TESTS_NEED_NEWER_DUB"));
                testsListener(file ? 0 : result ? result : 1);
            };
        }

        Builder op = new Builder(this, project, _logPanel, choice.configuration, choice.type, buildOp, 
            dubExecutable, dubAdditionalParams,
            toolchain,
            arch,
            listener);
        op.ended = delegate() { // also if it was cancelled
            if (restoreIssues)
                restoreIssues();
            _buildChanges.stop();
            if (ended)
                ended(op.exitCode);
        };
        if (automatic) {
            // not the frame's background operation: that disables many actions while it runs, also Find
            op.automatic = true;
            _autoBuilder = op;
            _autoBuilderTimer = setTimer(op.updateInterval);
        } else
            setBackgroundOperation(op);
        return true;
    }

    /// the project `_buildIssues` and `_buildSucceeded` are of; null: there was no build yet, or one runs
    private string _lastBuiltProject;

    /// Automatic build (#784, `IDESettings.autoBuild`): saved files start `_autoBuildTimer`, again with each save; when
    /// it fires, the startup project is built, or it goes on while something is in the way (`autoBuildWaits`)
    private ulong _autoBuildTimer;
    /// the automatic build that runs, null if none, and the timer of its updates
    private Builder _autoBuilder;
    private ulong _autoBuilderTimer;
    /// the build or run the user started meanwhile: it runs when the automatic build has ended. The actions that would
    /// start another one are disabled until then (`buildActionsEnabled`), as while a build runs
    private void delegate() _afterAutoBuild;
    enum AUTO_BUILD_DELAY = 1000;

    /// the text of an editor was saved: requests an automatic build if the file belongs to the workspace's projects
    protected void onTextSaved(DSourceEdit editor) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : canFind;
        if (!_settings.autoBuild || !currentWorkspace || !currentWorkspace.startupProject)
            return;
        string filename = normalizedFileName(editor.content.filename);
        if (!editor.projectSourceFile
                && !currentWorkspace.projects.canFind!(p => isInFolder(filename, normalizedFileName(p.dir))))
            return;
        dropAutoBuildRequest();
        _autoBuildTimer = setTimer(AUTO_BUILD_DELAY);
    }

    /// false while a background operation runs, or a build or run waits for the automatic build
    private bool buildActionsEnabled() {
        return !_currentBackgroundOperation && !_afterAutoBuild;
    }

    private void dropAutoBuildRequest() {
        if (_autoBuildTimer)
            cancelTimer(_autoBuildTimer);
        _autoBuildTimer = 0;
    }

    /// true while a requested automatic build can't start: a build or a program runs (also one not started by the IDE, or
    /// one that has just ended, if its file is still locked), or a debug session restarts
    private bool autoBuildWaits() {
        if (_autoBuilder || _currentBackgroundOperation || isExecutionActive || _restartAfter || _restartProject)
            return true;
        Project project = currentWorkspace ? currentWorkspace.startupProject : null;
        return project && executableInUse(project, project.projectConfiguration.name);
    }

    private void startAutoBuild() {
        if (!_settings.autoBuild || !currentWorkspace)
            return;
        Project project = currentWorkspace.startupProject;
        if (!project)
            return;
        if (project.filename !in _shownSelections)
            _shownSelections[project.filename] = selectedVersions(project);
        startBuild(BuildOperation.Build, project, delegate(int result) {
            // only if dub changed them, in this build or in a failed one before: this updates the Workspace Explorer's tree
            if (!result && _shownSelections.get(project.filename, null) != selectedVersions(project))
                refreshProject(project, false);
        }, true);
    }

    /// the text of dub.selections.json the project's dependencies were read from, by project file (for automatic builds)
    private string[string] _shownSelections;

    /// the text of the project's dub.selections.json, null if it can't be read
    private static string selectedVersions(Project project) {
        import std.path : buildPath;
        return textOfFile(buildPath(project.dir, "dub.selections.json"));
    }

    private static string textOfFile(string filename) {
        import std.file : read;
        try {
            return cast(string)read(filename);
        } catch (Exception e) {
            return null; // it can be missing: a project without dependencies has no dub.selections.json
        }
    }

    private void autoBuildEnded() {
        Builder builder = _autoBuilder;
        _autoBuilder = null;
        builder.removing();
        destroy(builder);
        requestActionsUpdate();
        if (auto next = _afterAutoBuild) {
            _afterAutoBuild = null;
            next();
        }
    }

    /// the workspace is closed: no requested build, and nothing more from a running one
    private void cancelAutoBuild() {
        dropAutoBuildRequest();
        _afterAutoBuild = null;
        _shownSelections = null;
        if (_autoBuilder) {
            _autoBuilder.abandon();
            _buildChanges.stop();
        }
    }

    /// a build ended with the exit code `result`: shows the messages of the compiler log in the Workspace Explorer
    /// (marks of files), the Errors tab and the editors (#27), with those of `previous`, copies of the messages at its start,
    /// that still hold (#810); `started`: the time it started; with `showErrors`, the tab is selected if the build failed with errors
    protected void updateBuildIssues(int result, BuildIssue[] previous, SysTime started, bool showErrors) {
        import std.datetime.systime : Clock;
        import std.file : timeLastModified;
        DubTargets targets;
        BuildIssue[] issues = _logPanel.compilerLogIssues(targets);
        foreach (issue; issues)
            issue.reported = Clock.currTime;
        previous = issuesStillValid(previous, targets, result != 0, started,
                filename => timeLastModified(filename, SysTime.min)); // renamed or removed files: see showBuildIssues
        showBuildIssues(issues, previous, result == 0);
        if (showErrors && result && _buildIssues.countIssues(BuildIssueKind.error))
            _logPanel.getTabs.selectTab(ErrorsWidget.ID);
    }

    /// shows `issues`, new ones from the log, and `kept`, those of the build before, as the last build's messages; both with
    /// the names and lines the files had when the build started
    protected void showBuildIssues(BuildIssue[] issues, BuildIssue[] kept, bool succeeded) {
        import std.algorithm : filter;
        import std.array : array;
        import std.file : exists;
        // first the renames: a file with the old name isn't found any more (#785)
        issues = _buildChanges.withCurrentNames(issues, delegate(string name) => findPrintedFile(name) !is null);
        findBuildIssueFiles(issues);
        // the files of these are known; the printed names can be those of other files now
        foreach (issue; kept)
            issue.printedName = null;
        issues ~= _buildChanges.withCurrentNames(kept).filter!(i => exists(i.filename)).array;
        issues = groupIssuesByFile(issues);
        updateBuildIssueLines(issues);
        setBuildIssues(issues, succeeded);
        updateBuildIssueMarks();
        if (_buildIssues.length)
            errorsPanel();
    }

    /// while a build runs: remembers the text of the file in `ed`, unless it is known already (#785)
    protected void rememberTextForBuild(DSourceEdit ed) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        string filename = normalizedFileName(ed.filename);
        if (_buildChanges.active && !_buildChanges.hasText(filename))
            _buildChanges.rememberText(filename, ed.linesOnDisk());
    }

    /// the lines of `issues`, grouped by file, become those of the files as they are now: they can have been edited and
    /// saved, and closed, while the build ran (#785)
    protected void updateBuildIssueLines(BuildIssue[] issues) {
        import dlangide.tools.d.dcdreferences : sameFile;
        import std.algorithm : chunkBy;
        import std.array : array;
        foreach (group; issues.chunkBy!((a, b) => sameFile(a.filename, b.filename))) {
            BuildIssue[] ofFile = group.array;
            string filename = ofFile[0].filename;
            if (!_buildChanges.hasText(filename)) {
                // not open: the text the compiler read, as far as known; it can be changed before it is opened (#783)
                const(dstring)[] text = linesOfFile(filename);
                foreach (issue; ofFile)
                    if (!issue.lineText.length && issue.line < text.length)
                        issue.lineText = text[issue.line];
                continue;
            }
            DSourceEdit ed = editorOfFile(filename);
            // the editor's text if the file can't be read, as in setBuildIssues
            const(dstring)[] lines = ed ? ed.linesOnDisk() : linesOfFile(filename);
            if (!lines.length)
                continue;
            _buildChanges.updateLines(filename, ofFile, lines);
            if (ed)
                ed.buildEnded(lines);
        }
    }

    /// the workspace's file with the relative name `printedName` of a message at its end, or null
    protected ProjectSourceFile findPrintedFile(string printedName) {
        import std.path : buildNormalizedPath, dirSeparator;
        return _wsPanel.findSourceFileItem(dirSeparator ~ buildNormalizedPath(printedName), false);
    }

    /// a file name in a message can be relative to another folder than the project's (e.g. set with #line in generated
    /// code): if there is no such file, it is looked up in the workspace, by whole path parts ("app.d" isn't "myapp.d")
    protected void findBuildIssueFiles(BuildIssue[] issues) {
        import std.file : exists;
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        string[string] found; // by the name in the message
        foreach (issue; issues) {
            if (issue.printedName !in found) {
                string filename = issue.filename;
                if (!exists(filename) && !isAbsolute(issue.printedName))
                    if (ProjectSourceFile file = findPrintedFile(issue.printedName))
                        filename = normalizedFileName(file.filename);
                found[issue.printedName] = filename;
            }
            issue.filename = found[issue.printedName];
        }
    }

    /// sets the error / warning marks of files in the Workspace Explorer from the last build's messages
    protected void updateBuildIssueMarks() {
        uint[string] marks;
        foreach (issue; _buildIssues)
            marks[issue.filename] = marks.get(issue.filename, 0) | (issue.isError ? FileMark.Error : FileMark.Warning);
        _wsPanel.replaceFileMarks(FileMark.Error | FileMark.Warning, marks);
    }

    /// the messages of the last build, in the order of the Errors tab (#27)
    protected BuildIssue[] _buildIssues;
    /// true if they are those of a successful build
    protected bool _buildSucceeded;
    /// the project, build type, compiler etc. of the build they are from
    private string _buildIssueSettings;
    /// the one opened last: Next/Previous Error go on from it
    protected BuildIssue _currentBuildIssue;
    /// the files' changes while a build runs (#785)
    protected BuildFileChanges _buildChanges;

    /// replaces the last build's messages: in the Errors tab, if it is open, and the editors' marks (#27); `succeeded`:
    /// they are those of a successful build
    protected void setBuildIssues(BuildIssue[] issues, bool succeeded = false) {
        _buildIssues = issues;
        _buildSucceeded = succeeded;
        _currentBuildIssue = null;
        foreach (ed; allOpenedEditors())
            ed.setBuildIssues(buildIssuesOfFile(ed.filename));
        // after the editors: files changed since the build started have other lines
        if (ErrorsWidget panel = cast(ErrorsWidget)_logPanel.getTabs.tabBody(ErrorsWidget.ID))
            panel.setIssues(issues, succeeded);
        requestActionsUpdate(); // Next/Previous Error
    }

    /// the file or folder `oldPath` was renamed to `newPath` (normalized names): the messages of its files follow (#27);
    /// the editors' marks: see editorFileChanged
    protected void buildIssuesMoved(string oldPath, string newPath) {
        import dlangide.ui.renamefolder : isInFolder, movedPath;
        _buildChanges.moved(oldPath, newPath);
        bool changed;
        foreach (issue; _buildIssues) {
            if (!isInFolder(issue.filename, oldPath))
                continue;
            issue.filename = movedPath(issue.filename, oldPath, newPath);
            changed = true;
        }
        if (changed)
            buildIssuesChanged();
    }

    /// the file `filename` was deleted, or replaced by another one: the last build's messages in it go too (#27)
    protected void dropBuildIssues(string filename) {
        import std.algorithm : canFind, filter;
        import std.array : array;
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        _buildChanges.removed(normalizedFileName(filename));
        BuildIssue[] dropped = buildIssuesOfFile(filename);
        if (!dropped.length)
            return;
        _buildIssues = _buildIssues.filter!(i => !dropped.canFind!((a, b) => a is b)(i)).array;
        if (_currentBuildIssue && dropped.canFind!((a, b) => a is b)(_currentBuildIssue))
            _currentBuildIssue = null;
        buildIssuesChanged();
        requestActionsUpdate(); // Next/Previous Error
    }

    /// files of the messages were renamed or deleted: shows them in the Workspace Explorer and the Errors tab, if it is
    /// open
    protected void buildIssuesChanged() {
        updateBuildIssueMarks();
        if (ErrorsWidget panel = cast(ErrorsWidget)_logPanel.getTabs.tabBody(ErrorsWidget.ID)) {
            panel.setIssues(_buildIssues, _buildSucceeded);
            if (_currentBuildIssue)
                panel.selectIssue(_currentBuildIssue);
        }
    }

    /// the last build's messages in the file `filename`
    protected BuildIssue[] buildIssuesOfFile(string filename) {
        import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName;
        import std.algorithm : filter;
        import std.array : array;
        if (!filename.length || !_buildIssues.length)
            return null;
        string key = fileKey(normalizedFileName(filename));
        return _buildIssues.filter!(i => fileKey(i.filename) == key).array;
    }

    /// the Errors tab, created if it isn't open (#27)
    protected ErrorsWidget errorsPanel() {
        TabWidget tabs = _logPanel.getTabs;
        ErrorsWidget panel = cast(ErrorsWidget)tabs.tabBody(ErrorsWidget.ID);
        if (!panel) {
            panel = new ErrorsWidget();
            panel.openIssue = &openBuildIssue;
            tabs.addTab(panel, UIString.fromId("OUTPUT_TAB_ERRORS"c), null, true);
            panel.setIssues(_buildIssues, _buildSucceeded);
        }
        return panel;
    }

    /// View > Errors (#27)
    void showErrors() {
        _logPanel.ensureLogVisible();
        ErrorsWidget panel = errorsPanel();
        _logPanel.getTabs.selectTab(ErrorsWidget.ID);
        panel.setFocus();
    }

    /// opens the file at `issue`, at the line its text is at now (#27)
    protected void openBuildIssue(BuildIssue issue) {
        _currentBuildIssue = issue;
        DSourceEdit ed = editorOfFile(issue.filename);
        openPosition(issue.filename, ed ? ed.buildIssueLine(issue) : issue.line, issue.column,
                issue.columnUnit);
    }

    /// Next Error (`forward`) or Previous Error: opens it and selects its row in the Errors tab, if it is open (#27)
    protected void goToBuildIssue(bool forward) {
        BuildIssue issue = adjacentIssue(_buildIssues, _currentBuildIssue, forward);
        if (!issue)
            return;
        if (ErrorsWidget panel = cast(ErrorsWidget)_logPanel.getTabs.tabBody(ErrorsWidget.ID))
            panel.selectIssue(issue);
        openBuildIssue(issue);
    }

    /// selects the type of the next builds, as the menu and the toolbar show it
    void setBuildType(BuildConfiguration config) {
        if (!currentWorkspace)
            return;
        currentWorkspace.buildConfiguration = config;
        immutable int index = cast(int)buildTypeIndex(config);
        if (_cbBuildConfiguration.selectedItemIndex != index)
            _cbBuildConfiguration.selectedItemIndex = index;
        updateBuildChoices();
    }

    /// selects the compiler of a project: the same as in its settings
    void setToolchain(Project project, string id) {
        if (project.settings.toolchain == id)
            return;
        project.settings.toolchain = id;
        project.settings.save();
        onToolchainChanged(project);
    }

    private void onToolchainChanged(Project project) {
        updateBuildChoices();
        warmUpImportPaths(project); // it has its own druntime and Phobos
    }

    private static struct FoundExecutable {
        bool found;
        MonoTime time;
    }
    /// by the name or path in the settings; the menu asks often, and PATH can have many slow folders
    private FoundExecutable[string] _foundCompilers;

    /// true if the compiler set in Preferences for the toolchain exists; "default" always
    bool toolchainFound(string id) {
        if (id == "default")
            return true;
        string executable = _settings.getToolchainCompilerExecutable(id);
        FoundExecutable* known = executable in _foundCompilers;
        if (!known || MonoTime.currTime - known.time > 10.seconds) {
            _foundCompilers[executable] = FoundExecutable(executableExists(executable), MonoTime.currTime);
            known = executable in _foundCompilers;
        }
        return known.found;
    }

    /// shows the selected compiler, project configuration and build type in the Build menu and, if the toolbar is
    /// hidden, in the status line (#842)
    private void updateBuildChoices() {
        if (!mainMenuItems || !_statusLine)
            return; // the window is being created
        Project project = currentWorkspace ? currentWorkspace.startupProject : null;
        dstring toolchain, configuration, type;
        if (project) {
            toolchain = toolchainLabel(project.settings.toolchain);
            configuration = project.projectConfiguration.name.toUTF32;
            type = buildType(currentWorkspace.buildConfiguration).label;
        }
        showChoiceInMenu(mainMenuItems, IDEActions.ProjectSetToolchain, "MENU_PROJECT_TOOLCHAIN", toolchain);
        showChoiceInMenu(mainMenuItems, IDEActions.ProjectSetConfiguration, "MENU_PROJECT_CONFIGURATION", configuration);
        showChoiceInMenu(mainMenuItems, IDEActions.BuildSetConfiguration, "MENU_BUILD_CONFIGURATION", type);
        if (!_buildChoicesPanel) {
            _buildChoicesPanel = new StatusLineTextPanel("BUILD_CHOICES");
            _statusLine.insertChild(_buildChoicesPanel, _statusLine.childCount - 1); // before the caret's position
        }
        _buildChoicesPanel.visibility = project && !_settings.showToolbar ? Visibility.Visible : Visibility.Gone;
        if (project)
            _buildChoicesPanel.text = " "d ~ project.settings.toolchain.toUTF32 ~ " | "d ~ configuration ~ " | "d
                ~ buildType(currentWorkspace.buildConfiguration).dubName.toUTF32 ~ " "d;
    }
    private StatusLineTextPanel _buildChoicesPanel;

    void updateProjectConfigurations() {
        scope(exit) updateBuildChoices();
        if (currentWorkspace && currentWorkspace.startupProject) {
            if (_projectConfigurationCombo) {
                _projectConfigurationCombo.enabled = true;
                _projectConfigurationCombo.itemClick.clear();
                StringListValue[] items;
                foreach (name; projectConfigurationComboItems(currentWorkspace.startupProject.configurationNames))
                    items ~= StringListValue(0, name);
                // in place: with dstring[] the data of a list that is open would be destroyed (an agent can change them, #807)
                _projectConfigurationCombo.items = items;
                _projectConfigurationCombo.selectedItemIndex = currentWorkspace.startupProject.projectConfigurationIndex;
                _projectConfigurationCombo.itemClick = delegate(Widget source, int index) {
                    if (currentWorkspace) {
                        currentWorkspace.setStartupProjectConfiguration(_projectConfigurationCombo.selectedItem.to!string);
                        updateBuildChoices();
                    }
                    return true;
                };
            }
            if (_projectConfigurationMenuItem) {
                string[] names;
                foreach (config; currentWorkspace.startupProject.configurations)
                    names ~= config.name;
                fillProjectConfigurationMenu(_projectConfigurationMenuItem, names);
            }
        } else {
            if (_projectConfigurationCombo) {
                _projectConfigurationCombo.itemClick.clear();
                _projectConfigurationCombo.enabled = false;
                _projectConfigurationCombo.items = ["default"d];
            }
            if (_projectConfigurationMenuItem) // as the combo box: "default", disabled (#686)
                fillProjectConfigurationMenu(_projectConfigurationMenuItem, null);
        }
    }

    /// handle files dropped to application window
    void onFilesDropped(string[] filenames) {
        //Log.d("onFilesDropped(", filenames, ")");
        import std.file : exists, isDir;
        bool first = true;
        for (int i = 0; i < filenames.length; i++) {
            // a dropped folder opens its workspace or DUB project (#505)
            if (exists(filenames[i]) && isDir(filenames[i])) {
                openFileOrWorkspace(filenames[i]);
                continue;
            }
            openSourceFile(filenames[i], null, first);
            first = false;
        }
    }

    private @property bool isFullscreen() {
        return window && window.windowState == WindowState.fullscreen;
    }

    /// maximized or normal: the state to return to, also if the window manager made the window full screen
    private WindowState _beforeFullscreen = WindowState.normal;
    private HeldShortcut _fullscreenKey;

    private bool onWindowStateChanged(Window w, WindowState state, Rect rect) {
        if (state == WindowState.maximized || state == WindowState.normal)
            _beforeFullscreen = state;
        return false;
    }

    /// View > Full screen (#326)
    private void toggleFullscreen() {
        if (isFullscreen) {
            immutable WindowState before = _beforeFullscreen;
            // the X11 backend leaves full screen only for the normal state
            static if (BACKEND_X11)
                window.setWindowState(WindowState.normal);
            window.setWindowState(before);
        } else {
            window.setWindowState(WindowState.fullscreen);
        }
        requestActionsUpdate();
    }

    void restoreUIStateOnStartup() {
        window.restoreWindowState(_settings.uiState);
    }

    /// settings keys (in uiState) for the sizes of the Workspace Explorer and Output panels,
    /// in percent of the dock host width / height (#467)
    enum DOCK_LEFT_PERCENT = "dockLeftPercent";
    /// ditto
    enum DOCK_BOTTOM_PERCENT = "dockBottomPercent";
    /// ditto: the Outline panel (#266)
    enum DOCK_RIGHT_PERCENT = "dockRightPercent";

    /// the dock host's layout order while not debugging: the log panel spans under the editors and the Outline panel;
    /// laid out before the right dock area, its width isn't added to the Outline panel's (the window would need room
    /// for both, #266)
    enum DockAlignment[4] DEVELOP_DOCK_LAYOUT = [DockAlignment.Top, DockAlignment.Left, DockAlignment.Bottom,
        DockAlignment.Right];

    /// restore sizes of docked panels saved by saveDockSizes(); called from createBody(), before the window is shown
    protected void restoreDockSizes() {
        Setting state = _settings.uiState;
        int left = cast(int)state.getInteger(DOCK_LEFT_PERCENT, 0);
        int bottom = cast(int)state.getInteger(DOCK_BOTTOM_PERCENT, 0);
        int right = cast(int)state.getInteger(DOCK_RIGHT_PERCENT, 0);
        // DockHost clamps the value to its allowed range
        if (left > 0)
            _dockHost.setInitialSpace(DockAlignment.Left, left);
        if (bottom > 0)
            _dockHost.setInitialSpace(DockAlignment.Bottom, bottom);
        if (right > 0)
            _dockHost.setInitialSpace(DockAlignment.Right, right);
    }

    /// save current sizes of the left, bottom and right dock areas, in percent, so that they fit after window size or DPI changes;
    /// the saved size of an empty (hidden) area is not changed
    protected void saveDockSizes() {
        // DockHost's own percentage gives the same size again in setInitialSpace(); the gap between the dock host and
        // the editor tabs measured before also contained the resizer, so the saved size grew at every restart (#542)
        Setting state = _settings.uiState;
        int left = _dockHost.dockSpacePercent(DockAlignment.Left);
        int bottom = _dockHost.dockSpacePercent(DockAlignment.Bottom);
        int right = _dockHost.dockSpacePercent(DockAlignment.Right);
        if (left > 0)
            state.setInteger(DOCK_LEFT_PERCENT, left);
        if (bottom > 0)
            state.setInteger(DOCK_BOTTOM_PERCENT, bottom);
        // the Outline panel's size: not while the debugger's Stack panel is docked on the right too
        if (right > 0 && !_dockHost.childById("stack"))
            state.setInteger(DOCK_RIGHT_PERCENT, right);
    }

    private McpSession _mcpSession;
    private McpStatusPanel _mcpStatus;

    void mcpStateChanged(string client, string tool, bool busy) {
        if (_mcpStatus)
            _mcpStatus.setState(client, tool, busy);
    }

    private ulong _mcpCloseTimer;
    /// `--mcp-allow`: the most an agent can do, also if the preferences allow more
    McpAccess mcpMostAllowed = McpAccess.max;
    /// lower than that if the user has chosen it in the preferences, and it couldn't be saved
    private McpAccess _mcpNotSaved = McpAccess.max;
    /// the preferences of this IDE, and with `--settings-dir` also the user's own ones
    private McpAllowFile[] _mcpAllowFiles;
    private ulong _mcpAllowTimer;

    /// the address of the command line for AI agents, whatever the preferences say; port 0 if there is none
    McpAddress mcpFixedAddress;
    /// the port where agents can connect now, 0 if they can't
    private ushort _mcpPort;
    /// the preference as another IDE may have changed it
    private McpHttpFile _mcpHttpFile;
    /// the user has chosen the preference here, but it couldn't be saved
    private bool _mcpHttpNotSaved;

    /// the port where agents should be able to connect, 0: they shouldn't
    @property ushort mcpWantedPort() {
        return startedByAgent ? 0 : mcpFixedAddress.port ? mcpFixedAddress.port : _settings.mcpPort;
    }

    /// not in the folder of --settings-dir, which others may be able to read
    private static @property string mcpTokenFile() {
        return buildNormalizedPath(appDataPath(".dlangide"), TOKEN_FILE);
    }

    /// serves an AI agent on the program's stdin and stdout (#807)
    void startMcpServer(McpStreams streams) {
        startMcpServer(new McpStdioSession(streams, this, window, to!string(DLANGIDE_VERSION)), null);
        _logPanel.logLine(trMsg("MSG_MCP_STARTED"));
    }

    /// starts or stops serving AI agents over HTTP, as the command line and the preferences say
    void updateMcpServer() {
        immutable ushort port = mcpWantedPort;
        if (startedByAgent || port == _mcpPort)
            return;
        if (_mcpPort)
            stopMcpServer();
        if (port)
            startMcpServer(port);
    }

    /// the saved preferences; `known`: those of this window
    private McpHttpFile savedMcpHttp(Setting known) {
        Setting mcp = known.objectByPath("mcp", true);
        return McpHttpFile(_settings.filename, mcp.getBoolean("http", false), mcp.getInteger("port", DEFAULT_MCP_PORT));
    }

    private static void setMcpHttp(Setting settings, ref McpHttpFile file) {
        settings.objectByPath("mcp", true).setBoolean("http", file.on);
        settings.objectByPath("mcp", true).setInteger("port", file.port);
    }

    /// the user has switched them off in another window: that counts for all that use the preferences
    private bool switchedOffElsewhere() {
        if (_mcpHttpNotSaved && _mcpPort && _mcpHttpFile.on && _mcpHttpFile.port == _mcpPort)
            _mcpHttpNotSaved = false; // it was, with another change
        return _mcpPort && !mcpFixedAddress.port && !_mcpHttpNotSaved && !_mcpHttpFile.on;
    }

    /// the log panel says where agents can connect, or why they can't
    private void startMcpServer(ushort port) {
        import std.socket : SocketException;
        string file = mcpTokenFile;
        immutable address = mcpFixedAddress.port ? mcpFixedAddress : McpAddress("localhost", port);
        try {
            accessToken(file);
            startMcpServer(new McpHttpSession(address, () => currentToken(file), this, window, to!string(DLANGIDE_VERSION)), address.url);
        } catch (SocketException e) {
            Log.e("MCP: ", address.toString, " can't be used: ", e.msg);
            _logPanel.logLine(trMsg("MSG_MCP_ADDRESS_NOT_USABLE", "address", address.toString));
            return;
        } catch (Exception e) { // e.g. the settings folder can't be written
            if (_mcpSession)
                stopMcpServer(); // never open without saying so
            Log.e("MCP: no access token: ", e.msg);
            _logPanel.logLine(trMsg("MSG_MCP_NO_TOKEN", "error", validText(e.msg)));
            return;
        }
        _mcpPort = port;
        _mcpHttpFile = savedMcpHttp(_settings.setting);
        Log.i("MCP: ", address.toString);
        _logPanel.logLine(trMsg(address.isLocal ? "MSG_MCP_HTTP_STARTED" : "MSG_MCP_NETWORK_STARTED", "address", address.url, "file", file));
        if (!address.isLocal)
            _logPanel.logLine(trMsg("MSG_MCP_NETWORK_WARNING"));
    }

    /// `address`: see McpStatusPanel
    private void startMcpServer(McpSession session, string address) {
        _mcpAllowFiles = [McpAllowFile(_settings.filename, mcpAllowValue(_settings.setting))];
        string own = buildNormalizedPath(appDataPath(".dlangide"), "settings.json");
        if (own != _settings.filename)
            _mcpAllowFiles ~= McpAllowFile(own);
        _mcpSession = session;
        _mcpSession.start();
        _mcpAllowTimer = setTimer(2000);
        if (!_mcpStatus) {
            _mcpStatus = new McpStatusPanel();
            _statusLine.insertChild(_mcpStatus, _statusLine.childCount - 1); // before the caret's position
        }
        _mcpStatus.address = address;
        _mcpStatus.setState(null, null, false);
        _mcpStatus.visibility = Visibility.Visible;
    }

    /// running calls of agents are cancelled. A debug session goes on: the user sees it and can end it
    private void stopMcpServer() {
        if (_mcpAllowTimer)
            cancelTimer(_mcpAllowTimer);
        _mcpAllowTimer = 0;
        _mcpSession.stop();
        _mcpSession = null;
        _mcpPort = 0;
        if (_mcpStatus)
            _mcpStatus.visibility = Visibility.Gone;
        Log.i("MCP: stopped");
        _logPanel.logLine(trMsg("MSG_MCP_HTTP_STOPPED"));
    }

    /// the lowest one of the preferences and `--mcp-allow`: the options may come from a file that the agent can write. The
    /// preferences are read from their files, as the user can change them in another IDE
    @property McpAccess mcpAllowed() {
        import std.algorithm.comparison : min;
        McpAccess res = min(mcpMostAllowed, _mcpNotSaved);
        foreach (ref file; _mcpAllowFiles)
            res = min(res, file.access);
        return res;
    }

    @property Workspace mcpWorkspace() { return currentWorkspace; }

    @property DCDInterface mcpDcd() { return dcdInterface; }

    /// The folders of the projects and libraries that the user opened (#886). Also without agents: when they can connect later, an
    /// agent can have changed the projects already
    private KnownFolders _knownFolders;

    /// `project`: one that the user has added; null: all of the workspace
    private void addKnownFolders(Project project) {
        import std.algorithm : canFind, map;
        import std.array : array;
        import std.path : dirName;
        if (!currentWorkspace)
            return;
        Project[] projects;
        void addProject(Project p) {
            if (projects.canFind!(other => other is p))
                return;
            projects ~= p;
            foreach (other; p.dependencies ~ p.subPackages)
                addProject(other);
        }
        if (project)
            addProject(project);
        else
            projects = currentWorkspace.projects;
        string[] files, importPaths;
        workspaceSourceFiles(null, files, importPaths, projects, false); // allKnownFolders() adds the compilers'
        _knownFolders.add(projects.map!(p => p.dir).array ~ importPaths);
        foreach (p; projects)
            _knownFolders.add(pathDependencyFolders(p.packageFile));
        // links in the source folders can lead to other folders and files
        bool[string] seen;
        foreach (file; files) {
            seen[file.dirName] = true;
            if (isLink(file))
                _knownFolders.add([file]);
        }
        _knownFolders.add(seen.keys);
    }

    private static bool isLink(string file) {
        import std.file : FileException, isSymlink;
        try {
            return isSymlink(file);
        } catch (FileException e) {
            return false; // it was deleted just now
        }
    }

    /// also with the folders of DUB's packages and of the compilers: the user can have installed others since then
    private KnownFolders allKnownFolders() {
        KnownFolders res = _knownFolders;
        auto finder = new DubPackageFinder;
        scope(exit) destroy(finder);
        res.add(finder.packageDirs);
        foreach (project; currentWorkspace.projects)
            res.add(project.builderSourcePaths(_settings));
        return res;
    }

    private ImportCommands _importCommands;

    /// Organize imports, Add missing import, Sort imports (#902)
    protected ImportCommands importCommands() {
        if (!_importCommands)
            _importCommands = new ImportCommands((string tabId) {
                DSourceEdit ed = cast(DSourceEdit)_tabs.tabBody(tabId);
                return ed is currentEditor ? ed : null;
            }, &importSources, () => dcdInterface);
        return _importCommands;
    }

    /// where the module for a name in `ed` is searched
    private ImportSources importSources(DSourceEdit ed) {
        import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName, sameFile;
        import std.algorithm : canFind;
        ImportSources res;
        string file = normalizedFileName(ed.filename);
        KnownFolders all = {isUnlimited: true}; // the limits are for AI agents
        if (Project[] projects = currentWorkspace ? projectsToEdit(file, mcpEditableProjects(), all) : null) {
            McpSources sources = mcpSourcesOf(projects, all);
            res = ImportSources(sources.files, sources.importPaths, sources.libraryFiles);
        } else {
            res.importPaths = ed.importPaths(_settings);
            if (!res.importPaths.length && currentWorkspace && currentWorkspace.startupProject)
                res.importPaths = currentWorkspace.startupProject.builderSourcePaths(_settings);
            if (!res.importPaths.length)
                res.importPaths = compilerImportPathsCache.getImportPathsFor("default");
        }
        if (!res.files.canFind!(f => sameFile(f, file)))
            res.files ~= file;
        foreach (other; allOpenedEditors())
            if (other.isDSourceFile && (other is ed || other.content.modified))
                res.texts[fileKey(normalizedFileName(other.filename))] = std.utf.toUTF8(other.text);
        return res;
    }

    McpSources mcpSources() {
        return mcpSourcesOf(currentWorkspace.projects);
    }

    string mcpEditableFile(string file, out McpSources sources, out string error) {
        import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
        import dlangide.tools.realpath : realPath;
        import std.algorithm : canFind;
        import std.file : isFile;
        import std.path : absolutePath, baseName;
        if (!currentWorkspace) {
            error = "No workspace is open";
            return null;
        }
        file = normalizedFileName(absolutePath(file, normalizedFileName(currentWorkspace.dir)));
        string real_ = realPath(file);
        if (!real_ || !isFile(file)) {
            error = "There is no file " ~ file;
            return null;
        }
        Project[] projects = projectsToEdit(file, mcpEditableProjects(), allKnownFolders());
        if (!projects.length) {
            error = "Not changed: not a D source file in the folder of a project of the workspace: " ~ file;
            return null;
        }
        sources = mcpSourcesOf(projects);
        if (sources.files.canFind!(f => sameFile(f, file)))
            return file;
        // the name that the IDE uses, if the agent followed a symbolic link and that one doesn't
        foreach (f; sources.files)
            if (sameFile(f.baseName, real_.baseName) || sameFile(f.baseName, file.baseName))
                if (string other = realPath(f))
                    if (sameFile(other, real_))
                        return f;
        sources.files ~= file; // a new one, maybe
        return file;
    }

    /// a project whose files the agent may change; paths without symbolic links
    private static struct EditableProject {
        Project project;
        string dir;
        string[] sourceFolders;
        bool delegate(string) isFragment;
        /// dub.json can name files one by one, too
        string[] namedFiles;
    }

    /// libraries are only read, also those that DUB keeps in the project's folder
    private EditableProject[] mcpEditableProjects() {
        import dlangide.tools.realpath : realPath;
        EditableProject[] res;
        foreach (project; currentWorkspace ? currentWorkspace.projects : null) {
            EditableProject p = {project: project, dir: project.isDependency ? null : realPath(project.dir)};
            if (!p.dir)
                continue;
            foreach (folder; project.currentSourcePaths(p.isFragment))
                if (string real_ = realPath(folder))
                    p.sourceFolders ~= real_;
            string[] folders, named;
            project.allSources(folders, named);
            foreach (name; named)
                if (string real_ = realPath(name))
                    p.namedFiles ~= real_;
            res ~= p;
        }
        return res;
    }

    /// the projects with a D file that the agent may change; none if it may not
    private static Project[] projectsToEdit(string file, EditableProject[] projects, const KnownFolders known) {
        import dlangide.tools.d.dcdreferences : sameFile;
        import dlangide.tools.realpath : realPath;
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any;
        import std.path : buildPath, dirName;
        string real_ = realPath(file);
        if (!real_ || !(file.endsWith(".d") || file.endsWith(".di")) || !known.contains(real_.dirName))
            return null;
        Project[] res;
        foreach (ref p; projects) {
            if (!isInFolder(real_, p.dir) || isInFolder(real_, buildPath(p.dir, ".dub")) || isInFolder(real_, buildPath(p.dir, ".git")))
                continue;
            if (p.sourceFolders.any!(folder => isInFolder(real_, folder)) ? !p.isFragment(file)
                    : p.namedFiles.any!(name => sameFile(name, real_)))
                res ~= p.project;
        }
        return res;
    }

    ModuleRename mcpRenameModule(string path, string newName) {
        import dlangide.tools.d.dcdreferences : fileKey, LineIndex, normalizedFileName, sameFile, withoutByteOrderMark;
        import dlangide.tools.realpath : realPath;
        import dlangide.ui.renamefile : FileRename;
        import dlangide.ui.renamefolder : caseMismatch, FolderRename, innermostSourcePath, isInFolder, movableName, movedPath;
        import dlangide.ui.renamescope : projectsRelatedTo;
        import std.algorithm : any, filter, map;
        import std.array : array, join;
        import std.file : exists, isDir;
        import std.path : absolutePath, buildPath, dirName, relativePath;
        import std.utf : toUTF8;
        ModuleRename res;
        ModuleRename failed(string error) {
            res.error = error;
            return res;
        }
        if (!currentWorkspace)
            return failed("No workspace is open");
        path = normalizedFileName(absolutePath(path, normalizedFileName(currentWorkspace.dir)));
        if (!exists(path))
            return failed("There is no file or folder " ~ path);
        if (isLink(path))
            return failed("Not changed: this is a symbolic link: " ~ path);
        immutable bool folder = isDir(path);
        // as dub.json names them now: the agent can have added one
        string[] sourcePaths;
        bool delegate(string) isFragment;
        foreach (p; currentWorkspace.projects)
            sourcePaths ~= p.currentSourcePaths(isFragment);
        string sourcePath = innermostSourcePath(path, sourcePaths);
        // as the names are on disk: modules are compared with upper and lower case, also where the file system ignores it
        if (sourcePath) {
            path = buildPath(sourcePath, relativePath(path, sourcePath));
            for (string other; (other = caseMismatch(sourcePath, path)).length && other.length <= path.length;)
                path = other ~ path[other.length .. $];
        }
        res.oldName = movableName(path, folder, sourcePaths);
        if (!res.oldName)
            return failed("Not changed: not a module or package in a source folder of a project of the workspace: " ~ path
                ~ ". For a package.d give its folder");
        EditableProject[] projects = mcpEditableProjects();
        KnownFolders known = allKnownFolders();
        // the project with this place: `inside` has no symbolic links and is in a folder that exists
        // in a project in another one: the one with the innermost source folder
        string realSource = sourcePath ? realPath(sourcePath) : null;
        Project projectOf(string inside) {
            Project found;
            if (inside)
                foreach (ref p; projects)
                    if (known.contains(folder ? inside : inside.dirName) && p.sourceFolders.any!(s => isInFolder(inside, s))
                            && isInFolder(inside, p.dir) && !isInFolder(inside, buildPath(p.dir, ".dub")) && !isInFolder(inside, buildPath(p.dir, ".git")))
                        if (!found || p.sourceFolders.any!(s => sameFile(s, realSource)))
                            found = p.project;
            return found;
        }
        Project project = projectOf(realPath(path));
        if (!project || (!folder && !projectsToEdit(path, projects, known).length))
            return failed("Not changed: not in the folder of a project of the workspace: " ~ path);
        if (res.oldName == newName)
            return failed("It has this name already");
        if (dstring message = cannotMove(res.oldName, path, sourcePath, sourcePaths, folder, newName, res.newPath))
            return failed(toUTF8(message));
        string parent = res.newPath.dirName;
        while (!exists(parent) && parent.dirName != parent)
            parent = parent.dirName;
        string realParent = realPath(parent);
        if (!realParent || !projectOf(folder ? realParent : buildPath(realParent, "x")))
            return failed("Not changed: the new place isn't in the folder of a project of the workspace: " ~ res.newPath);
        if (folder && hasStringImports(path))
            return failed(toUTF8(trMsg("RENAME_FOLDER_STRING_IMPORTS", "name", toUTF32(path.baseName))));
        if (string unsaved = mcpUnsavedSource())
            return failed("Not changed: a D file has unsaved changes in DlangIDE. The user has to save it first: " ~ unsaved);
        if (DSourceEdit unsaved = unsavedForRename(path))
            return failed("Not changed: a file has unsaved changes in DlangIDE. The user has to save it first: " ~ unsaved.filename);

        Project[] relatedProjects = projectsRelatedTo(project, currentWorkspace.projects);
        McpSources sources = mcpSourcesOf(relatedProjects, known);
        // a link to a moved file would lead nowhere, and its text would be changed twice
        string real_ = realPath(path);
        foreach (f; sources.files) {
            string target = realPath(f);
            if (target && (isInFolder(f, path) ? !sameFile(target, movedPath(f, path, real_)) : isInFolder(target, real_)))
                return failed("Not changed: there is a symbolic link in the sources. Remove it first: " ~ f);
        }
        bool[string] related;
        foreach (f; sources.files)
            related[fileKey(f)] = true;
        FileRename rename = folder ? newFolderRename(project, path, res.newPath) : newFileRename(project, path, res.newPath);
        if (relatedProjects.length < currentWorkspace.projects.length)
            rename.otherFiles = mcpSourcesOf(currentWorkspace.projects, known).files.filter!(f => fileKey(f) !in related).array;
        string[] ownSourcePaths = project.currentSourcePaths(isFragment);
        rename.moveAs(newName, sourcePath, sourcePaths);
        rename.editorOf = delegate(string fileName) { return cast(DSourceEdit)null; }; // nothing is unsaved: the files as they are
        rename.onError = (dstring message) { res.error = toUTF8(message); };
        rename.onQuestion = (dstring[] notes) { res.problems = notes.map!(n => toUTF8(n)).array; };
        if (auto folderRename = cast(FolderRename)rename)
            folderRename.startFolder(ownSourcePaths, sourcePaths, currentWorkspace.projects.map!(p => p.filename).array,
                sources.files);
        else
            rename.start(ownSourcePaths, project.filename, sources.files);
        if (res.error)
            return res;
        if (sources.skippedFolders.length)
            res.problems ~= "These folders weren't searched, since they were added after the workspace was opened. The user has to open it again"
                ~ " first: " ~ sources.skippedFolders.join(", ");
        string[] files;
        foreach (c; rename.changes) {
            files ~= c.fileName;
            auto lines = LineIndex(withoutByteOrderMark(c.text));
            foreach (e; c.edits) {
                ModulePlace place = {file: c.fileName};
                lines.position(e.offset, place.line, place.column);
                place.text = lines.lineText(place.line);
                res.places ~= place;
            }
        }
        string[] others = files.filter!(f => !projectsToEdit(f, projects, known).length).array;
        if (others.length)
            return failed("Not changed: " ~ res.oldName ~ " is also used in files that can't be changed: " ~ others.join(", "));
        res.oldPath = path;
        res.apply = () {
            if (string error = mcpCannotChange())
                return error;
            return rename.renameAtOnce(editorsIn(path), (names, change) => changeAllFiles(names, change));
        };
        return res;
    }

    @property FormatDefaults mcpFormatDefaults() {
        return FormatDefaults(_settings.tabSize, _settings.useSpacesForTabs);
    }

    string mcpUnsavedSource() {
        DSourceEdit editor = unsavedDSourceEditor();
        return editor ? editor.filename : null;
    }

    string[] mcpEditableFiles(string[] files) {
        import std.algorithm : filter;
        import std.array : array;
        if (!currentWorkspace)
            return null;
        EditableProject[] projects = mcpEditableProjects(); // once: it reads the projects' settings and many folders
        KnownFolders known = allKnownFolders();
        return files.filter!(f => projectsToEdit(f, projects, known).length > 0).array;
    }

    string mcpChangeFile(string file, scope string delegate(string text) change) {
        return mcpChangeFiles([file], (string name, string text, out string error) => change(text));
    }

    string mcpChangeFiles(string[] files, scope string delegate(string file, string text, out string error) change) {
        if (string error = mcpCannotChange())
            return error;
        return changeAllFiles(files, change);
    }

    /// ditto, without checking if the IDE is busy
    private string changeAllFiles(string[] files, scope string delegate(string file, string text, out string error) change) {
        import dlangide.tools.d.dcdreferences : sameFile, withoutByteOrderMark;
        import dlangide.tools.realpath : realPath;
        import dlangui.core.files : writeFileSafely;
        import dlangui.core.filewatch : FileState;
        import std.algorithm : any;
        import std.array : join;
        import std.file : read;
        import std.utf : validate;
        static struct Change {
            string file;
            string oldContent;
            string newContent;
            DSourceEdit[] editors;
        }
        static bool write(string file, string content) {
            FileState written;
            return writeFileSafely(file, cast(const(ubyte)[])content, written);
        }
        static bool isContent(string file, string content) {
            try {
                return cast(string)read(file) == content;
            } catch (Exception e) {
                return false; // it is written again then
            }
        }
        Change[] changes;
        foreach (file; files) {
            Change c = {file: file};
            // also by another name, if there are symbolic links
            string real_ = realPath(file);
            foreach (ed; allOpenedEditors())
                if (ed.filename.length)
                    if (string other = realPath(ed.filename))
                        if (real_ && sameFile(other, real_))
                            c.editors ~= ed;
            if (c.editors.any!(ed => ed.content.modified))
                return "Not changed: the file has unsaved changes in DlangIDE. The user has to save it first: " ~ file;
            try {
                c.oldContent = cast(string)read(file);
                validate(c.oldContent);
            } catch (Exception e) {
                return "Not changed: the file can't be read as UTF-8: " ~ file ~ ": " ~ e.msg;
            }
            string text = withoutByteOrderMark(c.oldContent);
            string error;
            string changed = change(file, text, error);
            if (error)
                return "Not changed: " ~ file ~ ": " ~ error;
            if (!changed)
                continue;
            c.newContent = c.oldContent[0 .. $ - text.length] ~ changed;
            changes ~= c;
        }
        string error;
        foreach (i, ref c; changes) {
            if (write(c.file, c.newContent))
                continue;
            string[] left; // all or none
            foreach (ref done; changes[0 .. i])
                if (!write(done.file, done.oldContent))
                    left ~= done.file;
            // a linked file, for example, is written in place: it can be cut off now
            if (!isContent(c.file, c.oldContent) && !write(c.file, c.oldContent))
                left ~= c.file;
            error = left.length ? "The file can't be written: " ~ c.file ~ ". These were changed, and can't be changed back: " ~ left.join(", ")
                : "Not changed: the file can't be written: " ~ c.file;
            break;
        }
        foreach (ref c; changes)
            foreach (ed; c.editors) { // one step for Undo
                ed.reloadChangedFile();
                ed.checkExternalChange(); // removes a message about an older change
            }
        return error;
    }

    /// what `mcpSources` says, only for some projects
    private McpSources mcpSourcesOf(Project[] projects) {
        return mcpSourcesOf(projects, allKnownFolders());
    }

    /// ditto; `known`: from `allKnownFolders`, which reads many folders
    private McpSources mcpSourcesOf(Project[] projects, KnownFolders known) {
        import dlangide.tools.d.dcdinterface : sourceFilesUnder;
        import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName;
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any, canFind, filter, map, sort;
        import std.array : array;
        import std.file : exists;
        import std.path : dirName;
        McpSources res;
        workspaceSourceFiles(null, res.files, res.importPaths, projects);
        res.known = known;
        bool[string] checked; // the folders of the files
        string[] skipped;
        bool isKnown(string folder) {
            if (auto found = folder in checked)
                return *found;
            immutable bool known = res.known.contains(folder);
            if (!known && exists(folder))
                skipped ~= normalizedFileName(folder);
            return checked[folder] = known;
        }
        res.files = res.files.filter!(f => exists(f) && isKnown(f.dirName)).array;
        res.importPaths = res.importPaths.filter!isKnown.array;
        // the projects' trees don't have the files just written by the agent yet, those of libraries not at all
        bool[string] seen;
        foreach (f; res.files)
            seen[fileKey(f)] = true;
        foreach (project; projects) {
            bool delegate(string) isFragment;
            // as dub.json names them now: the agent can have added one (#884)
            foreach (dir; project.currentSourcePaths(isFragment)) {
                if (!isKnown(dir))
                    continue;
                if (!res.importPaths.canFind(dir))
                    res.importPaths ~= dir;
                foreach (f; sourceFilesUnder(dir)) {
                    string name = normalizedFileName(f);
                    if (fileKey(name) in seen || isFragment(name))
                        continue;
                    seen[fileKey(name)] = true;
                    res.files ~= name;
                }
            }
        }
        // files that dub.json names one by one aren't found by the source folders, e.g. those of arsd-official
        string[] fileFolders;
        void addNamedFiles(Project p, ref string[] list) {
            string[] folders, files;
            p.allSources(folders, files);
            foreach (f; files) {
                string name = normalizedFileName(f);
                if (fileKey(name) in seen || !isKnown(f.dirName))
                    continue;
                seen[fileKey(name)] = true;
                list ~= name;
                if (!fileFolders.canFind(f.dirName))
                    fileFolders ~= f.dirName;
            }
        }
        foreach (project; projects)
            if (!project.isDependency)
                addNamedFiles(project, res.files);
        foreach (project; projects)
            foreach (dependency; project.dependencies)
                addNamedFiles(dependency, res.libraryFiles);
        res.folders = res.importPaths ~ projects.map!(p => p.dir).filter!isKnown.array ~ fileFolders;
        foreach (folder; skipped.sort) // one that holds others comes before them
            if (!res.skippedFolders.any!(other => isInFolder(folder, other)))
                res.skippedFolders ~= folder;
        return res;
    }

    /// a build requested by the agent
    private static struct McpBuild {
        McpCall call;
        string projectName;
        bool rebuild;
        /// it runs the tests, at most `seconds` with their build
        bool test;
        int seconds;
        BuildOptions options;
        MonoTime end;
        /// why it was stopped, null if it wasn't
        string stopped;
        /// it only looks for errors: in `files`, or in the whole project if that is null
        bool check;
        string[] files;
        bool withTests;
        /// it debugs the project's program when it is built
        bool debugs;
        DebugRequest debugged;
    }
    /// in their order; `_mcpBuilder` builds the first one if it isn't null
    private McpBuild[] _mcpBuilds;
    private BackgroundOperationWatcher _mcpBuilder;
    private ulong _mcpBuildTimer;
    private string _mcpProgress;

    void mcpBuild(McpCall call, string projectName, bool rebuild, BuildOptions options) {
        addMcpBuild(McpBuild(call, projectName, rebuild, false, 0, options));
    }

    void mcpTest(McpCall call, string projectName, int seconds, BuildOptions options) {
        addMcpBuild(McpBuild(call, projectName, false, true, seconds, options));
    }

    void mcpCheck(McpCall call, string projectName, string[] files, bool tests, BuildOptions options) {
        auto build = McpBuild(call, projectName, false, false, 0, options);
        build.check = true;
        build.files = files;
        build.withTests = tests;
        addMcpBuild(build);
    }

    void mcpDebugStart(McpCall call, DebugRequest request) {
        auto build = McpBuild(call, request.project, false, false, 0, request.options);
        build.debugs = true;
        build.debugged = request;
        addMcpBuild(build);
    }

    /// the last debug session that the agent has started, also after its end; null: there was none
    private AgentDebugSession _agentDebug;
    private ulong _agentDebugTimer;
    /// the program of `_agentDebug`; a build waits until this time for its end
    private string _agentProgram;
    private MonoTime _agentProgramFree;

    /// answers the calls that wait for the debugged program; false if there are none
    private bool updateAgentDebug() {
        import core.time : MonoTime;
        _agentDebug.update(MonoTime.currTime);
        return _agentDebug.isWaiting;
    }

    private void waitForAgentDebug(McpCall call, int seconds, bool first) {
        _agentDebug.wait(call, seconds, first);
        startAgentDebugTimer();
    }

    private void startAgentDebugTimer() {
        if (!_agentDebugTimer)
            _agentDebugTimer = setTimer(50);
    }

    /// for an agent that has to wait for the session in `_agentDebug`
    private @property string agentDebugsText() {
        return startedByAgent ? "Your last debug session still runs. End it first: debug_control with the action stop."
            : "A debug session that an agent has started still runs. If it is yours, end it first: debug_control with the action stop."
            ~ " It can belong to another agent: then ask the user.";
    }

    /// why no debug session can be started now, null if it can
    private string mcpCannotDebug() {
        if (_agentDebug && !_agentDebug.ended)
            return "Not started: " ~ agentDebugsText;
        if (isExecutionActive)
            return "Not started: the user runs or debugs a program in DlangIDE. It has to end first.";
        if (!_settings.debuggerExecutable.length || !toolPath(_settings.debuggerExecutable))
            return "Not started: the debugger (" ~ _settings.debuggerExecutable ~ ") wasn't found. The user can install it, or choose another one"
                ~ " in the preferences of DlangIDE (D, Debugger).";
        return null;
    }

    /// makes the names of the files absolute; returns what is wrong, null if nothing is
    private static string debugPlaces(string projectDir, ref DebugRequest.Place[] places) {
        import std.file : exists, isFile;
        places = places.dup;
        foreach (ref place; places) {
            place.file = buildNormalizedPath(absolutePath(place.file, absolutePath(projectDir)));
            if (!exists(place.file) || !isFile(place.file))
                return "There is no file " ~ place.file;
        }
        return null;
    }

    /// the project is built: starts its program for the agent, with its breakpoints
    private void startAgentDebug(McpCall call, Project project, DebugRequest request, string configuration) {
        import std.file : exists, isFile;
        if (call.done || call.refused) // cancelled, or the user has changed the preferences meanwhile
            return;
        string error = mcpCannotDebug();
        if (!error)
            error = debugPlaces(project.dir, request.breakpoints);
        auto tests = request.tests ? builtTests(project) : Project.TestProgram.init;
        string program = request.tests ? tests.file : project.executableFileNameOf(configuration);
        if (!error && (!program.length || !exists(program) || !isFile(program)))
            error = "Not started: the project " ~ project.name8 ~ " was built, but there is no program" ~ (request.tests ? " with its tests."
                : ". Is it a library? Its unit tests can be debugged with tests: true.");
        if (error) {
            call.fail(error);
            return;
        }
        ProgramOptions options = programOptions(project, tests);
        if (request.hasArguments)
            options.args = request.arguments;
        if (_logPanel.terminalDeviceName.length)
            options.externalConsole = false; // its output couldn't be read
        if (_agentDebug) // calls that still wait for the last session, which has ended
            _agentDebug.update(MonoTime.currTime + 1.seconds);
        auto session = new AgentDebugSession(project.dir, request.breakpoints);
        _agentDebug = session;
        Workspace workspace = currentWorkspace;
        session.pauseProgram = delegate() {
            if (_debugHandler && _agentDebug is session)
                _debugHandler.control(DebugAction.pause, null, 0);
        };
        _agentProgram = program;
        session.whenEnded = delegate() {
            _agentProgramFree = MonoTime.currTime + 6.seconds;
            removeAgentBreakpoints(workspace, session);
        };
        foreach (i, place; request.breakpoints) {
            string note;
            session.breakpoints[i] = addAgentBreakpoint(place, note);
            session.setNote(i, note);
        }
        showBreakpointsInEditors();
        waitForAgentDebug(call, request.seconds, true);
        if (startDebugger(program, options, "ERROR_CANNOT_DEBUG_PROJECT", session)) {
            _debugProject = project;
            _debugTests = tests;
            _logPanel.setTerminalOutputHandler(delegate(string data) { session.addOutput(data); });
        } else
            session.onEnded(false, true, 0);
    }

    /// adds a breakpoint of the agent, or takes the one that is there. Returns null if the program doesn't stop there; `note`: what
    /// the agent should know
    private Breakpoint addAgentBreakpoint(DebugRequest.Place place, out string note) {
        ProjectSourceFile file = currentWorkspace.findSourceFile(null, place.file);
        Breakpoint[] present = currentWorkspace.getFileBreakpoints(place.file, file);
        foreach (bp; present) {
            if (bp.line != place.line)
                continue;
            if (bp.isTemporary) { // given twice
                if (bp.condition != place.condition)
                    note = "You have a breakpoint in this line already, and its condition stays. Remove it first to change the condition";
                return bp;
            }
            // there can be only one in a line, and the user's stays as it is
            note = (!bp.enabled ? "The user has a disabled breakpoint in this line, which stays disabled"
                : bp.condition == place.condition ? "The user has the same breakpoint"
                : bp.condition.length ? "The user has a breakpoint in this line, with another condition: " ~ bp.condition
                : "The user has a breakpoint in this line, without a condition");
            return bp.enabled ? bp : null;
        }
        auto bp = new Breakpoint();
        bp.line = place.line;
        bp.condition = place.condition;
        bp.isTemporary = true;
        // the user's keep their project, also if the agent writes the file's name in another case (Windows)
        string name = present.length ? present[0].fullFilePath : place.file;
        if (!file)
            file = currentWorkspace.findSourceFile(null, name);
        currentWorkspace.setFileBreakpoints(name, file, present ~ bp);
        return bp;
    }

    private void removeAgentBreakpoints(Workspace workspace, AgentDebugSession session) {
        import std.algorithm : filter;
        import std.array : array;
        workspace.removeBreakpoints(workspace.getBreakpoints().filter!(bp => bp.isTemporary).array);
        foreach (ed; allOpenedEditors())
            ed.forgetTemporaryBreakpoints();
        if (currentWorkspace is workspace)
            showBreakpointsInEditors();
    }

    /// after a change of the workspace's breakpoints: the editors and the panel show them
    private void showBreakpointsInEditors() {
        foreach (ed; allOpenedEditors()) {
            ed.setBreakpointList(debugMarks.getFileBreakpoints(ed.filename, ed.projectSourceFile));
            ed.invalidate();
        }
        updateBreakpointsPanel();
    }

    void mcpDebugBreakpoints(McpCall call, BreakpointCommand command) {
        void list() {
            JSONValue[] res;
            foreach (bp; debugMarks.getBreakpoints())
                res ~= breakpointResult(bp, bp.id in _breakpointStates, _debugHandler !is null);
            call.succeed(JSONValue(["breakpoints": res]));
        }
        if (command.action == BreakpointCommand.Action.list) {
            list();
            return;
        }
        if (!_agentDebug || _agentDebug.ended) {
            call.fail(_debugHandler ? "The user debugs a program in DlangIDE: you can't change the breakpoints of that session"
                : "There is no debug session. Give the breakpoints to debug_start");
            return;
        }
        if (!_agentDebug.paused) { // the debugger takes no commands
            call.fail("The program is running. Use debug_control with the action pause or wait first");
            return;
        }
        auto places = [command.place];
        if (string error = debugPlaces(_agentDebug.projectDir, places)) {
            call.fail(error);
            return;
        }
        if (command.action == BreakpointCommand.Action.add) {
            import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
            // the lines of its breakpoints follow the text, those of the program don't
            foreach (ed; allOpenedEditors())
                if (ed.content.modified && ed.filename.length && sameFile(normalizedFileName(ed.filename), normalizedFileName(places[0].file))) {
                    call.fail("The user is editing this file: its lines are no longer those of the program. Stop the session, and start it again"
                        ~ " with the breakpoint");
                    return;
                }
            string note;
            Breakpoint bp = addAgentBreakpoint(places[0], note);
            if (!bp) {
                call.fail(note);
                return;
            }
            _agentDebug.waitForBreakpoint(call, bp, note);
            startAgentDebugTimer();
            onBreakpointsChangedByPanel();
            return;
        }
        foreach (bp; currentWorkspace.getFileBreakpoints(places[0].file, currentWorkspace.findSourceFile(null, places[0].file))) {
            if (bp.line != places[0].line)
                continue;
            if (!bp.isTemporary) {
                call.fail("This breakpoint is the user's: only the user can remove it");
                return;
            }
            currentWorkspace.removeBreakpoints([bp]);
            onBreakpointsChangedByPanel();
            list();
            return;
        }
        call.fail("There is no breakpoint in line " ~ to!string(places[0].line) ~ " of " ~ places[0].file);
    }

    void mcpDebugState(McpCall call, DebugStateQuery query) {
        if (!_debugHandler) {
            if (_agentDebug)
                call.succeed(JSONValue(["state": "ended", "owner": "agent"]));
            else
                call.fail("There is no debug session. Start one with debug_start");
            return;
        }
        string owner = _agentDebug && !_agentDebug.ended ? "agent" : "user";
        if (!_debugHandler.paused) {
            call.succeed(JSONValue(["state": "running", "owner": owner]));
            return;
        }
        _debugHandler.requestFrameInfo(query.thread, query.frame,
            delegate(DebugThreadList threads, ulong threadId, int frame, string error) {
                if (call.done)
                    return;
                if (error) {
                    call.fail(error);
                    return;
                }
                JSONValue res = debugStateResult(threads, threadId, frame);
                res["owner"] = owner;
                call.succeed(res);
            });
    }

    void mcpDebugEvaluate(McpCall call, DebugExpression query) {
        if (!_debugHandler) {
            call.fail(_agentDebug ? "The debug session has ended" : "There is no debug session. Start one with debug_start");
            return;
        }
        if (!_debugHandler.paused) {
            call.fail("The program is running. Use debug_control with the action pause or wait first");
            return;
        }
        _debugHandler.requestExpression(query.thread, query.frame, query.expression, query.depth, query.maxChildren,
            delegate(DebugVariable value, string error) {
                if (call.done)
                    return;
                if (error)
                    call.fail(expressionError(error));
                else
                    call.succeed(expressionResult(value));
            });
    }

    void mcpDebugControl(McpCall call, DebugCommand command) {
        if (!_agentDebug) {
            call.fail(_debugHandler ? "The user debugs a program in DlangIDE: only the user can control that session"
                : "There is no debug session. Start one with debug_start");
            return;
        }
        if (!_agentDebug.ended) {
            immutable DebugAction action = command.action;
            immutable bool paused = _agentDebug.paused;
            final switch (action) {
                case DebugAction.continue_:
                case DebugAction.stepOver:
                case DebugAction.stepInto:
                case DebugAction.stepOut:
                case DebugAction.runToLine:
                    if (!paused) {
                        call.fail("The program is running. Use the action wait or pause first");
                        return;
                    }
                    if (action == DebugAction.runToLine) {
                        const location = _agentDebug.location;
                        string file = command.file.length ? command.file : location ? location.fullFilePath : null;
                        auto places = [DebugRequest.Place(file, command.line)];
                        string error = file.length ? debugPlaces(_agentDebug.projectDir, places) : "It isn't known in which file the program is: give the file";
                        if (error) {
                            call.fail(error);
                            return;
                        }
                        command.file = places[0].file;
                    }
                    _agentDebug.resuming();
                    break;
                case DebugAction.pause:
                    if (!paused)
                        _agentDebug.pause();
                    break;
                case DebugAction.wait:
                case DebugAction.stop:
                    break;
            }
            waitForAgentDebug(call, command.seconds, false);
            if (action == DebugAction.stop)
                stopExecution();
            else if (action != DebugAction.pause)
                _debugHandler.control(action, command.file, command.line);
            return;
        }
        waitForAgentDebug(call, command.seconds, false); // it's told how it ended
    }

    CompilerInfo[] mcpCompilers(out string selected) {
        if (currentWorkspace && currentWorkspace.startupProject)
            selected = currentWorkspace.startupProject.settings.toolchain;
        CompilerInfo[] res;
        foreach (ref t; TOOLCHAINS) {
            if (t.id == "default")
                continue;
            string executable = _settings.getToolchainCompilerExecutable(t.id);
            res ~= CompilerInfo(t.id, executable, toolPath(executable));
        }
        return res;
    }

    /// why the agent can't change something now, null if it can
    private string mcpCannotChange() {
        import std.algorithm : any;
        if (window.hasModalWindowsAbove())
            return "Not changed: a dialog is open in DlangIDE. The user has to close it first.";
        if (_autoBuilder || _currentBackgroundOperation || _afterAutoBuild || _restartAfter || _restartProject
                || _mcpBuilds.any!(b => !b.call.done)) // also a command of the user that waits for the automatic build
            return "Not changed: a build or another task runs in DlangIDE. Try again when it has ended.";
        return null;
    }

    /// null after the call was answered: there is no such project, or its files can't be read
    private DependencyList mcpDependencies(McpCall call, string projectName, bool reload, out Project project) {
        string error;
        project = mcpProject(projectName, error);
        if (!project) {
            call.fail(error);
            return null;
        }
        try {
            return loadDependencies(project, reload);
        } catch (Exception e) { // no access, or it isn't JSON
            call.fail("The dub.selections.json of " ~ project.name8 ~ " can't be read: " ~ e.msg);
            return null;
        }
    }

    void mcpListDependencies(McpCall call, string projectName) {
        if (_dependenciesUpdate) { // the file has what DUB may refuse
            call.fail("The dependencies are being changed in DlangIDE. Try again when that has ended.");
            return;
        }
        Project project;
        // not under a dialog or a build: they can use what a reload removes
        DependencyList list = mcpDependencies(call, projectName, !mcpCannotChange(), project);
        if (!list)
            return;
        auto finder = new DubPackageFinder(project.dir);
        scope(exit) destroy(finder);
        JSONValue[] dependencies;
        foreach (ref d; list.items)
            dependencies ~= dependencyJson(d, finder.downloadedVersions(d.name));
        call.succeed(JSONValue(["project": JSONValue(project.name8), "file": JSONValue(new SelectionsUpdate(project.dir).filename),
            "dependencies": JSONValue(dependencies)]));
    }

    void mcpSetDependency(McpCall call, string projectName, DependencyArguments arguments) {
        if (string error = mcpCannotChange()) {
            call.fail(error);
            return;
        }
        Project project;
        DependencyList list = mcpDependencies(call, projectName, true, project);
        if (!list)
            return;
        if (string error = changeDependency(list, project.dir, arguments)) {
            call.fail(error);
            return;
        }
        void answer(DependenciesChange change) {
            if (change.state != DependenciesChange.State.done) {
                call.fail(changeFailedText(change, endOfLog(to!string(_logPanel.compilerLogText))));
                return;
            }
            JSONValue result = ["project": JSONValue(project.name8), "alsoChanged": JSONValue(change.alsoChanged),
                "withoutVersion": JSONValue(change.removed), "notFitting": JSONValue(change.unmet),
                "trackedByGit": JSONValue(isTrackedByGit(project.dir, "dub.selections.json"))];
            auto finder = new DubPackageFinder(project.dir);
            scope(exit) destroy(finder);
            try {
                foreach (ref d; DependencyList.of(project).items)
                    if (d.name == arguments.name)
                        result["dependency"] = dependencyJson(d, finder.downloadedVersions(d.name));
            } catch (Exception e) { // changed again just now
                call.fail("The dependency was changed, but dub.selections.json can't be read any more: " ~ e.msg);
                return;
            }
            if ("dependency" !in result) // it was only in the file, and isn't used
                call.fail(arguments.name ~ " was removed from dub.selections.json: nothing uses it");
            else
                call.succeed(result);
        }
        if (!list.changes.length) { // it is so already
            answer(DependenciesChange.init);
            return;
        }
        changeDependencies(project, list, false, null, &answer);
        Builder builder = cast(Builder)_currentBackgroundOperation;
        call.onCancel = delegate() {
            if (builder && _currentBackgroundOperation is builder)
                builder.cancel(); // the file is put back
        };
        if (call.done || !builder)
            return;
        _mcpChange = call;
        _mcpChangeProgress = null;
        call.progress("DUB selects the dependencies of " ~ project.name8);
        if (!_mcpChangeTimer)
            _mcpChangeTimer = setTimer(200);
    }

    /// the last `set_dependency`
    private McpCall _mcpChange;
    private ulong _mcpChangeTimer;
    private string _mcpChangeProgress;

    /// tells the agent what DUB does: a download can take longer than its program waits without that. False when it has ended
    private bool updateMcpChange() {
        if (_mcpChange.done) {
            _mcpChange = null;
            return false;
        }
        string text = lastLogLine();
        if (text != _mcpChangeProgress) {
            _mcpChangeProgress = text;
            _mcpChange.progress(text);
        }
        return true;
    }

    void mcpSetBuildOptions(McpCall call, string projectName, BuildOptions options) {
        string error;
        Project project = mcpProject(projectName, error);
        BuildChoice choice;
        if (project)
            error = resolve(options, project, currentWorkspace.buildConfiguration, &toolchainFound, choice);
        // the menu is disabled then too; a dialog can show the project's settings and would write the old ones back
        if (!error && !options.empty)
            error = mcpCannotChange();
        if (error) {
            call.fail(error);
            return;
        }
        if (options.compiler)
            setToolchain(project, choice.toolchain);
        if (options.configuration) {
            project.projectConfiguration = choice.configuration.name;
            updateProjectConfigurations();
        }
        if (options.buildType)
            setBuildType(choice.type);
        call.succeed(JSONValue(["project": project.name8, "compiler": choice.toolchain, "configuration": choice.configuration.name,
            "buildType": buildType(choice.type).dubName]));
    }

    void mcpReadConfigurations() {
        if (!currentWorkspace)
            return;
        foreach (p; currentWorkspace.projects)
            if (!p.isDependency && p.reloadConfigurations() && p is currentWorkspace.startupProject)
                updateProjectConfigurations();
    }

    /// the project the agent names, the startup project without a name; null and `error` if there is none
    private Project mcpProject(string name, out string error) {
        if (!currentWorkspace) {
            error = "No workspace is open in DlangIDE";
            return null;
        }
        mcpReadConfigurations();
        Project project = name.length ? null : currentWorkspace.startupProject;
        string names;
        foreach (p; currentWorkspace.projects) {
            if (p.isDependency)
                continue;
            names ~= (names.length ? ", " : "") ~ p.name8;
            if (name.length && p.name8 == name)
                project = p;
        }
        if (!project)
            error = (name.length ? "There is no project " ~ name : "There is no startup project")
                ~ " in the workspace. Projects: " ~ names;
        return project;
    }

    private void addMcpBuild(McpBuild build) {
        McpCall call = build.call;
        call.onCancel = delegate() {
            if (_mcpBuilder && _mcpBuilds[0].call is call)
                _mcpBuilder.cancel();
        };
        _mcpBuilds ~= build;
        if (!_mcpBuildTimer)
            _mcpBuildTimer = setTimer(200);
    }

    /// starts the next build when nothing else runs; returns false if there are no more
    private bool updateMcpBuilds() {
        import std.algorithm : canFind;
        import std.file : exists;
        if (_mcpBuilder) {
            if (_mcpBuilds[0].test && !_mcpBuilds[0].stopped) {
                string reason;
                if ((cast(Builder)_mcpBuilder).tooMuchOutput)
                    reason = tooMuchOutputText;
                else if (MonoTime.currTime > _mcpBuilds[0].end)
                    reason = "they didn't end in " ~ to!string(_mcpBuilds[0].seconds) ~ " seconds";
                if (reason) {
                    _mcpBuilds[0].stopped = reason;
                    _mcpBuilder.cancel();
                }
            }
            string text = lastLogLine();
            if (text != _mcpProgress) {
                _mcpProgress = text;
                _mcpBuilds[0].call.progress(text);
            }
            return true;
        }
        while (_mcpBuilds.length && _mcpBuilds[0].call.done) // cancelled
            _mcpBuilds = _mcpBuilds[1 .. $];
        if (!_mcpBuilds.length)
            return false;
        McpBuild build = _mcpBuilds[0];
        // a dialog can ask about unsaved changes, which the build would save
        immutable bool dialog = window.hasModalWindowsAbove();
        if (dialog || _autoBuilder || _currentBackgroundOperation || _afterAutoBuild || _restartAfter || _restartProject) {
            string text = dialog ? "Waiting: a dialog is open in DlangIDE" : "Waiting for another task in DlangIDE";
            if (text != _mcpProgress) {
                _mcpProgress = text;
                build.call.progress(text);
            }
            return true;
        }
        if (build.call.refused) // the user has changed the preferences since
            return true;
        // Windows ends the program of the last debug session a little after its debugger, and the build has to write the file
        if (!build.check && _agentDebug && _agentDebug.ended && MonoTime.currTime < _agentProgramFree
                && exists(_agentProgram) && !canWrite(_agentProgram))
            return true;
        if (string error = startMcpBuild(build)) {
            _mcpBuilds = _mcpBuilds[1 .. $];
            build.call.fail(error);
        }
        return true;
    }

    /// returns why it can't be started
    private string startMcpBuild(McpBuild build) {
        string error;
        Project project = mcpProject(build.projectName, error);
        if (!project)
            return error;
        BuildChoice choice;
        error = resolve(build.options, project, currentWorkspace.buildConfiguration, &toolchainFound, choice);
        if (error)
            return error;
        string[] files;
        if (build.check && !checkedFiles(project, build.files, files, error))
            return error;
        if (build.debugs) {
            error = mcpCannotDebug();
            if (!error) {
                auto places = build.debugged.breakpoints;
                error = debugPlaces(project.dir, places);
            }
            if (error)
                return error;
        }
        if (_debugHandler) // a check would clear the log with the debugger's messages
            return (build.check ? "Not checked" : "Not built") ~ ": a program is being debugged in DlangIDE. " ~ (_agentDebug && !_agentDebug.ended
                ? agentDebugsText : "The user has to end the debug session first.");
        if (string file = saveAllForAgent()) {
            _logPanel.logLine(trMsg("MSG_BUILD_NOT_SAVED", "file", file));
            return (build.check ? "Not checked: " : "Not built: ") ~ file ~ " has unsaved changes in DlangIDE that couldn't be saved. If the file was changed on"
                ~ " disk as well, the user has to choose a version in DlangIDE.";
        }
        if (build.check) {
            startMcpCheck(build, project, choice, files);
            return null;
        }
        if (project is currentWorkspace.startupProject && !build.test && !(build.debugs && build.debugged.tests) && build.options.empty)
            dropAutoBuildRequest(); // this build has the saved changes
        _logPanel.activateLogTab();
        Workspace workspace = currentWorkspace;
        int built = 1;
        bool started = startBuild(build.test ? BuildOperation.Test : build.debugs && build.debugged.tests ? BuildOperation.BuildTests
                : build.rebuild ? BuildOperation.Rebuild : BuildOperation.Build, project,
            delegate(int result) {
                built = result; // not the exit code: that isn't 0 for BuildTests
                if (!result && !build.test && !(build.debugs && build.debugged.tests))
                    refreshProject(project); // as after the user's builds; a failed one doesn't move the user's caret
            }, false, delegate(int exitCode) { mcpBuildEnded(workspace, project, exitCode, built == 0, choice.configuration.name); }, &choice);
        if (!started)
            return "Not built: the program that would be built is running";
        _mcpBuilder = _currentBackgroundOperation;
        _mcpProgress = null;
        _mcpBuilds[0].end = MonoTime.currTime + build.seconds.seconds;
        build.call.progress((build.test ? "Building the tests of " : "Building ") ~ project.name8);
        return null;
    }

    /// the files that the agent names, as absolute names; false and `error` if there is no such D file
    private static bool checkedFiles(Project project, string[] names, out string[] files, out string error) {
        import dlangide.tools.d.dcdreferences : fileKey;
        import std.file : exists, isFile;
        bool[string] known; // the compiler refuses a file that is named twice
        foreach (name; names) {
            string file = buildNormalizedPath(absolutePath(name, absolutePath(project.dir)));
            if (!file.endsWith(".d") && !file.endsWith(".di"))
                error = "Not checked: " ~ file ~ " isn't a D file";
            else if (!exists(file) || !isFile(file))
                error = "Not checked: there is no file " ~ file;
            if (error)
                return false;
            if (fileKey(file) !in known)
                files ~= file;
            known[fileKey(file)] = true;
        }
        return true;
    }

    bool mcpLint(string projectName, string[] names, out LintRequest request, out string error) {
        import dlangide.tools.d.dcdinterface : sourceFilesUnder;
        import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName;
        Project project = mcpProject(projectName, error);
        if (!project)
            return false;
        request.program = findExecutablePath(_settings.dscannerExecutable);
        if (!request.program) {
            error = "D-Scanner (" ~ _settings.dscannerExecutable ~ ") wasn't found. Ask the user to install it from"
                ~ " https://github.com/dlang-community/D-Scanner/releases or with a package manager, and to put it into a folder of PATH or"
                ~ " set its path in DlangIDE: Edit > Preferences > D > D-Scanner";
            return false;
        }
        if (!checkedFiles(project, names, request.files, error))
            return false;
        if (!names.length) {
            bool[string] seen;
            bool delegate(string) isFragment;
            foreach (dir; project.currentSourcePaths(isFragment))
                foreach (file; sourceFilesUnder(dir)) {
                    string name = normalizedFileName(file);
                    if (fileKey(name) in seen || isFragment(name))
                        continue;
                    seen[fileKey(name)] = true;
                    request.files ~= name;
                }
            if (!request.files.length) {
                error = "There are no D files in the source folders of " ~ project.name8;
                return false;
            }
        }
        request.projectName = project.name8;
        request.dir = project.dir;
        return true;
    }

    /// `files`: null for the whole project
    private void startMcpCheck(McpBuild build, Project project, BuildChoice choice, string[] files) {
        ProjectSettings settings = project.settings;
        CheckRequest request = {
            dub: _settings.dubExecutable.length ? _settings.dubExecutable : "dub",
            dir: project.dir,
            compiler: settings.getToolchain(_settings, choice.toolchain),
            files: files,
            tests: build.withTests
        };
        if (string name = project.embeddedSubpackageName)
            request.dubParameters ~= ":" ~ name;
        request.dubParameters ~= "--build=" ~ buildType(choice.type).dubName;
        if (request.compiler.length)
            request.dubParameters ~= "--compiler=" ~ request.compiler;
        string arch = settings.getArch(_settings);
        if (arch.length)
            request.dubParameters ~= "--arch=" ~ arch;
        request.dubParameters ~= describeParameters(settings.getDubAdditionalParams(_settings, choice.toolchain), request.compiler);
        string configuration = choice.configuration.name;
        if (build.withTests && !build.options.configuration)
            foreach (ref c; project.configurations)
                if (c.name == "unittest") // `dub test` takes it, too
                    configuration = c.name;
        if (configuration != ProjectConfiguration.DEFAULT_NAME)
            request.dubParameters ~= "--config=" ~ configuration;
        _logPanel.setLogWidgetBaseDirectory(project.dir);
        _logPanel.activateLogTab();
        auto op = new ProjectCheck(this, _logPanel, project.name, request);
        Workspace workspace = currentWorkspace;
        op.ended = delegate() { mcpCheckEnded(workspace, project, op); };
        setBackgroundOperation(op);
        _mcpBuilder = op;
        _mcpProgress = null;
        build.call.progress("Checking " ~ project.name8);
    }

    private void mcpCheckEnded(Workspace workspace, Project project, ProjectCheck op) {
        McpCall call = _mcpBuilds[0].call;
        _mcpBuilds = _mcpBuilds[1 .. $];
        _mcpBuilder = null;
        if (currentWorkspace !is workspace) {
            call.fail("Another workspace was opened in DlangIDE while the project was checked");
            return;
        }
        if (op.error) {
            call.fail(op.error);
            return;
        }
        if (op.exitCode == int.min) {
            call.fail("The check was cancelled in DlangIDE, or a program couldn't be started: " ~ lastLogLine());
            return;
        }
        DubTargets targets;
        BuildIssue[] issues = _logPanel.compilerLogIssues(targets);
        findBuildIssueFiles(issues);
        issues = groupIssuesByFile(issues);
        JSONValue result = buildResult(project.name8, op.exitCode == 0, issues);
        result["files"] = JSONValue(op.fileCount);
        if (op.exitCode && !issues.countIssues(BuildIssueKind.error))
            result["log"] = JSONValue(endOfLog(to!string(_logPanel.compilerLogText)));
        call.succeed(result);
    }

    private static @property string tooMuchOutputText() {
        return "they printed more than " ~ to!string(Builder.MAX_TEST_OUTPUT) ~ " characters";
    }

    private void mcpBuildEnded(Workspace workspace, Project project, int exitCode, bool built, string configuration) {
        McpBuild build = _mcpBuilds[0];
        McpCall call = build.call;
        Builder builder = cast(Builder)_mcpBuilder;
        _mcpBuilds = _mcpBuilds[1 .. $];
        _mcpBuilder = null;
        if (currentWorkspace !is workspace) {
            call.fail("Another workspace was opened in DlangIDE while the build ran");
            return;
        }
        if (build.test && exitCode != int.min && exitCode != 0 && builder.tooMuchOutput) {
            // it ended before it was stopped, but its failures are in the part that was dropped
            call.fail("The tests failed, and " ~ tooMuchOutputText ~ ". The end of what was kept:\n"
                ~ endOfLog(to!string(_logPanel.compilerLogText)));
            return;
        }
        if (build.stopped && exitCode == int.min) {
            call.fail("The tests were stopped: " ~ build.stopped ~ ". The end of the log:\n"
                ~ endOfLog(to!string(_logPanel.compilerLogText)));
            return;
        }
        if (exitCode == int.min) {
            call.fail("The build was cancelled in DlangIDE, or DUB couldn't be started: " ~ lastLogLine());
            return;
        }
        if (build.debugs) {
            if (built)
                startAgentDebug(call, project, build.debugged, configuration);
            else
                call.fail("The build failed. get_errors has the errors as data. The end of the log:\n" ~ endOfLog(to!string(_logPanel.compilerLogText)));
            return;
        }
        if (build.test) {
            DubTargets targets;
            BuildIssue[] issues = _logPanel.compilerLogIssues(targets);
            findBuildIssueFiles(issues);
            call.succeed(testResult(project.name8, project.dir, exitCode == 0, to!string(_logPanel.compilerLogText),
                groupIssuesByFile(issues)));
            return;
        }
        JSONValue result = buildResult(project.name8, exitCode == 0, _buildIssues);
        if (exitCode && !_buildIssues.countIssues(BuildIssueKind.error))
            result["log"] = JSONValue(endOfLog(to!string(_logPanel.compilerLogText)));
        call.succeed(result);
    }

    private string lastLogLine() {
        dstring line = _logPanel.lastLogLine;
        return to!string(line.length > 300 ? line[0 .. 300] : line);
    }

    JSONValue mcpLastBuild() {
        JSONValue res = _lastBuiltProject ? buildResult(_lastBuiltProject, _buildSucceeded, _buildIssues) : emptyJsonObject();
        res["building"] = JSONValue(_autoBuilder !is null || cast(Builder)_currentBackgroundOperation !is null);
        return res;
    }

    private bool _mcpWaitsForEnd;
    /// the agent is gone: the IDE it started closes, but not with unsaved changes, and not while a program or task runs
    void onMcpClientGone() {
        _mcpStatus.visibility = Visibility.Gone;
        if (_agentDebug && !_agentDebug.ended)
            stopExecution();
        // also between the two sessions of Debug > Restart, and with a command that waits for the automatic build
        immutable bool running = isExecutionActive || _currentBackgroundOperation || _restartAfter || _restartProject
            || _afterAutoBuild;
        if (window.hasModalWindowsAbove() || running) { // first the user closes the dialog, e.g. Preferences
            surviveTermination();
            if (running && !_mcpWaitsForEnd)
                _logPanel.logLine(trMsg("MSG_MCP_CLOSED_RUNNING"));
            _mcpWaitsForEnd = running;
            _mcpCloseTimer = setTimer(500);
        } else if (hasUnsavedEdits()) {
            surviveTermination();
            _logPanel.logLine(trMsg("MSG_MCP_CLOSED_UNSAVED"));
        } else if (onCanClose())
            window.close();
    }

    /// return false to prevent closing
    bool onCanClose() {
        askForUnsavedEdits(delegate() {
                if (currentWorkspace) {
                    // Remember opened files
                    saveListOfOpenedFiles();
                }
                window.close();
            });
        return false;
    }
    /// called when main window is closing
    void onWindowClose() {
        saveDockSizes();
        window.saveWindowState(_settings.uiState);
        if (isFullscreen) // the next start shows the window as it was before
            _settings.uiState.setInteger("windowState", _beforeFullscreen);
        window.windowStateChanged.disconnect(&onWindowStateChanged); // the frame is destroyed before the window
        _settings.save();
        Log.i("onWindowClose()");
        _workspaceLock.close();
        if (_mcpSession)
            _mcpSession.stop();
        if (_mcpBuilder && _mcpBuilds[0].test)
            (cast(Builder)_mcpBuilder).kill(); // a test that hangs would go on
        if (auto check = cast(ProjectCheck)_mcpBuilder)
            check.kill();
        undoDependenciesUpdate();
        stopExecution();
        cancelAutoBuild();
        if (_autoBuilder)
            _autoBuilder.kill();
    }

    static struct CaretPosition {
        string filePath;
        uint line;
        uint pos;
    }

    class CaretHistory {
        private CaretPosition[] caretHistory;
        private int currentPos = -1;

        private bool checkIfCurentPosIsCurrentHistoryPos() {
            if (caretHistory.length == 0) {
                return false;
            }
            return currentEditor.caretPos.line == caretHistory[currentPos].line &&
                currentEditor.caretPos.pos == caretHistory[currentPos].pos;
        }

        void pushNewPosition() {
            if (!checkIfCurentPosIsCurrentHistoryPos()) {
                pushNewPosition(currentEditor().filename, currentEditor.caretPos.line, currentEditor.caretPos.pos);
            }
        }

        void pushNewPosition(string filePath, uint line, uint pos) {
            if (caretHistory.length != 0) {
                caretHistory = caretHistory[0..currentPos + 1];
            }
            caretHistory ~= CaretPosition(filePath, line, pos);
            ++currentPos;
        }

        void moveToNext() {
            if (currentPos + 1 < caretHistory.length) {
                ++currentPos;
                openSourceFile(caretHistory[currentPos].filePath);
                currentEditor.setCaretPos(caretHistory[currentPos].line, caretHistory[currentPos].pos);
                currentEditor.setFocus();
            }
        }

        void moveToPrev() {
            if (currentPos > 0) {
                --currentPos;
                openSourceFile(caretHistory[currentPos].filePath);
                currentEditor.setCaretPos(caretHistory[currentPos].line, caretHistory[currentPos].pos);
                currentEditor.setFocus();
            }
        }
    }

    CaretHistory caretHistory;
}

/// the name of a toolchain for the user
private dstring toolchainLabel(string id) {
    foreach (ref t; TOOLCHAINS)
        if (t.id == id && t.label)
            return t.label;
    return id == "default" ? UIString.fromId("OPTION_DEFAULT"c).value : id.toUTF32;
}

/// sets the text of the submenu with the action `actionId` to its name and the current choice, e.g. "Build type: Debug"
private void showChoiceInMenu(MenuItem menu, int actionId, string labelId, dstring choice) {
    foreach (i; 0 .. menu.subitemCount) {
        MenuItem item = menu.subitem(i);
        if (!item.isSubmenu)
            continue;
        if (item.id != actionId) {
            showChoiceInMenu(item, actionId, labelId, choice);
            continue;
        }
        Action a = item.action.clone;
        a.label = UIString.fromId(labelId).value ~ (choice.length ? ": "d ~ choice : null);
        item.action = a;
        // dlangui loses the mark if the choice changed in the menu and then back in the toolbar (dlangui #1509)
        foreach (k; 0 .. item.subitemCount)
            if (choice.length && item.subitem(k).label.value == choice)
                item.subitem(k).checked = true; // and the others false
    }
}

/// the items of the toolbar's build type box
private dstring[] buildTypeLabels() {
    dstring[] res;
    foreach (ref type; BUILD_TYPES)
        res ~= type.label;
    return res;
}

/// the items of the main menu; `projectConfigurationItem` is the Project configuration submenu, filled when a
/// project is loaded (a function, so the unittest checks the menus' access keys, #630); `recentWorkspacesItem` is
/// File > Open recent, filled by `fillRecentWorkspacesMenu` (#119); `closedFilesItem` is File > Recently closed files,
/// filled by `fillClosedFilesMenu` (#331)
/// Lets a shortcut that switches something run once while its key is held: the backends report repeated KeyDown events
private struct HeldShortcut {
    private bool _held;
    private MonoTime _last;

    /// call it when the action runs: false for a repeat
    bool accept(MonoTime now) {
        // the release may go to another widget or window: repeats come faster than this
        immutable bool repeated = _held && now - _last < 1500.msecs;
        _held = true;
        _last = now;
        return !repeated;
    }

    /// call it with the keys that reach the main menu: a release, or a modifier pressed again, ends the repeats
    void onKey(KeyAction action, uint keyCode) {
        if (action == KeyAction.KeyUp || (action == KeyAction.KeyDown
                && (keyCode == KeyCode.ALT || keyCode == KeyCode.LALT || keyCode == KeyCode.RALT)))
            _held = false;
    }

    /// call it when the menu is used with the mouse: its items run each time
    void onClick() {
        _held = false;
    }
}

unittest {
    HeldShortcut key;
    MonoTime t = MonoTime.currTime;
    assert(key.accept(t));
    foreach (delay; [1000, 40, 40, 1000]) { // the first repeat comes later than the others
        t += delay.msecs;
        key.onKey(KeyAction.KeyDown, KeyCode.RETURN);
        assert(!key.accept(t));
    }
    key.onKey(KeyAction.KeyUp, KeyCode.RETURN);
    assert(key.accept(t + 50.msecs)); // pressed again
    key.onKey(KeyAction.KeyDown, KeyCode.LALT);
    assert(key.accept(t + 100.msecs));
    assert(key.accept(t + 2000.msecs)); // the release wasn't seen
    key.onClick();
    assert(key.accept(t + 2100.msecs));
}

/// tells the frame when the key of a shortcut is released
private class IDEMainMenu : MainMenu {
    private HeldShortcut* _key;

    this(MenuItem item, HeldShortcut* key) {
        super(item);
        _key = key;
    }

    override bool onKeyEvent(KeyEvent event) {
        _key.onKey(event.action, event.keyCode);
        return super.onKeyEvent(event);
    }

    override bool onMouseEvent(MouseEvent event) {
        if (event.action == MouseAction.ButtonDown || event.action == MouseAction.ButtonUp)
            _key.onClick();
        return super.onMouseEvent(event);
    }
}

package MenuItem createMainMenuItems(out MenuItem projectConfigurationItem, out MenuItem recentWorkspacesItem,
        out MenuItem closedFilesItem) {
    MenuItem mainMenuItems = new MenuItem();
    MenuItem fileItem = new MenuItem(new Action(1, "MENU_FILE"));
    MenuItem fileNewItem = new MenuItem(new Action(1, "MENU_FILE_NEW"));
    fileNewItem.add(ACTION_FILE_NEW_SOURCE_FILE, ACTION_FILE_NEW_WORKSPACE, ACTION_FILE_NEW_PROJECT);
    fileItem.add(fileNewItem);
    fileItem.add(ACTION_FILE_OPEN_WORKSPACE);
    recentWorkspacesItem = new MenuItem(ACTION_FILE_OPEN_RECENT);
    fileItem.add(recentWorkspacesItem);
    closedFilesItem = new MenuItem(ACTION_FILE_REOPEN_CLOSED);
    fileItem.add(closedFilesItem);
    fileItem.add(ACTION_FILE_REOPEN_LAST_CLOSED);
    fileItem.add(ACTION_FILE_OPEN,
        ACTION_FILE_SAVE, ACTION_FILE_SAVE_AS, ACTION_FILE_SAVE_ALL, ACTION_FILE_WORKSPACE_CLOSE, ACTION_FILE_EXIT);

    MenuItem editItem = new MenuItem(new Action(2, "MENU_EDIT"));
    editItem.add(ACTION_EDIT_COPY, ACTION_EDIT_PASTE, 
        ACTION_EDIT_CUT, ACTION_EDIT_UNDO, ACTION_EDIT_REDO);
    editItem.addSeparator();
    editItem.add(ACTION_EDITOR_FIND, ACTION_EDITOR_FIND_NEXT, ACTION_EDITOR_FIND_PREV, ACTION_EDITOR_REPLACE, ACTION_FIND_TEXT, ACTION_EDITOR_TOGGLE_BOOKMARK);
    editItem.addSeparator();
    MenuItem editItemAdvanced = new MenuItem(new Action(221, "MENU_EDIT_ADVANCED"));
    editItemAdvanced.add(ACTION_EDIT_INDENT, ACTION_EDIT_UNINDENT, ACTION_EDIT_TOGGLE_LINE_COMMENT, ACTION_EDIT_TOGGLE_BLOCK_COMMENT);
    editItem.add(editItemAdvanced);
    editItem.add(ACTION_FORMAT_DOCUMENT, ACTION_FORMAT_SELECTION, ACTION_ORGANIZE_IMPORTS, ACTION_ADD_MISSING_IMPORT, ACTION_SORT_IMPORTS);
    editItem.addSeparator();
    editItem.add(ACTION_EDIT_PREFERENCES);

    MenuItem viewItem = new MenuItem(new Action(3, "MENU_VIEW"));
    viewItem.add(ACTION_WINDOW_SHOW_HOME_SCREEN, ACTION_WINDOW_SHOW_WORKSPACE_EXPLORER, ACTION_WINDOW_SHOW_OUTLINE,
        ACTION_WINDOW_SHOW_LOG_WINDOW, ACTION_WINDOW_SHOW_ERRORS, ACTION_WINDOW_SHOW_BREAKPOINTS);
    viewItem.addSeparator();
    viewItem.addCheck(ACTION_VIEW_TOGGLE_TOOLBAR);
    viewItem.addCheck(ACTION_VIEW_TOGGLE_STATUSBAR);
    static if (BACKEND_GUI)
        viewItem.addCheck(ACTION_VIEW_TOGGLE_FULLSCREEN);
    viewItem.addSeparator();
    viewItem.addCheck(ACTION_VIEW_TOGGLE_SHOW_WHITESPACES);
    viewItem.addCheck(ACTION_VIEW_TOGGLE_TAB_POSITIONS);

    MenuItem navItem = new MenuItem(new Action(21, "MENU_NAVIGATE"));
    navItem.add(ACTION_GO_TO_DEFINITION, ACTION_FIND_REFERENCES, ACTION_CALL_TREE, ACTION_RENAME_SYMBOL,
        ACTION_OPEN_TYPE, ACTION_QUICK_OUTLINE, ACTION_GET_COMPLETIONS, ACTION_GET_DOC_COMMENTS,
        ACTION_GET_PAREN_COMPLETION, ACTION_EDITOR_GOTO_PREVIOUS_BOOKMARK, 
        ACTION_EDITOR_GOTO_NEXT_BOOKMARK, ACTION_GO_TO_LINE, ACTION_GO_TO_PREV_POSITION, ACTION_GO_TO_NEXT_POSITION,
        ACTION_GO_TO_NEXT_ERROR, ACTION_GO_TO_PREV_ERROR);

    MenuItem projectItem = new MenuItem(new Action(21, "MENU_PROJECT"));
    projectItem.add(ACTION_PROJECT_SET_STARTUP, ACTION_PROJECT_REFRESH, ACTION_PROJECT_UPDATE_DEPENDENCIES, ACTION_PROJECT_DEPENDENCIES,
        ACTION_PROJECT_SETTINGS);

    MenuItem buildItem = new MenuItem(new Action(22, "MENU_BUILD"));
    Action configs = ACTION_PROJECT_BUILD_CONFIGURATION.clone;
    configs.longParam = -1;
    MenuItem buildConfiguration = new MenuItem(configs);
    foreach (ref type; BUILD_TYPES) {
        Action a = ACTION_PROJECT_BUILD_CONFIGURATION.clone;
        a.label = type.label;
        a.longParam = type.config;
        MenuItem child = new MenuItem(a);
        child.type = MenuItemType.Radio;
        buildConfiguration.add(child);
    }
    buildItem.add(buildConfiguration);

    MenuItem toolchain = new MenuItem(ACTION_PROJECT_TOOLCHAIN.clone);
    foreach (ref t; TOOLCHAINS) {
        Action a = ACTION_PROJECT_TOOLCHAIN.clone;
        if (t.label)
            a.label = t.label;
        else
            a.label = "OPTION_DEFAULT"c; // translated when it is shown
        a.stringParam = t.id;
        MenuItem child = new MenuItem(a);
        child.type = MenuItemType.Radio;
        toolchain.add(child);
    }
    buildItem.add(toolchain);

    projectConfigurationItem = new MenuItem(ACTION_PROJECT_CONFIGURATION.clone);
    fillProjectConfigurationMenu(projectConfigurationItem, null); // until a startup project is loaded (#686)
    buildItem.add(projectConfigurationItem);
    buildItem.addSeparator();

    buildItem.add(ACTION_WORKSPACE_BUILD, ACTION_WORKSPACE_REBUILD, ACTION_WORKSPACE_CLEAN,
        ACTION_PROJECT_BUILD, ACTION_PROJECT_REBUILD, ACTION_PROJECT_CLEAN,
        ACTION_RUN_WITH_RDMD);

    MenuItem debugItem = new MenuItem(new Action(23, "MENU_DEBUG"));
    debugItem.add(ACTION_DEBUG_START, ACTION_DEBUG_START_NO_DEBUG, ACTION_DEBUG_UNITTESTS, ACTION_DEBUG_PROGRAM,
        ACTION_DEBUG_CONTINUE, ACTION_DEBUG_STOP, ACTION_DEBUG_PAUSE,
        ACTION_DEBUG_RESTART,
        ACTION_DEBUG_STEP_INTO,
        ACTION_DEBUG_STEP_OVER,
        ACTION_DEBUG_STEP_OUT,
        ACTION_DEBUG_RUN_TO_CURSOR,
        ACTION_DEBUG_STEP_INTO_INSTRUCTION,
        ACTION_DEBUG_STEP_OVER_INSTRUCTION,
        ACTION_DEBUG_SHOW_DISASSEMBLY,
        ACTION_DEBUG_SHOW_MEMORY,
        ACTION_DEBUG_TOGGLE_BREAKPOINT, ACTION_DEBUG_ENABLE_BREAKPOINT, ACTION_DEBUG_DISABLE_BREAKPOINT,
        ACTION_DEBUG_ADD_WATCH
        );

    
    MenuItem toolsItem = new MenuItem(new Action(33, "MENU_TOOLS"c));
    toolsItem.add(ACTION_TOOLS_OPEN_DMD_TRACE_LOG);

    MenuItem windowItem = new MenuItem(new Action(3, "MENU_WINDOW"c));
    //windowItem.add(new Action(30, "MENU_WINDOW_PREFERENCES"));
    windowItem.add(ACTION_WINDOW_NEXT_TAB, ACTION_WINDOW_PREVIOUS_TAB);
    windowItem.addSeparator();
    windowItem.add(ACTION_WINDOW_CLOSE_DOCUMENT, ACTION_WINDOW_CLOSE_ALL_DOCUMENTS);

    MenuItem helpItem = new MenuItem(new Action(4, "MENU_HELP"c));
    helpItem.add(ACTION_HELP_VIEW_HELP, ACTION_HELP_ABOUT, ACTION_HELP_DONATE);
    mainMenuItems.add(fileItem);
    mainMenuItems.add(editItem);
    mainMenuItems.add(viewItem);
    mainMenuItems.add(projectItem);
    mainMenuItems.add(navItem);
    mainMenuItems.add(buildItem);
    mainMenuItems.add(debugItem);
    mainMenuItems.add(toolsItem);
    //mainMenuItems.add(viewItem);
    mainMenuItems.add(windowItem);
    mainMenuItems.add(helpItem);

    return mainMenuItems;
}

/// the most workspaces File > Open recent lists (#119)
enum MAX_RECENT_WORKSPACE_MENU_ITEMS = 10;

/// `s` for a menu label: a '&' is shown as U+FF06 (fullwidth ampersand): dlangui hides every '&' in a menu label, with
/// no escape (#119)
private dstring menuText(dstring s) {
    import std.array : replace;
    return s.replace("&"d, "\uFF06"d);
}

/// ditto
private dstring menuText(string s) {
    return menuText(toUTF32(s));
}

/// the number of the item at `index` in a numbered menu (Open recent, Recently closed files): "&1" .. "&9" with
/// the access keys 1 to 9, "1&0" with 0, then without an access key (#119, #331)
private dstring menuNumber(size_t index) {
    return index < 9 ? "&"d ~ to!dstring(index + 1) : index == 9 ? "1&0"d : to!dstring(index + 1);
}

/// replaces the items of the File > Open recent submenu `item` with the workspace files `filenames`, most recent first,
/// at most `MAX_RECENT_WORKSPACE_MENU_ITEMS`: "1 name (folder)" with the access keys 1 to 9, then 0 (#119). A '&' in
/// the name or folder stays visible (`menuText`).
package void fillRecentWorkspacesMenu(MenuItem item, string[] filenames) {
    import std.algorithm : min;
    item.clear();
    foreach (i, fn; filenames[0 .. min($, MAX_RECENT_WORKSPACE_MENU_ITEMS)]) {
        Action a = ACTION_FILE_OPEN_RECENT.clone;
        a.label = menuNumber(i) ~ " " ~ menuText(stripExtension(baseName(fn))) ~ " (" ~ menuText(dirName(fn)) ~ ")";
        a.stringParam = fn;
        item.add(new MenuItem(a));
    }
}

/// the recently closed files `list` after the files `closed` were closed: these first, in their order, then the older
/// ones; each file once, at most `max` (#331)
package string[] withClosedFiles(string[] list, string[] closed, size_t max) {
    import std.algorithm : any;
    string[] res;
    foreach (fn; closed ~ list) {
        if (res.length >= max)
            break;
        if (!res.any!(f => filenameCmp(f, fn) == 0))
            res ~= fn;
    }
    return res;
}

/// the recently closed files `list` without `filename` (opened again) (#331)
package string[] withoutClosedFile(string[] list, string filename) {
    import std.algorithm : filter;
    import std.array : array;
    return list.filter!(f => filenameCmp(f, filename) != 0).array;
}

/// whether `filename` is in the folder `dir` or below it (both absolute)
private bool isInFolder(string filename, string dir) {
    import std.algorithm : startsWith;
    return pathSplitter(buildNormalizedPath(filename)).startsWith!((a, b) => filenameCmp(a, b) == 0)(
        pathSplitter(buildNormalizedPath(dir)));
}

/// a file of File > Recently closed files (#331): the project of the file and its source folders, if it is in one
struct ClosedFileItem {
    string filename;
    dstring projectName;
    string[] sourcePaths;
}

/// the text of a recently closed file in the menu: its path in the source folder of its project, with '/', and the
/// project's name: "dlangide/ui/frame.d (dlangide)", so that files of the same name in other packages or projects can
/// be told apart (#331); a file in none of the source folders: "name (folder)"
package dstring closedFileMenuText(const ref ClosedFileItem file) {
    import std.array : replace;
    string folder;
    foreach (dir; file.sourcePaths)
        if (dir.length > folder.length && isInFolder(file.filename, dir))
            folder = dir;
    if (!folder.length)
        return menuText(baseName(file.filename)) ~ " (" ~ menuText(dirName(file.filename)) ~ ")";
    string path = relativePath(buildNormalizedPath(file.filename), buildNormalizedPath(folder)).replace(dirSeparator, "/");
    return menuText(path) ~ " (" ~ menuText(file.projectName) ~ ")";
}

/// replaces the items of the File > Recently closed files submenu `item` with `files`, the last closed first:
/// "1 path (project)" (`closedFileMenuText`), numbered as File > Open recent (#331)
package void fillClosedFilesMenu(MenuItem item, ClosedFileItem[] files) {
    item.clear();
    foreach (i, ref f; files) {
        Action a = ACTION_FILE_REOPEN_CLOSED.clone;
        a.label = menuNumber(i) ~ " " ~ closedFileMenuText(f);
        a.stringParam = f.filename;
        item.add(new MenuItem(a));
    }
}

/// the tab after (`direction` 1) or before (-1) the tab `selectedId` in `ids` (the tab bar's order), around at the
/// ends; the first one if `selectedId` is not there; null without tabs (#141)
package string adjacentTabId(string[] ids, string selectedId, int direction) {
    import std.algorithm : countUntil;
    if (!ids.length)
        return null;
    ptrdiff_t index = ids.countUntil(selectedId);
    if (index < 0)
        return ids[0];
    return ids[(index + direction + ids.length) % ids.length];
}

/// the tab at `place` 1..8 in `ids` (the tab bar's order) or null if there are fewer tabs; place 9: the last one, as
/// in web browsers (#141)
package string tabIdAtPlace(string[] ids, int place) {
    if (!ids.length || place < 1)
        return null;
    if (place >= 9)
        return ids[$ - 1];
    return place <= ids.length ? ids[place - 1] : null;
}

unittest {
    string[] ids = ["a", "b", "c"];
    assert(adjacentTabId(ids, "a", 1) == "b");
    assert(adjacentTabId(ids, "c", 1) == "a");
    assert(adjacentTabId(ids, "a", -1) == "c");
    assert(adjacentTabId(ids, "b", -1) == "a");
    assert(adjacentTabId(ids, "x", 1) == "a");
    assert(adjacentTabId(["a"], "a", 1) == "a");
    assert(adjacentTabId(null, "a", 1) is null);
    assert(tabIdAtPlace(ids, 1) == "a");
    assert(tabIdAtPlace(ids, 3) == "c");
    assert(tabIdAtPlace(ids, 4) is null);
    assert(tabIdAtPlace(ids, 9) == "c");
    assert(tabIdAtPlace(null, 9) is null);
}

/// items of the toolbar's project configuration combo box: the project's configuration names, or "default" when it
/// has none (a project whose file failed to load, or `"configurations": []`), as the menu and `projectConfiguration`;
/// selecting index 0 of an empty list threw (#769)
package dstring[] projectConfigurationComboItems(dstring[] names) {
    return names.length ? names : [ProjectConfiguration.DEFAULT_NAME.to!dstring];
}

unittest {
    assert(projectConfigurationComboItems(null) == [ProjectConfiguration.DEFAULT_NAME.to!dstring]);
    assert(projectConfigurationComboItems(["application"d, "library"d]) == ["application"d, "library"d]);
}

/// replaces the items of the Build > Project configuration submenu `item` with radio items for the startup project's
/// configurations `names`; without any (no startup project), a single "default" item, as in the toolbar's combo box
/// (disabled by its action's state) (#686)
package void fillProjectConfigurationMenu(MenuItem item, string[] names) {
    item.clear();
    foreach (name; names.length ? names : ["default"]) {
        Action a = ACTION_PROJECT_CONFIGURATION.clone;
        a.label = name.toUTF32;
        a.stringParam = name;
        MenuItem child = new MenuItem(a);
        child.type = MenuItemType.Radio;
        item.add(child);
    }
}

/// Build > Build type lists only the build types, Build > Project configuration the project configurations: "default"
/// until a startup project is loaded, and again when there is none (#686)
unittest {
    import std.conv : to;
    MenuItem configurations;
    MenuItem recent;
    MenuItem closed;
    MenuItem menu = createMainMenuItems(configurations, recent, closed);
    MenuItem build, buildType;
    foreach (i; 0 .. menu.subitemCount)
        if (menu.subitem(i).action && menu.subitem(i).action.labelValue.id == "MENU_BUILD")
            build = menu.subitem(i);
    assert(build);
    foreach (i; 0 .. build.subitemCount)
        if (build.subitem(i).action && build.subitem(i).action.id == IDEActions.BuildSetConfiguration)
            buildType = build.subitem(i);
    assert(buildType && configurations);
    string[] items(MenuItem m) {
        string[] res;
        foreach (i; 0 .. m.subitemCount) {
            MenuItem item = m.subitem(i);
            assert(item.type == MenuItemType.Radio && item.action.id == m.action.id);
            res ~= to!string(item.action.labelValue.value) ~ "=" ~ (m is buildType
                ? to!string(item.action.longParam) : item.action.stringParam);
        }
        return res;
    }
    assert(items(buildType) == ["Debug=0", "Release=1", "Release-debug=3", "Unittest=2", "Profile=4", "Profile-GC=5"], items(buildType).to!string);
    assert(items(configurations) == ["default=default"], items(configurations).to!string);
    showChoiceInMenu(menu, IDEActions.BuildSetConfiguration, "MENU_BUILD_CONFIGURATION", "Debug"d);
    assert(buildType.label.value.endsWith(": Debug"d) && buildType.id == IDEActions.BuildSetConfiguration);
    assert(buildType.action.longParam == -1 && buildType.subitem(1).label.value == "Release"d);
    assert(buildType.subitem(0).checked && !buildType.subitem(1).checked);
    showChoiceInMenu(menu, IDEActions.BuildSetConfiguration, "MENU_BUILD_CONFIGURATION", "Release"d);
    assert(!buildType.subitem(0).checked && buildType.subitem(1).checked);
    showChoiceInMenu(menu, IDEActions.BuildSetConfiguration, "MENU_BUILD_CONFIGURATION", null);
    assert(!buildType.label.value.endsWith(": Debug"d));
    fillProjectConfigurationMenu(configurations, ["application", "library"]);
    assert(items(configurations) == ["application=application", "library=library"]);
    fillProjectConfigurationMenu(configurations, null);
    assert(items(configurations) == ["default=default"]);
}

/// File > Open recent: one item per workspace file, most recent first, at most ten, with the access keys 1 to 9 and
/// 0; filling again replaces the items (#119)
unittest {
    import std.conv : to;
    import std.path : buildPath;
    MenuItem configurations, recent;
    MenuItem closed;
    MenuItem menu = createMainMenuItems(configurations, recent, closed);
    MenuItem file = menu.subitem(0);
    assert(recent && file.subitem(2) is recent && recent.action.id == IDEActions.FileOpenRecent
        && recent.action.stringParam.length == 0 && recent.subitemCount == 0);
    string[] files;
    foreach (i; 0 .. 12)
        files ~= buildPath("ws" ~ to!string(i), "work" ~ to!string(i) ~ ".dlangidews");
    fillRecentWorkspacesMenu(recent, files);
    assert(recent.isSubmenu && recent.subitemCount == MAX_RECENT_WORKSPACE_MENU_ITEMS);
    foreach (i; 0 .. recent.subitemCount) {
        const Action a = recent.subitem(i).action;
        assert(a.id == IDEActions.FileOpenRecent && a.stringParam == files[i]);
        assert(a.accelerators.length == 0);
        assert(recent.subitem(i).getHotkey() == (i < 9 ? '1' + i : '0'), a.label.to!string);
    }
    assert(recent.subitem(0).action.label == "&1 work0 (ws0)", recent.subitem(0).action.label.to!string);
    assert(recent.subitem(9).action.label == "1&0 work9 (ws9)", recent.subitem(9).action.label.to!string);
    fillRecentWorkspacesMenu(recent, files[5 .. 6]);
    assert(recent.subitemCount == 1 && recent.subitem(0).action.stringParam == files[5]
        && recent.subitem(0).action.label == "&1 work5 (ws5)");
    // a '&' in the name or folder doesn't take the access key and stays visible
    fillRecentWorkspacesMenu(recent, [buildPath("R&D", "a&b.dlangidews")]);
    assert(recent.subitem(0).action.label == "&1 a\uFF06b (R\uFF06D)"d, recent.subitem(0).action.label.to!string);
    assert(recent.subitem(0).getHotkey() == '1');
    fillRecentWorkspacesMenu(recent, null);
    assert(recent.subitemCount == 0 && !recent.isSubmenu);
}

/// the recently closed files: the closed ones first, each once, at most `max`; a file opened again leaves the list
/// (#331)
unittest {
    assert(withClosedFiles(null, ["a"], 10) == ["a"]);
    assert(withClosedFiles(["a", "b"], ["c"], 10) == ["c", "a", "b"]);
    assert(withClosedFiles(["a", "b", "c"], ["b"], 10) == ["b", "a", "c"]); // closed again: moved to the front
    assert(withClosedFiles(["a", "b", "c"], ["d", "e"], 3) == ["d", "e", "a"]);
    assert(withClosedFiles(["a"], ["b", "b"], 10) == ["b", "a"]);
    assert(withClosedFiles(["a", "b"], ["c"], 0) == []);
    version (Windows)
        assert(withClosedFiles(["C:\\W\\A.d"], ["c:\\w\\a.d"], 10) == ["c:\\w\\a.d"]);
    assert(withoutClosedFile(["a", "b", "c"], "b") == ["a", "c"]);
    assert(withoutClosedFile(["a"], "x") == ["a"]);
    assert(withoutClosedFile(null, "x") == []);
}

/// File > Recently closed files: "1 path (project)" with the path in the project's source folder, the deepest one
/// that has the file; "name (folder)" for files outside them; numbered as Open recent, also past ten items (#331)
unittest {
    import std.conv : to;
    version (Windows)
        string root = "C:\\";
    else
        string root = "/";
    string ws = buildPath(root, "ws");
    string src = buildPath(ws, "ide", "src");
    string file = buildPath(src, "dlangide", "ui", "frame.d");
    ClosedFileItem item = ClosedFileItem(file, "ide"d, [buildPath(ws, "ide", "views"), src]);
    assert(closedFileMenuText(item) == "dlangide/ui/frame.d (ide)", closedFileMenuText(item).to!string);
    item.sourcePaths = [src, buildPath(src, "dlangide")];
    assert(closedFileMenuText(item) == "ui/frame.d (ide)", closedFileMenuText(item).to!string);
    item.sourcePaths = [buildPath(ws, "ide", "s")]; // a folder whose name starts the file's folder: not its folder
    assert(closedFileMenuText(item) == "frame.d (" ~ to!dstring(dirName(file)) ~ ")", closedFileMenuText(item).to!string);
    ClosedFileItem amp = ClosedFileItem(buildPath(src, "a&b.d"), "R&D"d, [src]);
    assert(closedFileMenuText(amp) == "a\uFF06b.d (R\uFF06D)"d, closedFileMenuText(amp).to!string);

    MenuItem configurations, recent, closed;
    MenuItem menu = createMainMenuItems(configurations, recent, closed);
    MenuItem fileMenu = menu.subitem(0);
    assert(closed && fileMenu.subitem(3) is closed && closed.action.id == IDEActions.FileReopenClosed
        && closed.action.stringParam.length == 0 && closed.subitemCount == 0);
    assert(fileMenu.subitem(4).action.id == IDEActions.FileReopenLastClosed
        && fileMenu.subitem(4).action.accelerators.length == 0);
    ClosedFileItem[] items;
    foreach (i; 0 .. 12)
        items ~= ClosedFileItem(buildPath(src, "m" ~ to!string(i) ~ ".d"), "ide"d, [src]);
    fillClosedFilesMenu(closed, items);
    assert(closed.isSubmenu && closed.subitemCount == 12);
    foreach (i; 0 .. closed.subitemCount) {
        const Action a = closed.subitem(i).action;
        assert(a.id == IDEActions.FileReopenClosed && a.stringParam == items[i].filename);
        assert(a.accelerators.length == 0);
    }
    assert(closed.subitem(0).action.label == "&1 m0.d (ide)", closed.subitem(0).action.label.to!string);
    assert(closed.subitem(0).getHotkey() == '1');
    assert(closed.subitem(9).action.label == "1&0 m9.d (ide)" && closed.subitem(9).getHotkey() == '0');
    assert(closed.subitem(11).action.label == "12 m11.d (ide)", closed.subitem(11).action.label.to!string);
    assert(closed.subitem(11).getHotkey() == 0);
    fillClosedFilesMenu(closed, null);
    assert(closed.subitemCount == 0 && !closed.isSubmenu);
}

/// The settings page for shortcuts lists each action once, with a text, and no default shortcut is used twice (#817)
unittest {
    import dlangui.widgets.editors : initStandardEditorActions;
    initStandardEditorActions(); // their names, as the platform does it at the start
    MenuItem configurations, recent, closed;
    auto model = createShortcutModel(createMainMenuItems(configurations, recent, closed));
    foreach (id; [IDEActions.FileOpen, IDEActions.DebugToggleBreakpoint, IDEActions.WindowSelectTab9,
            IDEActions.ProjectFolderRenameItem, EditorActions.DeleteLine, EditorActions.Copy, EditorActions.SelectAll])
        assert(model.find(id), actionIdToName(id));
    foreach (id; [IDEActions.FileOpenRecent, IDEActions.BuildSetConfiguration, IDEActions.ProjectSetToolchain])
        assert(!model.find(id));
    foreach (a; STD_IDE_ACTIONS ~ STD_EDITOR_ACTIONS)
        assert(model.find(a.id), actionIdToName(a.id));
    bool[string] ended;
    dstring group;
    foreach (e; model.entries) {
        assert(e.label.length && e.group.length, e.name);
        if (e.group != group) { // the page starts a new group then
            assert(e.name !in ended && e.group.to!string !in ended, e.name);
            ended[group.to!string] = true;
            group = e.group;
        }
        foreach (key; e.defaults) {
            assert(model.conflicts(e, key) == [], e.name ~ ": " ~ key.toString);
            // Tab is the editors' key, and allowed only for its own actions
            assert(checkShortcut(key, e.where) == ShortcutCheck.ok || key.keyCode == KeyCode.TAB, e.name ~ ": " ~ key.toString);
        }
    }
}

/// The presets of shortcuts (#818): all their actions exist, the page would accept all keys, and none is used twice
unittest {
    import dlangide.ui.shortcutpresets : builtInShortcutPresets;
    import dlangui.widgets.editors : initStandardEditorActions;
    import std.algorithm.iteration : map;
    import std.array : array;
    initStandardEditorActions();
    MenuItem configurations, recent, closed;
    auto model = createShortcutModel(createMainMenuItems(configurations, recent, closed));
    auto presets = builtInShortcutPresets();
    assert(presets.map!(p => p.name).array == ["Eclipse", "IntelliJ IDEA", "Qt Creator", "Visual Studio"]);
    void checkConflicts(string preset) {
        foreach (e; model.entries) {
            foreach (key; e.keys)
                assert(model.conflicts(e, key) == [], preset ~ ": " ~ e.name ~ " " ~ key.toString);
        }
    }
    foreach (preset; presets) {
        model.commandKeys = true; // macOS
        assert(model.applyPreset(preset) == [], preset.name);
        checkConflicts(preset.name);
        model.commandKeys = false;
        assert(model.applyPreset(preset) == [], preset.name);
        checkConflicts(preset.name);
        foreach (item; preset.items) {
            auto entry = model.find(actionNameToId(item.action));
            // nothing was taken by another action of the preset
            assert(entry.keys.map!(key => key.toString).array == item.keys, preset.name ~ ": " ~ item.action);
            assert(entry.keys != entry.defaults, preset.name ~ " lists a default: " ~ item.action);
        }
    }
    model.resetAll();
    assert(!model.changed);
}

/// within each menu (the main menu, its submenus and the context menus) no two items have the same access letter in
/// any language: dlangui then selects them in turn and runs none (#630)
unittest {
    import dlangide.ui.messages : uiStrings, translationLanguages;
    import dlangide.ui.watchpanel : VariablesWindow, WatchExpressionsWindow;
    import dlangide.ui.breakpointspanel : BreakpointsWidget;
    import std.uni : toUpper;
    import std.conv : to;
    MenuItem projectConfigurations, recentWorkspaces, closedFiles;
    MenuItem leftPane = new MenuItem();
    leftPane.add(ACTION_EDITOR_TOGGLE_BOOKMARK); // as dlangui's EditBox makes it
    DSourceEdit.addBreakpointItems(leftPane, 0, null);
    MenuItem[string] menus = [
        "main menu": createMainMenuItems(projectConfigurations, recentWorkspaces, closedFiles),
        "workspace context menu": WorkspacePanel.workspacePopupMenuItems(),
        "project context menu": WorkspacePanel.projectPopupMenuItems(),
        "folder context menu": WorkspacePanel.folderPopupMenuItems(),
        "file context menu": WorkspacePanel.filePopupMenuItems(),
        "package context menu": WorkspacePanel.folderPopupMenuItems(true),
        "module context menu": WorkspacePanel.filePopupMenuItems(true),
        "editor context menu": DSourceEdit.editorPopupMenuItems(),
        "editor left pane menu": leftPane,
        "variable context menu": VariablesWindow.variableMenuItems(true, true, true),
        "watch context menu": WatchExpressionsWindow.watchMenuItems(true, true),
        "breakpoint context menu (enabled)": BreakpointsWidget.breakpointMenuItems(true, true, true),
        "breakpoint context menu (disabled)": BreakpointsWidget.breakpointMenuItems(true, false, true),
    ];
    size_t checked;
    string[] langs = translationLanguages();
    if (!langs)
        return; // not run in the package root
    foreach (lang; langs) {
        string[string] strings = uiStrings(lang);
        if (!strings)
            return; // not run in the package root
        void check(MenuItem menu, string path) {
            string[dchar] letters; // letter -> label
            foreach (i; 0 .. menu.subitemCount) {
                MenuItem item = menu.subitem(i);
                if (item.type == MenuItemType.Separator)
                    continue;
                string id = item.action.labelValue.id;
                string label = id ? strings.get(id, null) : to!string(item.action.labelValue.value);
                assert(label !is null, "no text for " ~ id ~ " in " ~ lang);
                foreach (j; 0 .. cast(ptrdiff_t)label.length - 1) {
                    if (label[j] == '&') {
                        dchar ch = toUpper(to!dstring(label[j + 1 .. $])[0]);
                        assert(ch !in letters, lang ~ ", " ~ path ~ ": \"" ~ letters.get(ch, null) ~ "\" and \""
                            ~ label ~ "\" have the same access letter");
                        letters[ch] = label;
                        checked++;
                        break;
                    }
                }
                if (item.subitemCount)
                    check(item, path ~ " > " ~ label);
            }
        }
        foreach (name, menu; menus)
            check(menu, name);
    }
    assert(checked > 100, "access letters not found");
}
