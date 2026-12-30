module dlangide.builders.builder;

import dlangui.core.logger;
import dlangide.workspace.project;
import dlangide.workspace.workspace;
import dlangide.ui.outputpanel;
import dlangide.builders.testresults : builtTestProgram, hidesTestProgram, NO_START_OPTION;
import dlangide.ui.messages;
import dlangide.builders.extprocess;
import dlangui.widgets.appframe;
import std.algorithm;
import std.array;
import core.thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.string;
import std.conv;

alias BuildResultListener = void delegate(int);

dstring replaceVars(dstring source, dstring[dstring] valueMap) {
    if (!valueMap.length)
        return source; // no var values
    if (source.indexOf("{") < 0)
        return source; // no vars
    dchar[] res;
    res.assumeSafeAppend;
    res.reserve(source.length + 10);
    int varNameStart = -1;
    for(int i = 0; i < source.length; i++) {
        dchar ch = source[i];
        if (ch == '{') {
            varNameStart = i + 1;
        } else if (ch == '}') {
            if (varNameStart >= 0) {
                dstring varName = source[varNameStart .. i];
                if (varName.length) {
                    if (auto value = varName in valueMap) {
                        res ~= *value;
                    }
                }
            } else {
                res ~= ch;
            }
            varNameStart = -1;
        } else if (varNameStart < 0) {
            res ~= ch;
        } // else it's inside variable name
    }
    return cast(dstring)res;
}

/// the compiler of the Profile-GC build in DUB's log if it can't profile the GC, e.g. "ldc2"; null for DMD, also under
/// another name, e.g. "dmd-2.112", and if there is no such build
private string compilerWithoutGCProfile(string log) {
    import std.path : baseName;
    import std.regex : ctRegex, matchFirst;
    // the project's commands can run other builds before it
    static immutable regex = ctRegex!(`"profile-gc" build using (.+?) for [\w, ]+\.`);
    auto m = matchFirst(log, regex);
    if (!m)
        return null;
    string name = m[1].replace("\\", "/").baseName;
    string lower = name.toLower;
    foreach (other; ["ldc", "ldmd", "gdc", "gdmd"])
        if (lower.canFind(other))
            return name;
    return null;
}

unittest {
    static string check(string compiler) {
        return compilerWithoutGCProfile("    Starting Performing \"profile-gc\" build using " ~ compiler ~ " for x86_64.\n    Building x");
    }
    assert(check("/usr/bin/gdc") == "gdc" && check("ldc2") == "ldc2" && check(`C:\D 1\LDMD2.EXE`) == "LDMD2.EXE");
    assert(check("dmd") is null && check("/usr/bin/dmd-2.112") is null && check(`C:\D\DMD.EXE`) is null);
    assert(check("/opt/ldc/../dmd2/bin/dmd") is null);
    assert(compilerWithoutGCProfile("Performing \"debug\" build using ldc2 for x86_64.\n"
        ~ "Performing \"profile-gc\" build using dmd for x86, x86_mscoff.\r\n") is null);
    assert(compilerWithoutGCProfile("Performing \"debug\" build using dmd for x86_64.\n"
        ~ "Performing \"profile-gc\" build using ldc2 for x86_64.\n") == "ldc2");
    assert(compilerWithoutGCProfile("Error") is null);
}

class Builder : BackgroundOperationWatcher {
    protected Project _project;
    protected ExternalProcess _extprocess;
    protected OutputPanel _log;
    protected ProtectedTextStorage _box;
    protected ProjectConfiguration _projectConfig;
    protected BuildConfiguration _buildConfig;
    protected BuildOperation _buildOp;
    protected string _executable;
    protected string[] _additionalParams;
    protected BuildResultListener _listener;
    protected int _exitCode = int.min;
    protected string _toolchain;
    protected string _arch;
    protected dstring _description;

    @property Project project() { return _project; }
    @property void project(Project p) { _project = p; }

    this(AppFrame frame, Project project, OutputPanel log, ProjectConfiguration projectConfig, BuildConfiguration buildConfig, 
             BuildOperation buildOp, 
             string dubExecutable,
             string[] dubAdditionalParams,
             string toolchain = null,
             string arch = null,
             BuildResultListener listener = null) {
        super(frame);
        _listener = listener;
        _projectConfig = projectConfig;
        _buildConfig = buildConfig;
        _buildOp = buildOp;
        _executable = dubExecutable.empty ? "dub" : dubExecutable;
        _additionalParams = dubAdditionalParams;
        _project = project;
        _log = log;
        _toolchain = toolchain;
        _arch = arch;
        _extprocess = new ExternalProcess();
        _box = new ProtectedTextStorage();
        string opDescriptionId;
        switch(buildOp) with(BuildOperation) {
            case Build:
                opDescriptionId = "BUILD_OP_DESCRIPTION_BUILD";
                break;
            case Clean:
                opDescriptionId = "BUILD_OP_DESCRIPTION_CLEAN";
                break;
            case Rebuild:
                opDescriptionId = "BUILD_OP_DESCRIPTION_REBUILD";
                break;
            case Run:
                opDescriptionId = "BUILD_OP_DESCRIPTION_RUN";
                break;
            case Upgrade:
                opDescriptionId = "BUILD_OP_DESCRIPTION_UPGRADE";
                break;
            case Test:
                opDescriptionId = "BUILD_OP_DESCRIPTION_TEST";
                _extprocess.killsChildren = true; // a test that hangs would go on without dub
                _box.maxLength = MAX_TEST_OUTPUT;
                break;
            case BuildTests:
                opDescriptionId = "BUILD_OP_DESCRIPTION_BUILD";
                _extprocess.killsChildren = true; // see testsGoOn()
                break;
            default:
                break;
        }
        if (opDescriptionId) {
            import dlangui.core.i18n;
            _description = UIString.fromId(opDescriptionId).value;
            dstring[dstring] values;
            values["projectName"d] = project.name;
            _description = replaceVars(_description, values);
        }
    }

    /// an automatic build (#784): it doesn't open the log
    bool automatic;

    /// the most characters of output of a test run: a test can print in an endless loop, and the log is slow with much text
    enum size_t MAX_TEST_OUTPUT = 2_000_000;
    /// true if there was more; the caller cancels it
    @property bool tooMuchOutput() { return _box.full; }

    /// log lines
    void pollText() {
        dstring text = _box.readText();
        if (text.length && !_abandoned) {
            _log.appendText(null, text, !automatic);
        }
        if (_buildOp == BuildOperation.BuildTests && _testsStarted == MonoTime.init && text.length) {
            _lastLines ~= text.to!string;
            if (builtTestProgram(_lastLines)) {
                _testsStarted = MonoTime.currTime;
                _box.limitFurtherText(MAX_TEST_OUTPUT);
            } else
                _lastLines = _lastLines[_lastLines.lastIndexOf('\n') + 1 .. $]; // the line can come in parts
        }
    }

    /// `BuildTests`: when DUB has started the test program, and the end of the log until then
    private MonoTime _testsStarted;
    private string _lastLines;
    /// `BuildTests`: the program should end at once
    enum TESTS_END_TIME = 5.seconds;

    /// `BuildTests`: true if the test program doesn't end at once: it doesn't read the runtime's options and runs the tests,
    /// which can hang or print in an endless loop. It is built, so it can be ended (#200)
    private bool testsGoOn() {
        return _testsStarted != MonoTime.init && (_box.full || MonoTime.currTime - _testsStarted > TESTS_END_TIME);
    }

    /// the exit code of dub; int.min if it was cancelled or didn't start
    @property int exitCode() const { return _exitCode; }

    private bool _abandoned;
    /// the workspace was closed (#784): the build goes on to its end, but nothing is logged or reported. It isn't killed:
    /// the compiler started by dub would go on, and a next build could write the same files
    void abandon() {
        _abandoned = true;
        _listener = null;
        ended = null;
    }

    /// kills dub, without waiting for its end: the IDE closes
    void kill() {
        abandon();
        if (_extprocess)
            _extprocess.kill();
    }

    /// ditto, and waits for its end, at most `timeout`: it can't write files any more; false if it still runs
    bool killAndWait(Duration timeout) {
        kill();
        if (!_extprocess || _extprocess.state == ExternalProcessState.None)
            return true;
        immutable MonoTime end = MonoTime.currTime + timeout;
        while (!_extprocess.hasExited()) {
            if (MonoTime.currTime > end)
                return false;
            Thread.sleep(10.msecs);
        }
        return true;
    }

    /// returns description of background operation to show in status line
    override @property dstring description() { return _description; }
    /// returns icon of background operation to show in status line
    override @property string icon() { return "folder"; }
    /// update background operation status
    override void update() {
        scope(exit)pollText();
        ExternalProcessState state = _extprocess.state;
        if (state == ExternalProcessState.None) {
            if (_abandoned || _cancelRequested) { // before it started
                _finished = true;
                return;
            }
            import dlangui.core.files;
            string exepath = findExecutablePath(_executable);
            if (!exepath) {
                _box.writeText(trMsg("MSG_BUILDER_FAILED") ~ ": "d ~ _executable.to!dstring ~ "\n"d);
                _finished = true;
                destroy(_extprocess);
                _extprocess = null;
                return;
            }

            _log.clear();
            char[] program = exepath.dup;
            char[][] params;
            char[] dir = _project.dir.dup;

            {
                // dub
                if (_buildOp == BuildOperation.Build || _buildOp == BuildOperation.Rebuild) {
                    params ~= "build".dup;
                    if (_buildOp == BuildOperation.Rebuild) {
                        params ~= "--force".dup;
                    }
                    if (!_arch.empty)
                        params ~= ("--arch=" ~ _arch).dup;
                    if (!_toolchain.empty)
                        params ~= ("--compiler=" ~ _toolchain).dup;
                    params ~= "--build-mode=allAtOnce".dup;
                } else if (_buildOp == BuildOperation.Clean) {
                    params ~= "clean".dup;
                } else if (_buildOp == BuildOperation.Run) {
                    if (_projectConfig.type == ProjectConfiguration.Type.Library) {
                        params ~= "test".dup;
                    } else {
                        params ~= "run".dup;
                    }
                } else if (_buildOp.among(BuildOperation.Test, BuildOperation.BuildTests)) {
                    params ~= "test".dup;
                    if (!_arch.empty)
                        params ~= ("--arch=" ~ _arch).dup;
                    if (!_toolchain.empty)
                        params ~= ("--compiler=" ~ _toolchain).dup;
                } else if (_buildOp == BuildOperation.ResolveDependencies) {
                    import dlangide.workspace.selections : SelectionsUpdate;
                    foreach (param; SelectionsUpdate.RESOLVE_PARAMS)
                        params ~= param.dup;
                } else if (_buildOp == BuildOperation.Upgrade) {
                    params ~= "upgrade".dup;
                }

                if (!_buildOp.among(BuildOperation.Clean, BuildOperation.Upgrade, BuildOperation.ResolveDependencies)) {
                    if (string name = _project.embeddedSubpackageName) // else dub takes the main package of the folder
                        params ~= (":" ~ name).dup;
                    if (!_buildOp.among(BuildOperation.Test, BuildOperation.BuildTests)) // tests have a build type of their own
                        params ~= ("--build=" ~ buildType(_buildConfig).dubName).dup;
                    foreach (param; _additionalParams)
                        if (_buildOp != BuildOperation.BuildTests || !hidesTestProgram(param))
                            params ~= param.dup;
                }

                // `dub test` prefers a configuration "unittest" if none is given
                if (_projectConfig.name != ProjectConfiguration.DEFAULT_NAME
                        && !_buildOp.among(BuildOperation.Test, BuildOperation.BuildTests, BuildOperation.ResolveDependencies)) {
                    params ~= "--config=".dup ~ _projectConfig.name;
                }
                if (_buildOp == BuildOperation.BuildTests)
                    params ~= ["--".dup, NO_START_OPTION.dup]; // the last ones: for the test program
            }
            
            _box.writeText(trMsg("MSG_BUILDER_RUNNING", "dir", dir, "command", program ~ " " ~ params.join(' ')) ~ "\n"d);
            state = _extprocess.run(program, params, dir, _box, null);
            if (state != ExternalProcessState.Running) {
                _box.writeText(trMsg("MSG_BUILDER_FAILED") ~ "\n"d);
                _finished = true;
                destroy(_extprocess);
                _extprocess = null;
                return;
            }
        }
        if (_cancelRequested) {
            // the compiler started by dub goes on: until it ends, a next build could write the same files. Waiting for it
            // here would block the UI (#807)
            _extprocess.kill();
            _finished = _extprocess.hasFinished();
            if (!_finished)
                super.update();
            return;
        }
        if (_extprocess.killsChildren) {
            // not poll(): it would wait for a child process that a test has left running
            if (!_extprocess.hasFinished()) {
                if (testsGoOn())
                    _extprocess.kill();
                super.update();
                return;
            }
            state = _extprocess.state;
        } else {
            state = _extprocess.poll();
        }
        if (state == ExternalProcessState.Stopped) {
            _exitCode = _extprocess.result;
            if (_exitCode == 0 && _buildConfig == BuildConfiguration.ProfileGC && !_abandoned
                    && _buildOp.among(BuildOperation.Build, BuildOperation.Rebuild, BuildOperation.Run)) {
                pollText();
                string compiler = compilerWithoutGCProfile(_log.compilerLogText.to!string);
                if (compiler.length)
                    _box.writeText(trMsg("MSG_PROFILE_GC_NEEDS_DMD", "compiler", compiler) ~ "\n"d);
            }
            _box.writeText(trMsg("MSG_BUILDER_FINISHED", "code", _extprocess.result) ~ "\n"d);
            _finished = true;
            return;
        }
        super.update();
    }
    /// called when the operation is over, after the listener, also if it was cancelled or didn't start
    void delegate() ended;

    override void removing() {
        super.removing();
        if (_exitCode != int.min && _listener)
            _listener(_exitCode);
        if (ended)
            ended();
    }
}

