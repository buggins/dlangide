/// The compiler, configuration and build type that the MCP client chooses (#807)
module dlangide.mcp.buildoptions;

import dlangide.workspace.project;
import dlangide.workspace.projectsettings : TOOLCHAINS;
import dlangide.workspace.workspace;
import std.json;

/// what a call asks for; null: as selected in the IDE
struct BuildOptions {
    string compiler;
    string configuration;
    string buildType;

    @property bool empty() const {
        return !compiler && !configuration && !buildType;
    }
}

/// what a build uses
struct BuildChoice {
    /// an id in TOOLCHAINS
    string toolchain;
    ProjectConfiguration configuration;
    BuildConfiguration type;
}

/// the choice for `project`: `options`, and the IDE's selection for the rest. `found`: true if the compiler with this id is
/// installed. Returns what is wrong with the options, null if nothing is
string resolve(BuildOptions options, Project project, BuildConfiguration selectedType, bool delegate(string id) found,
        out BuildChoice choice) {
    choice = BuildChoice(project.settings.toolchain, project.projectConfiguration, selectedType);
    if (options.compiler) {
        if (string error = compilerError(options.compiler, found))
            return error;
        choice.toolchain = options.compiler;
    }
    if (options.configuration) {
        string[] names;
        bool known;
        foreach (config; project.configurations) {
            names ~= config.name;
            if (config.name == options.configuration) {
                choice.configuration = config;
                known = true;
            }
        }
        if (!known)
            return "The project " ~ project.name8 ~ " has no configuration " ~ options.configuration ~ ". " ~ listed("Configurations", names);
    }
    if (options.buildType) {
        ptrdiff_t index = typeIndex(options.buildType);
        if (index < 0)
            return "There is no build type " ~ options.buildType ~ ". " ~ listed("Build types", buildTypeNames);
        choice.type = BUILD_TYPES[index].config;
    }
    return null;
}

/// DUB's names of the build types
@property string[] buildTypeNames() {
    string[] names;
    foreach (ref type; BUILD_TYPES)
        names ~= type.dubName;
    return names;
}

private ptrdiff_t typeIndex(string dubName) {
    foreach (i, ref type; BUILD_TYPES)
        if (type.dubName == dubName)
            return i;
    return -1;
}

private string compilerError(string id, bool delegate(string id) found) {
    bool known;
    string[] names;
    foreach (ref t; TOOLCHAINS) {
        immutable bool installed = found(t.id);
        if (t.id == id) {
            if (installed)
                return null;
            known = true;
        }
        if (installed)
            names ~= t.id;
    }
    return (known ? "The compiler " ~ id ~ " wasn't found. The user can set its path in DlangIDE's preferences. "
        : "There is no compiler " ~ id ~ ". ") ~ listed("Found", names);
}

private string listed(string title, string[] names) {
    import std.array : join;
    return title ~ ": " ~ (names.length ? names.join(", ") : "none");
}

/// reads the options that are in `arguments`; returns what is wrong with them, null if nothing is
string readBuildOptions(JSONValue arguments, out BuildOptions options) {
    static string read(JSONValue arguments, string name, ref string value) {
        if (JSONValue* v = name in arguments) {
            if (v.type != JSONType.string || !v.str.length)
                return name ~ " must be a string that isn't empty";
            value = v.str;
        }
        return null;
    }
    if (string error = read(arguments, "compiler", options.compiler))
        return error;
    if (string error = read(arguments, "configuration", options.configuration))
        return error;
    return read(arguments, "buildType", options.buildType);
}

/// a compiler of the tool `list_compilers`
struct CompilerInfo {
    string id;
    /// as set in the preferences: a name or a path
    string executable;
    /// null if it wasn't found
    string path;
}

/// The result of the tool `list_compilers`; runs the compilers for their versions: not for the UI thread
JSONValue compilerList(const CompilerInfo[] compilers, string selected) {
    JSONValue[] list;
    foreach (ref c; compilers) {
        JSONValue item = ["name": JSONValue(c.id), "found": JSONValue(c.path !is null), "executable": JSONValue(c.executable)];
        if (c.path) {
            item["path"] = JSONValue(c.path);
            if (string text = versionOf(c.path))
                item["version"] = JSONValue(text);
        }
        list ~= item;
    }
    JSONValue res = ["compilers": JSONValue(list)];
    if (selected)
        res["selected"] = JSONValue(selected);
    return res;
}

/// the first line that the compiler prints for `--version`, null if there is none in a few seconds
private string versionOf(string path) {
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import dlangide.builders.extprocess : ExternalProcess, ExternalProcessState, ProtectedTextStorage;
    import std.file : tempDir;
    auto output = new ProtectedTextStorage();
    auto process = new ExternalProcess();
    process.killsChildren = true;
    if (process.run(path, ["--version"], tempDir, output) != ExternalProcessState.Running)
        return null;
    immutable MonoTime end = MonoTime.currTime + 5.seconds;
    while (!process.hasFinished()) {
        if (MonoTime.currTime > end) {
            process.kill();
            return null;
        }
        Thread.sleep(10.msecs);
    }
    return firstLine(output.readText());
}

private string firstLine(dstring text) {
    import std.string : lineSplitter, strip;
    import std.utf : toUTF8;
    foreach (line; text.lineSplitter)
        if (line.strip.length)
            return line.strip.toUTF8;
    return null;
}

unittest {
    import std.algorithm : canFind, endsWith;
    bool found(string id) {
        return id == "default" || id == "ldc";
    }
    assert(compilerError("ldc", &found) is null && compilerError("default", &found) is null);
    assert(compilerError("dmd", &found).canFind("wasn't found") && compilerError("dmd", &found).endsWith("Found: default, ldc"));
    assert(compilerError("tcc", &found).canFind("There is no compiler tcc") && compilerError("tcc", &found).endsWith("Found: default, ldc"));
    assert(typeIndex("release-debug") == 2 && typeIndex("Release") == -1 && buildTypeNames.length == BUILD_TYPES.length);

    BuildOptions options;
    assert(readBuildOptions(parseJSON(`{"project": "x"}`), options) is null && options.empty);
    assert(readBuildOptions(parseJSON(`{"compiler": "gdc", "buildType": "release"}`), options) is null);
    assert(options == BuildOptions("gdc", null, "release") && !options.empty);
    assert(readBuildOptions(parseJSON(`{"configuration": 1}`), options).canFind("configuration"));
    assert(readBuildOptions(parseJSON(`{"buildType": ""}`), options).canFind("buildType"));

    assert(firstLine("\r\n DMD64 D Compiler v2\r\nCopyright\n"d) == "DMD64 D Compiler v2" && firstLine("\n"d) is null);
    JSONValue list = compilerList([CompilerInfo("gdc", "gdc", null)], "default");
    assert(list["selected"].str == "default" && list["compilers"][0]["found"].type == JSONType.false_);
    assert(!("path" in list["compilers"][0]));
}
