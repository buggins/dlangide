/**
    Windows pseudo console (ConPTY, Windows 10 1809+): runs a console program with a real console whose screen
    is sent as a VT sequence stream over a pipe, like a pty on posix (#507).

    The IDE terminal (`dlangide.ui.terminal.TerminalDevice`) registers itself as a `PseudoConsoleHost` under its
    device name; `ProgramExecutionNoDebug` looks the host up by the tty name it is given and starts the program in it.
    When debugging with mago-mi, the debugger creates the program and its pseudo console: the terminal only creates
    two named pipes for it (`PseudoConsolePipes`, #508).
*/
module ddebug.common.conpty;

version (Windows):

import core.sys.windows.windows;
import core.sync.mutex;
import core.thread;
import dlangui.core.logger;
import ddebug.common.programenv : ProgramEnvironment, windowsEnvironmentBlock;

/// prefix of terminal device names served by a pseudo console host
enum CONPTY_DEVICE_PREFIX = "conpty:";

/// returns true if the device name is served by a pseudo console host
bool isPseudoConsoleDevice(string name) {
    import std.algorithm : startsWith;
    return name.startsWith(CONPTY_DEVICE_PREFIX);
}

/// a terminal that can run a program in a pseudo console
interface PseudoConsoleHost {
    /**
        Starts a program in a new pseudo console whose output goes to this host.
        Returns a process handle owned by the caller (close it with CloseHandle), or null with an error message.
    */
    HANDLE startProcess(string[] args, string workingDir, ProgramEnvironment environment, out string error);

    /**
        Creates the named pipes of a pseudo console that a debugger creates for the program it launches (mago-mi,
        #508); the console's output goes to this host. Returns "COLSxROWS;INPUT-PIPE;OUTPUT-PIPE", or null with an
        error message.
    */
    string openDebuggerConsole(out string error);
}

/// what a terminal shows: a program it started in a pseudo console, or the pipes of a debugger's pseudo console
interface TerminalConsole {
    /// send keyboard input (UTF-8, VT key sequences) to the program
    void write(string data);
    /// change console size in character cells
    void resize(short cols, short rows);
    /// true while input can be sent
    @property bool running();
    /// stop using the console, end the program if the terminal started it
    void close();
}

private __gshared PseudoConsoleHost[string] _hosts;
private __gshared Mutex _hostsLock;

shared static this() {
    _hostsLock = new Mutex();
}

/// register terminal device by its name
void registerPseudoConsoleHost(string name, PseudoConsoleHost host) {
    synchronized (_hostsLock)
        _hosts[name] = host;
}

/// unregister terminal device
void unregisterPseudoConsoleHost(string name) {
    synchronized (_hostsLock)
        _hosts.remove(name);
}

/// find terminal device by name, null if not found
PseudoConsoleHost findPseudoConsoleHost(string name) {
    synchronized (_hostsLock) {
        if (auto p = name in _hosts)
            return *p;
    }
    return null;
}

// ConPTY API, loaded dynamically: kernel32 of Windows before 10 1809 doesn't have it
alias HPCON = void*;
private extern (Windows) nothrow @nogc {
    alias PFN_CreatePseudoConsole = HRESULT function(COORD size, HANDLE hInput, HANDLE hOutput, DWORD dwFlags, HPCON* phPC);
    alias PFN_ResizePseudoConsole = HRESULT function(HPCON hPC, COORD size);
    alias PFN_ClosePseudoConsole = void function(HPCON hPC);
    alias PFN_InitializeProcThreadAttributeList = BOOL function(void* lpAttributeList, DWORD dwAttributeCount, DWORD dwFlags, SIZE_T* lpSize);
    alias PFN_UpdateProcThreadAttribute = BOOL function(void* lpAttributeList, DWORD dwFlags, size_t Attribute,
        void* lpValue, SIZE_T cbSize, void* lpPreviousValue, SIZE_T* lpReturnSize);
    alias PFN_DeleteProcThreadAttributeList = void function(void* lpAttributeList);
}
private __gshared {
    PFN_CreatePseudoConsole pCreatePseudoConsole;
    PFN_ResizePseudoConsole pResizePseudoConsole;
    PFN_ClosePseudoConsole pClosePseudoConsole;
    PFN_InitializeProcThreadAttributeList pInitializeProcThreadAttributeList;
    PFN_UpdateProcThreadAttribute pUpdateProcThreadAttribute;
    PFN_DeleteProcThreadAttributeList pDeleteProcThreadAttributeList;
    bool _apiLoaded;
    bool _apiAvailable;
}

/// returns true if the pseudo console API is available (Windows 10 1809 or later)
bool pseudoConsoleAvailable() {
    if (!_apiLoaded) {
        _apiLoaded = true;
        HMODULE k32 = GetModuleHandleA("kernel32.dll");
        if (k32) {
            pCreatePseudoConsole = cast(PFN_CreatePseudoConsole)GetProcAddress(k32, "CreatePseudoConsole");
            pResizePseudoConsole = cast(PFN_ResizePseudoConsole)GetProcAddress(k32, "ResizePseudoConsole");
            pClosePseudoConsole = cast(PFN_ClosePseudoConsole)GetProcAddress(k32, "ClosePseudoConsole");
            pInitializeProcThreadAttributeList = cast(PFN_InitializeProcThreadAttributeList)GetProcAddress(k32, "InitializeProcThreadAttributeList");
            pUpdateProcThreadAttribute = cast(PFN_UpdateProcThreadAttribute)GetProcAddress(k32, "UpdateProcThreadAttribute");
            pDeleteProcThreadAttributeList = cast(PFN_DeleteProcThreadAttributeList)GetProcAddress(k32, "DeleteProcThreadAttributeList");
        }
        _apiAvailable = pCreatePseudoConsole && pResizePseudoConsole && pClosePseudoConsole
            && pInitializeProcThreadAttributeList && pUpdateProcThreadAttribute && pDeleteProcThreadAttributeList;
        if (!_apiAvailable)
            Log.w("ConPTY (CreatePseudoConsole) is not available: Windows 10 1809 or later is needed for the internal terminal");
    }
    return _apiAvailable;
}

private struct STARTUPINFOEXW {
    STARTUPINFOW StartupInfo;
    void* lpAttributeList;
}
private enum PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016;
private enum EXTENDED_STARTUPINFO_PRESENT = 0x00080000;

/// command line for CreateProcess from argument list, quoted as the Microsoft C runtime parses it
string windowsCommandLine(string[] args) {
    import std.process : escapeWindowsArgument;
    string res;
    foreach (i, a; args) {
        if (i)
            res ~= " ";
        res ~= escapeWindowsArgument(a);
    }
    return res;
}

/**
    One program run in a pseudo console: the console, its pipes, the process, and two threads.
    The reader thread delivers the VT output until the pipe is closed; the waiter thread closes the console
    when the process exits. Output keeps being read meanwhile: ClosePseudoConsole can block until it is drained.
*/
class PseudoConsoleSession : TerminalConsole {
    private HPCON _hpc;
    private HANDLE _inWrite;   // input written by the IDE
    private HANDLE _outRead;   // VT output read by the IDE
    private HANDLE _process;
    private Thread _reader;
    private Thread _waiter;
    private void delegate(string data) _onOutput;
    private shared bool _consoleClosed;

    /// output callback is called from the reader thread
    this(void delegate(string data) onOutput) {
        _onOutput = onOutput;
    }

    /// start a program; returns a duplicate process handle for the caller, or null with an error message
    HANDLE start(string[] args, string workingDir, ProgramEnvironment environment, short cols, short rows, out string error) {
        import std.utf : toUTF16z;
        if (!pseudoConsoleAvailable()) {
            error = "pseudo console is not available";
            return null;
        }
        HANDLE inRead, outWrite;
        if (!CreatePipe(&inRead, &_inWrite, null, 0) || !CreatePipe(&_outRead, &outWrite, null, 0)) {
            error = "cannot create pipes for the pseudo console";
            return null;
        }
        HRESULT hr = pCreatePseudoConsole(COORD(cols, rows), inRead, outWrite, 0, &_hpc);
        // the console has its own copies now
        CloseHandle(inRead);
        CloseHandle(outWrite);
        if (hr != S_OK) {
            import std.format : format;
            error = format("CreatePseudoConsole failed, hr=0x%08x", hr);
            closeHandles();
            return null;
        }
        _reader = new Thread(&readerProc);
        _reader.isDaemon = true;
        _reader.start();

        SIZE_T size = 0;
        pInitializeProcThreadAttributeList(null, 1, 0, &size);
        auto attrList = new ubyte[size];
        if (!pInitializeProcThreadAttributeList(attrList.ptr, 1, 0, &size)
                || !pUpdateProcThreadAttribute(attrList.ptr, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, _hpc, HPCON.sizeof, null, null)) {
            error = "cannot set up the pseudo console attribute";
            closeConsole();
            return null;
        }
        scope(exit) pDeleteProcThreadAttributeList(attrList.ptr);
        STARTUPINFOEXW si;
        si.StartupInfo.cb = si.sizeof;
        si.lpAttributeList = attrList.ptr;
        // null standard handles: the program uses the pseudo console even if the IDE's own handles are redirected
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        PROCESS_INFORMATION pi;
        wchar[] cmdline = (windowsCommandLine(args) ~ "\0").dup.to16;
        const(wchar)* dir = workingDir.length ? workingDir.toUTF16z : null;
        wchar[] variables = environment.own ? windowsEnvironmentBlock(environment.variables) : null; // null: the IDE's
        if (!CreateProcessW(null, cmdline.ptr, null, null, FALSE, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                variables.ptr, dir, &si.StartupInfo, &pi)) {
            import std.format : format;
            error = format("cannot start %s (error %d)", args.length ? args[0] : "", GetLastError());
            closeConsole();
            return null;
        }
        CloseHandle(pi.hThread);
        _process = pi.hProcess;
        HANDLE dup;
        DuplicateHandle(GetCurrentProcess(), _process, GetCurrentProcess(), &dup, 0, FALSE, DUPLICATE_SAME_ACCESS);
        _waiter = new Thread(&waiterProc);
        _waiter.isDaemon = true;
        _waiter.start();
        return dup;
    }

    /// send keyboard input (UTF-8, VT key sequences) to the program
    void write(string data) {
        if (!_inWrite || _consoleClosed)
            return;
        while (data.length) {
            DWORD written = 0;
            if (!WriteFile(_inWrite, data.ptr, cast(DWORD)data.length, &written, null) || !written)
                break;
            data = data[written .. $];
        }
    }

    /// change console size in character cells
    void resize(short cols, short rows) {
        if (_hpc && !_consoleClosed)
            pResizePseudoConsole(_hpc, COORD(cols, rows));
    }

    /// true while the program runs
    @property bool running() {
        return _process && WaitForSingleObject(_process, 0) == WAIT_TIMEOUT;
    }

    /// stop the program if it runs, close the console and wait for the output to be read
    void close() {
        if (_process && running)
            TerminateProcess(_process, 1);
        if (_waiter)
            _waiter.join(false);
        else
            closeConsole();
        if (_reader)
            _reader.join(false);
        closeHandles();
    }

    private void readerProc() {
        char[4096] buf;
        for (;;) {
            DWORD n = 0;
            if (!ReadFile(_outRead, buf.ptr, cast(DWORD)buf.length, &n, null) || n == 0)
                break; // console closed
            if (_onOutput)
                _onOutput(buf[0 .. n].idup);
        }
    }

    private void waiterProc() {
        WaitForSingleObject(_process, INFINITE);
        // the program's last output is drained by the reader thread while the console closes
        closeConsole();
    }

    private void closeConsole() {
        import core.atomic : cas;
        if (!cas(&_consoleClosed, false, true))
            return;
        if (_hpc) {
            pClosePseudoConsole(_hpc);
            _hpc = null;
        }
        if (_inWrite) {
            CloseHandle(_inWrite);
            _inWrite = null;
        }
    }

    private void closeHandles() {
        closeConsole();
        if (_outRead) {
            CloseHandle(_outRead);
            _outRead = null;
        }
        if (_process) {
            CloseHandle(_process);
            _process = null;
        }
    }
}

private enum PIPE_REJECT_REMOTE_CLIENTS_ = 0x00000008;
private enum ERROR_PIPE_CONNECTED_ = 535;
private enum ERROR_NO_DATA_ = 232;
private extern (Windows) nothrow @nogc alias PFN_CancelSynchronousIo = BOOL function(HANDLE hThread);

/**
    The IDE's side of a pseudo console that a debugger creates (mago-mi `-inferior-tty-set pseudo-console:...`, #508):
    two named pipes. The debugger opens them when it launches the program, and closes the console when the program
    has ended; the reader thread delivers the screen (VT sequences) until then.
*/
class PseudoConsolePipes : TerminalConsole {
    private HANDLE _input = INVALID_HANDLE_VALUE;  // keyboard input written by the IDE
    private HANDLE _output = INVALID_HANDLE_VALUE; // screen read by the IDE
    private Thread _reader;
    private HANDLE _readerThread; // for close() to cancel a blocking connect or read
    private void delegate(string data) _onOutput;
    private void delegate() _onConnected;
    private shared bool _inputConnected;
    private shared bool _outputEnded;
    private shared bool _closed;

    /// both callbacks are called from the reader thread; onConnected once the debugger has opened both pipes: mago-mi
    /// with an agent that has no pseudo consoles never opens them, the program gets a console window then
    this(void delegate(string data) onOutput, void delegate() onConnected = null) {
        _onOutput = onOutput;
        _onConnected = onConnected;
    }

    /// creates the pipes; returns "COLSxROWS;INPUT-PIPE;OUTPUT-PIPE", or null with an error message
    string open(short cols, short rows, out string error) {
        import std.format : format;
        import std.uuid : randomUUID;
        import std.utf : toUTF16z;
        string base = `\\.\pipe\dlangide-conpty-` ~ randomUUID().toString;
        string inputName = base ~ "-in";
        string outputName = base ~ "-out";
        enum DWORD mode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS_;
        _input = CreateNamedPipeW(inputName.toUTF16z, PIPE_ACCESS_OUTBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE, mode,
            1, 4096, 4096, 0, null);
        if (_input != INVALID_HANDLE_VALUE)
            _output = CreateNamedPipeW(outputName.toUTF16z, PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE, mode,
                1, 4096, 4096, 0, null);
        if (_input == INVALID_HANDLE_VALUE || _output == INVALID_HANDLE_VALUE) {
            error = format("cannot create pipes for the pseudo console (error %d)", GetLastError());
            closeHandles();
            return null;
        }
        Thread reader = new Thread(&readerProc);
        reader.isDaemon = true;
        synchronized (this)
            _reader = reader;
        reader.start();
        return format("%dx%d;%s;%s", cols, rows, inputName, outputName);
    }

    /// send keyboard input (UTF-8, VT key sequences) to the program; dropped until the debugger opened the pipe
    void write(string data) {
        import core.atomic : atomicLoad;
        // close() must not close the handle during a write (UI thread and debugger thread)
        synchronized (this) {
            if (atomicLoad(_closed) || !atomicLoad(_inputConnected))
                return;
            while (data.length) {
                DWORD written = 0;
                if (!WriteFile(_input, data.ptr, cast(DWORD)data.length, &written, null) || !written)
                    break;
                data = data[written .. $];
            }
        }
    }

    /// the debugger owns the console: not resized
    void resize(short cols, short rows) {
    }

    /// true while the debugger's console is connected
    @property bool running() {
        import core.atomic : atomicLoad;
        return !atomicLoad(_closed) && atomicLoad(_inputConnected) && !atomicLoad(_outputEnded);
    }

    /// closes the pipes; the reader thread is stopped first if it still waits for the debugger or reads
    void close() {
        import core.atomic : cas;
        import core.time : msecs;
        if (!cas(&_closed, false, true))
            return;
        Thread reader;
        synchronized (this)
            reader = _reader;
        if (reader) {
            HMODULE k32 = GetModuleHandleA("kernel32.dll");
            auto cancel = k32 ? cast(PFN_CancelSynchronousIo)GetProcAddress(k32, "CancelSynchronousIo") : null;
            // the reader may enter a blocking call after a cancel: repeat until it has ended
            for (int i = 0; i < 200 && reader.isRunning; i++) {
                HANDLE thread;
                synchronized (this)
                    thread = _readerThread;
                if (thread && cancel)
                    cancel(thread);
                Thread.sleep(10.msecs);
            }
            if (reader.isRunning) {
                // it may still use the handles: leave them
                Log.w("pseudo console pipes: the reader thread doesn't end");
                return;
            }
        }
        closeHandles();
    }

    private void readerProc() {
        import core.atomic : atomicLoad, atomicStore;
        HANDLE self;
        if (DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &self, 0, FALSE,
                DUPLICATE_SAME_ACCESS)) {
            synchronized (this)
                _readerThread = self;
        }
        scope(exit) atomicStore(_outputEnded, true);
        // the debugger opens the input pipe first, then the output pipe
        if (atomicLoad(_closed) || !connect(_output) || atomicLoad(_closed) || !connect(_input))
            return;
        atomicStore(_inputConnected, true);
        if (_onConnected && !atomicLoad(_closed)) {
            try {
                _onConnected();
            } catch (Exception e) {
                // the output must still be read, or the program blocks when the pipe buffer is full
                Log.e("pseudo console pipes: connect callback failed: ", e.msg);
            }
        }
        char[4096] buf;
        for (;;) {
            DWORD n = 0;
            if (!ReadFile(_output, buf.ptr, cast(DWORD)buf.length, &n, null) || n == 0)
                break; // the console is closed, or close() cancelled the read
            if (_onOutput && !atomicLoad(_closed))
                _onOutput(buf[0 .. n].idup);
        }
    }

    /// waits for the debugger to open the pipe; ERROR_NO_DATA: it has already closed it, the data can still be read
    private static bool connect(HANDLE pipe) {
        if (ConnectNamedPipe(pipe, null))
            return true;
        DWORD err = GetLastError();
        return err == ERROR_PIPE_CONNECTED_ || err == ERROR_NO_DATA_;
    }

    private void closeHandles() {
        synchronized (this) {
            if (_input != INVALID_HANDLE_VALUE) {
                CloseHandle(_input);
                _input = INVALID_HANDLE_VALUE;
            }
            if (_output != INVALID_HANDLE_VALUE) {
                CloseHandle(_output);
                _output = INVALID_HANDLE_VALUE;
            }
            if (_readerThread) {
                CloseHandle(_readerThread);
                _readerThread = null;
            }
        }
    }
}

private wchar[] to16(char[] s) {
    import std.utf : toUTF16;
    return toUTF16(s).dup;
}
