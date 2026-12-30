/// The tool `lint` of the MCP server (#854): the warnings of D-Scanner, an own program that has to be installed
module dlangide.mcp.lint;

import core.time : Duration, minutes, msecs, MonoTime;
import dlangui.core.logger;
import std.json;

/// input schema of the tool `lint`
enum string LINT_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "files": {"type": "array", "items": {"type": "string"}, "minItems": 1,
            "description": "Only these D files; absolute, or relative to the project's folder. All in the project's source folders if it is missing"}
    },
    "additionalProperties": false
}`;

/// output schema of the tool `lint`
enum string LINT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string"},
        "files": {"type": "integer", "description": "How many files were read"},
        "unreadable": {"type": "array", "description": "Files that D-Scanner failed on: they have no messages here. Missing if there are none", "items": {
            "type": "object",
            "properties": {"file": {"type": "string"}, "reason": {"type": "string"}},
            "required": ["file", "reason"]
        }},
        "config": {"type": "string", "description": "The dscanner.ini with the checks to do; missing if there is none: then D-Scanner does all that are on by default"},
        "count": {"type": "integer", "description": "All messages"},
        "checks": {"type": "array", "description": "How many messages each check gave, the most first", "items": {
            "type": "object",
            "properties": {"check": {"type": "string"}, "count": {"type": "integer"}},
            "required": ["check", "count"]
        }},
        "messages": {"type": "array", "description": "Syntax errors first; at most 200", "items": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "enum": ["error", "warning"]},
                "check": {"type": "string", "description": "Its name in dscanner.ini; missing for syntax errors"},
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "column": {"type": "integer", "description": "From 1"},
                "message": {"type": "string"}
            },
            "required": ["kind", "file", "line", "column", "message"]
        }}
    },
    "required": ["project", "files", "count", "checks", "messages"]
}`;

/// more aren't sent in one answer
private enum size_t MAX_MESSAGES = 200;

/// with more files that D-Scanner fails on, it is given up
private enum size_t MAX_UNREADABLE = 20;

/// Windows has a limit of 32767 characters for a command line
private enum size_t MAX_COMMAND = 30_000;

/// what is read, and how
struct LintRequest {
    /// D-Scanner's path
    string program;
    /// for the answer
    string projectName;
    /// the project's folder: D-Scanner looks for a dscanner.ini there and in the folders around it
    string dir;
    /// absolute names
    string[] files;
}

/// Runs D-Scanner; to be called in a thread of its own. Throws an exception with a text for the agent if that fails, also if
/// `cancelled` returns true
JSONValue lint(LintRequest request, bool delegate() cancelled, Duration timeout = 5.minutes) {
    JSONValue[] issues, unreadable;
    immutable MonoTime end = MonoTime.currTime + timeout;
    // D-Scanner prints its report at the end: if it fails on one file, the others have to be read without it
    void read(string[] files) {
        string error;
        string report = run(request.program ~ ["--report"] ~ files, request.dir, cancelled, end, error);
        if (report.length) {
            issues ~= reportedIssues(report);
        } else if (files.length > 1) {
            read(files[0 .. $ / 2]);
            read(files[$ / 2 .. $]);
        } else {
            unreadable ~= JSONValue(["file": files[0], "reason": error]);
            // not a few bad files, but a program that doesn't work
            if (unreadable.length == request.files.length || unreadable.length > MAX_UNREADABLE)
                throw new Exception("D-Scanner gave no report" ~ (error.length ? ": " ~ error : ""));
        }
    }
    foreach (batch; batches(request.files, MAX_COMMAND - request.program.length))
        read(batch);
    JSONValue res = lintResult(issues, request.dir);
    res["project"] = JSONValue(request.projectName);
    res["files"] = JSONValue(request.files.length - unreadable.length);
    if (unreadable.length)
        res["unreadable"] = JSONValue(unreadable);
    if (string config = configFile(request.dir))
        res["config"] = JSONValue(config);
    return res;
}

/// `files` in parts whose names together have at most `maxLength` characters, with quotes and spaces; at least one in each
private string[][] batches(string[] files, size_t maxLength) {
    string[][] res;
    size_t length;
    foreach (file; files) {
        if (!res.length || length + file.length + 3 > maxLength) {
            res ~= null;
            length = 0;
        }
        res[$ - 1] ~= file;
        length += file.length + 3;
    }
    return res;
}

/// what the program prints on stdout; if that is nothing, `error` is the first line on stderr
private string run(string[] command, string dir, bool delegate() cancelled, MonoTime end, out string error) {
    import dlangide.mcp.server : validText;
    import std.algorithm : findSplitBefore;
    import std.string : stripRight;
    import core.thread : Thread;
    import std.file : exists, read, remove, tempDir;
    import std.path : buildPath;
    import std.process : Config, kill, spawnProcess, tryWait, wait;
    import std.stdio : File;
    import std.uuid : randomUUID;
    version (Windows)
        enum NO_INPUT = "NUL";
    else
        enum NO_INPUT = "/dev/null";
    // files for the output: reading from a pipe could wait forever
    immutable string name = buildPath(tempDir, "dlangide-lint-" ~ randomUUID.toString);
    immutable string outputName = name ~ ".json", errorName = name ~ ".txt";
    static void removeFile(string file) {
        try {
            if (exists(file))
                remove(file);
        } catch (Exception e) { // a small file in the folder for temporary files stays
            Log.w("Cannot remove ", file, ": ", e.msg);
        }
    }
    scope(exit) {
        removeFile(outputName);
        removeFile(errorName);
    }
    auto pid = spawnProcess(command, File(NO_INPUT, "rb"), File(outputName, "wb"), File(errorName, "wb"), null,
        Config.suppressConsole, dir);
    while (!tryWait(pid).terminated) {
        immutable bool late = MonoTime.currTime >= end;
        if (late || cancelled()) {
            kill(pid, 9); // SIGKILL; on Windows the exit code
            wait(pid);
            throw new Exception(late ? "D-Scanner didn't end in time" : "Cancelled");
        }
        Thread.sleep(10.msecs);
    }
    // D-Scanner's exit code tells if there are warnings: not needed
    string output = cast(string)read(outputName);
    if (!output.length)
        error = validText(cast(string)read(errorName, 2000)).findSplitBefore("\n")[0].stripRight;
    return output;
}

/// the issues of a report. Throws an exception if it isn't one
private JSONValue[] reportedIssues(string report) {
    import std.string : indexOf;
    immutable ptrdiff_t start = report.indexOf('{');
    try
        return parseJSON(report[start < 0 ? 0 : start .. $])["issues"].array;
    catch (Exception e)
        throw new Exception("D-Scanner's report can't be read: " ~ e.msg ~ ". Is the program set in DlangIDE's preferences D-Scanner?");
}

private JSONValue lintResult(JSONValue[] issues, string dir) {
    try
        return readableResult(issues, dir);
    catch (JSONException e)
        throw new Exception("D-Scanner's report has an unknown format: " ~ e.msg);
}

private JSONValue readableResult(JSONValue[] issues, string dir) {
    import std.algorithm : sort, startsWith;
    import std.array : array;
    import std.conv : to;
    import std.path : absolutePath, buildNormalizedPath;
    JSONValue[] errors, warnings;
    size_t[string] counts;
    foreach (ref issue; issues) {
        JSONValue message = ["message": issue["message"], "line": issue["line"], "column": issue["column"]];
        message["file"] = JSONValue(buildNormalizedPath(absolutePath(issue["fileName"].str, dir)));
        const(JSONValue)* type = "type" in issue; // old versions don't write it
        const(JSONValue)* key = "key" in issue;
        immutable bool isError = type ? type.str.startsWith("error") : key && key.str == "dscanner.syntax";
        message["kind"] = JSONValue(isError ? "error" : "warning");
        string check;
        if (const(JSONValue)* name = "name" in issue)
            check = name.str;
        if (check.length) {
            message["check"] = JSONValue(check);
            counts[check]++;
        }
        if (isError)
            errors ~= message;
        else
            warnings ~= message;
    }
    JSONValue[] checks;
    foreach (name; counts.keys.sort!((a, b) => counts[a] != counts[b] ? counts[a] > counts[b] : a < b))
        checks ~= JSONValue(["check": JSONValue(name), "count": JSONValue(counts[name])]);
    JSONValue[] messages = errors ~ warnings;
    return JSONValue(["count": JSONValue(messages.length), "checks": JSONValue(checks),
        "messages": JSONValue(messages[0 .. messages.length < MAX_MESSAGES ? messages.length : MAX_MESSAGES])]);
}

/// the configuration that D-Scanner takes in `dir`: in it or a folder around it, else the user's; null if there is none
private string configFile(string dir) {
    import std.file : exists;
    import std.path : buildPath, dirName;
    import std.process : environment;
    enum string NAME = "dscanner.ini";
    for (string folder = dir;; folder = folder.dirName) {
        string file = buildPath(folder, NAME);
        if (exists(file))
            return file;
        if (folder.dirName == folder)
            break;
    }
    version (Windows) {
        string settings = environment.get("APPDATA");
    } else {
        string settings = environment.get("XDG_CONFIG_HOME");
        if (settings is null && environment.get("HOME") !is null)
            settings = buildPath(environment.get("HOME"), ".config");
    }
    string file = settings.length ? buildPath(settings, "dscanner", NAME) : null;
    return file.length && exists(file) ? file : null;
}

unittest {
    import std.algorithm : canFind;
    import std.exception : collectExceptionMsg;
    foreach (schema; [LINT_INPUT_SCHEMA, LINT_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");

    assert(batches(["aa", "bb", "c", "dddddddddddd", "e"], 10) == [["aa", "bb"], ["c"], ["dddddddddddd"], ["e"]]);
    assert(batches(null, 10).length == 0);

    // as D-Scanner 0.15 and 0.16 report it
    enum string REPORT = `{"classCount": 1, "issues": [
        {"column": 6, "endColumn": 7, "fileName": "a.d", "key": "dscanner.style.x", "line": 3, "message": "m1", "name": "x_check", "supplemental": [], "type": "warn"},
        {"column": 7, "fileName": "a.d", "line": 4, "message": "m2", "name": "y_check", "type": "warn"},
        {"column": 8, "fileName": "a.d", "line": 5, "message": "m3", "name": "y_check", "type": "warn"},
        {"column": 9, "fileName": "my dir/b.d", "key": "dscanner.syntax", "line": 2, "message": "m4", "type": "error"}]}`;
    version (Windows)
        enum string DIR = `C:\p`, FILE = `C:\p\my dir\b.d`;
    else
        enum string DIR = "/p", FILE = "/p/my dir/b.d";
    JSONValue res = lintResult(reportedIssues(REPORT), DIR);
    assert(res["count"].get!int == 4 && res["checks"].toString == `[{"check":"y_check","count":2},{"check":"x_check","count":1}]`);
    JSONValue first = res["messages"][0];
    assert(first["kind"].str == "error" && first["file"].str == FILE && first["line"].integer == 2 && "check" !in first);
    assert(res["messages"][1]["check"].str == "x_check" && res["messages"][1]["column"].integer == 6);
    JSONValue[] many;
    foreach (i; 0 .. 100)
        many ~= reportedIssues(REPORT);
    res = lintResult(many, DIR);
    assert(res["count"].get!int == 400 && res["messages"].array.length == MAX_MESSAGES);
    assert(res["messages"][99]["kind"].str == "error" && res["messages"][100]["kind"].str == "warning");
    // without the type
    res = lintResult(reportedIssues(`{"issues": [{"column": 1, "fileName": "a.d", "key": "dscanner.style.x", "line": 1, "message": "m", "name": "x"},
        {"column": 1, "fileName": "a.d", "key": "dscanner.syntax", "line": 1, "message": "m", "name": ""}]}`), DIR);
    assert(res["messages"][0]["kind"].str == "error" && "check" !in res["messages"][0] && res["messages"][1]["kind"].str == "warning");
    assert(collectExceptionMsg(lintResult(reportedIssues(`{"issues": [{"line": 1}]}`), DIR)).canFind("unknown format"));
    foreach (wrong; ["", "usage", "{}", `{"issues": 1}`])
        assert(collectExceptionMsg(reportedIssues(wrong)).canFind("can't be read"), wrong);
}

version (Posix) unittest {
    import std.algorithm : canFind;
    import std.conv : octal;
    import std.exception : collectExceptionMsg;
    import std.file : getSize, mkdirRecurse, rmdirRecurse, setAttributes, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    string dir = buildPath(tempDir, "dlangide-test-lint-" ~ randomUUID.toString);
    mkdirRecurse(buildPath(dir, "p"));
    scope(exit) rmdirRecurse(dir);
    LintRequest request(string commands) {
        string program = buildPath(dir, "dscanner");
        write(program, "#!/bin/sh\n" ~ commands ~ "\n");
        program.setAttributes(octal!755);
        return LintRequest(program, "app", buildPath(dir, "p"), ["a.d", "b.d"]);
    }
    write(buildPath(dir, "dscanner.ini"), "");
    JSONValue res = lint(request(`echo '{"issues": [{"column": 1, "line": 2, "fileName": "a.d", "type": "warn", "name": "n", "message": "'"$*"'"}]}'; exit 1`),
        () => false);
    assert(res["messages"][0]["message"].str == "--report a.d b.d" && res["files"].get!int == 2 && res["project"].str == "app");
    assert(res["config"].str == buildPath(dir, "dscanner.ini"));
    assert(collectExceptionMsg(lint(request("echo broken >&2"), () => false)).canFind("no report: broken"));
    // it fails if b.d is among the files
    LintRequest some = request(`case "$*" in *b.d*) printf 'bad b\r\n' >&2; echo trace >&2; exit 1;; esac
        shift; for f; do echo '{"issues": [{"column": 1, "line": 2, "fileName": "'$f'", "type": "warn", "message": "m"}]}'; done`);
    some.files = ["a.d", "b.d", "c.d"];
    res = lint(some, () => false);
    assert(res["files"].get!int == 2 && res["count"].get!int == 2 && res["unreadable"].toString == `[{"file":"b.d","reason":"bad b"}]`);
    // it doesn't work at all: not tried for each of many files
    some = request("echo x >> runs; exit 1");
    some.files = null;
    foreach (i; 0 .. 1000)
        some.files ~= "a.d";
    assert(collectExceptionMsg(lint(some, () => false)) == "D-Scanner gave no report");
    assert(getSize(buildPath(dir, "p", "runs")) < 200);
    // it waits for input, or doesn't end
    immutable start = MonoTime.currTime;
    assert(collectExceptionMsg(lint(request("exec sleep 60"), () => true)) == "Cancelled");
    assert(collectExceptionMsg(lint(request("exec sleep 60"), () => false, 50.msecs)).canFind("in time"));
    assert(MonoTime.currTime - start < 30_000.msecs);
}
