/// Checks a project for errors without building it (#854): DUB describes it, and the compiler reads its files without writing any
module dlangide.builders.check;

import dlangide.builders.extprocess;
import dlangide.ui.messages : trMsg;
import dlangide.ui.outputpanel : OutputPanel;
import dlangui.core.files : findExecutablePath;
import dlangui.core.logger;
import dlangui.widgets.appframe : AppFrame, BackgroundOperationWatcher;
import std.conv : to;
import std.json;

/// how a compiler wants its parameters
enum CompilerFlags {
    dmd,
    ldc,
    gdc,
}

/// of the program `executable`, which can have a version in its name; also ldmd2 and gdmd take DMD's
CompilerFlags compilerFlags(string executable) {
    import std.algorithm : canFind;
    import std.array : replace;
    import std.path : baseName;
    import std.uni : toLower;
    string name = executable.replace("\\", "/").baseName.toLower;
    return name.canFind("dmd") ? CompilerFlags.dmd : name.canFind("ldc") ? CompilerFlags.ldc
        : name.canFind("gdc") ? CompilerFlags.gdc : CompilerFlags.dmd;
}

/// what DUB says about a project
struct ProjectDescription {
    /// "dmd", "ldc" or "gdc"
    string compiler;
    /// null: DUB doesn't compile the package itself, as it is a source library or has no target
    JSONValue settings;
    /// DUB's name, e.g. "release"
    string buildType;

    /// `text`: the output of `dub describe`. Throws an exception if it's something else
    this(string text) {
        import std.array : replace;
        import std.string : indexOf, startsWith;
        text = text.replace("\r\n", "\n");
        // the project's commands could print something first
        ptrdiff_t start = text.startsWith("{") ? 0 : text.indexOf("\n{\n");
        JSONValue root = parseJSON(start > 0 ? text[start .. $] : text);
        compiler = root["compiler"].str;
        buildType = root["buildType"].str;
        string name = root["rootPackage"].str;
        foreach (target; root["targets"].array)
            if (target["rootPackage"].str == name)
                settings = target["buildSettings"];
    }

    @property bool hasTarget() const {
        return settings.type == JSONType.object;
    }

    /// the D files, also those of source libraries that it uses, and the C files that DMD and LDC compile
    string[] sourceFiles(CompilerFlags kind) const {
        import std.algorithm : endsWith, filter;
        import std.array : array;
        return list("sourceFiles").filter!(f => f.endsWith(".d") || (kind != CompilerFlags.gdc && f.endsWith(".c", ".i"))).array;
    }

    /// The compiler's parameters to read `files` without writing any. `tests`: also the code of the unit tests
    string[] arguments(CompilerFlags kind, const(string)[] files, bool tests) const {
        static immutable string[CompilerFlags.max + 1] NO_OUTPUT = ["-o-", "-o-", "-fsyntax-only"];
        static immutable string[CompilerFlags.max + 1] VERSION = ["-version=", "-d-version=", "-fversion="];
        static immutable string[CompilerFlags.max + 1] DEBUG = ["-debug=", "-d-debug=", "-fdebug="];
        string[] res = [NO_OUTPUT[kind]];
        if (kind != CompilerFlags.gdc) // it always prints the columns
            res ~= "-vcolumns";
        string[] options = buildOptions;
        if (tests)
            options ~= "unittests";
        foreach (ref o; OPTIONS) {
            import std.algorithm : canFind;
            if (options.canFind(o.name) && o.flags[kind].length)
                res ~= o.flags[kind];
        }
        res ~= list("dflags");
        foreach (v; list("versions"))
            res ~= VERSION[kind] ~ v;
        foreach (v; list("debugVersions"))
            res ~= DEBUG[kind] ~ v;
        foreach (path; list("importPaths") ~ list("cImportPaths"))
            res ~= "-I" ~ withoutSlash(path);
        foreach (path; list("stringImportPaths"))
            res ~= "-J" ~ withoutSlash(path);
        return res ~ files;
    }

    private string[] buildOptions() const {
        const(JSONValue)* options = hasTarget ? "options" in settings : null;
        if (options && options.type == JSONType.array)
            return list("options");
        // older ones, seen with DUB 1.29, write an empty object: what the build type has. The project's own options aren't known
        switch (buildType) {
            case "debug": return ["debugMode", "warnings"];
            case "unittest": return ["debugMode", "unittests", "warnings"];
            case "release":
            case "release-debug": return ["releaseMode", "warnings"];
            default: return ["warnings"];
        }
    }

    private string[] list(string key) const {
        string[] res;
        if (hasTarget)
            if (const(JSONValue)* values = key in settings)
                foreach (ref v; values.array)
                    res ~= v.str;
        return res;
    }
}

/// a backslash at the end would escape the quote after it in a file with parameters
private string withoutSlash(string path) {
    return path.length > 1 && (path[$ - 1] == '/' || path[$ - 1] == '\\') && path[$ - 2] != ':' ? path[0 .. $ - 1] : path;
}

private struct Option {
    /// DUB's name
    string name;
    string[CompilerFlags.max + 1] flags;
}

/// DUB's build options that matter for the errors; the others are about the code that is written
private immutable Option[] OPTIONS = [
    Option("debugMode", ["-debug", "-d-debug", "-fdebug"]),
    Option("releaseMode", ["-release", "-release", "-frelease"]),
    Option("noBoundsCheck", ["-noboundscheck", "-boundscheck=off", "-fno-bounds-check"]),
    Option("unittests", ["-unittest", "-unittest", "-funittest"]),
    Option("ignoreUnknownPragmas", ["-ignore", "-ignore", "-fignore-unknown-pragmas"]),
    Option("warnings", ["-wi", "-wi", "-Wall"]),
    Option("warningsAsErrors", ["-w", "-w", "-Werror"]),
    Option("ignoreDeprecations", ["-d", "-d", "-Wno-deprecated"]),
    Option("deprecationWarnings", ["-dw", "-dw", "-Wdeprecated"]),
    Option("deprecationErrors", ["-de", "-de", "-Werror=deprecated"]),
    Option("betterC", ["-betterC", "-betterC", "-fno-druntime"]),
    Option("lowmem", ["-lowmem", "-lowmem", null]),
];

/// The ones of DUB's additional parameters in the preferences that `dub describe` knows, too. `compiler`: changed if they name one
string[] describeParameters(string params, ref string compiler) {
    import std.algorithm : canFind, startsWith;
    import std.array : split;
    static immutable string[] WITH_VALUE = ["--arch", "-a", "--build", "-b", "--cache", "--compiler", "--config", "-c", "--debug", "-d",
        "--d-version", "--override-config", "--registry", "--skip-registry"];
    static immutable string[] FLAGS = ["--filter-versions", "--nodeps"];
    string[] words = params.split;
    string[] res;
    for (size_t i = 0; i < words.length; i++) {
        string word = words[i];
        if (FLAGS.canFind(word)) {
            res ~= word;
            continue;
        }
        foreach (name; WITH_VALUE) {
            string value;
            if (word == name && i + 1 < words.length) {
                value = words[++i];
                res ~= [word, value];
            } else if (word.startsWith(name ~ "=")) {
                value = word[name.length + 1 .. $];
                res ~= word;
            } else if (name.length == 2 && word.length > 2 && word.startsWith(name)) { // -ax86
                res ~= word;
            } else {
                continue;
            }
            if (name == "--compiler")
                compiler = value;
            break;
        }
    }
    return res;
}

/// the text of a file with the parameters, for a command line that would be too long
string responseFile(const(string)[] arguments, CompilerFlags kind) {
    import std.algorithm : canFind;
    import std.array : replace;
    string res;
    foreach (argument; arguments) {
        string a = argument;
        // GCC and, except on Windows, LLVM: a backslash escapes the next character
        version (Windows)
            immutable bool escape = kind == CompilerFlags.gdc;
        else
            immutable bool escape = kind != CompilerFlags.dmd;
        if (escape)
            a = a.replace("\\", "\\\\");
        a = a.replace("\"", "\\\"");
        res ~= (a.canFind(' ') || a.canFind('\t') || a.canFind('\'') || !a.length ? "\"" ~ a ~ "\"" : a) ~ "\n";
    }
    return res;
}

/// what is checked, and how
struct CheckRequest {
    /// DUB, and its parameters for the project, e.g. of the configuration
    string dub;
    /// ditto
    string[] dubParameters;
    /// the project's folder
    string dir;
    /// the compiler; null: the one that DUB chooses
    string compiler;
    /// null: all of the project
    string[] files;
    bool tests;
}

/// `dub describe`, then the compiler. The output goes to the log
final class ProjectCheck : BackgroundOperationWatcher {
    private CheckRequest _request;
    private OutputPanel _log;
    private dstring _description;
    private ExternalProcess _process;
    /// what DUB prints on stdout
    private ProtectedTextStorage _json;
    /// for the log
    private ProtectedTextStorage _output;
    private bool _compiles;
    private string _responseFile;
    private int _exitCode = int.min;

    /// the number of files that the compiler got
    size_t fileCount;
    /// why the project can't be checked; null if it can
    string error;
    /// called when it's over, also if it was cancelled or didn't start
    void delegate() ended;

    this(AppFrame frame, OutputPanel log, dstring projectName, CheckRequest request) {
        super(frame);
        _log = log;
        _request = request;
        _description = trMsg("BUILD_OP_DESCRIPTION_CHECK", "projectName", projectName);
        _json = new ProtectedTextStorage();
        _output = new ProtectedTextStorage();
    }

    override @property dstring description() { return _description; }

    override @property string icon() { return "folder"; }

    /// of the compiler, or of DUB if that failed; int.min if it was cancelled or couldn't be started
    @property int exitCode() const { return _exitCode; }

    /// kills the program that runs: the IDE closes
    void kill() {
        ended = null;
        if (_process)
            _process.kill();
    }

    override void update() {
        scope(exit) _log.appendText(null, _output.readText());
        if (!_process) {
            if (_cancelRequested) {
                _finished = true;
                return;
            }
            _log.clear();
            if (!start(_request.dub, "describe" ~ _request.dubParameters, _json))
                return;
        }
        if (_cancelRequested)
            _process.kill();
        if (!_process.hasFinished()) {
            super.update();
            return;
        }
        if (_cancelRequested) {
            _finished = true;
            return;
        }
        immutable int result = _process.result;
        if (_compiles || result) {
            _exitCode = result;
            _finished = true;
            _output.writeText(trMsg("MSG_BUILDER_FINISHED", "code", result) ~ "\n"d);
            return;
        }
        if (compile())
            super.update();
    }

    /// false if there is nothing to do: `error`, or it couldn't be started
    private bool compile() {
        string program = _request.compiler;
        string[] arguments;
        try {
            auto description = ProjectDescription(_json.readText().to!string);
            if (!description.hasTarget)
                return fail("DUB doesn't compile this project by itself: it is a source library, or it has no target. Check a project that uses it");
            if (!program)
                program = chosenCompiler(description.compiler);
            if (!program)
                return fail("The compiler that DUB chooses, " ~ description.compiler ~ ", wasn't found. Name one of list_compilers");
            immutable CompilerFlags kind = compilerFlags(program);
            string[] files = _request.files.length ? _request.files : description.sourceFiles(kind);
            if (!files.length)
                return fail("The project has no D files in this configuration");
            fileCount = files.length;
            arguments = description.arguments(kind, files, _request.tests);
            size_t length;
            foreach (a; arguments)
                length += a.length + 3;
            if (length > 30_000) { // Windows has a limit of 32767 characters
                import std.file : tempDir, write;
                import std.path : buildPath;
                import std.uuid : randomUUID;
                string filename = buildPath(tempDir, "dlangide-check-" ~ randomUUID.to!string ~ ".rsp");
                write(filename, responseFile(arguments, kind));
                _responseFile = filename;
                arguments = ["@" ~ filename];
            }
        } catch (Exception e) { // not JSON, or the file can't be written
            Log.e("Cannot check the project: ", e.msg);
            return fail("The project can't be checked: " ~ e.msg);
        }
        _compiles = true;
        return start(program, arguments, _output);
    }

    private bool fail(string text) {
        error = text;
        _output.writeText(text.to!dstring ~ "\n"d);
        _finished = true;
        return false;
    }

    /// `name`: "dmd", "ldc" or "gdc", as DUB says. If the one found isn't of that kind, any of that kind is taken
    private string chosenCompiler(string name) {
        import dlangide.tools.executables : compilerOfDub;
        string chosen = compilerOfDub(findExecutablePath(_request.dub), _request.dir);
        if (chosen.length && (name == "dmd") == (compilerFlags(chosen) == CompilerFlags.dmd)
                && (name == "gdc") == (compilerFlags(chosen) == CompilerFlags.gdc))
            return chosen;
        import std.file : exists;
        import std.path : buildPath, dirName;
        version (Windows)
            enum string EXE = ".exe";
        else
            enum string EXE = "";
        immutable string[] names = name == "ldc" ? ["ldc2", "ldmd2"] : name == "gdc" ? ["gdc", "gdmd"] : [name];
        string dub = findExecutablePath(_request.dub);
        foreach (n; names) {
            if (dub.length) {
                string beside = buildPath(dub.dirName, n ~ EXE);
                if (beside.exists)
                    return beside;
            }
            if (string path = findExecutablePath(n))
                return path;
        }
        return null;
    }

    private bool start(string program, string[] arguments, ProtectedTextStorage stdoutTarget) {
        import std.array : join;
        _process = new ExternalProcess();
        _process.killsChildren = true; // DUB can run commands of the project
        string shown = program ~ " " ~ arguments.join(" ");
        if (shown.length > 1000)
            shown = shown[0 .. toCharacter(shown, 1000)] ~ "...";
        _output.writeText(trMsg("MSG_BUILDER_RUNNING", "dir", _request.dir, "command", shown) ~ "\n"d);
        // the compiler's messages can be on both
        if (_process.run(program, arguments, _request.dir, stdoutTarget, stdoutTarget is _output ? null : _output)
                == ExternalProcessState.Running)
            return true;
        _output.writeText(trMsg("MSG_BUILDER_FAILED") ~ ": "d ~ program.to!dstring ~ "\n"d);
        _finished = true;
        return false;
    }

    private static size_t toCharacter(string text, size_t index) {
        while (index && (text[index] & 0xC0) == 0x80)
            index--;
        return index;
    }

    override void removing() {
        import std.file : remove;
        super.removing();
        if (_responseFile) {
            try
                remove(_responseFile);
            catch (Exception e) // a small file in the folder for temporary files stays
                Log.w("Cannot remove ", _responseFile, ": ", e.msg);
        }
        if (ended)
            ended();
    }
}

unittest {
    import std.algorithm : canFind;
    import std.exception : assertThrown;
    assert(compilerFlags("/usr/bin/ldc2") == CompilerFlags.ldc && compilerFlags(`C:\D\LDMD2.EXE`) == CompilerFlags.dmd);
    assert(compilerFlags("/usr/bin/gdc-13") == CompilerFlags.gdc && compilerFlags("dmd-2.112") == CompilerFlags.dmd);
    assert(compilerFlags("/opt/ldc/bin/dmd") == CompilerFlags.dmd);

    enum string TEXT = `a {command's} output
{
"rootPackage": "app", "compiler": "ldc", "buildType": "debug", "targets": [
    {"rootPackage": "lib", "buildSettings": {"sourceFiles": ["/lib/l.d"]}},
    {"rootPackage": "app", "buildSettings": {"sourceFiles": ["/a/m.d", "/a/c.obj", "/a/c.c"], "dflags": ["-preview=in"],
        "versions": ["Have_app"], "debugVersions": ["x"], "importPaths": ["/a/", "/lib"], "cImportPaths": ["/c"], "stringImportPaths": ["/a/my views/"],
        "options": ["debugMode", "debugInfo", "warningsAsErrors"]}}]}`;
    auto d = ProjectDescription(TEXT);
    assert(d.compiler == "ldc" && d.hasTarget && d.sourceFiles(CompilerFlags.gdc) == ["/a/m.d"]);
    assert(d.sourceFiles(CompilerFlags.ldc) == ["/a/m.d", "/a/c.c"]);
    assert(d.arguments(CompilerFlags.ldc, ["/a/m.d"], false) == ["-o-", "-vcolumns", "-d-debug", "-w", "-preview=in",
        "-d-version=Have_app", "-d-debug=x", "-I/a", "-I/lib", "-I/c", "-J/a/my views", "/a/m.d"]);
    assert(d.arguments(CompilerFlags.dmd, ["b.d"], true) == ["-o-", "-vcolumns", "-debug", "-unittest", "-w", "-preview=in",
        "-version=Have_app", "-debug=x", "-I/a", "-I/lib", "-I/c", "-J/a/my views", "b.d"]);
    assert(d.arguments(CompilerFlags.gdc, null, true).canFind("-funittest"));
    auto library = ProjectDescription(`{"rootPackage": "s", "compiler": "dmd", "buildType": "debug", "targets": []}`);
    assert(!library.hasTarget && !library.sourceFiles(CompilerFlags.dmd).length);
    auto old = ProjectDescription(`{"rootPackage": "s", "compiler": "dmd", "buildType": "release", "targets": [
        {"rootPackage": "s", "buildSettings": {"sourceFiles": ["s.d"], "options": {}}}]}`);
    assert(old.arguments(CompilerFlags.dmd, old.sourceFiles(CompilerFlags.dmd), false) == ["-o-", "-vcolumns", "-release", "-wi", "s.d"]);
    foreach (wrong; ["", "Error", "{}", `{"rootPackage": 1, "compiler": "dmd", "buildType": "debug", "targets": []}`])
        assertThrown!Exception(ProjectDescription(wrong), wrong);

    assert(withoutSlash(`C:\a b\`) == `C:\a b` && withoutSlash("/") == "/" && withoutSlash(`C:\`) == `C:\`);
    assert(responseFile(["-o-", "-J/a/my views"], CompilerFlags.dmd) == "-o-\n\"-J/a/my views\"\n");
    assert(responseFile(["/o'b/a.d"], CompilerFlags.ldc) == "\"/o'b/a.d\"\n");
    string compiler;
    assert(describeParameters("--force -v  --d-version A --override-config=b/c -ax86 --nodeps --parallel", compiler)
        == ["--d-version", "A", "--override-config=b/c", "-ax86", "--nodeps"] && !compiler);
    assert(describeParameters("--compiler=my-ldc2 -c", compiler) == ["--compiler=my-ldc2"] && compiler == "my-ldc2");
}
