/**
    Workspace Explorer's Rename for folders (#289). A folder in a project's source folder is a package: the names of
    the modules in it follow, in their declarations and in the imports and fully qualified uses in the workspace's D
    files (`dlangide.tools.d.renamemodule.packageRenameEdits`), as for a file's module in `dlangide.ui.renamefile`.
    Other folders are renamed alone.
*/
module dlangide.ui.renamefolder;

import std.path : baseName, buildNormalizedPath, buildPath, dirName, extension, pathSplitter, relativePath;
import std.utf : toUTF32;

import dlangui.core.events : Action;
import dlangui.core.i18n : UIString;
import dlangui.core.stdaction;
import dlangui.platforms.common.platform : Window;

import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile, withoutByteOrderMark;
import dlangide.tools.d.renamemodule;
import dlangide.ui.dsourceedit : DSourceEdit;
import dlangide.ui.messages : trMsg;
import dlangide.ui.renamefile : ACTION_RENAME_FILE_OK, FileRename, isDModuleExtension, mentionsFile;

/// true if `path` is the folder `dir` or in it, at any depth (normalized paths; case-insensitive where the file
/// system usually is)
bool isInFolder(string path, string dir) {
    import std.algorithm : startsWith;
    return pathSplitter(path).startsWith!((a, b) => sameFile(a, b))(pathSplitter(dir));
}

/// `path` after its folder `oldDir` (or a folder above it) was renamed to `newDir`; other paths stay
string movedPath(string path, string oldDir, string newDir) {
    if (!isInFolder(path, oldDir))
        return path;
    string rel = relativePath(path, oldDir);
    return rel == "." ? newDir : buildNormalizedPath(newDir, rel);
}

/// the innermost of `sourcePaths` (normalized) that holds `path` (normalized) or is it, or null
string innermostSourcePath(string path, const(string)[] sourcePaths) {
    import std.range : walkLength;
    string res;
    size_t depth;
    foreach (p; sourcePaths) {
        string src = normalizedFileName(p);
        size_t d = pathSplitter(src).walkLength;
        if (isInFolder(path, src) && (!res.length || d > depth)) {
            res = src;
            depth = d;
        }
    }
    return res;
}

/**
    The package of the folder `folder` (normalized) under the innermost of `sourcePaths` that holds it: "a.b" for
    `<source>/a/b`; null if the folder is in none of them, or is one of them (no package). Not checked: whether the
    names are identifiers.
*/
string folderPackageName(string folder, const(string)[] sourcePaths) {
    import std.array : join;
    string src = innermostSourcePath(folder, sourcePaths);
    if (!src.length || sameFile(folder, src))
        return null;
    string[] parts;
    foreach (part; pathSplitter(relativePath(folder, src)))
        parts ~= part;
    return parts.join(".");
}

/// the package `oldPackage` with the folder's new name `newName` as its last name, or null if `newName` is no package
/// name (not an identifier, or with dots)
string renamedPackageName(string oldPackage, string newName) {
    import std.algorithm : canFind;
    import std.array : join, split;
    if (newName.canFind('.') || !isModuleName(newName))
        return null;
    return (oldPackage.split(".")[0 .. $ - 1] ~ newName).join(".");
}

/**
    One rename of a project folder. `start` renames a plain folder at once (or asks, if the project file names it), or
    scans the workspace's D files for the package's modules and asks first. Nothing is changed when a check fails.
*/
class FolderRename : FileRename {
    protected string _oldPackage;
    protected string _newPackage;
    /// the project files that name the folder, as `<project folder>/<file>`
    protected dstring _mentionedIn;

    /// the folder was renamed, and `editors` (of its files) saved under their new names; their ids are still the old
    /// paths: the IDE follows (tabs, project tree, breakpoints and bookmarks)
    void delegate(string oldDir, string newDir, DSourceEdit[] editors) folderRenamed;
    /// the editors of the files in a folder
    DSourceEdit[] delegate(string dir) editorsIn;

    this(Window window, string oldDir, string newDir) {
        super(window, oldDir, newDir);
    }

    override protected void showError(dstring message) {
        _window.showMessageBox(UIString.fromId("RENAME_FOLDER_TITLE"c), UIString.fromRaw(message));
    }

    /**
        Renames the folder. `sourcePaths` are the source folders of its project, `allSourcePaths` those of every
        project of the workspace (a folder that is or holds one is not renamed: the project file would have to
        follow); `projectFiles` (of every project) are for the warning about project files naming the folder;
        `workspaceFiles` are the D files of the workspace's projects.
    */
    void startFolder(const(string)[] sourcePaths, const(string)[] allSourcePaths, const(string)[] projectFiles,
            const(string)[] workspaceFiles) {
        import std.algorithm : startsWith;
        foreach (p; allSourcePaths)
            if (isInFolder(normalizedFileName(p), _oldPath)) {
                showError(trMsg("RENAME_FOLDER_SOURCE_FOLDER", "name", oldBase()));
                return;
            }
        foreach (pf; projectFiles)
            if (projectFileMentions(pf))
                _mentionedIn ~= (_mentionedIn.length ? ", "d : ""d) ~ toUTF32(buildPath(pf.dirName.baseName,
                        pf.baseName));
        bool mentioned = _mentionedIn.length > 0;
        _oldPackage = folderPackageName(_oldPath, sourcePaths);
        if (!_oldPackage.length || !isModuleName(_oldPackage)) { // no package: the folder alone
            askOrRename(trMsg("RENAME_FOLDER_PLAIN_QUESTION", "name", oldBase(), "newName", newBase()), mentioned);
            return;
        }
        _newPackage = renamedPackageName(_oldPackage, _newPath.baseName);
        string target = _newPackage.length ? _newPackage : _oldPackage; // edits counted, applied only if named
        size_t notChanged, skipped;
        string skippedFile;
        foreach (f; workspaceFiles) {
            string fileName = normalizedFileName(f);
            bool inside = isInFolder(fileName, _oldPath);
            DSourceEdit ed = editorOf(fileName);
            string text;
            try {
                text = currentText(fileName, ed);
            } catch (Exception e) {
                // swallowed: a file in the folder would keep its old module declaration
                if (inside && isDModuleExtension(fileName.extension)) {
                    showError(trMsg("RENAME_FOLDER_UNREADABLE", "file", toUTF32(fileName.baseName)));
                    return;
                }
                // swallowed: counted, its imports are not changed (the question says so)
                skipped++;
                skippedFile = fileName.baseName;
                continue;
            }
            string source = ed ? text : withoutByteOrderMark(text);
            if (inside && isDModuleExtension(fileName.extension)) {
                // a module with a name of its own (e.g. under another import path): the package's name isn't its
                string declared = declaredModuleName(source);
                if (declared.length && declared != _oldPackage && !declared.startsWith(_oldPackage ~ ".")) {
                    showError(trMsg("RENAME_FOLDER_OTHER_MODULE", "file", toUTF32(fileName.baseName),
                            "module", declared, "package", _oldPackage));
                    return;
                }
            }
            string name = inside ? null : moduleNameOf(fileName, source, allSourcePaths);
            if (inPackage(name, _oldPackage)) {
                // the edits go by name: they would change this module's imports too
                showError(trMsg("RENAME_FOLDER_PACKAGE_ELSEWHERE", "package", _oldPackage, "file",
                        toUTF32(fileName.baseName)));
                return;
            }
            if (_newPackage.length && inPackage(name, _newPackage)) {
                // a module or package of the new name: a clash, or two packages merged
                showError(trMsg("RENAME_FOLDER_NEW_TAKEN", "newPackage", _newPackage, "file",
                        toUTF32(fileName.baseName), "module", name));
                return;
            }
            ModuleEdits found = packageRenameEdits(source, _oldPackage, target, inside, true);
            notChanged += found.notChanged;
            if (found.edits.length)
                _changes ~= FileChange(fileName, ed, text, found.edits);
        }
        if (!_newPackage.length) {
            // no identifier: the package's name can't follow
            if (_changes.length) {
                showError(trMsg("RENAME_FOLDER_NOT_PACKAGE", "name", newBase(), "package", _oldPackage,
                        "files", _changes.length));
                return;
            }
            askOrRename(trMsg("RENAME_FOLDER_PLAIN_QUESTION", "name", oldBase(), "newName", newBase()), mentioned);
            return;
        }
        if (!_changes.length) { // no module of the package is declared or imported anywhere
            askOrRename(trMsg("RENAME_FOLDER_PLAIN_QUESTION", "name", oldBase(), "newName", newBase()), mentioned);
            return;
        }
        size_t edits;
        foreach (c; _changes)
            edits += c.edits.length;
        dstring message = trMsg("RENAME_FOLDER_QUESTION", "name", oldBase(), "newName", newBase(),
                "package", _oldPackage, "newPackage", _newPackage, "count", edits, "files", _changes.length);
        import std.algorithm : canFind;
        if (!_oldPackage.canFind('.'))
            message ~= "\n\n"d ~ trMsg("RENAME_FOLDER_NO_PACKAGE", "package", _oldPackage);
        if (notChanged)
            message ~= "\n\n"d ~ trMsg("RENAME_FILE_NOT_CHANGED", "module", _oldPackage, "count", notChanged);
        if (skipped)
            message ~= "\n\n"d ~ trMsg("RENAME_FILE_SKIPPED", "count", skipped, "file", skippedFile);
        if (mentioned)
            message ~= "\n\n"d ~ trMsg("RENAME_FILE_PROJECT_FILE", "file", _mentionedIn, "name", oldBase());
        ask(message);
    }

    /// the module name of the D file `fileName` (text `source`): declared, or its path under the innermost of
    /// `sourcePaths`; null for other files
    protected static string moduleNameOf(string fileName, string source, const(string)[] sourcePaths) {
        if (!isDModuleExtension(fileName.extension))
            return null;
        string name = declaredModuleName(source);
        if (name.length)
            return name;
        string src = innermostSourcePath(fileName, sourcePaths);
        return src.length ? implicitModuleName(src, fileName) : null;
    }

    /// true if the module `name` is the package `pkg` or one of its modules
    protected static bool inPackage(string name, string pkg) {
        import std.algorithm : startsWith;
        return name.length && (name == pkg || name.startsWith(pkg ~ "."));
    }

    /// a plain rename: at once, or after the question `message` if a project file names the folder
    protected void askOrRename(dstring message, bool mentioned) {
        if (!mentioned) {
            renameFiles();
            return;
        }
        // e.g. "stringImportPaths": ["views"]
        ask(message ~ "\n\n"d ~ trMsg("RENAME_FILE_PROJECT_FILE", "file", _mentionedIn, "name", oldBase()));
    }

    protected void ask(dstring message) {
        _window.showMessageBox(UIString.fromId("RENAME_FOLDER_TITLE"c), UIString.fromRaw(message),
                [ACTION_RENAME_FILE_OK, ACTION_CANCEL], 0, delegate(const Action result) {
                    if (result.id == ACTION_RENAME_FILE_OK.id)
                        renameFiles();
                    return true;
                });
    }

    /// checks every file and editor, renames the folder, saves its files' editors under their new names, then
    /// changes the other files
    override protected void renameFiles() {
        import std.file : exists, rename;
        import dlangui.core.filewatch : FileChangeKind;
        if (exists(_newPath)) { // created since the name was checked
            showError(trMsg("RENAME_FILE_EXISTS", "name", newBase()));
            return;
        }
        DSourceEdit[] editors = editorsIn ? editorsIn(_oldPath) : null;
        foreach (ed; editors) {
            dstring name = toUTF32(ed.filename.baseName);
            if (ed.content.modified) {
                showError(trMsg("RENAME_UNSAVED", "file", name));
                return;
            }
            // its text is saved under the new name: it must be the file's
            if (ed.checkExternalChange() != FileChangeKind.unchanged
                    || ed.content.checkExternalChange() != FileChangeKind.unchanged) {
                showError(trMsg("RENAME_FILE_CHANGED", "file", name));
                return;
            }
        }
        foreach (c; _changes)
            if (!unchanged(c)) {
                showError(trMsg("RENAME_FILE_CHANGED", "file", toUTF32(c.fileName.baseName)));
                return;
            }
        try {
            rename(_oldPath, _newPath);
        } catch (Exception e) {
            // swallowed: reported, nothing was changed
            showError(trMsg("RENAME_FILE_FAILED", "name", oldBase(), "error", e.msg));
            return;
        }
        // the editors of the moved files take the new names first, without the edits (an editor has no other way
        // to take another file name; the undo history stays); if one can't, all goes back to the old names
        DSourceEdit[] moved;
        foreach (ed; editors) {
            if (ed.save(movedPath(normalizedFileName(ed.filename), _oldPath, _newPath))) {
                moved ~= ed;
                continue;
            }
            // its save showed the error
            undoMove(moved, editors.length - moved.length);
            return;
        }
        if (folderRenamed)
            folderRenamed(_oldPath, _newPath, moved);
        // then the edits, in the editors (saved) and in the files, as for a module (#761)
        size_t done;
        foreach (ref c; _changes) {
            FileChange target = c;
            target.fileName = movedPath(c.fileName, _oldPath, _newPath);
            if (c.editor ? !applyToEditor(c) || !c.editor.save() : !writeChange(target)) {
                // a failed save of an editor shows its own message; a failed edit (checked above) doesn't
                if (!c.editor || !c.editor.content.modified)
                    showError(trMsg("RENAME_WRITE_FAILED", "file", toUTF32(target.fileName.baseName), "done", done,
                            "files", _changes.length));
                return;
            }
            done++;
        }
    }

    /// the folder and the editors `moved` (saved under the new names) back to the old names, after a failed save
    protected void undoMove(DSourceEdit[] moved, size_t notMoved) {
        import std.file : rename;
        try {
            rename(_newPath, _oldPath);
        } catch (Exception e) {
            // swallowed: reported; the folder keeps the new name, and the IDE follows the editors moved so far
            showError(trMsg("RENAME_FOLDER_NOT_UNDONE", "name", oldBase(), "newName", newBase(),
                    "count", notMoved));
            if (folderRenamed)
                folderRenamed(_oldPath, _newPath, moved);
            return;
        }
        foreach (ed; moved)
            ed.save(movedPath(normalizedFileName(ed.filename), _newPath, _oldPath)); // a failure shows its message
    }
}

unittest {
    string root = buildPath(normalizedFileName("."), "ws");
    string src = buildPath(root, "source");
    string pkg = buildPath(src, "app", "ui");
    assert(isInFolder(buildPath(pkg, "frame.d"), pkg) && isInFolder(pkg, pkg));
    assert(!isInFolder(buildPath(src, "app", "uikit", "x.d"), pkg) && !isInFolder(src, pkg));
    assert(movedPath(buildPath(pkg, "w", "frame.d"), pkg, buildPath(src, "app", "gui"))
        == buildPath(src, "app", "gui", "w", "frame.d"));
    assert(movedPath(pkg, pkg, buildPath(src, "app", "gui")) == buildPath(src, "app", "gui"));
    assert(movedPath(buildPath(src, "x.d"), pkg, buildPath(src, "gui")) == buildPath(src, "x.d"));

    assert(folderPackageName(pkg, [buildPath(root, "views"), src]) == "app.ui");
    assert(folderPackageName(buildPath(src, "app"), [src ~ "/"]) == "app"); // a source path as written in dub.json
    assert(folderPackageName(src, [src]) is null); // the source folder itself
    assert(folderPackageName(buildPath(root, "views", "res"), [src]) is null);
    assert(folderPackageName(buildPath(root, "sourcex", "a"), [src]) is null);
    // nested source folders: the innermost one
    string gen = buildPath(src, "gen");
    assert(folderPackageName(buildPath(gen, "proto"), [src, gen]) == "proto");
    assert(folderPackageName(buildPath(gen, "proto"), [gen, src]) == "proto");
    assert(folderPackageName(gen, [src, gen]) is null);
    assert(innermostSourcePath(buildPath(src, "app", "x.d"), [gen, src]) == src);

    assert(FolderRename.moduleNameOf(buildPath(gen, "proto", "x.d"), "void f();", [src, gen]) == "proto.x");
    assert(FolderRename.moduleNameOf(buildPath(src, "x.d"), "module other.name;", [src]) == "other.name");
    assert(FolderRename.moduleNameOf(buildPath(src, "notes.txt"), "", [src]) is null);
    assert(FolderRename.inPackage("app.lib", "app.lib") && FolderRename.inPackage("app.lib.x", "app.lib"));
    assert(!FolderRename.inPackage("app.libs", "app.lib") && !FolderRename.inPackage(null, "app.lib"));

    assert(renamedPackageName("app.ui", "gui") == "app.gui");
    assert(renamedPackageName("app", "core") == "core");
    foreach (name; ["my-ui", "a.b", "int", ""])
        assert(renamedPackageName("app.ui", name) is null, name);
}
