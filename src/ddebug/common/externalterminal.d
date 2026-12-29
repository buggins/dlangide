/// The external console of a started or debugged program: a terminal program that runs one of these scripts (POSIX, #861)
module ddebug.common.externalterminal;

import ddebug.common.programenv : ProgramEnvironment;

/// A script in a folder of its own that only the user can read: the values of variables can be passwords. The script writes files
/// beside it for the IDE; the folder is deleted by `close()`
final class TerminalScript {
    private string _folder;
    /// the script's file
    string file;

    /// throws an exception if the files can't be written
    this(string text) {
        import std.exception : errnoEnforce;
        import std.file : mkdir, setAttributes, tempDir, write;
        import std.path : absolutePath, buildPath;
        import std.uuid : randomUUID;
        _folder = buildPath(tempDir.absolutePath, "dlangide-" ~ randomUUID.toString);
        version (Posix) {
            static import core.sys.posix.sys.stat;
            import std.conv : octal;
            import std.string : toStringz;
            errnoEnforce(core.sys.posix.sys.stat.mkdir(_folder.toStringz, octal!700) == 0, "Cannot create " ~ _folder);
        } else {
            mkdir(_folder);
        }
        scope(failure) close();
        file = buildPath(_folder, "program.sh");
        write(file, text);
        version (Posix)
            file.setAttributes(octal!700);
    }

    /// what the script has written as `name`, or null
    string read(string name) {
        import std.file : exists, readText;
        import std.string : strip;
        try {
            string fn = file ~ "." ~ name;
            string text = exists(fn) ? readText(fn).strip : null;
            return text.length ? text : null;
        } catch (Exception e) { // deleted, or not written yet
            return null;
        }
    }

    /// for the script
    void write(string name, string text) {
        static import std.file;
        try {
            std.file.write(file ~ "." ~ name, text);
        } catch (Exception e) {
            import dlangui.core.logger : Log;
            Log.w("Cannot write for the external console: ", e.msg);
        }
    }

    /// the terminal has run the script, and it's still there. Some terminal programs end at once and leave the window to a server
    @property bool running() {
        version (Posix) {
            import core.stdc.errno : EPERM, errno;
            import core.sys.posix.signal : kill;
            immutable int pid = processId;
            return pid > 1 && (kill(pid, 0) == 0 || errno == EPERM);
        } else {
            return false;
        }
    }

    /// ends the script and the program
    void kill() {
        version (Posix) {
            static import core.sys.posix.signal;
            import core.sys.posix.signal : SIGKILL;
            import core.sys.posix.unistd : getpgid;
            immutable int pid = processId;
            if (pid > 1 && running) // the terminal starts it as the leader of a group
                core.sys.posix.signal.kill(getpgid(pid) == pid ? -pid : pid, SIGKILL);
        }
    }

    private @property int processId() {
        import std.conv : to;
        string text = read("pid");
        try {
            return text ? text.to!int : 0;
        } catch (Exception e) { // not a number: not written by the script
            return 0;
        }
    }

    /// deletes the files. `holdScript` ends then
    void close() {
        import std.file : exists, rmdirRecurse;
        try {
            if (_folder.exists)
                rmdirRecurse(_folder);
        } catch (Exception e) {
            import dlangui.core.logger : Log;
            Log.w("Cannot delete the files for the external console: ", e.msg);
        }
    }
}

/// Runs `command` in `folder`, writes its exit code as "code", shows it and waits for Return. The values of the variables aren't in
/// arguments, which all users of the computer can see, except those of names that the shell doesn't take
string startScript(ProgramEnvironment env, string[] command, string folder) {
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;
    import std.process : escapeShellCommand, escapeShellFileName;
    string res = "#!/bin/sh\n";
    // only the program's variables: the script starts itself again without the others
    if (env.own && !env.inherited)
        res ~= `[ "$1" = clean ] || exec /usr/bin/env -i /bin/sh "$0" clean` ~ "\n";
    res ~= `echo $$ > "$0.pid"` ~ "\n" ~ `rm -- "$0"` ~ "\n";
    res ~= "cd -- " ~ escapeShellFileName(folder) ~ "\n";
    // Ctrl+C is for the program: the script goes on and writes its exit code
    res ~= "trap : INT QUIT\n";
    // the variables are for the program, not for the rest of the script
    res ~= "(\n";
    string[] arguments;
    if (env.own) {
        foreach (name; env.changed.keys.sort) {
            if (isShellName(name))
                res ~= "export " ~ name ~ "=" ~ escapeShellFileName(env.changed[name]) ~ "\n";
            else
                arguments ~= name ~ "=" ~ env.changed[name];
        }
    }
    if (arguments.length) {
        arguments = ["/usr/bin/env", "--"] ~ arguments;
        // `env` would take a path with '=' as a variable, `nice` doesn't; a shell could drop the variables
        if (command[0].canFind('='))
            arguments ~= ["/usr/bin/nice", "-n", "0"];
    }
    res ~= "exec " ~ escapeShellCommand(arguments ~ command) ~ "\n)\n";
    return res ~ `exit_code=$?
{ echo $exit_code > "$0.code"; } 2> /dev/null
echo "
-----------------------
(program returned exit code: $exit_code)"
echo "Press return to continue..."
dummy_var=""
read dummy_var
exit $exit_code
`;
}

/// a name `export` takes, and not one that bash sets itself or doesn't let a script change
private bool isShellName(string name) {
    import std.algorithm.searching : all, canFind, startsWith;
    import std.ascii : isAlphaNum, isDigit;
    return name.length && !name[0].isDigit && name.all!(c => c == '_' || c.isAlphaNum) && !name.startsWith("BASH")
        && !["_", "COMP_WORDBREAKS", "DIRSTACK", "EPOCHREALTIME", "EPOCHSECONDS", "EUID", "FUNCNAME", "GROUPS", "HISTCMD", "LINENO",
            "OPTIND", "PIPESTATUS", "PPID", "RANDOM", "SECONDS", "SHELLOPTS", "SRANDOM", "UID"].canFind(name);
}

/// Keeps a terminal open for a program that a debugger runs in it. Writes its device as "tty"; Ctrl+C goes to the process in the file
/// "program". When the script's file is deleted, it waits for Return
enum string HOLD_SCRIPT = `#!/bin/sh
trap '[ -s "$0.program" ] && kill -INT "$(cat "$0.program")" 2> /dev/null' INT
trap '' QUIT TSTP
echo $$ > "$0.pid"
tty > "$0.tty"
while [ -e "$0" ]; do
    sleep 0.2
done
trap - INT QUIT TSTP
stty sane 2> /dev/null
echo "
-----------------------
Press return to continue..."
read dummy_var
`;

version (Posix) unittest {
    import ddebug.common.programenv : EnvironmentVariable, programEnvironment;
    import std.algorithm.searching : canFind, endsWith, startsWith;
    import std.array : replace;
    import std.conv : octal, to;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse, setAttributes, tempDir, write;
    import std.path : buildPath;
    import std.process : execute, thisProcessID;
    import std.string : splitLines;
    string dir = buildPath(tempDir, "dlangide-test-861=" ~ thisProcessID.to!string); // `env` would take the '=' as a variable's
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string program = buildPath(dir, "program");
    write(program, "#!/bin/sh\n/usr/bin/env > \"$1\"\nexit 3\n");
    program.setAttributes(octal!755);
    string output = buildPath(dir, "out put");
    string text;
    string[] run(ProgramEnvironment env) {
        text = startScript(env, [program, output], dir);
        auto script = new TerminalScript(text);
        scope(exit) script.close();
        auto res = execute(["/bin/sh", "-c", `exec "$0" < /dev/null`, script.file], ["TERM": "of-the-terminal", "FOO": "old"]);
        assert(res.status == 3 && res.output.canFind("exit code: 3"), res.output);
        assert(!script.file.exists && script.read("code") == "3" && script.processId > 1 && !script.running);
        return readText(output).splitLines;
    }
    // the same as without the table
    auto lines = run(ProgramEnvironment());
    assert(lines.canFind("TERM=of-the-terminal") && lines.canFind("FOO=old"));
    // inherited: the terminal's stay, also if the IDE has others
    string[string] ide = ["TERM": "of-the-ide", "HOME": "/h"];
    alias V = EnvironmentVariable;
    auto table = [V("FOO", "it's $HOME `x` \"\\"), V("IFS", "0123"), V("PATH", "/none"), V("BAR", "${HOME}")];
    lines = run(programEnvironment(table, true, ide, false));
    assert(lines.canFind("TERM=of-the-terminal") && lines.canFind("FOO=it's $HOME `x` \"\\"), text);
    assert(lines.canFind("PATH=/none") && lines.canFind("BAR=/h"));
    // only those of the table (and those of the shell)
    lines = run(programEnvironment(table, false, ide, false));
    foreach (line; lines) // the empty one: the shell that runs `program` sets IFS to blank, tab and line break
        assert(!line.length || ["FOO=", "BAR=", "PATH=", "IFS=", "PWD=", "OLDPWD=", "SHLVL=", "_="].canFind!(name => line.startsWith(name)), "[" ~ line ~ "]\n" ~ text);
    assert(lines.canFind("FOO=it's $HOME `x` \"\\"));
    // names the shell doesn't take are arguments of `env`, also with '-' first
    text = startScript(programEnvironment([V("-x.y", "1"), V("SECONDS", "2"), V("A", "3")], true, ide, false), ["/bin/p", "a b"], "/");
    assert(text.replace("'", "").canFind("export A=3\nexec /usr/bin/env -- -x.y=1 SECONDS=2 /bin/p a b\n"), text);
    // and with '=' in the program's path
    lines = run(programEnvironment([V("-x.y", "1"), V("SECONDS", "2")], true, ide, false));
    assert(lines.canFind("-x.y=1") || lines.canFind("SECONDS=2"), text);
}

// Ctrl+C in the console reaches the script too
version (Posix) unittest {
    import std.process : execute;
    auto script = new TerminalScript(startScript(ProgramEnvironment.init, ["/bin/sh", "-c", "kill -INT $PPID; exit 4"], "/"));
    scope(exit) script.close();
    execute(["/bin/sh", "-c", `exec "$0" < /dev/null`, script.file]);
    assert(script.read("code") == "4");
}

// the console of a debugged program
version (Posix) unittest {
    import core.thread : Thread;
    import core.time : msecs;
    import std.conv : octal, to;
    import std.file : exists, getAttributes;
    import std.process : kill, pipeProcess, Redirect, spawnProcess, tryWait, wait;
    import core.sys.posix.signal : SIGINT;
    auto script = new TerminalScript(HOLD_SCRIPT);
    scope(exit) script.close();
    assert((getAttributes(script.file) & octal!777) == octal!700 && (getAttributes(script._folder) & octal!777) == octal!700);
    auto holder = pipeProcess([script.file], Redirect.stdin | Redirect.stdout);
    static bool within5s(bool delegate() condition) {
        foreach (i; 0 .. 500) {
            if (condition())
                return true;
            Thread.sleep(10.msecs);
        }
        return false;
    }
    assert(within5s(() => script.read("tty") !is null) && script.running);
    // Ctrl+C is for the program
    auto program = spawnProcess(["sleep", "30"]);
    script.write("program", program.processID.to!string);
    kill(holder.pid, SIGINT);
    assert(within5s(() => tryWait(program).terminated) && wait(program) == -SIGINT);
    assert(!tryWait(holder.pid).terminated);
    // the program has ended
    script.close();
    assert(!script.file.exists);
    Thread.sleep(500.msecs);
    assert(!tryWait(holder.pid).terminated); // waits for Return
    holder.stdin.writeln();
    holder.stdin.flush();
    assert(wait(holder.pid) == 0);
}
