/// The tools of the MCP server (#807): what they return
module dlangide.mcp.tools;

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
    string[] direct = project.directDependencyNames;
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
