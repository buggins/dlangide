module dlangide.builders.extprocess;

import dlangui.core.logger;

import std.process;
import std.stdio;
import std.utf;
import std.stdio;
import core.thread;
import core.time : MonoTime, seconds;
import core.sync.mutex;
import dlangui.core.files;

/// interface to forward process output to
interface TextWriter {
    /// log lines
    void writeText(dstring text);
}

/// interface to read text
interface TextReader {
    /// log lines
    dstring readText();
}

/// protected text storage box to read and write text from different threads
class ProtectedTextStorage : TextReader, TextWriter {

    private Mutex _mutex;
    private shared bool _closed;
    private dchar[] _buffer;
    private size_t _length;
    private shared bool _full;

    /// the most characters it takes, 0: no limit; set before it is used
    size_t maxLength;
    /// from now on it takes at most `count` characters more; also while it is used
    void limitFurtherText(size_t count) {
        _mutex.lock();
        scope(exit) _mutex.unlock();
        maxLength = _length + count;
    }
    /// true if there was more text than `maxLength`: the rest is dropped
    @property bool full() { return _full; }

    this() {
        _mutex = new Mutex();
    }

    @property bool closed() { return _closed; }

    void close() {
        if (_closed)
            return;
        _closed = true;
        _buffer = null;
    }

    /// log lines
    override void writeText(dstring text) {
        if (!_closed) {
            // if not closed
            _mutex.lock();
            scope(exit) _mutex.unlock();
            if (_full || (maxLength && text.length > maxLength - _length)) {
                _full = true;
                return;
            }
            _length += text.length;
            // append text
            _buffer ~= text;
        }
    }

    /// log lines
    override dstring readText() {
        if (!_closed) {
            // if not closed
            _mutex.lock();
            scope(exit) _mutex.unlock();
            if (!_buffer.length)
                return null;
            dstring res = _buffer.dup;
            _buffer = null;
            return res;
        } else {
            // reading from closed
            return null;
        }
    }
}

enum ExternalProcessState : uint {
    /// not initialized
    None,
    /// running
    Running,
    /// stop is requested
    Stopping,
    /// stopped
    Stopped,
    /// error occured, e.g. cannot run process
    Error
}

/// base class for text reading from std.stdio.File in background thread
class BackgroundReaderBase : Thread {
    private std.stdio.File _file;
    private shared bool _finished;
    private ubyte[1] _byteBuffer;
    private ubyte[] _bytes;
    dchar[] _textbuffer;
    private int _len;
    private bool _utfError;
    /// passes on a line that is longer in parts, 0: only whole lines; set before `start()`
    size_t maxLineLength;

    this(std.stdio.File f) {
        super(&run);
        assert(f.isOpen());
        _file = f;
        _len = 0;
        _finished = false;
    }

    @property bool finished() {
        return _finished;
    }

    void addByte(ubyte data) {
        // not inside of a UTF-8 character or a line end
        if (maxLineLength && _len >= maxLineLength
                && (((data & 0xC0) != 0x80 && _bytes[_len - 1] != '\r') || _len >= maxLineLength + 8))
            flush();
        if (_bytes.length < _len + 1)
            _bytes.length = _bytes.length ? _bytes.length * 2 : 1024;
        _bytes[_len++] = data;
        if (data == '\n')
            flush();
    }
    void flush() {
        if (!_len)
            return;
        if (_textbuffer.length < _len)
            _textbuffer.length = _len + 256;
        size_t count = 0;
        for(size_t i = 0; i < _len;) {
            dchar ch = 0;
            if (_utfError) {
                ch = _bytes[i++];
            } else {
                try {
                    ch = decode(cast(string)_bytes, i);
                } catch (UTFException e) {
                    _utfError = true;
                    ch = _bytes[i++];
                    Log.d("non-unicode characters found in output of process");
                }
            }
            _textbuffer[count++] = ch;
        }
        _len = 0;

        if (!count)
            return;

        // fix line endings - must be '\n'
        count = convertLineEndings(_textbuffer[0..count]);

        // data is ready to send
        if (count)
            sendResult(_textbuffer[0..count].dup);
    }
    /// inplace convert line endings to unix format (\n)
    size_t convertLineEndings(dchar[] text) {
        size_t src = 0;
        size_t dst = 0;
        for(;src < text.length;) {
            dchar ch = text[src++];
            dchar nextch = src < text.length ? text[src] : 0;
            if (ch == '\n') {
                if (nextch == '\r')
                    src++;
                text[dst++] = '\n';
            } else if (ch == '\r') {
                if (nextch == '\n')
                    src++;
                text[dst++] = '\n';
            } else {
                text[dst++] = ch;
            }
        }
        return dst;
    }
    protected void sendResult(dstring text) {
        // override to deal with ready data
    }

    protected void handleFinish() {
        // override to do something when thread is finishing
    }

    private void run() {
        //Log.d("BackgroundReaderBase run() enter");
        // read file by bytes
        try {
            version (Windows) {
                import core.sys.windows.windows;
                // separate version for windows as workaround for hanging rawRead
                HANDLE h = _file.windowsHandle;
                DWORD bytesRead = 0;
                DWORD err;
                for (;;) {
                    BOOL res = ReadFile(h, _byteBuffer.ptr, 1, &bytesRead, null);
                    if (res) {
                        if (bytesRead == 1)
                            addByte(_byteBuffer[0]);
                    } else {
                        err = GetLastError();
                        if (err == ERROR_MORE_DATA) {
                            if (bytesRead == 1)
                                addByte(_byteBuffer[0]);
                            continue;
                        }
                        //if (err == ERROR_BROKEN_PIPE || err = ERROR_INVALID_HANDLE)
                        break;
                    }
                }
            } else {
                for (;;) {
                    //Log.d("BackgroundReaderBase run() reading file");
                    if (_file.eof)
                        break;
                    ubyte[] r = _file.rawRead(_byteBuffer);
                    if (!r.length)
                        break;
                    //Log.d("BackgroundReaderBase run() read byte: ", r[0]);
                    addByte(r[0]);
                }
            }
            _file.close();
            flush();
            //Log.d("BackgroundReaderBase run() closing file");
            //Log.d("BackgroundReaderBase run() file closed");
        } catch (Exception e) {
            //Log.e("Exception occured while reading stream: ", e);
        }
        handleFinish();
        _finished = true;
        //Log.d("BackgroundReaderBase run() exit");
    }

    void waitForFinish() {
        static if (false) {
            while (isRunning && !_finished)
                Thread.sleep( dur!("msecs")( 10 ) );
        } else {
            join(false);
        }
    }

}

/// reader which sends output text to TextWriter (warning: call will be made from background thread)
class BackgroundReader : BackgroundReaderBase {
    protected TextWriter _destination;
    protected void delegate() _onFinish;
    this(std.stdio.File f, TextWriter destination, void delegate() onFinish = null) {
        super(f);
        assert(destination);
        _destination = destination;
        _onFinish = onFinish;
    }
    override protected void sendResult(dstring text) {
        // override to deal with ready data
        _destination.writeText(text);
    }
    override protected void handleFinish() {
        // remove link to destination to help GC
        _destination = null;
        if (_onFinish)
            _onFinish();
        _onFinish = null;
    }
}

/// runs external process, catches output, allows to stop
class ExternalProcess {

    protected char[][] _args;
    protected char[] _workDir;
    protected char[] _program;
    protected TextWriter _stdout;
    protected TextWriter _stderr;
    protected BackgroundReader _stdoutReader;
    protected BackgroundReader _stderrReader;
    protected ProcessPipes _pipes;
    protected ExternalProcessState _state;

    protected int _result;

    @property ExternalProcessState state() { return _state; }
    /// called on the reader thread after the last output of the process, when its stdout ends (it exited, crashed
    /// or closed it); set before `run()`. Not before a child process that inherited the pipe exits too.
    void delegate() onStdoutFinished;
    /// The processes it has started end with it, also after `kill()`; set before `run()`. Use `hasFinished()` then, not `poll()`,
    /// which waits for those that couldn't be ended
    bool killsChildren;
    /// it gets only the variables in `environment`; set before `run()`
    bool ownEnvironment;
    string[string] environment;
    /// when its end was noticed
    private MonoTime _exitTime;
    /// returns process result for stopped process
    @property int result() { return _result; }

    this() {
    }

    ExternalProcessState run(string program, string[]args, string dir, TextWriter stdoutTarget, TextWriter stderrTarget = null) {
        char[][] arguments;
        foreach(a; args)
            arguments ~= a.dup;
        return run(program.dup, arguments, dir.dup, stdoutTarget, stderrTarget);
    }
    ExternalProcessState run(char[] program, char[][]args, char[] dir, TextWriter stdoutTarget, TextWriter stderrTarget = null) {
        Log.d("ExternalProcess.run ", program, " ", args);
        _state = ExternalProcessState.None;
        _program = findExecutablePath(cast(string)program).dup;
        if (!_program) {
            _state = ExternalProcessState.Error;
            Log.e("Executable not found for ", program);
            return _state;
        }
        _args = args;
        _workDir = dir;
        _stdout = stdoutTarget;
        _stderr = stderrTarget;
        _result = 0;
        assert(_stdout);
        Redirect redirect;
        char[][] params;
        params ~= _program;
        params ~= _args;
        if (!_stderr)
            redirect = Redirect.stdout | Redirect.stderrToStdout | Redirect.stdin;
        else
            redirect = Redirect.all;
        Log.i("Trying to run program ", _program, " with args ", _args);
        try {
            Config config = Config.suppressConsole;
            version (Posix) {
                import core.sys.posix.unistd : setpgid;
                // a process group of its own, for killTree()
                if (killsChildren)
                    config.preExecFunction = () @trusted => setpgid(0, 0) == 0; // no memory is passed
            }
            if (ownEnvironment)
                config.flags |= Config.Flags.newEnv;
            _pipes = pipeProcess(params, redirect, environment, config, _workDir);
            _state = ExternalProcessState.Running;
            version (Windows) {
                import core.sys.windows.winbase : AssignProcessToJobObject, CreateJobObjectW;
                // what it starts from now on belongs to the job too
                if (killsChildren) {
                    _job = CreateJobObjectW(null, null);
                    if (_job && !AssignProcessToJobObject(_job, _pipes.pid.osHandle))
                        Log.w("The processes started by ", _program, " can't be ended with it");
                }
            } else {
                _group = killsChildren ? _pipes.pid.processID : 0;
            }
            // start readers
            _stdoutReader = new BackgroundReader(_pipes.stdout, _stdout, onStdoutFinished);
            if (killsChildren) // endless output without a line end
                _stdoutReader.maxLineLength = 0x10000;
            _stdoutReader.start();
            if (_stderr) {
                _stderrReader = new BackgroundReader(_pipes.stderr, _stderr);
                _stderrReader.start();
            }
        } catch (ProcessException e) {
            Log.e("Cannot run program ", _program, " ", e);
        } catch (std.stdio.StdioException e) {
            Log.e("Cannot redirect streams for program ", _program, " ", e);
        } catch (Exception e) {
            // (was Throwable: Errors are bugs, not failures to start a program)
            Log.e("Exception while trying to run program ", _program, " ", e);
        }
        return _state;
    }

    protected void waitForReadingCompletion() {
        try {
            if (_stdoutReader && !_stdoutReader.finished) {
                _pipes.stdout.detach();
                //Log.d("waitForReadingCompletion - waiting for stdout");
                _stdoutReader.waitForFinish();
                //Log.d("waitForReadingCompletion - joined stdout");
            }
            _stdoutReader = null;
        } catch (Exception e) {
            Log.e("Exception while waiting for stdout reading completion for ", _program, " ", e);
        }
        try {
            if (_stderrReader && !_stderrReader.finished) {
                _pipes.stderr.detach();
                //Log.d("waitForReadingCompletion - waiting for stderr");
                _stderrReader.waitForFinish();
                _stderrReader = null;
                //Log.d("waitForReadingCompletion - joined stderr");
            }
        } catch (Exception e) {
            Log.e("Exception while waiting for stderr reading completion for ", _program, " ", e);
        }
        //Log.d("waitForReadingCompletion - done");
    }

    /// polls all available output from process streams
    ExternalProcessState poll() {
        //Log.d("ExternalProcess.poll state = ", _state);
        if (_state == ExternalProcessState.Error || _state == ExternalProcessState.None || _state == ExternalProcessState.Stopped)
            return _state;
        // check for process finishing
        try {
            auto pstate = std.process.tryWait(_pipes.pid);
            if (pstate.terminated) {
                _state = ExternalProcessState.Stopped;
                _result = pstate.status;
                waitForReadingCompletion();
            }
        } catch (Exception e) {
            Log.e("Exception while waiting for process ", _program);
            _state = ExternalProcessState.Error;
        }
        return _state;
    }

    /// waits until termination
    ExternalProcessState wait() {
        Log.d("ExternalProcess.wait");
        if (_state == ExternalProcessState.Error || _state == ExternalProcessState.None || _state == ExternalProcessState.Stopped)
            return _state;
        try {
            _result = std.process.wait(_pipes.pid);
            _state = ExternalProcessState.Stopped;
            Log.d("ExternalProcess.wait : waitForReadingCompletion");
            waitForReadingCompletion();
        } catch (Exception e) {
            Log.e("Exception while waiting for process ", _program);
            _state = ExternalProcessState.Error;
        }
        return _state;
    }

    /// request process stop
    ExternalProcessState kill() {
        Log.d("ExternalProcess.kill");
        if (_state == ExternalProcessState.Error || _state == ExternalProcessState.None || _state == ExternalProcessState.Stopped)
            return _state;
        if (_state == ExternalProcessState.Running) {
            // the process may have exited already: on Windows, killing it then throws "Access is denied" (#656)
            if (exitedNoWait())
                return _state;
            try {
                if (killsChildren)
                    killTree();
                std.process.kill(_pipes.pid);
            } catch (ProcessException e) {
                // it exited after the check
                Log.w("Cannot kill ", _program, ": ", e.msg);
                exitedNoWait();
                return _state;
            }
            _state = ExternalProcessState.Stopping;
        }
        return _state;
    }

    version (Windows) {
        import core.sys.windows.winnt : HANDLE;
        /// has the process and those started by it; null if there is none (any more)
        private HANDLE _job;
    } else {
        /// the process group, 0 if it has none of its own (any more). `Pid.processID` isn't the number after the process has ended
        private int _group;
    }

    /// ends the processes started by the process, and the process itself if it runs
    private void killTree() {
        version (Windows) {
            import core.sys.windows.winbase : CloseHandle, TerminateJobObject;
            if (_job) {
                TerminateJobObject(_job, 1);
                CloseHandle(_job);
                _job = null;
            }
        } else {
            import core.sys.posix.signal : kill, SIGKILL;
            // its number isn't used again as long as the group has processes
            if (_group > 1)
                kill(-_group, SIGKILL);
            if (_state == ExternalProcessState.Stopped)
                _group = 0;
        }
    }

    /// true if the process isn't running (any more), e.g. after `kill()`: doesn't wait for it, nor for the output
    /// readers (#728)
    bool hasExited() {
        if (_state == ExternalProcessState.Running || _state == ExternalProcessState.Stopping)
            return exitedNoWait();
        return true;
    }

    /// true if the process has exited and its output has ended: no child process (a compiler started by dub) that
    /// inherited the pipes runs any more. Doesn't wait.
    /// With `killsChildren`, a child that couldn't be ended (it left the process group) is given up after 2 seconds
    bool hasFinished() {
        if (!hasExited())
            return false;
        bool finished = true;
        foreach (reader; [_stdoutReader, _stderrReader])
            if (reader && !reader.finished)
                finished = false;
        if (finished || !killsChildren || MonoTime.currTime - _exitTime < 2.seconds)
            return finished;
        foreach (reader; [_stdoutReader, _stderrReader])
            if (reader)
                reader.isDaemon = true; // it must not keep the IDE from exiting
        return true;
    }

    /// true if the process has exited: sets the state and the result. Unlike `poll()`, doesn't wait for the output
    /// readers, which a child process still holding the pipes (a compiler started by dub) can keep running.
    private bool exitedNoWait() {
        try {
            auto pstate = std.process.tryWait(_pipes.pid);
            if (pstate.terminated) {
                _state = ExternalProcessState.Stopped;
                _result = pstate.status;
                _exitTime = MonoTime.currTime;
                if (killsChildren)
                    killTree();
                return true;
            }
        } catch (Exception e) {
            Log.e("Exception while checking process ", _program, ": ", e.msg);
        }
        return false;
    }

    bool write(string data) {
        if (_state == ExternalProcessState.Error || _state == ExternalProcessState.None || _state == ExternalProcessState.Stopped) {
            return false;
        } else {
            //Log.d("writing ", data.length, " characters to stdin");
            _pipes.stdin.write("", data);
            _pipes.stdin.flush();
            //_pipes.stdin.close();
            return true;
        }
    }
}

// kill() after the process has exited, before poll() noticed it (#656): on Windows std.process.kill() then throws
// "Access is denied"; kill() must return the stopped state instead
unittest {
    import core.time : msecs;
    static class NullWriter : TextWriter {
        override void writeText(dstring text) {}
    }
    version (Windows)
        string[] cmd = ["cmd.exe", "/c", "exit 3"];
    else
        string[] cmd = ["sh", "-c", "exit 3"];
    auto process = new ExternalProcess();
    assert(process.run(cmd[0], cmd[1 .. $], ".", new NullWriter()) == ExternalProcessState.Running);
    // wait for the exit without poll(), so that the state stays Running
    for (int i = 0; i < 200 && !std.process.tryWait(process._pipes.pid).terminated; i++)
        Thread.sleep(50.msecs);
    assert(process.state == ExternalProcessState.Running);
    assert(process.kill() == ExternalProcessState.Stopped);
    assert(process.result == 3);
}

// hasExited() after kill() (#728): true once the killed process is gone, without waiting for the output readers;
// the debugger's end is reported only then
unittest {
    import core.time : msecs;
    static class NullWriter : TextWriter {
        override void writeText(dstring text) {}
    }
    version (Windows)
        string[] cmd = ["ping", "-n", "30", "127.0.0.1"];
    else
        string[] cmd = ["sleep", "30"];
    auto process = new ExternalProcess();
    assert(process.run(cmd[0], cmd[1 .. $], ".", new NullWriter()) == ExternalProcessState.Running);
    assert(!process.hasExited());
    assert(process.kill() == ExternalProcessState.Stopping);
    bool exited;
    for (int i = 0; i < 40 && !exited; i++) {
        exited = process.hasExited();
        if (!exited)
            Thread.sleep(50.msecs);
    }
    assert(exited && process.state == ExternalProcessState.Stopped);
}

// killsChildren: a child that goes on when the process has exited is ended, and hasFinished() doesn't wait for it
unittest {
    import core.time : msecs;
    version (Windows)
        string[] cmd = ["cmd.exe", "/c", "start /b ping -n 30 127.0.0.1 & exit 3"];
    else
        string[] cmd = ["sh", "-c", "sleep 30 & exit 3"];
    auto process = new ExternalProcess();
    process.killsChildren = true;
    assert(process.run(cmd[0], cmd[1 .. $], ".", new ProtectedTextStorage()) == ExternalProcessState.Running);
    bool finished;
    for (int i = 0; i < 200 && !finished; i++) {
        finished = process.hasFinished();
        if (!finished)
            Thread.sleep(50.msecs);
    }
    assert(finished && process.result == 3);
    // the pipe has ended: no child holds it
    assert(process._stdoutReader.finished);
}

// limitFurtherText: the text before it doesn't count
unittest {
    auto box = new ProtectedTextStorage();
    box.writeText("a long text"d);
    box.limitFurtherText(3);
    box.writeText("abc"d);
    assert(!box.full && box.readText() == "a long textabc"d);
    box.writeText("d"d);
    assert(box.full && !box.readText().length);
}

// maxLength: the text that doesn't fit is dropped
unittest {
    auto box = new ProtectedTextStorage();
    box.maxLength = 5;
    box.writeText("abc");
    assert(box.readText() == "abc" && !box.full);
    box.writeText("def");
    assert(box.full && !box.readText().length);
    box.writeText("g");
    assert(!box.readText().length);
}

// maxLineLength: a long line comes in parts, characters and line ends stay whole
unittest {
    static class TestReader : BackgroundReaderBase {
        dstring[] parts;
        this(std.stdio.File f) { super(f); }
        override protected void sendResult(dstring text) { parts ~= text; }
    }
    auto pipe = std.process.pipe();
    auto reader = new TestReader(pipe.readEnd);
    reader.maxLineLength = 4;
    foreach (b; cast(immutable(ubyte)[])"abc\u20acdefg\r\nx\n")
        reader.addByte(b);
    assert(reader.parts == ["abc\u20ac"d, "defg"d, "\n"d, "x\n"d]);
    reader.parts = null;
    reader.maxLineLength = 0;
    foreach (b; cast(immutable(ubyte)[])"abcdefgh\n")
        reader.addByte(b);
    assert(reader.parts == ["abcdefgh\n"d]);
    pipe.writeEnd.close(); // the thread ends at once; one that never ran isn't freed
    reader.start();
    reader.join();
}
