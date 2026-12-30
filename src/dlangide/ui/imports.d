/// Organize imports, Add missing import and Sort imports in the editor (#902). They change the text of the editor, not the file
module dlangide.ui.imports;

import ddc.lexer.tokenizer : isIdentMiddleChar;
import dlangide.tools.d.dcdinterface;
import dlangide.tools.d.importedit;
import dlangide.tools.d.importsearch;
import dlangide.tools.d.renamesymbol : LinesEdit;
import dlangide.ui.dsourceedit : DSourceEdit;
import dlangide.ui.messages : trMsg;
import dlangui;
import std.algorithm : startsWith;
import std.utf : toUTF8, toUTF32;

/// where the module for a name is searched
struct ImportSources {
    /// the D files of the projects that have the file, and the file itself
    string[] files;
    string[] importPaths;
    /// D files of libraries that aren't in `importPaths`
    string[] libraryFiles;
    /// the text of files with unsaved changes, by `fileKey`
    string[string] texts;
}

/// used in the UI thread
final class ImportCommands {
    private enum string MESSAGE = "IMPORTS_MESSAGE";
    /// the editor of a tab, if it is still the current one, or null
    private DSourceEdit delegate(string tabId) _editorOf;
    private ImportSources delegate(DSourceEdit editor) _sourcesOf;
    private DCDInterface delegate() _dcd;
    private DCDTask _task;

    this(DSourceEdit delegate(string tabId) editorOf, ImportSources delegate(DSourceEdit editor) sourcesOf, DCDInterface delegate() dcd) {
        _editorOf = editorOf;
        _sourcesOf = sourcesOf;
        _dcd = dcd;
    }

    /// stops the search
    void cancel() {
        if (_task)
            _task.cancel();
        _task = null;
    }

    /// adds an import for the name at the caret if no declaration of it is known, and sorts the imports, as one step for Undo
    void organize(DSourceEdit editor) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        if (!begin(editor))
            return;
        dstring name = nameAtCaret(editor);
        if (!name.length) {
            finish(editor, null, null, true);
            return;
        }
        string content = textOf(editor);
        TextPosition end = editor.caretPos;
        dstring line = editor.content.line(end.line);
        while (end.pos < line.length && isIdentMiddleChar(line[end.pos]))
            end.pos++;
        immutable MemberName member = memberName(line[0 .. end.pos], line[end.pos .. $], name);
        if (member == MemberName.builtIn) {
            finish(editor, null, null, true);
            return;
        }
        string tabId = editor.id;
        immutable size_t offset = offsetOf(editor, end);
        const context = editor.completionContext;
        editor.showMessageLater(MESSAGE, trMsg("IMPORT_SEARCHING", "name", name));
        // a local variable, for example, can have the name of a function of a library
        _task = _dcd().goToDefinition(editor.window, _sourcesOf(editor).importPaths, editor.filename, content,
            cast(int)offset, (FindDeclarationResultSet found) {
                _task = null;
                DSourceEdit ed = _editorOf(tabId);
                if (!ed)
                    return;
                immutable bool isKnown = found.result == DCDResult.SUCCESS;
                if (isKnown && found.fileName.startsWith("stdin")) // in this file
                    finish(ed, null, null, true);
                else // DCD also finds members of types, and names that only a function of an imported module imports
                    search(ed, name, true, member == MemberName.any, context,
                        (const ImportSearch m) => isKnown && (!m.isDeclaredIn(normalizedFileName(found.fileName))
                            || isImportedAt(content, offset, name.toUTF8, (string module_) => m.offers(module_))));
            });
    }

    /// adds an import for the name at the caret
    void addMissing(DSourceEdit editor) {
        if (!begin(editor))
            return;
        dstring name = nameAtCaret(editor);
        if (name.length)
            search(editor, name, false, false, editor.completionContext, null);
        else
            editor.showBriefMessage(MESSAGE, UIString.fromId("IMPORT_NO_NAME"c).value);
    }

    void sort(DSourceEdit editor) {
        if (begin(editor))
            finish(editor, null, null, true);
    }

    private bool begin(DSourceEdit editor) {
        cancel();
        editor.hideBriefMessage();
        return editor.isDSourceFile && !editor.readOnly;
    }

    /// empty for a keyword, in a comment or string, and in an import
    private static dstring nameAtCaret(DSourceEdit editor) {
        import dlangide.tools.d.renamesymbol : isIdentifierName;
        dstring name = editor.identifierAtCaret;
        if (!name.length || !isIdentifierName(name.toUTF8) || editor.isInCommentOrString(editor.caretPos))
            return null;
        try {
            return needsNoImport(textOf(editor), offsetOf(editor, editor.caretPos)) ? null : name;
        } catch (Exception e) {
            return name; // half-typed code that the parser can't read: reported when the import is added
        }
    }

    /// `organizing`: sorts, too, and says nothing if no module has the name. `asking`: the user has to choose also if there is only one.
    /// `context`: where the command was given. `isKnown`: whether the name needs no import, or null
    private void search(DSourceEdit editor, dstring name, bool organizing, bool asking, const DSourceEdit.CompletionContext context,
            bool delegate(const ImportSearch search) isKnown) {
        import dlangide.tools.d.dcdreferences : fileKey, normalizedFileName;
        string tabId = editor.id;
        ImportSources sources = _sourcesOf(editor);
        editor.showMessageLater(MESSAGE, trMsg("IMPORT_SEARCHING", "name", name));
        FindImportCallbacks callbacks = {texts: sources.texts};
        callbacks.onFound = (ImportCandidates found, ImportSearch search) {
            _task = null;
            DSourceEdit ed = _editorOf(tabId);
            if (!ed)
                return;
            ed.hideBriefMessage();
            if (!found.modules.length || (isKnown && isKnown(search))) {
                if (organizing)
                    finish(ed, null, null, true);
                else
                    ed.showBriefMessage(MESSAGE, reasonOf(name, found));
                return;
            }
            if (found.modules.length == 1 && !asking) {
                finish(ed, found.modules[0], name.toUTF8, organizing);
                return;
            }
            // the user types or works elsewhere: the list would take the keys
            if (!ed.isCompletionContextCurrent(context)) {
                ed.showBriefMessage(MESSAGE, trMsg("IMPORT_SEVERAL", "name", name));
                return;
            }
            bool[string] own;
            foreach (f; sources.files)
                own[fileKey(f)] = true;
            string[] modules = ownFirst(found.modules, m => (fileKey(normalizedFileName(search.fileOf(m))) in own) !is null);
            dstring[] labels;
            foreach (m; modules)
                labels ~= m.toUTF32;
            ed.showChoicePopup(labels, (size_t index) {
                if (DSourceEdit chosen = _editorOf(tabId))
                    finish(chosen, modules[index], name.toUTF8, organizing);
            });
        };
        _task = _dcd().findImport(editor.window, sources.importPaths, sources.files ~ sources.libraryFiles, name.toUTF8,
            normalizedFileName(editor.filename), callbacks);
    }

    /// `moduleName`: to import, or null
    private void finish(DSourceEdit editor, string moduleName, string name, bool sorting) {
        import std.array : split;
        import std.string : strip;
        string text = textOf(editor);
        string changed = text, added = text;
        dstring message;
        try {
            if (moduleName.length) {
                ImportEdit edit = addImport(text, moduleName, name, false);
                if (edit.error) {
                    editor.showBriefMessage(MESSAGE, UIString.fromId("IMPORTS_NOT_CHANGED"c).value);
                    return;
                }
                if (edit.text) {
                    changed = added = edit.text;
                    message = trMsg("IMPORT_ADDED", "import", changed.split('\n')[edit.line].strip);
                } else
                    message = trMsg("IMPORT_ALREADY", "name", name, "module", moduleName);
            }
            if (sorting) {
                ImportEdit edit = sortImports(changed);
                if (edit.error) {
                    editor.showBriefMessage(MESSAGE, UIString.fromId("IMPORTS_NOT_CHANGED"c).value);
                    return;
                }
                if (edit.text)
                    changed = edit.text;
                if (!message.length)
                    message = UIString.fromId(edit.text ? "IMPORTS_SORTED"c : "IMPORTS_SORTED_ALREADY"c).value;
            }
        } catch (Exception e) {
            // half-typed code that the parser can't read: reported, nothing is changed
            editor.showBriefMessage(MESSAGE, UIString.fromId("IMPORTS_NOT_CHANGED"c).value);
            return;
        }
        if (changed != text)
            apply(editor, added, changed);
        editor.showBriefMessage(MESSAGE, message);
    }

    /// one step for Undo, if there is no code between the changed imports; the caret and the selection stay at their text.
    /// `added`: with the new import, but not sorted
    private void apply(DSourceEdit editor, string added, string changed) {
        import dlangui.core.editable : EditAction, EditOperation;
        import std.array : split;
        dstring[] lines;
        foreach (i; 0 .. editor.content.length)
            lines ~= editor.content.line(i);
        LineShift shift;
        LinesEdit[] edits = importEdits(lines, added.toUTF32.split('\n'), changed.toUTF32.split('\n'), shift);
        TextPosition caret = shift.moved(editor.caretPos);
        TextRange selection = editor.selectionRange;
        selection = TextRange(shift.moved(selection.start), shift.moved(selection.end));
        // as if another one than the editor changes it: the editor doesn't move the caret to the end of the change.
        // The last one first: the lines above it keep their numbers
        foreach_reverse (ref edit; edits)
            editor.content.performOperation(new EditOperation(EditAction.Replace, rangeOf(edit, lines), textFor(edit, lines)), this);
        editor.selectionRange = selection;
        editor.setCaretPos(caret.line, caret.pos, false);
    }
}

/// what a name after a '.' can be; only looked at if DCD doesn't know it
private enum MemberName {
    /// not after a '.'
    none,
    /// a member, or a function that needs an import: `text.strip`
    any,
    /// `int.max`, `list.length`
    builtIn
}

/// `before`: the line up to the end of `name`
private MemberName memberName(dstring before, dstring after, dstring name) {
    import std.algorithm : canFind, endsWith;
    import std.string : stripLeft, stripRight;
    static immutable dstring[] BUILT_IN = ["alignof", "classinfo", "dig", "dup", "epsilon", "funcptr", "idup", "im", "infinity", "init",
        "keys", "length", "mangleof", "mant_dig", "max", "max_10_exp", "max_exp", "min", "min_10_exp", "min_exp", "min_normal", "nan",
        "offsetof", "outer", "ptr", "re", "sizeof", "stringof", "tupleof", "values"];
    dstring left = before[0 .. $ - name.length].stripRight;
    if (!left.endsWith("."d) || left.endsWith(".."d)) // a range: 0 .. count
        return MemberName.none;
    return BUILT_IN.canFind(name) && !after.stripLeft.startsWith("("d) ? MemberName.builtIn : MemberName.any;
}

private string textOf(DSourceEdit editor) {
    import std.array : appender;
    auto res = appender!string;
    foreach (i; 0 .. editor.content.length) {
        if (i)
            res ~= '\n';
        res ~= editor.content.line(i).toUTF8;
    }
    return res[];
}

/// in `textOf`
private size_t offsetOf(DSourceEdit editor, TextPosition position) {
    size_t res;
    foreach (i; 0 .. position.line)
        res += editor.content.line(i).toUTF8.length + 1;
    dstring line = editor.content.line(position.line);
    return res + line[0 .. position.pos < line.length ? position.pos : $].toUTF8.length;
}

private dstring reasonOf(dstring name, const ImportCandidates found) {
    import std.array : join;
    if (found.isDeclared)
        return trMsg("IMPORT_DECLARED", "name", name);
    if (found.importedFrom.length)
        return trMsg("IMPORT_ALREADY", "name", name, "module", found.importedFrom);
    if (found.hidden.length)
        return trMsg("IMPORT_PRIVATE", "name", name, "modules", found.hidden.join(", "));
    return trMsg("IMPORT_NOT_FOUND", "name", name);
}

/// the modules of the workspace's projects before those of libraries, else in the same order
private string[] ownFirst(const(string)[] modules, scope bool delegate(string) isOwn) {
    string[] own, others;
    foreach (m; modules)
        (isOwn(m) ? own : others) ~= m;
    return own ~ others;
}

/// what makes `lines` to `newLines`: from `firstLine` to `lastLine`. `lastLine` is before `firstLine` if lines are only added
private LinesEdit changedLines(const(dstring)[] lines, dstring[] newLines) {
    size_t shorter = lines.length < newLines.length ? lines.length : newLines.length;
    size_t first, same;
    while (first < shorter && lines[first] == newLines[first])
        first++;
    while (same < shorter - first && lines[$ - 1 - same] == newLines[$ - 1 - same])
        same++;
    return LinesEdit(cast(int)first, cast(int)(lines.length - same) - 1, newLines[first .. $ - same]);
}

/// lines from `firstLine` have moved down
private struct LineShift {
    int firstLine;
    int count;

    TextPosition moved(TextPosition p) const {
        return TextPosition(p.line >= firstLine ? p.line + count : p.line, p.pos);
    }
}

/// what makes `lines` to `newLines`, from top to bottom: more than one if there is code between the changed imports, so that
/// breakpoints in it stay. `added` has the new import, and `newLines` its lines, sorted
private LinesEdit[] importEdits(const(dstring)[] lines, dstring[] added, dstring[] newLines, out LineShift shift) {
    import std.algorithm : all, canFind;
    import std.string : strip;
    if (added.length > lines.length)
        shift = LineShift(changedLines(lines, added).firstLine, cast(int)(added.length - lines.length));
    LinesEdit[] res;
    int oldEnd, newEnd; // after the last edit
    void add(int oldFirst, int oldNext, int newFirst, int newNext) {
        if (res.length && newLines[newEnd .. newFirst].all!(line => !line.strip.length || line.canFind("import"d))) {
            res[$ - 1].lastLine = oldNext - 1;
            res[$ - 1].lines ~= newLines[newEnd .. newNext];
        } else
            res ~= LinesEdit(oldFirst, oldNext - 1, newLines[newFirst .. newNext]);
        oldEnd = oldNext;
        newEnd = newNext;
    }
    foreach (int i; 0 .. cast(int)lines.length + 1) {
        if (shift.count && i == shift.firstLine)
            add(i, i, i, i + shift.count);
        if (i == lines.length)
            break;
        immutable int n = shift.moved(TextPosition(i, 0)).line;
        if (lines[i] != newLines[n])
            add(i, i + 1, n, n + 1);
    }
    return res;
}

/// the text that is replaced. Added lines begin at the start of a line, so that bookmarks and breakpoints below move with their lines
private TextRange rangeOf(const ref LinesEdit edit, const(dstring)[] lines) {
    if (edit.lastLine + 1 < lines.length)
        return TextRange(TextPosition(edit.firstLine, 0), TextPosition(edit.lastLine + 1, 0));
    if (edit.firstLine < lines.length)
        return TextRange(TextPosition(edit.firstLine, 0), TextPosition(edit.lastLine, cast(int)lines[$ - 1].length));
    auto end = TextPosition(cast(int)lines.length - 1, cast(int)lines[$ - 1].length);
    return TextRange(end, end);
}

/// for `rangeOf`
private dstring[] textFor(LinesEdit edit, const(dstring)[] lines) {
    if (edit.lastLine + 1 < lines.length)
        return edit.lines ~ ""d;
    return edit.firstLine < lines.length ? edit.lines : ""d ~ edit.lines;
}

unittest {
    import std.algorithm : canFind;
    assert(ownFirst(["a", "b", "c", "d"], m => m == "b" || m == "d") == ["b", "d", "a", "c"]);

    static void check(dstring text, dstring added, dstring changed, int[2][] places) {
        import std.array : split;
        const(dstring)[] lines = text.split('\n');
        dstring[] newLines = changed.split('\n');
        LineShift shift;
        LinesEdit[] edits = importEdits(lines, added.split('\n'), newLines, shift);
        assert(edits.length == places.length);
        const(dstring)[] res = lines;
        foreach_reverse (i, edit; edits) {
            assert([edit.firstLine, edit.lastLine] == places[i]);
            TextRange r = rangeOf(edit, lines);
            dstring[] replaced = textFor(edit, lines).dup;
            replaced[0] = res[r.start.line][0 .. r.start.pos] ~ replaced[0];
            replaced[$ - 1] ~= res[r.end.line][r.end.pos .. $];
            res = res[0 .. r.start.line] ~ replaced ~ res[r.end.line + 1 .. $];
        }
        assert(res == newLines);
        foreach (i, line; lines)
            if (line == "x")
                assert(newLines[shift.moved(TextPosition(cast(int)i, 0)).line] == "x");
    }
    check("a\nc\nx\n", "a\nb\nc\nx\n", "a\nb\nc\nx\n", [[1, 0]]);
    check("x", "b\n\nx", "b\n\nx", [[0, -1]]);
    check("a", "a\nb", "a\nb", [[1, 0]]);
    check("m\nc\nb\nx", "m\nc\nb\nx", "m\nb\nc\nx", [[1, 2]]);
    check("m\nc\nb", "m\nc\nb", "m\nb\nc", [[1, 2]]);
    check("m\nc\nimport b;\nx", "m\nc\nimport b;\na\nx", "m\na\nimport b;\nc\nx", [[1, 2]]);
    // groups: one step; code between them: breakpoints there move with it
    check("c\nb\n\nimport d;\nf\ne\nx", "a\nc\nb\n\nimport d;\nf\ne\nx", "a\nb\nc\n\nimport d;\ne\nf\nx", [[0, 5]]);
    check("b\nx\nd\nc\n", "a\nb\nx\nd\nc\n", "a\nb\nx\nc\nd\n", [[0, -1], [2, 3]]);

    assert(memberName("strip"d, "(s)"d, "strip"d) == MemberName.none && memberName("0 .. count"d, ""d, "count"d) == MemberName.none);
    assert(memberName("s.strip"d, ";"d, "strip"d) == MemberName.any && memberName("a.max"d, " (b)"d, "max"d) == MemberName.any);
    assert(memberName("int.max"d, ";"d, "max"d) == MemberName.builtIn);

    assert(reasonOf("x"d, ImportCandidates(true)) != reasonOf("x"d, ImportCandidates.init));
}
