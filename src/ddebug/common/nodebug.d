module ddebug.common.nodebug;

import ddebug.common.execution;

import ddebug.common.externalterminal : startScript, TerminalScript;

import core.thread;
import core.time : MonoTime, seconds;
import std.process;
import dlangui.core.logger;

version (linux) {
    /// Opens the terminal device `path`. Unlike `File(path)`, it never becomes the controlling terminal of the IDE
    /// (if the IDE is a session leader without one, e.g. started as a systemd unit): Ctrl+C would interrupt the IDE.
    private auto openTerminalDevice(string path, bool write) {
        import core.sys.posix.fcntl : open, O_NOCTTY, O_RDONLY, O_WRONLY;
        import std.exception : errnoEnforce;
        import std.stdio : File;
        import std.string : toStringz;
        immutable int fd = open(path.toStringz, O_NOCTTY | (write ? O_WRONLY : O_RDONLY));
        errnoEnforce(fd != -1, "Cannot open " ~ path);
        File res;
        res.fdopen(fd, write ? "w" : "r");
        return res;
    }

    /// Runs in the new process before the program: its standard input becomes the controlling terminal, so Ctrl+C in
    /// the terminal interrupts the program (#821). If that fails, the program runs without a controlling terminal.
    // @trusted: system calls with constant arguments; the process has no other threads (after fork)
    private bool takeTerminal() nothrow @nogc @trusted {
        import core.stdc.signal : signal, SIGINT, SIG_DFL;
        import core.sys.posix.signal : SIGQUIT;
        import core.sys.posix.sys.ioctl : ioctl, TIOCSCTTY;
        import core.sys.posix.unistd : setsid, STDIN_FILENO;
        setsid();
        ioctl(STDIN_FILENO, TIOCSCTTY, 0);
        // ignored signals stay ignored in the program, e.g. if a script started the IDE in the background
        signal(SIGINT, SIG_DFL);
        signal(SIGQUIT, SIG_DFL);
        return true;
    }

    /// how to start a program whose standard input is a terminal of the IDE
    private Config terminalConfig() {
        Config res = Config.none;
        res.preExecFunction = &takeTerminal;
        return res;
    }

    unittest {
        import core.sys.posix.fcntl : O_NOCTTY, O_RDWR;
        import core.sys.posix.signal : SIGINT;
        import core.sys.posix.stdlib : grantpt, posix_openpt, ptsname, unlockpt;
        import core.sys.posix.unistd : close, write;
        import core.time : msecs;
        import std.string : fromStringz;
        immutable int master = posix_openpt(O_RDWR | O_NOCTTY);
        assert(master != -1 && grantpt(master) == 0 && unlockpt(master) == 0);
        scope (exit)
            close(master);
        string device = ptsname(master).fromStringz.idup;
        // the second program: the terminal is free again after the first one
        foreach (i; 0 .. 2) {
            auto input = openTerminalDevice(device, false); // spawnProcess closes the files
            auto output = openTerminalDevice(device, true);
            Pid pid = spawnProcess("cat", input, output, output, null, terminalConfig());
            assert(!tryWait(pid).terminated);
            assert(write(master, "\x03".ptr, 1) == 1);
            foreach (attempt; 0 .. 500) {
                if (tryWait(pid).terminated)
                    break;
                Thread.sleep(10.msecs);
            }
            if (!tryWait(pid).terminated)
                kill(pid, 9);
            assert(wait(pid) == -SIGINT);
        }
    }
}

class ProgramExecutionNoDebug : Thread, ProgramExecution {

    // parameters
    /// provides _executableFile, _executableArgs, _executableWorkingDir, _executableEnvironment parameters and setter function setExecutableParams
    mixin ExecutableParams;
    /// provides _terminalExecutable, _terminalTty, setTerminalExecutable, and setTerminalTty
    mixin TerminalParams;

    protected ProgramExecutionStatusListener _listener;

    protected string _errorMessage;
    /// why the program could not be started (ExecutionStatus.Error), e.g. "Executable file not found: xterm"
    @property string errorMessage() { return _errorMessage; }

    void setProgramExecutionStatusListener(ProgramExecutionStatusListener listener) {
        _listener = listener;
    }

    // status
    protected Pid _pid;
    version (Windows) {
        import core.sys.windows.windows : HANDLE;
        /// process started in the IDE terminal's pseudo console (#507)
        protected HANDLE _hProcess;
    }
    protected ExecutionStatus _status = ExecutionStatus.NotStarted;
    protected int _exitCode = 0;

    /// initialize but do not run
    this() {
        super(&threadFunc);
    }

    ~this() {
        stop();
    }

    private bool isProcessActive() {
        version (Windows) {
            if (_hProcess) {
                import core.sys.windows.windows;
                if (WaitForSingleObject(_hProcess, 0) == WAIT_TIMEOUT)
                    return true;
                DWORD code = 0;
                GetExitCodeProcess(_hProcess, &code);
                _exitCode = cast(int)code;
                CloseHandle(_hProcess);
                _hProcess = null;
                Log.d("Process ", _executableFile, " is stopped");
                return false;
            }
        }
        if (_pid is null)
            return false;
        auto res = tryWait(_pid);
        if (res.terminated) {
            Log.d("Process ", _executableFile, " is stopped");
            _exitCode = wait(_pid);
            _pid = Pid.init;
            return false;
        } else {
            return true;
        }
    }

    /// in an external console: files for the script that starts the program
    private TerminalScript _script;
    private MonoTime _terminalEnded;

    /// The terminal program has ended; its exit code isn't the program's. Returns true while the program still runs, else sets the
    /// result
    private bool isScriptActive() {
        import std.conv : to;
        import std.path : baseName;
        if (_terminalEnded == MonoTime.init)
            _terminalEnded = MonoTime.currTime;
        // before the others are read: the script writes them before it ends
        immutable bool started = _script.read("pid") !is null;
        immutable bool running = _script.running;
        if (string code = _script.read("code")) {
            try {
                _exitCode = code.to!int;
            } catch (Exception e) { // half written: next time
                return true;
            }
            return false;
        }
        if (running)
            return true;
        if (started) {
            // the window was closed
            _status = ExecutionStatus.Killed;
            return false;
        }
        // a server can need a moment to run it
        if (_exitCode == 0 && MonoTime.currTime - _terminalEnded < 5.seconds)
            return true;
        _errorMessage = _terminalExecutable.baseName ~ " -e";
        _status = ExecutionStatus.Error;
        return false;
    }

    private void killProcess() {
        version (Windows) {
            if (_hProcess) {
                import core.sys.windows.windows;
                Log.d("Terminating process ", _executableFile);
                TerminateProcess(_hProcess, 1);
                WaitForSingleObject(_hProcess, 5000);
                DWORD code = 0;
                GetExitCodeProcess(_hProcess, &code);
                _exitCode = cast(int)code;
                CloseHandle(_hProcess);
                _hProcess = null;
                return;
            }
        }
        if (_pid is null)
            return;
        try {
            Log.d("Trying to kill process", _executableFile);
            kill(_pid, 9);
            Log.d("Waiting for process termination");
            _exitCode = wait(_pid);
            _pid = Pid.init;
            Log.d("Killed");
        } catch (Exception e) {
            Log.d("Exception while killing process " ~ _executableFile, e);
            _pid = Pid.init;
        }
    }

    private void threadFunc() {
        import std.stdio;
        import std.array: empty;

        // prepare parameter list
        string[] params;
        params ~= _executableFile;
        params ~= _executableArgs;

        scope(exit) {
            if (_script)
                _script.close();
        }
        // external console support
        if (!_terminalExecutable.empty) {
            try {
                // the program's variables aren't for the terminal: it needs the IDE's, and some have a server that starts the program
                _script = new TerminalScript(startScript(_executableEnvironment, params, _executableWorkingDir));
                params = [_terminalExecutable, "-e", _script.file];
            } catch (Exception e) {
                Log.e("ProgramExecutionNoDebug: cannot write the start script: ", e.msg);
                _errorMessage = e.msg;
                _status = ExecutionStatus.Error;
            }
        }

        File newstdin;
        File newstdout;
        File newstderr;
        Config config = Config.none;
        version (Windows) {
        } else {
            newstdin = stdin;
            newstdout = stdout;
            newstderr = stderr;
            // run in the IDE's internal terminal (Output panel) if one is given
            if (!_terminalTty.empty && _terminalTty != "external-console" && _terminalExecutable.empty) {
                try {
                    version (linux) {
                        newstdin = openTerminalDevice(_terminalTty, false);
                        newstdout = openTerminalDevice(_terminalTty, true);
                        config = terminalConfig();
                    } else {
                        // not on macOS: when a program with a controlling terminal ends, the system revokes the
                        // terminal, also for the IDE
                        newstdin = File(_terminalTty, "r");
                        newstdout = File(_terminalTty, "w");
                    }
                    newstderr = newstdout;
                } catch (Exception e) {
                    Log.e("ProgramExecutionNoDebug: cannot open terminal ", _terminalTty, ": ", e.msg);
                    newstdin = stdin;
                    newstdout = stdout;
                    newstderr = stderr;
                }
            }
        }
        bool started = false;
        version (Windows) {
            // run in the IDE's internal terminal (Output panel): a pseudo console (#507)
            import ddebug.common.conpty;
            if (isPseudoConsoleDevice(_terminalTty)) {
                if (PseudoConsoleHost host = findPseudoConsoleHost(_terminalTty)) {
                    string error;
                    _hProcess = host.startProcess(params, _executableWorkingDir, _executableEnvironment, error);
                    if (!_hProcess) {
                        Log.e("ProgramExecutionNoDebug: Failed to start process in terminal: ", error);
                        _errorMessage = error;
                        _status = ExecutionStatus.Error;
                    }
                    started = true;
                } else {
                    Log.w("ProgramExecutionNoDebug: terminal ", _terminalTty, " not found, starting the program with its own console");
                }
            }
        }
        if (!started && _status != ExecutionStatus.Error) {
            try {
                string[string] variables;
                if (_executableEnvironment.own && _terminalExecutable.empty) {
                    variables = _executableEnvironment.variables;
                    config.flags |= Config.Flags.newEnv;
                }
                _pid = spawnProcess(params, newstdin, newstdout, newstderr, variables, config, _executableWorkingDir);
            } catch (Exception e) {
                Log.e("ProgramExecutionNoDebug: Failed to spawn process: ", e);
                _errorMessage = e.msg;
                killProcess();
                _status = ExecutionStatus.Error;
            }
        }

        if (_status != ExecutionStatus.Error) {
            // thread loop: poll process status
            while (!_stopRequested) {
                Thread.sleep(dur!"msecs"(50));
                if (!isProcessActive() && !(_script && isScriptActive())) {
                    if (_status == ExecutionStatus.Running)
                        _status = ExecutionStatus.Finished;
                    break;
                }
            }
            if (_stopRequested) {
                if (_script)
                    _script.kill(); // the terminal can be the window of a server
                killProcess();
                _status = ExecutionStatus.Killed;
            }
        }

        // finished
        Log.d("ProgramExecutionNoDebug: finished, execution status: ", _status);
        _listener.onProgramExecutionStatus(this, _status, _exitCode);
    }

    // implement ProgramExecution interface

    /// returns true if it's debugger
    @property bool isDebugger() { return false; }

    /// returns true if it's mago debugger
    @property bool isMagoDebugger() { return false; }

    /// executable file
    @property string executableFile() { return _executableFile; }

    /// returns execution status
    @property ExecutionStatus status() { return _status; }

    /// start execution
    void run() {
        if (_runRequested)
            return; // already running
        assert(_listener !is null);
        _runRequested = true;
        _threadStarted = true;
        _status = ExecutionStatus.Running;
        start();
    }

    /// stop execution (call from GUI thread)
    void stop() {
        if (!_runRequested)
            return;
        if (_stopRequested)
            return;
        _stopRequested = true;
        if (_threadStarted && !_threadJoined) {
            _threadJoined = true;
            join();
        }
    }

    protected bool _threadStarted;
    protected bool _threadJoined;
    protected bool _stopRequested;
    protected bool _runRequested;
}
