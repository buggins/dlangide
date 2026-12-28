/// The tools of the MCP server (#807): what they return
module dlangide.mcp.tools;

import dlangide.ui.errorspanel : BuildIssue, BuildIssueKind, ColumnUnit;
import dlangide.workspace.project;
import dlangide.workspace.workspace;
import std.json;

/// output schema of the tool `workspace_info`
enum string WORKSPACE_INFO_SCHEMA = `{
    "type": "object",
    "properties": {
        "workspace": {"type": "string", "description": "Workspace file; missing if no workspace is open"},
        "buildType": {"type": "string", "enum": ["debug", "release", "unittest"]},
        "startupProject": {"type": "string", "description": "Name of the project that is built and run by default"},
        "projects": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "file": {"type": "string", "description": "dub.json or dub.sdl"},
                "subpackage": {"type": "boolean", "description": "A DUB subpackage; its file can be that of the main package"},
                "configurations": {"type": "array", "items": {"type": "string"}},
                "configuration": {"type": "string", "description": "The selected configuration"},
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
            "required": ["name", "file", "subpackage", "configurations", "configuration", "sourcePaths", "stringImportPaths",
                "dependencies"]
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
    JSONValue res = ["workspace": JSONValue(workspace.filename), "buildType": JSONValue(buildTypeName(workspace.buildConfiguration)),
        "projects": JSONValue(projects)];
    if (workspace.startupProject)
        res["startupProject"] = JSONValue(workspace.startupProject.name8);
    return res;
}

private string buildTypeName(BuildConfiguration type) {
    switch (type) with (BuildConfiguration) {
        case Release:
            return "release";
        case Unittest:
            return "unittest";
        default: // read from a file: can be any number
            return "debug";
    }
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
        "subpackage": JSONValue(project.isSubproject),        "configurations": JSONValue(configurations), "configuration": JSONValue(project.projectConfiguration.name),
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

/// input schema of the tool `build`
enum string BUILD_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "rebuild": {"type": "boolean", "description": "Build again what is up to date, too"}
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

    import std.array : replicate;
    import std.algorithm : startsWith;
    assert(endOfLog("a\nb\n") == "a\nb");
    string cut = endOfLog("x".replicate(3000) ~ "\n" ~ "line\n".replicate(1000));
    assert(cut.length < 6000 && cut.startsWith("line"));
    endOfLog("\u00e4".replicate(5000) ~ "x"); // cut inside a character
}
