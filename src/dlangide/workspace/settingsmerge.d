/// Settings files that several IDEs use at the same time (#850)
module dlangide.workspace.settingsmerge;

import dlangui.core.logger;
import dlangui.core.settings;
import std.stdio : File;

/// Puts what was changed from `before` to `now` into `other`, which another IDE may have changed too. Objects are merged item by
/// item, anything else, also an array, is replaced
void mergeChanges(Setting before, Setting now, Setting other) {
    foreach (string key, Setting value; now.map) {
        Setting old = before[key];
        if (old && sameSetting(old, value))
            continue;
        Setting theirs = other[key];
        if (value.isObject && theirs && theirs.isObject)
            mergeChanges(old && old.isObject ? old : new Setting(), value, theirs);
        else
            other[key] = value.clone();
    }
    foreach (string key, Setting value; before.map)
        if (!now[key])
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

private bool sameSetting(Setting a, Setting b) {
    return a.toJSON() == b.toJSON();
}

unittest {
    static Setting parse(string json) {
        Setting res = new Setting();
        res.parseJSON(json);
        return res;
    }
    static string merged(string before, string now, string other) {
        Setting res = parse(other);
        mergeChanges(parse(before), parse(now), res);
        // the order of new items isn't defined: compared with one item each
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
}
