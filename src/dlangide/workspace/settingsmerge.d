/// Settings files that several IDEs use at the same time (#850)
module dlangide.workspace.settingsmerge;

import dlangui.core.logger;
import dlangui.core.settings;
import std.stdio : File;

/**
    A settings file that other IDEs can save at the same time: `save()` writes what was changed here, and keeps what another IDE has
    saved in the meantime. That isn't used here before the file is loaded again.
*/
class SharedSettingsFile : SettingsFile {
    /// another IDE's change of the same setting stays, instead of the one saved last
    bool yields;

    /// the settings as they were loaded or last saved: save() writes the differences
    private Setting _saved;
    /// the file of `_saved`; another one is replaced by save()
    private string _savedFilename;
    /// the last load() couldn't read the file, or there was none
    private bool _loadFailed;
    /// the lock of lockFile() is held
    private bool _locked;
    /// a lock wasn't free in time: the next saves, e.g. while the IDE is closed, don't wait again
    private static bool _lockTimedOut;

    this(string filename = null) {
        super(filename);
    }

    override bool load(string filename = null) {
        immutable bool res = super.load(filename);
        _loadFailed = !res;
        setSaved();
        return res;
    }

    override bool save(string filename = null, bool pretty = true) {
        if (filename !is null)
            _filename = filename;
        auto _ = lockFile();
        auto file = new SettingsFile(_filename);
        if (file.loaded && _filename == _savedFilename) {
            string before = file.setting.toJSON();
            mergeChanges(_saved, _setting, file.setting, yields);
            if (file.setting.toJSON() == before) {
                setSaved();
                return true;
            }
        } else { // there is no file, or it can't be read: then save() keeps a copy of it
            file.replaceSetting(_setting.clone());
        }
        if (!file.save(null, pretty))
            return false;
        setSaved();
        updateModificationTime();
        afterSave();
        return true;
    }

    final override void updateDefaults() {
        setDefaults();
        // not changes of the user: if the file is there later, save() must not replace its settings with them
        if (_loadFailed)
            setSaved();
        _loadFailed = false;
    }

    /// in setDefaults(): there is a file, but it couldn't be read
    protected final @property bool unreadable() {
        import std.file : exists;
        return _loadFailed && _filename.exists;
    }

    /// override to add default values if missing
    protected void setDefaults() {
    }

    /// the next save() writes the setting `key` of the object `path` also if it wasn't changed here
    protected final void forgetSaved(string path, string key) {
        if (_saved)
            _saved.objectByPath(path, true).remove(key);
    }

    /// another IDE has changed `key`: save() doesn't write this value, which is the file's, as a change of this IDE
    protected final void takeSaved(string path, string key, bool value) {
        _setting.objectByPath(path, true).setBoolean(key, value);
        if (_saved)
            _saved.objectByPath(path, true).setBoolean(key, value);
    }

    private void setSaved() {
        _saved = _setting.clone();
        _savedFilename = _filename;
    }

    /// the file for lockSettingsFile(): the same one for all files, but not in the folders of projects
    protected string lockName() {
        return temporaryLockName("settings");
    }

    /// keeps other IDEs from saving until the result is destroyed, see lockSettingsFile(); waits for them only once
    protected final auto lockFile() {
        static struct Lock {
            private File _file;
            private SharedSettingsFile _owner;
            @disable this(this);
            ~this() {
                if (_owner)
                    _owner._locked = false;
            }
        }
        if (_locked) // on Posix, closing a second File would unlock the first one
            return Lock();
        bool free;
        File file = lockSettingsFile(lockName, !_lockTimedOut, free);
        _lockTimedOut = !free;
        _locked = true;
        return Lock(file, this);
    }
}

/// Tells other IDEs that the user has the workspace open in this one, until the result is closed or the IDE ends in any way.
/// `first`: false if another one has told so
File lockOpenWorkspace(string workspaceFile, out bool first) {
    import dlangide.tools.realpath : realPath;
    import std.digest.sha : sha1Of, toHexString;
    string path = realPath(workspaceFile);
    // without the file's name, as others can see it
    return lockSettingsFile(temporaryLockName(toHexString(sha1Of(path ? path : workspaceFile)).idup), false, first);
}

private string temporaryLockName(string name) {
    import std.conv : text;
    import std.file : tempDir;
    import std.path : buildPath;
    string user;
    version (Posix) {
        import core.sys.posix.unistd : getuid;
        import std.file : exists;
        // Linux: a folder that other users can't write to; not from the environment, which an agent's program may not pass on
        string runtimeDir = text("/run/user/", getuid());
        if (runtimeDir.exists)
            return buildPath(runtimeDir, text("dlangide-", name));
        user = text(getuid(), "-"); // the folder is the same for all users
    }
    return buildPath(tempDir, text("dlangide-", user, name));
}

/// Puts what was changed from `before` to `now` into `other`, which another IDE may have changed too. Objects are merged item by
/// item, anything else, also an array, is replaced; with `yields` only if the other IDE hasn't changed it
private void mergeChanges(Setting before, Setting now, Setting other, bool yields = false) {
    bool keepsOther(Setting old, Setting theirs) {
        return yields && (old && theirs ? !sameSetting(old, theirs) : old !is theirs);
    }
    foreach (string key, Setting value; now.map) {
        Setting old = before[key];
        if (old && sameSetting(old, value))
            continue;
        Setting theirs = other[key];
        if (!old && theirs && isEmpty(value))
            continue; // reading a missing setting can create it
        if (value.isObject && theirs && theirs.isObject)
            mergeChanges(old && old.isObject ? old : new Setting(), value, theirs, yields);
        else if (!keepsOther(old, theirs))
            other[key] = value.clone();
    }
    foreach (string key, Setting old; before.map)
        if (!now[key] && !keepsOther(old, other[key]))
            other.remove(key);
}

/// Locks `filename` for the IDEs that call this, until the result is closed: a lock on `<filename>.lock`, which stays. `free`:
/// false if another program still has the lock, after two seconds with `wait`. The caller goes on without a lock then, or if it
/// can't be locked: better saved without one than not at all
File lockSettingsFile(string filename, bool wait, out bool free) {
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import std.file : mkdirRecurse;
    import std.path : dirName;
    free = true;
    try {
        mkdirRecurse(filename.dirName);
        File file = File(filename ~ ".lock", "a");
        immutable end = MonoTime.currTime + 2.seconds;
        while (!file.tryLock()) {
            if (!wait || MonoTime.currTime > end) {
                if (wait)
                    Log.w("The settings are locked by another program for a long time: ", filename);
                free = false;
                break;
            }
            Thread.sleep(10.msecs);
        }
        return file;
    } catch (Exception e) { // e.g. a file system without locks
        Log.w("Can't lock the settings: ", e.msg);
        return File.init;
    }
}

private bool isEmpty(Setting value) {
    import std.algorithm.comparison : among;
    import std.array : join, split;
    return value.toJSON().split.join.among("null", `""`, "[]", "{}") != 0;
}

private bool sameSetting(Setting a, Setting b) {
    return a.toJSON() == b.toJSON();
}

unittest {
    static Setting parse(string json) {
        Setting res = new Setting();
        res.parseJSON(json);
        return res;
    }
    static string merged(string before, string now, string other, bool yields = false) {
        Setting res = parse(other);
        mergeChanges(parse(before), parse(now), res, yields);
        return res.toJSON();
    }
    static string json(string text) {
        return parse(text).toJSON();
    }
    // nothing changed here: the other IDE's file stays
    assert(merged(`{"a": 1, "o": {"x": 1}}`, `{"a": 1, "o": {"x": 1}}`, `{"a": 2, "o": {"x": 3, "y": 4}}`)
        == json(`{"a": 2, "o": {"x": 3, "y": 4}}`));
    // different items changed, also in the same object
    assert(merged(`{"o": {"x": 1, "y": 1}}`, `{"o": {"x": 2, "y": 1}}`, `{"o": {"x": 1, "y": 5}}`) == json(`{"o": {"x": 2, "y": 5}}`));
    // the same item: the one saved last
    assert(merged(`{"a": 1}`, `{"a": 2}`, `{"a": 3}`) == json(`{"a": 2}`));
    // new here, new in both, removed here, removed there
    assert(merged(`{}`, `{"n": {"x": 1}}`, `{}`) == json(`{"n": {"x": 1}}`));
    assert(merged(`{}`, `{"n": {"x": 1}}`, `{"n": {"y": 2}}`) == json(`{"n": {"y": 2, "x": 1}}`));
    assert(merged(`{"a": 1, "b": 1}`, `{"b": 1}`, `{"a": 1, "b": 2}`) == json(`{"b": 2}`));
    assert(merged(`{"a": 1, "b": 1}`, `{"a": 1, "b": 1}`, `{"b": 1}`) == json(`{"b": 1}`));
    // an array is one value; another type
    assert(merged(`{"l": [1, 2]}`, `{"l": [3]}`, `{"l": [1, 2, 4]}`) == json(`{"l": [3]}`));
    assert(merged(`{"a": 1}`, `{"a": {"x": 1}}`, `{"a": 1}`) == json(`{"a": {"x": 1}}`));
    // created here by reading it: an empty value isn't a change; a list that was emptied is one
    foreach (empty; [`null`, `""`, `[]`, `{}`])
        assert(merged(`{}`, `{"a": ` ~ empty ~ `}`, `{"a": [1]}`) == json(`{"a": [1]}`));
    assert(merged(`{"a": [1]}`, `{"a": []}`, `{"a": [1]}`) == json(`{"a": []}`));
    // the other IDE's change stays: changed, new, removed there, removed here; what only this one has changed is written
    assert(merged(`{"a": 1, "b": 1}`, `{"a": 2, "b": 2}`, `{"a": 3, "b": 1}`, true) == json(`{"a": 3, "b": 2}`));
    assert(merged(`{}`, `{"l": [1], "n": 1}`, `{"l": [2]}`, true) == json(`{"l": [2], "n": 1}`));
    assert(merged(`{"a": 1}`, `{"a": 2}`, `{}`, true) == json(`{}`));
    assert(merged(`{"a": 1, "b": 1}`, `{}`, `{"a": 2, "b": 1}`, true) == json(`{"a": 2}`));
}

unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    string dir = buildPath(tempDir, "dlangide-shared-" ~ randomUUID.to!string);
    mkdirRecurse(buildPath(dir, "sub"));
    scope(exit) rmdirRecurse(dir);
    string fn = buildPath(dir, "a.settings");
    write(fn, `{"x": 1, "y": 1}`);
    // nothing changed: not written
    auto first = new SharedSettingsFile(fn);
    assert(first.save() && readText(fn) == `{"x": 1, "y": 1}`);
    auto second = new SharedSettingsFile(fn);
    first.setting.setInteger("x", 2);
    assert(first.save());
    second.setting.setInteger("y", 2);
    assert(second.save() && !second._locked);
    auto read = new SettingsFile(fn).setting;
    assert(read.getInteger("x") == 2 && read.getInteger("y") == 2);
    // loaded again: what was saved by another one isn't this one's change
    first.load();
    assert(first.setting.getInteger("y") == 2);
    second.setting.setInteger("y", 3);
    assert(second.save() && first.save() && new SettingsFile(fn).setting.getInteger("y") == 3);
    // another file than the one that was loaded is replaced
    string other = buildPath(dir, "b.settings");
    write(other, `{"z": 1}`);
    assert(second.save(other) && !new SettingsFile(other).setting["z"]);
    auto created = new SharedSettingsFile();
    created.setting.setInteger("n", 1);
    assert(created.save(fn) && !new SettingsFile(fn).setting["x"]);
    assert(!exists(fn ~ ".lock"));
    // several IDEs: tools/mcptest.py, as a process doesn't lock itself out on Posix
    bool free;
    lockOpenWorkspace(fn, free).close();
    assert(free);
}
