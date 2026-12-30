/**
    Rename Symbol (#759): one rename, from the search (shown in the References tab) to the question and the edits.
    The edits themselves are computed by `dlangide.tools.d.renamesymbol`.
*/
module dlangide.ui.rename;

import std.conv : to;
import std.path : baseName;
import std.utf : toUTF32, toUTF8;

import dlangui.core.events : Action;
import dlangui.core.i18n : UIString;
import dlangui.core.stdaction;
import dlangui.platforms.common.platform : Window;

import dlangide.tools.d.dcdinterface : FindReferencesCallbacks;
import dlangide.tools.d.dcdreferences : ReferenceTarget, SymbolReference, fileKey, sameFile;
import dlangide.ui.dsourceedit : DSourceEdit;
import dlangide.ui.messages : trMsg;
import dlangide.ui.renamefile : savingDamages;

/// the Rename button of the question
const Action ACTION_RENAME_SYMBOL_OK = new Action(StandardAction.Yes, "RENAME_BUTTON"c);

/// the occurrences of a rename in one file
struct RenameFile {
    string fileName;
    SymbolReference[] references;
}

/**
    The occurrences to rename, by file in the order found: the references that resolve to the declaration, and the
    declaration's own name; each once, and only in `workspaceFiles` (by `fileKey`). Not renamed: `unresolved` counts
    the identifiers with the name that resolve to nothing, `outside` the occurrences in other files (the search also
    reads the current editor's file, which may be in no project).
*/
RenameFile[] renameOccurrences(const(SymbolReference)[] references, const ref ReferenceTarget target,
        const bool[string] workspaceFiles, out size_t unresolved, out size_t outside) {
    RenameFile[] files;
    size_t[string] fileIndex;
    bool[string] seen;
    foreach (r; references) {
        bool declaration = r.offset == target.offset && sameFile(r.fileName, target.fileName);
        if (!r.resolved && !declaration) {
            unresolved++;
            continue;
        }
        string key = fileKey(r.fileName);
        string refKey = key ~ ":" ~ r.offset.to!string;
        if (refKey in seen)
            continue; // posted twice
        seen[refKey] = true;
        if (key !in workspaceFiles) {
            outside++;
            continue;
        }
        if (size_t* i = key in fileIndex) {
            files[*i].references ~= r;
        } else {
            fileIndex[key] = files.length;
            files ~= RenameFile(r.fileName, [r]);
        }
    }
    return files;
}

/// the number of occurrences in all files
size_t occurrenceCount(const(RenameFile)[] files) {
    size_t n;
    foreach (f; files)
        n += f.references.length;
    return n;
}

/// true if the occurrences contain the declaration's own name: else DCD's declaration isn't an identifier with
/// the name (a module, for a name in an import), and renaming the uses would leave it behind
bool containsDeclaration(const(RenameFile)[] files, const ref ReferenceTarget target) {
    foreach (f; files)
        if (sameFile(f.fileName, target.fileName))
            foreach (r; f.references)
                if (r.offset == target.offset)
                    return true;
    return false;
}

/**
    One Rename Symbol: the search's callbacks for the References tab are wrapped by `callbacks`; when the search
    ends, the rename asks and renames. Nothing happens if the search is stopped or replaced: its `onFinished` then
    never comes.
*/
class SymbolRename {
    protected Window _window;
    protected string _newName;
    /// fileKey of the files that may be written: the workspace's projects' D files
    protected bool[string] _workspaceFiles;
    protected bool _found;
    protected ReferenceTarget _target;
    protected SymbolReference[] _references;
    /// files the search could not read or parse: uses there are not renamed
    protected string[] _skipped;

    /// the editor of an open file, or null
    DSourceEdit delegate(string fileName) editorOf;
    /// shows the result line, in the References tab (its rows stay, for the unresolved ones)
    void delegate(dstring text) showResult;

    this(Window window, string newName, const(string)[] workspaceFiles) {
        _window = window;
        _newName = newName;
        foreach (f; workspaceFiles)
            _workspaceFiles[fileKey(f)] = true;
    }

    @property string newName() const { return _newName; }

    /// the References tab's callbacks, with the rename's own steps added
    FindReferencesCallbacks callbacks(FindReferencesCallbacks panel) {
        FindReferencesCallbacks res;
        res.onTarget = delegate(bool found, ReferenceTarget target, int declarationLine) {
            _found = found;
            _target = target;
            if (panel.onTarget)
                panel.onTarget(found, target, declarationLine);
        };
        res.onProgress = delegate(SymbolReference[] references, size_t done, size_t total) {
            _references ~= references;
            if (panel.onProgress)
                panel.onProgress(references, done, total);
        };
        res.onSkipped = delegate(string fileName) {
            _skipped ~= fileName;
            if (panel.onSkipped)
                panel.onSkipped(fileName);
        };
        res.onFinished = delegate() {
            if (panel.onFinished)
                panel.onFinished();
            searchFinished();
        };
        return res;
    }

    protected void showError(dstring message) {
        if (_window)
            _window.showMessageBox(UIString.fromId("RENAME_SYMBOL_TITLE"c), UIString.fromRaw(message));
    }

    /// the search is complete: checks the declaration, then asks
    protected void searchFinished() {
        if (!_found)
            return; // the References tab says so
        string declarationFile = toUTF8(_target.fileName.baseName);
        if (fileKey(_target.fileName) !in _workspaceFiles) {
            showError(trMsg("RENAME_OUTSIDE_WORKSPACE", "name", _target.name, "file", declarationFile));
            return;
        }
        size_t unresolved, outside;
        RenameFile[] files = renameOccurrences(_references, _target, _workspaceFiles, unresolved, outside);
        if (!containsDeclaration(files, _target)) {
            showError(trMsg("RENAME_NOT_DECLARATION", "name", _target.name, "file", declarationFile));
            return;
        }
        dstring message = trMsg("RENAME_QUESTION", "name", _target.name, "newName", _newName,
                "count", occurrenceCount(files), "files", files.length);
        if (unresolved)
            message ~= "\n\n"d ~ trMsg("RENAME_UNRESOLVED", "name", _target.name, "count", unresolved);
        if (outside)
            message ~= "\n\n"d ~ trMsg("RENAME_OUTSIDE_FILES", "count", outside);
        if (_skipped.length)
            message ~= "\n\n"d ~ trMsg("RENAME_SKIPPED", "count", _skipped.length,
                    "file", toUTF32(_skipped[0].baseName));
        size_t conflicts = conflictCount(files);
        if (conflicts)
            message ~= "\n\n"d ~ trMsg("RENAME_CONFLICT", "newName", _newName, "files", conflicts);
        _window.showMessageBox(UIString.fromId("RENAME_SYMBOL_TITLE"c), UIString.fromRaw(message),
                [ACTION_RENAME_SYMBOL_OK, ACTION_CANCEL], 0, delegate(const Action result) {
                    if (result.id == ACTION_RENAME_SYMBOL_OK.id)
                        rename(files, unresolved);
                    return true;
                });
    }

    /// the number of files that already have an identifier with the new name
    protected size_t conflictCount(const(RenameFile)[] files) {
        import dlangide.tools.d.renamesymbol : hasIdentifier;
        import dlangide.tools.d.dcdreferences : withoutByteOrderMark;
        size_t n;
        foreach (f; files) {
            string text;
            if (DSourceEdit ed = editorOf(f.fileName)) {
                text = toUTF8(ed.content.text);
            } else {
                try {
                    import std.file : readText;
                    text = withoutByteOrderMark(readText(f.fileName));
                } catch (Exception e) {
                    // swallowed: a file that can't be read now fails the check before renaming, with a message
                    continue;
                }
            }
            if (hasIdentifier(text, _newName))
                n++;
        }
        return n;
    }

    /// a planned change of one file: either an editor's lines or a file's new content
    protected static struct Change {
        string fileName;
        DSourceEdit editor;
        import dlangide.tools.d.renamesymbol : LinesEdit;
        LinesEdit edit;
        imported!"dlangui.core.editable".TextPosition[] positions;
        string content;
    }

    /**
        Checks every occurrence (the old name still at its place, in the editor or on disk), then changes the files:
        editors get one edit each and are saved, the other files are written. Nothing is changed if a check fails.
    */
    protected void rename(RenameFile[] files, size_t unresolved) {
        import dlangui.core.filewatch : FileChangeKind;
        import dlangui.core.editable : TextPosition;
        import dlangide.tools.d.renamesymbol : renameInLines, renameInText;
        string oldName = _target.name;
        Change[] changes;
        foreach (f; files) {
            Change c;
            c.fileName = f.fileName;
            dstring file = toUTF32(f.fileName.baseName);
            if (DSourceEdit ed = editorOf(f.fileName)) {
                // the search read the file as saved: unsaved edits, or a change on disk the editor hasn't taken,
                // would be mixed with the rename by saving it
                if (ed.content.modified) {
                    showError(trMsg("RENAME_UNSAVED", "file", file));
                    return;
                }
                // the editor's check lets it react (message, reload) but always says unchanged when the editors
                // ignore changes; the content's check compares with the file in any mode
                if (ed.checkExternalChange() != FileChangeKind.unchanged
                        || ed.content.checkExternalChange() != FileChangeKind.unchanged) {
                    showError(trMsg("RENAME_FILE_CHANGED", "file", file));
                    return;
                }
                if (savingDamages(f.fileName)) {
                    showError(trMsg("RENAME_DAMAGES", "file", file));
                    return;
                }
                dstring[] lines;
                foreach (i; 0 .. ed.content.length)
                    lines ~= ed.content.line(i);
                foreach (r; f.references)
                    c.positions ~= TextPosition(r.line, r.column);
                TextPosition bad;
                if (!renameInLines(lines, c.positions, toUTF32(oldName), toUTF32(_newName), c.edit, bad)) {
                    showError(trMsg("RENAME_FILE_CHANGED", "file", file));
                    return;
                }
                c.editor = ed;
            } else {
                string text;
                try {
                    import std.file : read;
                    text = cast(string)read(f.fileName);
                } catch (Exception e) {
                    // swallowed: reported, nothing is renamed
                    showError(trMsg("RENAME_FILE_CHANGED", "file", file));
                    return;
                }
                size_t[] offsets;
                foreach (r; f.references)
                    offsets ~= r.offset;
                size_t badOffset;
                if (!renameInText(text, offsets, oldName, _newName, c.content, badOffset)) {
                    showError(trMsg("RENAME_FILE_CHANGED", "file", file));
                    return;
                }
            }
            changes ~= c;
        }
        size_t done;
        foreach (ref c; changes) {
            if (!(c.editor ? applyToEditor(c, oldName.length) : writeFile(c))) {
                if (!c.editor) // an editor shows its own save error
                    showError(trMsg("RENAME_WRITE_FAILED", "file", toUTF32(c.fileName.baseName), "done", done,
                            "files", changes.length));
                showResult(trMsg("RENAME_PARTIAL", "name", oldName, "newName", _newName,
                        "done", done, "files", changes.length));
                return;
            }
            done++;
        }
        dstring result = trMsg("RENAME_DONE", "name", oldName, "newName", _newName,
                "count", occurrenceCount(files), "files", files.length);
        if (unresolved)
            result ~= " — "d ~ trMsg("RENAME_DONE_UNRESOLVED", "count", unresolved);
        showResult(result);
    }

    /// one edit of the editor's lines (one undo step), the caret kept at its text, then saved
    protected bool applyToEditor(ref Change c, size_t oldLength) {
        import dlangui.core.editable : EditAction, EditOperation, TextPosition, TextRange;
        import dlangide.tools.d.renamesymbol : renamedPosition;
        DSourceEdit ed = c.editor;
        TextPosition caret = renamedPosition(ed.caretPos, c.positions, oldLength, _newName.toUTF32.length);
        auto range = TextRange(TextPosition(c.edit.firstLine, 0),
                TextPosition(c.edit.lastLine, cast(int)ed.content.line(c.edit.lastLine).length));
        // another source than the editor: it keeps its caret (moved below) instead of going to the edit's end
        if (!ed.content.performOperation(new EditOperation(EditAction.Replace, range, c.edit.lines), this))
            return false;
        ed.setCaretPos(caret.line, caret.pos, false);
        return ed.save();
    }

    /// writes a file that isn't open, as one write (a temporary file, then renamed over it)
    protected static bool writeFile(ref Change c) {
        import dlangui.core.files : writeFileSafely;
        import dlangui.core.filewatch : FileState;
        FileState written;
        return writeFileSafely(c.fileName, cast(const(ubyte)[])c.content, written);
    }
}

unittest {
    ReferenceTarget target = {name: "foo", fileName: "/p/a.d", offset: 5};
    SymbolReference decl = {fileName: "/p/a.d", offset: 5, resolved: false, isDeclaration: true};
    SymbolReference use1 = {fileName: "/p/a.d", offset: 40, resolved: true};
    SymbolReference other = {fileName: "/p/b.d", offset: 7, resolved: true};
    SymbolReference unknown = {fileName: "/p/b.d", offset: 20, resolved: false};
    SymbolReference loose = {fileName: "/elsewhere/c.d", offset: 3, resolved: true};
    bool[string] workspace = [fileKey("/p/a.d"): true, fileKey("/p/b.d"): true];
    size_t unresolved, outside;
    // the declaration's own name counts also if DCD doesn't resolve it; posted twice: once; a file outside the
    // workspace's projects (the current editor's) is not renamed
    RenameFile[] files = renameOccurrences([decl, use1, other, unknown, use1, loose], target, workspace, unresolved,
            outside);
    assert(unresolved == 1 && outside == 1 && files.length == 2 && occurrenceCount(files) == 3);
    assert(files[0].fileName == "/p/a.d" && files[0].references.length == 2 && files[1].references[0].offset == 7);
    assert(containsDeclaration(files, target));
    // without the declaration's name (a module in an import): not renamed
    files = renameOccurrences([use1, other], target, workspace, unresolved, outside);
    assert(!containsDeclaration(files, target));
}
