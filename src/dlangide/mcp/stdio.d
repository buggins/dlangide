/**
    The stdio transport of the MCP server (#807): one message per line on stdin and stdout.

    Only messages may be written to stdout. `takeStdio()` keeps the program's stdin and stdout for the server and gives
    the program, and the programs it starts, others.
*/
module dlangide.mcp.stdio;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;

version (Windows) {
    import core.sys.windows.windows : HANDLE;
    /// a pipe, file or terminal
    alias McpHandle = HANDLE;
} else {
    /// ditto
    alias McpHandle = int;
}

/// the program's own stdin and stdout, for the server only
struct McpStreams {
    McpHandle input;
    McpHandle output;
}

/// takes stdin and stdout away from the rest of the program: it reads an empty stdin, and what it writes to stdout goes
/// to stderr (Windows: nowhere). To be called before other threads or programs are started. Throws if there is no stdin
/// or stdout, e.g. in a Windows program that was started from the desktop
McpStreams takeStdio() {
    import std.exception : enforce, errnoEnforce;
    McpStreams res;
    version (Windows) {
        import core.sys.windows.windows;
        import std.stdio : stdin, stdout;
        HANDLE take(DWORD which) {
            HANDLE h = GetStdHandle(which);
            enforce(h && h != INVALID_HANDLE_VALUE, "the program has no stdin or stdout");
            HANDLE copy;
            // not inherited by the programs that are started
            enforce(DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &copy, 0, FALSE, DUPLICATE_SAME_ACCESS),
                "stdin or stdout can't be used");
            return copy;
        }
        res.input = take(STD_INPUT_HANDLE);
        res.output = take(STD_OUTPUT_HANDLE);
        stdin.reopen("NUL", "r"); // closes the original
        stdout.reopen("NUL", "w");
        SetStdHandle(STD_INPUT_HANDLE, stdin.windowsHandle);
        SetStdHandle(STD_OUTPUT_HANDLE, stdout.windowsHandle);
    } else {
        import core.stdc.stdio : fflush, stdout;
        import core.sys.posix.fcntl : F_DUPFD, F_SETFD, FD_CLOEXEC, fcntl, O_RDONLY, open;
        import core.sys.posix.unistd : close, dup2;
        int take(int fd) {
            int copy = fcntl(fd, F_DUPFD, 3);
            // closed in the programs that are started
            errnoEnforce(copy >= 0 && fcntl(copy, F_SETFD, FD_CLOEXEC) == 0, "stdin or stdout can't be used");
            return copy;
        }
        res.input = take(0);
        res.output = take(1);
        fflush(stdout);
        int empty = open("/dev/null", O_RDONLY);
        errnoEnforce(empty >= 0 && dup2(empty, 0) == 0 && dup2(2, 1) == 1, "stdin or stdout can't be replaced");
        if (empty > 2)
            close(empty);
    }
    return res;
}

version (Posix) {
    private extern (C) void ignoreSignal(int) nothrow @nogc {
    }

    /// writing to a pipe that nobody reads is an error of write(), and not the end of the IDE. A handler and not SIG_IGN:
    /// programs started by the IDE would inherit that
    private void surviveBrokenPipes() {
        import core.sys.posix.signal : SIGPIPE;
        ignore(SIGPIPE);
    }

    private void ignore(int signal) {
        import core.sys.posix.signal : SA_RESTART, sigaction, sigaction_t, sigemptyset;
        sigaction_t action;
        action.sa_handler = &ignoreSignal;
        action.sa_flags = SA_RESTART;
        sigemptyset(&action.sa_mask);
        sigaction(signal, &action, null);
    }
}

/// the client is gone, and the IDE stays open for the user's unsaved changes: many clients send SIGTERM to a server that
/// doesn't end soon, and it would close the IDE without a question. Nothing helps against SIGKILL, and on Windows
void surviveTermination() {
    version (Posix) {
        import core.sys.posix.signal : SIGINT, SIGTERM;
        ignore(SIGTERM);
        ignore(SIGINT);
    }
}

/// the client is gone, but the IDE can stay open: its log must not go on into a pipe that nobody reads, where each line
/// would throw. A log in a file or a terminal goes on
void leaveClientsStderr() {
    version (Posix) {
        import core.sys.posix.fcntl : O_WRONLY, open;
        import core.sys.posix.sys.stat : fstat, S_ISFIFO, S_ISSOCK, stat_t;
        import core.sys.posix.unistd : close, dup2;
        stat_t info;
        if (fstat(2, &info) != 0 || !(S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode)))
            return;
        int nowhere = open("/dev/null", O_WRONLY);
        if (nowhere < 0)
            return;
        dup2(nowhere, 2);
        dup2(nowhere, 1); // takeStdio() made it a copy of stderr
        close(nowhere);
    }
}

/// reads lines in one thread and writes lines in another one. Both are daemon threads: a read waits as long as the client
/// is there, also when the program ends
final class McpStdio {
    private McpStreams _streams;
    private void delegate(string line) _onLine;
    private void delegate() _onEnd;
    private Thread _reader;
    private Thread _writer;
    private Mutex _mutex;
    private Condition _changed;
    private string[] _queue;
    private bool _finish;

    /// `onLine` and `onEnd` (no more input: the client is gone) are called in the reader's thread
    this(McpStreams streams, void delegate(string line) onLine, void delegate() onEnd) {
        _streams = streams;
        _onLine = onLine;
        _onEnd = onEnd;
        _mutex = new Mutex();
        _changed = new Condition(_mutex);
    }

    void start() {
        version (Posix)
            surviveBrokenPipes();
        _reader = new Thread(&readLines);
        _writer = new Thread(&writeLines);
        foreach (thread; [_reader, _writer]) {
            thread.isDaemon = true;
            thread.start();
        }
    }

    /// queues a line; can be called from any thread and doesn't wait for the client
    void send(string line) {
        synchronized (_mutex) {
            _queue ~= line ~ "\n";
            _changed.notify();
        }
    }

    /// ends the writer after the lines queued so far
    void finish() {
        synchronized (_mutex) {
            _finish = true;
            _changed.notify();
        }
    }

    private void readLines() {
        import std.algorithm : endsWith;
        import std.string : indexOf, representation;
        ubyte[] chunk = new ubyte[65_536];
        char[] pending;
        for (;;) {
            size_t count = readSome(_streams.input, chunk);
            if (!count)
                break;
            size_t searched = pending.length; // no line end there: a long message comes in many parts
            pending ~= cast(const(char)[])chunk[0 .. count];
            size_t start;
            for (;;) {
                import core.stdc.string : memchr;
                size_t from = searched > start ? searched : start;
                if (from >= pending.length)
                    break;
                const(void)* found = memchr(pending.ptr + from, '\n', pending.length - from);
                if (!found)
                    break;
                size_t end = cast(const(char)*)found - pending.ptr;
                const(char)[] line = pending[start .. end];
                if (line.endsWith("\r"))
                    line = line[0 .. $ - 1];
                _onLine(line.idup);
                start = end + 1;
            }
            pending = pending[start .. $].dup;
        }
        _onEnd();
    }

    private void writeLines() {
        bool broken;
        for (;;) {
            string[] lines;
            synchronized (_mutex) {
                while (!_queue.length && !_finish)
                    _changed.wait();
                if (!_queue.length)
                    return;
                lines = _queue;
                _queue = null;
            }
            foreach (line; lines)
                if (!broken && !writeAll(_streams.output, line))
                    broken = true; // the client is gone: the reader finds it out too
        }
    }
}

/// returns the number of bytes read, 0 at the end of the input and after an error
private size_t readSome(McpHandle handle, ubyte[] buffer) {
    version (Windows) {
        import core.sys.windows.windows : DWORD, ReadFile;
        DWORD count;
        // a pipe can deliver an empty message, which isn't the end
        do {
            if (!ReadFile(handle, buffer.ptr, cast(DWORD)buffer.length, &count, null))
                return 0;
        } while (!count && isPipe(handle));
        return count;
    } else {
        import core.stdc.errno : EINTR, errno;
        import core.sys.posix.unistd : read;
        for (;;) {
            ptrdiff_t count = read(handle, buffer.ptr, buffer.length);
            if (count >= 0)
                return count;
            if (errno != EINTR)
                return 0;
        }
    }
}

version (Windows) private bool isPipe(HANDLE handle) {
    import core.sys.windows.windows : FILE_TYPE_PIPE, GetFileType;
    return GetFileType(handle) == FILE_TYPE_PIPE;
}

private bool writeAll(McpHandle handle, const(char)[] text) {
    while (text.length) {
        version (Windows) {
            import core.sys.windows.windows : DWORD, WriteFile;
            DWORD count;
            if (!WriteFile(handle, text.ptr, cast(DWORD)(text.length < 65_536 ? text.length : 65_536), &count, null))
                return false;
        } else {
            import core.stdc.errno : EINTR, errno;
            import core.sys.posix.unistd : write;
            ptrdiff_t count = write(handle, text.ptr, text.length);
            if (count < 0) {
                if (errno == EINTR)
                    continue;
                return false;
            }
        }
        text = text[count .. $];
    }
    return true;
}

unittest {
    import std.array : replicate;
    import std.process : pipe;

    static McpHandle handleOf(ref imported!"std.stdio".File file) {
        version (Windows)
            return file.windowsHandle;
        else
            return file.fileno;
    }
    auto toServer = pipe();
    auto toClient = pipe();
    auto input = toServer.readEnd;
    auto output = toClient.writeEnd;
    string[] lines;
    bool ended;
    McpStdio stdio;
    stdio = new McpStdio(McpStreams(handleOf(input), handleOf(output)), (string line) {
        lines ~= line;
        stdio.send("got " ~ line);
    }, () { ended = true; });
    stdio.start();

    string longLine = "x".replicate(200_000); // read in several parts
    toServer.writeEnd.rawWrite("one\ntwo\r\n\n" ~ longLine ~ "\nlast");
    toServer.writeEnd.flush();
    assert(toClient.readEnd.readln() == "got one\n");
    assert(toClient.readEnd.readln() == "got two\n");
    assert(toClient.readEnd.readln() == "got \n");
    assert(toClient.readEnd.readln() == "got " ~ longLine ~ "\n");
    toServer.writeEnd.close();
    stdio._reader.join();
    assert(ended);
    assert(lines.length == 4); // "last" has no line end: not a whole message

    // nobody reads any more
    toClient.readEnd.close();
    stdio.send("nobody");
    stdio.send("nobody");
    stdio.finish();
    stdio._writer.join();
}
