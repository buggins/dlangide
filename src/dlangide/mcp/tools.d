/// The tools of the MCP server (#807): what they return
module dlangide.mcp.tools;

import dlangide.mcp.buildoptions : buildTypeNames;
import dlangide.ui.errorspanel : BuildIssue, BuildIssueKind, ColumnUnit;
import dlangide.workspace.project;
import dlangide.workspace.workspace;
import std.json;

/// output schema of the tool `workspace_info`
enum string WORKSPACE_INFO_SCHEMA = `{
    "type": "object",
    "properties": {
        "workspace": {"type": "string", "description": "Workspace file; missing if no workspace is open"},
        "buildType": {"type": "string", "enum": ["debug", "release", "release-debug", "unittest", "profile", "profile-gc"]},
        "buildTypes": {"type": "array", "description": "All build types", "items": {"type": "string"}},
        "startupProject": {"type": "string", "description": "Name of the project that is built and run by default"},
        "projects": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "file": {"type": "string", "description": "dub.json or dub.sdl"},
                "subpackage": {"type": "boolean", "description": "A DUB subpackage; its file can be that of the main package"},
                "configurations": {"type": "array", "items": {"type": "string"}},
                "configuration": {"type": "string", "description": "The selected configuration"},
                "compiler": {"type": "string", "description": "The selected compiler, as in list_compilers; default: DUB chooses"},
                "sourcePaths": {"type": "array", "items": {"type": "string"}},
                "stringImportPaths": {"type": "array", "items": {"type": "string"}},
                "dependencies": {"type": "array", "description": "Direct and indirect ones", "items": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string"},
                        "version": {"type": "string"},
                        "direct": {"type": "boolean"},
                        "sourcePaths": {"type": "array", "items": {"type": "string"}}
                    },
                    "required": ["name", "direct", "sourcePaths"]
                }}
            },
            "required": ["name", "file", "subpackage", "configurations", "configuration", "compiler", "sourcePaths",
                "stringImportPaths", "dependencies"]
        }}
    },
    "required": ["projects"]
}`;

/// the result of the tool `workspace_info`; `workspace` can be null
JSONValue workspaceInfo(Workspace workspace) {
    if (!workspace)
        return JSONValue(["projects": JSONValue((JSONValue[]).init)]);
    JSONValue[] projects;
    foreach (project; workspace.projects)
        if (!project.isDependency) // DUB packages are in this list too
            projects ~= projectInfo(project);
    JSONValue res = ["workspace": JSONValue(workspace.filename), "buildType": JSONValue(buildType(workspace.buildConfiguration).dubName),
        "buildTypes": JSONValue(buildTypeNames), "projects": JSONValue(projects)];
    if (workspace.startupProject)
        res["startupProject"] = JSONValue(workspace.startupProject.name8);
    return res;
}

private JSONValue projectInfo(Project project) {
    import std.algorithm : canFind;
    string[] configurations;
    foreach (config; project.configurations)
        configurations ~= config.name;
    string[] direct = project.directDependencyNames ~ project.configurationDependencyNames;
    JSONValue[] dependencies;
    foreach (dependency; project.dependencies) {
        JSONValue d = ["name": JSONValue(toName(dependency)), "sourcePaths": JSONValue(dependency.sourcePaths),
            "direct": JSONValue(direct.canFind(packageOf(toName(dependency))))];
        if (dependency.dependencyVersion.length)
            d["version"] = JSONValue(dependency.dependencyVersion);
        dependencies ~= d;
    }
    return JSONValue(["name": JSONValue(project.name8), "file": JSONValue(project.packageFile),
        "subpackage": JSONValue(project.isSubproject), "compiler": JSONValue(project.settings.toolchain),
        "configurations": JSONValue(configurations), "configuration": JSONValue(project.projectConfiguration.name),
        "sourcePaths": JSONValue(project.sourcePaths), "stringImportPaths": JSONValue(project.stringImportPaths),
        "dependencies": JSONValue(dependencies)]);
}

private string toName(Project dependency) {
    import std.utf : toUTF8;
    return dependency.packageName.toUTF8;
}

/// `base:sub` -> `base`, as in `Project.directDependencyNames`
private string packageOf(string name) {
    import std.string : indexOf;
    ptrdiff_t colon = name.indexOf(':');
    return colon > 0 ? name[0 .. colon] : name;
}

private enum string COMPILER_OPTION = `
        "compiler": {"type": "string", "enum": ["default", "dmd", "ldc", "ldmd", "gdc"],
            "description": "See list_compilers; default: DUB chooses. The selected one if it is missing"}`;

private enum string OTHER_OPTIONS = `
        "configuration": {"type": "string", "description": "A configuration of the project; the selected one if it is missing"},
        "buildType": {"type": "string", "enum": ["debug", "release", "release-debug", "unittest", "profile", "profile-gc"],
            "description": "The selected one if it is missing"}`;

/// the properties compiler, configuration and buildType of input schemas
enum string BUILD_OPTION_PROPERTIES = COMPILER_OPTION ~ `,` ~ OTHER_OPTIONS;

/// input schema of the tool `set_build_options`
enum string BUILD_OPTIONS_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},`
    ~ COMPILER_OPTION ~ `,`
    ~ OTHER_OPTIONS ~ `
    },
    "additionalProperties": false
}`;

/// output schema of the tool `set_build_options`
enum string BUILD_OPTIONS_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string"},
        "compiler": {"type": "string"},
        "configuration": {"type": "string"},
        "buildType": {"type": "string", "description": "For all projects"}
    },
    "required": ["project", "compiler", "configuration", "buildType"]
}`;

unittest {
    // the schemas name what the IDE has
    import dlangide.workspace.projectsettings : TOOLCHAINS;
    JSONValue properties = parseJSON(BUILD_INPUT_SCHEMA)["properties"];
    string[] ids;
    foreach (ref t; TOOLCHAINS)
        ids ~= t.id;
    assert(properties["compiler"]["enum"] == JSONValue(ids));
    assert(properties["buildType"]["enum"] == JSONValue(buildTypeNames));
    assert(parseJSON(WORKSPACE_INFO_SCHEMA)["properties"]["buildType"]["enum"] == JSONValue(buildTypeNames));
    foreach (schema; [BUILD_OPTIONS_INPUT_SCHEMA, BUILD_OPTIONS_SCHEMA, COMPILERS_SCHEMA, TEST_INPUT_SCHEMA, CHECK_INPUT_SCHEMA, CHECK_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");
}

/// output schema of the tool `list_compilers`
enum string COMPILERS_SCHEMA = `{
    "type": "object",
    "properties": {
        "selected": {"type": "string", "description": "The compiler of the startup project; default: DUB chooses. Missing without one"},
        "compilers": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "For the parameter compiler of other tools"},
                "found": {"type": "boolean"},
                "executable": {"type": "string", "description": "As set in DlangIDE"},
                "path": {"type": "string", "description": "Missing if it wasn't found"},
                "version": {"type": "string", "description": "The first line of its --version"}
            },
            "required": ["name", "found", "executable"]
        }}
    },
    "required": ["compilers"]
}`;

/// input schema of the tool `build`
enum string BUILD_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "rebuild": {"type": "boolean", "description": "Build again what is up to date, too"},`
    ~ COMPILER_OPTION ~ `,`
    ~ OTHER_OPTIONS ~ `
    },
    "additionalProperties": false
}`;

/// input schema of the tool `check`
enum string CHECK_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "files": {"type": "array", "items": {"type": "string"}, "minItems": 1,
            "description": "Only these D files; absolute, or relative to the project's folder. All of the project if it is missing"},
        "tests": {"type": "boolean", "description": "True: also the code of the unit tests; with the configuration unittest if the project has it and none is given"},`
    ~ COMPILER_OPTION ~ `,`
    ~ OTHER_OPTIONS ~ `
    },
    "additionalProperties": false
}`;

private enum string ISSUE_PROPERTIES = `
        "project": {"type": "string"},
        "errors": {"type": "integer"},
        "warnings": {"type": "integer"},
        "deprecations": {"type": "integer"},
        "messages": {"type": "array", "description": "Errors first; at most 200", "items": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "enum": ["error", "warning", "deprecation"]},
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "column": {"type": "integer", "description": "From 1, as the compiler gives it; missing if it isn't known"},
                "message": {"type": "string"}
            },
            "required": ["kind", "file", "line", "message"]
        }}`;

/// output schema of the tool `build`
enum string BUILD_SCHEMA = `{
    "type": "object",
    "properties": {
        "success": {"type": "boolean"},
        "log": {"type": "string",
            "description": "The end of the build log, if the build failed without an error at a place in a file, e.g. in the linker"},`
    ~ ISSUE_PROPERTIES ~ `
    },
    "required": ["success", "project", "errors", "warnings", "deprecations", "messages"]
}`;

/// output schema of the tool `check`
enum string CHECK_SCHEMA = `{
    "type": "object",
    "properties": {
        "success": {"type": "boolean"},
        "files": {"type": "integer", "description": "How many files were checked"},
        "log": {"type": "string", "description": "The end of the log, if it failed without an error at a place in a file"},`
    ~ ISSUE_PROPERTIES ~ `
    },
    "required": ["success", "files", "project", "errors", "warnings", "deprecations", "messages"]
}`;

/// the longest `timeout` of the tool `run_tests`, as in its schema
enum MAX_TEST_SECONDS = 3600;

/// input schema of the tool `run_tests`
enum string TEST_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "timeout": {"type": "integer", "minimum": 1, "maximum": 3600,
            "description": "Seconds after which the tests are stopped, with their build; 600 if it is missing"},`
    ~ COMPILER_OPTION ~ `
    },
    "additionalProperties": false
}`;

/// output schema of the tool `run_tests`
enum string TEST_SCHEMA = `{
    "type": "object",
    "properties": {
        "success": {"type": "boolean"},
        "started": {"type": "boolean", "description": "False if the tests couldn't be built: see messages and log"},
        "passedModules": {"type": "integer", "description": "Modules whose tests passed; missing if it isn't known"},
        "failedModules": {"type": "integer"},
        "failures": {"type": "array", "description": "At most 200", "items": {
            "type": "object",
            "properties": {
                "type": {"type": "string", "description": "The exception or error"},
                "file": {"type": "string"},
                "line": {"type": "integer", "description": "From 1"},
                "message": {"type": "string"}
            },
            "required": ["type", "file", "line", "message"]
        }},
        "log": {"type": "string", "description": "The end of the log with the output of the tests, if they failed"},`
    ~ ISSUE_PROPERTIES ~ `
    },
    "required": ["success", "started", "project", "failures", "errors", "warnings", "deprecations", "messages"]
}`;

/// the result of `dub test` in the folder `dir`; the first line of `log` is the IDE's own, with the command; `issues`: the compiler messages in the log
JSONValue testResult(string project, string dir, bool success, string log, BuildIssue[] issues) {
    import dlangide.builders.testresults : parseTestResults, TestResults;
    import dlangide.mcp.server : validText;
    import std.file : exists;
    import std.path : absolutePath, buildNormalizedPath;
    import std.string : indexOf;
    TestResults results = parseTestResults(log[log.indexOf('\n') + 1 .. $]);
    results.started |= success; // also with another test runner, which prints nothing known
    // once the tests run, such lines are their output
    JSONValue res = buildResult(project, success, results.started ? null : issues);
    res["started"] = JSONValue(results.started);
    if (results.passedModules >= 0) {
        res["passedModules"] = JSONValue(results.passedModules);
        res["failedModules"] = JSONValue(results.failedModules);
    }
    JSONValue[] failures;
    if (!success) { // else they are output too
        foreach (f; results.failures) {
            if (failures.length >= MAX_MESSAGES)
                break;
            string file = buildNormalizedPath(absolutePath(f.file, absolutePath(dir)));
            failures ~= JSONValue(["type": JSONValue(validText(f.type)), "file": JSONValue(validText(exists(file) ? file : f.file)),
                "line": JSONValue(f.line), "message": JSONValue(validText(f.message))]);
        }
        res["log"] = JSONValue(endOfLog(log));
    }
    res["failures"] = JSONValue(failures);
    return res;
}

/// output schema of the tool `get_errors`
enum string LAST_BUILD_SCHEMA = `{
    "type": "object",
    "properties": {
        "building": {"type": "boolean", "description": "A build runs now; if there is no result, ask again later"},
        "success": {"type": "boolean", "description": "Result of the last build; missing if there is none"},`
    ~ ISSUE_PROPERTIES ~ `
    },
    "required": ["building"]
}`;

/// the most messages in a result: a large project can have thousands of deprecations
private enum MAX_MESSAGES = 200;

/// the result of a build of `project`
JSONValue buildResult(string project, bool success, BuildIssue[] issues) {
    long[BuildIssueKind.max + 1] counts;
    JSONValue[] messages;
    foreach (kind; [BuildIssueKind.error, BuildIssueKind.warning, BuildIssueKind.deprecation]) {
        foreach (issue; issues) {
            if (issue.kind != kind)
                continue;
            counts[kind]++;
            if (messages.length < MAX_MESSAGES)
                messages ~= issueJson(issue);
        }
    }
    return JSONValue(["project": JSONValue(project), "success": JSONValue(success), "messages": JSONValue(messages),
        "errors": JSONValue(counts[BuildIssueKind.error]), "warnings": JSONValue(counts[BuildIssueKind.warning]),
        "deprecations": JSONValue(counts[BuildIssueKind.deprecation])]);
}

private JSONValue issueJson(BuildIssue issue) {
    import std.utf : toUTF8;
    string kind;
    final switch (issue.kind) {
        case BuildIssueKind.error:
            kind = "error";
            break;
        case BuildIssueKind.warning:
            kind = "warning";
            break;
        case BuildIssueKind.deprecation:
            kind = "deprecation";
            break;
    }
    JSONValue res = ["kind": JSONValue(kind), "file": JSONValue(issue.filename), "line": JSONValue(issue.line + 1),
        "message": JSONValue(issue.message.toUTF8)];
    if (issue.columnUnit != ColumnUnit.none)
        res["column"] = JSONValue(issue.column + 1);
    return res;
}

/// the end of a build log, whole lines
string endOfLog(string log) {
    import std.string : indexOf, strip;
    enum size_t MAX = 6000;
    if (log.length > MAX) {
        log = log[$ - MAX .. $];
        ptrdiff_t lineEnd = log.indexOf('\n');
        log = log[lineEnd + 1 .. $]; // without one: starts maybe inside a character, which is replaced
    }
    import dlangide.mcp.server : validText;
    return validText(log).strip;
}

unittest {
    BuildIssue[] issues = [new BuildIssue("/a.d", 0, 0, BuildIssueKind.deprecation, "old"d),
        new BuildIssue("/b.d", 4, 2, BuildIssueKind.error, "bad"d)];
    issues[1].columnUnit = ColumnUnit.utf8;
    JSONValue r = buildResult("app", false, issues);
    assert(r["errors"].integer == 1 && r["warnings"].integer == 0 && r["deprecations"].integer == 1);
    assert(r["messages"][0]["kind"].str == "error"); // first
    assert(r["messages"][0]["line"].integer == 5 && r["messages"][0]["column"].integer == 3);
    assert(r["messages"][1]["line"].integer == 1 && !("column" in r["messages"][1]));
    foreach (i; 0 .. 500)
        issues ~= new BuildIssue("/a.d", i, 0, BuildIssueKind.warning, "w"d);
    r = buildResult("app", true, issues);
    assert(r["messages"].array.length == MAX_MESSAGES && r["warnings"].integer == 500);
    assert(parseJSON(BUILD_SCHEMA)["type"].str == "object" && parseJSON(LAST_BUILD_SCHEMA)["type"].str == "object");
    parseJSON(BUILD_INPUT_SCHEMA);

    parseJSON(TEST_INPUT_SCHEMA);
    assert(parseJSON(TEST_SCHEMA)["type"].str == "object");
    r = testResult("app", "/work", false, "Running (in x): dub test\nRunning t\na.E@no.d(3): bad\n1/1 modules FAILED unittests\n", issues[0 .. 2]);
    assert(r["started"].type == JSONType.true_ && r["errors"].integer == 0 && r["failedModules"].integer == 1);
    assert(r["failures"][0]["line"].integer == 3 && r["failures"][0]["message"].str == "bad" && "log" in r);
    r = testResult("app", "/work", false, "Running (in x): dub test\nb.d(5,3): Error: bad\n", issues[0 .. 2]);
    assert(r["started"].type == JSONType.false_ && r["errors"].integer == 1 && !("passedModules" in r));
    r = testResult("app", "/work", true, "Running (in x): dub test\nRunning t\na.E@no.d(3): caught\n1 modules passed unittests\n", null);
    assert(!r["failures"].array.length && r["passedModules"].integer == 1 && !("log" in r));

    import std.array : replicate;
    import std.algorithm : startsWith;
    assert(endOfLog("a\nb\n") == "a\nb");
    string cut = endOfLog("x".replicate(3000) ~ "\n" ~ "line\n".replicate(1000));
    assert(cut.length < 6000 && cut.startsWith("line"));
    endOfLog("\u00e4".replicate(5000) ~ "x"); // cut inside a character
}
