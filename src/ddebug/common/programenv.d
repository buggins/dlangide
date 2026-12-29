/// The environment variables of a program started by Run or Debug (#852)
module ddebug.common.programenv;

/// a row of the table in the project settings
struct EnvironmentVariable {
    string name;
    string value;

    /// a name the system and the debuggers can take
    @property bool valid() const {
        import std.algorithm.searching : any, canFind;
        import std.uni : isWhite;
        return name.length && !name.any!isWhite && !name.canFind('=') && !name.canFind('\0') && !value.canFind('\0');
    }
}

/// what a program gets
struct ProgramEnvironment {
    /// false: the same as the IDE
    bool own;
    /// all its variables, if `own`
    string[string] variables;
}

version (Windows)
    private enum IGNORE_CASE = true;
else
    private enum IGNORE_CASE = false;

/// `ide`: the variables of the IDE. If not `inherit`, the program gets only those of the table
ProgramEnvironment programEnvironment(const EnvironmentVariable[] table, bool inherit, string[string] ide,
        bool ignoreCase = IGNORE_CASE) {
    ProgramEnvironment res;
    if (inherit && !table.length)
        return res;
    res.own = true;
    string[string] known; // for `${NAME}`: those of the IDE too, also if the program doesn't get them
    foreach (name, value; ide) {
        known[name] = value;
        if (inherit)
            res.variables[name] = value;
    }
    foreach (ref row; table) {
        if (!row.valid)
            continue;
        string value = expandVariables(row.value, known, ignoreCase);
        setVariable(known, row.name, value, ignoreCase);
        setVariable(res.variables, row.name, value, ignoreCase);
    }
    if (ignoreCase && !inherit && !findVariable(res.variables, "SystemRoot", true)) {
        // most programs don't start on Windows without it
        if (auto root = findVariable(known, "SystemRoot", true))
            res.variables["SystemRoot"] = *root;
    }
    return res;
}

private string* findVariable(string[string] variables, string name, bool ignoreCase) {
    import std.uni : icmp;
    if (auto p = name in variables)
        return p;
    if (ignoreCase)
        foreach (key, ref value; variables)
            if (icmp(key, name) == 0)
                return key in variables;
    return null;
}

private void setVariable(ref string[string] variables, string name, string value, bool ignoreCase) {
    if (auto p = findVariable(variables, name, ignoreCase))
        *p = value;
    else
        variables[name] = value;
}

/// `${NAME}` is the value of another variable, empty if there is none; `$${` is the text `${`
private string expandVariables(string value, string[string] known, bool ignoreCase) {
    import std.algorithm.searching : startsWith;
    import std.string : indexOf, indexOfAny;
    string res;
    while (value.length) {
        if (value.startsWith("$${")) {
            res ~= "${";
            value = value[3 .. $];
            continue;
        }
        immutable ptrdiff_t end = value.startsWith("${") ? value.indexOf('}') : -1;
        // a "${" without its own end is text
        if (end > 0 && value[2 .. end].indexOfAny("${") < 0) {
            if (auto p = findVariable(known, value[2 .. end], ignoreCase))
                res ~= *p;
            value = value[end + 1 .. $];
        } else {
            res ~= value[0];
            value = value[1 .. $];
        }
    }
    return res;
}

/// the command line that runs `command` with the environment, for a script on POSIX
string[] withEnvironment(ProgramEnvironment env, string[] command) {
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;
    if (!env.own)
        return command;
    string[] res = ["env", "-i"];
    foreach (name; env.variables.keys.sort)
        res ~= name ~ "=" ~ env.variables[name];
    // `env` would take a path with '=' as a variable. Not always through sh: it can drop names like "a.b"
    if (!command[0].canFind('='))
        return res ~ command;
    return res ~ ["/bin/sh", "-c", `exec "$0" "$@"`] ~ command;
}

/// GDB's commands for the program's environment; GDB itself keeps the IDE's (`ide`). GDB drops blanks at the start and at the end of a
/// value, and can't set one with a line break: `notExact` gets the names of both
string[] gdbEnvironmentCommands(ProgramEnvironment env, string[string] ide, out string[] notExact) {
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;
    import std.array : replace;
    import std.string : strip;
    string[] res;
    if (!env.own)
        return res;
    static bool hasLineBreak(string s) {
        return s.canFind('\n') || s.canFind('\r');
    }
    foreach (name; ide.keys.sort)
        if (name !in env.variables && !hasLineBreak(name))
            res ~= `-interpreter-exec console "unset environment ` ~ name.replace(`\`, `\\`).replace(`"`, `\"`) ~ `"`;
    foreach (name; env.variables.keys.sort) {
        string value = env.variables[name];
        auto inherited = name in ide;
        if (inherited && *inherited == value)
            continue;
        if (hasLineBreak(name) || value.strip != value || hasLineBreak(value))
            notExact ~= name;
        if (!hasLineBreak(name) && !hasLineBreak(value))
            res ~= GDB_SET_ENVIRONMENT ~ name ~ "=" ~ value;
    }
    return res;
}

private enum GDB_SET_ENVIRONMENT = "-gdb-set environment ";

/// a debugger command for the log: the values can be passwords
string commandForLog(string command) {
    import std.algorithm.searching : startsWith;
    import std.string : indexOf;
    if (!command.startsWith(GDB_SET_ENVIRONMENT))
        return command;
    immutable ptrdiff_t end = command.indexOf('=');
    return end < 0 ? command : command[0 .. end] ~ "=...";
}

/// the environment block of CreateProcessW: NAME=value, each with a zero at the end, and one more
wchar[] windowsEnvironmentBlock(string[string] variables) {
    import std.algorithm.sorting : sort;
    import std.uni : icmp;
    import std.utf : toUTF16;
    wchar[] res;
    foreach (name; variables.keys.sort!((a, b) => icmp(a, b) < 0))
        res ~= (name ~ "=" ~ variables[name]).toUTF16 ~ '\0';
    if (!res.length)
        res ~= '\0';
    return res ~ '\0';
}

unittest {
    alias V = EnvironmentVariable;
    string[string] ide = ["PATH": "/bin", "HOME": "/h"];
    assert(!programEnvironment(null, true, ide, false).own);
    // replaced, added; the values use those of the IDE and of the rows above
    auto env = programEnvironment([V("PATH", "/opt:${PATH}"), V("A", "1"), V("B", "${A}${PATH}${NONE}."), V("path", "x")], true, ide, false);
    assert(env.own && env.variables == ["PATH": "/opt:/bin", "HOME": "/h", "A": "1", "B": "1/opt:/bin.", "path": "x"]);
    // what isn't a variable stays; names the system can't take are left out
    env = programEnvironment([V("A", "$1 ${ $$ $${HOME} }$"), V("", "x"), V("a b", "x"), V("B=C", "x"), V("D", "a\0b")], false, ide, false);
    assert(env.variables == ["A": "$1 ${ $$ ${HOME} }$"]);
    // only those of the table, but the IDE's can be used
    env = programEnvironment([V("P", "${HOME}")], false, ide, false);
    assert(env.own && env.variables == ["P": "/h"]);
    env = programEnvironment(null, false, ide, false);
    assert(env.own && !env.variables.length);
    // Windows
    ide = ["PATH": "c:\\bin", "SYSTEMROOT": "c:\\w"];
    env = programEnvironment([V("Path", "${path};d")], true, ide, true);
    assert(env.variables == ["PATH": "c:\\bin;d", "SYSTEMROOT": "c:\\w"]);
    env = programEnvironment([V("a", "1"), V("A", "2")], false, ide, true);
    assert(env.variables == ["a": "2", "SystemRoot": "c:\\w"]);
    env = programEnvironment([V("systemroot", "z")], false, ide, true);
    assert(env.variables == ["systemroot": "z"]);
}

unittest {
    string[string] ide = ["KEEP": "1", "DROP": "2", "CHANGE": "3"];
    string[] notExact;
    assert(!gdbEnvironmentCommands(ProgramEnvironment(), ide, notExact).length);
    auto env = ProgramEnvironment(true, ["KEEP": "1", "CHANGE": "a=b", "NEW": "x y", "LINES2": "a\nb", "Z": " 1"]);
    assert(gdbEnvironmentCommands(env, ide, notExact) == [`-interpreter-exec console "unset environment DROP"`,
        "-gdb-set environment CHANGE=a=b", "-gdb-set environment NEW=x y", "-gdb-set environment Z= 1"]);
    assert(notExact == ["LINES2", "Z"]);
    assert(commandForLog("-gdb-set environment CHANGE=a=b") == "-gdb-set environment CHANGE=...");
    assert(commandForLog("-gdb-set print object on") == "-gdb-set print object on");
    assert(windowsEnvironmentBlock(["b": "2", "A": "1", "C": ""]) == "A=1\0b=2\0C=\0\0"w);
    assert(windowsEnvironmentBlock(null) == "\0\0"w);
}

version (Posix) unittest {
    import std.process : escapeShellCommand, executeShell;
    auto env = ProgramEnvironment(true, ["A": "it's $HOME", "B.C": "2"]);
    auto res = executeShell(escapeShellCommand(withEnvironment(env, ["/usr/bin/env"])) ~ " | sort");
    assert(res.output == "A=it's $HOME\nB.C=2\n", res.output);
    // a path with '='
    assert(withEnvironment(env, ["/a=b/c", "d"])[$ - 3 .. $] == [`exec "$0" "$@"`, "/a=b/c", "d"]);
    assert(withEnvironment(ProgramEnvironment(), ["x"]) == ["x"]);
}
