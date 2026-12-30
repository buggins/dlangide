/**
    Workspace Explorer's Rename for files (#761): one rename, from the scan of the workspace's D files to the
    question, the checks and the changes. A D module's declaration and imports follow its new name; the edits are
    computed by `dlangide.tools.d.renamemodule`. Move (#328) is a rename to another folder of the source folder: the
    module's new full name is typed, its folders are created.
*/
module dlangide.ui.renamefile;

import std.path : baseName, dirName, extension, relativePath, stripExtension;
import std.utf : toUTF32, toUTF8;

import dlangui.core.events : Action;
import dlangui.core.i18n : UIString;
import dlangui.core.stdaction;
import dlangui.platforms.common.platform : Window;

import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName, sameFile, withoutByteOrderMark;
import dlangide.tools.d.renamemodule;
import dlangide.ui.dsourceedit : DSourceEdit;
import dlangide.ui.messages : trMsg;

/// the Rename button of the question
const Action ACTION_RENAME_FILE_OK = new Action(StandardAction.Yes, "RENAME_BUTTON"c);
/// the Move button of the question (#328)
const Action ACTION_MOVE_OK = new Action(StandardAction.Yes, "MOVE_BUTTON"c);

/// true for the extensions of D modules
bool isDModuleExtension(string ext) {
    return ext == ".d" || ext == ".di";
}

/**
    The module names of a rename of the D file `oldPath` to `newPath`: `oldModule` from the file's declaration
    (`declared`, null if it has none) or its path under one of `sourcePaths`; `newModule` the same package with the
    new base name. Both null if the file is no module (another extension, outside the source folders, a package's
    `package.d`). `newModule` alone is null if the new name is no module name (another extension, not an
    identifier): then the file can be renamed only if nothing imports it.
*/
void moduleNames(string oldPath, string newPath, string declared, const(string)[] sourcePaths,
        out string oldModule, out string newModule) {
    import std.algorithm : canFind;
    import std.array : join, split;
    if (!isDModuleExtension(oldPath.extension) || oldPath.baseName.stripExtension == "package")
        return;
    string implicit, innermost;
    foreach (p; sourcePaths)
        if (p.length > innermost.length)
            if (string name = implicitModuleName(p, oldPath)) {
                implicit = name;
                innermost = p;
            }
    if (implicit is null)
        return; // not under a source folder: no module name to follow
    // a declared name that doesn't end with the file's name (`module myproject.entry;` in app.d): the module's name
    // doesn't come from the file, the rename doesn't change it
    if (declared.length && declared.split(".")[$ - 1] != oldPath.baseName.stripExtension)
        return;
    oldModule = declared.length ? declared : implicit;
    string base = newPath.baseName.stripExtension;
    if (!isDModuleExtension(newPath.extension) || base.canFind('.') || !isModuleName(base))
        return;
    string[] parts = oldModule.split(".");
    newModule = (parts[0 .. $ - 1] ~ base).join(".");
}

/// true if saving the text of the open file without changes would change the file (#903), for example because invalid characters are
/// replaced, or mixed line endings made the same
bool savingDamages(string fileName) {
    import std.file : read;
    try {
        return savingChanges(cast(ubyte[])read(fileName));
    } catch (Exception e) {
        // swallowed: a file that can't be read is found by the check for changes on disk
        return false;
    }
}

/// true if a file with the content `data` has another one after it was loaded into an editor and saved; a line end added at the end
/// doesn't count
private bool savingChanges(ubyte[] data) {
    import dlangui.core.editable : EditableContent;
    import dlangui.core.streams : MemoryInputStream, MemoryOutputStream;
    import std.algorithm : all, startsWith;
    auto content = new EditableContent(true);
    scope(exit) destroy(content);
    auto saved = new MemoryOutputStream;
    if (!content.load(new MemoryInputStream(data)) || !content.save(saved, null) || !saved.data.startsWith(data))
        return true;
    const(ubyte)[] added = saved.data[data.length .. $];
    return added.length > 8 || !added.all!(b => b == '\r' || b == '\n' || b == 0); // CRLF in UTF-32: 8 bytes
}

/// true if the project file (`dub.json`, `dub.sdl`) text mentions the file at `relativePath` (from the project's
/// folder), with either separator
bool mentionsFile(string projectFileText, string relativePath) {
    import std.algorithm : canFind;
    import std.array : replace;
    string forward = relativePath.replace("\\", "/");
    return projectFileText.canFind(forward) || projectFileText.canFind(forward.replace("/", "\\\\"))
        || projectFileText.canFind(forward.replace("/", "\\"));
}

/**
    One rename of a project file. `start` either renames a plain file at once, or scans the workspace's D files for
    the module's declaration and imports and asks first. Nothing is changed when a check fails. After `moveAs`, a
    move of a module (#328).
*/
class FileRename {
    protected Window _window;
    protected string _oldPath;
    protected string _newPath;
    protected string _oldModule;
    protected string _newModule;

    /// the editor of an open file, or null
    DSourceEdit delegate(string fileName) editorOf;
    /// the D files of the workspace's projects that have nothing to do with the renamed module's (#778): not changed
    /// and not checked, but the question names them if they import a module of the old name
    const(string)[] otherFiles;
    /// the file was renamed (and its editor, if any, saved under the new name): the IDE follows (tab, project tree,
    /// breakpoints and bookmarks)
    void delegate(string oldPath, string newPath, DSourceEdit editor) fileRenamed;

    /// for an AI agent (#854): gets the errors instead of a message box; null: the user is asked and told
    void delegate(dstring message) onError;
    /// ditto: called instead of the question, with what may be missed. `renameAtOnce` renames
    void delegate(dstring[] notes) onQuestion;

    /// a file to change: its text as scanned (as read, with a byte order mark; an editor's text) and the edits
    static struct FileChange {
        string fileName;
        DSourceEdit editor;
        string text;
        TextEdit[] edits;
    }
    protected FileChange[] _changes;
    protected FileChange _own;
    protected bool _hasOwn;

    /// a move (#328): the new full name of the module (of the package, for a folder), as typed; null for a rename
    protected string _movedName;
    /// a move: the source folder the module's (or package's) old and new paths are in
    protected string _moveSourcePath;
    /// a move: the source folders of all the workspace's projects, for the module names of the other files
    protected const(string)[] _allSourcePaths;
    /// a move: the folders created for the new path, removed again if the move fails
    protected string[] _createdFolders;

    this(Window window, string oldPath, string newPath) {
        _window = window;
        _oldPath = normalizedFileName(oldPath);
        _newPath = normalizedFileName(newPath);
    }

    /**
        Makes this a move (#328): the module (the folder's package) gets the full name `newName`, typed; the new
        path given to the constructor is the name's path under `sourcePath`, the source folder of the old path.
        `allSourcePaths` (of all the workspace's projects) give the module names of the other files: a module or
        package with the new name, or one that is a package of it, stops the move.
    */
    void moveAs(string newName, string sourcePath, const(string)[] allSourcePaths) {
        _movedName = newName;
        _moveSourcePath = normalizedFileName(sourcePath);
        _allSourcePaths = allSourcePaths;
    }

    protected bool moving() const { return _movedName.length > 0; }

    /// the title of the messages
    protected string titleId() { return moving ? "MOVE_MODULE_TITLE" : "RENAME_FILE_TITLE"; }

    /// the button that confirms the question
    protected const(Action) okAction() { return moving ? ACTION_MOVE_OK : ACTION_RENAME_FILE_OK; }

    protected void showError(dstring message) {
        if (onError) {
            onError(message);
            return;
        }
        _window.showMessageBox(UIString.fromId(titleId()), UIString.fromRaw(message));
    }

    /// the old and new names in the messages: the file names; for a move, the paths in the source folder
    protected dstring oldBase() { return displayName(_oldPath); }
    /// ditto
    protected dstring newBase() { return displayName(_newPath); }

    protected dstring displayName(string path) {
        return toUTF32(moving ? relativePath(path, _moveSourcePath) : path.baseName);
    }

    /// the "already exists" message for the new path
    protected dstring existsMessage() {
        return trMsg(moving ? "MOVE_EXISTS" : "RENAME_FILE_EXISTS", "name", newBase());
    }

    /// the text of a file as it is now: its editor's, or read from disk (with a byte order mark); throws if it can't
    /// be read
    protected string currentText(string fileName, DSourceEdit ed) {
        import std.file : read;
        return ed ? toUTF8(ed.content.text) : cast(string)read(fileName);
    }

    /**
        Renames the file: a plain file at once; a module after scanning `workspaceFiles` (the D files of the
        workspace's projects that can use it, see `dlangide.ui.renamescope`) and asking. `projectFile` and its folder are for the warning about the project file
        naming the old file.
    */
    void start(const(string)[] sourcePaths, string projectFile, const(string)[] workspaceFiles) {
        DSourceEdit ownEditor = editorOf(_oldPath);
        string ownText;
        try {
            ownText = currentText(_oldPath, ownEditor);
        } catch (Exception e) {
            // swallowed: reported, nothing is renamed
            showError(trMsg("RENAME_FILE_FAILED", "name", oldBase(), "error", e.msg));
            return;
        }
        string declared = isDModuleExtension(_oldPath.extension)
            ? declaredModuleName(ownEditor ? ownText : withoutByteOrderMark(ownText)) : null;
        if (moving) {
            import dlangide.ui.renamefolder : movableName;
            // its path's name, compared as the file system does (letter case on Windows), as Move offered it
            string implicit = movableName(_oldPath, false, [_moveSourcePath]);
            string declaredOrImplicit = declared.length ? declared : implicit;
            if (declaredOrImplicit != implicit) {
                // the module's name isn't its path: its new path doesn't give its new name
                showError(trMsg("MOVE_NAME_NOT_PATH", "file", oldBase(), "module", declared, "pathModule", implicit));
                return;
            }
            _oldModule = implicit;
            _newModule = _movedName;
        } else {
            moduleNames(_oldPath, _newPath, declared, sourcePaths, _oldModule, _newModule);
        }
        if (_oldModule is null) {
            renameFiles(); // no module: the file alone
            return;
        }
        // the module's own declaration (with the new name) and the imports in the other files
        size_t notChanged, skipped;
        string skippedFile;
        string targetModule = _newModule.length ? _newModule : _oldModule; // edits counted, applied only if named
        void scan(string fileName, DSourceEdit ed, string text, bool own) {
            ModuleEdits found = moduleRenameEdits(ed ? text : withoutByteOrderMark(text), _oldModule, targetModule,
                    own, true);
            notChanged += found.notChanged;
            if (!found.edits.length)
                return;
            FileChange c = FileChange(fileName, ed, text, found.edits);
            if (own) {
                _own = c;
                _hasOwn = true;
            } else {
                _changes ~= c;
            }
        }
        scan(_oldPath, ownEditor, ownText, true);
        foreach (f; workspaceFiles) {
            if (sameFile(normalizedFileName(f), _oldPath))
                continue;
            DSourceEdit ed = editorOf(f);
            string text;
            try {
                text = currentText(f, ed);
            } catch (Exception e) {
                // a move checks its name from its path all the same: the new name mustn't clash with it
                if (moving && newNameTaken(f, ""))
                    return;
                // swallowed: counted, its imports are not changed (the question says so)
                skipped++;
                skippedFile = f.baseName;
                continue;
            }
            if (moving && newNameTaken(f, ed ? text : withoutByteOrderMark(text)))
                return;
            scan(f, ed, text, false);
        }
        scope findOther = (string source) => moduleRenameEdits(source, _oldModule, targetModule, false, true);
        if (_newModule is null) {
            // another extension, or no identifier: the module's name can't follow
            if (_changes.length) {
                showError(trMsg("RENAME_FILE_NOT_MODULE", "name", newBase(), "module", _oldModule,
                        "files", _changes.length));
                return;
            }
            _hasOwn = false; // its declaration stays
            dstring[] note = otherFilesNote(_oldModule, findOther);
            if (note.length)
                ask(trMsg("RENAME_FILE_PLAIN_QUESTION", "name", oldBase(), "newName", newBase()), note);
            else
                renameFiles();
            return;
        }
        size_t edits = _hasOwn ? _own.edits.length : 0;
        foreach (c; _changes)
            edits += c.edits.length;
        // a move's question in two lines: the paths in it can be long (a message box doesn't wrap its lines)
        dstring message = moving
            ? trMsg("MOVE_MODULE_QUESTION", "name", oldBase(), "newName", newBase()) ~ "\n\n"d
                ~ trMsg("MOVE_MODULE_CHANGES", "module", _oldModule, "newModule", _newModule, "count", edits,
                    "files", _changes.length)
            : trMsg("RENAME_FILE_QUESTION", "name", oldBase(), "newName", newBase(), "module", _oldModule,
                "newModule", _newModule, "count", edits, "files", _changes.length);
        import std.algorithm : canFind;
        dstring[] notes;
        if (!_oldModule.canFind('.') && _changes.length) // only where other files import it
            notes ~= trMsg("RENAME_FILE_NO_PACKAGE", "module", _oldModule);
        if (notChanged)
            notes ~= trMsg("RENAME_FILE_NOT_CHANGED", "module", _oldModule, "count", notChanged);
        if (skipped)
            notes ~= trMsg("RENAME_FILE_SKIPPED", "count", skipped, "file", skippedFile);
        notes ~= otherFilesNote(_oldModule, findOther);
        if (projectFileMentions(projectFile))
            notes ~= trMsg("RENAME_FILE_PROJECT_FILE", "file", toUTF32(projectFile.baseName),
                    "name", oldBase());
        ask(message, notes);
    }

    /// for the question: how many of `otherFiles` import the module or package `name`, going by the edits `find` finds
    /// for a source; empty if none do
    protected dstring[] otherFilesNote(string name, scope ModuleEdits delegate(string source) find) {
        size_t count;
        string first;
        foreach (f; otherFiles) {
            DSourceEdit ed = editorOf(f);
            string text;
            try {
                text = currentText(f, ed);
            } catch (Exception e) {
                // swallowed: the file isn't changed anyway
                continue;
            }
            if (!find(ed ? text : withoutByteOrderMark(text)).edits.length)
                continue;
            if (!count++)
                first = f.baseName;
        }
        return count ? [trMsg("RENAME_FILE_OTHER_PROJECTS", "module", name, "count", count, "file", first)] : null;
    }

    /// for a move: true, with the error shown, if the module of the workspace file `f` (text `source`, empty if it
    /// can't be read) clashes with the new name (see moduleNamesClash)
    private bool newNameTaken(string f, string source) {
        import dlangide.ui.renamefolder : isPackageFile, moduleNameOf;
        string name = moduleNameOf(normalizedFileName(f), source, _allSourcePaths);
        if (!moduleNamesClash(name, _newModule, isPackageFile(f)))
            return false;
        showError(trMsg("MOVE_NAME_TAKEN", "name", _newModule, "file", toUTF32(f.baseName), "module", name));
        return true;
    }

    /// the question `message` with `notes` about what isn't changed, with the Rename (Move) and Cancel buttons
    protected void ask(dstring message, dstring[] notes) {
        if (onQuestion) {
            onQuestion(notes);
            return;
        }
        foreach (note; notes)
            message ~= "\n\n"d ~ note;
        _window.showMessageBox(UIString.fromId(titleId()), UIString.fromRaw(message),
                [okAction(), ACTION_CANCEL], 0, delegate(const Action result) {
                    if (result.id == okAction().id)
                        renameFiles();
                    return true;
                });
    }

    /**
        Creates the missing folders of `dir`, the new path's folder of a move, from the outermost one; remembered in
        `_createdFolders`. Returns false (reported, the folders created so far removed) if one can't be created.
    */
    protected bool createFolders(string dir) {
        import std.file : exists, mkdir;
        string[] missing;
        for (string d = dir; !exists(d); d = d.dirName) {
            missing ~= d;
            if (d.dirName == d)
                break;
        }
        foreach_reverse (d; missing) {
            try {
                mkdir(d);
            } catch (Exception e) {
                // swallowed: reported, nothing is moved
                showError(trMsg("MOVE_FOLDER_FAILED", "name", toUTF32(relativePath(d, _moveSourcePath)),
                        "error", e.msg));
                removeCreatedFolders();
                return false;
            }
            _createdFolders ~= d;
        }
        return true;
    }

    /// removes the folders `createFolders` created, after a failed move (they are empty again)
    protected void removeCreatedFolders() {
        import std.file : rmdir;
        foreach_reverse (d; _createdFolders) {
            try {
                rmdir(d);
            } catch (Exception e) {
                // swallowed: the folder stays (not empty: something was put into it meanwhile)
            }
        }
        _createdFolders = null;
    }

    /// true if the project file names the old file (e.g. as `mainSourceFile`): it is not changed
    protected bool projectFileMentions(string projectFile) {
        import std.file : readText;
        import std.path : relativePath;
        if (!projectFile.length)
            return false;
        try {
            return mentionsFile(readText(projectFile), relativePath(_oldPath, projectFile.dirName));
        } catch (Exception e) {
            // swallowed: no project file to read, no warning
            return false;
        }
    }

    /// true if the file is as it was scanned: an editor without unsaved edits or changes on disk, a file with the
    /// same bytes
    protected bool unchanged(ref FileChange c) {
        import dlangui.core.filewatch : FileChangeKind;
        try {
            if (c.editor) {
                if (c.editor.content.modified || c.editor.checkExternalChange() != FileChangeKind.unchanged
                        || c.editor.content.checkExternalChange() != FileChangeKind.unchanged)
                    return false;
            }
            return currentText(c.fileName, c.editor) == c.text;
        } catch (Exception e) {
            // swallowed: a file that can't be read now counts as changed (the message names it)
            return false;
        }
    }

    /// false (reported) if the file isn't as it was scanned, or its editor would damage it
    protected bool canChange(ref FileChange c) {
        immutable bool same = unchanged(c);
        if (same && !(c.editor && savingDamages(c.fileName)))
            return true;
        showError(trMsg(same ? "RENAME_DAMAGES" : "RENAME_FILE_CHANGED", "file", toUTF32(c.fileName.baseName)));
        return false;
    }

    /// the new text of a file (with its byte order mark if it had one), or false if an edit doesn't apply
    protected static bool newText(const ref FileChange c, out string result) {
        string text = c.editor ? c.text : withoutByteOrderMark(c.text);
        string bom = c.text[0 .. c.text.length - text.length];
        string edited;
        if (!applyTextEdits(text, c.edits, edited))
            return false;
        result = bom ~ edited;
        return true;
    }

    /// checks every file, renames the file, then changes the others
    protected void renameFiles() {
        import std.file : exists;
        import dlangui.core.filewatch : FileChangeKind;
        if (exists(_newPath)) { // created since the name was checked
            showError(existsMessage());
            return;
        }
        DSourceEdit ownEditor = editorOf(_oldPath);
        if (ownEditor) {
            if (ownEditor.content.modified) {
                showError(trMsg("RENAME_UNSAVED", "file", oldBase()));
                return;
            }
            // its text is saved under the new name: it must be the file's, also when the editors ignore changes
            // on disk (the editor's check then always says unchanged)
            if (ownEditor.checkExternalChange() != FileChangeKind.unchanged
                    || ownEditor.content.checkExternalChange() != FileChangeKind.unchanged) {
                showError(trMsg("RENAME_FILE_CHANGED", "file", oldBase()));
                return;
            }
            if (savingDamages(ownEditor.filename)) {
                showError(trMsg("RENAME_DAMAGES", "file", oldBase()));
                return;
            }
        }
        foreach (c; (_hasOwn ? [_own] : null) ~ _changes)
            if (!canChange(c))
                return;
        if (moving && !createFolders(_newPath.dirName))
            return;
        if (!renameOwnFile(ownEditor)) {
            removeCreatedFolders();
            return;
        }
        if (fileRenamed)
            fileRenamed(_oldPath, _newPath, ownEditor);
        size_t done;
        foreach (ref c; _changes) {
            if (c.editor ? !applyToEditor(c) || !c.editor.save() : !writeChange(c)) {
                // a failed save of an editor shows its own message; a failed edit (checked above) doesn't
                if (!c.editor || !c.editor.content.modified)
                    showError(trMsg("RENAME_WRITE_FAILED", "file", toUTF32(c.fileName.baseName), "done", done,
                            "files", _changes.length));
                return;
            }
            done++;
        }
    }

    /// the files to change, by their old names
    FileChange[] changes() { return (_hasOwn ? [_own] : null) ~ _changes; }

    /// calls `fileRenamed` after the rename of `renameAtOnce`
    protected void followRenamed(DSourceEdit[] editors) {
        fileRenamed(_oldPath, _newPath, editors.length ? editors[0] : null);
    }

    /**
        For an AI agent (#854), after `onQuestion`: changes and renames all or nothing. The files must have been scanned as they are on
        disk, without editors. `editors`: of the renamed file, or of the files in the renamed folder, without unsaved changes.
        `changeFiles` changes the text of all files or of none, and returns the error or null. Returns the error, or null.
    */
    string renameAtOnce(DSourceEdit[] editors,
            scope string delegate(string[] files, scope string delegate(string file, string text, out string error)) changeFiles) {
        import dlangui.core.filewatch : FileChangeKind;
        import std.file : exists, rename;
        import dlangide.ui.renamefolder : movedPath;
        if (exists(_newPath))
            return "Not changed: this exists already: " ~ _newPath;
        // their text is saved under the new name: it must be the file's, with all its characters
        foreach (ed; editors) {
            if (ed.content.checkExternalChange() != FileChangeKind.unchanged) {
                if (!exists(ed.filename) || !ed.content.reload())
                    return "Not changed: this file is open in DlangIDE, but it was deleted or can't be read. The user has to close it first: "
                        ~ ed.filename;
                ed.checkExternalChange(); // removes a message about the change
            }
            if (savingDamages(ed.filename))
                return "Not changed: this file is open in DlangIDE, and saving it would change it: it isn't valid UTF-8 or has mixed line endings."
                    ~ " The user has to close it first: " ~ ed.filename;
        }
        FileChange[string] byName;
        string[] names;
        foreach (c; changes) {
            byName[c.fileName] = c;
            names ~= c.fileName;
        }
        string error = changeFiles(names, (string file, string text, out string error) {
            string res;
            if (withoutByteOrderMark(byName[file].text) != text || !applyTextEdits(text, byName[file].edits, res))
                error = "it was changed just now. Try again";
            return res;
        });
        if (error)
            return error;
        string failed;
        bool renamed;
        foreach (ed; editors)
            if (ed.content.checkExternalChange() != FileChangeKind.unchanged) // it couldn't be loaded again after the change
                failed = "DlangIDE can't read this open file: " ~ ed.filename;
        dstring folderError;
        auto oldOnError = onError;
        onError = (dstring message) { folderError = message; };
        immutable bool hasFolder = !failed && createFolders(_newPath.dirName);
        onError = oldOnError;
        if (!hasFolder) {
            if (!failed)
                failed = toUTF8(folderError);
        } else {
            try {
                rename(_oldPath, _newPath);
                renamed = true;
            } catch (Exception e) {
                failed = e.msg;
                removeCreatedFolders();
            }
        }
        DSourceEdit[] moved;
        if (!failed)
            foreach (ed; editors) {
                if (!ed.saveQuietlyAs(movedPath(normalizedFileName(ed.filename), _oldPath, _newPath))) { // an editor has no other way to take a name
                    failed = "DlangIDE can't save this open file under its new name: " ~ ed.filename;
                    break;
                }
                moved ~= ed;
            }
        if (failed) {
            string kept; // what couldn't be changed back
            if (renamed) {
                try {
                    rename(_newPath, _oldPath);
                    removeCreatedFolders();
                } catch (Exception e) {
                    followRenamed(moved);
                    return "Renamed, but not all open editors follow: " ~ failed ~ ". It couldn't be changed back: " ~ e.msg;
                }
                foreach (ed; moved)
                    if (!ed.saveQuietlyAs(movedPath(normalizedFileName(ed.filename), _newPath, _oldPath)))
                        kept = ed.filename;
            }
            if (string error2 = changeFiles(names, (string file, string text, out string error) => withoutByteOrderMark(byName[file].text)))
                kept = error2;
            return (kept ? "Not renamed, but not everything could be changed back (" ~ kept ~ "): " : "Not changed: ") ~ failed;
        }
        followRenamed(moved);
        return null;
    }

    /// renames the file itself, with its own declaration changed; returns false (reported) with nothing changed
    protected bool renameOwnFile(DSourceEdit ownEditor) {
        import std.file : remove, rename;
        if (ownEditor) {
            // saved under the new name first, then the old file removed: a failed save leaves all as it was
            if (_hasOwn && !applyToEditor(_own)) {
                showError(trMsg("RENAME_FILE_CHANGED", "file", oldBase()));
                return false;
            }
            if (!ownEditor.save(_newPath)) { // shows its own message; the editor keeps the old file
                if (_hasOwn)
                    ownEditor.content.undo(this);
                return false;
            }
            try {
                remove(_oldPath);
            } catch (Exception e) {
                // swallowed: reported; the file and its editor have the new name, the old file is left
                showError(trMsg("RENAME_FILE_OLD_KEPT", "name", oldBase(), "newName", newBase(), "error", e.msg));
            }
            return true;
        }
        try {
            rename(_oldPath, _newPath);
        } catch (Exception e) {
            // swallowed: reported, nothing was changed
            showError(trMsg("RENAME_FILE_FAILED", "name", oldBase(), "error", e.msg));
            return false;
        }
        if (!_hasOwn)
            return true;
        FileChange moved = _own;
        moved.fileName = _newPath;
        if (writeChange(moved))
            return true;
        // the declaration couldn't be written: back to the old name
        try {
            rename(_newPath, _oldPath);
            showError(trMsg("RENAME_FILE_WRITE_FAILED", "name", newBase()));
        } catch (Exception e) {
            // swallowed: reported; the file keeps the new name with the old declaration
            showError(trMsg("RENAME_FILE_FAILED", "name", newBase(), "error", e.msg));
        }
        return false;
    }

    /// the edits of an editor as one change of its lines (one undo step); the caret stays where it is
    protected bool applyToEditor(ref FileChange c) {
        import std.array : split;
        import dlangui.core.editable : EditAction, EditOperation, TextPosition, TextRange;
        string edited;
        int first, last;
        if (!newText(c, edited) || !editedLines(c.text, c.edits, first, last))
            return false;
        // the edits are within lines: the line count stays
        dstring[] lines = toUTF32(edited).split("\n"d)[first .. last + 1];
        auto range = TextRange(TextPosition(first, 0),
                TextPosition(last, cast(int)c.editor.content.line(last).length));
        TextPosition caret = c.editor.caretPos;
        if (!c.editor.content.performOperation(new EditOperation(EditAction.Replace, range, lines), this))
            return false;
        c.editor.setCaretPos(caret.line, caret.pos, false);
        return true;
    }

    /// writes the edited text of a file that isn't open
    protected static bool writeChange(const ref FileChange c) {
        import dlangui.core.files : writeFileSafely;
        import dlangui.core.filewatch : FileState;
        string edited;
        if (!newText(c, edited))
            return false;
        FileState written;
        return writeFileSafely(c.fileName, cast(const(ubyte)[])edited, written);
    }
}

unittest {
    import std.path : buildPath;
    string src = buildPath("/p", "source");
    string oldModule, newModule;
    moduleNames(buildPath(src, "pkg", "util.d"), buildPath(src, "pkg", "tools.d"), null, [src], oldModule, newModule);
    assert(oldModule == "pkg.util" && newModule == "pkg.tools");
    // the innermost source folder
    moduleNames(buildPath(src, "pkg", "util.d"), buildPath(src, "pkg", "tools.d"), null, [src, buildPath(src, "pkg")], oldModule, newModule);
    assert(oldModule == "util" && newModule == "tools");
    // the declared name wins (a file not where its name says)
    moduleNames(buildPath(src, "util.d"), buildPath(src, "tools.di"), "lib.util", [src], oldModule, newModule);
    assert(oldModule == "lib.util" && newModule == "lib.tools");
    // a declared name unrelated to the file's: a plain rename
    moduleNames(buildPath(src, "app.d"), buildPath(src, "main.d"), "myproject.entry", [src], oldModule, newModule);
    assert(oldModule is null && newModule is null);
    // no module name for the new file: another extension, no identifier, dots
    foreach (name; ["util.txt", "my-util.d", "int.d", "a.b.d"]) {
        moduleNames(buildPath(src, "util.d"), buildPath(src, name), null, [src], oldModule, newModule);
        assert(oldModule == "util" && newModule is null, name);
    }
    // no module: another extension, outside the source folders, package.d
    foreach (path; [buildPath(src, "notes.txt"), buildPath("/p", "tools", "gen.d"),
            buildPath(src, "pkg", "package.d")]) {
        moduleNames(path, buildPath(path.dirName, "x.d"), null, [src], oldModule, newModule);
        assert(oldModule is null && newModule is null, path);
    }
    assert(mentionsFile(`{"mainSourceFile": "source/app.d"}`, buildPath("source", "app.d")));
    assert(mentionsFile(`{"mainSourceFile": "source\\app.d"}`, "source/app.d"));
    assert(mentionsFile(`mainSourceFile "source\app.d"`, "source/app.d"));
    assert(!mentionsFile(`{"mainSourceFile": "source/app2.d"}`, "source/app.d"));
    assert(!mentionsFile(`{"name": "x"}`, "source/app.d"));
    static bool changes(const(void)[] data) {
        return savingChanges(cast(ubyte[])data.dup);
    }
    foreach (text; ["", "a", "\n", "a\n\n", "a\nb\n", "a\nb", "a\r\nb\r\n", "a\r\nb", "\uFEFFa\r\n\u00FC\r\n"])
        assert(!changes(text), text);
    foreach (text; ["f\xFCr\n", "a\u2028b\n"]) // mixed line endings: only before DlangUI 0.33.1
        assert(changes(text), text);
    assert(!changes("\uFEFFa\r\nb\r\n"w) && !changes("\uFEFFa\nb\n"d) && changes("\uFEFFa\u2028b\n"w)); // UTF-16, UTF-32
    assert(!changes("\uFEFFa\r\nb"d));
}
