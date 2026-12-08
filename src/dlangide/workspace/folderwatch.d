/// Keeps the Workspace Explorer's source folders in sync with the disk (#486)
module dlangide.workspace.folderwatch;

import dlangui.core.events : CustomEventTarget;
import dlangui.core.filewatch;
import dlangui.core.logger;
import dlangide.workspace.project : ProjectFolder;

/**
    Watches source folders (recursively, without `.git` and `.dub`) with dlangui's `FileWatchService`. When files or
    folders are created or deleted in them, the deepest folder items that contain the changes are reloaded
    (`ProjectFolder.loadItems()`) and `changed` is called with them, once for all changes delivered together. Changed
    file contents don't touch the folders: editors watch their own files.
*/
final class WorkspaceFolderWatch {
    private CustomEventTarget _target;
    private void delegate(ProjectFolder[] reloaded) _changed;
    private FileWatchSubscription[string] _subscriptions; // by the folder's path
    private ProjectFolder[][string] _folders;            // the watched folder items, by the same keys (projects
                                                         // can share a folder: each has its own items)
    private string[][string] _changedDirs;               // directories with changes (relative), by key
    private bool _updatePosted;

    /// `target`: the window whose UI thread gets the changes (null: the platform's first window);
    /// `changed`: called with the folders reloaded, e.g. to update their tree items
    this(CustomEventTarget target, void delegate(ProjectFolder[] reloaded) changed) {
        _target = target;
        _changed = changed;
    }

    /// watches `folders` from now on (keeps the subscriptions of folders already watched, cancels the others)
    void sync(ProjectFolder[] folders) {
        ProjectFolder[][string] wanted;
        foreach (f; folders)
            wanted[f.filename] ~= f;
        foreach (path; _subscriptions.keys) {
            if (path !in wanted) {
                _subscriptions[path].cancel();
                _subscriptions.remove(path);
                _changedDirs.remove(path);
            }
        }
        foreach (path, list; wanted) {
            if (path !in _subscriptions)
                _subscriptions[path] = FileWatchService.instance.watchDirectory(path,
                    DirectoryWatchOptions(true, null, [".git", ".dub"]), handlerFor(path), _target);
        }
        _folders = wanted; // the items may be new objects for the same paths (a reloaded workspace)
    }

    /// stops watching
    void cancelAll() {
        foreach (s; _subscriptions)
            s.cancel();
        _subscriptions = null;
        _folders = null;
        _changedDirs = null;
    }

    /// number of watched folders
    @property size_t count() { return _subscriptions.length; }

    // a function, not a delegate literal in sync's loop: those would share the loop's variables
    private FileChangeHandler handlerFor(string key) {
        return (FileWatchSubscription s, const(FileChange)[] changes) { onChanges(key, s, changes); };
    }

    private void onChanges(string key, FileWatchSubscription s, const(FileChange)[] changes) {
        import std.path : dirName;
        import std.algorithm : startsWith;
        bool any;
        foreach (c; changes) {
            final switch (c.kind) {
                case FileChangeKind.unchanged:
                case FileChangeKind.modified:
                    break; // contents: the editors' business
                case FileChangeKind.created:
                case FileChangeKind.deleted:
                    // the entry's directory, relative to the watched folder ("" = the folder itself)
                    string rel;
                    if (c.path.length > s.path.length + 1 && c.path.startsWith(s.path))
                        rel = c.path[s.path.length + 1 .. $].dirName;
                    else
                        break; // the watched folder itself appeared or vanished: Refresh handles that
                    _changedDirs[key] ~= rel == "." ? "" : rel;
                    any = true;
                    break;
                case FileChangeKind.overflow:
                    _changedDirs[key] ~= "";
                    any = true;
                    break;
            }
        }
        if (any && !_updatePosted) {
            // once for all deliveries of this scan: they are queued before this runnable
            _updatePosted = true;
            s.target.executeInUiThread(&applyChanges);
        }
    }

    private void applyChanges() {
        _updatePosted = false;
        auto dirs = _changedDirs;
        _changedDirs = null;
        ProjectFolder[] toReload;
        foreach (key, rels; dirs) {
            if (ProjectFolder[]* roots = key in _folders)
                foreach (root; *roots)
                    foreach (rel; rels)
                        toReload ~= deepestExistingFolder(root, rel);
        }
        toReload = outermost(toReload);
        if (!toReload.length)
            return;
        foreach (f; toReload) {
            try {
                f.loadItems();
            } catch (Exception e) {
                // a folder deleted while it was read: the next change or Refresh reads it again
                Log.w("Cannot reload folder ", f.filename, ": ", e.msg);
            }
        }
        if (_changed)
            _changed(toReload);
    }

    /// the item of the directory `rel` (relative to `root`, components separated by the platform's separators), or
    /// of its deepest ancestor that has an item and still exists on disk
    static ProjectFolder deepestExistingFolder(ProjectFolder root, string rel) {
        import std.path : pathSplitter;
        import std.conv : to;
        ProjectFolder[] chain = [root];
        if (rel.length) {
            foreach (part; pathSplitter(rel)) {
                auto child = cast(ProjectFolder)chain[$ - 1].childByName(part.to!dstring);
                if (!child)
                    break;
                chain ~= child;
            }
        }
        // a deleted folder's item is still there until its parent is reloaded (a deleted watched folder itself is
        // reloaded: loadItems empties it)
        while (chain.length > 1 && !isExistingDir(chain[$ - 1].filename))
            chain = chain[0 .. $ - 1];
        return chain[$ - 1];
    }

    private static bool isExistingDir(string path) {
        import std.file : exists, isDir;
        try {
            return exists(path) && isDir(path);
        } catch (Exception) {
            return false; // vanished between the two calls
        }
    }

    /// `folders` without duplicates and without folders inside others of them (loadItems reloads the subfolders)
    static ProjectFolder[] outermost(ProjectFolder[] folders) {
        ProjectFolder[] res;
        foreach (f; folders) {
            bool covered;
            foreach (other; folders) {
                if (other is f)
                    continue;
                for (auto p = f.parent; p; p = p.parent)
                    if (p is other) {
                        covered = true;
                        break;
                    }
                if (covered)
                    break;
            }
            if (!covered) {
                bool dup;
                foreach (r; res)
                    if (r is f)
                        dup = true;
                if (!dup)
                    res ~= f;
            }
        }
        return res;
    }
}

unittest {
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    import core.time : Duration;
    import dlangui.core.events : CustomEvent;

    // stands in for the window: runs the posted deliveries when the test calls run()
    static final class TestTarget : CustomEventTarget {
        void delegate()[] queue;
        void postEvent(CustomEvent event) { assert(0, "not used"); }
        void executeInUiThread(void delegate() runnable) { queue ~= runnable; }
        void run() {
            // deliveries post the update, which runs in a second round
            foreach (round; 0 .. 3) {
                auto q = queue;
                queue = null;
                foreach (r; q)
                    r();
            }
        }
    }
    string dir = buildPath(tempDir, "dlangide-486-test-" ~ thisProcessID.to!string);
    string src = buildPath(dir, "src");
    mkdirRecurse(buildPath(src, "sub"));
    scope (exit) rmdirRecurse(dir);
    write(buildPath(src, "sub", "a.d"), "module a;");
    write(buildPath(src, "app.d"), "void main() {}");
    auto root = new ProjectFolder(src);
    root.loadItems();

    bool wasRunning = FileWatchService.hasInstance;
    assert(!wasRunning, "another test left the file watch service running");
    FileWatchService.instance.mode(FileWatchMode.manual).settleTime(Duration.zero);
    scope (exit) FileWatchService.shutdown();
    auto target = new TestTarget();
    int calls;
    ProjectFolder[] reloaded;
    auto watch = new WorkspaceFolderWatch(target, (ProjectFolder[] r) { calls++; reloaded = r; });
    scope (exit) watch.cancelAll();
    void step() {
        // a change is reported by the second scan after it (settle time 0)
        FileWatchService.instance.poll();
        FileWatchService.instance.poll();
        target.run();
    }
    watch.sync([root]);
    assert(watch.count == 1);
    FileWatchService.instance.poll(); // the baseline listing

    ProjectFolder sub() { return cast(ProjectFolder)root.childByName("sub"d); }
    // a file and a folder created: both folders reloaded, one call
    write(buildPath(src, "sub", "b.d"), "module b;");
    mkdirRecurse(buildPath(src, "gen"));
    step();
    assert(calls == 1 && reloaded == [root]); // sub is inside root
    assert(sub.childByName("b.d"d) && root.childByName("gen"d));
    // only the folder with the change
    write(buildPath(src, "sub", "c.d"), "module c;");
    step();
    assert(calls == 2 && reloaded == [sub] && sub.childByName("c.d"d));
    calls = 1;
    // contents changed: nothing reloaded
    write(buildPath(src, "sub", "a.d"), "module a; int x;");
    step();
    assert(calls == 1);
    // the item of a directory, or of its deepest ancestor with an item
    assert(WorkspaceFolderWatch.deepestExistingFolder(root, "sub") is sub);
    assert(WorkspaceFolderWatch.deepestExistingFolder(root, buildPath("sub", "x", "y")) is sub);
    assert(WorkspaceFolderWatch.deepestExistingFolder(root, "") is root);
    // a folder deleted with its files: its item stays until the parent is reloaded, the parent is used
    rmdirRecurse(buildPath(src, "sub"));
    assert(sub && WorkspaceFolderWatch.deepestExistingFolder(root, "sub") is root);
    step();
    assert(calls == 2 && !root.childByName("sub"d) && root.childByName("app.d"d));
    // the same folder items again (a reloaded workspace has new ones): nothing new subscribed
    watch.sync([root]);
    assert(watch.count == 1 && FileWatchService.instance.watchedPathCount == 1);
    // two projects with the same source folder: one subscription, both items reloaded
    auto root2 = new ProjectFolder(src);
    root2.loadItems();
    watch.sync([root, root2]);
    assert(watch.count == 1 && FileWatchService.instance.watchedPathCount == 1);
    write(buildPath(src, "d.d"), "module d;");
    step();
    assert(calls == 3 && root.childByName("d.d"d) && root2.childByName("d.d"d));
    // the watched folder deleted: its items are emptied
    rmdirRecurse(src);
    step();
    assert(calls == 4 && root.childCount == 0 && root2.childCount == 0);
    mkdirRecurse(src);
    // not watched any more
    watch.sync(null);
    assert(watch.count == 0 && FileWatchService.instance.watchedPathCount == 0);
    write(buildPath(src, "e.d"), "module e;");
    step();
    assert(calls == 4 && !root.childByName("e.d"d));
}

unittest {
    // the outermost folders: duplicates and folders inside others dropped
    auto a = new ProjectFolder("/x/a");
    auto b = new ProjectFolder("/x/a/b");
    auto c = new ProjectFolder("/x/c");
    a.addChild(b);
    assert(WorkspaceFolderWatch.outermost([b, a, c, a]) == [a, c]);
    assert(WorkspaceFolderWatch.outermost([b]) == [b]);
    assert(WorkspaceFolderWatch.outermost(null) is null);
}
