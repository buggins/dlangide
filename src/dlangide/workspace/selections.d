/// `dub.selections.json`: the versions, folders and repositories that DUB takes the dependencies from (#844)
module dlangide.workspace.selections;

import dlangide.workspace.project;
import dlangui.core.logger;
import dlangui.core.settings;
import std.json : JSONType, JSONValue, parseJSON;

/// one entry of `dub.selections.json`
struct DependencySelection {
    enum Kind {
        /// a version from the registry, or a branch like `~master`
        release,
        /// a local folder
        path,
        /// a commit of a git repository
        repository,
        /// something else, which is left as it is
        other,
    }
    /// the DUB package, without a subpackage
    string name;
    Kind kind;
    /// the version, the folder as written in the file (relative to the project's), or the commit
    string value;
    /// the address of the repository
    string repository;

    static DependencySelection ofVersion(string name, string ver) {
        return DependencySelection(name, Kind.release, ver);
    }

    /// `path`: see `dependencyPath()`
    static DependencySelection ofPath(string name, string path) {
        return DependencySelection(name, Kind.path, path);
    }

    private static DependencySelection parse(string name, JSONValue json) {
        if (json.type == JSONType.string)
            return ofVersion(name, json.str);
        if (json.type == JSONType.object) {
            string text(string key) {
                auto value = key in json.object;
                return value && value.type == JSONType.string ? value.str : null;
            }
            if (text("path").length)
                return ofPath(name, text("path"));
            if (text("repository").length)
                return DependencySelection(name, Kind.repository, text("version"), text("repository"));
        }
        return DependencySelection(name, Kind.other);
    }

    private string toJson() const
    in { assert(kind != Kind.other); }
    do {
        final switch (kind) {
            case Kind.release:
                return quoted(value);
            case Kind.path:
                return `{"path": ` ~ quoted(value) ~ `}`;
            case Kind.repository:
                return `{"repository": ` ~ quoted(repository) ~ `, "version": ` ~ quoted(value) ~ `}`;
            case Kind.other:
                return null;
        }
    }
}

private string quoted(string text) {
    import std.json : JSONOptions;
    return JSONValue(text).toString(JSONOptions.doNotEscapeSlashes);
}

/**
    The text of a `dub.selections.json`. A change replaces only the entry itself: the other ones, fields the IDE doesn't
    know, the order and the spaces stay as they are.
*/
struct SelectionsText {
    private string _text;

    /// null or an empty text: a file without entries. Throws an exception (`JSONException`) if it isn't a JSON object
    this(string text) {
        import std.json : JSONException;
        import std.string : strip;
        if (!text.strip.length)
            text = "{\n\t\"fileVersion\": 1,\n\t\"versions\": {\n\t}\n}\n";
        JSONValue json = parseJSON(text);
        if (json.type != JSONType.object)
            throw new JSONException("Not a JSON object");
        if (auto versions = "versions" in json.object)
            if (versions.type != JSONType.object)
                throw new JSONException("\"versions\" is not a JSON object");
        _text = text;
    }

    string toString() const {
        return _text;
    }

    /// all entries, in the order of the file
    DependencySelection[] entries() const {
        DependencySelection[] res;
        foreach (ref m; versions().members)
            res ~= DependencySelection.parse(m.key, parseJSON(_text[m.valueStart .. m.valueEnd]));
        return res;
    }

    /// the entry of a package; its `name` is null if there is none
    DependencySelection entry(string name) const {
        foreach (e; entries)
            if (e.name == name)
                return e;
        return DependencySelection.init;
    }

    /// replaces the entry of the package, or adds one at the end
    void set(DependencySelection selection) {
        JsonObject object = versions();
        foreach (ref m; object.members) {
            if (m.key == selection.name) {
                _text = _text[0 .. m.valueStart] ~ selection.toJson() ~ _text[m.valueEnd .. $];
                return;
            }
        }
        if (object.end == 0) { // no "versions"
            add(rootObject(), "versions", "{}", "\t");
            object = versions();
        }
        add(object, selection.name, selection.toJson(), "\t\t");
    }

    /// removes the entry of the package: DUB then selects a version again
    void remove(string name) {
        JsonObject object = versions();
        foreach (i, ref m; object.members) {
            if (m.key != name)
                continue;
            if (i + 1 < object.members.length) { // the next one takes its place
                _text = _text[0 .. m.keyStart] ~ _text[object.members[i + 1].keyStart .. $];
            } else {
                size_t end = m.valueEnd;
                immutable size_t next = skipSpace(end);
                if (_text[next] == ',') // std.json allows one after the last entry
                    end = next + 1;
                _text = _text[0 .. i > 0 ? object.members[i - 1].valueEnd : object.start + 1] ~ _text[end .. $];
            }
            return;
        }
    }

    // adds a member after the last one, written like that one
    private void add(JsonObject object, string key, string value, string indent) {
        import std.algorithm : canFind;
        if (object.members.length) {
            const last = object.members[$ - 1];
            string space = _text[object.members.length > 1 ? last.spaceStart : object.start + 1 .. last.keyStart];
            _text = _text[0 .. last.valueEnd] ~ "," ~ space ~ quoted(key) ~ _text[last.keyEnd .. last.valueStart] ~ value
                ~ _text[last.valueEnd .. $];
            return;
        }
        string lineEnd = _text.canFind("\r\n") ? "\r\n" : "\n";
        _text = _text[0 .. object.start + 1] ~ lineEnd ~ indent ~ quoted(key) ~ ": " ~ value ~ lineEnd ~ indent[1 .. $]
            ~ _text[object.end - 1 .. $];
    }

    // positions of a JSON object in the text; `end` is after its `}`, 0 if there is no such object
    private static struct JsonObject {
        size_t start;
        size_t end;
        Member[] members;
    }

    private static struct Member {
        string key;
        size_t spaceStart; // after the `{` or `,` before it
        size_t keyStart;
        size_t keyEnd;
        size_t valueStart;
        size_t valueEnd;
    }

    private JsonObject rootObject() const {
        return objectAt(skipSpace(0));
    }

    private JsonObject versions() const {
        foreach (ref m; rootObject().members)
            if (m.key == "versions")
                return objectAt(m.valueStart);
        return JsonObject.init;
    }

    // the text is valid JSON: std.json has parsed it

    private JsonObject objectAt(size_t start) const {
        JsonObject res;
        res.start = start;
        size_t pos = start + 1;
        while (true) {
            Member m;
            m.spaceStart = pos;
            m.keyStart = skipSpace(pos);
            if (_text[m.keyStart] == '}') { // also after a comma, which std.json allows
                res.end = m.keyStart + 1;
                return res;
            }
            m.keyEnd = skipString(m.keyStart);
            m.key = parseJSON(_text[m.keyStart .. m.keyEnd]).str;
            m.valueStart = skipSpace(skipSpace(m.keyEnd) + 1);
            m.valueEnd = skipValue(m.valueStart);
            res.members ~= m;
            pos = skipSpace(m.valueEnd);
            if (_text[pos] == ',')
                pos++;
        }
    }

    private size_t skipSpace(size_t pos) const {
        import std.ascii : isWhite;
        while (pos < _text.length && isWhite(_text[pos]))
            pos++;
        return pos;
    }

    private size_t skipString(size_t pos) const {
        for (pos++; _text[pos] != '"'; pos++)
            if (_text[pos] == '\\')
                pos++;
        return pos + 1;
    }

    private size_t skipValue(size_t pos) const {
        import std.ascii : isWhite;
        int depth = 0;
        while (true) {
            immutable char ch = _text[pos];
            if (ch == '"') {
                pos = skipString(pos);
                if (!depth)
                    return pos;
                continue;
            }
            if (!depth && (ch == ',' || ch == '}' || ch == ']' || isWhite(ch)))
                return pos; // after a number, true, false or null
            pos++;
            if (ch == '{' || ch == '[') {
                depth++;
            } else if (ch == '}' || ch == ']') {
                if (!--depth)
                    return pos;
            }
        }
    }
}

/// a change of one dependency
struct SelectionChange {
    DependencySelection selection;
    /// removes the entry of `selection.name`: DUB selects a version
    bool reset;
}

/**
    Changes `dub.selections.json` of a project. After `write()`, DUB has to run in the project's folder with `RESOLVE_PARAMS`: it
    selects versions for the packages that have none yet. Then `finish()` puts the old file back if that didn't work.
*/
class SelectionsUpdate {
    /// the parameters of `dub`
    static immutable string[] RESOLVE_PARAMS = ["upgrade", "--missing-only"];

    private string _dir;
    private string _filename;
    private const(ubyte)[] _oldData;
    private bool _existed;
    private bool _written;
    private bool _undoFailed;
    private SelectionChange[] _changes;
    private string[] _alsoChanged;
    private string[] _removed;

    this(string projectDir) {
        import std.path : buildNormalizedPath;
        _dir = projectDir;
        _filename = buildNormalizedPath(projectDir, "dub.selections.json");
    }

    @property string filename() const {
        return _filename;
    }

    /// the old file couldn't be put back after something failed: it has the changes, or is incomplete
    @property bool undoFailed() const {
        return _undoFailed;
    }

    /// after a successful `finish()`: other packages for which DUB selected another version, e.g. because it didn't find the old one
    @property const(string)[] alsoChanged() const {
        return _alsoChanged;
    }

    /// ditto: the packages that have no entry any more, also after a reset: DUB selects none for an optional package
    @property const(string)[] removed() const {
        return _removed;
    }

    /// writes the changes to the file. If it can't be read or written, returns false and leaves it as it was (`undoFailed`)
    bool write(SelectionChange[] changes) {
        import std.file : exists, read;
        _written = _undoFailed = false;
        try {
            _existed = _filename.exists;
            _oldData = _existed ? cast(const(ubyte)[])read(_filename) : null;
            auto text = SelectionsText(cast(string)_oldData.idup);
            foreach (change; changes) {
                if (change.reset)
                    text.remove(change.selection.name);
                else
                    text.set(change.selection);
            }
            _changes = changes.dup;
            if (!changes.length) { // only `finish()` and `restore()` are needed
                _written = true;
                return true;
            }
            _written = true; // also partly: a link is written in place
            if (writeData(cast(const(ubyte)[])text.toString))
                return true;
            restore();
        } catch (Exception e) { // no access, or not a file of DUB
            Log.e("Cannot change ", _filename, ": ", e.msg);
        }
        _written = false;
        return false;
    }

    /**
        DUB has ended with `exitCode`. If it failed, or didn't take a change, the old file is put back (`undoFailed`) and the result is
        false; `refused` are then the packages whose change it didn't take: DUB replaces a version that doesn't exist, and only prints a
        warning.
    */
    bool finish(int exitCode, out string[] refused) {
        import std.file : readText;
        import std.algorithm : canFind;
        assert(_written);
        _alsoChanged = _removed = null;
        try {
            auto text = SelectionsText(readText(_filename));
            foreach (old; SelectionsText(cast(string)_oldData.idup).entries) {
                DependencySelection now = text.entry(old.name);
                if (!now.name)
                    _removed ~= old.name;
                else if (!_changes.canFind!(c => c.selection.name == old.name) && !isSame(old, now))
                    _alsoChanged ~= old.name;
            }
            foreach (change; _changes)
                if (!change.reset && !isSame(change.selection, text.entry(change.selection.name)))
                    refused ~= change.selection.name;
        } catch (Exception e) {
            Log.e("Cannot read ", _filename, " after DUB has changed it: ", e.msg);
            exitCode = exitCode ? exitCode : 1;
        }
        if (!exitCode && !refused.length)
            return true;
        restore();
        return false;
    }

    /// after a successful `finish()`: writes the old entry of one of the `removed` packages again. If that fails, puts the file back
    /// as it was before `write()` (`undoFailed`) and returns false
    bool putBack(string name) {
        import std.algorithm : filter;
        import std.array : array;
        if (!edit((ref SelectionsText text) { text.set(SelectionsText(cast(string)_oldData.idup).entry(name)); }))
            return false;
        _removed = _removed.filter!(n => n != name).array;
        return true;
    }

    /// ditto: removes the entries of some packages
    bool takeOut(const(string)[] names) {
        if (!edit((ref SelectionsText text) { foreach (name; names) text.remove(name); }))
            return false;
        _removed ~= names;
        return true;
    }

    private bool edit(scope void delegate(ref SelectionsText text) change) {
        import std.file : readText;
        try {
            auto text = SelectionsText(readText(_filename));
            change(text);
            if (writeData(cast(const(ubyte)[])text.toString))
                return true;
        } catch (Exception e) { // no access, or not a file of DUB
            Log.e("Cannot change ", _filename, ": ", e.msg);
        }
        restore();
        return false;
    }

    /// puts the file back as it was before `write()`, e.g. if DUB couldn't be started; false if that failed (`undoFailed`)
    bool restore() {
        import std.file : exists, read, remove;
        if (!_written)
            return true;
        bool ok;
        try {
            if (!_existed) {
                if (_filename.exists)
                    remove(_filename);
                ok = true;
            } else {
                ok = (_filename.exists && cast(const(ubyte)[])read(_filename) == _oldData) || writeData(_oldData);
            }
        } catch (Exception e) { // no access
            Log.e("Cannot put back ", _filename, ": ", e.msg);
        }
        _undoFailed = !ok;
        return ok;
    }

    version (unittest) private bool delegate(const(ubyte)[] data) _testWrite; // instead of writing: false if it fails

    private bool writeData(const(ubyte)[] data) {
        import dlangui.core.files : writeFileSafely;
        import dlangui.core.filewatch : FileState;
        version (unittest)
            if (_testWrite)
                return _testWrite(data);
        FileState state;
        return writeFileSafely(_filename, data, state);
    }

    // DUB can write a path in another way, e.g. relative instead of absolute
    private bool isSame(DependencySelection a, DependencySelection b) {
        import dlangide.tools.realpath : realPath;
        import std.path : buildNormalizedPath;
        if (a.kind != b.kind || a.repository != b.repository)
            return false;
        if (a.kind != DependencySelection.Kind.path)
            return a.value == b.value;
        string dir = startFolder(_dir);
        string pathA = buildNormalizedPath(dir, a.value);
        string pathB = buildNormalizedPath(dir, b.value);
        if (pathA == pathB)
            return true;
        string realA = realPath(pathA);
        return realA && realA == realPath(pathB);
    }
}

/// the project's folder as DUB sees it, which paths are relative to: the current folder of a process has no symbolic links on
/// POSIX. Windows keeps them, and takes `..` from the path as it is written
private string startFolder(string projectDir) {
    import std.path : absolutePath, buildNormalizedPath;
    string dir = buildNormalizedPath(absolutePath(projectDir));
    version (Posix) {
        import dlangide.tools.realpath : realPath;
        if (string real_ = realPath(dir))
            return real_;
    }
    return dir;
}

/// how a local folder is written in `dub.selections.json`: relative to the project's, with `/`; absolute if it is on
/// another drive
string dependencyPath(string projectDir, string folder) {
    import std.path : absolutePath, buildNormalizedPath, relativePath;
    string dir = buildNormalizedPath(absolutePath(projectDir));
    folder = buildNormalizedPath(absolutePath(folder));
    string start = startFolder(projectDir);
    string path = relativePath(folder, dir);
    version (Posix) {
        import dlangide.tools.realpath : realPath;
        string target = realPath(folder);
        // the project was opened through a symbolic link: the same path can lead elsewhere from the real folder
        if (start != dir && realPath(buildNormalizedPath(start, path)) != target)
            path = relativePath(target ? target : folder, start);
    }
    return toForwardSlashSeparator(path);
}

enum DependencyFolderStatus {
    ok,
    /// there is no DUB project that can be read
    noProject,
    /// the DUB project in it has no name, which DUB refuses
    noName,
    /// the DUB project in it is another package: DUB would only say "Unknown dependency"
    otherPackage,
}

/// checks whether the DUB package `name` can be taken from a local folder; `actualName` is the name of the package there
DependencyFolderStatus checkDependencyFolder(string folder, string name, out string actualName) {
    import std.path : absolutePath;
    string filename = DubPackageFinder.findPackageFile(absolutePath(folder));
    if (!filename.length)
        return DependencyFolderStatus.noProject;
    auto file = new SettingsFile(filename);
    if (!file.load() || !file.setting.isObject)
        return DependencyFolderStatus.noProject;
    actualName = file.setting.getString("name");
    if (!actualName.length)
        return DependencyFolderStatus.noName;
    return actualName == name ? DependencyFolderStatus.ok : DependencyFolderStatus.otherPackage;
}

/// a package asks for versions of another one
struct VersionRequirement {
    /// the package that asks
    string from;
    /// as in its `dub.json`, e.g. `~>1.2.0`
    string range;
}

/**
    The versions that a project (in all its configurations) and its dependencies ask for, by DUB package. The dependencies are
    those loaded with `project.loadSelections()`. A dependency given as a path or repository asks for no version.
*/
VersionRequirement[][string] versionRequirements(Project project) {
    import std.algorithm : findSplitBefore;
    import std.string : indexOf;
    import std.utf : toUTF8;
    VersionRequirement[][string] res;
    bool[string] visited;

    static string nameOf(Project p) {
        return p.packageName.toUTF8;
    }
    void delegate(Project p, Project main, bool configurations) visit;
    void addDependencies(Setting settings, Project p, Project main, bool configurations) {
        Setting dependencies = settings.objectByPath("dependencies");
        if (!dependencies || !dependencies.isObject)
            return;
        foreach (string key, Setting value; dependencies) {
            immutable ptrdiff_t colon = key.indexOf(':');
            string base = colon < 0 ? key : key[0 .. colon];
            Project package_;
            if (!base.length || base == nameOf(main).findSplitBefore(":")[0]) { // a subpackage of the same package
                package_ = main;
            } else {
                string range = value.isString ? value.str : value.isObject ? value.getString("version") : null;
                if (range.length && !(value.isObject && (value.getString("path").length || value.getString("repository").length)))
                    res[base] ~= VersionRequirement(nameOf(p), range);
                foreach (dependency; project.dependencies)
                    if (nameOf(dependency) == base)
                        package_ = dependency;
            }
            if (!package_)
                continue;
            if (colon < 0) {
                visit(package_, package_, false);
                continue;
            }
            foreach (sub; package_.subPackages)
                if (nameOf(sub) == nameOf(package_) ~ key[colon .. $])
                    visit(sub, package_, package_ is main && configurations);
        }
    }
    visit = (Project p, Project main, bool configurations) {
        if (nameOf(p) in visited)
            return;
        visited[nameOf(p)] = true;
        Setting settings = p.currentSetting;
        if (!settings.isObject)
            return;
        addDependencies(settings, p, main, configurations);
        // of a dependency, DUB uses only one: which one isn't known here
        Setting configs = configurations ? settings.objectByPath("configurations") : null;
        if (configs && configs.isArray)
            foreach (i; 0 .. cast(int)configs.length)
                if (configs[i] && configs[i].isObject)
                    addDependencies(configs[i], p, main, configurations);
    };
    visit(project, project, true);
    return res;
}

/**
    True if DUB would select the version for a dependency with this range: `~>1.2.0`, `^1.2.0`, `>=1.0.0 <2.0.0`, `1.2.0`,
    `~master` or `*`. Also true for a range or a version that isn't understood: no reason to warn.
*/
bool isInVersionRange(string ver, string range) {
    import std.algorithm : startsWith;
    import std.array : split;
    import std.string : strip;
    range = range.strip;
    if (range == "*" || !range.length)
        return true;
    if ((range.startsWith("~") && !range.startsWith("~>")) || ver.startsWith("~"))
        return ver == range;
    if (!isReleaseVersion(ver))
        return true;
    bool isBetween(string from, string to) { // without pre-releases of `to`
        return !isReleaseVersion(from) || !to.length
            || (compareDependencyVersions(ver, from) >= 0 && compareDependencyVersions(ver, to ~ "-0") < 0);
    }
    if (range.startsWith("~>")) {
        string from = range[2 .. $].strip;
        return isBetween(fullVersion(from), nextVersion(from, false));
    }
    if (range.startsWith("^")) {
        string from = fullVersion(range[1 .. $].strip);
        return isBetween(from, nextVersion(from, true));
    }
    foreach (part; range.split) {
        string op;
        foreach (o; [">=", "<=", "==", ">", "<"]) {
            if (part.startsWith(o)) {
                op = o;
                break;
            }
        }
        string other = part[op.length .. $];
        if (!isReleaseVersion(other))
            return true;
        immutable int c = compareDependencyVersions(ver, other);
        immutable bool ok = op == ">=" ? c >= 0 : op == "<=" ? c <= 0 : op == ">" ? c > 0 : op == "<" ? c < 0 : c == 0;
        if (!ok)
            return false;
    }
    return true;
}

/// a version that can be selected: a release, or a branch like `~master`
bool isSelectableVersion(string ver) {
    import std.algorithm : any, startsWith;
    import std.ascii : isWhite;
    return isReleaseVersion(ver) || (ver.length > 1 && ver.startsWith("~") && ver[1] != '>' && !ver.any!isWhite);
}

/// `1.2.3`, also with a pre-release and build metadata
private bool isReleaseVersion(string ver) {
    import std.regex : ctRegex, matchFirst;
    static immutable pattern = ctRegex!`^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.\-]+)?(\+[0-9A-Za-z.\-]+)?$`;
    return !matchFirst(ver, pattern).empty;
}

/// `1` and `1.2` as `1.0.0` and `1.2.0`
private string fullVersion(string ver) {
    import std.algorithm : count, findSplitBefore;
    import std.string : indexOfAny;
    immutable ptrdiff_t end = ver.indexOfAny("+-");
    string numbers = end < 0 ? ver : ver[0 .. end];
    string rest = ver[numbers.length .. $];
    foreach (i; numbers.count('.') .. 2)
        numbers ~= ".0";
    return numbers ~ rest;
}

/// The first version that `~>ver` (`~>1.2.3`: 1.3.0; `~>1.2`: 2.0.0) or `^ver` (`compatible`; `^1.2.3`: 2.0.0, `^0.2.3`: 0.2.4)
/// excludes; null if `ver` isn't a version
private string nextVersion(string ver, bool compatible) {
    import std.array : join, split;
    import std.conv : ConvException, to;
    import std.string : indexOfAny;
    immutable ptrdiff_t end = ver.indexOfAny("+-");
    string[] numbers = (end < 0 ? ver : ver[0 .. end]).split(".");
    if (!numbers.length || numbers.length > 3)
        return null;
    immutable size_t changed = compatible ? (numbers[0] == "0" ? numbers.length - 1 : 0) : numbers.length == 3 ? 1 : 0;
    try {
        numbers[changed] = to!string(to!ulong(numbers[changed]) + 1);
    } catch (ConvException e) { // not a number: the range isn't understood
        return null;
    }
    numbers.length = changed + 1;
    return fullVersion(numbers.join("."));
}

// entries are read and changed, the rest of the text stays (#844)
unittest {
    import std.exception : assertThrown;
    alias S = DependencySelection;
    enum TEXT = "{\n\t\"fileVersion\": 1,\n\t\"x\": [{\"versions\": {}}, \"}\\\"\"],\n\t\"versions\": {\n\t\t\"a\": \"1.2.3\",\n"
        ~ "\t\t\"b\" : {\"path\":\"../b\"},\n\t\t\"c\": {\"version\": \"0123\", \"repository\": \"git+https://x/c.git\"},\n"
        ~ "\t\t\"d\": 5\n\t},\n\t\"later\": true\n}";
    auto text = SelectionsText(TEXT);
    assert(text.entries == [S("a", S.Kind.release, "1.2.3"), S("b", S.Kind.path, "../b"),
            S("c", S.Kind.repository, "0123", "git+https://x/c.git"), S("d", S.Kind.other)]);
    assert(text.entry("b").value == "../b" && text.entry("e").name is null);
    static string replaced(string from, string to) {
        import std.algorithm : count;
        import std.array : replace;
        assert(TEXT.count(from) == 1, from);
        return TEXT.replace(from, to);
    }
    string set(S selection) {
        auto t = SelectionsText(TEXT);
        t.set(selection);
        assert(t.entry(selection.name) == selection);
        return t.toString;
    }
    assert(set(S.ofVersion("a", "~master")) == replaced(`"1.2.3"`, `"~master"`));
    assert(set(S.ofPath("a", "../a b")) == replaced(`"1.2.3"`, `{"path": "../a b"}`));
    assert(set(S.ofVersion("b", "2.0.0")) == replaced(`{"path":"../b"}`, `"2.0.0"`));
    assert(set(S.ofVersion("d", "1.0.0")) == replaced(`"d": 5`, `"d": "1.0.0"`));
    assert(set(S.ofVersion("e", "1.0.0")) == replaced(`"d": 5`, "\"d\": 5,\n\t\t\"e\": \"1.0.0\""));
    assert(set(S("c", S.Kind.repository, "4567", "r")) == replaced(
            `{"version": "0123", "repository": "git+https://x/c.git"}`, `{"repository": "r", "version": "4567"}`));
    string removed(string name) {
        auto t = SelectionsText(TEXT);
        t.remove(name);
        assert(t.entries.length == (name == "e" ? 4 : 3) && t.entry(name).name is null);
        return t.toString;
    }
    assert(removed("a") == replaced("\"a\": \"1.2.3\",\n\t\t", ""));
    assert(removed("d") == replaced(",\n\t\t\"d\": 5", ""));
    assert(removed("e") == TEXT);
    // the only entry, one line, CRLF, a new file, no "versions"
    static string changed(string before, string removedName, string added) {
        auto t = SelectionsText(before);
        if (removedName)
            t.remove(removedName);
        if (added)
            t.set(S.ofVersion(added, "1.0.0"));
        assert(parseJSON(t.toString).type == JSONType.object);
        return t.toString;
    }
    assert(changed(`{"versions":{"a":"1"}}`, "a", null) == `{"versions":{}}`);
    assert(changed(`{"versions": {"a": "1" , }}`, "a", null) == `{"versions": { }}`);
    assert(changed(`{"versions": {"a": "1", "b": "2",}}`, "b", "c") == `{"versions": {"a": "1","c": "1.0.0"}}`);
    assert(changed(`{"versions":{"a":"1"}}`, null, "b") == `{"versions":{"a":"1","b":"1.0.0"}}`);
    assert(changed(`{"versions": {"a": "1", "b": "2"}}`, null, "c") == `{"versions": {"a": "1", "b": "2", "c": "1.0.0"}}`);
    assert(changed("{\r\n\t\"versions\": {}\r\n}", null, "a") == "{\r\n\t\"versions\": {\r\n\t\t\"a\": \"1.0.0\"\r\n\t}\r\n}");
    assert(changed(null, null, "a") == "{\n\t\"fileVersion\": 1,\n\t\"versions\": {\n\t\t\"a\": \"1.0.0\"\n\t}\n}\n");
    assert(SelectionsText(changed(`{"fileVersion": 1}`, null, "a")).entry("a").value == "1.0.0");
    assert(SelectionsText(changed(`{}`, null, "a")).entry("a").value == "1.0.0");
    assert(!SelectionsText(`{}`).entries.length);
    // not a file of DUB
    foreach (bad; ["[]", `{"versions": []}`, `{"versions": {`, "x"])
        assertThrown(SelectionsText(bad));
}

// the file is put back if DUB fails or doesn't take a change (#844)
unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, readText, removeFile = remove, rmdirRecurse, tempDir, write;
    import std.path : absolutePath, buildNormalizedPath, buildPath;
    import std.process : thisProcessID;
    alias S = DependencySelection;
    string dir = buildPath(tempDir, "dlangide-selections-update-test-" ~ to!string(thisProcessID));
    mkdirRecurse(buildPath(dir, "app"));
    mkdirRecurse(buildPath(dir, "b"));
    scope(exit) rmdirRecurse(dir);
    string file = buildPath(dir, "app", "dub.selections.json");
    enum OLD = `{"versions": {"a": "1.0.0", "b": "1.0.0", "c": "1.0.0"}}`;
    write(file, OLD);
    auto changes = [SelectionChange(S.ofVersion("a", "2.0.0")), SelectionChange(S.ofPath("b", "../b")),
        SelectionChange(S("c"), true)];
    string[] refused;
    // what DUB writes; null: nothing
    bool update(int exitCode, string written) {
        auto u = new SelectionsUpdate(buildPath(dir, "app"));
        assert(u.write(changes));
        assert(readText(file) == `{"versions": {"a": "2.0.0", "b": {"path": "../b"}}}`);
        if (written)
            write(file, written);
        return u.finish(exitCode, refused);
    }
    assert(!update(2, null) && readText(file) == OLD && !refused.length);
    assert(!update(0, `{"versions": {"a": "1.5.0", "b": {"path": "../b"}}}`) && readText(file) == OLD && refused == ["a"]);
    assert(!update(0, `{"versions": {"b": "1.0.0"}}`) && readText(file) == OLD && refused == ["a", "b"]);
    assert(!update(0, `{"versions": {`) && readText(file) == OLD);
    string absolute = toForwardSlashSeparator(buildNormalizedPath(absolutePath(dir), "b"));
    string resolved = `{"versions": {"a": "2.0.0", "b": {"path": "` ~ absolute ~ `"}, "c": "1.0.1"}}`;
    assert(update(0, resolved) && readText(file) == resolved && !refused.length);
    // a package that wasn't changed: its version doesn't exist any more
    write(file, `{"versions": {"a": "1.0.0", "x": "1.0.0", "y": "1.0.0"}}`);
    auto other = new SelectionsUpdate(buildPath(dir, "app"));
    assert(other.write([SelectionChange(S.ofVersion("a", "2.0.0"))]));
    write(file, `{"versions": {"a": "2.0.0", "x": "0.9.0", "y": "1.0.0", "z": "1.0.0"}}`);
    assert(other.finish(0, refused) && other.alsoChanged == ["x"] && !other.removed.length);
    // DUB selects no version for an optional package: one that was reset, and one whose version doesn't exist any more
    write(file, `{"versions": {"a": "1.0.0", "x": "1.0.0", "y": "1.0.0"}}`);
    assert(other.write([SelectionChange(S("a"), true)]));
    write(file, `{"versions": {"y": "1.0.0"}}`);
    assert(other.finish(0, refused) && other.removed == ["a", "x"] && !other.alsoChanged.length);
    assert(other.putBack("x") && other.removed == ["a"]);
    assert(SelectionsText(readText(file)).entries == [S.ofVersion("y", "1.0.0"), S.ofVersion("x", "1.0.0")]);
    assert(other.takeOut(["x"]) && other.removed == ["a", "x"]);
    assert(SelectionsText(readText(file)).entries == [S.ofVersion("y", "1.0.0")]);
    // the disk is full: the old file again
    int writes;
    other._testWrite = delegate(const(ubyte)[] data) {
        write(file, writes++ ? data : data[0 .. 5]);
        return writes > 1;
    };
    assert(!other.putBack("x") && writes == 2 && !other.undoFailed);
    assert(readText(file) == `{"versions": {"a": "1.0.0", "x": "1.0.0", "y": "1.0.0"}}`);
    other._testWrite = null;
    // no changes: the file isn't touched, but is put back if DUB fails
    write(file, `{"versions": {"a": "1.0.0"}}`);
    assert(other.write(null) && readText(file) == `{"versions": {"a": "1.0.0"}}`);
    write(file, `{"versions": {}}`);
    assert(!other.finish(1, refused) && readText(file) == `{"versions": {"a": "1.0.0"}}`);
    // a file that isn't DUB's stays; a new file is removed
    write(file, "x");
    assert(!new SelectionsUpdate(buildPath(dir, "app")).write(changes) && readText(file) == "x");
    removeFile(file);
    auto u = new SelectionsUpdate(buildPath(dir, "app"));
    assert(u.write(changes) && file.exists && !u.finish(1, refused) && !file.exists && !u.undoFailed);
    // writing fails and leaves a part of the text: the old one is put back, if that works
    write(file, OLD);
    bool full;
    u._testWrite = (data) {
        immutable bool ok = !full && data == OLD;
        write(file, ok ? data : data[0 .. 5]);
        return ok;
    };
    assert(!u.write(changes) && readText(file) == OLD && !u.undoFailed);
    full = true;
    assert(!u.write(changes) && u.undoFailed);
    // DUB fails, and the file can't be written any more
    write(file, OLD);
    u._testWrite = null;
    assert(u.write(changes) && !u.undoFailed);
    u._testWrite = (data) => false;
    assert(!u.finish(1, refused) && u.undoFailed);
}

// folders (#844)
unittest {
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-dependency-folder-test-" ~ to!string(thisProcessID));
    scope(exit) rmdirRecurse(dir);
    string folder(string name, string file, string text) {
        mkdirRecurse(buildPath(dir, name));
        if (file)
            write(buildPath(dir, name, file), text);
        return buildPath(dir, name);
    }
    string actual;
    alias check = checkDependencyFolder;
    assert(check(folder("one", "dub.json", `{"name": "lib"}`), "lib", actual) == DependencyFolderStatus.ok);
    assert(check(buildPath(dir, "one"), "other", actual) == DependencyFolderStatus.otherPackage && actual == "lib");
    assert(check(folder("two", "dub.sdl", "name \"lib\"\n"), "lib", actual) == DependencyFolderStatus.ok);
    assert(check(folder("lib", "dub.json", `{}`), "lib", actual) == DependencyFolderStatus.noName);
    assert(check(folder("empty", null, null), "lib", actual) == DependencyFolderStatus.noProject);
    assert(check(folder("broken", "dub.json", `{"name": `), "lib", actual) == DependencyFolderStatus.noProject);
    assert(check(buildPath(dir, "missing"), "lib", actual) == DependencyFolderStatus.noProject);
    assert(dependencyPath(buildPath(dir, "one"), buildPath(dir, "two", "x")) == "../two/x");
    version (Windows) {
        assert(dependencyPath(`C:\a\b`, `D:\lib\x`) == "D:/lib/x");
    } else {
        // a project opened through a link: DUB starts in the real folder
        import std.file : symlink;
        folder("deep/er/app", null, null);
        symlink(buildPath(dir, "deep", "er", "app"), buildPath(dir, "applink"));
        assert(dependencyPath(buildPath(dir, "applink"), buildPath(dir, "one")) == "../../../one");
        assert(dependencyPath(buildPath(dir, "applink"), buildPath(dir, "applink", "sub")) == "sub");
        // the whole tree through a link: as written
        symlink(dir, buildPath(dir, "all"));
        assert(dependencyPath(buildPath(dir, "all", "one"), buildPath(dir, "all", "two")) == "../two");
    }
}

// version ranges, as DUB 1.36 selects them (#844)
unittest {
    void check(string range, string[] inside, string[] outside) {
        foreach (v; inside)
            assert(isInVersionRange(v, range), v ~ " " ~ range);
        foreach (v; outside)
            assert(!isInVersionRange(v, range), v ~ " " ~ range);
    }
    check("~>1.2.3", ["1.2.3", "1.2.10", "1.2.4-beta"], ["1.2.2", "1.3.0", "1.3.0-beta", "1.2.3-rc.1", "~master"]);
    check("~>1.2", ["1.2.0", "1.9.9"], ["1.1.9", "2.0.0", "2.0.0-beta"]);
    check("~>1", ["1.0.0", "1.9.9"], ["0.9.9", "2.0.0"]);
    check("~>1.0.0-beta2", ["1.0.0-beta2", "1.0.0", "1.0.3"], ["1.0.0-beta", "1.1.0"]);
    check("^1.0.1", ["1.0.1", "1.2.3"], ["1.0.0", "2.0.0"]);
    check("^0.2.0", ["0.2.0"], ["0.2.1", "0.3.0"]);
    check("^0.4", ["0.4.0"], ["0.4.1"]);
    check("1.2.3", ["1.2.3"], ["1.2.4", "1.2.2", "~master"]);
    check("==1.2.3", ["1.2.3"], ["1.2.4"]);
    check(">=0.2.0 <0.4.1", ["0.2.0", "0.4.0"], ["0.1.9", "0.4.1"]);
    check(">0.2.0 <=0.4.1", ["0.2.1", "0.4.1"], ["0.2.0", "0.4.2"]);
    check(">=1.0.0", ["1.0.0", "3.0.0"], ["0.9.0"]);
    check("*", ["1.0.0", "~master"], []);
    check("~master", ["~master"], ["1.0.0", "~develop"]);
    foreach (v; ["1.2.3", "1.2.3-beta.1+x", "~master"])
        assert(isSelectableVersion(v), v);
    foreach (v; ["", "1.2", "~", "~>1.2.3", "~a b", "1.2.3 ", "*", "../x"])
        assert(!isSelectableVersion(v), v);
    // not understood: no warning
    check("~>x", ["1.0.0"], []);
    check("=1.0.0", ["2.0.0"], []);
    check("~>1.2.3", ["abc"], []);
}

// what the packages ask for (#844)
unittest {
    import dlangide.workspace.workspace : Workspace, WORKSPACE_EXTENSION;
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    alias R = VersionRequirement;
    string dir = buildPath(tempDir, "dlangide-requirements-test-" ~ to!string(thisProcessID));
    scope(exit) rmdirRecurse(dir);
    string project(string name, string text) {
        mkdirRecurse(buildPath(dir, name, "source"));
        write(buildPath(dir, name, "dub.json"), text);
        return buildPath(dir, name, "dub.json");
    }
    string app = project("app", `{"name": "app", "dependencies": {"lib:part": "~>1.0.0", ":own": "*", "local": {"path": "../local"},
        "opt": {"version": "^2.0.0", "optional": true}},
        "configurations": [{"name": "x", "dependencies": {"extra": ">=1.0.0"}}],
        "subPackages": [{"name": "own", "dependencies": {"extra": "~>1.1", "app": "*"}},
            {"name": "unused", "dependencies": {"nothing": "1.0.0"}}]}`);
    project("lib", `{"name": "lib", "dependencies": {"main": "1.0.0"}, "subPackages": [
        {"name": "part", "dependencies": {"lib:base": "*", "extra": "~>1.2.0"}},
        {"name": "base", "dependencies": {"low": "*", "lib:part": "*"}}]}`);
    project("local", `{"name": "local", "dependencies": {"low": "~>0.1.0"},
        "configurations": [{"name": "y", "dependencies": {"other": "1.0.0"}}]}`);
    write(buildPath(dir, "app", "dub.selections.json"),
        `{"fileVersion": 1, "versions": {"lib": {"path": "../lib"}, "local": {"path": "../local"}, "extra": "1.2.0"}}`);
    auto ws = new Workspace(null, buildPath(dir, "test" ~ WORKSPACE_EXTENSION));
    auto p = new Project(ws, app);
    assert(p.load() && p.dependencies.length == 2);
    auto res = versionRequirements(p);
    assert(res["lib"] == [R("app", "~>1.0.0")]);
    assert(res["opt"] == [R("app", "^2.0.0")]);
    assert(res["low"].length == 2 && res["extra"].length == 3);
    foreach (r; [R("app", ">=1.0.0"), R("app:own", "~>1.1"), R("lib:part", "~>1.2.0")]) {
        import std.algorithm : canFind;
        assert(res["extra"].canFind(r), r.from);
    }
    // not used: the main package of lib, the subpackage `unused`, the configuration of a dependency; a path has no version
    foreach (name; ["main", "nothing", "other", "local", "app", ""])
        assert(name !in res, name);
    // a subpackage: its main package isn't a dependency
    import dlangide.workspace.dependencylist : DependencyList;
    Project own;
    foreach (sub; p.subPackages)
        if (sub.packageName == "app:own")
            own = sub;
    assert(own && "app" !in versionRequirements(own));
    foreach (ref d; DependencyList.of(own).items)
        assert(d.name != "app");
    // the project file was changed since; while it isn't complete, the old text counts
    project("app", `{"name": "app", "dependencies": {"lib": "~>2.0.0"}}`);
    assert(versionRequirements(p)["lib"] == [R("app", "~>2.0.0")] && p.currentDependencyNames == ["lib"]);
    write(buildPath(dir, "app", "dub.selections.json"), `{"fileVersion": 1}`); // no "versions"
    assert(!p.loadSelections() && !p.dependencies.length);
    project("app", `{"name": "app", "depen`);
    assert(versionRequirements(p)["lib"] == [R("app", "~>1.0.0")]);
}
