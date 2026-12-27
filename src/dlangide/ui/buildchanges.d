/**
    Files edited, renamed or removed while a build runs (#785): the build's messages have the names and lines of the files
    as the compiler read them.
*/
module dlangide.ui.buildchanges;

import dlangide.tools.d.dcdreferences : fileKey;
import dlangide.ui.errorspanel : BuildIssue, lineAfterEdits;

/// what happened to the files since the build started; file names are absolute and normalized
struct BuildFileChanges {
    /// a rename of a file or folder, or a removal (`newPath` is null)
    private static struct Change {
        string oldPath;
        string newPath;
    }
    private Change[] _changes; // in their order
    /// the lines of files at the start of the build, by the key of their current name
    private const(dstring)[][string] _texts;
    private bool _active;

    /// true while a build runs
    @property bool active() const { return _active; }

    /// a build starts
    void start() {
        stop();
        _active = true;
    }

    /// the build ended, its changes are applied or not needed
    void stop() {
        _changes = null;
        _texts = null;
        _active = false;
    }

    /// remembers the lines of a file that can be edited from now on; the first ones of a file count
    void rememberText(string filename, const(dstring)[] lines) {
        string key = fileKey(filename);
        if (_active && lines.length && key !in _texts)
            _texts[key] = lines;
    }

    /// true if the lines of the file are remembered
    bool hasText(string filename) const {
        return (fileKey(filename) in _texts) !is null;
    }

    /// the file or folder `oldPath` was renamed to `newPath`
    void moved(string oldPath, string newPath) {
        import dlangide.ui.renamefolder : isInFolder, movedPath;
        if (!_active)
            return;
        // a file known by its text that had the new name is gone (removed by another program); not if only the letter
        // case changes
        if (fileKey(oldPath) != fileKey(newPath) && hasText(newPath))
            _changes ~= Change(newPath, null);
        _changes ~= Change(oldPath, newPath);
        const(dstring)[][string] texts;
        foreach (key, text; _texts)
            if (!isInFolder(key, oldPath) && !isInFolder(key, newPath))
                texts[key] = text;
        foreach (key, text; _texts)
            if (isInFolder(key, oldPath))
                texts[fileKey(movedPath(key, oldPath, newPath))] = text;
        _texts = texts;
    }

    /// the file was removed, or replaced by another one
    void removed(string filename) {
        if (!_active)
            return;
        _changes ~= Change(filename, null);
        _texts.remove(fileKey(filename));
    }

    /// `issues`, the messages of the build, with the names the files have now, without those of removed files;
    /// `inWorkspace` tells if a file with the given relative name is found in the workspace
    BuildIssue[] withCurrentNames(BuildIssue[] issues, bool delegate(string name) inWorkspace = null) const {
        import dlangide.ui.renamefolder : isInFolder, movedPath;
        BuildIssue[] res;
        next: foreach (issue; issues) {
            issue.filename = changedFile(issue, inWorkspace);
            foreach (change; _changes) {
                if (!isInFolder(issue.filename, change.oldPath))
                    continue;
                if (!change.newPath.length)
                    continue next;
                issue.filename = movedPath(issue.filename, change.oldPath, change.newPath);
            }
            res ~= issue;
        }
        return res;
    }

    /// the name the file of `issue` had when the build started: a printed name can be relative to another folder than the
    /// project's (IDEFrame.findBuildIssueFiles); then a renamed or removed file with that name at its end is meant, unless the
    /// workspace still has one
    private string changedFile(const BuildIssue issue, bool delegate(string name) inWorkspace) const {
        import std.algorithm : endsWith;
        import std.file : exists;
        import std.path : buildNormalizedPath, dirSeparator, isAbsolute;
        if (!issue.printedName.length || isAbsolute(issue.printedName) || exists(issue.filename))
            return issue.filename;
        foreach (change; _changes)
            if (fileKey(change.oldPath) == fileKey(issue.filename))
                return issue.filename;
        if (inWorkspace && inWorkspace(issue.printedName))
            return issue.filename;
        string end = fileKey(dirSeparator ~ buildNormalizedPath(issue.printedName));
        foreach (change; _changes)
            if (fileKey(change.oldPath).endsWith(end))
                return change.oldPath;
        return issue.filename;
    }

    /// the lines of `issues`, all in the file `filename`, become those in `current`, the file's text now
    void updateLines(string filename, BuildIssue[] issues, const(dstring)[] current) const {
        const(const(dstring)[])* text = fileKey(filename) in _texts;
        if (!text)
            return;
        foreach (issue; issues) {
            bool gone;
            if (!issue.lineText.length && issue.line < (*text).length) // (a kept message has the text its compiler read)
                issue.lineText = (*text)[issue.line];
            issue.line = lineAfterEdits(issue.line, *text, current, gone);
            if (gone)
                issue.lineDeleted = true;
        }
    }
}

unittest {
    import dlangide.tools.d.dcdreferences : normalizedFileName;
    import dlangide.ui.errorspanel : BuildIssueKind;
    import std.algorithm : equal, map;
    import std.path : buildPath;
    string path(string[] parts...) { return normalizedFileName(buildPath(parts)); }
    BuildIssue issue(string file, int line = 1) { return new BuildIssue(file, line, 0, BuildIssueKind.error, "x"d); }
    immutable string a = path("src", "a.d"), b = path("src", "b.d"), c = path("src", "pkg", "c.d");
    static immutable dstring[] TEXT = ["one"d, "two"d, "three"d];
    static immutable dstring[] EDITED = ["zero"d, "one"d, "two"d, "three"d];

    BuildFileChanges changes;
    // nothing is remembered without a build
    changes.moved(a, b);
    changes.rememberText(a, TEXT);
    assert(!changes.active && !changes.hasText(a) && changes.withCurrentNames([issue(a)])[0].filename == a);

    changes.start();
    changes.rememberText(a, TEXT);
    changes.rememberText(a, EDITED); // opened again: the first text stays
    changes.rememberText(b, ["b"d]);
    // b.d is removed, then a.d gets its name, then the folder of c.d and the one of both are renamed
    changes.removed(b);
    assert(!changes.hasText(b));
    changes.moved(a, b);
    assert(!changes.hasText(a) && changes.hasText(b));
    changes.moved(path("src", "pkg"), path("src", "lib"));
    changes.moved(path("src"), path("source"));
    BuildIssue[] issues = changes.withCurrentNames([issue(a), issue(b), issue(c), issue(path("srcs", "d.d"))]);
    assert(issues.map!(i => i.filename).equal([path("source", "b.d"), path("source", "lib", "c.d"),
            path("srcs", "d.d")]));
    changes.updateLines(issues[0].filename, issues[0 .. 1], EDITED);
    changes.updateLines(issues[1].filename, issues[1 .. 2], EDITED); // its text isn't known
    assert(issues[0].line == 2 && !issues[0].lineDeleted && issues[1].line == 1);
    assert(issues[0].lineText == "two"d && issues[1].lineText is null); // the text the compiler read (#783)
    // the line was deleted
    BuildIssue deleted = issue(issues[0].filename);
    changes.updateLines(deleted.filename, [deleted], ["one"d, "three"d]);
    assert(deleted.lineDeleted);

    // names relative to another folder: a renamed and a removed file, whole path parts only
    BuildIssue printed(string name) {
        BuildIssue res = issue(path("prj", name));
        res.printedName = name;
        return res;
    }
    changes.start();
    changes.moved(path("prj", "sub", "source", "x.d"), path("prj", "sub", "source", "y.d"));
    changes.removed(path("prj", "sub", "source", "z.d"));
    issues = changes.withCurrentNames([printed(buildPath("source", "x.d")), printed(buildPath("source", "z.d")),
            printed(buildPath("ource", "x.d"))]);
    assert(issues.map!(i => i.filename).equal([path("prj", "sub", "source", "y.d"), path("prj", "ource", "x.d")]));
    // a file renamed to a name no known file had: messages with that name stay
    changes.moved(path("prj", "source", "h.d"), path("prj", "source", "u.d"));
    assert(changes.withCurrentNames([printed(buildPath("source", "u.d"))]).length == 1);
    // not if the workspace has another file of that name
    issues = changes.withCurrentNames([printed(buildPath("source", "z.d"))], delegate(string name) => true);
    assert(issues.length == 1 && issues[0].filename == path("prj", "source", "z.d"));

    // a file renamed onto one that is still known by its text
    changes.start();
    changes.rememberText(a, TEXT);
    changes.rememberText(b, ["b"d]);
    changes.moved(a, b);
    issues = changes.withCurrentNames([issue(b), issue(a)]);
    assert(issues.length == 1 && issues[0].filename == b); // of the old a.d
    changes.updateLines(b, issues, EDITED);
    assert(issues[0].line == 2);
    // the old b.d's text isn't the one of a renamed file without a known text
    changes.start();
    changes.rememberText(b, ["b"d]);
    changes.moved(a, b);
    assert(!changes.hasText(b));
    changes.stop();
    assert(!changes.active && !changes.hasText(b));
}
