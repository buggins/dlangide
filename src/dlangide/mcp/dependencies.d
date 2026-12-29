/// The tools `list_dependencies` and `set_dependency` of the MCP server (#844)
module dlangide.mcp.dependencies;

import dlangide.workspace.dependencylist;
import dlangide.workspace.selections;
import std.json;

private enum string DEPENDENCY_SCHEMA = `{
    "type": "object",
    "properties": {
        "name": {"type": "string"},
        "direct": {"type": "boolean", "description": "Named in the project file, not only in that of another dependency"},
        "version": {"type": "string", "description": "The selected version; with repository: the commit. DUB selects one with the next build if there is no version, path or repository"},
        "path": {"type": "string", "description": "The local folder it is taken from, as in the file"},
        "repository": {"type": "string"},
        "requirements": {"type": "array", "description": "The versions that the packages ask for", "items": {
            "type": "object",
            "properties": {"from": {"type": "string"}, "range": {"type": "string"}},
            "required": ["from", "range"]
        }},
        "fits": {"type": "boolean", "description": "False if the selected version doesn't fit the requirements"},
        "downloadedVersions": {"type": "array", "description": "The newest one first; DUB downloads others", "items": {"type": "string"}}
    },
    "required": ["name", "direct", "requirements", "fits", "downloadedVersions"]
}`;

/// input schema of the tool `list_dependencies`
enum string LIST_DEPENDENCIES_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"}
    },
    "additionalProperties": false
}`;

/// output schema of the tool `list_dependencies`
enum string DEPENDENCIES_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string"},
        "file": {"type": "string", "description": "The project's dub.selections.json; it may not exist yet"},
        "dependencies": {"type": "array", "description": "The direct ones first", "items": ` ~ DEPENDENCY_SCHEMA ~ `}
    },
    "required": ["project", "file", "dependencies"]
}`;

/// input schema of the tool `set_dependency`
enum string SET_DEPENDENCY_INPUT_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string", "description": "Name of the project; the startup project if it is missing"},
        "name": {"type": "string", "description": "A dependency from list_dependencies"},
        "version": {"type": "string", "description": "E.g. 1.2.3 or ~master, not a range"},
        "path": {"type": "string", "description": "A folder with the DUB project of that name; absolute, or relative to the project's folder"},
        "reset": {"type": "boolean", "description": "True: DUB selects the version"},
        "allowOutsideRange": {"type": "boolean", "description": "True: also a version that doesn't fit what the packages ask for"}
    },
    "required": ["name"],
    "additionalProperties": false
}`;

/// output schema of the tool `set_dependency`
enum string SET_DEPENDENCY_SCHEMA = `{
    "type": "object",
    "properties": {
        "project": {"type": "string"},
        "dependency": ` ~ DEPENDENCY_SCHEMA ~ `,
        "alsoChanged": {"type": "array", "items": {"type": "string"},
            "description": "Other packages for which DUB selected another version, e.g. because the old one doesn't exist any more"},
        "withoutVersion": {"type": "array", "items": {"type": "string"},
            "description": "Packages that have no version any more: DUB selects none for an optional package, or one that isn't needed"},
        "notFitting": {"type": "array", "items": {"type": "string"},
            "description": "Packages whose version doesn't fit the requirements since this change"},
        "trackedByGit": {"type": "boolean", "description": "git tracks dub.selections.json: don't commit a local folder by mistake"}
    },
    "required": ["project", "dependency", "alsoChanged", "withoutVersion", "notFitting", "trackedByGit"]
}`;

/// a dependency as in the results of the tools
JSONValue dependencyJson(ref const Dependency d, const(string)[] downloadedVersions) {
    JSONValue[] requirements;
    foreach (ref r; d.requirements)
        requirements ~= JSONValue(["from": r.from, "range": r.range]);
    JSONValue res = ["name": JSONValue(d.name), "direct": JSONValue(d.direct), "requirements": JSONValue(requirements),
        "fits": JSONValue(!d.unmet.length), "downloadedVersions": JSONValue(downloadedVersions)];
    if (!d.saved.name)
        return res;
    final switch (d.saved.kind) {
        case DependencySelection.Kind.release:
            res["version"] = JSONValue(d.saved.value);
            break;
        case DependencySelection.Kind.path:
            res["path"] = JSONValue(d.saved.value);
            break;
        case DependencySelection.Kind.repository:
            res["repository"] = JSONValue(d.saved.repository);
            res["version"] = JSONValue(d.saved.value);
            break;
        case DependencySelection.Kind.other:
            break;
    }
    return res;
}

/// what the agent wants to change
struct DependencyArguments {
    string name;
    /// one of these three
    string version_;
    /// ditto
    string path;
    /// ditto
    bool reset;
    bool allowOutsideRange;
}

/// reads the arguments of `set_dependency`; returns what is wrong, null if nothing is
string readDependencyArguments(JSONValue arguments, out DependencyArguments res) {
    string error;
    string text(string key) {
        JSONValue* v = key in arguments;
        if (!v)
            return null;
        if (v.type != JSONType.string || !v.str.length)
            error = key ~ " must be a string that isn't empty";
        return v.type == JSONType.string ? v.str : null;
    }
    bool flag(string key) {
        JSONValue* v = key in arguments;
        if (v && v.type != JSONType.true_ && v.type != JSONType.false_)
            error = key ~ " must be true or false";
        return v && v.type == JSONType.true_;
    }
    res.name = text("name");
    res.version_ = text("version");
    res.path = text("path");
    res.reset = flag("reset");
    res.allowOutsideRange = flag("allowOutsideRange");
    if (error)
        return error;
    if (!res.name)
        return "name is missing: the name of the dependency";
    if ((res.version_ ? 1 : 0) + (res.path ? 1 : 0) + (res.reset ? 1 : 0) != 1)
        return "Give one of version, path and reset: true";
    if (res.version_ && !isSelectableVersion(res.version_))
        return res.version_ ~ " isn't a version. Examples: 1.2.3 or ~master, but not a range like ~>1.2.0";
    return null;
}

/// changes the list as the agent wants it; returns why that isn't possible, null if it is
string changeDependency(DependencyList list, string projectDir, DependencyArguments args) {
    import std.path : absolutePath, buildNormalizedPath;
    ptrdiff_t index = -1;
    string names;
    foreach (i, ref d; list.items) {
        names ~= (names.length ? ", " : "") ~ d.name;
        if (d.name == args.name)
            index = i;
    }
    if (index < 0)
        return "The project has no dependency " ~ args.name ~ ". " ~ (names.length ? "Dependencies: " ~ names : "It has none")
            ~ ". A new one has to be added to the project file first";
    if (args.reset) {
        list.reset(index);
        return null;
    }
    if (args.version_) {
        const unmet = list.items[index].unmet(args.version_);
        if (unmet.length && !args.allowOutsideRange) {
            string text = args.name ~ " " ~ args.version_ ~ " doesn't fit what the packages ask for: ";
            foreach (i, ref r; unmet)
                text ~= (i ? ", " : "") ~ r.range ~ " (" ~ r.from ~ ")";
            return text ~ ". Nothing was changed. If the user wants it anyway, use allowOutsideRange";
        }
        list.set(index, DependencySelection.ofVersion(args.name, args.version_));
        return null;
    }
    string folder = buildNormalizedPath(absolutePath(args.path, absolutePath(projectDir)));
    string actual;
    final switch (checkDependencyFolder(folder, args.name, actual)) {
        case DependencyFolderStatus.ok:
            break;
        case DependencyFolderStatus.noProject:
            return "There is no DUB project in " ~ folder;
        case DependencyFolderStatus.noName:
            return "The DUB project in " ~ folder ~ " has no name. DUB needs one";
        case DependencyFolderStatus.otherPackage:
            return "The DUB project in " ~ folder ~ " is " ~ actual ~ ", not " ~ args.name;
    }
    list.set(index, DependencySelection.ofPath(args.name, dependencyPath(projectDir, folder)));
    return null;
}

/// why the change failed, for the agent; `log`: the end of DUB's output
string changeFailedText(ref const DependenciesChange change, string log) {
    import std.array : join;
    enum string UNCHANGED = " The dependencies weren't changed.";
    final switch (change.state) {
        case DependenciesChange.State.done:
            return null;
        case DependenciesChange.State.busy:
            return "A build or another task runs in DlangIDE. Try again when it has ended." ~ UNCHANGED;
        case DependenciesChange.State.notWritten:
            return change.filename ~ " can't be written." ~ UNCHANGED;
        case DependenciesChange.State.undoFailed:
            return "The change failed, and the old text of " ~ change.filename ~ " couldn't be put back: check the file";
        case DependenciesChange.State.refused:
            return "DUB didn't accept the change of " ~ change.refused.join(", ") ~ ". Does the version exist?" ~ UNCHANGED
                ~ " DUB's messages:\n" ~ log;
        case DependenciesChange.State.failed:
            return "DUB couldn't select the dependencies." ~ UNCHANGED ~ " DUB's messages:\n" ~ log;
        case DependenciesChange.State.cancelled:
            return "The change was cancelled in DlangIDE." ~ UNCHANGED;
        case DependenciesChange.State.otherWorkspace:
            return "Another workspace was opened in DlangIDE meanwhile: look at " ~ change.filename ~ " for the result";
    }
}

unittest {
    alias S = DependencySelection;
    alias R = VersionRequirement;
    foreach (schema; [LIST_DEPENDENCIES_INPUT_SCHEMA, DEPENDENCIES_SCHEMA, SET_DEPENDENCY_INPUT_SCHEMA, SET_DEPENDENCY_SCHEMA])
        assert(parseJSON(schema)["type"].str == "object");
    DependencyArguments args;
    foreach (wrong; [`{}`, `{"version": "1.0.0"}`, `{"name": "a"}`, `{"name": "", "reset": true}`, `{"name": 1, "reset": true}`,
            `{"name": "a", "version": "~>1.0.0"}`, `{"name": "a", "version": "1.0.0", "path": "x"}`, `{"name": "a", "reset": false}`,
            `{"name": "a", "version": ""}`, `{"name": "a", "reset": 1}`, `{"name": "a", "path": "x", "reset": true}`,
            `{"name": "a", "version": "1.0.0", "allowOutsideRange": "yes"}`])
        assert(readDependencyArguments(parseJSON(wrong), args).length, wrong);
    assert(!readDependencyArguments(parseJSON(`{"name": "a", "version": "~master"}`), args) && args.version_ == "~master");
    assert(!readDependencyArguments(parseJSON(`{"name": "a", "path": "../a", "reset": false}`), args) && args.path == "../a");

    auto newList() {
        return new DependencyList([S.ofVersion("a", "1.0.0"), S.ofPath("b", "../b"), S("c", S.Kind.repository, "abc", "git+https://x/c.git")],
            ["a": [R("app", "~>1.0.0")], "new": [R("a", "*")]], ["a"]);
    }
    auto list = newList();
    assert(dependencyJson(list.items[0], ["1.0.1"]) == parseJSON(`{"name": "a", "direct": true, "version": "1.0.0", "fits": true,
        "requirements": [{"from": "app", "range": "~>1.0.0"}], "downloadedVersions": ["1.0.1"]}`));
    assert(dependencyJson(list.items[1], null)["path"].str == "../b");
    assert(dependencyJson(list.items[2], null)["repository"].str == "git+https://x/c.git");
    assert("version" !in dependencyJson(list.items[3], null));

    assert(changeDependency(list, ".", DependencyArguments("nothing", "1.0.0")).length);
    assert(changeDependency(list, ".", DependencyArguments("a", "1.1.0")).length && !list.changes.length);
    assert(changeDependency(list, ".", DependencyArguments("a", null, "/no such folder")).length && !list.changes.length);
    assert(!changeDependency(list, ".", DependencyArguments("a", "1.1.0", null, false, true)));
    assert(list.changes == [SelectionChange(S.ofVersion("a", "1.1.0"))]);
    list = newList();
    assert(!changeDependency(list, ".", DependencyArguments("b", null, null, true)));
    assert(list.changes == [SelectionChange(S("b"), true)]);
}
