module ddebug.gdb.gdbinterface;

public import ddebug.common.debugger;
import ddebug.common.execution;
import dlangui.core.logger;
import ddebug.common.queue;
import dlangide.builders.extprocess;
import ddebug.gdb.gdbmiparser;
import std.utf;
import std.conv : to;
import std.array : empty;
import ddebug.common.externalterminal : HOLD_SCRIPT, TerminalScript;
import ddebug.common.programenv : commandForLog, gdbEnvironmentCommands;
import std.algorithm : canFind, startsWith, endsWith, equal;
import core.thread;

abstract class ConsoleDebuggerInterface : DebuggerBase, TextWriter {
    protected ExternalProcess _debuggerProcess;

    protected ExternalProcessState runDebuggerProcess(string executable, string[]args, string dir) {
        _debuggerProcess = new ExternalProcess();
        // mago-mi and lldb-mi have no command for the variables: the program gets theirs. GDB: submitInitRequests()
        if (_executableEnvironment.own && (isMagoDebugger || isLldbDebugger)) {
            _debuggerProcess.ownEnvironment = true;
            _debuggerProcess.environment = _executableEnvironment.variables;
        }
        // posted from the reader thread after its last output, so it is handled after that output
        _debuggerProcess.onStdoutFinished = delegate() {
            postRequest(&onDebuggerOutputFinished);
        };
        ExternalProcessState state = _debuggerProcess.run(executable, args, dir, this);
        return state;
    }

    /// the debugger's output ended: it exited or crashed; called on the debugger thread (#656). Not called after
    /// `stop()`, nor while a program that inherited the debugger's stdout still runs.
    protected void onDebuggerOutputFinished() {
    }

    private string[] _stdoutLines;
    private char[] _stdoutBuf;
    /// return true to clear lines list
    protected bool onDebuggerStdoutLines(string[] lines) {
        foreach(line; lines) {
            onDebuggerStdoutLine(line);
        }
        return true;
    }
    protected void onDebuggerStdoutLine(string line) {
    }
    private void onStdoutText(string text) {
        Log.v("onStdoutText: ", text);
        _stdoutBuf ~= text;
        // pass full lines
        int startPos = 0;
        bool fullLinesFound = false;
        for (int i = 0; i < _stdoutBuf.length; i++) {
            if (_stdoutBuf[i] == '\n' || _stdoutBuf[i] == '\r') {
                if (i <= startPos)
                    _stdoutLines ~= "";
                else
                    _stdoutLines ~= _stdoutBuf[startPos .. i].dup;
                fullLinesFound = true;
                if (i + 1 < _stdoutBuf.length) {
                    if ((_stdoutBuf[i] == '\n' && _stdoutBuf[i + 1] == '\r')
                            || (_stdoutBuf[i] == '\r' && _stdoutBuf[i + 1] == '\n'))
                        i++;
                }
                startPos = i + 1;
            }
        }
        if (fullLinesFound) {
            //Log.v("onStdoutText: full lines found");
            for (int i = 0; i + startPos < _stdoutBuf.length; i++)
                _stdoutBuf[i] = _stdoutBuf[i + startPos];
            _stdoutBuf.length = _stdoutBuf.length - startPos;
            if (onDebuggerStdoutLines(_stdoutLines)) {
                _stdoutLines.length = 0;
            }
        }
    }

    bool sendLine(string text) {
        return _debuggerProcess.write(text ~ "\n");
    }

    /// log lines
    override void writeText(dstring text) {
        string text8 = toUTF8(text);
        postRequest(delegate() {
                onStdoutText(text8);
        });
    }

}

interface TextCommandTarget {
    /// send command as a text string
    int sendCommand(string text, int commandId = 0);
    /// reserve next command id
    int reserveCommandId();
}

import std.process;
class GDBInterface : ConsoleDebuggerInterface, TextCommandTarget {

    this() {
        _requests.setTarget(this);
    }

    // last command id
    private int _commandId;

    int reserveCommandId() {
        _commandId++;
        return _commandId;
    }

    int sendCommand(string text, int id = 0) {
        ExternalProcessState state = _debuggerProcess.poll();
        if (state != ExternalProcessState.Running) {
            if (!_stopRequested)
                reportDebuggerEnded(); // it exited or crashed (#656)
            _stopRequested = true;
            return 0;
        }
        if (!id)
            id = reserveCommandId();
        string cmd = to!string(id) ~ text;
        Log.d("GDB command[", id, "]> ", commandForLog(text));
        sendLine(cmd);
        return id;
    }

    Pid terminalPid;
    string externalTerminalTty;

    string startTerminal() {
        if (!_terminalTty.empty)
            return _terminalTty;
        Log.d("Starting terminal ", _terminalExecutable);
        externalTerminalTty = null;
        try {
            _terminalScript = new TerminalScript(HOLD_SCRIPT);
            terminalPid = spawnProcess([_terminalExecutable, "-e", _terminalScript.file]);
            for (int i = 0; i < 80 && !_stopRequested; i++) {
                Thread.sleep(dur!"msecs"(100));
                if (string tty = _terminalScript.read("tty")) {
                    if (tty.startsWith("/")) // else "not a tty"
                        externalTerminalTty = tty;
                    break;
                }
                // some terminal programs end at once and leave the window to a server
                if (terminalPid is null)
                    continue;
                auto res = tryWait(terminalPid);
                if (res.terminated) {
                    terminalPid = Pid.init; // there is no process to kill
                    if (res.status != 0)
                        break;
                }
            }
        } catch (Exception e) {
            Log.e("Failed to start terminal ", e);
        }
        if (externalTerminalTty.length == 0) {
            Log.i("Cannot start terminal");
            killTerminal();
            if (!_stopRequested)
                _callback.onDebuggerMessage("Cannot open an external console with " ~ _terminalExecutable ~ " -e");
        } else {
            Log.i("Terminal: ", externalTerminalTty);
        }
        return externalTerminalTty;
    }

    /// in an external console: files for the script that keeps it open
    private TerminalScript _terminalScript;

    /// the program has ended: the console stays open until the user presses Return
    private void leaveTerminal() {
        if (_terminalScript) {
            _terminalScript.close();
            _terminalScript = null;
        }
        if (terminalPid is null)
            return;
        // takes the exit code when the user closes it, or the process would stay as a zombie
        Pid pid = terminalPid;
        terminalPid = Pid.init;
        auto thread = new Thread(delegate() {
            try {
                wait(pid);
            } catch (Exception e) { // it has ended before
                Log.d("External console: ", e.msg);
            }
        });
        thread.isDaemon = true;
        thread.start();
    }

    void killTerminal() {
        if (!_terminalTty.empty)
            return;
        if (_terminalScript) {
            _terminalScript.kill();
            _terminalScript.close();
            _terminalScript = null;
        }
        if (terminalPid is null)
            return;
        try {
            Log.d("Trying to kill terminal");
            if (!tryWait(terminalPid).terminated) { // the id of an ended one is -2, a group of processes for kill()
                kill(terminalPid, 9);
                Log.d("Waiting for terminal process termination");
                wait(terminalPid);
            }
            terminalPid = Pid.init;
            Log.d("Killed");
        } catch (Exception e) {
            Log.d("Exception while killing terminal", e);
            terminalPid = Pid.init;
        }
    }

    override void startDebugging() {
        Log.d("GDBInterface.startDebugging()");
        string[] debuggerArgs;
        if (!_terminalExecutable.empty || !_terminalTty.empty) {
            externalTerminalTty = startTerminal();
            if (_stopRequested)
                return;
            if (externalTerminalTty.length == 0) {
                //_callback.onResponse(ResponseCode.CannotRunDebugger, "Cannot start terminal");
                _status = ExecutionStatus.Error;
                _stopRequested = true;
                return;
            }
            if (!USE_INIT_SEQUENCE) {
                debuggerArgs ~= "-tty";
                debuggerArgs ~= externalTerminalTty;
            }
        }
        // one argument: lldb-mi takes a separate "mi2" for the program to debug (#722); GDB and mago-mi accept both
        debuggerArgs ~= "--interpreter=mi2";
        debuggerArgs ~= "--silent";
        if (!USE_INIT_SEQUENCE) {
            debuggerArgs ~= "--args";
            debuggerArgs ~= _executableFile;
            foreach(arg; _executableArgs)
                debuggerArgs ~= arg;
        }
        ExternalProcessState state = runDebuggerProcess(_debuggerExecutable, debuggerArgs, _executableWorkingDir);
        Log.i("Debugger process state:", state);
        if (USE_INIT_SEQUENCE) {
            if (state == ExternalProcessState.Running) {
                submitInitRequests();
            } else {
                _status = ExecutionStatus.Error;
                _stopRequested = true;
                return;
            }
        } else {
            if (state == ExternalProcessState.Running) {
                Thread.sleep(dur!"seconds"(1));
                _callback.onProgramLoaded(true, true);
                //sendCommand("-break-insert main");
            } else {
                _status = ExecutionStatus.Error;
                _stopRequested = true;
                return;
            }
        }
    }

    immutable bool USE_INIT_SEQUENCE = true;

    override protected void onDebuggerThreadFinished() {
        Log.d("Debugger thread finished");
        if (_debuggerProcess !is null) {
            Log.d("Killing debugger process");
            _debuggerProcess.kill();
            Log.d("Waiting for debugger process finishing");
            // the end is reported once the debugger has exited (#728): Restart builds the program again at once,
            // and on Windows a program still running holds its executable; this also reaps the process. Up to 1 s:
            // wait() could block on the output readers, and a debugger may ignore the signal
            import core.time : msecs;
            for (int i = 0; i < 20 && !_debuggerProcess.hasExited(); i++)
                Thread.sleep(50.msecs);
            if (!_debuggerProcess.hasExited())
                Log.w("Debugger process is still running after it was killed");
        }
        if (_exitReported)
            leaveTerminal();
        else
            killTerminal();
        Log.d("Sending execution status");
        _callback.onProgramExecutionStatus(this, _status, _exitCode);
    }

    /// true once the end of the program was reported (`onDebugState(stopped)`)
    private bool _exitReported;

    /// `reason`: `unknown` if it was the debugger that ended
    private void reportProgramExited(StateChangeReason reason = StateChangeReason.exited) {
        _exitReported = true;
        _callback.onDebugState(DebuggingState.stopped, reason, null, null);
    }

    /// the debugger exited or crashed while the session went on (mago-mi crashes at the program's exit without
    /// rainers/mago#45): end the session as if the program had exited, or the IDE stays in the debugging state (#656)
    override protected void onDebuggerOutputFinished() {
        if (!_stopRequested)
            reportDebuggerEnded();
    }

    /// the debugger process ended without a stop request: tell the user, end the session (#656)
    private void reportDebuggerEnded() {
        import std.format : format;
        import core.time : msecs;
        if (_exitReported)
            return;
        ExternalProcessState state = _debuggerProcess.poll();
        // the output can end shortly before the process is reported as exited
        for (int i = 0; i < 10 && state == ExternalProcessState.Running; i++) {
            Thread.sleep(50.msecs);
            state = _debuggerProcess.poll();
        }
        string msg = "Debugger process ended unexpectedly";
        if (state == ExternalProcessState.Stopped)
            msg ~= format(" (exit code %d, 0x%08X)", _debuggerProcess.result, cast(uint)_debuggerProcess.result);
        Log.w(msg);
        _callback.onDebuggerMessage(msg);
        _exitCode = -1;
        reportProgramExited(StateChangeReason.unknown);
    }

    bool _threadJoined = false;
    override void stop() {
        if (_stopRequested) {
            Log.w("GDBInterface.stop() - _stopRequested flag already set");
            return;
        }
        _stopRequested = true;
        Log.d("GDBInterface.stop()");
        postRequest(delegate() {
            Log.d("GDBInterface.stop() processing in queue");
            execStop();
        });
        Thread.sleep(dur!"msecs"(200));
        postRequest(delegate() {
        });
        _queue.close();
        if (!_threadJoined) {
            _threadJoined = true;
            if (_threadStarted) {
                try {
                    join();
                } catch (Exception e) {
                    Log.e("Exception while trying to join debugger thread");
                }
            }
        }
    }

    /// start program execution, can be called after program is loaded
    int _startRequestId;
    void execStart() {
        submitRequest("handle SIGUSR1 nostop noprint");
        submitRequest("handle SIGUSR2 nostop noprint");
        _startRequestId = submitExec("-exec-run");
    }

    void execAbort() {
        _startRequestId = submitRequest("-exec-abort");
    }

    /// start program execution, can be called after program is loaded
    int _continueRequestId;
    void execContinue() {
        _continueRequestId = submitExec("-exec-continue");
    }

    /// stop program execution
    int _stopRequestId;
    void execStop() {
        _continueRequestId = submitRequest("-gdb-exit");
    }
    /// the processes of the program by GDB's thread group: more than one if it forks and GDB follows
    private int[string] _programPids;
    /// the thread group of each thread
    private string[string] _threadGroups;
    /// the thread group that ran last, null if GDB hasn't named one
    private string _runningGroup;
    /// it runs; not while it is paused
    private bool _programRuns;
    /// Pause has sent a signal, and the program hasn't stopped since
    private bool _pauseSent;
    /// when it was sent
    private MonoTime _pauseTime;
    /// the program stopped by itself at the same time: that signal still comes when it goes on
    private bool _latePause;
    /// the last command that let the program go on
    private string _lastExec;
    /// mago-mi calls each end "exited-normally", and tells the code only in the message before that
    private string _magoExitCode;

    /// of `stopped` with the reason "exited" or "exited-normally"; -1 if it isn't known
    private int exitCodeOf(string reason, MIValue params) {
        import std.conv : ConvException;
        if (reason.equal("exited-normally") && !isMagoDebugger)
            return 0;
        try {
            if (isMagoDebugger)
                return _magoExitCode.to!int; // negative for e.g. 0xC0000005
            return cast(int)params.getString("exit-code").to!uint(8); // GDB and lldb-mi send octal numbers: 10 is "012"
        } catch (ConvException e) { // not a number: the code isn't known
            return -1;
        }
    }

    /// interrupt execution
    int _pauseRequestId;
    void execPause() {
        version (Posix) {
            // GDB reads no commands while the program runs (target-async is off): it stops the program at the signal, as at
            // Ctrl+C in its console
            if (!isMagoDebugger && !isLldbDebugger) {
                import core.sys.posix.signal : kill, SIGINT;
                if (_pauseSent && MonoTime.currTime - _pauseTime < 1.seconds)
                    return; // pressed twice: the second signal would stop the program again when it goes on
                immutable int pid = programPid;
                if (_programRuns && pid > 1 && kill(pid, SIGINT) == 0) {
                    _pauseSent = true;
                    _pauseTime = MonoTime.currTime;
                    _latePause = false; // this one has to stop it
                }
                return;
            }
        }
        _pauseRequestId = submitRequest("-exec-interrupt", true);
    }

    /// the process that runs, 0 if it isn't known
    private @property int programPid() {
        if (int* pid = _runningGroup in _programPids)
            return *pid;
        foreach (pid; _programPids)
            return pid;
        return 0;
    }

    /// True for the stop by a Pause that came too late (`_latePause`): the program goes on with the last command. The signal
    /// comes before the program has done anything
    private bool skipLatePause(string reason, MIValue params) {
        immutable bool interrupted = reason.equal("signal-received") && params.getString("signal-name").equal("SIGINT");
        immutable bool skip = interrupted && _latePause && _lastExec.length;
        // it can also come after further stops, if another thread has got it
        _latePause = !interrupted && (_latePause || _pauseSent);
        _pauseSent = false;
        if (skip)
            submitRequest(new RepeatedExecRequest(_lastExec, parseFrame(params["frame"])));
        return skip;
    }

    /// the last command again, after a stop that wasn't reported; it is, if the debugger refuses the command
    private class RepeatedExecRequest : GDBRequest {
        private DebugFrame _location;
        this(string cmd, DebugFrame location) {
            super(cmd);
            _location = location;
        }
        override void onError() {
            updateState();
            _callback.onDebugState(DebuggingState.paused, StateChangeReason.exception, _location, null);
        }
    }

    /// a command that lets the program go on: its error is reported, e.g. of Step out in the outermost frame
    private class ExecRequest : GDBRequest {
        this(string cmd) { super(cmd); }
        override void onError() { reportRefused(params); }
    }

    private int submitExec(string command) {
        _lastExec = command;
        auto request = new ExecRequest(command);
        submitRequest(request);
        return request.id;
    }

    private void reportRefused(MIValue error) {
        string msg = error ? error.getString("msg") : null;
        _callback.onResponse(ResponseCode.Fail, msg.length ? msg : "no reason given");
    }

    /// step over
    int _stepOverRequestId;
    void execStepOver(ulong threadId) {
        _stepOverRequestId = submitExec("-exec-next".appendThreadParam(threadId));
    }
    /// step in
    int _stepInRequestId;
    void execStepIn(ulong threadId) {
        _stepInRequestId = submitExec("-exec-step".appendThreadParam(threadId));
    }
    /// step out
    int _stepOutRequestId;
    void execStepOut(ulong threadId) {
        string command = "-exec-finish".appendThreadParam(threadId);
        // GDB leaves the selected frame. Before GDB 13 or so, that is the one whose variables were read last
        if (threadId && !isMagoDebugger && !isLldbDebugger)
            command ~= " --frame 0";
        _stepOutRequestId = submitExec(command);
    }
    /// step one machine instruction, into calls (#652); GDB and mago-mi stop with reason end-stepping-range
    void execStepInstruction(ulong threadId) {
        submitExec("-exec-step-instruction".appendThreadParam(threadId));
    }
    /// step one machine instruction, over calls (#652)
    void execNextInstruction(ulong threadId) {
        submitExec("-exec-next-instruction".appendThreadParam(threadId));
    }

    /// Run to cursor's temporary breakpoint (#727): its number once inserted, until the first stop after its
    /// continue; not one of `_breakpoints` (no Breakpoints panel entry, no hit counts)
    private string _runToNumber;
    /// its continue was sent: the next stop ends the run. Set when sent, not at the reply: upstream mago-mi doesn't
    /// answer `-exec-continue`
    private bool _runToContinued;

    /// continues to `file`:`line` (1-based) (#727): a temporary breakpoint (`-break-insert -t`), then
    /// `-exec-continue`, queued together, so that no other command comes between them (requests are sent one at a
    /// time, the insert's result comes before its prompt). The continue is skipped if the debugger refuses the
    /// breakpoint (its message goes to `DebuggerCallback.onDebuggerMessage()`), the insert while another Run to
    /// cursor hasn't stopped yet
    void execRunToLine(string file, int line) {
        auto insert = new RunToBreakpointRequest(file, line);
        submitRequest(insert);
        submitRequest(new RunToContinueRequest(insert));
    }

    private class RunToBreakpointRequest : GDBRequest {
        string number; // from the result
        this(string file, int line) {
            command = "-break-insert -t " ~ breakpointLocation(file, line);
        }
        override bool beforeSend() {
            // triggered twice before the program ran (the action stays enabled until *running)
            return !_runToNumber.length;
        }
        override void onResult() {
            MIValue bkpt = params ? params["bkpt"] : null;
            number = bkpt ? bkpt.getString("number") : null;
            if (!number.length) {
                Log.w("Run to cursor: no breakpoint number in the -break-insert result");
                return;
            }
            _runToNumber = number;
            _runToContinued = false;
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            Log.d("Run to cursor: breakpoint refused: ", msg);
            if (msg.length)
                _callback.onDebuggerMessage(msg);
            reportRefused(params);
        }
    }

    private class RunToContinueRequest : GDBRequest {
        private RunToBreakpointRequest _insert;
        this(RunToBreakpointRequest insert) {
            command = "-exec-continue";
            _insert = insert;
        }
        override bool beforeSend() {
            // only after its own breakpoint was inserted
            if (!_insert.number.length || _runToNumber != _insert.number)
                return false;
            _runToContinued = true;
            _lastExec = command;
            return true;
        }
        override void onError() {
            // not continued (e.g. the program ended meanwhile)
            if (_runToNumber == _insert.number)
                removeRunToBreakpoint();
            reportRefused(params);
        }
    }

    /// deletes Run to cursor's breakpoint, if there is one; on mago-mi it is disabled instead (#732): mago-mi crashes
    /// at the next continue after a breakpoint inserted while paused is deleted at its own stop (rainers/mago#48).
    /// It stays, disabled, until the session ends
    private void removeRunToBreakpoint() {
        if (_runToNumber.length)
            submitRequest(((isMagoDebugger ? "-break-disable " : "-break-delete ") ~ _runToNumber).dup);
        _runToNumber = null;
        _runToContinued = false;
    }

    /// at a stop after Run to cursor's continue (#727): its breakpoint is deleted, whether the stop is its hit or
    /// not (another breakpoint, a signal), so it doesn't fire later. GDB and lldb-mi delete it at its hit
    /// (`disp="del"`), mago-mi reports `disp="del"` but keeps it (disabled then, #732). Returns whether the stop is
    /// its hit
    private bool endRunToLine(string reason, MIValue params) {
        if (!_runToNumber.length || !_runToContinued)
            return false;
        bool hit = reason.equal("breakpoint-hit") && params.getString("bkptno") == _runToNumber;
        if ((hit && !isMagoDebugger) || reason.startsWith("exited")) {
            _runToNumber = null; // deleted by the debugger, or the program has ended
            _runToContinued = false;
        } else {
            removeRunToBreakpoint();
        }
        return hit;
    }

    private GDBBreakpoint[] _breakpoints;
    private static class GDBBreakpoint {
        Breakpoint bp;
        string number;
        int createRequestId;
        BreakpointState state; // reported to the IDE (#78)
        bool refused;          // GDB refused its -break-insert: no number (a pending insert has none yet either)
        /// the debugger's error for the insert without -f, which a pending insert with -f followed (#745): shown
        /// while the breakpoint isn't bound (e.g. "No source file named x.d."), dropped once it is bound
        string pendingReason;
    }

    /// mago-mi has no breakpoint conditions (#78): `-break-insert -c` and `-break-condition` are unknown to it
    private enum MAGO_NO_CONDITIONS = "conditions are not supported by mago-mi: stops every time";

    /// reports the states of all breakpoints (#78)
    private void reportBreakpointStates() {
        BreakpointState[] states;
        foreach (gdbbp; _breakpoints) {
            BreakpointState st = gdbbp.state;
            // a condition's note or error first; else why it isn't bound yet (#745)
            if (!st.message.length && !st.bound)
                st.message = gdbbp.pendingReason;
            st.unanswered = !gdbbp.number.length && !gdbbp.refused;
            states ~= st;
        }
        if (_callback)
            _callback.onBreakpointStates(states);
    }

    /// takes the address, function and hit count from a `bkpt` tuple (a `-break-insert` result or
    /// `=breakpoint-modified`) (#78)
    private void updateBreakpointState(GDBBreakpoint gdbbp, MIValue bkpt) {
        string addr = bkpt.getString("addr");
        // not in the code yet: <PENDING> (GDB, mago-mi) or all ones (lldb-mi, which also keeps its pending=[...]
        // list once bound) (#745); <MULTIPLE>: in several places (e.g. templates), set
        gdbbp.state.bound = addr.length && addr != "<PENDING>" && addr != "0xffffffffffffffff";
        if (gdbbp.state.bound)
            gdbbp.pendingReason = null; // its location exists: the error no longer applies (#745)
        string func = bkpt.getString("func");
        if (func.length || gdbbp.state.bound)
            gdbbp.state.func = func;
        // mago-mi always reports 0: its hits are counted at its stops
        if (!isMagoDebugger && bkpt["times"])
            gdbbp.state.hitCount = bkpt.getInt("times");
    }

    /// the note or error of a breakpoint's condition: none until the debugger refuses it (#78)
    private string conditionNote(Breakpoint bp) {
        return bp.condition.length && isMagoDebugger ? MAGO_NO_CONDITIONS : null;
    }

    /// `-break-condition` (#78): GDB keeps the old condition if it refuses the new one
    class BreakpointConditionRequest : GDBRequest {
        GDBBreakpoint gdbbp;
        this(GDBBreakpoint gdbbp, string condition) {
            this.gdbbp = gdbbp;
            // quoted: GDB's MI parser splits the arguments and drops the quotes of string literals (GDB 11+)
            command = "-break-condition " ~ gdbbp.number ~ (condition.length ? " " ~ quoteMIString(condition) : "");
        }
        override void onResult() {
            gdbbp.state.message = null;
            reportBreakpointStates();
        }
        override void onError() {
            gdbbp.state.message = params ? params.getString("msg") : null;
            reportBreakpointStates();
        }
    }
    private GDBBreakpoint findBreakpoint(Breakpoint bp) {
        foreach(gdbbp; _breakpoints) {
            if (gdbbp.bp.id == bp.id)
                return gdbbp;
        }
        return null;
    }

    private void removeBreakpointItem(GDBBreakpoint gdbbp) {
        import std.algorithm : remove, countUntil;
        ptrdiff_t i = _breakpoints.countUntil!(a => a is gdbbp);
        if (i >= 0)
            _breakpoints = _breakpoints.remove(i);
    }

    private GDBBreakpoint findBreakpointByNumber(string number) {
        if (number.empty)
            return null;
        foreach(gdbbp; _breakpoints) {
            if (gdbbp.number.equal(number))
                return gdbbp;
        }
        return null;
    }

    static string quotePathIfNeeded(string s) {
        char[] buf;
        buf.assumeSafeAppend();
        bool hasSpaces = false;
        for(uint i = 0; i < s.length; i++) {
            if (s[i] == ' ')
                hasSpaces = true;
        }
        if (hasSpaces)
            buf ~= '\"';
        for(uint i = 0; i < s.length; i++) {
            char ch = s[i];
            if (ch == '\t')
                buf ~= "\\t";
            else if (ch == '\n')
                buf ~= "\\n";
            else if (ch == '\r')
                buf ~= "\\r";
            else if (ch == '\\')
                buf ~= "\\\\";
            else 
                buf ~= ch;
        }
        if (hasSpaces)
            buf ~= '\"';
        return buf.dup;
    }

    /// the text for `-exec-arguments` (#894): GDB and mago-mi don't read it as MI strings. On Windows it is the program's
    /// command line, on other systems GDB's shell splits it (and would replace `$` and `*`); lldb-mi reads double quotes.
    /// Redirections (`< input.txt`) work with GDB, if the operator is an argument of its own
    static string programArguments(const string[] args, bool windows, bool lldb) {
        import std.array : join, replace;
        import std.process : escapeWindowsArgument;
        string[] res;
        foreach (a; args) {
            string arg = a.replace("\r\n", " ").replace("\n", " ").replace("\r", " "); // the rest would be another command
            if (windows)
                res ~= arg.length && !arg.canFind!(c => c == ' ' || c == '\t' || c == '"') ? arg
                    : escapeWindowsArgument(arg).idup;
            else if (lldb)
                res ~= quotePathIfNeeded(arg);
            else if (["<", ">", ">>", "2>", "2>>", "2>&1"].canFind(arg))
                res ~= arg;
            else // fish reads \\ in single quotes as one backslash, sh as two
                res ~= "'" ~ arg.replace("'", "\0").replace(`\`, `'"\\"'`).replace("\0", `'"'"'`) ~ "'";
        }
        return res.join(" ");
    }

    unittest {
        string[] args = ["-x", "a b", "", `C:\d d\`, `q"u`, "it's", "$HOME", "*"];
        assert(programArguments(args, true, false) == `-x "a b" "" "C:\d d\\" "q\"u" it's $HOME *`, programArguments(args, true, false));
        assert(programArguments(args, false, false) == `'-x' 'a b' '' 'C:'"\\"'d d'"\\"'' 'q"u' 'it'"'"'s' '$HOME' '*'`);
        assert(programArguments(["<", "a b", "2>&1", "<b>", "x\r\n-gdb-exit"], false, false) == `< 'a b' 2>&1 '<b>' 'x -gdb-exit'`);
        assert(programArguments(["x\n-gdb-exit"], true, false) == `"x -gdb-exit"`);
        assert(programArguments(["-x", "a b"], false, true) == `-x "a b"`);
        version (Posix) {
            // as GDB's shell reads it
            import std.process : executeShell;
            assert(executeShell(`printf '%s\n' ` ~ programArguments(args, false, false)).output
                == "-x\na b\n\nC:\\d d\\\nq\"u\nit's\n$HOME\n*\n");
        }
        version (Windows) {
            import core.stdc.wchar_ : wcslen;
            import core.sys.windows.shellapi : CommandLineToArgvW;
            import core.sys.windows.winbase : LocalFree;
            import std.utf : toUTF16z;
            int count;
            wchar** list = CommandLineToArgvW(("a.exe " ~ programArguments(args, true, false)).toUTF16z, &count);
            scope (exit) LocalFree(list);
            assert(count == args.length + 1);
            foreach (i, arg; args)
                assert(list[i + 1][0 .. wcslen(list[i + 1])].to!string == arg);
        }
    }

    /// the location for `-break-insert`: the quotes are around the file and the line together, GDB and mago-mi refuse a line
    /// after them (#888)
    static string breakpointLocation(string file, int line) {
        import std.string : indexOfAny;
        string location = file ~ ":" ~ to!string(line);
        return location.indexOfAny(" \"'\t") >= 0 ? quoteMIString(location) : quotePathIfNeeded(location);
    }

    unittest {
        assert(breakpointLocation("/src/app.d", 7) == "/src/app.d:7");
        assert(breakpointLocation(`C:\src\app.d`, 7) == `C:\\src\\app.d:7`);
        assert(breakpointLocation(`C:\my src\app.d`, 7) == `"C:\\my src\\app.d:7"`);
        assert(breakpointLocation(`/a"b c/app.d`, 7) == `"/a\"b c/app.d:7"`);
        assert(breakpointLocation("/a b\n\r\tc/app.d", 7) == `"/a b\n\r\tc/app.d:7"`);
    }

    /// `-break-insert`. A location without code yet (a DLL or shared library loaded later) is refused; then it is
    /// inserted again with -f, as a pending breakpoint, set when the library is loaded, and the first error is kept
    /// to show why it isn't bound (#745). With -f only, a location that never gets code (a file outside the program,
    /// a mistyped line) would be pending without a word. lldb-mi doesn't refuse it: with `breakpoint pending on` it
    /// sets a pending breakpoint already without -f.
    class AddBreakpointRequest : GDBRequest {
        GDBBreakpoint gdbbp;
        private bool _sentEnabled;     // as inserted: changes made before the result are sent with it (#78)
        private string _sentCondition;
        private bool _pending;         // with -f: the second insert (#745)
        this(Breakpoint bp) { 
            gdbbp = new GDBBreakpoint();
            gdbbp.bp = bp;
            gdbbp.state.id = bp.id;
            gdbbp.state.message = conditionNote(bp);
            _breakpoints ~= gdbbp;
            setCommand();
        }
        /// the insert with -f after the debugger refused the one without it
        private this(GDBBreakpoint gdbbp) {
            this.gdbbp = gdbbp;
            _pending = true;
            setCommand();
        }
        private void setCommand() {
            Breakpoint bp = gdbbp.bp;
            _sentEnabled = bp.enabled;
            _sentCondition = isMagoDebugger ? null : bp.condition;
            char[] cmd;
            cmd ~= "-break-insert ";
            if (_pending)
                cmd ~= "-f ";
            if (!bp.enabled)
                cmd ~= "-d "; // create disabled
            if (bp.condition.length && !isMagoDebugger)
                cmd ~= "-c " ~ quoteMIString(bp.condition) ~ " "; // (#78)
            cmd ~= breakpointLocation(bp.fullFilePath, bp.line);
            command = cmd.dup; 
        }

        override void onResult() {
            if (MIValue bkpt = params["bkpt"]) {
                string number = bkpt.getString("number");
                gdbbp.number = number;
                Log.d("GDB number for breakpoint " ~ gdbbp.bp.id.to!string ~ " assigned is " ~ number);
                updateBreakpointState(gdbbp, bkpt);
                // changed while the insert was on its way (#78): removed, switched, another condition
                import std.algorithm : canFind;
                if (!_breakpoints.canFind!(a => a is gdbbp)) {
                    if (number.length)
                        submitRequest(("-break-delete " ~ number).dup);
                    return;
                }
                if (number.length && gdbbp.bp.enabled != _sentEnabled)
                    submitRequest(((gdbbp.bp.enabled ? "-break-enable " : "-break-disable ") ~ number).dup);
                if (number.length && !isMagoDebugger && gdbbp.bp.condition != _sentCondition)
                    submitRequest(new BreakpointConditionRequest(gdbbp, gdbbp.bp.condition));
            }
            reportBreakpointStates();
        }

        override void onError() {
            string msg = params ? params.getString("msg") : null;
            import std.algorithm : canFind;
            if (!_pending && _breakpoints.canFind!(a => a is gdbbp)) {
                // maybe a location without code yet: again with -f, the error kept for the panel (#745). Before
                // the other waiting requests: at the start, -exec-run is queued after the inserts, and the library
                // may be loaded and run before a later insert would arrive
                gdbbp.pendingReason = msg;
                _requests.submitFirst(new AddBreakpointRequest(gdbbp));
                return;
            }
            // refused also with -f, e.g. for a condition GDB can't evaluate there: the breakpoint isn't set (no
            // number); or removed meanwhile
            gdbbp.refused = true;
            gdbbp.state.bound = false;
            gdbbp.pendingReason = null;
            gdbbp.state.message = msg;
            reportBreakpointStates();
        }
    }

    /// update list of breakpoints
    void setBreakpoints(Breakpoint[] breakpoints) {
        char[] breakpointsToDelete;
        char[] breakpointsToEnable;
        char[] breakpointsToDisable;
        // checking for removed breakpoints
        for (int i = cast(int)_breakpoints.length - 1; i >= 0; i--) {
            bool found = false;
            foreach(bp; breakpoints)
                if (bp.id == _breakpoints[i].bp.id) {
                    found = true;
                    break;
                }
            if (!found) {
                // read the number before the later entries are shifted over this slot: after the shift it is the
                // next breakpoint's; none if GDB refused it or hasn't answered its insert yet (#78)
                if (_breakpoints[i].number.length) {
                    if (breakpointsToDelete.length)
                        breakpointsToDelete ~= ",";
                    breakpointsToDelete ~= _breakpoints[i].number;
                }
                for (int j = i; j < _breakpoints.length - 1; j++)
                    _breakpoints[j] = _breakpoints[j + 1];
                _breakpoints.length = _breakpoints.length - 1;
            }
        }
        // checking for added or updated breakpoints
        foreach(bp; breakpoints) {
            GDBBreakpoint existing = findBreakpoint(bp);
            if (existing && existing.bp.condition != bp.condition) {
                if (existing.refused) {
                    // GDB refused it (e.g. for its condition): inserted again with the new one (#78)
                    removeBreakpointItem(existing);
                    existing = null;
                } else {
                    existing.bp.condition = bp.condition;
                    if (isMagoDebugger) {
                        existing.state.message = conditionNote(bp);
                        reportBreakpointStates();
                    } else if (existing.number.length) {
                        submitRequest(new BreakpointConditionRequest(existing, bp.condition));
                    } // else its insert is on its way: sent with its result
                }
            }
            if (!existing) {
                submitRequest(new AddBreakpointRequest(bp));
            } else {
                if (bp.enabled && !existing.bp.enabled) {
                    if (existing.number.length) {
                        if (breakpointsToEnable.length)
                            breakpointsToEnable ~= ",";
                        breakpointsToEnable ~= existing.number;
                    }
                    existing.bp.enabled = true;
                } else if (!bp.enabled && existing.bp.enabled) {
                    if (existing.number.length) {
                        if (breakpointsToDisable.length)
                            breakpointsToDisable ~= ",";
                        breakpointsToDisable ~= existing.number;
                    }
                    existing.bp.enabled = false;
                }
            }
        }
        if (breakpointsToDelete.length) {
            Log.d("Deleting breakpoints: " ~ breakpointsToDelete);
            submitRequest(("-break-delete " ~ breakpointsToDelete).dup);
        }
        if (breakpointsToEnable.length) {
            Log.d("Enabling breakpoints: " ~ breakpointsToEnable);
            submitRequest(("-break-enable " ~ breakpointsToEnable).dup);
        }
        if (breakpointsToDisable.length) {
            Log.d("Disabling breakpoints: " ~ breakpointsToDisable);
            submitRequest(("-break-disable " ~ breakpointsToDisable).dup);
        }
    }


    // ~message
    void handleStreamLineCLI(string s) {
        Log.d("GDB CLI: ", s);
        if (s.length >= 2 && s.startsWith('\"') && s.endsWith('\"'))
            s = parseCString(s);
        _callback.onDebuggerMessage(s);
    }

    // @message
    void handleStreamLineProgram(string s) {
        Log.d("GDB program stream: ", s);
        //_callback.onDebuggerMessage(s);
    }

    // &message
    void handleStreamLineGDBDebug(string s) {
        Log.d("GDB internal debug message: ", s);
    }

    long _stoppedThreadId = 0;

    // *stopped,reason="exited-normally"
    // *running,thread-id="all"
    // *asyncclass,result
    void handleExecAsyncMessage(uint token, string s) {
        string msgType = parseIdentAndSkipComma(s);
        AsyncClass msgId = asyncByName(msgType);
        if (msgId == AsyncClass.other)
            Log.d("GDB WARN unknown async class type: ", msgType);
        MIValue params = parseMI(s);
        if (!params) {
            Log.e("Failed to parse exec state params");
            return;
        }
        Log.v("GDB async *[", token, "] ", msgType, " params: ", params.toString);
        string reason = params.getString("reason");
        if (msgId == AsyncClass.running || msgId == AsyncClass.stopped)
            _programRuns = msgId == AsyncClass.running;
        if (msgId == AsyncClass.stopped && skipLatePause(reason, params))
            return;
        if (msgId == AsyncClass.running) {
            _runs++;
            if (string* group = params.getString("thread-id") in _threadGroups) // "all" isn't there
                _runningGroup = *group;
            _callback.onDebugState(DebuggingState.running, StateChangeReason.unknown, null, null);
        } else if (msgId == AsyncClass.stopped) {
            DebugFrame location = parseFrame(params["frame"]);
            _stoppedThreadId = params.getUlong("thread-id", 0);
            Breakpoint bp = null;
            if (endRunToLine(reason, params)) {
                // Run to cursor's breakpoint (#727): no breakpoint of the IDE
                updateState();
                _callback.onDebugState(DebuggingState.paused, StateChangeReason.breakpointHit, location, bp);
            } else if (reason.equal("end-stepping-range") || reason.equal("function-finished")) {
                // function-finished: the stop after Step out (-exec-finish, #725)
                updateState();
                _callback.onDebugState(DebuggingState.paused, StateChangeReason.endSteppingRange, location, bp);
            } else if (reason.equal("breakpoint-hit")) {
		        Log.v("handling breakpoint-hit");
                if (GDBBreakpoint gdbbp = findBreakpointByNumber(params.getString("bkptno"))) {
                    bp = gdbbp.bp;
                    if (isMagoDebugger) { // GDB reports its hits with =breakpoint-modified (#78)
                        gdbbp.state.hitCount++;
                        reportBreakpointStates();
                    }
                    if (!location && bp) {
                        location = new DebugFrame();
                        location.fillMissingFields(bp);
                    }
                }
                //_requests.targetIsReady();
                updateState();
                _callback.onDebugState(DebuggingState.paused, StateChangeReason.breakpointHit, location, bp);
            } else if (reason.equal("signal-received") || reason.equal("exception-received")) {
                // exception-received: lldb-mi's crash stop, without a frame (#725)
                //_requests.targetIsReady();
                if (location)
                    location.signal = params.getString("signal-name");
                updateState();
                _callback.onDebugState(DebuggingState.paused, StateChangeReason.exception, location, bp);
            } else if (reason.equal("exited-normally")) {
                _exitCode = exitCodeOf(reason, params);
                Log.i("Program exited. Exit code ", _exitCode);
                reportProgramExited();
            } else if (reason.equal("exited")) {
                _exitCode = exitCodeOf(reason, params);
                Log.i("Program exited. Exit code ", _exitCode);
                reportProgramExited();
            } else if (reason.equal("exited-signalled")) {
                _exitCode = -2; //params.getInt("exit-code");
                string signalName = params.getString("signal-name");
                string signalMeaning = params.getString("signal-meaning");
                Log.i("Program exited by signal. Signal code: ", signalName, " Signal meaning: ", signalMeaning);
                reportProgramExited();
            } else if (location) {
                // other reasons with a frame pause the program too (#725): location-reached, watchpoint triggers,
                // solib-event, fork, exec, syscalls, a stop without a reason
                Log.d("GDB stop reason `", reason, "`: handled as a pause");
                updateState();
                _callback.onDebugState(DebuggingState.paused, StateChangeReason.unknown, location, bp);
            } else {
                _exitCode = -1;
                reportProgramExited();
            }
        } else {
	        Log.e("unknown async type `", msgType, "`");
        }
    }

    int _stackListLocalsRequest;
    DebugThreadList _currentState;
    void updateState() {
        _currentState = null;
        submitRequest(new ThreadInfoRequest());
    }

    // +asyncclass,result
    void handleStatusAsyncMessage(uint token, string s) {
        string msgType = parseIdentAndSkipComma(s);
        AsyncClass msgId = asyncByName(msgType);
        if (msgId == AsyncClass.other)
            Log.d("GDB WARN unknown async class type: ", msgType);
        Log.v("GDB async +[", token, "] ", msgType, " params: ", s);
    }

    // =asyncclass,result
    void handleNotifyAsyncMessage(uint token, string s) {
        string msgType = parseIdentAndSkipComma(s);
        AsyncClass msgId = asyncByName(msgType);
        if (msgId == AsyncClass.other)
            Log.d("GDB WARN unknown async class type: ", msgType);
        Log.v("GDB async =[", token, "] ", msgType, " params: ", s);
        if (msgType == "thread-group-exited") {
            MIValue params = parseMI(s);
            _magoExitCode = params ? params.getString("exit-code") : null;
            if (params)
                _programPids.remove(params.getString("id"));
        }
        if (msgType == "thread-created") {
            if (MIValue params = parseMI(s))
                _threadGroups[params.getString("id")] = params.getString("group-id");
        }
        if (msgType == "thread-group-started") {
            MIValue params = parseMI(s);
            string pid = params ? params.getString("pid") : null;
            if (params)
                _programPids[params.getString("id")] = params.getInt("pid");
            if (pid.length && _terminalScript)
                _terminalScript.write("program", pid); // for Ctrl+C
        }
        if (msgType == "breakpoint-modified") { // e.g. hit: its new hit count (#78)
            MIValue params = parseMI(s);
            MIValue bkpt = params ? params["bkpt"] : null;
            if (bkpt)
                if (GDBBreakpoint gdbbp = findBreakpointByNumber(bkpt.getString("number"))) {
                    updateBreakpointState(gdbbp, bkpt);
                    reportBreakpointStates();
                }
        }
    }

    // ^resultClass,result
    void handleResultMessage(uint token, string s) {
        Log.v("GDB result ^[", token, "] ", s);
        string msgType = parseIdentAndSkipComma(s);
        ResultClass msgId = resultByName(msgType);
        if (msgId == ResultClass.other)
            Log.d("GDB WARN unknown result class type: ", msgType);
        MIValue params = parseMI(s);
        Log.v("GDB result ^[", token, "] ", msgType, " params: ", (params ? params.toString : "unparsed: " ~ s));
        if (_requests.handleResult(token, msgId, params)) {
            // handled using result list
        } else {
            Log.w("received results for unknown request");
        }
    }

    GDBRequestList _requests;
    /// submit single request or request chain
    void submitRequest(GDBRequest[] requests ... ) {
        for (int i = 0; i + 1 < requests.length; i++)
            requests[i].chain(requests[i + 1]);
        _requests.submit(requests[0]);
    }

    /// submit simple text command request
    int submitRequest(string text, bool forceNoWaitDebuggerReady = false) {
        auto request = new GDBRequest(text);
        _requests.submit(request, forceNoWaitDebuggerReady);
        return request.id;
    }

    /// request stack trace and local vars for thread and frame
    void requestDebugContextInfo(ulong threadId, int frame) {
        Log.d("requestDebugContextInfo threadId=", threadId, " frame=", frame);
        submitRequest(new StackListFramesRequest(threadId, frame));
    }

    private int initRequestsSuccessful = 0;
    private int initRequestsError = 0;
    private int initRequestsWarnings = 0;
    private int totalInitRequests = 0;
    private int finishedInitRequests = 0;
    class GDBInitRequest : GDBRequest {
        bool _mandatory;
        this(string cmd, bool mandatory) { 
            command = cmd; 
            _mandatory = mandatory;
            totalInitRequests++;
        }

        override void onOtherResult() {
            initRequestsSuccessful++;
            finishedInitRequests++;
            checkFinished();
        }
        
        override void onResult() {
            initRequestsSuccessful++;
            finishedInitRequests++;
            checkFinished();
        }

        /// called if resultClass is error
        override void onError() {
            if (_mandatory) {
                // why the program doesn't start (#894)
                string msg = params ? params.getString("msg") : null;
                if (msg.length && !initRequestsError)
                    _callback.onDebuggerMessage(msg);
                initRequestsError++;
            } else
                initRequestsWarnings++;
            finishedInitRequests++;
            checkFinished();
        }

        void checkFinished() {
            if (initRequestsError)
                initRequestsCompleted(false);
            else if (finishedInitRequests == totalInitRequests)
                initRequestsCompleted(true);
        }
    }

    /// true if the program runs in the IDE terminal's pseudo console through mago-mi (#508)
    @property bool usesTerminalPseudoConsole() {
        version (Windows) {
            import ddebug.common.conpty : isPseudoConsoleDevice;
            return isMagoDebugger && isPseudoConsoleDevice(externalTerminalTty);
        } else {
            return false;
        }
    }

    /// asks mago-mi for its features; if it supports pseudo consoles, sets the tty request to the terminal's pipes
    class TerminalFeaturesRequest : GDBInitRequest {
        private GDBInitRequest _tty;
        this(GDBInitRequest tty) {
            super("-list-features", false);
            _tty = tty;
        }
        override void onResult() {
            version (Windows) {
                import ddebug.common.conpty : findPseudoConsoleHost, PseudoConsoleHost;
                if (!hasMIFeature(params, "pseudo-console")) {
                    Log.i("mago-mi doesn't support pseudo consoles: the program gets a console window");
                } else if (PseudoConsoleHost host = findPseudoConsoleHost(externalTerminalTty)) {
                    string error;
                    string spec = host.openDebuggerConsole(error);
                    if (spec.empty)
                        Log.e("Cannot create the pipes of the terminal's pseudo console: ", error);
                    else
                        _tty.command = "-inferior-tty-set " ~ quoteMIString("pseudo-console:" ~ spec);
                }
            }
            super.onResult();
        }
    }

    /// a quoted MI c-string; in one line: the rest after a line break would be a command of its own
    static string quoteMIString(string s) {
        import std.array : replace;
        return "\"" ~ s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\n", `\n`).replace("\r", `\r`)
            .replace("\t", `\t`) ~ "\"";
    }

    void initRequestsCompleted(bool successful = true) {
        Log.d("Init sequence complection result: ", successful);
        if (successful) {
            // ok
            _callback.onProgramLoaded(true, true);
        } else {
            // error
            _requests.cancelPendingRequests();
            _status = ExecutionStatus.Error;
            _stopRequested = true;
        }
    }

    void submitInitRequests() {
        initRequestsSuccessful = 0;
        initRequestsError = 0;
        totalInitRequests = 0;
        initRequestsWarnings = 0;
        finishedInitRequests = 0;
        submitRequest(new GDBInitRequest("-environment-cd " ~ quotePathIfNeeded(_executableWorkingDir), true));
        if (usesTerminalPseudoConsole) {
            // mago-mi creates the program and its pseudo console on the terminal's pipes if it supports it (#508),
            // else the program gets a console window; the tty request is sent after the features are known, and
            // before -file-exec-and-symbols, which launches the program
            auto tty = new GDBInitRequest("-inferior-tty-set external-console", true);
            submitRequest(new TerminalFeaturesRequest(tty));
            submitRequest(tty);
        } else if (externalTerminalTty)
            submitRequest(new GDBInitRequest("-inferior-tty-set " ~ quotePathIfNeeded(externalTerminalTty), true));
        
        //submitRequest(new GDBInitRequest("-enable-pretty-printing", false));
        // lldb-mi: pending breakpoints also without -f (Run to cursor in a library loaded later); GDB applies it only
        // to its console `break` command: there -break-insert -f makes them (#745)
        submitRequest(new GDBInitRequest("-gdb-set breakpoint pending on", false));
        submitRequest(new GDBInitRequest("-gdb-set print object on", false));
        submitRequest(new GDBInitRequest("-gdb-set print sevenbit-strings on", false));
        submitRequest(new GDBInitRequest("-gdb-set host-charset UTF-8", false));
        //11-gdb-set target-charset WINDOWS-1252
        //12-gdb-set target-wide-charset UTF-16
        //13source .gdbinit
        submitRequest(new GDBInitRequest("-gdb-set target-async off", false));
        submitRequest(new GDBInitRequest("-gdb-set auto-solib-add on", false));
        if (_executableArgs.length) {
            version (Windows)
                enum bool windows = true;
            else
                enum bool windows = false;
            submitRequest(new GDBInitRequest("-exec-arguments "
                ~ programArguments(_executableArgs, windows, isLldbDebugger), true));
        }
        if (!isMagoDebugger && !isLldbDebugger) {
            string[] notExact; // the IDE has told the user
            foreach (command; gdbEnvironmentCommands(_executableEnvironment, environment.toAA, notExact))
                submitRequest(new GDBInitRequest(command, false));
        }
        submitRequest(new GDBInitRequest("-file-exec-and-symbols " ~ quotePathIfNeeded(_executableFile), true));

        //debuggerArgs ~= _executableFile;
        //foreach(arg; _executableArgs)
        //    debuggerArgs ~= arg;
        //ExternalProcessState state = runDebuggerProcess(_debuggerExecutable, debuggerArgs, _executableWorkingDir);
        //17-gdb-show language
        //18-gdb-set language c
        //19-interpreter-exec console "p/x (char)-1"
        //20-data-evaluate-expression "sizeof (void*)"
        //21-gdb-set language auto

    }

    class ThreadInfoRequest : GDBRequest {
        this() { command = "-thread-info"; }
        override void onResult() {
            _currentState = parseThreadList(params);
			if (_currentState) {
                // TODO
                Log.d("Thread list is parsed");
                if (!_currentState.currentThreadId)
                	_currentState.currentThreadId = _stoppedThreadId;
                submitRequest(new StackListFramesRequest(_currentState.currentThreadId, 0));
            }
        }
    }

    class StackListFramesRequest : GDBRequest {
        private ulong _threadId;
        private int _frameId;
        this(ulong threadId, int frameId) {
            _threadId = threadId;
            _frameId = frameId;
            if (!_threadId)
                _threadId = _currentState ? _currentState.currentThreadId : 0;
            command = "-stack-list-frames --thread " ~ to!string(_threadId); 
        }
        override void onResult() {
            DebugStack stack = parseStack(params);
            if (stack) {
                // TODO
                Log.d("Stack frames list is parsed: " ~ to!string(stack));
                if (_currentState) {
                    if (DebugThread currentThread = _currentState.findThread(_threadId)) {
                        currentThread.stack = stack;
                        Log.d("Setting stack frames for current thread");
                    }
                    // GDB rejects a frame the stack doesn't have (no context would come): the top frame then, and
                    // the context reports the frame used (#673)
                    submitRequest(new LocalVariableListRequest(_threadId, frameOrTop(_frameId, stack.length)));
                }
            }
        }
    }

    class LocalVariableListRequest : GDBRequest {
        ulong _threadId;
        int _frameId;
        bool _localsOnly;
        this(ulong threadId, int frameId, bool localsOnly = false) {
            _threadId = threadId;
            _frameId = frameId;
            _localsOnly = localsOnly;
            // -stack-list-variables returns function parameters and local variables, -stack-list-locals only locals
            if (localsOnly)
                command = "-stack-list-locals --thread " ~ to!string(_threadId) ~ " --frame " ~ to!string(_frameId) ~ " 1";
            else
                command = "-stack-list-variables --thread " ~ to!string(_threadId) ~ " --frame " ~ to!string(_frameId) ~ " --all-values";
        }
        override void onError() {
            // debugger without -stack-list-variables support: retry with locals only
            if (!_localsOnly)
                submitRequest(new LocalVariableListRequest(_threadId, _frameId, true));
        }
        override void onResult() {
            DebugVariableList variables = parseVariableList(params, _localsOnly ? "locals" : "variables");
            if (variables) {
                // TODO
                Log.d("Variable list is parsed: " ~ to!string(variables));
                if (_currentState) {
                    if (DebugThread currentThread = _currentState.findThread(_threadId)) {
                        if (currentThread.length > 0) {
                            if (_frameId >= currentThread.length)
                                _frameId = 0;
                            currentThread[_frameId].locals = variables;
                            Log.d("Setting variables for current thread top frame");
                            resetVariableObjects(variables);
                            _callback.onDebugContextInfo(_currentState.clone(), _threadId, _frameId);
                            // then their types and numbers of children, from variable objects (mago-mi: since #639;
                            // none after an older build reported no children: it would only make each stop slower)
                            ulong generation = variables.generation;
                            ulong threadId = _threadId;
                            int frameId = _frameId;
                            // then the watch expressions in the same frame (#650)
                            void evaluateWatches() {
                                if (generation == _varGeneration)
                                    createWatchObjects(threadId, frameId);
                            }
                            if (!_noVariableChildren)
                                createVariableObjects(_threadId, _frameId, variables, delegate() {
                                    if (isMagoDebugger && reportsNoChildren(variables.variables)) {
                                        Log.w("mago-mi reports no children of variables (an older build): "
                                            ~ "no more variable objects in this session (#639)");
                                        _noVariableChildren = true;
                                    }
                                    if (generation != _varGeneration)
                                        return;
                                    DebugVariable[] copies;
                                    foreach (v; variables.variables)
                                        copies ~= new DebugVariable(v);
                                    _callback.onVariableInfo(generation, copies);
                                    evaluateWatches();
                                });
                            else
                                evaluateWatches();
                        }
                    }
                }
            }
        }
    }

    // Variables as a tree (#637): a GDB/MI variable object for each local of the frame shown, created when its
    // variables are listed (the previous ones are deleted); their children get variable objects when requested.

    /// the most children listed for a variable; more are shown as one "..." item
    enum MAX_VARIABLE_CHILDREN = 1000;

    private static struct VarObjInfo {
        string varObj; // the variable object's name in GDB
        string expr;   // a D expression for its value, null if there is none (base class parts)
        string type;
        string base;   // what the names of its fields are added to: for the part of a base class the object (#923)
        /// for the part of a base class: the names in the derived classes. `c.name` is one of those, not a field of the part
        string[] hiding;
    }
    /// variable objects of the current variables, by `DebugVariable.id`
    private VarObjInfo[string] _varObjects;
    /// variable objects created with -var-create: deleting them deletes their children
    private string[] _rootVarObjects;
    /// increased when the variables are replaced: children requests for older ones are not answered
    private ulong _varGeneration;
    /// true after the debugger reported no children for compound values (an older mago-mi, #639)
    private bool _noVariableChildren;

    /// deletes the variable objects of the previous variables, starts a new generation for `variables` and sets
    /// their ids
    private void resetVariableObjects(DebugVariableList variables) {
        foreach (name; _rootVarObjects)
            submitRequest("-var-delete " ~ name);
        _rootVarObjects = null;
        _varObjects = null;
        _varGeneration++;
        variables.generation = _varGeneration;
        bool[string] ids;
        bool[string] duplicates = duplicateNames(variables.variables);
        foreach (v; variables.variables) {
            v.numChildren = -1; // known from its variable object
            // the debugger may find either of two locals with the same name (#650)
            v.expr = v.name in duplicates ? null : v.name;
            // the same name twice: locals of two scopes, e.g. two foreach loops, in a build without lexical blocks
            v.id = v.name;
            for (int n = 2; v.id in ids; n++)
                v.id = v.name ~ "#" ~ to!string(n);
            ids[v.id] = true;
        }
    }

    /// creates variable objects for the locals of a frame (after `resetVariableObjects`): sets their types and
    /// numbers of children, then calls `done`
    private void createVariableObjects(ulong threadId, int frameId, DebugVariableList variables, void delegate() done) {
        size_t pending = variables.variables.length;
        if (!pending) {
            done();
            return;
        }
        bool[string] duplicates = duplicateNames(variables.variables);
        foreach (v; variables.variables) {
            if (v.name in duplicates) {
                // -var-create finds one of them by name, maybe the other one: shown without type and children
                v.numChildren = 0;
                pending--;
                continue;
            }
            submitRequest(new VarCreateRequest(threadId, frameId, v, delegate() {
                if (--pending == 0)
                    done();
            }));
        }
        if (!pending)
            done();
    }

    /// the watch expressions (#650)
    private string[] _watchExpressions;
    /// the watch expressions (#650): evaluated in the frame of each context sent
    void setWatchExpressions(string[] expressions) {
        _watchExpressions = expressions;
    }

    /// creates variable objects for the watch expressions in a frame (after the locals' ones, same generation) and
    /// sends their values (#650)
    private void createWatchObjects(ulong threadId, int frameId) {
        if (!_watchExpressions.length)
            return;
        ulong generation = _varGeneration;
        DebugVariable[] values;
        foreach (expr; _watchExpressions) {
            auto v = new DebugVariable();
            v.name = expr;
            v.id = watchExpressionId(expr);
            values ~= v;
        }
        size_t pending = values.length;
        foreach (v; values) {
            submitRequest(new WatchCreateRequest(threadId, frameId, v, delegate() {
                if (--pending == 0 && generation == _varGeneration) {
                    DebugVariable[] copies;
                    foreach (value; values)
                        copies ~= new DebugVariable(value);
                    _callback.onWatchValues(generation, copies);
                }
            }));
        }
    }

    /// `-var-create` for a watch expression (#650): its value, type and number of children; GDB's compound values
    /// are read with `-data-evaluate-expression`, as for children
    class WatchCreateRequest : GDBRequest {
        private ulong _threadId;
        private int _frameId;
        private DebugVariable _var;
        private void delegate() _done;
        private ulong _generation;
        this(ulong threadId, int frameId, DebugVariable var, void delegate() done) {
            _threadId = threadId;
            _frameId = frameId;
            _var = var;
            _done = done;
            _generation = _varGeneration;
            command = "-var-create" ~ threadFrameParams(threadId, frameId) ~ " - * " ~ quoteMIExpr(var.name);
        }
        override void onResult() {
            MIVarObj obj = parseVarObj(params);
            if (!obj.name.length) {
                onError();
                return;
            }
            if (_generation != _varGeneration) {
                submitRequest("-var-delete " ~ obj.name);
                _done();
                return;
            }
            _rootVarObjects ~= obj.name; // deleted with the locals' ones
            _varObjects[_var.id] = VarObjInfo(obj.name, _var.name, obj.type, fieldBase(_var.name));
            _var.value = obj.value;
            _var.type = obj.type;
            _var.numChildren = shownChildCount(obj.type, obj.numChild);
            _var.editable = isAssignableVarObj(obj.type, obj.numChild); // (an expression like `x + 1` fails: #651)
            // mago-mi's values are complete (#639)
            if (!isMagoDebugger && isShortValue(obj.value, obj.type, obj.numChild))
                submitRequest(new EvaluateValueRequest(_threadId, _frameId, _var.name, _var, _done));
            else
                _done();
        }
        override void onError() {
            // e.g. a name that isn't visible in this frame
            string msg = params ? params.getString("msg") : null;
            _var.value = msg.length ? "<" ~ msg ~ ">" : "<cannot evaluate>";
            _var.numChildren = 0;
            _done();
        }
        override void onOtherResult() { onError(); }
    }

    /// the number of children shown for a variable object: strings are shown as text, except `ref` parameters: GDB evaluates
    /// them to an address, their text can be seen at the child `ptr`
    private static int shownChildCount(string type, int numChild) {
        return !type.endsWith("&") && isDStringType(unqualifiedType(type)) ? 0 : numChild;
    }

    /// `-var-create` for a local of the frame
    class VarCreateRequest : GDBRequest {
        private DebugVariable _var;
        private void delegate() _done;
        private ulong _generation;
        this(ulong threadId, int frameId, DebugVariable var, void delegate() done) {
            _var = var;
            _done = done;
            _generation = _varGeneration;
            command = "-var-create" ~ threadFrameParams(threadId, frameId) ~ " - * " ~ quoteMIExpr(var.name);
        }
        override void onResult() {
            MIVarObj obj = parseVarObj(params);
            if (obj.name.length) {
                if (_generation == _varGeneration) {
                    _rootVarObjects ~= obj.name;
                    _varObjects[_var.id] = VarObjInfo(obj.name, _var.name, obj.type, fieldBase(_var.name));
                    _var.numChildren = shownChildCount(obj.type, obj.numChild);
                    _var.editable = isAssignableVarObj(obj.type, obj.numChild); // (#651)
                    if (_var.type.empty)
                        _var.type = obj.type;
                } else {
                    submitRequest("-var-delete " ~ obj.name);
                }
            }
            if (_var.numChildren < 0)
                _var.numChildren = 0;
            _done();
        }
        override void onError() {
            _var.numChildren = 0;
            _done();
        }
        override void onOtherResult() { onError(); }
    }

    /// request the children of a variable (#637)
    void requestVariableChildren(ulong threadId, int frame, ulong generation, string id) {
        if (generation != _varGeneration)
            return; // the variables were replaced: the requester has newer ones
        VarObjInfo* p = id in _varObjects;
        if (!p) {
            _callback.onVariableChildren(generation, id, null);
            return;
        }
        VarObjInfo info = *p;
        // GDB lists a dynamic array as its length and pointer; mago-mi lists its elements (#639)
        if (isDDynamicArrayType(unqualifiedType(info.type)) && !isMagoDebugger)
            submitRequest(new ArrayLengthRequest(threadId, frame, id, info));
        else
            submitRequest(new VarListChildrenRequest(id, info, false));
    }

    /// assigns an expression to a variable with `-var-assign` (#651); the caller requests the context again after a
    /// successful assignment (other values may depend on the changed one)
    void assignVariable(ulong threadId, int frame, ulong generation, string id, string expression) {
        if (generation != _varGeneration) {
            _callback.onVariableAssigned(generation, id, false, null); // the variables were replaced
            return;
        }
        VarObjInfo* p = id in _varObjects;
        if (!p) {
            _callback.onVariableAssigned(generation, id, false, null);
            return;
        }
        submitRequest(new VarAssignRequest(generation, id, p.varObj, expression));
    }

    /// `-var-assign`: `^done,value="..."` or `^error,msg="..."`
    class VarAssignRequest : GDBRequest {
        private ulong _generation;
        private string _id;
        this(ulong generation, string id, string varObj, string expression) {
            _generation = generation;
            _id = id;
            command = "-var-assign " ~ varObj ~ " " ~ quoteMIExpr(expression);
        }
        override void onResult() {
            _callback.onVariableAssigned(_generation, _id, true, params ? params.getString("value") : null);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            _callback.onVariableAssigned(_generation, _id, false, msg.length ? msg : "-var-assign failed");
        }
        override void onOtherResult() { onError(); }
    }

    /// bytes disassembled after an address when the function can't be disassembled as a whole (#652)
    enum DISASSEMBLY_BYTES_AFTER = 0x200;
    /// the largest offset in a function taken to find its start (#652)
    enum DISASSEMBLY_MAX_OFFSET = 0x10000;

    /**
        `-data-disassemble` (#652): the whole function at the address, in address order with its source lines (`-a`,
        mode 4). Where that fails (lldb-mi has no `-a`; GDB in code without a symbol, or before 7.11 without mode
        4) the code after the address (`-s`/`-e`, mode 1: lldb-mi's mode 4 has no source lines), then the same from
        the function's start if the first instruction tells its offset in the function.
    */
    void requestDisassembly(ulong address) {
        submitRequest(new DisassembleRequest(address, DisassembleRequest.Step.wholeFunction, 0, null));
    }

    class DisassembleRequest : GDBRequest {
        enum Step { wholeFunction, after, fromStart }
        private ulong _address;
        private Step _step;
        /// the code after the address, sent if disassembling from the function's start fails
        private DisassemblyLine[] _after;
        this(ulong address, Step step, ulong start, DisassemblyLine[] after) {
            import std.format : format;
            _address = address;
            _step = step;
            _after = after;
            if (step == Step.wholeFunction)
                command = format("-data-disassemble -a 0x%x -- 4", address);
            else
                command = format("-data-disassemble -s 0x%x -e 0x%x -- 1", start, address + DISASSEMBLY_BYTES_AFTER);
        }
        override void onResult() {
            DisassemblyLine[] lines = parseDisassembly(params ? params["asm_insns"] : null);
            if (_step == Step.after) {
                foreach (ref l; lines) {
                    if (l.isSource)
                        continue;
                    // the first instruction: at the address, unless the debugger moved the start
                    if (l.address == _address && l.offset > 0 && l.offset <= DISASSEMBLY_MAX_OFFSET
                            && l.offset <= _address) {
                        submitRequest(new DisassembleRequest(_address, Step.fromStart, _address - l.offset, lines));
                        return;
                    }
                    break;
                }
            }
            _callback.onDisassembly(_address, lines, null);
        }
        override void onError() {
            if (_step == Step.wholeFunction) {
                submitRequest(new DisassembleRequest(_address, Step.after, _address, null));
                return;
            }
            if (_step == Step.fromStart) {
                _callback.onDisassembly(_address, _after, null);
                return;
            }
            string msg = params ? params.getString("msg") : null;
            _callback.onDisassembly(_address, null, msg.length ? msg : "-data-disassemble failed");
        }
        override void onOtherResult() { onError(); }
    }

    /// the register names by number, read once (#735); empty for numbers without a register
    private string[] _registerNames;
    /// `generalRegisters(_registerNames)`
    private bool[] _generalRegisters;
    /// the debugger has no register commands (mago-mi): its error, sent for each request without asking again
    private string _registersError;

    /**
        Reads the registers of a frame (#735) with `-data-list-register-values` (GDB and lldb-mi) in hex: the general
        ones by number, or all of them. The names are read first, once (`-data-list-register-names`); if the debugger
        doesn't know that command, each request gets its error at once. lldb-mi reads the selected frame and ignores
        `--thread`/`--frame`: the thread and frame are selected first.
    */
    void requestRegisters(ulong threadId, int frame, ulong token, bool all) {
        if (_registersError !is null)
            _callback.onRegisters(token, null, false, _registersError);
        else if (!_registerNames.length)
            submitRequest(new RegisterNamesRequest(threadId, frame, token, all));
        else
            submitRegisterValues(threadId, frame, token, all);
    }

    private void submitRegisterValues(ulong threadId, int frame, ulong token, bool all) {
        submitFrameSelection(threadId, frame);
        submitRequest(new RegisterValuesRequest(threadId, frame, token, all));
    }

    /// true if the target has registers that aren't general
    private bool hasOtherRegisters() {
        foreach (i, n; _registerNames)
            if (n.length && !_generalRegisters[i])
                return true;
        return false;
    }

    class RegisterNamesRequest : GDBRequest {
        private ulong _threadId, _token;
        private int _frame;
        private bool _all;
        this(ulong threadId, int frame, ulong token, bool all) {
            _threadId = threadId;
            _frame = frame;
            _token = token;
            _all = all;
            command = "-data-list-register-names";
        }
        override void onResult() {
            string[] names = parseRegisterNames(params ? params["register-names"] : null);
            bool any;
            foreach (n; names)
                any = any || n.length;
            if (!any) {
                _registersError = "-data-list-register-names: no registers";
                _callback.onRegisters(_token, null, false, _registersError);
                return;
            }
            _registerNames = names;
            _generalRegisters = generalRegisters(names);
            submitRegisterValues(_threadId, _frame, _token, _all);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            if (!msg.length)
                msg = "-data-list-register-names failed";
            // GDB and mago-mi: code="undefined-command"; another error may not come again: asked again next time
            if (params && params.getString("code") == "undefined-command")
                _registersError = msg;
            _callback.onRegisters(_token, null, false, msg);
        }
        override void onOtherResult() { onError(); }
    }

    class RegisterValuesRequest : GDBRequest {
        private ulong _token;
        this(ulong threadId, int frame, ulong token, bool all) {
            import std.conv : to;
            _token = token;
            command = "-data-list-register-values" ~ threadFrameParams(threadId, frame) ~ " --skip-unavailable x";
            if (!all)
                foreach (i, general; _generalRegisters)
                    if (general)
                        command ~= " " ~ to!string(i);
        }
        override void onResult() {
            _callback.onRegisters(_token, parseRegisterValues(params ? params["register-values"] : null,
                _registerNames, _generalRegisters), hasOtherRegisters(), null);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            _callback.onRegisters(_token, null, hasOtherRegisters(), msg.length ? msg : "-data-list-register-values failed");
        }
        override void onOtherResult() { onError(); }
    }

    /// the debugger has no memory commands (mago-mi before rainers/mago#44): its error, sent for each memory request
    /// without asking again
    private string _memoryError;
    /// the debugger has no write command: its error, sent for each write; reads are still sent
    private string _memoryWriteError;
    /// the bytes of each read when a range can't be read as a whole (#653): lldb-mi reads a range only if all of it
    /// is readable, GDB only if its start is
    enum MEMORY_CHUNK_SIZE = 16;

    /// selects the thread and frame for lldb-mi, which evaluates expressions in the selected frame
    private void submitFrameSelection(ulong threadId, int frame) {
        if (isLldbDebugger) {
            // each on its own (not chained): the request after them is answered also if a selection fails
            submitRequest(new GDBRequest("-thread-select " ~ to!string(threadId)));
            submitRequest(new GDBRequest("-stack-select-frame " ~ to!string(frame)));
        }
    }

    // For an AI agent (#807): nothing of the context shown changes, so it has its own requests

    void requestFrameInfo(ulong threadId, int frame, ulong token) {
        DebugThreadList threads;
        void answer(string error) {
            _callback.onFrameInfo(token, threads, threadId, frame, error);
        }
        string frameParams() {
            return " --thread " ~ to!string(threadId) ~ " --frame " ~ to!string(frame);
        }
        void readTypes(DebugVariableList variables) {
            // only types: these values leave out arrays and structs
            submitRequest(new QueryRequest("-stack-list-variables" ~ frameParams ~ " --simple-values", delegate(MIValue res, string error) {
                DebugVariableList types = error ? null : parseVariableList(res);
                if (types && types.length == variables.length)
                    foreach (i, v; variables.variables)
                        if (types.variables[i].name == v.name)
                            v.type = types.variables[i].type;
                answer(null);
            }));
        }
        void readLocals(DebugFrame target) {
            // a debugger without -stack-list-variables, as in LocalVariableListRequest
            submitRequest(new QueryRequest("-stack-list-locals" ~ frameParams ~ " 1", delegate(MIValue res, string error) {
                target.locals = error ? null : parseVariableList(res, "locals");
                answer(error);
            }));
        }
        void readVariables(DebugFrame target) {
            submitRequest(new QueryRequest("-stack-list-variables" ~ frameParams ~ " --all-values", delegate(MIValue res, string error) {
                if (error) {
                    readLocals(target);
                    return;
                }
                target.locals = parseVariableList(res);
                if (target.locals && target.locals.length)
                    readTypes(target.locals);
                else
                    answer(null); // e.g. a function without debug information
            }));
        }
        void readStack(DebugThread thread) {
            submitRequest(new QueryRequest("-stack-list-frames --thread " ~ to!string(threadId), delegate(MIValue res, string error) {
                thread.stack = error ? null : parseStack(res);
                if (error || !thread.stack || !thread.stack.length)
                    answer(error ? error : "The debugger knows no stack of this thread");
                else if (frame < 0 || frame >= thread.stack.length)
                    answer("There is no frame " ~ to!string(frame) ~ ": the thread has " ~ to!string(thread.stack.length));
                else
                    readVariables(thread.stack[frame]);
            }));
        }
        submitRequest(new QueryRequest("-thread-info", delegate(MIValue res, string error) {
            threads = error ? null : parseThreadList(res);
            if (!threads) {
                answer(error ? error : "The debugger knows no threads");
                return;
            }
            if (!threads.currentThreadId)
                threads.currentThreadId = _stoppedThreadId;
            // not the debugger's current thread: that changes when the user looks at another one
            if (!threadId)
                threadId = threads.findThread(_stoppedThreadId) ? _stoppedThreadId : threads.currentThreadId;
            if (DebugThread thread = threads.findThread(threadId))
                readStack(thread);
            else
                answer("There is no thread " ~ to!string(threadId));
        }));
    }

    /// how often the program was started or continued
    private uint _runs;

    void requestExpression(ulong threadId, int frame, string expression, int depth, int maxChildren, ulong token) {
        new ExpressionReader(threadId ? threadId : cast(ulong)_stoppedThreadId, frame, maxChildren, token).start(expression, depth);
    }

    /// GDB's setting `may-call-functions` before `ExpressionReader` changes it for its requests; empty if there is nothing to change:
    /// calls are off, or the debugger hasn't the setting; null if not known yet
    private string _functionCalls;

    /**
        Reads a value and its children for `requestExpression`, one request after the other. It has its own variable objects,
        deletes them at the end, and doesn't touch those of the variables shown. When the program goes on, it stops reading.
        GDB may not call functions meanwhile: `a + b` would call an operator of C++ code.

        `DebugVariable.id` is the expression that the names of a value's fields are added to: for a part of a base class that of the
        object, as the part has no expression.
    */
    private class ExpressionReader {
        /// more values aren't read for one expression
        private enum MAX_VALUES = 1000;
        /// the most characters read of a text that is the value of the expression itself; GDB's own limit is 200
        private enum MAX_TEXT = 8000;

        private alias Answer = void delegate(MIValue res, string error);

        private ulong _threadId, _token;
        private int _frame;
        private size_t _maxChildren;
        private size_t _left = MAX_VALUES;
        private string[] _created;
        private uint _run;
        /// the value of the expression itself
        private DebugVariable _root;
        /// for the parts of base classes: the fields of the derived classes. `c.name` is one of those, not a field of the part
        private string[][DebugVariable] _hiding;

        this(ulong threadId, int frame, int maxChildren, ulong token) {
            _threadId = threadId;
            _frame = frame;
            _maxChildren = maxChildren;
            _token = token;
            _run = _runs;
        }

        void start(string expression, int depth) {
            // LLDB calls the operators of C++ classes, and has no setting against it
            if (isLldbDebugger && !isFieldPath(expression)) {
                finish(null, "With this debugger only a variable or its fields can be evaluated, e.g. shape.origin.x");
                return;
            }
            if (!_threadId) {
                // the stop was reported without a thread
                query("-thread-info", delegate(MIValue res, string error) {
                    DebugThreadList threads = error ? null : parseThreadList(res);
                    _threadId = threads ? threads.currentThreadId : 0;
                    if (_threadId)
                        start(expression, depth);
                    else
                        finish(null, error ? error : "The debugger knows no current thread");
                });
                return;
            }
            if (_functionCalls is null) {
                if (isMagoDebugger || isLldbDebugger) {
                    _functionCalls = "";
                } else {
                    query("-gdb-show may-call-functions", delegate(MIValue res, string error) {
                        string value = res ? res.getString("value") : null;
                        _functionCalls = value == "off" || !value.length ? "" : value;
                        start(expression, depth);
                    });
                    return;
                }
            }
            submitFrameSelection(_threadId, _frame);
            create(expression, false, delegate(MIVarObj obj, string error) {
                if (!obj.name.length) {
                    explain(expression, error);
                    return;
                }
                _root = new DebugVariable();
                _root.name = expression;
                _root.expr = expression;
                _root.id = fieldBase(expression);
                _root.type = obj.type;
                _root.value = obj.value;
                _root.numChildren = childCount(obj);
                read(_root, obj.name, depth, delegate() { finish(_root, null); });
            });
        }

        private void query(string command, Answer done) {
            submitRequest(checked(command, done));
        }

        /// a request whose answer isn't used if the program has gone on
        private GDBRequest checked(string command, Answer done) {
            return new QueryRequest(command, delegate(MIValue res, string error) {
                if (_run == _runs)
                    done(res, error);
                else
                    release();
            });
        }

        /// a request that evaluates an expression: without function calls; with `inC` in GDB's C mode
        private void evaluate(GDBRequest request, bool inC) {
            if (inC && !_gdbLanguage) {
                submitRequest(new QueryRequest("-gdb-show language", delegate(MIValue res, string error) {
                    // "auto; currently d" or "d"
                    string value = res ? res.getString("value") : null;
                    _gdbLanguage = value.startsWith("auto") || value.empty ? "auto" : value;
                    evaluate(request, inC);
                }));
                return;
            }
            if (_functionCalls.length)
                submitRequest("-gdb-set may-call-functions off");
            if (inC)
                submitInCLanguage(request);
            else
                submitRequest(request);
            if (_functionCalls.length)
                submitRequest("-gdb-set may-call-functions " ~ _functionCalls);
        }

        private void create(string expression, bool inC, void delegate(MIVarObj obj, string error) done) {
            string command = "-var-create" ~ threadFrameParams(_threadId, _frame) ~ " - * " ~ quoteMIExpr(expression);
            evaluate(new QueryRequest(command, delegate(MIValue res, string error) {
                MIVarObj obj = error ? MIVarObj.init : parseVarObj(res);
                if (obj.name.length)
                    _created ~= obj.name;
                if (_run == _runs)
                    done(obj, error);
                else
                    release();
            }), inC);
        }

        private void requestValue(string expression, bool inC, Answer done) {
            evaluate(checked("-data-evaluate-expression" ~ threadFrameParams(_threadId, _frame) ~ " " ~ quoteMIExpr(expression), done), inC);
        }

        private void release() {
            foreach (name; _created)
                submitRequest("-var-delete " ~ name);
            _created = null;
        }

        private void finish(DebugVariable value, string error) {
            release();
            _callback.onExpression(_token, value, error);
        }

        /// GDB's `-var-create` doesn't always say what is wrong
        private void explain(string expression, string error) {
            if (error.length && !error.startsWith("-var-create")) {
                finish(null, error);
                return;
            }
            requestValue(expression, false, delegate(MIValue res, string reason) {
                finish(null, reason.length ? reason : error.length ? error : "The debugger can't evaluate this");
            });
        }

        /// the value can't be read: the answer for the expression itself, a note for one of its children
        private void unreadable(DebugVariable v, string error, void delegate() done) {
            if (v is _root) {
                finish(null, error);
                return;
            }
            v.value = "<" ~ error ~ ">";
            v.numChildren = 0;
            done();
        }

        /// -1: not known, e.g. of a dynamic array in GDB, which has the children `length` and `ptr`
        private int childCount(MIVarObj obj) {
            if (!isMagoDebugger)
                return isDDynamicArrayType(unqualifiedType(obj.type)) ? -1 : shownChildCount(unqualifiedType(obj.type), obj.numChild);
            // Windows x64: a string parameter
            immutable string type = unqualifiedType(obj.type);
            if (isDStringType(type) || (type.endsWith("*") && isDStringType(unqualifiedType(type[0 .. $ - 1]))))
                return 0;
            // mago-mi counts only up to 1000 elements and one for the rest
            return obj.numChild > 1000 ? magoArrayLength(obj.type) : shownChildCount(obj.type, obj.numChild);
        }

        /// completes `v`: its full value, or its children if `depth` allows it
        private void read(DebugVariable v, string varObj, int depth, void delegate() done) {
            if (isNullValue(v.value))
                v.numChildren = 0;
            if (isAccessGroup(v)) {
                readChildren(v, varObj, depth + 1, false, done);
                return;
            }
            immutable string type = unqualifiedType(v.type);
            if (!isMagoDebugger && !v.value.length) {
                // the type is known, but the value can't be read, e.g. `*p` with a null pointer
                if (v.expr.length)
                    readValue(v, varObj, done);
                else
                    unreadable(v, "can't be read", done);
                return;
            }
            if (depth > 0 && v.numChildren && _left) {
                if (!isMagoDebugger && isDDynamicArrayType(type))
                    readArray(v, varObj, depth, done);
                else
                    readChildren(v, varObj, depth, false, done);
                return;
            }
            // mago-mi's values are complete
            if (isMagoDebugger || (v.numChildren >= 0 && !isShortValue(v.value, type, v.numChildren))) {
                done();
                return;
            }
            if (!v.expr.length) {
                if (isDStringType(type))
                    readTextInC(v, varObj, null, done);
                else
                    done();
                return;
            }
            if (v is _root && isDStringType(type))
                readText(v, varObj, done);
            else
                readValue(v, varObj, done);
        }

        private void readValue(DebugVariable v, string varObj, void delegate() done) {
            requestValue(v.expr, false, delegate(MIValue res, string error) {
                string value = res ? res.getString("value") : null;
                // only the address of a `ref` parameter
                immutable bool isAddress = value.startsWith("@0x");
                if (value.length && !isAddress) {
                    v.value = value;
                    done();
                } else if (isDStringType(unqualifiedType(v.type))) {
                    readTextInC(v, varObj, error, done);
                } else if (v.value.length && (isAddress || error.startsWith("A syntax error"))) {
                    done(); // it can be read, but only field by field
                } else {
                    unreadable(v, error.length ? error : "can't be read", done);
                }
            });
        }

        /// A text by its address and length: the text has no expression, or GDB's D parser rejects it, as some field names after
        /// parentheses, e.g. `(a ? b : c).name`
        private void readTextInC(DebugVariable v, string varObj, string error, void delegate() done) {
            if (!error.length)
                error = "can't be read";
            query("-var-list-children --all-values " ~ varObj, delegate(MIValue res, string e) {
                ulong length;
                if (!arrayLength(res, length)) {
                    unreadable(v, error, done);
                    return;
                }
                if (!length) {
                    v.value = `""`;
                    done();
                    return;
                }
                import std.ascii : isHexDigit;
                void readFrom(string pointer) {
                    requestValue("*" ~ pointer ~ "@" ~ to!string(length < MAX_TEXT ? length : MAX_TEXT), true,
                        delegate(MIValue res, string e) {
                            string value = res ? res.getString("value") : null;
                            if (!value.length) {
                                unreadable(v, error, done);
                                return;
                            }
                            v.value = value;
                            done();
                        });
                }
                string address;
                foreach (c; parseVarChildren(res))
                    if (c.exp == "ptr" && c.value.startsWith("0x")) {
                        size_t end = 2;
                        while (end < c.value.length && isHexDigit(c.value[end]))
                            end++;
                        address = c.value[0 .. end];
                    }
                // (wstring and dstring: GDB's C mode has no name for their characters)
                immutable string type = unqualifiedType(v.type);
                if (address.length && !type.canFind("wchar") && !type.canFind("dchar") && type != "wstring" && type != "dstring") {
                    readFrom("(char *)" ~ address);
                    return;
                }
                query("-var-info-path-expression " ~ varObj, delegate(MIValue res, string e) {
                    string path = res ? res.getString("path_expr") : null;
                    if (path.length)
                        readFrom("(" ~ path ~ ").ptr");
                    else
                        unreadable(v, error, done);
                });
            });
        }

        /// the text that was asked for: GDB shows only 200 characters by default
        private void readText(DebugVariable v, string varObj, void delegate() done) {
            query("-gdb-show print elements", delegate(MIValue res, string error) {
                string limit = res ? res.getString("value") : null;
                if (!limit.length) {
                    readValue(v, varObj, done);
                    return;
                }
                submitRequest("-gdb-set print elements " ~ to!string(MAX_TEXT));
                readValue(v, varObj, done);
                submitRequest("-gdb-set print elements " ~ limit);
            });
        }

        /// the child `length` of a dynamic array in GDB; false if it can't be read
        private static bool arrayLength(MIValue res, out ulong length) {
            foreach (c; parseVarChildren(res))
                if (c.exp == "length" && c.value.length && c.value[0] >= '0' && c.value[0] <= '9') {
                    length = parseULong(c.value);
                    return true;
                }
            return false;
        }

        /// the elements of a dynamic array in GDB, as `ArrayLengthRequest` does it
        private void readArray(DebugVariable v, string varObj, int depth, void delegate() done) {
            query("-var-list-children --all-values " ~ varObj, delegate(MIValue res, string error) {
                ulong length;
                if (!arrayLength(res, length)) {
                    if (v.expr.length)
                        readValue(v, varObj, done);
                    else
                        unreadable(v, "can't be read", done);
                    return;
                }
                v.numChildren = length < int.max ? cast(int)length : int.max;
                if (!length) {
                    v.value = "[]";
                    done();
                    return;
                }
                immutable size_t most = _left < _maxChildren ? _left : _maxChildren;
                immutable size_t count = length < most ? cast(size_t)length : most;
                query("-var-info-path-expression " ~ varObj, delegate(MIValue res, string error) {
                    string path = res ? res.getString("path_expr") : null;
                    if (!path.length) {
                        readElements(v, varObj, count, depth, done);
                        return;
                    }
                    create("*(" ~ path ~ ").ptr@" ~ to!string(count), true, delegate(MIVarObj obj, string error) {
                        if (obj.name.length)
                            readChildren(v, obj.name, depth, true, done);
                        else
                            readElements(v, varObj, count, depth, done);
                    });
                });
            });
        }

        /// the elements one by one: the array's path isn't a C expression, e.g. of an inherited field or `mod.array`
        private void readElements(DebugVariable v, string varObj, size_t count, int depth, void delegate() done) {
            if (!v.expr.length) {
                done();
                return;
            }
            MIVarObj[] objects;
            void next() {
                if (objects.length >= count) {
                    addChildren(v, objects, true, depth, done);
                    return;
                }
                string index = to!string(objects.length);
                create(operandExpr(v.expr) ~ ".ptr[" ~ index ~ "]", false, delegate(MIVarObj obj, string error) {
                    if (!obj.name.length) {
                        readValue(v, varObj, done); // at least the text of the array
                        return;
                    }
                    obj.exp = index;
                    objects ~= obj;
                    next();
                });
            }
            next();
        }

        private void readChildren(DebugVariable v, string varObj, int depth, bool elements, void delegate() done) {
            immutable size_t count = _left < _maxChildren ? _left : _maxChildren;
            query("-var-list-children --all-values " ~ varObj ~ " 0 " ~ to!string(count), delegate(MIValue res, string error) {
                MIVarObj[] objects = parseVarChildren(res);
                bool more = res && res.getInt("has_more");
                if (objects.length > count) { // a debugger that doesn't know the range
                    objects = objects[0 .. count];
                    more = true;
                }
                if (v.numChildren >= 0 && v.numChildren < objects.length + (more ? 1 : 0))
                    v.numChildren = -1;
                addChildren(v, objects, elements, depth, done);
            });
        }

        private void addChildren(DebugVariable v, MIVarObj[] objects, bool elements, int depth, void delegate() done) {
            _left -= objects.length < _left ? objects.length : _left;
            string[] hiding = _hiding.get(v, null);
            foreach (c; objects) {
                immutable bool isElement = elements || isIndex(c.exp);
                DebugVariable child = childVariable(c, null, isElement || isPointerTarget(c.exp) ? v.expr : v.id, elements);
                child.numChildren = childCount(c);
                child.id = child.expr.length ? fieldBase(child.expr) : isElement ? null : v.id;
                if (isAccessGroup(child))
                    child.expr = null;
                else if (hiding.canFind(c.exp))
                    child.expr = child.id = null;
                v.children ~= child;
            }
            foreach (child; v.children)
                if (!child.expr.length && child.id.length) {
                    string[] names = hiding.dup;
                    foreach (c; objects)
                        names ~= c.exp;
                    _hiding[child] = names;
                }
            size_t index = 0;
            void next() {
                if (index >= objects.length) {
                    done();
                    return;
                }
                immutable size_t i = index++;
                read(v.children[i], objects[i].name, depth - 1, &next);
            }
            next();
        }

        /// GDB lists the fields of a C++ class below `public`, `protected` and `private`
        private bool isAccessGroup(DebugVariable v) {
            return !isMagoDebugger && !v.type.length && !v.value.length && (v.name == "public" || v.name == "protected" || v.name == "private");
        }
    }

    /// gives the result, or the error (else null), to a delegate
    private class QueryRequest : GDBRequest {
        private void delegate(MIValue result, string error) _done;
        this(string cmd, void delegate(MIValue result, string error) done) {
            super(cmd);
            _done = done;
        }
        override void onResult() { _done(params, null); }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            _done(null, msg.length ? msg : command ~ " failed");
        }
        override void onOtherResult() { onError(); }
    }

    /**
        The address of an expression (#653): of the memory it points to (`-data-read-memory-bytes` of one byte, which
        takes the expression as an address); where that memory can't be read, the address in its value
        (`-data-evaluate-expression`, `parseAddressValue()`).
    */
    void requestAddress(ulong threadId, int frame, string expression, ulong token) {
        if (_memoryError !is null) {
            _callback.onAddress(token, expression, 0, _memoryError);
            return;
        }
        submitFrameSelection(threadId, frame);
        submitRequest(new AddressRequest(threadId, frame, expression, token));
    }

    /// true for the error of a debugger without the command (GDB and mago-mi: code="undefined-command")
    private static bool isUndefinedCommand(MIValue params) {
        return params && params.getString("code") == "undefined-command";
    }

    class AddressRequest : GDBRequest {
        private ulong _threadId, _token;
        private int _frame;
        private string _expression;
        this(ulong threadId, int frame, string expression, ulong token) {
            _threadId = threadId;
            _frame = frame;
            _expression = expression;
            _token = token;
            command = "-data-read-memory-bytes" ~ threadFrameParams(threadId, frame) ~ " " ~ quoteMIExpr(expression)
                ~ " 1";
        }
        override void onResult() {
            MemoryBlock[] blocks = parseMemoryBlocks(params ? params["memory"] : null);
            if (blocks.length)
                _callback.onAddress(_token, _expression, blocks[0].address, null);
            else
                onError();
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            if (!msg.length)
                msg = "-data-read-memory-bytes failed";
            if (isUndefinedCommand(params)) {
                _memoryError = msg;
                _callback.onAddress(_token, _expression, 0, msg);
                return;
            }
            submitRequest(new AddressValueRequest(_threadId, _frame, _expression, _token, msg));
        }
        override void onOtherResult() { onError(); }
    }

    class AddressValueRequest : GDBRequest {
        private ulong _token;
        private string _expression, _readError;
        this(ulong threadId, int frame, string expression, ulong token, string readError) {
            _expression = expression;
            _token = token;
            _readError = readError;
            command = "-data-evaluate-expression" ~ threadFrameParams(threadId, frame) ~ " " ~ quoteMIExpr(expression);
        }
        override void onResult() {
            ulong address;
            if (parseAddressValue(params ? params.getString("value") : null, address))
                _callback.onAddress(_token, _expression, address, null);
            else
                _callback.onAddress(_token, _expression, 0, _readError);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            _callback.onAddress(_token, _expression, 0, msg.length ? msg : _readError);
        }
        override void onOtherResult() { onError(); }
    }

    /**
        Reads memory (#653) with `-data-read-memory-bytes`. A range that can't be read as a whole is read again in
        chunks of `MEMORY_CHUNK_SIZE` bytes, one after another; the blocks of all chunks are sent together.
    */
    void requestMemory(ulong address, size_t length, ulong token) {
        if (_memoryError !is null) {
            _callback.onMemory(token, address, length, null, _memoryError);
            return;
        }
        submitRequest(new MemoryRequest(address, length, delegate(MemoryBlock[] blocks, string error, bool undefined) {
            if (error is null || undefined || length <= MEMORY_CHUNK_SIZE) {
                _callback.onMemory(token, address, length, blocks, error);
                return;
            }
            MemoryBlock[] all;
            size_t offset = 0;
            void next() {
                if (offset >= length) {
                    _callback.onMemory(token, address, length, all, all.length ? null : error);
                    return;
                }
                size_t n = length - offset < MEMORY_CHUNK_SIZE ? length - offset : MEMORY_CHUNK_SIZE;
                ulong chunk = address + offset;
                offset += n;
                submitRequest(new MemoryRequest(chunk, n, delegate(MemoryBlock[] b, string e, bool u) {
                    all ~= b;
                    next();
                }));
            }
            next();
        }));
    }

    class MemoryRequest : GDBRequest {
        private void delegate(MemoryBlock[] blocks, string error, bool undefined) _done;
        this(ulong address, size_t length, void delegate(MemoryBlock[] blocks, string error, bool undefined) done) {
            import std.format : format;
            _done = done;
            command = format("-data-read-memory-bytes 0x%x %d", address, length);
        }
        override void onResult() {
            _done(parseMemoryBlocks(params ? params["memory"] : null), null, false);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            if (!msg.length)
                msg = "-data-read-memory-bytes failed";
            bool undefined = isUndefinedCommand(params);
            if (undefined)
                _memoryError = msg;
            _done(null, msg, undefined);
        }
        override void onOtherResult() { onError(); }
    }

    /// writes memory (#653) with `-data-write-memory-bytes` (GDB and lldb-mi)
    void writeMemory(ulong address, const(ubyte)[] bytes, ulong token) {
        string cached = _memoryWriteError !is null ? _memoryWriteError : _memoryError;
        if (cached !is null) {
            _callback.onMemoryWritten(token, address, bytes.length, cached);
            return;
        }
        submitRequest(new MemoryWriteRequest(address, bytes, token));
    }

    class MemoryWriteRequest : GDBRequest {
        private ulong _address, _token;
        private size_t _length;
        this(ulong address, const(ubyte)[] bytes, ulong token) {
            import std.format : format;
            _address = address;
            _length = bytes.length;
            _token = token;
            command = format("-data-write-memory-bytes 0x%x %(%02x%)", address, bytes);
        }
        override void onResult() {
            _callback.onMemoryWritten(_token, _address, _length, null);
        }
        override void onError() {
            string msg = params ? params.getString("msg") : null;
            if (!msg.length)
                msg = "-data-write-memory-bytes failed";
            if (isUndefinedCommand(params))
                _memoryWriteError = msg;
            _callback.onMemoryWritten(_token, _address, _length, msg);
        }
        override void onOtherResult() { onError(); }
    }

    /// reads the full values of variables with `-data-evaluate-expression`, one after another (the GDB requests of
    /// the next stop don't wait for the values of this one), then sends them (#641)
    void requestVariableValues(ulong threadId, int frame, ulong generation, string[] ids) {
        if (generation != _varGeneration || !ids.length)
            return;
        string[] values = new string[ids.length];
        size_t index = 0;
        void next() {
            if (generation != _varGeneration)
                return; // the variables were replaced: the rest isn't needed
            for (; index < ids.length; index++) {
                VarObjInfo* p = ids[index] in _varObjects;
                if (p && p.expr.length) {
                    auto v = new DebugVariable();
                    size_t i = index++;
                    submitRequest(new EvaluateValueRequest(threadId, frame, p.expr, v, delegate() {
                        values[i] = v.value;
                        next();
                    }));
                    return;
                }
            }
            _callback.onVariableValues(generation, ids, values);
        }
        next();
    }

    /// true if GDB shows a value in a short form (`{...}` for a compound value, a D string as length and pointer, a
    /// dynamic array's elements in brackets): its full value is read with `-data-evaluate-expression`
    private static bool isShortValue(string value, string type, int numChild) {
        return value == "{...}" || isDStringType(unqualifiedType(type)) || (numChild > 0 && value.startsWith("["));
    }

    /// a child of `-var-list-children`; `elements`: the parent is an artificial array of a dynamic array's elements
    private static DebugVariable childVariable(MIVarObj c, string parentId, string parentExpr, bool elements) {
        auto v = new DebugVariable();
        if (elements || isIndex(c.exp)) {
            v.name = "[" ~ c.exp ~ "]";
            v.id = parentId ~ v.name;
            // GDB's D expressions index dynamic arrays of structs only through their pointer
            if (parentExpr)
                v.expr = operandExpr(parentExpr) ~ (elements ? ".ptr[" : "[") ~ c.exp ~ "]";
        } else {
            v.name = c.exp;
            v.id = parentId ~ "." ~ c.exp;
            if (parentExpr && isPointerTarget(c.exp))
                v.expr = "*" ~ operandExpr(parentExpr);
            else if (parentExpr && isIdentifier(c.exp))
                v.expr = operandExpr(parentExpr) ~ "." ~ c.exp;
        }
        v.type = c.type;
        v.value = c.value;
        v.numChildren = shownChildCount(c.type, c.numChild);
        return v;
    }

    /// `-var-list-children` of a variable: the children get variable objects and are sent at once; full values of
    /// compound children are read for the rows in view (`DebugVariable.valueIncomplete`, #641; mago-mi's values
    /// are complete)
    class VarListChildrenRequest : GDBRequest {
        private ulong _generation;
        private string _id;
        private VarObjInfo _parent;
        private bool _elements;
        /// true if the array has more elements than listed (a dynamic array's artificial array is shortened)
        bool forceMore;
        /// `elements`: the children are the elements of an array (artificial for a dynamic array)
        this(string id, VarObjInfo parent, bool elements) {
            _generation = _varGeneration;
            _id = id;
            _parent = parent;
            _elements = elements;
            command = "-var-list-children --all-values " ~ parent.varObj ~ " 0 " ~ to!string(MAX_VARIABLE_CHILDREN);
        }
        override void onResult() {
            if (_generation != _varGeneration)
                return;
            DebugVariable[] children;
            MIVarObj[] objects = parseVarChildren(params);
            foreach (c; objects) {
                immutable bool isElement = _elements || isIndex(c.exp);
                DebugVariable v = childVariable(c, _id, isElement || isPointerTarget(c.exp) ? _parent.expr : _parent.base, _elements);
                v.editable = isAssignableVarObj(c.type, c.numChild); // (#651)
                auto info = VarObjInfo(c.name, null, c.type);
                if (_parent.hiding.canFind(c.exp)) {
                    v.expr = null; // the expression is a field of the derived class
                } else if (v.expr.length) {
                    info.expr = v.expr;
                    info.base = fieldBase(v.expr);
                } else if (!isElement && _parent.base.length) { // the part of a base class: its fields are read through the object
                    info.base = _parent.base;
                    info.hiding = _parent.hiding.dup;
                    foreach (sibling; objects)
                        info.hiding ~= sibling.exp;
                }
                if (!info.expr.length && !isMagoDebugger)
                    v.numChildren = c.numChild; // a text that can't be read: at least its length and pointer
                _varObjects[v.id] = info;
                // mago-mi's values are complete (#639)
                v.valueIncomplete = v.expr && !isMagoDebugger && isShortValue(c.value, c.type, c.numChild);
                children ~= v;
            }
            if (forceMore || (params && params.getInt("has_more"))) {
                auto more = new DebugVariable();
                more.name = "...";
                more.id = _id ~ "[...]";
                children ~= more;
            }
            _callback.onVariableChildren(_generation, _id, children);
        }
        override void onError() {
            if (_generation == _varGeneration)
                _callback.onVariableChildren(_generation, _id, null);
        }
        override void onOtherResult() { onError(); }
    }

    /// `-data-evaluate-expression` for the value of a variable
    class EvaluateValueRequest : GDBRequest {
        private DebugVariable _var;
        private void delegate() _done;
        this(ulong threadId, int frameId, string expr, DebugVariable var, void delegate() done) {
            _var = var;
            _done = done;
            command = "-data-evaluate-expression" ~ threadFrameParams(threadId, frameId) ~ " " ~ quoteMIExpr(expr);
        }
        override void onResult() {
            string value = params ? params.getString("value") : null;
            // for a `ref` parameter GDB may give only its address
            if (value.length && !(value.startsWith("@0x") && !value.canFind(": ")))
                _var.value = value;
            _done();
        }
        override void onError() { _done(); }
        override void onOtherResult() { _done(); }
    }

    /// the elements of a D dynamic array, which GDB shows as length and pointer: reads the length, then lists the
    /// elements of an artificial array `*(ptr)@length` (created in C mode: GDB's D expressions have no `@`)
    class ArrayLengthRequest : GDBRequest {
        private ulong _threadId;
        private int _frameId;
        private ulong _generation;
        private string _id;
        private VarObjInfo _info;
        this(ulong threadId, int frameId, string id, VarObjInfo info) {
            _threadId = threadId;
            _frameId = frameId;
            _generation = _varGeneration;
            _id = id;
            _info = info;
            command = "-var-list-children --all-values " ~ info.varObj;
        }
        override void onResult() {
            if (_generation != _varGeneration)
                return;
            ulong length = 0;
            foreach (c; parseVarChildren(params))
                if (c.exp == "length")
                    length = parseULong(c.value);
            if (!length) {
                _callback.onVariableChildren(_generation, _id, null);
                return;
            }
            submitRequest(new ArrayPathRequest(_threadId, _frameId, _id, _info, length));
        }
        override void onError() {
            if (_generation == _varGeneration)
                _callback.onVariableChildren(_generation, _id, null);
        }
        override void onOtherResult() { onError(); }
    }

    /// the C expression of a dynamic array's variable object, for its artificial array
    class ArrayPathRequest : GDBRequest {
        private ulong _threadId;
        private int _frameId;
        private ulong _generation;
        private string _id;
        private VarObjInfo _info;
        private ulong _length;
        this(ulong threadId, int frameId, string id, VarObjInfo info, ulong length) {
            _threadId = threadId;
            _frameId = frameId;
            _generation = _varGeneration;
            _id = id;
            _info = info;
            _length = length;
            command = "-var-info-path-expression " ~ info.varObj;
        }
        override void onResult() {
            if (_generation != _varGeneration)
                return;
            string path = params ? params.getString("path_expr") : null;
            string[] paths = path.length ? [path] : null;
            foreach (p; cPaths(_info.expr))
                if (!paths.canFind(p))
                    paths ~= p;
            if (!paths.length) {
                submitRequest(new VarListChildrenRequest(_id, _info, false));
                return;
            }
            auto create = new ArrayCreateRequest(_threadId, _frameId, _id, _info, paths, _length);
            if (_gdbLanguage)
                submitInCLanguage(create);
            else
                submitRequest(new ShowLanguageRequest(create));
        }
        override void onError() {
            onResult(); // without the debugger's path
        }
        override void onOtherResult() { onError(); }
    }

    /// GDB's language setting ("auto", "d"), read before the first switch to C, which is undone with it
    private string _gdbLanguage;

    /// submits a request between switching GDB's language to C and back
    private void submitInCLanguage(GDBRequest request) {
        submitRequest("-gdb-set language c");
        submitRequest(request);
        submitRequest("-gdb-set language " ~ _gdbLanguage);
    }

    /// reads GDB's language setting, then submits a request in C
    class ShowLanguageRequest : GDBRequest {
        private GDBRequest _request;
        this(GDBRequest request) {
            _request = request;
            command = "-gdb-show language";
        }
        override void onResult() {
            // "auto; currently d" or "d"
            string value = params ? params.getString("value") : null;
            _gdbLanguage = value.startsWith("auto") || value.empty ? "auto" : value;
            submitInCLanguage(_request);
        }
        override void onError() {
            _gdbLanguage = "auto";
            submitInCLanguage(_request);
        }
        override void onOtherResult() { onError(); }
    }

    /// creates the artificial array of a dynamic array's elements, then lists them; when none of the array's C expressions is
    /// accepted, lists its length and pointer
    class ArrayCreateRequest : GDBRequest {
        private ulong _threadId;
        private int _frameId;
        private ulong _generation;
        private string _id;
        private VarObjInfo _info;
        private string[] _paths;
        private ulong _length;
        this(ulong threadId, int frameId, string id, VarObjInfo info, string[] paths, ulong length) {
            _threadId = threadId;
            _frameId = frameId;
            _generation = _varGeneration;
            _id = id;
            _info = info;
            _paths = paths;
            _length = length;
            command = "-var-create" ~ threadFrameParams(threadId, frameId) ~ " - * "
                ~ quoteMIExpr("*(" ~ paths[0] ~ ").ptr@" ~ to!string(length < MAX_VARIABLE_CHILDREN ? length : MAX_VARIABLE_CHILDREN));
        }
        override void onResult() {
            MIVarObj obj = parseVarObj(params);
            if (_generation != _varGeneration) {
                if (obj.name.length)
                    submitRequest("-var-delete " ~ obj.name);
                return;
            }
            if (obj.name.empty) {
                onError();
                return;
            }
            _rootVarObjects ~= obj.name;
            VarObjInfo elements = _info;
            elements.varObj = obj.name;
            auto list = new VarListChildrenRequest(_id, elements, true);
            list.forceMore = _length > MAX_VARIABLE_CHILDREN;
            submitRequest(list);
        }
        override void onError() {
            if (_generation != _varGeneration)
                return;
            if (_paths.length > 1)
                submitInCLanguage(new ArrayCreateRequest(_threadId, _frameId, _id, _info, _paths[1 .. $], _length));
            else
                submitRequest(new VarListChildrenRequest(_id, _info, false));
        }
        override void onOtherResult() { onError(); }
    }

    bool _firstIdle = true;
    // (gdb)
    void onDebuggerIdle() {
        Log.d("GDB idle");
        _requests.targetIsReady();
        if (_firstIdle) {
            _firstIdle = false;
            return;
        }
    }

    override protected void onDebuggerStdoutLine(string gdbLine) {
        Log.d("GDB stdout: '", gdbLine, "'");
        string line = gdbLine;
        if (line.empty)
            return;
        // parse token (sequence of digits at the beginning of message)
        uint tokenId = 0;
        int tokenLen = 0;
        while (tokenLen < line.length && line[tokenLen] >= '0' && line[tokenLen] <= '9')
            tokenLen++;
        if (tokenLen > 0) {
            tokenId = to!uint(line[0..tokenLen]);
            line = line[tokenLen .. $];
        }
        if (line.length == 0)
            return; // token only, no message!
        char firstChar = line[0];
        string restLine = line.length > 1 ? line[1..$] : "";
        if (firstChar == '~') {
            handleStreamLineCLI(restLine);
            return;
        } else if (firstChar == '@') {
            handleStreamLineProgram(restLine);
            return;
        } else if (firstChar == '&') {
            handleStreamLineGDBDebug(restLine);
            return;
        } else if (firstChar == '*') {
            handleExecAsyncMessage(tokenId, restLine);
            return;
        } else if (firstChar == '+') {
            handleStatusAsyncMessage(tokenId, restLine);
            return;
        } else if (firstChar == '=') {
            handleNotifyAsyncMessage(tokenId, restLine);
            return;
        } else if (firstChar == '^') {
            handleResultMessage(tokenId, restLine);
            return;
        } else if (line.startsWith("(gdb)")) {
            onDebuggerIdle();
            return;
        } else {
            Log.d("GDB unprocessed: ", gdbLine);
        }
    }

}


class GDBRequest {
    int id;
    string command;
    ResultClass resultClass;
    MIValue params;
    GDBRequest next;

    this() {
    }

    this(string cmdtext) {
        command = cmdtext;
    }

    /// called when the request's turn has come, just before it is sent; false skips it (no result comes) (#727)
    bool beforeSend() {
        return true;
    }

    /// called if resultClass is done
    void onResult() {
    }
    /// called if resultClass is error
    void onError() {
    }
    /// called on other result types
    void onOtherResult() {
    }

    /// chain additional request, for case when previous finished ok
    GDBRequest chain(GDBRequest next) {
        this.next = next;
        return this;
    }
}

struct GDBRequestList {

    private bool _synchronousMode = false;

    void setSynchronousMode(bool flg) {
        _synchronousMode = flg;
        _ready = _ready | _synchronousMode;
    }

    private TextCommandTarget _target;
    private GDBRequest[int] _activeRequests;
    private GDBRequest[] _pendingRequests;

    private bool _ready = false;

    void setTarget(TextCommandTarget target) {
        _target = target;
    }

    /// sends the request; false if it was skipped (`GDBRequest.beforeSend`) or not sent (the debugger is gone)
    private bool executeRequest(GDBRequest request) {
        if (!request.beforeSend()) {
            Log.v("request skipped: ", commandForLog(request.command));
            return false;
        }
        request.id = _target.sendCommand(request.command, request.id);
        if (request.id)
            _activeRequests[request.id] = request;
        return request.id != 0;
    }

    int submit(GDBRequest request, bool forceNoWaitDebuggerReady = false) {
        return submit(request, forceNoWaitDebuggerReady, false);
    }

    /// like `submit`, but ahead of the requests already waiting: a follow-up that must be sent before them, e.g. a
    /// breakpoint's insert with -f before the queued `-exec-run` (#745)
    int submitFirst(GDBRequest request) {
        return submit(request, false, true);
    }

    private int submit(GDBRequest request, bool forceNoWaitDebuggerReady, bool first) {
        if (!request.id)
            request.id = _target.reserveCommandId();
        if (Log.traceEnabled)
            Log.v("submitting request " ~ to!string(request.id) ~ " " ~ commandForLog(request.command));
        if (_ready || _synchronousMode || forceNoWaitDebuggerReady) {
            if (!forceNoWaitDebuggerReady)
                _ready = _synchronousMode;
            if (!executeRequest(request) && !forceNoWaitDebuggerReady)
                _ready = true; // no prompt comes for it
        } else if (first)
            _pendingRequests = request ~ _pendingRequests;
        else
            _pendingRequests ~= request;
        return request.id;
    }

    // (gdb) prompt received
    void targetIsReady() {
        _ready = true;
        // execute the next pending request; one skipped or not sent gets no prompt: then the one after it (#727)
        while (_ready && _pendingRequests.length) {
            GDBRequest next = _pendingRequests[0];
            for (uint i = 0; i + 1 < _pendingRequests.length; i++)
                _pendingRequests[i] = _pendingRequests[i + 1];
            _pendingRequests[$ - 1] = null;
            _pendingRequests.length = _pendingRequests.length - 1;
            _ready = _synchronousMode; // the next request waits for this one's prompt (#637)
            if (!executeRequest(next))
                _ready = true;
        }
    }

    void cancelPendingRequests() {
        foreach(ref r; _pendingRequests)
            r = null; // just to help GC
        _pendingRequests.length = 0;
    }

    bool handleResult(int token, ResultClass resultClass, MIValue params) {
        if (token in _activeRequests) {
            GDBRequest r = _activeRequests[token];
            _activeRequests.remove(token);
            r.resultClass = resultClass;
            r.params = params;
            if (resultClass == ResultClass.done) {
                r.onResult();
                if (r.next)
                    submit(r.next);
            } else if (resultClass == ResultClass.error) {
                r.onError();
            } else {
                r.onOtherResult();
            }
            return true;
        }
        return false;
    }
}

// requests are sent one at a time, in the order submitted: each waits for the prompt after the previous one (#637)
unittest {
    static class Target : TextCommandTarget {
        string[] sent;
        int nextId = 1;
        int sendCommand(string text, int commandId = 0) {
            sent ~= text;
            return commandId ? commandId : nextId++;
        }
        int reserveCommandId() { return nextId++; }
    }
    auto target = new Target;
    GDBRequestList list;
    list.setTarget(target);
    list.submit(new GDBRequest("a")); // not ready yet: waits
    assert(target.sent.length == 0);
    list.targetIsReady();
    assert(target.sent == ["a"]);
    list.submit(new GDBRequest("b"));
    list.submit(new GDBRequest("c"));
    assert(target.sent == ["a"]);
    list.targetIsReady(); // the prompt after "a"
    assert(target.sent == ["a", "b"]);
    list.submit(new GDBRequest("d")); // after "c", which is pending
    assert(target.sent == ["a", "b"]);
    list.targetIsReady();
    list.targetIsReady();
    assert(target.sent == ["a", "b", "c", "d"]);
    list.targetIsReady(); // nothing pending: the next request is sent at once
    list.submit(new GDBRequest("e"));
    assert(target.sent == ["a", "b", "c", "d", "e"]);
    list.submit(new GDBRequest("f"), true); // an interrupt is not queued
    assert(target.sent[$ - 1] == "f");

    // a request that skips itself when its turn comes (#727): no prompt comes for it, the next one is sent
    static class Skipped : GDBRequest {
        this(string cmd) { super(cmd); }
        override bool beforeSend() { return false; }
    }
    list.targetIsReady(); // the prompt after "e"
    list.submit(new Skipped("g")); // ready: skipped at once, still ready
    list.submit(new GDBRequest("h"));
    assert(target.sent[$ - 1] == "h");
    list.submit(new Skipped("i"));
    list.submit(new Skipped("j"));
    list.submit(new GDBRequest("k"));
    assert(target.sent[$ - 1] == "h");
    list.targetIsReady(); // the prompt after "h": "i" and "j" skipped
    assert(target.sent[$ - 1] == "k" && target.sent.length == 8);

    // ahead of the waiting requests (#745)
    list.submit(new GDBRequest("l"));
    list.submit(new GDBRequest("m"));
    list.submitFirst(new GDBRequest("n"));
    list.targetIsReady(); // the prompt after "k"
    list.targetIsReady();
    list.targetIsReady();
    assert(target.sent[8 .. $] == ["n", "l", "m"]);
    list.targetIsReady(); // nothing pending: sent at once
    list.submitFirst(new GDBRequest("o"));
    assert(target.sent[$ - 1] == "o");
}

/// ` --thread T --frame F` for commands about a frame's variables (#637)
string threadFrameParams(ulong threadId, int frameId) {
    return " --thread " ~ to!string(threadId) ~ " --frame " ~ to!string(frameId);
}

/// an expression as an MI command argument: as is if it has only identifier characters, else as a C string
string quoteMIExpr(string expr) {
    bool plain = expr.length > 0;
    foreach (char ch; expr)
        if (!(ch == '_' || ch == '.' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')))
            plain = false;
    if (plain)
        return expr;
    char[] res = ['"'];
    foreach (char ch; expr) {
        if (ch == '"' || ch == '\\')
            res ~= '\\';
        res ~= ch;
    }
    res ~= '"';
    return res.idup;
}

/// true for a child expression that is an array index ("0", "12")
bool isIndex(string exp) {
    if (exp.empty)
        return false;
    foreach (char ch; exp)
        if (ch < '0' || ch > '9')
            return false;
    return true;
}

/// true for a field name; GDB's children can also be base class parts ("object.Object") and pointer targets ("*p")
bool isIdentifier(string exp) {
    if (exp.empty || (exp[0] >= '0' && exp[0] <= '9'))
        return false;
    foreach (char ch; exp)
        if (!(ch == '_' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch >= 0x80))
            return false;
    return true;
}

/// an expression as the operand of `.`, `[]` or `*`: as is if it is a path of names and indexes ("r.topLeft",
/// "a.ptr[2]"), else in parentheses; GDB's D parser rejects some field names after parentheses ("(shape).name")
string operandExpr(string expr) {
    foreach (char ch; expr)
        if (!(ch == '_' || ch == '.' || ch == '[' || ch == ']' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z')
                || (ch >= 'A' && ch <= 'Z') || ch >= 0x80))
            return "(" ~ expr ~ ")";
    return expr;
}

/// true for GDB's child of a pointer, `*p`
bool isPointerTarget(string exp) {
    return exp.startsWith("*");
}

/// `p` for `*p`: GDB rejects some field names after parentheses (`(*p).name`), and `p.name` is the same field
string fieldBase(string expr) {
    return expr.length > 1 && expr[0] == '*' && operandExpr(expr[1 .. $]) == expr[1 .. $] ? expr[1 .. $] : expr;
}

/// D expressions that GDB may accept in C mode (#923): `c.nums` also for an inherited field; the variable of a module only
/// with its full name in quotes, where it ends isn't known: `'app.shape'.points`, `'app.shape.points'`
string[] cPaths(string expr) {
    if (!expr.length)
        return null;
    string[] res = [expr];
    size_t end = 0;
    while (end < expr.length && (expr[end] == '.' || isIdentifier(expr[end .. end + 1]) || (expr[end] >= '0' && expr[end] <= '9')))
        end++;
    bool dot = false;
    foreach (i; 0 .. end + 1) {
        if (i < end && expr[i] != '.')
            continue;
        if (dot && i > 0 && expr[i - 1] != '.')
            res ~= "'" ~ expr[0 .. i] ~ "'" ~ expr[i .. $];
        dot = true;
    }
    return res;
}

/// the number at the start of a value ("3"), 0 if there is none
/// the decimal number at the start of `value`; `ulong.max` if it doesn't fit (a garbage array length: "too many")
ulong parseULong(string value) {
    ulong res = 0;
    foreach (char ch; value) {
        if (ch < '0' || ch > '9')
            break;
        uint digit = ch - '0';
        if (res > (ulong.max - digit) / 10)
            return ulong.max;
        res = res * 10 + digit;
    }
    return res;
}

/// true for names with dots between them, e.g. `a.b`
bool isFieldPath(string expr) {
    import std.algorithm : all, splitter;
    return expr.length && expr.splitter('.').all!(name => isIdentifier(name));
}

/// a type without `const(...)` etc. around it and without the `&` of a `ref` parameter: `const(string) &` is `string`
string unqualifiedType(string type) {
    import std.string : strip;
    type = type.strip;
    if (type.endsWith("&"))
        return unqualifiedType(type[0 .. $ - 1]);
    foreach (qualifier; ["const ", "immutable ", "inout ", "shared "]) // in gdc's programs: `const string`
        if (type.startsWith(qualifier))
            return unqualifiedType(type[qualifier.length .. $]);
    foreach (qualifier; ["const(", "immutable(", "inout(", "shared("]) {
        if (!type.startsWith(qualifier))
            continue;
        int open;
        foreach (i, char ch; type) {
            if (ch == '(')
                open++;
            else if (ch == ')' && --open == 0) // not `const(char)[]`
                return i + 1 == type.length ? unqualifiedType(type[qualifier.length .. $ - 1]) : type;
        }
    }
    return type;
}

/// the length in mago-mi's type of a dynamic array, `int[] {length=2000}`; -1 if there is none
int magoArrayLength(string type) {
    import std.string : lastIndexOf;
    enum string LENGTH = "{length=";
    immutable ptrdiff_t i = type.lastIndexOf(LENGTH);
    if (i < 0)
        return -1;
    immutable ulong length = parseULong(type[i + LENGTH.length .. $]);
    return length < int.max ? cast(int)length : int.max;
}

/// true for the value of a null pointer or class reference: it has no children to read
bool isNullValue(string value) {
    if (value == "null")
        return true;
    if (value.length < 3 || !value.startsWith("0x"))
        return false;
    foreach (char ch; value[2 .. $])
        if (ch != '0')
            return false;
    return true;
}

/// names that occur more than once in `vars`
bool[string] duplicateNames(DebugVariable[] vars) {
    bool[string] seen, res;
    foreach (v; vars) {
        if (v.name in seen)
            res[v.name] = true;
        seen[v.name] = true;
    }
    return res;
}

unittest {
    assert(threadFrameParams(2, 1) == " --thread 2 --frame 1");
    assert(quoteMIExpr("counter") == "counter" && quoteMIExpr("p.x") == "p.x");
    assert(quoteMIExpr("*(arr).ptr@3") == `"*(arr).ptr@3"`);
    assert(quoteMIExpr(`a "b" \ c`) == `"a \"b\" \\ c"`);
    assert(quoteMIExpr("") == `""`);
    assert(isFieldPath("a") && isFieldPath("a.b.c1") && !isFieldPath("") && !isFieldPath("a.") && !isFieldPath("a + b") && !isFieldPath("*a")
        && !isFieldPath("a[1]") && !isFieldPath("a->b"));
    assert(unqualifiedType("const(string) &") == "string" && unqualifiedType("int [] &") == "int []" && unqualifiedType("const(int[])") == "int[]");
    assert(unqualifiedType("const string") == "string" && unqualifiedType("const const(int)[]") == "const(int)[]");
    assert(unqualifiedType("const(char)[]") == "const(char)[]" && unqualifiedType("shared(const(P))") == "P" && unqualifiedType("P") == "P");
    assert(fieldBase("*p") == "p" && fieldBase("*(a + 1)") == "*(a + 1)" && fieldBase("a.b") == "a.b" && fieldBase(null) is null);
    assert(cPaths(null) is null && cPaths("a") == ["a"] && cPaths("*p") == ["*p"]);
    assert(cPaths("app.nums") == ["app.nums", "'app.nums'"]);
    assert(cPaths("p1.app.s.ptr[2].nums") == ["p1.app.s.ptr[2].nums", "'p1.app'.s.ptr[2].nums", "'p1.app.s'.ptr[2].nums", "'p1.app.s.ptr'[2].nums"]);
    assert(magoArrayLength("int[] {length=2000}") == 2000 && magoArrayLength("int[]*") == -1);
    assert(isNullValue("0x0") && isNullValue("0x00000000") && isNullValue("null") && !isNullValue("0x") && !isNullValue("0x10")
        && !isNullValue("0") && !isNullValue("") && !isNullValue(`0x0 "a"`));
    assert(isIndex("0") && isIndex("12") && !isIndex("") && !isIndex("x1") && !isIndex("-1"));
    assert(isIdentifier("topLeft") && isIdentifier("_x1") && !isIdentifier("object.Object") && !isIdentifier("*ip"));
    assert(!isIdentifier("") && !isIdentifier("1x"));
    assert(operandExpr("shape") == "shape" && operandExpr("r.topLeft") == "r.topLeft" && operandExpr("a.ptr[2]") == "a.ptr[2]");
    assert(operandExpr("*ip") == "(*ip)" && operandExpr("a + b") == "(a + b)");
    assert(parseULong("3") == 3 && parseULong("1000000") == 1_000_000 && parseULong("") == 0 && parseULong("x") == 0);
    assert(parseULong("18446744073709551615") == ulong.max && parseULong("18446744073709551614") == ulong.max - 1);
    assert(parseULong("18446744073709551616") == ulong.max && parseULong("100000000000000000003") == ulong.max);
    DebugVariable named(string name) {
        auto v = new DebugVariable();
        v.name = name;
        return v;
    }
    assert(duplicateNames([named("x"), named("i"), named("x"), named("x")]).keys == ["x"]);
    assert(duplicateNames([named("x"), named("i")]).length == 0);
}

/// appends --thread parameter to command text if threadId != 0
string appendThreadParam(string src, ulong threadId) {
    if (!threadId)
        return src;
    return src ~= " --thread " ~ to!string(threadId);
}

// registers (#735): the names once, then the general registers by number, or all; a debugger without the register
// commands (mago-mi): its error, at once for later requests
unittest {
    static class Recorder : DebuggerCallback {
        string[] results;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {
            import std.format : format;
            string s = format("%d", token);
            foreach (r; registers)
                s ~= format(" %d:%s=%s%s", r.number, r.name, r.value, r.general ? "" : "*");
            results ~= s ~ (hasOthers ? " others" : "") ~ (error is null ? "" : " error " ~ error);
        }
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    GDBRequest pending(size_t i) { return gdb._requests._pendingRequests[i]; }

    // the first request reads the names, then the general registers (GDB, x86-64: as GDB 15 lists them)
    gdb.requestRegisters(1, 0, 7, false);
    assert(pending(0).command == "-data-list-register-names");
    pending(0).params = parseMI(`register-names=["rax","rbx","rip","eflags","st0","xmm0","","eax"]`);
    pending(0).onResult();
    assert(recorder.results.length == 0
        && pending(1).command == "-data-list-register-values --thread 1 --frame 0 --skip-unavailable x 0 1 2 3");
    pending(1).params = parseMI(`register-values=[{number="0",value="0x1"},{number="1",value="0x7ff0"},`
        ~ `{number="2",value="0x5555555688e8"},{number="3",value="0x202"}]`);
    pending(1).onResult();
    assert(recorder.results == ["7 0:rax=0x1 1:rbx=0x7ff0 2:rip=0x5555555688e8 3:eflags=0x202 others"]);

    // all of them, in another frame; a number without a name is left out
    recorder.results = null;
    gdb.requestRegisters(2, 1, 8, true);
    assert(pending(2).command == "-data-list-register-values --thread 2 --frame 1 --skip-unavailable x");
    pending(2).params = parseMI(`register-values=[{number="0",value="0x2"},{number="5",value="{v4_float = {0x0, 0x0}}"},`
        ~ `{number="6",value="0x0"},{number="7",value="0x2"}]`);
    pending(2).onResult();
    assert(recorder.results == ["8 0:rax=0x2 5:xmm0={v4_float = {0x0, 0x0}}* 7:eax=0x2* others"]);

    // a failed read: the error, the names stay
    recorder.results = null;
    gdb.requestRegisters(1, 9, 9, false);
    pending(3).params = parseMI(`msg="No frame at level 9."`);
    pending(3).onError();
    assert(recorder.results == ["9 others error No frame at level 9."]);
    gdb.requestRegisters(1, 0, 10, false);
    assert(pending(4).command == "-data-list-register-values --thread 1 --frame 0 --skip-unavailable x 0 1 2 3");

    // a names request that fails otherwise: asked again
    auto other = new GDBInterface();
    other.setDebuggerCallback(recorder);
    recorder.results = null;
    other.requestRegisters(1, 0, 1, false);
    other._requests._pendingRequests[0].params = parseMI(`msg="Thread 1 is running"`);
    other._requests._pendingRequests[0].onError();
    other.requestRegisters(1, 0, 2, false);
    assert(recorder.results == ["1 error Thread 1 is running"]
        && other._requests._pendingRequests[1].command == "-data-list-register-names");

    // lldb-mi reads the selected frame: the thread and frame are selected first
    auto lldb = new GDBInterface();
    lldb.setDebuggerCallback(recorder);
    lldb.setDebuggerExecutable("/usr/bin/lldb-mi");
    lldb.requestRegisters(2, 1, 1, true);
    lldb._requests._pendingRequests[0].params = parseMI(`register-names=["rax","rflags","xmm0"]`);
    lldb._requests._pendingRequests[0].onResult();
    string[] lldbCommands;
    foreach (r; lldb._requests._pendingRequests[1 .. $])
        lldbCommands ~= r.command;
    assert(lldbCommands == ["-thread-select 2", "-stack-select-frame 1",
        "-data-list-register-values --thread 2 --frame 1 --skip-unavailable x"]);

    // mago-mi: no register commands (it echoes the command line, with the token); asked once
    auto mago = new GDBInterface();
    mago.setDebuggerCallback(recorder);
    recorder.results = null;
    mago.requestRegisters(1, 0, 1, false);
    mago._requests._pendingRequests[0].params = parseMI(`msg="Undefined MI command: 29-data-list-register-names",code="undefined-command"`);
    mago._requests._pendingRequests[0].onError();
    mago.requestRegisters(1, 0, 2, true);
    assert(recorder.results == ["1 error Undefined MI command: 29-data-list-register-names",
        "2 error Undefined MI command: 29-data-list-register-names"]);
    assert(mago._requests._pendingRequests.length == 1);
    // no names at all: the same
    auto none = new GDBInterface();
    none.setDebuggerCallback(recorder);
    recorder.results = null;
    none.requestRegisters(1, 0, 3, false);
    none._requests._pendingRequests[0].params = parseMI(`register-names=[]`);
    none._requests._pendingRequests[0].onResult();
    assert(recorder.results == ["3 error -data-list-register-names: no registers"]);
}

// memory (#653): an expression's address from a one-byte read, else from its value; ranges that can't be read as
// a whole are read again in chunks; writes; a debugger without the commands (mago-mi before rainers/mago#44): its
// error, at once for later requests
unittest {
    static class Recorder : DebuggerCallback {
        string[] results;
        DebugThreadList[] infos;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        DebugVariable value;
        void onExpression(ulong token, DebugVariable v, string error) {
            value = v;
            results ~= "value " ~ to!string(token) ~ " " ~ error;
        }
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {
            infos ~= threads;
            results ~= "frame " ~ to!string(token) ~ " " ~ to!string(threadId) ~ " " ~ to!string(frame) ~ " " ~ error;
        }
        void onAddress(ulong token, string expression, ulong address, string error) {
            import std.format : format;
            results ~= format("%d %s 0x%x", token, expression, address) ~ (error is null ? "" : " error " ~ error);
        }
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {
            import std.format : format;
            string s = format("%d 0x%x %d", token, address, length);
            foreach (b; blocks)
                s ~= format(" 0x%x:%(%02x%)", b.address, b.bytes);
            results ~= s ~ (error is null ? "" : " error " ~ error);
        }
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {
            import std.format : format;
            results ~= format("%d written 0x%x %d", token, address, length) ~ (error is null ? "" : " error " ~ error);
        }
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    GDBRequest pending(size_t i) { return gdb._requests._pendingRequests[i]; }

    // threads, stack and variables of a frame (#807): one request after the other
    void reply(string expected, string result, bool ok = true) {
        GDBRequest r = pending(0);
        assert(r.command == expected, r.command);
        gdb._requests._pendingRequests = gdb._requests._pendingRequests[1 .. $];
        r.params = parseMI(result);
        if (ok)
            r.onResult();
        else
            r.onError();
    }
    enum THREADS = `threads=[{id="2",target-id="T2",frame={level="0",addr="0x2",func="g",args=[]},state="stopped"},`
        ~ `{id="1",target-id="T1",frame={level="0",addr="0x1",func="f",args=[]},state="stopped"}],current-thread-id="1"`;
    enum STACK = `stack=[frame={level="0",addr="0x2",func="g",file="a.d",fullname="/a.d",line="7"},frame={level="1",addr="0x3",func="D main"}]`;
    gdb._stoppedThreadId = 2; // the user looks at the thread 1
    gdb.requestFrameInfo(0, 1, 5);
    reply("-thread-info", THREADS);
    reply("-stack-list-frames --thread 2", STACK);
    reply("-stack-list-variables --thread 2 --frame 1 --all-values", `variables=[{name="a",arg="1",value="7"},{name="p",value="{x = 3}"}]`);
    reply("-stack-list-variables --thread 2 --frame 1 --simple-values",
        `variables=[{name="a",arg="1",type="int",value="7"},{name="p",type="a.P"}]`);
    assert(recorder.results == ["frame 5 2 1 "] && !gdb._requests._pendingRequests.length);
    DebugThread found = recorder.infos[0].findThread(2);
    assert(found.stack.length == 2 && found.stack[1].locals[1].type == "a.P" && found.stack[1].locals[1].value == "{x = 3}");
    // without -stack-list-variables, and without both
    foreach (ok; [true, false]) {
        gdb.requestFrameInfo(2, 0, 5);
        reply("-thread-info", THREADS);
        reply("-stack-list-frames --thread 2", STACK);
        reply("-stack-list-variables --thread 2 --frame 0 --all-values", `msg="Undefined"`, false);
        reply("-stack-list-locals --thread 2 --frame 0 1", ok ? `locals=[{name="b",value="8"}]` : `msg="No frame"`, ok);
    }
    assert(recorder.results[1 .. $] == ["frame 5 2 0 ", "frame 5 2 0 No frame"]);
    assert(recorder.infos[1].findThread(2).stack[0].locals[0].value == "8");
    recorder.results = recorder.results[0 .. 1];
    gdb.execStepOut(2);
    assert(pending(0).command == "-exec-finish --thread 2 --frame 0");
    gdb._requests._pendingRequests = null;
    // what doesn't exist
    gdb.requestFrameInfo(1, 2, 6);
    reply("-thread-info", THREADS);
    reply("-stack-list-frames --thread 1", STACK);
    gdb.requestFrameInfo(3, 0, 7);
    reply("-thread-info", THREADS);
    gdb.requestFrameInfo(1, 0, 8);
    reply("-thread-info", `msg="broken"`, false);
    assert(recorder.results[1 .. $] == ["frame 6 1 2 There is no frame 2: the thread has 2", "frame 7 3 0 There is no thread 3",
        "frame 8 1 0 broken"]);

    // an expression with its children (#807): GDB
    recorder.results = null;
    void skip(string[] expected...) { // commands whose answers aren't used
        foreach (cmd; expected)
            reply(cmd, ``);
    }
    enum CREATE = "-var-create --thread 2 --frame 1 - * ";
    enum VALUE = "-data-evaluate-expression --thread 2 --frame 1 ";
    void evaluated(string expected, string result, bool ok = true) { // no function calls meanwhile
        skip("-gdb-set may-call-functions off");
        reply(expected, result, ok);
        skip("-gdb-set may-call-functions on");
    }
    void inC(string expected, string result, bool ok = true) {
        skip("-gdb-set may-call-functions off", "-gdb-set language c");
        reply(expected, result, ok);
        skip("-gdb-set language auto", "-gdb-set may-call-functions on");
    }
    gdb.requestExpression(0, 1, "c", 2, 3, 11);
    reply("-gdb-show may-call-functions", `value="on"`);
    evaluated(CREATE ~ "c", `name="var1",numchild="4",value="0x7f20",type="d.C *",has_more="0"`);
    reply("-var-list-children --all-values var1 0 3", `numchild="3",children=[`
        ~ `child={name="var1.b",exp="d.B",numchild="1",value="{...}",type="d.B"},`
        ~ `child={name="var1.next",exp="next",numchild="4",value="0x0",type="d.C *"},`
        ~ `child={name="var1.list",exp="list",numchild="2",value="{...}",type="int []"}],has_more="1"`);
    // a field of the base class is read as one of the object; the null reference has no children
    reply("-var-list-children --all-values var1.b 0 3", `numchild="1",children=[child={name="var1.b.p",exp="p",numchild="2",value="{...}",type="d.P"}],has_more="0"`);
    evaluated(VALUE ~ "c.p", `value="{x = 1}"`);
    enum LENGTH5 = `children=[child={name="l",exp="length",numchild="0",value="5",type="ulong"},child={name="p",exp="ptr",numchild="1",value="0x1",type="int *"}]`;
    reply("-var-list-children --all-values var1.list", LENGTH5);
    reply("-var-info-path-expression var1.list", `path_expr="(c)->list"`);
    reply("-gdb-show language", `value="auto; currently d"`);
    inC(CREATE ~ `"*((c)->list).ptr@3"`, `name="var2",numchild="3",value="[3]",type="int [3]"`);
    reply("-var-list-children --all-values var2 0 3", `numchild="1",children=[child={name="var2.0",exp="0",numchild="0",value="8",type="int"},`
        ~ `child={name="var2.1",exp="1",numchild="0",value="9",type="int"},child={name="var2.2",exp="2",numchild="0",value="10",type="int"}],has_more="0"`);
    skip("-var-delete var1", "-var-delete var2");
    assert(recorder.results == ["value 11 "] && !gdb._requests._pendingRequests.length);
    DebugVariable v = recorder.value;
    assert(v.name == "c" && v.numChildren == 4 && v.children.length == 3 && v.children[0].children[0].value == "{x = 1}");
    assert(v.children[1].numChildren == 0 && v.children[2].numChildren == 5 && v.children[2].children.length == 3);
    assert(v.children[2].children[2].name == "[2]" && v.children[2].children[2].value == "10");
    assert(!gdb._varObjects.length && !gdb._rootVarObjects.length);
    // no children wanted: the whole value; a text: more of it than GDB shows
    gdb.requestExpression(0, 1, "p", 0, 3, 12);
    evaluated(CREATE ~ "p", `name="var3",numchild="2",value="{...}",type="d.P"`);
    evaluated(VALUE ~ "p", `value="{x = 1, y = 2}"`);
    skip("-var-delete var3");
    assert(recorder.value.value == "{x = 1, y = 2}" && recorder.value.numChildren == 2 && !recorder.value.children.length);
    gdb.requestExpression(0, 1, "s", 1, 3, 13);
    evaluated(CREATE ~ "s", `name="var4",numchild="2",value="{...}",type="string"`);
    reply("-gdb-show print elements", `value="200"`);
    skip("-gdb-set print elements 8000");
    evaluated(VALUE ~ "s", `value="abc"`);
    skip("-gdb-set print elements 200", "-var-delete var4");
    assert(recorder.value.value == "abc" && recorder.value.numChildren == 0);
    // errors: `-var-create` doesn't say what is wrong, or gives an empty value
    gdb.requestExpression(0, 1, "nosuch", 1, 3, 14);
    evaluated(CREATE ~ "nosuch", `msg="-var-create: unable to create variable object"`, false);
    evaluated(VALUE ~ "nosuch", `msg="No symbol"`, false);
    gdb.requestExpression(1, 9, "x", 1, 3, 15);
    evaluated("-var-create --thread 1 --frame 9 - * x", `msg="Invalid frame id: 9"`, false);
    gdb.requestExpression(0, 1, "*p", 1, 3, 16);
    evaluated(CREATE ~ `"*p"`, `name="var5",numchild="0",value="",type="int"`);
    evaluated(VALUE ~ `"*p"`, `msg="Cannot access memory"`, false);
    skip("-var-delete var5");
    assert(recorder.results[1 .. $] == ["value 12 ", "value 13 ", "value 14 No symbol", "value 15 Invalid frame id: 9", "value 16 Cannot access memory"]);
    // an array that C mode doesn't find: element by element; one whose length can't be read isn't empty
    gdb.requestExpression(0, 1, "m.a", 1, 2, 17);
    evaluated(CREATE ~ "m.a", `name="var6",numchild="2",value="{...}",type="int []"`);
    reply("-var-list-children --all-values var6", LENGTH5);
    reply("-var-info-path-expression var6", `path_expr="m.a"`);
    inC(CREATE ~ `"*(m.a).ptr@2"`, `msg="-var-create: unable"`, false);
    evaluated(CREATE ~ `"m.a.ptr[0]"`, `name="var7",numchild="0",value="1",type="int"`);
    evaluated(CREATE ~ `"m.a.ptr[1]"`, `name="var8",numchild="0",value="2",type="int"`);
    skip("-var-delete var6", "-var-delete var7", "-var-delete var8");
    v = recorder.value;
    assert(v.numChildren == 5 && v.children.length == 2 && v.children[1].name == "[1]" && v.children[1].value == "2");
    gdb.requestExpression(0, 1, "q.a", 1, 2, 18);
    evaluated(CREATE ~ "q.a", `name="var9",numchild="2",value="{...}",type="int []"`);
    reply("-var-list-children --all-values var9", `children=[child={name="l",exp="length",numchild="0",value="",type="ulong"}]`);
    evaluated(VALUE ~ "q.a", `msg="Cannot access memory"`, false);
    skip("-var-delete var9");
    assert(recorder.results[$ - 1] == "value 18 Cannot access memory");
    // a text field of `*c`, which is read as `c.name`; the parser rejects it all the same
    gdb.requestExpression(0, 1, "*c", 1, 3, 19);
    evaluated(CREATE ~ `"*c"`, `name="var10",numchild="1",value="{...}",type="d.C"`);
    reply("-var-list-children --all-values var10 0 3", `children=[child={name="var10.name",exp="name",numchild="2",value="{...}",type="string"}]`);
    evaluated(VALUE ~ "c.name", `msg="A syntax error"`, false);
    reply("-var-list-children --all-values var10.name", LENGTH5);
    inC(VALUE ~ `"*(char *)0x1@5"`, `value="hello"`);
    skip("-var-delete var10");
    assert(recorder.value.children[0].value == "hello");
    // fields of the base class that the derived class hides aren't read through the object, others are
    gdb.requestExpression(0, 1, "c", 2, 3, 23);
    evaluated(CREATE ~ "c", `name="v",numchild="2",value="0x7f20",type="d.C *"`);
    reply("-var-list-children --all-values v 0 3", `children=[child={name="v.b",exp="d.B",numchild="3",value="{...}",type="d.B"},`
        ~ `child={name="v.p",exp="p",numchild="0",value="1",type="int"},child={name="v.s",exp="s",numchild="0",value="2",type="int"}]`);
    reply("-var-list-children --all-values v.b 0 3", `children=[child={name="v.b.p",exp="p",numchild="2",value="{...}",type="d.P"},`
        ~ `child={name="v.b.s",exp="s",numchild="2",value="{...}",type="string"},child={name="v.b.q",exp="q",numchild="2",value="{...}",type="d.P"}]`);
    reply("-var-list-children --all-values v.b.s", LENGTH5);
    inC(VALUE ~ `"*(char *)0x1@5"`, `value="basic"`);
    evaluated(VALUE ~ "c.q", `value="{x = 1}"`);
    skip("-var-delete v");
    v = recorder.value.children[0];
    assert(v.children[0].value == "{...}" && v.children[0].numChildren == 2 && v.children[1].value == "basic" && v.children[2].value == "{x = 1}");
    // `ref` parameters: an evaluation gives only their address; the access groups of C++
    gdb.requestExpression(0, 1, "r", 0, 3, 24);
    evaluated(CREATE ~ "r", `name="v",numchild="2",value="{...}",type="d.P &"`);
    evaluated(VALUE ~ "r", `value="@0x7ff0"`);
    skip("-var-delete v");
    assert(recorder.value.value == "{...}" && recorder.value.numChildren == 2);
    gdb.requestExpression(0, 1, "k", 1, 3, 25);
    evaluated(CREATE ~ "k", `name="v",numchild="1",value="0x7f20",type="K *"`);
    reply("-var-list-children --all-values v 0 3", `children=[child={name="v.g",exp="public",numchild="1",value=""}]`);
    reply("-var-list-children --all-values v.g 0 3", `children=[child={name="v.g.n",exp="n",numchild="0",value="5",type="int"}]`);
    skip("-var-delete v");
    assert(recorder.value.children[0].children[0].value == "5");
    // a pointer to a pointer
    gdb.requestExpression(0, 1, "pp", 2, 3, 26);
    evaluated(CREATE ~ "pp", `name="v",numchild="1",value="0x10",type="d.P **"`);
    reply("-var-list-children --all-values v 0 3", `children=[child={name="v.p",exp="*pp",numchild="1",value="0x20",type="d.P *"}]`);
    reply("-var-list-children --all-values v.p 0 3", `children=[child={name="v.p.p",exp="**pp",numchild="2",value="{...}",type="d.P"}]`);
    evaluated(VALUE ~ `"*(*pp)"`, `value="{x = 1}"`);
    skip("-var-delete v");
    assert(recorder.value.children[0].children[0].value == "{x = 1}");
    // the program goes on meanwhile: no answer, nothing is left
    immutable size_t answers = recorder.results.length;
    gdb.requestExpression(0, 1, "c", 2, 3, 20);
    evaluated(CREATE ~ "c", `name="var11",numchild="1",value="0x7f20",type="d.C *"`);
    gdb._runs++;
    reply("-var-list-children --all-values var11 0 3", `numchild="1",children=[child={name="var11.x",exp="x",numchild="2",value="{...}",type="d.P"}]`);
    skip("-var-delete var11");
    gdb.requestExpression(0, 1, "c", 2, 3, 21);
    gdb._runs++;
    evaluated(CREATE ~ "c", `name="var12",numchild="1",value="0x7f20",type="d.C *"`);
    skip("-var-delete var12");
    assert(recorder.results.length == answers && !gdb._requests._pendingRequests.length);
    // the stop was reported without a thread; a debugger without the setting for calls
    gdb._stoppedThreadId = 0;
    gdb._functionCalls = null;
    gdb.requestExpression(0, 1, "n", 1, 3, 22);
    reply("-thread-info", THREADS);
    reply("-gdb-show may-call-functions", `msg="No symbol"`, false);
    reply("-var-create --thread 1 --frame 1 - * n", `name="var13",numchild="0",value="4",type="int"`);
    skip("-var-delete var13");
    assert(recorder.results[$ - 1] == "value 22 " && recorder.value.value == "4" && !gdb._requests._pendingRequests.length);
    gdb._stoppedThreadId = 0;
    gdb._gdbLanguage = null;
    recorder.results = null;

    // an expression whose memory can be read: the block's address
    gdb.requestAddress(1, 0, "&buf[2]", 1);
    assert(pending(0).command == `-data-read-memory-bytes --thread 1 --frame 0 "&buf[2]" 1`);
    pending(0).params = parseMI(`memory=[{begin="0x00007fffffffdb22",offset="0x0",end="0x00007fffffffdb23",contents="6c"}]`);
    pending(0).onResult();
    assert(recorder.results == ["1 &buf[2] 0x7fffffffdb22"]);

    // a null pointer: the read fails, its value is the address
    recorder.results = null;
    gdb.requestAddress(1, 1, "p", 2);
    pending(1).params = parseMI(`msg="Unable to read memory."`);
    pending(1).onError();
    assert(pending(2).command == "-data-evaluate-expression --thread 1 --frame 1 p");
    pending(2).params = parseMI(`value="0x0"`);
    pending(2).onResult();
    // a value without an address: the read's error; an unknown symbol: the evaluation's
    gdb.requestAddress(1, 0, "s", 3);
    pending(3).params = parseMI(`msg="Unable to read memory."`);
    pending(3).onError();
    pending(4).params = parseMI(`value="\"hello\""`);
    pending(4).onResult();
    gdb.requestAddress(1, 0, "nosuch", 4);
    pending(5).params = parseMI(`msg="No symbol \"nosuch\" in current context."`);
    pending(5).onError();
    pending(6).params = parseMI(`msg="No symbol \"nosuch\" in current context."`);
    pending(6).onError();
    assert(recorder.results == ["2 p 0x0", "3 s 0x0 error Unable to read memory.",
        `4 nosuch 0x0 error No symbol "nosuch" in current context.`]);

    // a range that can be read; GDB's partial answer: the readable blocks
    recorder.results = null;
    gdb.requestMemory(0x1000, 32, 5);
    assert(pending(7).command == "-data-read-memory-bytes 0x1000 32");
    pending(7).params = parseMI(`memory=[{begin="0x1000",offset="0x0",end="0x1002",contents="0102"},`
        ~ `{begin="0x1010",offset="0x10",end="0x1011",contents="ff"}]`);
    pending(7).onResult();
    assert(recorder.results == ["5 0x1000 32 0x1000:0102 0x1010:ff"]);

    // a range that can't be read as a whole: in chunks, one after another
    recorder.results = null;
    gdb.requestMemory(0x2000, 40, 6);
    pending(8).params = parseMI(`msg="Unable to read memory."`);
    pending(8).onError();
    assert(pending(9).command == "-data-read-memory-bytes 0x2000 16" && gdb._requests._pendingRequests.length == 10);
    pending(9).params = parseMI(`msg="Unable to read memory."`);
    pending(9).onError();
    assert(pending(10).command == "-data-read-memory-bytes 0x2010 16");
    pending(10).params = parseMI(`memory=[{begin="0x2010",offset="0x0",end="0x2020",contents="00112233445566778899aabbccddeeff"}]`);
    pending(10).onResult();
    assert(pending(11).command == "-data-read-memory-bytes 0x2020 8" && recorder.results.length == 0);
    pending(11).params = parseMI(`msg="Unable to read memory."`);
    pending(11).onError();
    assert(recorder.results == ["6 0x2000 40 0x2010:00112233445566778899aabbccddeeff"]);
    // none of the chunks: the first error; a range of one chunk isn't read again
    recorder.results = null;
    gdb.requestMemory(0, 32, 7);
    pending(12).params = parseMI(`msg="Unable to read memory."`);
    pending(12).onError();
    foreach (i; 13 .. 15) {
        pending(i).params = parseMI(`msg="Cannot access memory at address 0x0"`);
        pending(i).onError();
    }
    gdb.requestMemory(0, 16, 8);
    pending(15).params = parseMI(`msg="Unable to read memory."`);
    pending(15).onError();
    assert(recorder.results == ["7 0x0 32 error Unable to read memory.", "8 0x0 16 error Unable to read memory."]);
    assert(gdb._requests._pendingRequests.length == 16);

    // writes: the bytes in hex; the result or the error
    recorder.results = null;
    ubyte[] bytes = [0x0a, 0xff, 0x00];
    gdb.writeMemory(0x7fffffffdb20, bytes, 9);
    assert(pending(16).command == "-data-write-memory-bytes 0x7fffffffdb20 0aff00");
    pending(16).params = parseMI(``);
    pending(16).onResult();
    gdb.writeMemory(0x401000, [0x90], 10);
    pending(17).params = parseMI(`msg="Could not write memory to address 0x401000"`);
    pending(17).onError();
    assert(recorder.results == ["9 written 0x7fffffffdb20 3", "10 written 0x401000 1 error Could not write memory to address 0x401000"]);

    // lldb-mi evaluates in the selected frame: the thread and frame are selected first
    auto lldb = new GDBInterface();
    lldb.setDebuggerCallback(recorder);
    lldb.setDebuggerExecutable("/usr/bin/lldb-mi");
    lldb.requestAddress(2, 1, "&b", 1);
    string[] lldbCommands;
    foreach (r; lldb._requests._pendingRequests)
        lldbCommands ~= r.command;
    assert(lldbCommands == ["-thread-select 2", "-stack-select-frame 1",
        `-data-read-memory-bytes --thread 2 --frame 1 "&b" 1`]);

    // an older mago-mi (before rainers/mago#44): no memory commands; later requests get the error without a command
    auto mago = new GDBInterface();
    mago.setDebuggerCallback(recorder);
    recorder.results = null;
    mago.requestMemory(0x1000, 64, 1);
    mago._requests._pendingRequests[0].params = parseMI(`msg="Undefined MI command: 12-data-read-memory-bytes 0x1000 64",code="undefined-command"`);
    mago._requests._pendingRequests[0].onError();
    mago.requestAddress(1, 0, "&x", 2);
    mago.requestMemory(0x1000, 16, 3);
    assert(mago._requests._pendingRequests.length == 1);
    assert(recorder.results == ["1 0x1000 64 error Undefined MI command: 12-data-read-memory-bytes 0x1000 64",
        "2 &x 0x0 error Undefined MI command: 12-data-read-memory-bytes 0x1000 64",
        "3 0x1000 16 error Undefined MI command: 12-data-read-memory-bytes 0x1000 64"]);
    // a write: the same; a write first: later writes get its error, reads are still sent
    recorder.results = null;
    mago.writeMemory(0x1000, [1], 4);
    auto mago3 = new GDBInterface();
    mago3.setDebuggerCallback(recorder);
    mago3.writeMemory(0x1000, [1], 1);
    assert(mago3._requests._pendingRequests[0].command == "-data-write-memory-bytes 0x1000 01");
    mago3._requests._pendingRequests[0].params = parseMI(`msg="Undefined MI command: 7-data-write-memory-bytes 0x1000 01",code="undefined-command"`);
    mago3._requests._pendingRequests[0].onError();
    mago3.requestMemory(0x1000, 16, 2);
    mago3.writeMemory(0x1000, [2], 3);
    assert(mago._requests._pendingRequests.length == 1 && mago3._requests._pendingRequests.length == 2);
    assert(mago3._requests._pendingRequests[1].command == "-data-read-memory-bytes 0x1000 16");
    assert(recorder.results == ["4 written 0x1000 1 error Undefined MI command: 12-data-read-memory-bytes 0x1000 64",
        "1 written 0x1000 1 error Undefined MI command: 7-data-write-memory-bytes 0x1000 01",
        "3 written 0x1000 1 error Undefined MI command: 7-data-write-memory-bytes 0x1000 01"]);
    // an expression first: the same
    auto mago2 = new GDBInterface();
    mago2.setDebuggerCallback(recorder);
    recorder.results = null;
    mago2.requestAddress(1, 0, "&x", 1);
    mago2._requests._pendingRequests[0].params = parseMI(`msg="Undefined MI command: 5-data-read-memory-bytes --thread 1 --frame 0 &x 1",code="undefined-command"`);
    mago2._requests._pendingRequests[0].onError();
    mago2.requestMemory(0x1000, 16, 2);
    assert(mago2._requests._pendingRequests.length == 1);
    assert(recorder.results == ["1 &x 0x0 error Undefined MI command: 5-data-read-memory-bytes --thread 1 --frame 0 &x 1",
        "2 0x1000 16 error Undefined MI command: 5-data-read-memory-bytes --thread 1 --frame 0 &x 1"]);
}

// disassembly (#652): the whole function (GDB), else the code after the address (lldb-mi, code without a symbol),
// then from the function's start when the first instruction's offset is known; the error of the last step if
// nothing can be disassembled (mago-mi before rainers/mago#44)
unittest {
    static class Recorder : DebuggerCallback {
        string[] results;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {
            import std.format : format;
            string s = format("%x", address);
            foreach (l; lines)
                s ~= l.isSource ? format(" L%d", l.line) : format(" %x", l.address);
            results ~= s ~ (error is null ? "" : " error " ~ error);
        }
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    GDBRequest pending(size_t i) { return gdb._requests._pendingRequests[i]; }

    // GDB: the function
    gdb.requestDisassembly(0x1008);
    assert(pending(0).command == "-data-disassemble -a 0x1008 -- 4");
    pending(0).params = parseMI(`asm_insns=[src_and_asm_line={line="3",fullname="/a.d",line_asm_insn=[`
        ~ `{address="0x1000",offset="0",inst="push"},{address="0x1008",offset="8",inst="nop"}]}]`);
    pending(0).onResult();
    assert(recorder.results == ["1008 L3 1000 1008"]);

    // lldb-mi: no -a; the code after the address, then from the function's start
    recorder.results = null;
    gdb.requestDisassembly(0x1008);
    pending(1).params = parseMI(`msg="Mandatory args not found: s, e"`);
    pending(1).onError();
    assert(pending(2).command == "-data-disassemble -s 0x1008 -e 0x1208 -- 1");
    pending(2).params = parseMI(`asm_insns=[src_and_asm_line={line="3",fullname="/a.d",line_asm_insn=[`
        ~ `{address="0x1008",offset="8",inst="nop"}]}]`);
    pending(2).onResult();
    assert(recorder.results.length == 0 && pending(3).command == "-data-disassemble -s 0x1000 -e 0x1208 -- 1");
    pending(3).onError(); // the start can't be disassembled: the code after the address
    assert(recorder.results == ["1008 L3 1008"]);

    // code without a symbol: no offset, no third step; nothing at all (an older mago-mi): the error
    recorder.results = null;
    gdb.requestDisassembly(0x2000);
    pending(4).onError();
    pending(5).params = parseMI(`asm_insns=[{address="0x2000",inst="ret"}]`);
    pending(5).onResult();
    assert(recorder.results == ["2000 2000"] && gdb._requests._pendingRequests.length == 6);
    recorder.results = null;
    gdb.requestDisassembly(0x2000);
    pending(6).params = parseMI(`msg="Undefined MI command: data-disassemble"`);
    pending(6).onError();
    pending(7).params = parseMI(`msg="Undefined MI command: data-disassemble"`);
    pending(7).onError();
    assert(recorder.results == ["2000 error Undefined MI command: data-disassemble"]);
}

// stepping by instruction (#652): the MI commands, for the thread when one is given
unittest {
    auto gdb = new GDBInterface();
    gdb.execStepInstruction(2);
    gdb.execNextInstruction(2);
    gdb.execStepInstruction(0);
    assert(gdb._requests._pendingRequests.length == 3);
    assert(gdb._requests._pendingRequests[0].command == "-exec-step-instruction --thread 2");
    assert(gdb._requests._pendingRequests[1].command == "-exec-next-instruction --thread 2");
    assert(gdb._requests._pendingRequests[2].command == "-exec-step-instruction");
}

// -var-assign (#651): the command quotes the expression; an assignment to variables that were replaced, or to an id
// without a variable object, is answered at once as failed, without a message
unittest {
    static class Recorder : DebuggerCallback {
        string[] results;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {
            results ~= to!string(generation) ~ " " ~ id ~ " " ~ to!string(success) ~ " " ~ (message is null ? "null" : message);
        }
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    assert(gdb.new VarAssignRequest(1, "a", "var1", "42").command == "-var-assign var1 42");
    assert(gdb.new VarAssignRequest(1, "a", "var1", "x + 1").command == `-var-assign var1 "x + 1"`);
    gdb.assignVariable(1, 0, gdb._varGeneration, "a", "42"); // no variable object
    assert(recorder.results == [to!string(gdb._varGeneration) ~ " a false null"]);
    recorder.results = null;
    gdb._varObjects["a"] = GDBInterface.VarObjInfo("var1", "a", "int");
    gdb.assignVariable(1, 0, gdb._varGeneration + 1, "a", "42"); // another generation: not sent
    assert(recorder.results == [to!string(gdb._varGeneration + 1) ~ " a false null"]);
    assert(gdb._requests._pendingRequests.length == 0);
    recorder.results = null;
    gdb.assignVariable(1, 0, gdb._varGeneration, "a", "x + 1"); // queued until GDB's prompt, answered by its result
    assert(recorder.results.length == 0 && gdb._requests._pendingRequests.length == 1);
    assert(gdb._requests._pendingRequests[0].command == `-var-assign var1 "x + 1"`);
}

// children are sent at once (#641): compound values in GDB's short form are marked incomplete, and are read for the
// ids requested, one command after another; a request for replaced variables stops
unittest {
    static class Recorder : DebuggerCallback {
        DebugVariable[] children;
        string[] valueIds;
        string[] values;
        int valueReplies;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) { this.children = children; }
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {
            valueReplies++;
            valueIds = ids;
            this.values = values;
        }
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    gdb._varObjects["p"] = GDBInterface.VarObjInfo("var1", "p", "S");
    auto list = gdb.new VarListChildrenRequest("p", GDBInterface.VarObjInfo("var1", "p", "S", "p"), false);
    list.params = parseMI(`numchild="3",children=[child={name="var1.a",exp="a",numchild="2",value="{...}",type="t.T"},`
        ~ `child={name="var1.x",exp="x",numchild="0",value="1",type="int"},`
        ~ `child={name="var1.s",exp="s",numchild="2",value="{length = 3, ptr = 0x1}",type="string"}],has_more="0"`);
    list.onResult();
    assert(recorder.children.length == 3 && gdb._requests._pendingRequests.length == 0); // nothing evaluated
    assert(recorder.children[0].valueIncomplete && !recorder.children[1].valueIncomplete
        && recorder.children[2].valueIncomplete);

    // one command at a time; failures give null; ids without an expression are skipped
    ulong generation = gdb._varGeneration;
    gdb.requestVariableValues(1, 0, generation, ["p.a", "unknown", "p.x", "p.s"]);
    GDBRequest pending(size_t i) { return gdb._requests._pendingRequests[i]; }
    assert(gdb._requests._pendingRequests.length == 1);
    assert(pending(0).command == "-data-evaluate-expression --thread 1 --frame 0 p.a");
    pending(0).params = parseMI(`value="{y = 2}"`);
    pending(0).onResult();
    assert(gdb._requests._pendingRequests.length == 2 && pending(1).command.endsWith(" p.x"));
    pending(1).onError();
    assert(gdb._requests._pendingRequests.length == 3 && pending(2).command.endsWith(" p.s"));
    assert(recorder.valueReplies == 0);
    pending(2).params = parseMI(`value="\"abc\""`);
    pending(2).onResult();
    assert(recorder.valueReplies == 1 && recorder.valueIds == ["p.a", "unknown", "p.x", "p.s"]);
    assert(recorder.values[0] == "{y = 2}" && recorder.values[1] is null && recorder.values[2] is null
        && recorder.values[3] == `"abc"`);

    // the variables are replaced meanwhile: no more commands, no reply
    gdb.requestVariableValues(1, 0, generation, ["p.a", "p.s"]);
    assert(gdb._requests._pendingRequests.length == 4);
    gdb._varGeneration++;
    pending(3).params = parseMI(`value="{y = 3}"`);
    pending(3).onResult();
    assert(gdb._requests._pendingRequests.length == 4 && recorder.valueReplies == 1);
    gdb.requestVariableValues(1, 0, generation, ["p.a"]); // an old generation: nothing sent
    assert(gdb._requests._pendingRequests.length == 4);
}

// what GDB's children don't say themselves (#923): fields of a base class are read through the object, except hidden ones;
// `const` arrays list their elements, also those whose path isn't a C expression
unittest {
    import std.typecons : BlackHole;
    static class Recorder : BlackHole!DebuggerCallback {
        DebugVariable[] children;
        int replies;
        override void onVariableChildren(ulong generation, string id, DebugVariable[] children) {
            this.children = children;
            replies++;
        }
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    void reply(string expected, string result, bool ok = true) {
        GDBRequest r = gdb._requests._pendingRequests[0];
        assert(r.command == expected, r.command);
        gdb._requests._pendingRequests = gdb._requests._pendingRequests[1 .. $];
        r.params = parseMI(result);
        if (ok)
            r.onResult();
        else
            r.onError();
    }
    void inC(string path, string result, bool ok) {
        reply("-gdb-set language c", "");
        reply(`-var-create --thread 1 --frame 0 - * "*(` ~ path ~ `).ptr@2"`, result, ok);
        reply("-gdb-set language auto", "");
    }
    enum LENGTH2 = `children=[child={name="l",exp="length",numchild="0",value="2",type="ulong"},child={name="p",exp="ptr",numchild="1",value="0x1",type="int *"}]`;
    enum ELEMENTS = `children=[child={name="e.0",exp="0",numchild="0",value="7",type="int"},child={name="e.1",exp="1",numchild="0",value="8",type="int"}]`;
    void children(string id) { gdb.requestVariableChildren(1, 0, gdb._varGeneration, id); }

    gdb._varObjects["c"] = GDBInterface.VarObjInfo("v", "c", "a.C *", "c");
    children("c");
    reply("-var-list-children --all-values v 0 1000", `children=[child={name="v.b",exp="a.B",numchild="3",value="{...}",type="a.B"},`
        ~ `child={name="v.same",exp="same",numchild="2",value="{...}",type="string"}]`);
    assert(recorder.children[0].expr is null && recorder.children[1].expr == "c.same");
    children("c.a.B");
    reply("-var-list-children --all-values v.b 0 1000", `children=[child={name="v.b.a",exp="a.A",numchild="1",value="{...}",type="a.A"},`
        ~ `child={name="v.b.t",exp="title",numchild="2",value="{...}",type="string"},`
        ~ `child={name="v.b.s",exp="same",numchild="2",value="{...}",type="string"},`
        ~ `child={name="v.b.n",exp="nums",numchild="2",value="{...}",type="const(int[])"}]`);
    DebugVariable[] fields = recorder.children;
    assert(fields[1].id == "c.a.B.title" && fields[1].expr == "c.title" && fields[1].valueIncomplete && fields[1].numChildren == 0);
    assert(fields[2].expr is null && !fields[2].valueIncomplete && fields[2].numChildren == 2 && fields[3].expr == "c.nums");
    // the class above: hidden by both
    children("c.a.B.a.A");
    reply("-var-list-children --all-values v.b.a 0 1000", `children=[child={name="x",exp="title",numchild="2",value="{...}",type="string"},`
        ~ `child={name="y",exp="same",numchild="2",value="{...}",type="string"},child={name="z",exp="own",numchild="2",value="{...}",type="string"}]`);
    assert(recorder.children[0].expr is null && recorder.children[1].expr is null && recorder.children[2].expr == "c.own");
    // GDB's path of the inherited array isn't valid in C mode
    children("c.a.B.nums");
    reply("-var-list-children --all-values v.b.n", LENGTH2);
    reply("-var-info-path-expression v.b.n", `path_expr="((c)->a.B).nums"`);
    reply("-gdb-show language", `value="auto; currently d"`);
    inC("((c)->a.B).nums", `msg="-var-create: unable"`, false);
    inC("c.nums", `name="e",numchild="2",value="[2]",type="int [2]"`, true);
    reply("-var-list-children --all-values e 0 1000", ELEMENTS);
    assert(recorder.children.length == 2 && recorder.children[1].name == "[1]" && recorder.children[1].expr == "c.nums.ptr[1]");
    // the array of a module; none of the expressions is accepted: length and pointer
    foreach (ok; [true, false]) {
        gdb._varObjects["w"] = GDBInterface.VarObjInfo("w", "a.list", "int []", "a.list");
        children("w");
        reply("-var-list-children --all-values w", LENGTH2);
        reply("-var-info-path-expression w", `path_expr="a.list"`);
        inC("a.list", `msg="No symbol"`, false);
        inC("'a.list'", ok ? `name="e",numchild="2",value="[2]",type="int [2]"` : `msg="No symbol"`, ok);
        reply("-var-list-children --all-values " ~ (ok ? "e" : "w") ~ " 0 1000", ok ? ELEMENTS : LENGTH2);
        assert(recorder.children.length == 2 && recorder.children[0].name == (ok ? "[0]" : "length"));
    }
    assert(recorder.replies == 6 && !gdb._requests._pendingRequests.length);

    // a pointer to a pointer: `ps.x` is a field of `*ps`, but `*ps` isn't the target of `*ps`
    gdb._varObjects["ps"] = GDBInterface.VarObjInfo("s", "ps", "a.P **", "ps");
    children("ps");
    reply("-var-list-children --all-values s 0 1000", `children=[child={name="s.p",exp="*ps",numchild="1",value="0x10",type="a.P *"}]`);
    assert(recorder.children[0].expr == "*ps");
    children("ps.*ps");
    reply("-var-list-children --all-values s.p 0 1000", `children=[child={name="s.p.x",exp="x",numchild="0",value="1",type="int"},`
        ~ `child={name="s.p.p",exp="**ps",numchild="0",value="42",type="int"}]`);
    assert(recorder.children[0].expr == "ps.x" && recorder.children[1].expr == "*(*ps)");

    // a `ref` text keeps its children, its value is only an address
    assert(GDBInterface.shownChildCount("const(string)", 2) == 0 && GDBInterface.shownChildCount("const string", 2) == 0);
    assert(GDBInterface.shownChildCount("string &", 2) == 2 && GDBInterface.shownChildCount("const(int[])", 2) == 2);
    auto value = new DebugVariable();
    value.value = "{...}";
    auto evaluate = gdb.new EvaluateValueRequest(1, 0, "r", value, delegate() {});
    evaluate.params = parseMI(`value="@0x7ff0"`);
    evaluate.onResult();
    assert(value.value == "{...}");
}

// a breakpoint removed in the IDE is deleted in GDB by its own number, also when it isn't the last one
unittest {
    Breakpoint bp(int line) {
        auto b = new Breakpoint();
        b.fullFilePath = "/src/app.d";
        b.line = line;
        return b;
    }
    auto gdb = new GDBInterface();
    auto b1 = bp(7), b2 = bp(9), b3 = bp(11), b4 = bp(13);
    gdb.setBreakpoints([b1, b2, b3, b4]);
    foreach (i, number; ["1", "2", "3", "4"]) {
        auto insert = gdb._requests._pendingRequests[i];
        insert.params = parseMI(`bkpt={number="` ~ number ~ `",type="breakpoint"}`);
        insert.onResult();
    }
    gdb.setBreakpoints([b1, b3, b4]); // a middle one
    assert(gdb._requests._pendingRequests[$ - 1].command == "-break-delete 2");
    gdb.setBreakpoints([b3]); // the first and the last at once (found from the end)
    assert(gdb._requests._pendingRequests[$ - 1].command == "-break-delete 4,1");
    assert(gdb._breakpoints.length == 1 && gdb._breakpoints[0].number == "3");
}

// breakpoint conditions and states (#78): `-break-insert -c`, `-break-condition`, hit counts and functions from GDB's
// bkpt tuples; mago-mi gets no conditions and counts its hits at its stops
unittest {
    static class Recorder : DebuggerCallback {
        BreakpointState[] states;
        int reports;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {}
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) { this.states = states; reports++; }
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
    }
    Breakpoint bp(int line, string condition = null, bool enabled = true) {
        auto b = new Breakpoint();
        b.fullFilePath = "/src/app.d";
        b.line = line;
        b.condition = condition;
        b.enabled = enabled;
        return b;
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    GDBRequest pending(size_t i) { return gdb._requests._pendingRequests[i]; }
    size_t pendingCount() { return gdb._requests._pendingRequests.length; }

    auto b1 = bp(7, `s == "a b"`), b2 = bp(9, null, false), b3 = bp(11, "y > 0");
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]);
    assert(pendingCount == 3);
    assert(pending(0).command == `-break-insert -c "s == \"a b\"" /src/app.d:7`);
    assert(pending(1).command == "-break-insert -d /src/app.d:9");
    // inserted: number, address, function, hits
    pending(0).params = parseMI(`bkpt={number="1",type="breakpoint",enabled="y",addr="0x1234",func="D main",`
        ~ `file="app.d",line="7",times="0",cond="s == \"a b\""}`);
    pending(0).onResult();
    assert(recorder.states.length == 3 && recorder.states[0] == BreakpointState(b1.id, 0, true, "D main", null));
    pending(1).params = parseMI(`bkpt={number="2",type="breakpoint",enabled="n",addr="<PENDING>",pending="app.d:9",times="0"}`);
    pending(1).onResult();
    assert(recorder.states[1] == BreakpointState(b2.id, 0, false, null, null));
    // refused, e.g. for its condition: again with -f (#745), refused again: not set, the debugger's message
    pending(2).params = parseMI(`msg="No symbol \"y\" in current context."`);
    pending(2).onError();
    // (first in the queue; nothing is sent in this test: the refused insert is still there, behind it)
    assert(pendingCount == 4 && pending(0).command == `-break-insert -f -c "y > 0" /src/app.d:11`);
    pending(0).params = parseMI(`msg="No symbol \"y\" in current context."`);
    pending(0).onError();
    assert(recorder.states[2] == BreakpointState(b3.id, 0, false, null, `No symbol "y" in current context.`));
    assert(pendingCount == 4);

    // a hit: GDB's new hit count
    gdb.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="1",type="breakpoint",enabled="y",`
        ~ `addr="0x1234",func="D main",file="app.d",line="7",times="2"}`);
    assert(recorder.states[0].hitCount == 2 && recorder.states[0].bound);
    int reports = recorder.reports;
    gdb.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="99",times="5"}`); // not ours
    assert(recorder.reports == reports);

    // a changed condition: -break-condition, an error kept until the next success; an empty one removes it
    b1.condition = "x > 2";
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]);
    assert(pendingCount == 5 && pending(4).command == `-break-condition 1 "x > 2"`);
    pending(4).params = parseMI(`msg="No symbol \"x\" in current context."`);
    pending(4).onError();
    assert(recorder.states[0].message == `No symbol "x" in current context.`);
    b1.condition = null;
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]);
    assert(pendingCount == 6 && pending(5).command == "-break-condition 1");
    pending(5).onResult();
    assert(recorder.states[0].message is null);
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]); // unchanged: nothing sent
    assert(pendingCount == 6);
    // the refused one with a new condition: inserted again
    b3.condition = "x > 0";
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]);
    assert(pendingCount == 7 && pending(6).command == `-break-insert -c "x > 0" /src/app.d:11`);
    assert(gdb._breakpoints.length == 3);
    // removed or switched without a GDB number: nothing sent for it
    b3.enabled = false;
    gdb.setBreakpoints([b1.clone(), b2.clone(), b3.clone()]);
    gdb.setBreakpoints([b1.clone(), b2.clone()]);
    assert(pendingCount == 7 && gdb._breakpoints.length == 2);

    // a string literal keeps its quotes
    b1.condition = `s == "a b"`;
    gdb.setBreakpoints([b1.clone(), b2.clone()]);
    assert(pending(pendingCount - 1).command == `-break-condition 1 "s == \"a b\""`);

    // changed while the insert is on its way: sent with its result; removed: deleted then
    auto p1 = bp(20), p2 = bp(21);
    gdb.setBreakpoints([b1.clone(), b2.clone(), p1.clone(), p2.clone()]);
    size_t n = pendingCount;
    GDBRequest insertP1 = pending(n - 2), insertP2 = pending(n - 1);
    p1.enabled = false;
    p1.condition = "z";
    gdb.setBreakpoints([b1.clone(), b2.clone(), p1.clone(), p2.clone()]); // nothing sent yet, not inserted again
    assert(pendingCount == n && gdb._breakpoints.length == 4);
    gdb.setBreakpoints([b1.clone(), b2.clone(), p1.clone()]); // p2 removed
    assert(pendingCount == n && gdb._breakpoints.length == 3);
    insertP1.params = parseMI(`bkpt={number="7",type="breakpoint",enabled="y",addr="0x1",times="0"}`);
    insertP1.onResult();
    assert(pendingCount == n + 2 && pending(n).command == "-break-disable 7"
        && pending(n + 1).command == `-break-condition 7 "z"`);
    insertP2.params = parseMI(`bkpt={number="8",type="breakpoint",enabled="y",addr="0x1",times="0"}`);
    insertP2.onResult();
    assert(pendingCount == n + 3 && pending(n + 2).command == "-break-delete 8");

    // mago-mi: no conditions sent (a note instead), hits counted at its stops
    auto mago = new GDBInterface();
    auto magoRecorder = new Recorder;
    mago.setDebuggerCallback(magoRecorder);
    mago.setDebuggerExecutable(`C:\mago\mago-mi.exe`);
    mago.setBreakpoints([bp(7, "x > 1").clone()]);
    GDBRequest insert = mago._requests._pendingRequests[0];
    assert(insert.command == "-break-insert /src/app.d:7");
    insert.params = parseMI(`bkpt={number="1",type="breakpoint",enabled="y",addr="0x1234",func="D main",times="0"}`);
    insert.onResult();
    assert(magoRecorder.states[0].message == GDBInterface.MAGO_NO_CONDITIONS && magoRecorder.states[0].bound);
    mago.handleExecAsyncMessage(0, `stopped,reason="breakpoint-hit",bkptno="1",thread-id="1"`);
    mago.handleExecAsyncMessage(0, `stopped,reason="breakpoint-hit",bkptno="1",thread-id="1"`);
    assert(magoRecorder.states[0].hitCount == 2);
    mago.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="1",addr="0x1234",func="D main",times="0"}`);
    assert(magoRecorder.states[0].hitCount == 2); // mago-mi's own count is always 0

    // pending breakpoints (#745), e.g. in a library loaded later: refused without -f, inserted again with -f;
    // the first error shown until it is bound
    auto lib = new GDBInterface();
    auto libRecorder = new Recorder;
    lib.setDebuggerCallback(libRecorder);
    auto l1 = bp(4);
    lib.setBreakpoints([l1.clone()]);
    GDBRequest libInsert = lib._requests._pendingRequests[0];
    assert(libInsert.command == "-break-insert /src/app.d:4");
    lib.execStart(); // queued after the insert, as at the start of a session
    libInsert.params = parseMI(`msg="No source file named /src/app.d."`);
    libInsert.onError();
    assert(libRecorder.reports == 0 && lib._requests._pendingRequests.length == 5);
    // ahead of the queued run: set before the library can be loaded
    GDBRequest libPending = lib._requests._pendingRequests[0];
    assert(libPending.command == "-break-insert -f /src/app.d:4"
        && lib._requests._pendingRequests[$ - 1].command == "-exec-run");
    libPending.params = parseMI(`bkpt={number="1",type="breakpoint",enabled="y",addr="<PENDING>",`
        ~ `pending="/src/app.d:4",times="0"}`);
    libPending.onResult();
    assert(libRecorder.states[0] == BreakpointState(l1.id, 0, false, null, "No source file named /src/app.d."));
    // bound when the library is loaded: the error is gone, also when it is unloaded again (<PENDING>)
    lib.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="1",type="breakpoint",enabled="y",`
        ~ `addr="0x7ffff7fb910c",func="foo",file="app.d",line="4",times="0"}`);
    assert(libRecorder.states[0] == BreakpointState(l1.id, 0, true, "foo", null));
    lib.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="1",type="breakpoint",enabled="y",`
        ~ `addr="<PENDING>",pending="/src/app.d:4",times="1"}`);
    assert(!libRecorder.states[0].bound && libRecorder.states[0].message is null);
    // refused also with -f: refused, with the second error
    auto l2 = bp(5);
    lib.setBreakpoints([l1.clone(), l2.clone()]);
    GDBRequest l2Insert = lib._requests._pendingRequests[$ - 1];
    l2Insert.params = parseMI(`msg="first"`);
    l2Insert.onError();
    GDBRequest l2Pending = lib._requests._pendingRequests[0];
    assert(l2Pending.command == "-break-insert -f /src/app.d:5");
    l2Pending.params = parseMI(`msg="second"`);
    l2Pending.onError();
    assert(libRecorder.states[1] == BreakpointState(l2.id, 0, false, null, "second"));
    // removed before the first error: not inserted again
    auto l3 = bp(6);
    lib.setBreakpoints([l1.clone(), l2.clone(), l3.clone()]);
    GDBRequest l3Insert = lib._requests._pendingRequests[$ - 1];
    lib.setBreakpoints([l1.clone(), l2.clone()]);
    size_t requests = lib._requests._pendingRequests.length;
    l3Insert.params = parseMI(`msg="No source file named /src/app.d."`);
    l3Insert.onError();
    assert(lib._requests._pendingRequests.length == requests);

    // lldb-mi (`breakpoint pending on`: pending already without -f): an all-ones address while pending, its
    // pending list kept once bound
    auto lldb = new GDBInterface();
    auto lldbRecorder = new Recorder;
    lldb.setDebuggerCallback(lldbRecorder);
    lldb.setBreakpoints([bp(4).clone()]);
    GDBRequest lldbInsert = lldb._requests._pendingRequests[0];
    lldbInsert.params = parseMI(`bkpt={number="2",type="breakpoint",enabled="y",pending=["/src/app.d:4"],`
        ~ `times="0",addr="0xffffffffffffffff",func="??",file="??",line="0"}`);
    lldbInsert.onResult();
    assert(!lldbRecorder.states[0].bound && lldbRecorder.states[0].message is null);
    lldb.handleNotifyAsyncMessage(0, `breakpoint-modified,bkpt={number="2",type="breakpoint",enabled="y",`
        ~ `pending=["/src/app.d:4"],times="0",addr="0x00007ffff7fb910c",func="foo",file="app.d",line="4"}`);
    assert(lldbRecorder.states[0].bound && lldbRecorder.states[0].func == "foo");
}

// stop reasons (#725): Step out's function-finished, lldb-mi's exception-received and other reasons with a frame
// pause the program; only the exit reasons, or a stop without a frame that isn't known, end it
unittest {
    static class Recorder : DebuggerCallback {
        DebuggingState[] states;
        StateChangeReason[] reasons;
        DebugFrame[] locations;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) {}
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {
            states ~= state;
            reasons ~= reason;
            locations ~= location;
        }
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
    }
    auto gdb = new GDBInterface();
    auto recorder = new Recorder;
    gdb.setDebuggerCallback(recorder);
    enum frame = `frame={addr="0x00005555555686f0",func="D main",args=[],file="source/app.d",`
        ~ `fullname="/src/source/app.d",line="8",arch="i386:x86-64"}`;

    gdb.handleExecAsyncMessage(0, `stopped,reason="function-finished",` ~ frame
        ~ `,gdb-result-var="$1",return-value="24",thread-id="1",stopped-threads="all",core="3"`);
    assert(recorder.states == [DebuggingState.paused]);
    assert(recorder.reasons == [StateChangeReason.endSteppingRange]);
    assert(recorder.locations[0] && recorder.locations[0].line == 8 && gdb._stoppedThreadId == 1);
    assert(!gdb._exitReported);

    gdb.handleExecAsyncMessage(0, `stopped,reason="location-reached",` ~ frame ~ `,thread-id="1"`);
    gdb.handleExecAsyncMessage(0, `stopped,` ~ frame ~ `,thread-id="1"`); // no reason
    assert(recorder.states == [DebuggingState.paused, DebuggingState.paused, DebuggingState.paused]);
    assert(recorder.reasons[1 .. $] == [StateChangeReason.unknown, StateChangeReason.unknown]);
    assert(!gdb._exitReported);

    // lldb-mi's crash stop has no frame: an exception stop all the same
    gdb.handleExecAsyncMessage(0, `stopped,reason="exception-received",exception="EXC_BAD_ACCESS (code=1, `
        ~ `address=0x0)",thread-id="1",stopped-threads="all"`);
    assert(recorder.states.length == 4 && recorder.states[3] == DebuggingState.paused);
    assert(recorder.reasons[3] == StateChangeReason.exception && recorder.locations[3] is null);
    assert(!gdb._exitReported);

    // unknown, without a frame: the end, as before
    gdb.handleExecAsyncMessage(0, `stopped,reason="something-else"`);
    assert(recorder.states[$ - 1] == DebuggingState.stopped && gdb._exitReported);

    auto exited = new GDBInterface();
    auto exitedRecorder = new Recorder;
    exited.setDebuggerCallback(exitedRecorder);
    exited.handleExecAsyncMessage(0, `stopped,reason="exited",exit-code="03"`);
    assert(exitedRecorder.states == [DebuggingState.stopped] && exited._exitReported);

    // the exit code is octal in GDB's messages; mago-mi sends it before a stop that is always "exited-normally"
    int exitCode(string debugger, string code, string stop) {
        auto gdb = new GDBInterface();
        gdb.setDebuggerExecutable(debugger);
        gdb.handleNotifyAsyncMessage(0, `thread-group-exited,id="i1"` ~ code);
        MIValue params = parseMI(stop);
        return gdb.exitCodeOf(params.getString("reason"), params);
    }
    assert(exitCode("gdb", `,exit-code="012"`, `reason="exited",exit-code="012"`) == 10);
    assert(exitCode("gdb", `,exit-code="0"`, `reason="exited-normally"`) == 0);
    assert(exitCode("gdb", "", `reason="exited",exit-code="030000000005"`) == cast(int)0xC0000005);
    assert(exitCode("gdb", "", `reason="exited",exit-code="08"`) == -1 && exitCode("gdb", "", `reason="exited"`) == -1);
    assert(exitCode("lldb-mi", "", `reason="exited",exit-code="012"`) == 10);
    assert(exitCode(`C:\mago\mago-mi.exe`, `,exit-code="10"`, `reason="exited-normally"`) == 10);
    assert(exitCode(`C:\mago\mago-mi.exe`, `,exit-code="-1073741819"`, `reason="exited-normally"`) == cast(int)0xC0000005);
}

// Run to cursor (#727): a temporary breakpoint and a continue queued together; the continue only after the insert
// succeeded, the breakpoint deleted at the first stop after the continue was sent: by GDB at its hit, by the IDE
// otherwise (and on mago-mi, which keeps it)
unittest {
    static class Recorder : DebuggerCallback {
        StateChangeReason[] reasons;
        DebugFrame[] locations;
        Breakpoint[] bps;
        string[] messages;
        void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {}
        void onDebuggerMessage(string msg) { messages ~= msg; }
        void onProgramLoaded(bool successful, bool debugInfoLoaded) {}
        void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {
            reasons ~= reason;
            locations ~= location;
            bps ~= bp;
        }
        void onResponse(ResponseCode code, string msg) {}
        void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {}
        void onVariableChildren(ulong generation, string id, DebugVariable[] children) {}
        void onVariableInfo(ulong generation, DebugVariable[] variables) {}
        void onWatchValues(ulong generation, DebugVariable[] values) {}
        void onVariableValues(ulong generation, string[] ids, string[] values) {}
        void onVariableAssigned(ulong generation, string id, bool success, string message) {}
        void onBreakpointStates(BreakpointState[] states) {}
        void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {}
        void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {}
        void onAddress(ulong token, string expression, ulong address, string error) {}
        void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {}
        void onExpression(ulong token, DebugVariable value, string error) {}
        void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {}
        void onMemoryWritten(ulong token, ulong address, size_t length, string error) {}
    }
    enum frame = `frame={addr="0x00005555555686f0",func="D main",args=[],file="source/app.d",`
        ~ `fullname="/src/source/app.d",line="12",arch="i386:x86-64"}`;
    GDBInterface newInterface(Recorder recorder, bool mago = false) {
        auto gdb = new GDBInterface();
        gdb.setDebuggerCallback(recorder);
        if (mago)
            gdb.setDebuggerExecutable(`C:\mago\mago-mi.exe`);
        return gdb;
    }
    string[] commands(GDBInterface gdb) {
        string[] res;
        foreach (r; gdb._requests._pendingRequests)
            if (r.command != "-thread-info") // updateState() at each stop
                res ~= r.command;
        return res;
    }
    GDBRequest pending(GDBInterface gdb, size_t fromEnd) {
        return gdb._requests._pendingRequests[$ - 1 - fromEnd];
    }
    void inserted(GDBRequest insert, string number) {
        insert.params = parseMI(`bkpt={number="` ~ number ~ `",type="breakpoint",disp="del",enabled="y",addr="0x1"}`);
        insert.onResult();
    }
    // as the request list sends them: the insert (number 5), its result, then the continue
    void runTo(GDBInterface gdb) {
        gdb.execRunToLine("/src/source/app.d", 12);
        GDBRequest insert = pending(gdb, 1), cont = pending(gdb, 0);
        assert(insert.beforeSend());
        inserted(insert, "5");
        assert(cont.beforeSend());
    }

    // both queued at once
    auto recorder = new Recorder;
    auto gdb = newInterface(recorder);
    gdb.execRunToLine("/src/source/app.d", 12);
    assert(commands(gdb) == ["-break-insert -t /src/source/app.d:12", "-exec-continue"]);
    gdb.execRunToLine("/src/my source/app.d", 3);
    assert(commands(gdb)[2] == `-break-insert -t "/src/my source/app.d:3"`);
    gdb._requests.cancelPendingRequests();

    // the hit: GDB has deleted the breakpoint; a pause without a breakpoint of the IDE, at the frame's line
    runTo(gdb);
    gdb.handleExecAsyncMessage(0, `stopped,reason="breakpoint-hit",disp="del",bkptno="5",` ~ frame ~ `,thread-id="1"`);
    assert(recorder.reasons == [StateChangeReason.breakpointHit] && recorder.bps == [null]);
    assert(recorder.locations[0] && recorder.locations[0].line == 12);
    assert(commands(gdb).length == 2 && !gdb._runToNumber.length);

    // stopped elsewhere first: deleted then, not again at a later stop
    runTo(gdb);
    gdb.handleExecAsyncMessage(0, `stopped,reason="signal-received",signal-name="SIGSEGV",` ~ frame ~ `,thread-id="1"`);
    assert(recorder.reasons[$ - 1] == StateChangeReason.exception);
    assert(commands(gdb)[$ - 1] == "-break-delete 5");
    size_t n = commands(gdb).length;
    gdb.handleExecAsyncMessage(0, `stopped,reason="end-stepping-range",` ~ frame ~ `,thread-id="1"`);
    assert(commands(gdb).length == n && recorder.reasons[$ - 1] == StateChangeReason.endSteppingRange);

    // Pause stops the program itself (GDB), but only while it runs
    version (Posix) {
        import core.sys.posix.signal : SIGINT;
        import std.process : spawnProcess, tryWait, wait;
        auto program = spawnProcess(["sleep", "20"]);
        gdb.handleNotifyAsyncMessage(0, `thread-group-started,id="i1",pid="` ~ to!string(program.processID) ~ `"`);
        immutable int pid = program.processID;
        assert(gdb.programPid == pid);
        gdb.execPause(); // paused at the stop above
        Thread.sleep(50.msecs);
        assert(!tryWait(program).terminated);
        gdb.handleExecAsyncMessage(0, `running,thread-id="all"`);
        gdb.execPause();
        assert(wait(program) == -SIGINT);
        // the program had stopped by itself before the signal: Step over is sent again at the signal's stop, only once
        gdb.handleExecAsyncMessage(0, `stopped,reason="end-stepping-range",` ~ frame ~ `,thread-id="1"`);
        gdb._requests.cancelPendingRequests();
        gdb.execStepOver(1);
        immutable size_t stops = recorder.reasons.length;
        enum interrupt = `stopped,reason="signal-received",signal-name="SIGINT",` ~ frame ~ `,thread-id="1"`;
        gdb.handleExecAsyncMessage(0, interrupt);
        assert(commands(gdb) == ["-exec-next --thread 1", "-exec-next --thread 1"] && recorder.reasons.length == stops);
        gdb._requests._pendingRequests[$ - 1].onError(); // refused: the stop is told after all
        assert(recorder.reasons.length == stops + 1 && recorder.locations[$ - 1].line == 12);
        gdb.handleExecAsyncMessage(0, interrupt);
        assert(recorder.reasons[$ - 1] == StateChangeReason.exception && recorder.reasons.length == stops + 2);
        // a fork that GDB follows
        gdb.handleNotifyAsyncMessage(0, `thread-group-started,id="i2",pid="77"`);
        gdb.handleNotifyAsyncMessage(0, `thread-created,id="2",group-id="i2"`);
        gdb.handleExecAsyncMessage(0, `running,thread-id="2"`);
        assert(gdb.programPid == 77);
        gdb.handleNotifyAsyncMessage(0, `thread-group-exited,id="i2"`);
        assert(gdb.programPid == pid);
        gdb.handleNotifyAsyncMessage(0, `thread-group-exited,id="i1",exit-code="0"`);
        assert(gdb.programPid == 0);
        gdb.handleExecAsyncMessage(0, `stopped,reason="end-stepping-range",` ~ frame ~ `,thread-id="1"`);
    }

    // triggered twice before the program ran: the second insert and its continue are skipped
    gdb._requests.cancelPendingRequests();
    gdb.execRunToLine("/src/source/app.d", 12);
    gdb.execRunToLine("/src/source/app.d", 13);
    GDBRequest insert1 = pending(gdb, 3), cont1 = pending(gdb, 2), insert2 = pending(gdb, 1), cont2 = pending(gdb, 0);
    assert(insert1.beforeSend());
    inserted(insert1, "6");
    assert(cont1.beforeSend() && !insert2.beforeSend() && !cont2.beforeSend());
    gdb.handleExecAsyncMessage(0, `stopped,reason="breakpoint-hit",disp="del",bkptno="6",` ~ frame ~ `,thread-id="1"`);
    assert(recorder.bps[$ - 1] is null && !gdb._runToNumber.length);

    // a stop before its continue was sent keeps it
    gdb._requests.cancelPendingRequests();
    gdb.execRunToLine("/src/source/app.d", 12);
    GDBRequest insert = pending(gdb, 1), cont = pending(gdb, 0);
    assert(insert.beforeSend());
    inserted(insert, "7");
    gdb.handleExecAsyncMessage(0, `stopped,reason="end-stepping-range",` ~ frame ~ `,thread-id="1"`);
    assert(commands(gdb) == ["-break-insert -t /src/source/app.d:12", "-exec-continue"]);
    assert(gdb._runToNumber == "7");
    // its continue refused: deleted
    assert(cont.beforeSend());
    cont.params = parseMI(`msg="The program is not being run."`);
    cont.onError();
    assert(commands(gdb)[$ - 1] == "-break-delete 7" && !gdb._runToNumber.length);

    // refused: no continue, the debugger's message
    gdb._requests.cancelPendingRequests();
    gdb.execRunToLine("/src/source/app.d", 999);
    insert = pending(gdb, 1);
    cont = pending(gdb, 0);
    assert(insert.beforeSend());
    insert.params = parseMI(`msg="No line 999 in file \"/src/source/app.d\"."`);
    insert.onError();
    assert(!cont.beforeSend() && !gdb._runToContinued);
    assert(recorder.messages == [`No line 999 in file "/src/source/app.d".`]);

    // the program ends: nothing to delete
    gdb._requests.cancelPendingRequests();
    runTo(gdb);
    gdb.handleExecAsyncMessage(0, `stopped,reason="exited-normally"`);
    assert(commands(gdb).length == 2 && !gdb._runToNumber.length);

    // mago-mi keeps it after its hit: disabled by the IDE, not deleted (deleting it there crashes mago-mi at the
    // next continue, #732); armed without a reply to the continue
    auto magoRecorder = new Recorder;
    auto mago = newInterface(magoRecorder, true);
    runTo(mago);
    mago.handleExecAsyncMessage(0, `stopped,reason="breakpoint-hit",disp="del",bkptno="5",` ~ frame ~ `,thread-id="1"`);
    assert(magoRecorder.reasons == [StateChangeReason.breakpointHit] && magoRecorder.bps == [null]);
    assert(commands(mago)[$ - 1] == "-break-disable 5" && !mago._runToNumber.length);
    // a stop elsewhere: disabled too
    mago._requests.cancelPendingRequests();
    runTo(mago);
    mago.handleExecAsyncMessage(0, `stopped,reason="signal-received",signal-name="EXCEPTION",` ~ frame ~ `,thread-id="1"`);
    assert(commands(mago) == ["-break-insert -t /src/source/app.d:12", "-exec-continue", "-break-disable 5"]);
}
