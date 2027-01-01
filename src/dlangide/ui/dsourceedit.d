module dlangide.ui.dsourceedit;

import dlangui.core.logger;
import dlangui.core.signals;
import dlangui.graphics.drawbuf;
import dlangui.widgets.widget;
import dlangui.widgets.editors;
import dlangui.widgets.srcedit;
import dlangui.widgets.menu;
import dlangui.widgets.popup;
import dlangui.widgets.controls;
import dlangui.widgets.scroll;
import dlangui.core.xmlsyntax : XMLSyntaxSupport;
import dlangide.tools.inisyntax : IniSyntaxSupport;
import dlangide.tools.sdlsyntax : SdlSyntaxSupport;
import dlangui.dml.dmlhighlight;

import ddc.lexer.textsource;
import ddc.lexer.exceptions;
import ddc.lexer.tokenizer;

import dlangide.workspace.workspace;
import dlangide.workspace.project;
import dlangide.ui.autobrackets;
import dlangide.ui.errorspanel : BuildIssue, columnToIndex, ColumnUnit, issuesText, lineAfterEdits, underlinedRange;
import dlangide.ui.commands;
import dlangide.ui.settings;
import dlangide.tools.d.dietsyntax;
import dlangide.tools.d.dsyntax;
import dlangide.tools.d.renamesymbol : LinesEdit;
import dlangide.tools.editortool;
import ddebug.common.debugger;

import std.algorithm;
import std.utf : toUTF32;
import dlangui.core.types : toUTF8;

interface BreakpointListChangeListener {
    /// the breakpoints of the file `filename` (full path) changed: `breakpoints` are all of them; `sourceFile` is its
    /// project item, null if it has none (#690)
    void onBreakpointListChanged(ProjectSourceFile sourceFile, string filename, Breakpoint[] breakpoints);
}

interface BookmarkListChangeListener {
    /// the bookmarks of the file `filename` (full path) changed: `bookmarks` are all of them; `sourceFile` is its
    /// project item, null if it has none (#699)
    void onBookmarkListChanged(ProjectSourceFile sourceFile, string filename, EditorBookmark[] bookmarks);
}

/// the lines breakpoints and bookmarks have in the saved file, to put them back when the text's changes are
/// discarded (#708)
struct SavedMarkLines {
    /// the line in the saved file of each breakpoint (by its `Breakpoint`) and bookmark (by its icon)
    private int[Object] _lines;
    /// marks removed with their lines since
    private LineIcon[] _removed;

    private static bool isMark(LineIcon icon) {
        return icon.type == LineIconType.breakpoint || icon.type == LineIconType.bookmark;
    }

    /// a breakpoint's icon is made again for the same `Breakpoint` (`setBreakpointList`); a bookmark is its icon
    private static Object key(LineIcon icon) {
        return icon.type == LineIconType.breakpoint && icon.objectParam ? icon.objectParam : icon;
    }

    /// the marks of `icons` are as in the saved file (loaded, saved, or set while the text is unmodified)
    void remember(ref LineIcons icons) {
        _lines = null;
        _removed = null;
        foreach (i; 0 .. icons.length) {
            LineIcon icon = icons[i];
            if (isMark(icon))
                _lines[key(icon)] = icon.line;
        }
    }

    /// an edit removed `removed` with their lines
    void removedByEdit(LineIcon[] removed) {
        foreach (icon; removed)
            if (isMark(icon) && key(icon) in _lines)
                _removed ~= icon;
    }

    /// the breakpoints of an AI agent's debug session (#807), which has ended, don't come back
    void forgetTemporary() {
        import std.algorithm : filter;
        import std.array : array;
        static bool temporary(Object o) {
            auto bp = cast(Breakpoint)o;
            return bp && bp.isTemporary;
        }
        foreach (o; _lines.keys.filter!temporary.array)
            _lines.remove(o);
        _removed = _removed.filter!(icon => !temporary(key(icon))).array;
    }

    /// puts the marks of the saved file back to their lines, also those removed with their lines; marks set since
    /// keep their line unless one of the file's of the same kind goes there; marks the user removed stay removed;
    /// sets which kinds changed
    void restore(ref LineIcons icons, out bool breakpoints, out bool bookmarks) {
        LineIcon[] restored;
        for (int i = cast(int)icons.length - 1; i >= 0; i--) {
            LineIcon icon = icons[i];
            if (!isMark(icon))
                continue;
            if (int* line = key(icon) in _lines) {
                if (*line != icon.line) {
                    icons.remove(i);
                    icon.line = *line;
                    restored ~= icon;
                }
            }
        }
        foreach (icon; _removed) {
            if (int* line = key(icon) in _lines) {
                icon.line = *line;
                restored ~= icon;
            }
        }
        _removed = null;
        foreach (icon; restored) {
            bool* changed = icon.type == LineIconType.breakpoint ? &breakpoints : &bookmarks;
            // one mark of a kind per line: the file's wins over one set since
            while (LineIcon other = icons.findByLineAndType(icon.line, icon.type)) {
                icons.remove(other);
                *changed = true;
            }
            icons.add(icon);
            if (Breakpoint bp = icon.type == LineIconType.breakpoint ? cast(Breakpoint)icon.objectParam : null)
                bp.line = icon.line + 1;
            *changed = true;
        }
    }
}

/// the lines of the file as it is on disk, or null if it can't be read
const(dstring)[] linesOfFile(string filename) {
    auto file = new EditableContent(true);
    scope (exit)
        destroy(file);
    return file.load(filename) ? file.lines.dup : null;
}

/// DIDE source file editor
class DSourceEdit : SourceEdit, EditableContentMarksChangeListener {
    this(string ID) {
        super(ID);
        _hscrollbarMode = ScrollBarMode.Auto;
        _vscrollbarMode = ScrollBarMode.Auto;
        static if (BACKEND_GUI) {
            styleId = null;
            backgroundColor = style.customColor("edit_background");
        }
        onThemeChanged();
        //setTokenHightlightColor(TokenCategory.Identifier, 0x206000);  // no colors
        popupMenu = editorPopupMenuItems();
        showIcons = true;
        //showFolding = true;
        showWhiteSpaceMarks = true;
        showTabPositionMarks = true;
        // ask whether to convert the line endings of a file that has different ones; they are kept otherwise
        showMixedLineEndings = true;
        content.marksChanged = this;
    }

    this() {
        this("SRCEDIT");
    }

    ~this() {
        if (_editorTool) {
            destroy(_editorTool);
            _editorTool = null;
        }
    }

    Signal!BreakpointListChangeListener breakpointListChanged;
    Signal!BookmarkListChangeListener bookmarkListChanged;

    /// the lines of the breakpoints and bookmarks in the saved file (#708)
    protected SavedMarkLines _savedMarks;

    /// see `SavedMarkLines.forgetTemporary`
    void forgetTemporaryBreakpoints() {
        _savedMarks.forgetTemporary();
    }

    /// the user set or removed a mark: while the text is unmodified, the marks are as in the file (#708)
    protected void rememberMarksIfUnmodified() {
        if (!content.modified)
            _savedMarks.remember(content.lineIcons);
    }

    /// the text's changes are discarded (its tab is closed, saved or not): its breakpoints and bookmarks go back to
    /// their lines in the saved file, also those deleted with their lines (as after Undo back to the saved text,
    /// which doesn't restore them); the listeners are told (#708)
    void discardMarkChanges() {
        bool breakpoints, bookmarks;
        _savedMarks.restore(content.lineIcons, breakpoints, bookmarks);
        if (breakpoints)
            notifyBreakpointListChanged();
        if (bookmarks)
            notifyBookmarkListChanged();
    }

    /// handle theme change: e.g. reload some themed resources
    override void onThemeChanged() {
        static if (BACKEND_GUI) backgroundColor = style.customColor("edit_background");
        setTokenHightlightColor(TokenCategory.Comment, style.customColor("syntax_highlight_comment")); // green
        setTokenHightlightColor(TokenCategory.Keyword, style.customColor("syntax_highlight_keyword")); // blue
        setTokenHightlightColor(TokenCategory.Integer, style.customColor("syntax_highlight_integer", 0x000000));
        setTokenHightlightColor(TokenCategory.Float, style.customColor("syntax_highlight_float", 0x000000));
        setTokenHightlightColor(TokenCategory.String, style.customColor("syntax_highlight_string"));  // brown
        setTokenHightlightColor(TokenCategory.Identifier, style.customColor("syntax_highlight_ident"));
        // markup (Diet): classes and ids, attribute names; a theme without these colors shows them as identifiers
        setTokenHightlightColor(TokenCategory.Identifier_Class,
                style.customColor("syntax_highlight_class", style.customColor("syntax_highlight_ident")));
        setTokenHightlightColor(TokenCategory.Identifier_Member,
                style.customColor("syntax_highlight_attribute", style.customColor("syntax_highlight_ident")));
        setTokenHightlightColor(TokenCategory.Character, style.customColor("syntax_highlight_character"));  // brown
        setTokenHightlightColor(TokenCategory.Error, style.customColor("syntax_highlight_error"));  // red
        setTokenHightlightColor(TokenCategory.Comment_Documentation, style.customColor("syntax_highlight_comment_documentation"));

        super.onThemeChanged();
    }

    protected IDESettings _settings;
    @property DSourceEdit settings(IDESettings s) {
        _settings = s;
        return this;
    }
    @property IDESettings settings() {
        return _settings;
    }
    protected int _previousFontSizeSetting;
    void applySettings() {
        if (!_settings)
            return;
        tabSize = _settings.tabSize;
        useSpacesForTabs = _settings.useSpacesForTabs;
        smartIndents = _settings.smartIndents;
        smartIndentsAfterPaste = _settings.smartIndentsAfterPaste;
        showWhiteSpaceMarks = _settings.showWhiteSpaceMarks;
        showTabPositionMarks = _settings.showTabPositionMarks;
        externalChangeMode = _settings.externalChangeMode;
        _content.atomicSave = _settings.atomicSave;
        string face = _settings.editorFontFace;
        if (face == "Default")
            face = null;
        else if (face)
            face ~= ",";
        face ~= DEFAULT_SOURCE_EDIT_FONT_FACES;
        fontFace = face;
        int newFontSizeSetting = _settings.editorFontSize;
        bool needChangeFontSize = _previousFontSizeSetting == 0 || (_previousFontSizeSetting != newFontSizeSetting && _previousFontSizeSetting.pointsToPixels == fontSize);
        if (needChangeFontSize) {
            fontSize = newFontSizeSetting.pointsToPixels;
            _previousFontSizeSetting = newFontSizeSetting;
        }
    }

    protected EditorTool _editorTool;
    @property EditorTool editorTool() { return _editorTool; }
    @property EditorTool editorTool(EditorTool tool) {
        if (_editorTool && _editorTool !is tool) {
            destroy(_editorTool);
            _editorTool = null;
        }
        return _editorTool = tool;
    }

    protected ProjectSourceFile _projectSourceFile;
    @property ProjectSourceFile projectSourceFile() { return _projectSourceFile; }
    @property void projectSourceFile(ProjectSourceFile v) { _projectSourceFile = v; }
    /// load by filename
    override bool load(string fn) {
        _projectSourceFile = null;
        bool res = super.load(fn);
        if (res)
            setSyntaxSupport();
        return res;
    }

    /// true for D code, but not for Ddoc files
    @property bool canFormat() {
        return !readOnly && (filename.endsWith(".d") || filename.endsWith(".di"));
    }

    @property bool isDSourceFile() {
        return filename.endsWith(".d") || filename.endsWith(".dd") || filename.endsWith(".dd") ||
               filename.endsWith(".di") || filename.endsWith(".dh") || filename.endsWith(".ddoc");
    }

    @property bool isJsonFile() {
        return filename.endsWith(".json") || filename.endsWith(".JSON");
    }

    @property bool isDMLFile() {
        return filename.endsWith(".dml") || filename.endsWith(".DML");
    }

    /// a Diet template (vibe.d)
    @property bool isDietFile() {
        return filename.endsWith(".dt") || filename.endsWith(".DT");
    }

    @property bool isXMLFile() {
        return hasXMLExtension(filename);
    }

    /// XML, and files of other types that are XML
    static bool hasXMLExtension(string filename) {
        import std.path : extension;
        import std.uni : toLower;
        switch (filename.extension.toLower) {
            case ".xml", ".svg", ".xsd", ".xsl", ".xslt", ".visualdproj", ".dproj", ".vcxproj", ".props", ".targets":
                return true;
            default:
                return false;
        }
    }

    /// SDLang: dub.sdl
    @property bool isSDLFile() {
        return filename.endsWith(".sdl") || filename.endsWith(".SDL");
    }

    @property bool isIniFile() {
        return isIniFileName(filename);
    }

    /// INI, and files of other names with the same syntax
    static bool isIniFileName(string filename) {
        import std.path : baseName, extension;
        import std.uni : toLower;
        switch (filename.baseName) {
            case ".editorconfig", ".gitconfig", ".gitmodules":
                return true;
            default:
                return filename.extension.toLower == ".ini";
        }
    }

    unittest {
        assert(isIniFileName("res/i18n/en.ini") && isIniFileName("A.INI") && isIniFileName("/a/.editorconfig"));
        assert(!isIniFileName("ini") && !isIniFileName("a.ini.d") && !isIniFileName("a.editorconfig") && !isIniFileName(null));
    }

    unittest {
        assert(hasXMLExtension("res/theme.xml") && hasXMLExtension("ICON.SVG") && hasXMLExtension("a.b.visualdproj"));
        assert(!hasXMLExtension("xml") && !hasXMLExtension("a.xml.d") && !hasXMLExtension(null));
    }

    /// the editor's context menu (a function for the unittest of the access keys, #630)
    package static MenuItem editorPopupMenuItems() {
        MenuItem res = new MenuItem(null);
        res.add(ACTION_EDIT_COPY, ACTION_EDIT_PASTE, ACTION_EDIT_CUT, ACTION_EDIT_UNDO,
                ACTION_EDIT_REDO, ACTION_EDIT_INDENT, ACTION_EDIT_UNINDENT, ACTION_EDIT_TOGGLE_LINE_COMMENT,
                ACTION_GET_COMPLETIONS, ACTION_GO_TO_DEFINITION, ACTION_FIND_REFERENCES, ACTION_CALL_TREE,
                ACTION_RENAME_SYMBOL, ACTION_ORGANIZE_IMPORTS, ACTION_ADD_MISSING_IMPORT, ACTION_FORMAT_DOCUMENT, ACTION_FORMAT_SELECTION,
                ACTION_DEBUG_TOGGLE_BREAKPOINT, ACTION_DEBUG_RUN_TO_CURSOR,
                ACTION_DEBUG_ADD_WATCH);
        return res;
    }

    override protected MenuItem getLeftPaneIconsPopupMenu(int line) {
        MenuItem menu = super.getLeftPaneIconsPopupMenu(line);
        if (isDSourceFile)
            addBreakpointItems(menu, line, this);
        return menu;
    }

    /// the breakpoint items of the left pane's context menu, for `line` of `editor`
    package static void addBreakpointItems(MenuItem menu, int line, Object editor) {
        foreach (a; [ACTION_DEBUG_TOGGLE_BREAKPOINT, ACTION_DEBUG_ENABLE_BREAKPOINT, ACTION_DEBUG_DISABLE_BREAKPOINT]) {
            Action action = a.clone();
            action.longParam = line;
            action.objectParam = editor;
            menu.add(action);
        }
    }

    uint _executionLineHighlightColor = BACKEND_GUI ? 0x808080FF : 0x000080;
    int _executionLine = -1;
    @property int executionLine() { return _executionLine; }
    @property void executionLine(int line) {
        if (line == _executionLine)
            return;
        _executionLine = line;
        if (_executionLine >= 0) {
            setCaretPos(_executionLine, 0, true);
        }
        invalidate();
    }
    /// override to custom highlight of line background
    override protected void drawLineBackground(DrawBuf buf, int lineIndex, Rect lineRect, Rect visibleRect) {
        if (lineIndex == _executionLine) {
            buf.fillRect(visibleRect, _executionLineHighlightColor);
        }
        super.drawLineBackground(buf, lineIndex, lineRect, visibleRect);
    }

    void setSyntaxSupport() {
        content.syntaxSupport = createSyntaxSupport();
    }

    /// a new syntax support for the file's language, or null
    protected SyntaxSupport createSyntaxSupport() {
        if (isDSourceFile)
            return new SimpleDSyntaxSupport(filename);
        if (isJsonFile || isDMLFile)
            return new DMLSyntaxSupport(filename);
        if (isDietFile)
            return new DietSyntaxSupport(filename);
        if (isXMLFile)
            return new XMLSyntaxSupport();
        if (isSDLFile)
            return new SdlSyntaxSupport();
        if (isIniFile)
            return new IniSyntaxSupport();
        return null;
    }

    /// returns project import paths - if file from project is opened in current editor
    string[] importPaths(IDESettings ideSettings) {
        if (_projectSourceFile)
            return _projectSourceFile.project.importPaths(ideSettings);
        return null;
    }

    /// load by project item
    bool load(ProjectSourceFile f) {
        if (!load(f.filename)) {
            _projectSourceFile = null;
            return false;
        }
        _projectSourceFile = f;
        setSyntaxSupport();
        return true;
    }

    /// save to the same file; shows an error message if it fails
    bool save() {
        return reportSaveResult(_content.save(), filename);
    }

    /// true if another program changed or deleted the file since it was loaded or saved, whatever Preferences say about
    /// external changes
    bool changedOnDisk() {
        return _content.fileState.path.length && _content.checkExternalChange() != FileChangeKind.unchanged;
    }

    /// saves without asking the user or showing an error; false if it fails or the file was changed on disk. An open save
    /// question stays as it is
    bool saveQuietly() {
        return !changedOnDisk() && _content.save();
    }

    /// saves to the file `fn`, which the editor has from then on, without showing an error; false if it fails
    bool saveQuietlyAs(string fn) {
        return super.save(fn);
    }

    /// runs when the save question is answered and nothing is left to save (see saveChecked)
    protected void delegate() _afterSaveQuestion;

    /**
    Saves the text to its file after a check for changes by other programs (File > Save, Save all, Save when
    closing): if the file was changed since it was loaded, the editor asks first (Overwrite / Reload / Cancel) and
    false is returned; a failed save shows an error message. afterSaveQuestion, if set, runs (posted to the UI
    thread) when the user answers the question with Overwrite (and the text is saved) or Reload, e.g. to go on
    closing; it is dropped if the text is changed before that.
    */
    bool saveChecked(void delegate() afterSaveQuestion = null) {
        _afterSaveQuestion = null; // a new save request replaces an unanswered one
        if (!checkBeforeSave()) {
            _afterSaveQuestion = afterSaveQuestion;
            return false;
        }
        return save();
    }

    override protected bool handleExternalChangeAction(const Action action) {
        void delegate() afterSaveQuestion = _afterSaveQuestion;
        _afterSaveQuestion = null; // any answer ends the pending save request
        bool question = _externalChangeShown == ExternalChangeReaction.confirmSave;
        bool handled = super.handleExternalChangeAction(action);
        // Overwrite saved the text, or Reload replaced it with the file: nothing is left to save; posted, because it
        // may close this editor, whose message bar is still handling the click
        if (question && afterSaveQuestion && !_content.modified && window
                && (action.id == EditorActions.SaveFile || action.id == EditorActions.ReloadFile))
            window.executeInUiThread(afterSaveQuestion);
        return handled;
    }

    /// called when the "file deleted" message appears for text with unsaved changes
    void delegate(DSourceEdit editor) deletedFileKeptOpen;

    override protected void applyExternalChangeReaction(ExternalChangeReaction reaction) {
        bool shown = findMessage(EXTERNAL_CHANGE_MESSAGE_ID) !is null;
        bool newDeletedMessage = reaction == ExternalChangeReaction.notifyDeleted && _content.modified
            && !(shown && _externalChangeShown == ExternalChangeReaction.notifyDeleted);
        super.applyExternalChangeReaction(reaction);
        // the save question was replaced (the file changed again while it was shown): a pending close is cancelled,
        // the new message needs its own answer
        if (_externalChangeShown != ExternalChangeReaction.confirmSave)
            _afterSaveQuestion = null;
        if (newDeletedMessage && deletedFileKeptOpen)
            deletedFileKeptOpen(this);
    }

    /// Save and Overwrite on the external change message: SourceEdit's save(fn), so the failure is shown by the
    /// message bar only (this class's save(fn) would also show a message box)
    override protected bool saveAfterExternalChange() {
        return super.save(filename.length ? filename : _content.filename);
    }

    /// a change of the text drops a pending save request (see saveChecked)
    override void onContentChange(EditableContent content, EditOperation operation, ref TextRange rangeBefore,
            ref TextRange rangeAfter, Object source) {
        _afterSaveQuestion = null;
        if (operation.action != EditAction.SaveContent) // reported after a reload, too
            _lastOperation = operation;
        if (operation.action == EditAction.ReplaceContent)
            _undoSteps = null;
        _autoClosed.textChanged(operation.action, rangeBefore, rangeAfter); // before super: a smart indent edits again
        super.onContentChange(content, operation, rangeBefore, rangeAfter, source);
        // loaded, saved or reloaded: the marks are where they are in the file (#708)
        if (operation.action == EditAction.ReplaceContent || operation.action == EditAction.SaveContent
                || operation.action == EditAction.Reload)
            _savedMarks.remember(content.lineIcons);
        if (operation.action == EditAction.SaveContent) {
            immutable bool reloaded = _textReloaded;
            _textReloaded = false;
            rememberBuildIssueLines(reloaded);
            if (!reloaded && textSaved)
                textSaved(this);
        } else {
            // SaveContent follows a reload, but not its undo or redo, which are Reload operations too: the next edit ends it
            _textReloaded = operation.action == EditAction.Reload;
            if (operation.action == EditAction.ReplaceContent)
                _buildIssueText = content.lines.dup; // loaded: the file's text
        }
    }

    /// the file was deleted: Save / Keep, and Close (closes the tab, asking about unsaved changes as usual)
    override protected const(Action)[] externalChangeActions(ExternalChangeReaction reaction) {
        const(Action)[] actions = super.externalChangeActions(reaction);
        if (reaction == ExternalChangeReaction.notifyDeleted)
            actions ~= ACTION_CLOSE_DELETED_FILE;
        return actions;
    }

    /// save to file fn; shows an error message if it fails
    override bool save(string fn) {
        return reportSaveResult(super.save(fn), fn);
    }

    /// shows an error message for a failed save (e.g. a full disk or a read-only file; #212); returns ok
    protected bool reportSaveResult(bool ok, string fn) {
        import std.path : baseName;
        if (!ok && window)
            window.showMessageBox(UIString.fromId("ERROR_CANNOT_SAVE_FILE"c) ~ " " ~ toUTF32(baseName(fn)),
                    UIString.fromRaw(toUTF32(fn) ~ "\n\n"d ~ UIString.fromId("MSG_SAVE_FAILED"c).value));
        return ok;
    }

    /// the identifier at the caret (also just before or after it), empty if none: Rename Symbol's first guess (#759)
    dstring identifierAtCaret() {
        TextPosition p = caretPos;
        dstring lineText = content.line(p.line);
        size_t start = p.pos < lineText.length ? p.pos : lineText.length;
        size_t end = start;
        while (start > 0 && isIdentMiddleChar(lineText[start - 1]))
            start--;
        while (end < lineText.length && isIdentMiddleChar(lineText[end]))
            end++;
        return lineText[start .. end];
    }

    /// true if the name at `position` is in a comment, string or character literal
    bool isInCommentOrString(TextPosition position) {
        dstring line = content.line(position.line);
        if (position.pos >= line.length || !isIdentMiddleChar(line[position.pos]))
            position.pos--; // right after the name
        return position.pos >= 0 && isNoCompletionToken(content.tokenProp(position));
    }

    private ulong _briefMessageTimer;
    private string _briefMessage;
    /// shown by the timer; empty: it hides the message
    private dstring _laterMessage;

    /// a message below the text that goes away after some seconds
    void showBriefMessage(string id, dstring message) {
        enum int DURATION = 6000;
        hideBriefMessage();
        showMessage(id, message, EditorMessageKind.Info, null, EditorPanelPosition.Bottom, true).dismissOnEscape = true;
        _briefMessage = id;
        _briefMessageTimer = setTimer(DURATION);
    }

    /// a message below the text, if `hideBriefMessage` isn't called soon; it stays until then
    void showMessageLater(string id, dstring message) {
        enum int DELAY = 500;
        hideBriefMessage();
        _briefMessage = id;
        _laterMessage = message;
        _briefMessageTimer = setTimer(DELAY);
    }

    /// also the message that `showMessageLater` hasn't shown yet
    void hideBriefMessage() {
        if (_briefMessageTimer)
            cancelTimer(_briefMessageTimer);
        _briefMessageTimer = 0;
        _laterMessage = null;
        if (_briefMessage.length)
            hideMessage(_briefMessage);
        _briefMessage = null;
    }

    void insertCompletion(dstring completionText) {
        TextRange range;
        TextPosition p = caretPos;
        range.start = range.end = p;
        dstring lineText = content.line(p.line);
        dchar prevChar = p.pos > 0 ? lineText[p.pos - 1] : 0;
        dchar nextChar = p.pos < lineText.length ? lineText[p.pos] : 0;
        if (isIdentMiddleChar(prevChar)) {
            while(range.start.pos > 0 && isIdentMiddleChar(lineText[range.start.pos - 1]))
                range.start.pos--;
            if (isIdentMiddleChar(nextChar)) {
                while(range.end.pos < lineText.length && isIdentMiddleChar(lineText[range.end.pos]))
                    range.end.pos++;
            }
        }
        EditOperation edit = new EditOperation(EditAction.Replace, range, completionText);
        _content.performOperation(edit, this);
        setFocus();
    }

    /// override to handle specific actions
    override bool handleAction(const Action a) {
        import ddc.lexer.tokenizer;
        if (a) {
            switch (a.id) {
                case IDEActions.FileSave:
                    saveChecked(); // asks if the file was changed on disk; shows an error message if saving fails
                    return true;
                case IDEActions.InsertCompletion:
                    insertCompletion(a.label);
                    return true;
                case IDEActions.DebugToggleBreakpoint:
                case IDEActions.DebugEnableBreakpoint:
                case IDEActions.DebugDisableBreakpoint:
                    handleBreakpointAction(a);
                    return true;
                case EditorActions.Undo:
                case EditorActions.Redo:
                    hideBriefMessage(); // it may be about the step
                    undoOrRedo(a);
                    return true;
                case EditorActions.InsertNewLine:
                    if (insertNewLineInBraces())
                        return true;
                    break;
                case EditorActions.DelPrevChar:
                    if (deleteEmptyBrackets())
                        return true;
                    break;
                case EditorActions.ToggleBookmark:
                    super.handleAction(a);
                    rememberMarksIfUnmodified();
                    notifyBookmarkListChanged();
                    return true;
                default:
                    break;
            }
        }
        return super.handleAction(a);
    }

    /// several edits that are one step for Undo and Redo
    private static struct UndoStep {
        EditOperation[] operations;
        TextPosition caretBefore, caretAfter;
        Mark[] marksBefore, marksAfter;
    }
    /// a breakpoint or bookmark, for example, and where it is
    private static struct Mark {
        LineIcon icon;
        int line;
    }
    private UndoStep[] _undoSteps;
    private EditOperation _lastOperation;
    /// the marks are reported after the last edit of a step
    private bool _holdsMarkChanges;
    private LineIcon[] _movedMarks, _removedMarks;

    /// `edits` of the current text, from top to bottom, become one step for Undo. `moved`: where a position of the old text is then;
    /// it is called after the edits
    void performEdits(LinesEdit[] edits, scope TextPosition delegate(TextPosition) moved) {
        const(dstring)[] lines = content.lines.dup;
        auto step = UndoStep(null, caretPos);
        TextRange selection = selectionRange;
        step.marksBefore = currentMarks();
        _holdsMarkChanges = true;
        // as if another one than the editor changes it: the editor doesn't move the caret to the end of the change.
        // The last one first: the lines above it keep their numbers
        foreach_reverse (ref edit; edits) {
            step.operations ~= new EditOperation(EditAction.Replace, edit.range(lines), edit.text(lines));
            content.performOperation(step.operations[$ - 1], content);
        }
        _holdsMarkChanges = false;
        foreach (mark; step.marksBefore)
            // a saved breakpoint can be behind the end of a file that got shorter
            step.marksAfter ~= Mark(mark.icon, mark.line < lines.length ? moved(TextPosition(mark.line, 0)).line : mark.line);
        placeMarks(step.marksAfter, step.marksBefore);
        step.caretAfter = moved(step.caretBefore);
        if (selection.empty)
            selectionRange = TextRange(step.caretAfter, step.caretAfter);
        else
            selectionRange = TextRange(moved(selection.start), moved(selection.end));
        setCaretPos(step.caretAfter.line, step.caretAfter.pos, false);
        _undoSteps ~= step;
    }

    /// Reads the file again, after the IDE changed it: one step for Undo. If only spaces and line breaks are different, the marks and the
    /// caret stay at their code, as with `performEdits`
    void reloadChangedFile() {
        import dlangide.tools.d.formatcode : hasSameCode, movedPosition;
        import std.algorithm : filter;
        import std.array : array;
        const(dstring)[] lines = content.lines.dup;
        auto step = UndoStep(null, caretPos);
        // those of build messages are looked up again by the reload
        step.marksBefore = currentMarks().filter!(mark => mark.icon.type != LineIconType.error).array;
        _lastOperation = null;
        _holdsMarkChanges = true;
        content.reload();
        _holdsMarkChanges = false;
        if (!_lastOperation || !hasSameCode(lines, content.lines)) {
            reportHeldMarks();
            return;
        }
        step.operations = [_lastOperation];
        foreach (mark; step.marksBefore)
            step.marksAfter ~= Mark(mark.icon, mark.line < lines.length ? movedPosition(lines, content.lines, TextPosition(mark.line, 0)).line
                : mark.line);
        placeMarks(step.marksAfter, step.marksBefore);
        _savedMarks.remember(content.lineIcons);
        step.caretAfter = movedPosition(lines, content.lines, step.caretBefore);
        selectionRange = TextRange(step.caretAfter, step.caretAfter);
        setCaretPos(step.caretAfter.line, step.caretAfter.pos, false);
        _undoSteps ~= step;
    }

    private void reportHeldMarks() {
        LineIcon[] moved = _movedMarks, removed = _removedMarks;
        _movedMarks = _removedMarks = null;
        if (moved.length || removed.length)
            onMarksChange(content, moved, removed);
    }

    private Mark[] currentMarks() {
        Mark[] res;
        foreach (i; 0 .. content.lineIcons.length)
            res ~= Mark(content.lineIcons[i], content.lineIcons[i].line);
        return res;
    }

    /// puts `marks` to their lines, but only those that are still in `present`: the user can have removed some
    private void placeMarks(Mark[] marks, const Mark[] present) {
        import std.algorithm : canFind;
        LineIcon[] removed;
        foreach (mark; marks) {
            if (!present.canFind!(p => p.icon is mark.icon))
                continue;
            foreach (i; 0 .. content.lineIcons.length)
                if (content.lineIcons[i] is mark.icon) {
                    content.lineIcons.remove(i);
                    break;
                }
        }
        foreach (mark; marks) {
            if (!present.canFind!(p => p.icon is mark.icon))
                continue;
            if (content.lineIcons.findByLineAndType(mark.line, mark.icon.type)) { // two lines became one
                removed ~= mark.icon;
                continue;
            }
            mark.icon.line = mark.line;
            content.lineIcons.add(mark.icon);
        }
        LineIcon[] all;
        foreach (mark; currentMarks())
            all ~= mark.icon;
        _movedMarks = _removedMarks = null;
        onMarksChange(content, all, removed);
    }

    /// Undo or Redo of a step with all of its edits
    private void undoOrRedo(const Action a) {
        import std.algorithm : canFind;
        immutable bool undoing = a.id == EditorActions.Undo;
        const Mark[] present = currentMarks();
        SavedMarkLines saved = _savedMarks;
        _lastOperation = null;
        _holdsMarkChanges = true;
        super.handleAction(a);
        foreach (ref step; _undoSteps) {
            if (!_lastOperation || !step.operations.canFind!(op => op is _lastOperation))
                continue;
            const last = undoing ? step.operations[0] : step.operations[$ - 1];
            while (_lastOperation !is last && (undoing ? content.undo(content) : content.redo(content))) {
            }
            _holdsMarkChanges = false;
            // undoing a reload changes the text, not the file: its marks are still where they were in it
            _savedMarks = saved;
            placeMarks(undoing ? step.marksBefore : step.marksAfter, present);
            rememberMarksIfUnmodified();
            TextPosition caret = undoing ? step.caretBefore : step.caretAfter;
            selectionRange = TextRange(caret, caret);
            setCaretPos(caret.line, caret.pos);
            return;
        }
        _holdsMarkChanges = false;
        reportHeldMarks();
    }

    /// the closing brackets inserted automatically (#271)
    protected AutoClosedBrackets _autoClosed;

    override protected void handleEditorStateChange() {
        _autoClosed.caretMoved(_caretPos);
        super.handleEditorStateChange();
    }

    /// true if brackets are closed automatically: the setting is on, and the text can be edited
    protected @property bool autoCloseBrackets() {
        return _settings && _settings.autoCloseBrackets && !readOnly;
    }

    /// a typed bracket (#271): an opening one gets its closing one, or is put around the selection with it; a closing
    /// one inserted automatically is typed over. False if the key is to be handled as usual
    protected bool handleBracketKey(KeyEvent event) {
        if (event.action != KeyAction.Text || event.text.length != 1 || (event.flags & KeyFlag.Control)
                || !autoCloseBrackets)
            return false;
        dchar ch = event.text[0];
        dchar closing = closingBracket(ch);
        if (!_selectionRange.empty) {
            if (!closing)
                return false;
            TextRange inner;
            _content.performOperation(surroundWithBrackets(_content, _selectionRange, ch, inner), this);
            setCaretPos(inner.end.line, inner.end.pos);
            _selectionRange = inner; // stays selected
            return true;
        }
        correctCaretPos();
        TextPosition p = _caretPos;
        if (!closing) {
            // in a string or a comment before the bracket, the typed one is text
            if (!_autoClosed.contains(p) || _content[p] != ch || !isCodeBracket(_content, p, ch, createSyntaxSupport()))
                return false;
            moveCaretTo(TextPosition(p.line, p.pos + 1));
            if (ch == '}') {
                // unindented like a typed one
                auto typed = new EditOperation(EditAction.Replace, TextRange(p, p), [ch].idup);
                typed.newRange = TextRange(p, _caretPos);
                processSmartIndent(typed);
            }
            return true;
        }
        if (replaceMode || !canCloseBefore(_content, p) || !isCodeBracket(_content, p, ch, createSyntaxSupport()))
            return false;
        dstring pair = [ch, closing];
        _content.performOperation(new EditOperation(EditAction.Replace, TextRange(p, p), pair), this);
        TextPosition inside = TextPosition(p.line, p.pos + 1);
        _autoClosed.add(inside);
        moveCaretTo(inside);
        return true;
    }

    /// Enter between `{` and `}` (#271)
    protected bool insertNewLineInBraces() {
        if (!autoCloseBrackets || !smartIndents || !_selectionRange.empty)
            return false;
        correctCaretPos();
        TextPosition caret;
        EditOperation op = newLineInBraces(_content, _caretPos, caret);
        if (!op)
            return false;
        _content.performOperation(op, this);
        moveCaretTo(caret);
        return true;
    }

    /// Backspace in an empty pair of brackets closed automatically (#271)
    protected bool deleteEmptyBrackets() {
        if (!autoCloseBrackets || !_selectionRange.empty)
            return false;
        correctCaretPos();
        EditOperation op = deleteEmptyPair(_content, _caretPos, _autoClosed);
        if (!op)
            return false;
        _content.performOperation(op, this);
        return true;
    }

    /// moves the caret, without a selection
    private void moveCaretTo(TextPosition p) {
        _selectionRange = TextRange(p, p);
        setCaretPos(p.line, p.pos);
    }

    /// Handle Ctrl + Left mouse click on text
    override protected void onControlClick() {
        window.dispatchAction(ACTION_GO_TO_DEFINITION);
    }


    /// left button click on icons panel: toggle breakpoint
    override protected bool handleLeftPaneIconsMouseClick(MouseEvent event, Rect rc, int line) {
        if (event.button == MouseButton.Left) {
            LineIcon icon = content.lineIcons.findByLineAndType(line, LineIconType.breakpoint);
            if (icon)
                removeBreakpoint(line, icon);
            else
                addBreakpoint(line);
            return true;
        }
        return super.handleLeftPaneIconsMouseClick(event, rc, line);
    }

    protected void addBreakpoint(int line) {
        import std.path;
        Breakpoint bp = new Breakpoint();
        bp.file = baseName(filename);
        bp.line = line + 1;
        bp.fullFilePath = filename;
        if (projectSourceFile) {
            Workspace.setLocationProject(bp, projectSourceFile.project, // a DUB package's without its version (#700)
                    projectSourceFile.project.absoluteToRelativePath(filename));
        }
        LineIcon icon = new LineIcon(LineIconType.breakpoint, line, bp);
        content.lineIcons.add(icon);
        rememberMarksIfUnmodified();
        notifyBreakpointListChanged();
    }

    protected void removeBreakpoint(int line, LineIcon icon) {
        content.lineIcons.remove(icon);
        rememberMarksIfUnmodified();
        notifyBreakpointListChanged();
    }

    void setBreakpointList(Breakpoint[] breakpoints) {
        // remove all existing breakpoints
        content.lineIcons.removeByType(LineIconType.breakpoint);
        // add new breakpoints
        foreach(bp; breakpoints) {
            LineIcon icon = new LineIcon(LineIconType.breakpoint, bp.line - 1, bp);
            content.lineIcons.add(icon);
        }
        rememberMarksIfUnmodified(); // (#708)
    }

    Breakpoint[] getBreakpointList() {
        LineIcon[] icons = content.lineIcons.findByType(LineIconType.breakpoint);
        Breakpoint[] breakpoints;
        foreach(icon; icons) {
            Breakpoint bp = cast(Breakpoint)icon.objectParam;
            if (bp)
                breakpoints ~= bp;
        }
        return breakpoints;
    }

    /// the last build's messages in this file (#27)
    protected BuildIssue[] _buildIssues;
    /// the lines of the file's text the messages' line numbers belong to
    protected const(dstring)[] _buildIssueText;

    /// the text was reloaded from the file: the next SaveContent notification ends it
    protected bool _textReloaded;
    /// called when the text was saved to the file, not when it was reloaded from it (#784)
    void delegate(DSourceEdit editor) textSaved;
    /// called when a save or a reload changed lines of the issues (#27)
    void delegate() buildIssueLinesChanged;

    /// the lines of the file as it is on disk (the editor can have unsaved changes, and the file can be changed by
    /// another program and not reloaded yet); the editor's if it can't be read
    const(dstring)[] linesOnDisk() {
        const(dstring)[] lines = linesOfFile(content.filename);
        return lines.length ? lines : content.lines.dup;
    }

    /// a build ended (#785): the lines of its messages in this file will be those in `file`, the text on disk
    void buildEnded(const(dstring)[] file) {
        _buildIssueText = file;
    }

    /// marks the lines of `issues`, the last build's messages in this file (#27); the marks move with the text. Their
    /// lines are looked up in the file and in the text, which can have changed (see lineAfterEdits; a line that is gone
    /// isn't marked). A line can have several: its first one is drawn, so the errors come first
    void setBuildIssues(BuildIssue[] issues) {
        content.lineIcons.removeByType(LineIconType.error);
        _buildIssues = issues;
        if (issues.length) {
            const(dstring)[] file = linesOnDisk();
            bool gone;
            foreach (issue; issues) {
                issue.line = lineAfterEdits(issue.line, _buildIssueText, file, gone);
                if (gone)
                    issue.lineDeleted = true;
            }
            _buildIssueText = file;
            foreach (errors; [true, false])
                foreach (issue; issues) {
                    if (issue.isError != errors || issue.lineDeleted)
                        continue;
                    int line = lineAfterEdits(issue.line, file, content.lines, gone);
                    if (!gone)
                        content.lineIcons.add(new LineIcon(LineIconType.error, line, issue));
                }
        }
        invalidate();
    }

    /// the line `issue` is at now (#27): its mark's, or the place where its line was if it was deleted
    int buildIssueLine(BuildIssue issue) {
        LineIcon icon = buildIssueIcon(issue);
        return icon ? icon.line : lineAfterEdits(issue.line, _buildIssueText, content.lines);
    }

    /// the mark of `issue`, or null
    protected LineIcon buildIssueIcon(BuildIssue issue) {
        foreach (icon; content.lineIcons.findByType(LineIconType.error))
            if (icon.objectParam is issue)
                return icon;
        return null;
    }

    /// the text was saved: the issues' lines in the file are the marks' (#27). Not if it was saved as another file: theirs
    /// is as it was. After a reload the lines are looked up by their text: it replaced the whole part between the first
    /// and the last change, and the marks in it are not at their lines
    protected void rememberBuildIssueLines(bool reloaded) {
        import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
        if (!_buildIssues.length || !sameFile(_buildIssues[0].filename, normalizedFileName(content.filename)))
            return;
        if (reloaded) {
            setBuildIssues(_buildIssues);
        } else {
            foreach (issue; _buildIssues) {
                int line = buildIssueLine(issue);
                issue.lineDeleted = buildIssueIcon(issue) is null;
                issue.line = line;
            }
            _buildIssueText = content.lines.dup;
        }
        if (buildIssueLinesChanged)
            buildIssueLinesChanged();
    }

    /// an underlined part of the text, in one row of the window (#783)
    protected static struct IssueUnderline {
        /// its place, over the row's whole height
        Rect rect;
        BuildIssue issue;
        /// where the underlined text starts
        TextPosition start;
    }
    /// those of the last drawing
    protected IssueUnderline[] _issueUnderlines;

    /// after the text: only then the wraps of all lines are known (dlangui computes them while it draws the lines)
    override protected void drawClient(DrawBuf buf) {
        super.drawClient(buf);
        drawIssueUnderlines(buf);
    }

    /// the first row of the line `line` in the window (can be outside of it), and the number of its rows
    protected int rowOfLine(int line, out int rows) {
        int row = line - _firstVisibleLine;
        rows = 1;
        if (_wordWrap) {
            row += wrapsUpTo(line);
            rows = max(1, getSpan(line).len);
        }
        return row;
    }

    /// underlines the places of the last build's messages (#783). Not in a line edited since: the column belongs to the
    /// text the compiler read
    protected void drawIssueUnderlines(DrawBuf buf) {
        _issueUnderlines = null;
        if (!_buildIssues.length)
            return;
        LineIcon[] icons = content.lineIcons.findByType(LineIconType.error);
        foreach (errors; [false, true]) // the errors over the others
            foreach (icon; icons) {
                BuildIssue issue = cast(BuildIssue)icon.objectParam;
                immutable int index = icon.line - _firstVisibleLine;
                if (!issue || issue.isError != errors || issue.columnUnit == ColumnUnit.none
                        || index < 0 || index >= _visibleLines.length || _visibleLines[index] != issue.lineText)
                    continue;
                size_t start, end;
                underlinedRange(issue.lineText, columnToIndex(issue.column, issue.columnUnit, issue.lineText), start, end);
                if (start < end)
                    drawIssueUnderline(buf, issue, icon.line, cast(int)start, cast(int)end);
            }
    }

    /// underlines the characters `start` .. `end` of the line, in each row of a wrapped line they are in
    protected void drawIssueUnderline(DrawBuf buf, BuildIssue issue, int line, int start, int end) {
        immutable uint color = issue.isError ? style.customColor("build_log_error_color", 0xFF0000)
            : style.customColor("build_log_warning_color", 0x606000);
        forEachRowOfText(line, start, end, cast(int)issue.lineText.length, delegate(int from, int to, Rect rc) {
            _issueUnderlines ~= IssueUnderline(rc, issue, TextPosition(line, start));
            static if (WIDGET_STYLE_CONSOLE) {
                FontRef font = font();
                font.drawText(buf, rc.left, rc.top, issue.lineText[from .. to], color, tabSize, 0, TextFlag.Underline);
            } else
                drawWavyLine(buf, rc, color);
        });
    }

    /// calls `dg` for each visible row of the window with characters of `start` .. `end` of the line (`length`: all of
    /// it): the characters in the row and their place, over the row's whole height
    protected void forEachRowOfText(int line, int start, int end, int length,
            scope void delegate(int from, int to, Rect rc) dg) {
        int rows;
        immutable int firstRow = rowOfLine(line, rows);
        LineSpan span = _wordWrap ? getSpan(line) : LineSpan.init;
        int rowStart; // the row's first character
        foreach (row; 0 .. rows) {
            immutable int rowEnd = _wordWrap && row < span.wrapPoints.length
                ? rowStart + span.wrapPoints[row].wrapPos : length;
            immutable int from = max(start, rowStart), to = min(end, rowEnd);
            if (from < to) {
                immutable int left = _wordWrap ? textPosToClient(TextPosition(line, rowStart)).left : 0;
                Rect rc;
                rc.left = _clientRect.left + textPosToClient(TextPosition(line, from)).left - left;
                rc.right = _clientRect.left + textPosToClient(TextPosition(line, to)).left - left;
                rc.top = _clientRect.top + (firstRow + row) * _lineHeight;
                rc.bottom = rc.top + _lineHeight;
                if (rc.intersects(_clientRect))
                    dg(from, to, rc);
            }
            rowStart = rowEnd;
        }
    }

    /// a wavy line at the bottom of `rc`
    protected static void drawWavyLine(DrawBuf buf, Rect rc, uint color) {
        static immutable int[4] WAVE = [2, 1, 0, 1];
        immutable int dot = max(1, scaledPixels(1));
        for (int x = rc.left, i = 0; x < rc.right; x += dot, i++) {
            immutable int y = rc.bottom - dot * (3 - WAVE[i % $]);
            buf.fillRect(Rect(x, y, min(x + dot, rc.right), y + dot), color);
        }
    }

    /// the messages whose underlined text is at `pt`, or those of the line if it is in the left margin (#783);
    /// `start`: where the underlined text of the first one starts, line -1 in the margin
    protected BuildIssue[] buildIssuesAt(Point pt, out TextPosition start) {
        BuildIssue[] res;
        start = TextPosition(-1, 0);
        if (!_buildIssues.length || pt.y < _clientRect.top || pt.y >= _clientRect.bottom || pt.x >= _clientRect.right)
            return res;
        if (pt.x >= _clientRect.left) {
            foreach (underline; _issueUnderlines)
                if (underline.rect.isPointInside(pt)) {
                    if (!res.length)
                        start = underline.start;
                    res ~= underline.issue;
                }
        } else if (pt.x >= _clientRect.left - _leftPaneWidth) {
            immutable int row = (pt.y - _clientRect.top) / _lineHeight;
            foreach (icon; content.lineIcons.findByType(LineIconType.error)) {
                int rows;
                immutable int first = rowOfLine(icon.line, rows);
                if (icon.line >= _firstVisibleLine && row >= first && row < first + rows)
                    if (BuildIssue issue = cast(BuildIssue)icon.objectParam)
                        res ~= issue;
            }
        }
        return res;
    }

    /// the name at `pt`, empty if there is none (a keyword, a comment, a number, no text); `place`: where the row of it
    /// at `pt` is
    protected TextRange nameAt(Point pt, out Rect place) {
        TextRange res;
        if (!_clientRect.isPointInside(pt))
            return res;
        immutable int x = pt.x - _clientRect.left, y = pt.y - _clientRect.top;
        TextPosition p = _wordWrap ? wordWrapMouseOffset(x, y) : clientToTextPos(Point(x, y));
        if (p.line < 0 || p.line >= _content.length)
            return res;
        int start, end;
        dstring text = _content.line(p.line);
        if (!nameInLine(text, p.pos, start, end))
            return res;
        immutable ubyte token = _content.tokenProp(TextPosition(p.line, start));
        if (isNoCompletionToken(token) || tokenCategory(token) == TokenCategory.Keyword)
            return res;
        // the position is the nearest one, also right of the line and below the text
        forEachRowOfText(p.line, start, end, cast(int)text.length, delegate(int from, int to, Rect rc) {
            if (rc.isPointInside(pt)) {
                place = rc;
                res = TextRange(TextPosition(p.line, start), TextPosition(p.line, end));
            }
        });
        return res;
    }

    /// how long the mouse is over a name with Ctrl held until its definition is shown (#112): not for shortcuts
    protected enum DEFINITION_PREVIEW_DELAY = 500;
    /// the name whose definition is or will be shown, empty if none
    protected TextRange _previewName;
    /// its place; the preview is above or below it
    protected Rect _previewPlace;
    /// ditto; the mouse was there
    protected int _previewX;
    protected ulong _previewTimer;
    /// the preview, once it is found
    protected dstring _previewText;
    /// Ctrl is held: Windows repeats its KeyDown
    protected bool _controlHeld;
    /// the mouse is over the editor, and not over the documentation popup
    protected bool _mouseInside;

    /// Shows the definition of the name at the mouse after a delay, if `control` (only Ctrl is held), or hides it (#112).
    /// A tooltip, not a popup: that would take the click of Ctrl+click. The window hides tooltips at each key and mouse
    /// movement: shown again while the mouse stays over the name
    protected void updateDefinitionPreview(bool control) {
        Rect place;
        TextRange name;
        if (control && focused && window && visible && isDSourceFile && !_completionPopup)
            name = nameAt(_issueMousePos, place);
        if (name.empty) {
            cancelDefinitionPreview();
            return;
        }
        if (name == _previewName) {
            showDefinitionPreview();
            return;
        }
        cancelDefinitionPreview();
        _previewName = name;
        _previewPlace = place;
        _previewX = _issueMousePos.x;
        _previewTimer = setTimer(DEFINITION_PREVIEW_DELAY);
    }

    /// hides the definition, or doesn't show it
    protected void cancelDefinitionPreview() {
        if (_previewTimer) {
            cancelTimer(_previewTimer);
            _previewTimer = 0;
        }
        if (_previewName.empty)
            return;
        _previewName = TextRange.init;
        if (editorTool)
            editorTool.cancelGetDefinitionPreview();
        if (_previewText.length) {
            _previewText = null;
            if (window)
                window.hideTooltip();
        }
    }

    /// the mouse was over the name long enough
    protected void requestDefinitionPreview() {
        if (window.waitsForShortcutStep) { // the editor didn't get the first key of e.g. Ctrl+K Ctrl+C
            cancelDefinitionPreview();
            return;
        }
        if (!editorTool || _previewName.empty)
            return;
        TextPosition position = _previewName.start;
        position.pos++; // DCD finds nothing at the place before the name
        immutable int columns = max(30, width * 3 / 4 / max(1, _spaceWidth) - 4);
        editorTool.getDefinitionPreview(this, position, columns, delegate(string text) {
            _previewText = text.toUTF32;
            closeDocsPopup();
            showDefinitionPreview();
        });
    }

    protected void showDefinitionPreview() {
        if (!_previewText.length || !window)
            return;
        if (window.waitsForShortcutStep) {
            cancelDefinitionPreview();
            return;
        }
        auto widget = new MultilineTextWidget("definitionPreview", _previewText);
        widget.styleId = STYLE_TOOLTIP;
        widget.maxLines = 0; // all
        widget.fontFamily = fontFamily;
        widget.fontFace = fontFace;
        immutable bool below = _previewPlace.top < top + height / 4;
        window.showTooltip(widget, this, PopupAlign.Point | (below ? PopupAlign.Below : PopupAlign.Above),
            _previewX, below ? _previewPlace.bottom : _previewPlace.top);
    }

    /// Ctrl pressed or released, or another key
    protected void updateDefinitionPreviewByKey(KeyEvent event) {
        immutable bool isControl = event.keyCode == KeyCode.CONTROL || event.keyCode == KeyCode.LCONTROL
            || event.keyCode == KeyCode.RCONTROL;
        if (!isControl || event.action != KeyAction.KeyDown) {
            if (isControl)
                _controlHeld = false;
            cancelDefinitionPreview();
            return;
        }
        if (_controlHeld) { // repeated: not again after a click or a shortcut
            showDefinitionPreview();
            return;
        }
        _controlHeld = true;
        updateDefinitionPreview(_mouseInside && !(event.flags & (KeyFlag.Shift | KeyFlag.Alt | KeyFlag.Menu)));
    }

    /// true for a movement with Ctrl, but no other key and no button held
    protected static bool isControlMove(MouseEvent event) {
        return event.action == MouseAction.Move
            && (event.flags & (MouseFlag.ButtonsMask | MouseFlag.KeyMask)) == MouseFlag.Control;
    }

    /// the mouse moved, was pressed, turned its wheel or left the editor
    protected void updateDefinitionPreviewByMouse(MouseEvent event, bool moved) {
        _mouseInside = event.action != MouseAction.Leave && event.action != MouseAction.FocusOut
            && event.action != MouseAction.Cancel;
        if (event.action != MouseAction.Move)
            cancelDefinitionPreview();
        else if (moved)
            updateDefinitionPreview(isControlMove(event));
    }

    /// where the mouse was last
    protected Point _issueMousePos;

    /// hides the messages' tooltip, or doesn't show it after the delay (the window does so when the mouse moves)
    protected void cancelIssueTooltip() {
        if (window)
            window.hideTooltip();
    }

    /// the tooltip with messages: `shown` (on the heap) becomes false when the window destroys it
    protected static class IssueTooltip : MultilineTextWidget {
        private bool* _shown;
        this(dstring text, bool* shown) {
            super("tooltip", text);
            _shown = shown;
            styleId = STYLE_TOOLTIP;
            maxLines = 0; // all
        }
        ~this() {
            if (inGCFinalizer()) return;
            *_shown = false;
        }
    }

    /// schedules the tooltip when the mouse moves over a message's text or mark. Not with dlangui's hover timer: it
    /// isn't started in the left margin, and it takes a wrong position in wrapped lines
    protected void scheduleIssueTooltip(MouseEvent event) {
        if (event.action != MouseAction.Move || event.pos == _issueMousePos)
            return; // some platforms repeat the last move, also after a click
        _issueMousePos = event.pos;
        TextPosition start;
        if (!event.flags && focused && window && buildIssuesAt(event.pos, start).length)
            window.scheduleTooltip(this, _hoverTimeoutMillis);
    }

    /// the messages at the mouse; the documentation of the underlined name is shown below them when it is found. A
    /// tooltip for the messages: a click goes to the editor (sets a breakpoint or the caret), a popup would take it
    override Widget createTooltip(int mouseX, int mouseY, ref uint alignment, ref int x, ref int y) {
        immutable Point pt = Point(mouseX, mouseY);
        TextPosition start;
        // the documentation popup takes 3/4 of the editor's width at most
        immutable int columns = max(30, width * 3 / 4 / max(1, _spaceWidth) - 4);
        string text = issuesText(buildIssuesAt(pt, start), columns);
        if (!text.length)
            return super.createTooltip(mouseX, mouseY, alignment, x, y); // the text changed
        alignment = PopupAlign.Point | (pt.y < top + height / 4 ? PopupAlign.Below : PopupAlign.Above);
        x = pt.x;
        y = pt.y;
        bool* shown = new bool(true);
        if (start.line >= 0 && isDSourceFile && editorTool) {
            start.pos++; // DCD finds nothing at the place before the name
            editorTool.getDocComments(this, start, delegate(string[] results) {
                if (!*shown)
                    return;
                cancelIssueTooltip();
                showDocCommentsPopup(text ~ results, pt);
            });
        }
        return new IssueTooltip(text.toUTF32, shown);
    }

    /// the mark of a line with warnings or deprecations only has the warning color (#27);
    /// a disabled breakpoint is drawn as a frame where dlangui draws the enabled one's square (#78)
    override protected void drawLeftPaneIcon(DrawBuf buf, Rect rc, LineIcon icon) {
        BuildIssue issue = icon && icon.type == LineIconType.error ? cast(BuildIssue)icon.objectParam : null;
        if (issue && !issue.isError) {
            uint color = style.customColor("build_log_warning_color", 0x606000);
            static if (!WIDGET_STYLE_CONSOLE)
                color = (color & 0xFFFFFF) | 0x80000000; // half transparent, as the theme's error mark
            buf.fillRect(rc, color);
            return;
        }
        Breakpoint bp = icon && icon.type == LineIconType.breakpoint ? cast(Breakpoint)icon.objectParam : null;
        if (!bp || bp.enabled) {
            super.drawLeftPaneIcon(buf, rc, icon);
            return;
        }
        static if (WIDGET_STYLE_CONSOLE) {
            buf.fillRect(rc, 0x808080); // one cell: no room for a frame, a gray mark
            return;
        } else {
            // the square of EditWidgetBase.drawLeftPaneIcon
            if (rc.height > rc.width) {
                int delta = rc.height - rc.width;
                rc.top += delta / 2;
                rc.bottom -= (delta + 1) / 2;
            } else {
                int delta = rc.width - rc.height;
                rc.left += delta / 2;
                rc.right -= (delta + 1) / 2;
            }
            int dh = rc.height / 5;
            rc.top += dh;
            rc.bottom -= dh;
            int dw = rc.width / 5;
            rc.left += dw;
            rc.right -= dw;
            int t = rc.width >= 8 ? rc.width / 4 : 1;
            buf.drawFrame(rc, _colorIconBreakpoint, Rect(t, t, t, t));
        }
    }

    void setBookmarkList(EditorBookmark[] bookmarks) {
        // remove all existing breakpoints
        content.lineIcons.removeByType(LineIconType.bookmark);
        // add new breakpoints
        foreach(bp; bookmarks) {
            LineIcon icon = new LineIcon(LineIconType.bookmark, bp.line - 1);
            content.lineIcons.add(icon);
        }
        rememberMarksIfUnmodified(); // (#708)
    }

    /// the editor's bookmarks: their lines; the workspace sets their file and project (#699)
    EditorBookmark[] getBookmarkList() {
        LineIcon[] icons = content.lineIcons.findByType(LineIconType.bookmark);
        EditorBookmark[] bookmarks;
        foreach(icon; icons) {
            EditorBookmark bp = new EditorBookmark();
            bp.line = icon.line + 1;
            bookmarks ~= bp;
        }
        return bookmarks;
    }

    protected void onMarksChange(EditableContent content, LineIcon[] movedMarks, LineIcon[] removedMarks) {
        if (_holdsMarkChanges) {
            _movedMarks ~= movedMarks;
            _removedMarks ~= removedMarks;
            return;
        }
        bool changed = false;
        // bookmark icons have no object: the editor's list is made from the icons (#705)
        bool bookmarkChanged = hasBookmark(movedMarks) || hasBookmark(removedMarks);
        foreach(moved; movedMarks) {
            if (moved.type == LineIconType.breakpoint) {
                Breakpoint bp = cast(Breakpoint)moved.objectParam;
                if (bp) {
                    // update Breakpoint line
                    bp.line = moved.line + 1;
                    changed = true;
                }
            }
        }
        foreach(removed; removedMarks) {
            if (removed.type == LineIconType.breakpoint) {
                Breakpoint bp = cast(Breakpoint)removed.objectParam;
                if (bp) {
                    changed = true;
                }
            }
        }
        _savedMarks.removedByEdit(removedMarks); // back if the changes are discarded (#708)
        if (changed)
            notifyBreakpointListChanged();
        if (bookmarkChanged)
            notifyBookmarkListChanged();
    }

    protected void notifyBreakpointListChanged() {
        // also for files outside the workspace's projects (#690)
        if (breakpointListChanged.assigned)
            breakpointListChanged(projectSourceFile, filename, getBreakpointList());
    }

    protected void notifyBookmarkListChanged() {
        // also for files outside the workspace's projects (#699)
        if (bookmarkListChanged.assigned)
            bookmarkListChanged(projectSourceFile, filename, getBookmarkList());
    }

    /// the expression to watch at `pos` (#650): the selection if it is on one line and contains `pos`, else the
    /// expression at `pos`
    string watchExpressionAt(TextPosition pos) {
        import std.string : strip;
        import std.utf : toUTF8;
        TextRange sel = selectionRange;
        if (!sel.empty && sel.start.line == sel.end.line && !(pos < sel.start) && !(sel.end < pos))
            return toUTF8(getSelectedText()).strip;
        if (pos.line < 0 || pos.line >= content.length)
            return null;
        return toUTF8(expressionAt(content.line(pos.line), pos.pos));
    }

    /// the expression to watch at the caret (#650)
    string watchExpressionAtCaret() {
        return watchExpressionAt(caretPos);
    }

    /// where the popup menu was opened: the editor's Add watch takes the expression there, not at the caret (#650)
    protected TextPosition _popupTextPos;

    override void showPopupMenu(int x, int y) {
        int cx = x - _clientRect.left;
        int cy = y - _clientRect.top;
        _popupTextPos = _wordWrap ? wordWrapMouseOffset(cx, cy) : clientToTextPos(Point(cx, cy));
        super.showPopupMenu(x, y);
    }

    override bool onMenuItemAction(const Action action) {
        if (action.id == IDEActions.DebugAddWatch) {
            // the frame adds it (it keeps the watches in the workspace)
            Action a = action.clone();
            a.stringParam = watchExpressionAt(_popupTextPos);
            if (!a.stringParam.length)
                return true;
            return dispatchAction(a);
        }
        if (action.id == IDEActions.DebugRunToCursor) {
            // the line where the menu was opened, not the caret's (#727); the frame runs it
            Action a = action.clone();
            a.longParam = _popupTextPos.line;
            a.objectParam = this;
            return dispatchAction(a);
        }
        return super.onMenuItemAction(action);
    }

    /// the line of a breakpoint action: the left pane menu's line, else the caret's
    package static int breakpointActionLine(const Action a, int caretLine) {
        return a.longParam >= 0 ? cast(int)a.longParam : caretLine;
    }

    /// whether Enable (`enable`) or Disable breakpoint changes `bp` (null: no breakpoint on the line) (#689)
    package static bool canSwitchBreakpoint(const Breakpoint bp, bool enable) {
        return bp !is null && bp.enabled != enable;
    }

    /// whether the editor enables the D source action `id` (Go to definition, completions, doc comments, paren
    /// completion, the breakpoint actions, Add watch): in D source files; Enable and Disable breakpoint only where
    /// they change `lineBreakpoint`, the breakpoint on the action's line (null: none) (#689)
    package static bool sourceActionEnabled(int id, bool dSourceFile, const Breakpoint lineBreakpoint) {
        if (!dSourceFile)
            return false;
        if (id == IDEActions.DebugEnableBreakpoint)
            return canSwitchBreakpoint(lineBreakpoint, true);
        if (id == IDEActions.DebugDisableBreakpoint)
            return canSwitchBreakpoint(lineBreakpoint, false);
        return true;
    }

    /// the breakpoint on `line`, or null
    protected Breakpoint breakpointAt(int line) {
        LineIcon icon = content.lineIcons.findByLineAndType(line, LineIconType.breakpoint);
        return icon ? cast(Breakpoint)icon.objectParam : null;
    }

    protected void handleBreakpointAction(const Action a) {
        int line = breakpointActionLine(a, caretPos.line);
        LineIcon icon = content.lineIcons.findByLineAndType(line, LineIconType.breakpoint);
        switch(a.id) {
            case IDEActions.DebugToggleBreakpoint:
                if (icon)
                    removeBreakpoint(line, icon);
                else
                    addBreakpoint(line);
                break;
            case IDEActions.DebugEnableBreakpoint:
            case IDEActions.DebugDisableBreakpoint: {
                Breakpoint bp = breakpointAt(line);
                bool enable = a.id == IDEActions.DebugEnableBreakpoint;
                if (canSwitchBreakpoint(bp, enable)) {
                    bp.enabled = enable; // the workspace's object: the frame saves it and updates the debugger (#78)
                    invalidate();
                    notifyBreakpointListChanged();
                }
                break;
            }
            default:
                break;
        }
    }

    /// override to handle specific actions state (e.g. change enabled state for supported actions)
    override bool handleActionStateRequest(const Action a) {
        switch (a.id) {
            case IDEActions.GoToDefinition:
            case IDEActions.FindReferences:
            case IDEActions.CallTree:
            case IDEActions.RenameSymbol:
            case IDEActions.OrganizeImports:
            case IDEActions.AddMissingImport:
            case IDEActions.SortImports:
            case IDEActions.GetCompletionSuggestions:
            case IDEActions.GetDocComments:
            case IDEActions.GetParenCompletion:
            case IDEActions.DebugToggleBreakpoint:
            case IDEActions.DebugEnableBreakpoint:
            case IDEActions.DebugDisableBreakpoint:
            case IDEActions.DebugAddWatch:
                if (sourceActionEnabled(a.id, isDSourceFile, breakpointAt(breakpointActionLine(a, caretPos.line))))
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FormatDocument:
            case IDEActions.FormatSelection:
                a.state = canFormat ? ACTION_STATE_ENABLED : ACTION_STATE_DISABLE;
                return true;
            case IDEActions.FileSaveAs:
                a.state = ACTION_STATE_ENABLED;
                return true;
            case IDEActions.FileSave:
                if (_content.modified)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            default:
                return super.handleActionStateRequest(a);
        }
    }

    /// override to handle mouse hover timeout in text
    override protected void onHoverTimeout(Point pt, TextPosition pos) {
        // override to do something useful on hover timeout
        Log.d("onHoverTimeout ", pos);
        TextPosition start;
        if (buildIssuesAt(pt, start).length)
            return; // createTooltip shows both
        if (!isDSourceFile)
            return;
        editorTool.getDocComments(this, pos, delegate(string[]results) {
            showDocCommentsPopup(results, pt);
        });
    }

    /// returns widget visibility (Visible, Invisible, Gone)
    override @property Visibility visibility() { return super.visibility; }
    /// sets widget visibility (Visible, Invisible, Gone)
    override @property Widget visibility(Visibility visible) {
        super.visibility(visible);
        if (visible != Visibility.Visible)
            cancelEditorToolTasks();
        return this;
    }

    void cancelEditorToolTasks() {
        cancelDefinitionPreview();
        if (editorTool) {
            editorTool.cancelGoToDefinition();
            editorTool.cancelGetDocComments();
            editorTool.cancelGetCompletions();
        }
    }

    /// the text of the documentation popup: it gets the mouse events over it, the editor doesn't, nor that the mouse left
    protected class DocsPopupText : EditBox {
        this(string ID) {
            super(ID);
        }
        override bool onMouseEvent(MouseEvent event) {
            _mouseInside = false;
            return super.onMouseEvent(event);
        }
    }

    PopupWidget _docsPopup;
    /// close doc comments / call tips popup if shown
    void closeDocsPopup() {
        if (_docsPopup) {
            _docsPopup.close();
            _docsPopup = null;
        }
    }
    void showDocCommentsPopup(string[] comments, Point pt = Point(-1, -1)) {
        if (!visible)
            return;
        if (comments.length == 0)
            return;
        if (pt.x < 0 || pt.y < 0) {
            pt = textPosToClient(_caretPos).topLeft;
            pt.x += left + _leftPaneWidth;
            pt.y += top;
        }
        // one doc comment per matching symbol (e.g. overloads), separated by an empty line
        dchar[] text;
        foreach(s; comments) {
            if (text.length)
                text ~= "\n\n"d;
            text ~= toUTF32(s);
        }
        // TODO
        EditBox widget = new DocsPopupText("docComments");
        widget.styleId = "DOC_POPUP";
        widget.readOnly = true;
        //TextWidget widget = new TextWidget("docComments");
        //widget.maxLines = lineCount * 2;
        //widget.text = "Test popup"d; //text.dup;
        widget.text = text.dup;

        widget.hscrollbarMode = ScrollBarMode.Invisible;
        widget.vscrollbarMode = ScrollBarMode.Invisible;
        Point bestSize = widget.fullContentSizeWithBorders();
        bestSize.x += 5.pointsToPixels;
        //bestSize.y += 8.pointsToPixels;
        //widget.layoutHeight = lineCount * widget.fontSize;
        if (bestSize.y > height / 3) {
            bestSize.y = height / 3;
            bestSize.x += 30.pointsToPixels;
            widget.vscrollbarMode = ScrollBarMode.Visible;
        }
        if (bestSize.x > width * 3 / 4) {
            bestSize.x = width * 3 / 4;
            bestSize.y += 30.pointsToPixels;
            widget.hscrollbarMode = ScrollBarMode.Visible;
        }
        widget.minHeight = bestSize.y; //max((lineCount + 1) * widget.fontSize, bestSize.y);
        widget.maxHeight = bestSize.y;

        widget.maxWidth = bestSize.x; //width * 3 / 4;
        widget.minWidth = bestSize.x; //width / 8;
       // widget.layoutWidth = width / 3;
        uint pos = PopupAlign.Above;
        if (pt.y < top + height / 4)
            pos = PopupAlign.Below;
        if (_docsPopup) {
            _docsPopup.close();
            _docsPopup = null;
        }
        _docsPopup = window.showPopup(widget, this, PopupAlign.Point | pos, pt.x, pt.y);
        //popup.setFocus();
        _docsPopup.popupClosed = delegate(PopupWidget source) {
            Log.d("Closed Docs popup");
            if (_docsPopup is source) // not if another one replaced it
                _docsPopup = null;
            //setFocus();
        };
        _docsPopup.flags = PopupFlags.CloseOnClickOutside | PopupFlags.CloseOnMouseMoveOutside;
        invalidate();
        window.update();
    }

    protected CaretPopupMenu _completionPopupMenu;
    protected PopupWidget _completionPopup;

    dstring identPrefixUnderCursor() {
        dstring line = _content[_caretPos.line];
        if (_caretPos.pos > line.length)
            return null;
        int end = _caretPos.pos;
        int start = end;
        while (start >= 0) {
            dchar prevChar = start > 0 ? line[start - 1] : 0;
            if (!isIdentChar(prevChar))
                break;
            start--;
        }
        if (start >= end)
            return null;
        return line[start .. end].dup;
    }

    /// closes the doc comments / call tips popup and the completion popup, and drops a pending completion request:
    /// the editor is hidden (another tab selected, #141); neither popup would follow it
    void closePopups() {
        hideBriefMessage();
        cancelIssueTooltip();
        cancelDefinitionPreview();
        closeDocsPopup();
        cancelCompletionTimer();
        if (_completionPopup)
            closeCompletionPopup(_completionPopupMenu);
    }

    void closeCompletionPopup(CaretPopupMenu completion) {
        if (!_completionPopup || _completionPopupMenu !is completion)
            return;
        _completionPopup.close();
        _completionPopup = null;
        _completionPopupMenu = null;
    }

    void showCallTipsPopup(dstring[] suggestions) {
        // TODO: replace this temp solution
        string[] list;
        foreach(s; suggestions) {
            list ~= s.toUTF8;
        }
        showDocCommentsPopup(list);
    }

    void showCompletionPopup(dstring[] suggestions, string[] icons, CompletionTypes type) {

        if(suggestions.length == 0) {
            setFocus();
            return;
        }

        if (type == CompletionTypes.CallTips) {
            showCallTipsPopup(suggestions);
            return;
        }

        // Only insert singular autocompletion if automatic autocomplete is turned off!
        if (!_settings.autoAutoComplete && suggestions.length == 1) {
            insertCompletion(suggestions[0]);
            return;
        }

        showCaretPopup(new CompletionPopupMenu(this, suggestions, icons, identPrefixUnderCursor()));
    }

    /// a list at the caret; `chosen` gets the index of the selected item, after the list is closed
    void showChoicePopup(dstring[] items, void delegate(size_t index) chosen) {
        closePopups();
        showCaretPopup(new ChoicePopupMenu(this, items, chosen));
    }

    private void showCaretPopup(CaretPopupMenu menu) {
        _completionPopupMenu = menu;
        int yOffset = font.height;
        int popupPositionX = textPosToClient(_caretPos).left + left + _leftPaneWidth;
        int popupPositionY = textPosToClient(_caretPos).top + top + margins.top;
        uint popupAlign = PopupAlign.Point | PopupAlign.Right;
        int spaceBelow = window.mainWidget.pos.bottom - (popupPositionY + yOffset);
        int spaceAbove = popupPositionY - clientRect.top;
        int space = spaceBelow;
        if (spaceBelow < clientRect.height / 4) {
            // show popup above
            space = spaceAbove;
            popupAlign |= PopupAlign.Above;
            yOffset = 0;
        }
        Point bestSize = _completionPopupMenu.fullContentSizeWithBorders();
        if (bestSize.y > space) {
            bestSize.y = space;
            // the items scroll: the vertical scrollbar takes part of the width, which cut off the longest names (#579)
            bestSize.x += _completionPopupMenu.scrollbarWidth;
        }
        if (bestSize.x > width * 3 / 4) {
            bestSize.x = width * 3 / 4;
        }
        _completionPopupMenu.minHeight = bestSize.y; //max((lineCount + 1) * widget.fontSize, bestSize.y);
        _completionPopupMenu.maxHeight = bestSize.y;

        _completionPopupMenu.maxWidth = bestSize.x; //width * 3 / 4;
        _completionPopupMenu.minWidth = bestSize.x; //width / 8;


        _completionPopup = window.showPopup(_completionPopupMenu, this, popupAlign,
                                             popupPositionX,
                                             popupPositionY + yOffset);
        _completionPopup.setFocus();
        _completionPopup.popupClosed = delegate(PopupWidget source) {
            setFocus();
            if (source is _completionPopup) {
                _completionPopup = null;
                _completionPopupMenu = null; // destroyed with the popup
            }
        };
        _completionPopup.flags = PopupFlags.CloseOnClickOutside;

        debug Log.d("Showing popup at ", textPosToClient(_caretPos).left, " ", textPosToClient(_caretPos).top);
        window.update();
    }

    protected ulong _completionTimerId;
    protected enum COMPLETION_TIMER_MS = 700;
    protected void startCompletionTimer() {
        if (_completionTimerId) {
            cancelTimer(_completionTimerId);
        }
        _completionTimerId = setTimer(COMPLETION_TIMER_MS);
    }
    protected void cancelCompletionTimer() {
        if (_completionTimerId) {
            cancelTimer(_completionTimerId);
            _completionTimerId = 0;
        }
    }
    /// handle timer; return true to repeat timer event after next interval, false cancel timer
    override bool onTimer(ulong id) {
        if (id == _completionTimerId) {
            _completionTimerId = 0;
            if (!_completionPopup)
                window.dispatchAction(ACTION_GET_COMPLETIONS, this);
        }
        if (id == _briefMessageTimer) {
            _briefMessageTimer = 0;
            if (_laterMessage.length)
                showMessage(_briefMessage, _laterMessage, EditorMessageKind.Info, null, EditorPanelPosition.Bottom);
            else
                hideBriefMessage();
            return false;
        }
        if (id == _previewTimer) {
            _previewTimer = 0;
            requestDefinitionPreview();
            return false;
        }
        return super.onTimer(id);
    }

    /// override to handle focus changes
    override protected void handleFocusChange(bool focused, bool receivedFocusFromKeyboard = false) {
        if (!focused) {
            cancelCompletionTimer();
            cancelIssueTooltip();
            cancelDefinitionPreview();
            _controlHeld = false;
        }
        super.handleFocusChange(focused, receivedFocusFromKeyboard);
    }

    /// true if the text before the caret is something to complete: an identifier or '.', not in a comment or a
    /// string and not a number (#603); completions after Backspace only then, not after deleting spaces, brackets
    /// or a line break
    private bool isCompletionContextBeforeCaret() {
        TextPosition p = caretPos;
        if (p.pos <= 0 || p.line < 0 || p.line >= _content.length)
            return false;
        dstring line = _content.line(p.line);
        if (p.pos > line.length)
            return false;
        // the token props are updated on each change, before the key handling returns
        if (isNoCompletionToken(_content.tokenProp(TextPosition(p.line, p.pos - 1))))
            return false;
        return isCompletionPrefix(line[0 .. p.pos]);
    }

    /// where a completion request was made, see isCompletionContextCurrent()
    static struct CompletionContext {
        TextPosition caretPos;
        dstring lineBeforeCaret;
    }

    /// the caret position and the text before it on its line, to check that a completion answer still fits (#603)
    @property CompletionContext completionContext() {
        CompletionContext context;
        context.caretPos = _caretPos;
        if (_caretPos.line >= 0 && _caretPos.line < _content.length) {
            dstring line = _content.line(_caretPos.line);
            context.lineBeforeCaret = line[0 .. (_caretPos.pos < line.length ? _caretPos.pos : line.length)];
        }
        return context;
    }

    /// true if a completion answer for a request made at context can be shown: the editor has the focus, the caret
    /// is at the same position and the text before it on its line wasn't changed (#603)
    bool isCompletionContextCurrent(const ref CompletionContext context) {
        return focused && completionContext == context;
    }

    /// true for a key event that changes the text in a way that should show completions: a typed identifier
    /// character or '.' (Text event), or Backspace (it deletes on KeyDown)
    private bool isAutoCompleteEdit(ref KeyEvent event) {
        // shortcuts like Ctrl+Z, Ctrl+H must not trigger completion (Shift is fine: capitals, '_')
        if (event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Menu))
            return false;
        if (event.action == KeyAction.KeyDown)
            return event.keyCode == KeyCode.BACK;
        if (event.action == KeyAction.Text && event.text.length == 1)
            return isIdentChar(event.text[0]) || event.text[0] == '.';
        return false;
    }

    /// set when Ctrl+Space or AltGr+Space accepted a completion: the Text event of that key is not typed (#605)
    protected bool _skipKeyText;

    /// called by the completion popup when a key accepts a suggestion: the space the key types (or the non-breaking
    /// space some layouts give for AltGr+Space) is dropped, so that e.g. a '.' typed next follows the name directly.
    /// Only a space Text event before the next other event: some backends send none (X11 for Ctrl+Space), and then
    /// a key typed before Space is released must still be typed
    void skipTextOfCurrentKey(bool skip = true) {
        _skipKeyText = skip;
    }

    /// true while the completion popup is shown
    @property bool completionPopupShown() {
        return _completionPopup !is null;
    }

    /// a right click in the text moves the caret there first, unless it is in the selection: the context menu's
    /// actions (Go to Definition, Find References) work on the clicked symbol, not where the caret was (#747)
    override bool onMouseEvent(MouseEvent event) {
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Right
                && _clientRect.isPointInside(event.x, event.y)) {
            int x = event.x - _clientRect.left;
            int y = event.y - _clientRect.top;
            // the position as updateCaretPositionByMouse computes it
            TextPosition pos = _wordWrap ? wordWrapMouseOffset(x, y) : clientToTextPos(Point(x, y));
            if (_selectionRange.empty || !_selectionRange.isInsideOrNext(pos))
                updateCaretPositionByMouse(x, y, false);
        }
        immutable bool moved = event.action == MouseAction.Move && event.pos != _issueMousePos;
        scheduleIssueTooltip(event);
        updateDefinitionPreviewByMouse(event, moved);
        // the window tells the editor when the mouse leaves it only after a movement that was handled
        return super.onMouseEvent(event) || isControlMove(event);
    }

    protected uint _lastKeyDownCode;
    protected uint _periodKeyCode;
    /// handle keys: support autocompletion after . press with delay
    override bool onKeyEvent(KeyEvent event) {
        cancelIssueTooltip();
        updateDefinitionPreviewByKey(event);
        if (_skipKeyText) {
            _skipKeyText = false;
            if (event.action == KeyAction.Text && isSpaceText(event.text))
                return true;
        }
        // doc comments / call tips popup doesn't take focus: close it on Escape, at the end of the call,
        // or when the caret moves to another line
        if (_docsPopup) {
            if (event.action == KeyAction.KeyDown && event.keyCode == KeyCode.ESCAPE) {
                closeDocsPopup();
                return true;
            }
            if ((event.action == KeyAction.KeyDown && (event.keyCode == KeyCode.RETURN || event.keyCode == KeyCode.UP
                    || event.keyCode == KeyCode.DOWN || event.keyCode == KeyCode.PAGEUP || event.keyCode == KeyCode.PAGEDOWN))
                    || (event.action == KeyAction.Text && (event.text == ")" || event.text == ";")))
                closeDocsPopup();
        }
        if (event.action == KeyAction.KeyDown)
            _lastKeyDownCode = event.keyCode;
        if (_settings.autoAutoComplete) {
            // request completions after the key has changed the text, once per key (#601): a request on the KeyDown
            // of '.' got the text without the dot, and its fast answer (identifier completions) opened the popup,
            // which then blocked the later requests. Keys typed while the popup is open come here after it is closed.
            cancelCompletionTimer(); // the period timer is used only without auto autocomplete
            immutable bool edit = isAutoCompleteEdit(event);
            immutable bool res = handleBracketKey(event) || super.onKeyEvent(event);
            if (edit && !_completionPopup && isCompletionContextBeforeCaret())
                window.dispatchAction(ACTION_GET_COMPLETIONS, this);
            return res;
        }
        if (event.action == KeyAction.Text && event.noModifiers && event.text==".") {
            _periodKeyCode = _lastKeyDownCode;
            startCompletionTimer();
        } else {
            if (event.action == KeyAction.KeyUp && (event.text == "." || event.keyCode == KeyCode.KEY_PERIOD || event.keyCode == _periodKeyCode)) {
                // keep completion timer
            } else {
                // cancel completion timer
                cancelCompletionTimer();
            }
        }
        return handleBracketKey(event) || super.onKeyEvent(event);
    }

}

/// returns true if character is valid ident character
bool isIdentChar(dchar ch) {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_';
}

/// discarded changes: the marks of the saved file go back to their lines, also those deleted with their lines; marks
/// set since keep their line unless one of the file's goes there; marks the user removed stay removed (#708)
unittest {
    static class MarksListener : EditableContentMarksChangeListener {
        LineIcon[] removed;
        void onMarksChange(EditableContent content, LineIcon[] movedMarks, LineIcon[] removedMarks) {
            removed ~= removedMarks;
        }
    }
    auto content = new EditableContent(true);
    scope(exit) destroy(content);
    content.text = "a\nb\nc\nd\ne"d;
    auto listener = new MarksListener();
    content.marksChanged = listener;
    auto bp = new Breakpoint();
    bp.line = 2;
    content.lineIcons.add(new LineIcon(LineIconType.breakpoint, 1, bp));
    content.lineIcons.toggleBookmark(3);
    SavedMarkLines saved;
    saved.remember(content.lineIcons);
    // two lines inserted above, the bookmark's line deleted, a bookmark set
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(0, 0), TextPosition(0, 0)),
            ["x"d, "y"d, ""d]), null);
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(5, 0), TextPosition(6, 0)),
            [""d]), null);
    assert(content.lineIcons.findByType(LineIconType.breakpoint)[0].line == 3);
    bp.line = 4; // as DSourceEdit.onMarksChange does
    assert(content.lineIcons.findByType(LineIconType.bookmark).length == 0 && listener.removed.length == 1);
    saved.removedByEdit(listener.removed);
    content.lineIcons.toggleBookmark(0);
    bool breakpoints, bookmarks;
    saved.restore(content.lineIcons, breakpoints, bookmarks);
    assert(breakpoints && bookmarks);
    assert(content.lineIcons.findByType(LineIconType.breakpoint)[0].line == 1 && bp.line == 2);
    LineIcon[] marks = content.lineIcons.findByType(LineIconType.bookmark);
    assert(marks.length == 2 && marks[0].line == 0 && marks[1].line == 3);
    assert(content.lineIcons.findByLineAndType(3, LineIconType.bookmark)); // sorted again
    // an agent's breakpoint, deleted with its line, doesn't come back after its session; the user's does
    foreach (temporary; [true, false]) {
        saved.remember(content.lineIcons);
        bp.isTemporary = temporary;
        saved.removedByEdit([content.lineIcons.findByType(LineIconType.breakpoint)[0]]);
        saved.forgetTemporary();
        assert(saved._removed.length == (temporary ? 0 : 1) && saved._lines.length == (temporary ? 2 : 3));
    }
    // a bookmark set on the line of one deleted with its line, or of one moved: the file's, once
    saved.remember(content.lineIcons);
    listener.removed = null;
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(3, 0), TextPosition(4, 0)),
            [""d]), null);
    saved.removedByEdit(listener.removed);
    content.lineIcons.toggleBookmark(3);
    saved.restore(content.lineIcons, breakpoints, bookmarks);
    marks = content.lineIcons.findByType(LineIconType.bookmark);
    assert(marks.length == 2 && marks[1] is listener.removed[0] && marks[1].line == 3);
    LineIcon first = marks[0];
    saved.remember(content.lineIcons);
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(0, 0), TextPosition(0, 0)),
            ["z"d, ""d]), null);
    content.lineIcons.toggleBookmark(0);
    saved.restore(content.lineIcons, breakpoints, bookmarks);
    marks = content.lineIcons.findByType(LineIconType.bookmark);
    assert(bookmarks && marks.length == 2 && marks[0] is first && marks[0].line == 0 && marks[1].line == 3);
    // nothing moved: nothing changes; a breakpoint the user removed stays removed
    saved.remember(content.lineIcons);
    content.lineIcons.remove(content.lineIcons.findByType(LineIconType.breakpoint)[0]);
    saved.restore(content.lineIcons, breakpoints, bookmarks);
    assert(!breakpoints && !bookmarks && content.lineIcons.findByType(LineIconType.breakpoint).length == 0);
}

/// true if `marks` include a bookmark (#705)
bool hasBookmark(LineIcon[] marks) {
    import std.algorithm : canFind;
    return marks.canFind!(m => m.type == LineIconType.bookmark);
}

/// bookmarks have no object (dlangui's toggle makes them so): moved or removed by an edit, they are reported (#705)
unittest {
    static class MarksListener : EditableContentMarksChangeListener {
        LineIcon[] moved, removed;
        void onMarksChange(EditableContent content, LineIcon[] movedMarks, LineIcon[] removedMarks) {
            moved = movedMarks;
            removed = removedMarks;
        }
    }
    auto content = new EditableContent(true);
    scope(exit) destroy(content);
    content.text = "a\nb\nc\nd"d;
    auto listener = new MarksListener();
    content.marksChanged = listener;
    content.lineIcons.toggleBookmark(2);
    content.lineIcons.add(new LineIcon(LineIconType.breakpoint, 3));
    // a line inserted above
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(0, 0), TextPosition(0, 0)),
            ["new"d, ""d]), null);
    assert(content.lineIcons.findByType(LineIconType.bookmark)[0].line == 3);
    assert(hasBookmark(listener.moved) && !hasBookmark(listener.removed));
    // its line deleted
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(3, 0), TextPosition(4, 0)),
            [""d]), null);
    assert(hasBookmark(listener.removed) && !hasBookmark(listener.moved));
    assert(!hasBookmark([new LineIcon(LineIconType.breakpoint, 1)]) && !hasBookmark(null));
}

/// true for the text of a typed space: ' ' or a non-breaking space (AltGr+Space in some layouts) (#605)
bool isSpaceText(dstring text) {
    return text.length == 1 && (text[0] == ' ' || text[0] == '\u00A0');
}

unittest {
    assert(isSpaceText(" "d) && isSpaceText("\u00A0"d));
    assert(!isSpaceText(""d) && !isSpaceText("."d) && !isSpaceText("  "d) && !isSpaceText("\t"d));
}

/// true for the modifiers of a Space that accepts the selected completion: Ctrl, or AltGr (Win32 reports it as
/// Ctrl+Alt, SDL and X11 as right Alt). Left Alt+Space (window menu) and Win+Space (keyboard layout) go to the
/// system (#608)
bool isCompletionAcceptSpace(uint flags) {
    if (flags & KeyFlag.Control)
        return true;
    version (Windows) {
        // right Alt without Ctrl is plain Alt here (US layouts): it opens the window menu too
        return false;
    } else {
        return (flags & KeyFlag.RAlt) == KeyFlag.RAlt && (flags & KeyFlag.LAlt) != KeyFlag.LAlt
            && !(flags & KeyFlag.Menu);
    }
}

unittest {
    assert(isCompletionAcceptSpace(KeyFlag.Control) && isCompletionAcceptSpace(KeyFlag.Control | KeyFlag.Shift));
    assert(isCompletionAcceptSpace(KeyFlag.LControl | KeyFlag.RAlt)); // AltGr on Win32
    assert(!isCompletionAcceptSpace(0) && !isCompletionAcceptSpace(KeyFlag.Shift));
    assert(!isCompletionAcceptSpace(KeyFlag.Alt) && !isCompletionAcceptSpace(KeyFlag.LAlt));
    assert(!isCompletionAcceptSpace(KeyFlag.Menu) && !isCompletionAcceptSpace(KeyFlag.LMenu));
    version (Windows) {
        assert(!isCompletionAcceptSpace(KeyFlag.RAlt));
    } else {
        assert(isCompletionAcceptSpace(KeyFlag.RAlt)); // AltGr on SDL and X11
        assert(!isCompletionAcceptSpace(KeyFlag.RAlt | KeyFlag.LAlt));
        assert(!isCompletionAcceptSpace(KeyFlag.RAlt | KeyFlag.Menu));
    }
}

/// the name `pos` is in or beside in `line`; false if there is none, or a number
bool nameInLine(dstring line, int pos, out int start, out int end) {
    import std.uni : isAlphaNum;
    static bool isNameChar(dchar ch) {
        return ch == '_' || isAlphaNum(ch);
    }
    if (pos < 0 || pos > line.length)
        return false;
    start = end = pos;
    while (start > 0 && isNameChar(line[start - 1]))
        start--;
    while (end < line.length && isNameChar(line[end]))
        end++;
    return start < end && !(line[start] >= '0' && line[start] <= '9');
}

unittest {
    int start, end;
    assert(nameInLine("a.größe + 1x"d, 2, start, end) && start == 2 && end == 7);
    assert(nameInLine("a.größe + 1x"d, 7, start, end) && start == 2 && end == 7);
    assert(nameInLine("a.größe + 1x"d, 0, start, end) && start == 0 && end == 1);
    assert(!nameInLine("a.größe + 1x"d, 8, start, end) && !nameInLine("a.größe + 1x"d, 12, start, end));
    assert(!nameInLine(""d, 0, start, end) && !nameInLine("ab"d, 3, start, end) && !nameInLine("ab"d, -1, start, end));
}

/// returns true if all characters are valid ident chars
bool isIdentText(dstring s) {
    foreach(ch; s)
        if (!isIdentChar(ch))
            return false;
    return true;
}

/// true for a token category without completions: comments, string and character literals (#603)
bool isNoCompletionToken(ubyte tokenProp) {
    switch (tokenCategory(tokenProp)) {
        case TokenCategory.Comment:
        case TokenCategory.String:
        case TokenCategory.Character:
            return true;
        default:
            // unterminated strings and comments (also character literals: Error_InvalidString in dsyntax.d)
            return tokenProp == TokenCategory.Error_InvalidString || tokenProp == TokenCategory.Error_InvalidComment;
    }
}

/**
    True if the text of a line before the caret ends with something to complete (#603): an identifier that doesn't
    start with a digit, or a '.' after such an identifier or another expression (`foo().`, `a[1].`, `.` for the
    module scope). Not after a number (`1.`, `1.5`, `0x1F`) or in `..`.
*/
bool isCompletionPrefix(dstring textBeforeCaret) {
    size_t end = textBeforeCaret.length;
    if (!end)
        return false;
    immutable bool dot = textBeforeCaret[end - 1] == '.';
    if (dot)
        end--;
    else if (!isIdentChar(textBeforeCaret[end - 1]))
        return false;
    size_t start = end;
    while (start > 0 && isIdentChar(textBeforeCaret[start - 1]))
        start--;
    if (start < end)
        return !(textBeforeCaret[start] >= '0' && textBeforeCaret[start] <= '9'); // an identifier, not a number
    // a '.' without an identifier before it: not in ".."
    return !(start > 0 && textBeforeCaret[start - 1] == '.');
}

unittest {
    assert(isCompletionPrefix("    foo"d));
    assert(isCompletionPrefix("_cur"d));
    assert(isCompletionPrefix("x1"d));
    assert(isCompletionPrefix("_currentFigure."d));
    assert(isCompletionPrefix("x1."d));
    assert(isCompletionPrefix("foo()."d));
    assert(isCompletionPrefix("a[1]."d));
    assert(isCompletionPrefix("."d));
    assert(isCompletionPrefix("a[0 .. b"d)); // the identifier after ".."
    assert(!isCompletionPrefix(""d));
    assert(!isCompletionPrefix("foo("d));
    assert(!isCompletionPrefix("foo "d));
    assert(!isCompletionPrefix("1"d));
    assert(!isCompletionPrefix("x = 1."d));
    assert(!isCompletionPrefix("x = 1.5"d));
    assert(!isCompletionPrefix("0x1F"d));
    assert(!isCompletionPrefix(".5"d));
    assert(!isCompletionPrefix("a.."d));

    assert(isNoCompletionToken(TokenCategory.Comment_SingleLine));
    assert(isNoCompletionToken(TokenCategory.Comment_MultyLineDoc));
    assert(isNoCompletionToken(TokenCategory.String));
    assert(isNoCompletionToken(TokenCategory.Character));
    assert(isNoCompletionToken(TokenCategory.Error_InvalidString));
    assert(isNoCompletionToken(TokenCategory.Error_InvalidComment));
    assert(!isNoCompletionToken(TokenCategory.Identifier));
    assert(!isNoCompletionToken(TokenCategory.Identifier_Member));
    assert(!isNoCompletionToken(TokenCategory.Op));
    assert(!isNoCompletionToken(TokenCategory.Keyword));
    assert(!isNoCompletionToken(0)); // no syntax highlight
}

/// a menu that `DSourceEdit` shows at the caret
class CaretPopupMenu : PopupMenu {
    protected DSourceEdit _editor;

    this(DSourceEdit editor, MenuItem items) {
        super(items);
        _editor = editor;
    }

    Point fullContentSizeWithBorders() {
        measure(2000.pointsToPixels, 2000.pointsToPixels);
        // measured size already includes padding and margins
        return Point(measuredWidth, measuredHeight);
    }

    /// width of the vertical scrollbar shown when the items don't fit the height, after fullContentSizeWithBorders (#579)
    @property int scrollbarWidth() {
        return _scrollbar ? _scrollbar.measuredWidth : 0;
    }
}

/// see `DSourceEdit.showChoicePopup`
private class ChoicePopupMenu : CaretPopupMenu {
    this(DSourceEdit editor, dstring[] items, void delegate(size_t index) chosen) {
        MenuItem menu = new MenuItem();
        foreach (i, item; items) {
            auto action = new Action(IDEActions.InsertCompletion, item);
            action.longParam = i;
            menu.add(action);
        }
        menu.updateActionState(editor);
        super(editor, menu);
        menuItemAction = delegate(const Action a) {
            immutable size_t index = cast(size_t)a.longParam;
            editor.window.executeInUiThread(() => chosen(index));
            return true;
        };
        selectItem(0);
    }

    override bool onKeyEvent(KeyEvent event) {
        if (event.keyCode == KeyCode.ESCAPE) {
            _editor.closeCompletionPopup(this);
            return true;
        }
        return super.onKeyEvent(event);
    }
}

class CompletionPopupMenu : CaretPopupMenu {
    protected dstring _initialPrefix;
    protected dstring _prefix;
    protected dstring[] _suggestions;
    protected string[] _icons;
    protected MenuItem _items;
    this(DSourceEdit editor, dstring[] suggestions, string[] icons, dstring initialPrefix) {
        _initialPrefix = initialPrefix;
        _prefix = initialPrefix.dup;
        _editor = editor;
        _suggestions = suggestions;
        _icons = icons;
        _items = updateItems();
        super(editor, _items);
        menuItemAction = _editor;
        //maxHeight(400);
        selectItem(0);
    }

    MenuItem updateItems() {
        MenuItem res = new MenuItem();
        foreach(i, dstring suggestion ; _suggestions) {
            if (_prefix.length && !suggestion.startsWith(_prefix))
                continue;
            string iconId;
            if (i < _icons.length)
                iconId = _icons[i];
            auto action = new Action(IDEActions.InsertCompletion, suggestion);
            action.iconId = iconId;
            res.add(action);
        }
        res.updateActionState(_editor);
        return res;
    }
    /// accept the selected suggestion, if there is one; this closes and destroys the popup
    private void acceptSelected() {
        if (_selectedItemIndex >= 0)
            itemClicked(_selectedItemIndex);
    }

    /// handle keys
    override bool onKeyEvent(KeyEvent event) {
        if (event.action == KeyAction.Text) {
            if (isSpaceText(event.text) && (event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Menu))) {
                // Ctrl+Space or AltGr+Space as a Text event (SDL sends one for AltGr+Space, Win32 one after a
                // KeyDown below that accepted nothing): accept, type nothing (#605)
                if (isCompletionAcceptSpace(event.flags)) {
                    acceptSelected();
                    return true;
                }
                // left Alt+Space, Win+Space (X11 sends only a Text event when the window manager doesn't take
                // them): not for the popup, it stays open and nothing is typed (#608)
                return false;
            }
            // close first, then pass the key on: the editor requests completions for the new text (#601);
            // closing destroys this popup, so keep the editor in a local variable
            auto editor = _editor;
            editor.closeCompletionPopup(this);
            editor.onKeyEvent(event);
            return true;
        } else if (event.keyCode == KeyCode.ESCAPE) {
            _editor.closeCompletionPopup(this);
            return true;
        } else if (event.action == KeyAction.KeyDown && event.keyCode == KeyCode.BACK && event.noModifiers) {
            if (_prefix.length > _initialPrefix.length) {
                _prefix.length = _prefix.length - 1;
                MenuItem newItems = updateItems();
                _editor.onKeyEvent(event);
                menuItems = newItems;
                selectItem(0);
            } else {
                // Backspace past the prefix: close first, as for typed characters
                auto editor = _editor;
                editor.closeCompletionPopup(this);
                editor.onKeyEvent(event);
            }
            return true;
        } else if (event.action == KeyAction.KeyDown && event.keyCode == KeyCode.SPACE) {
            // Space doesn't accept the selected suggestion (#605): the menu would activate it on KeyDown. The Text
            // event that follows closes the popup and types the space into the editor (see above); Enter accepts
            if (!(event.flags & (KeyFlag.Control | KeyFlag.Alt | KeyFlag.Menu)))
                return true;
            // left Alt+Space opens the window menu (Windows, most Linux window managers), Win+Space switches the
            // keyboard layout: not handled, so that the system gets them; not passed to the menu either, which
            // would activate the selected item (#608)
            if (!isCompletionAcceptSpace(event.flags))
                return false;
            // Ctrl+Space and AltGr+Space accept it, without typing a character: a name accepted this way can be
            // followed by '.' directly
            auto editor = _editor;
            editor.skipTextOfCurrentKey();
            acceptSelected();
            if (editor.completionPopupShown)
                editor.skipTextOfCurrentKey(false); // nothing accepted (no item selected)
            // handled also then: not the window's Ctrl+Space accelerator, which would show a second popup
            return true;
        }
        return super.onKeyEvent(event);
    }
}

/**
    The expression at a position of a line, to watch it (#650): the identifier at or just before `pos`, with the
    identifiers before it that it is a member of (`a.b` for a position in `b` of `a.b.c`). Empty if there is no
    identifier there.
*/
dstring expressionAt(dstring line, int pos) {
    static bool identChar(dchar ch) {
        import std.uni : isAlpha;
        return ch == '_' || (ch >= '0' && ch <= '9') || isAlpha(ch);
    }
    if (pos < 0 || pos > line.length)
        return null;
    size_t end = pos;
    // in or right after an identifier
    if ((end >= line.length || !identChar(line[end])) && end > 0 && identChar(line[end - 1]))
        end--;
    if (end >= line.length || !identChar(line[end]))
        return null;
    while (end < line.length && identChar(line[end]))
        end++;
    size_t start = end;
    while (true) {
        while (start > 0 && identChar(line[start - 1]))
            start--;
        if (start >= 2 && line[start - 1] == '.' && identChar(line[start - 2]))
            start--; // a member: the expression before the dot too
        else if (start >= 2 && line[start - 1] == '.' && (line[start - 2] == ']' || line[start - 2] == ')'))
            return null; // a member of an element or a call result: the member alone would be another variable
        else
            break;
    }
    // not a number
    if (line[start] >= '0' && line[start] <= '9')
        return null;
    return line[start .. end];
}

unittest {
    assert(expressionAt("    foo.bar.baz = 1;"d, 13) == "foo.bar.baz"d);
    assert(expressionAt("    foo.bar.baz = 1;"d, 15) == "foo.bar.baz"d); // right after it
    assert(expressionAt("    foo.bar.baz = 1;"d, 5) == "foo"d);
    assert(expressionAt("x = arr[i];"d, 4) == "arr"d && expressionAt("x = arr[i];"d, 8) == "i"d);
    assert(expressionAt("x = 42;"d, 4) is null && expressionAt("  "d, 1) is null && expressionAt(""d, 0) is null);
    assert(expressionAt("a = b"d, 5) == "b"d && expressionAt("a = b"d, 6) is null);
    assert(expressionAt("x = items[i].count;"d, 15) is null && expressionAt("x = f().y;"d, 8) is null);
}

/// Enable and Disable breakpoint are enabled only where they change a breakpoint (#689): the line is the left pane
/// menu's, else the caret's
unittest {
    MenuItem leftPane = new MenuItem();
    DSourceEdit.addBreakpointItems(leftPane, 7, null);
    assert(DSourceEdit.breakpointActionLine(leftPane.subitem(1).action, 3) == 7); // Enable, from the left pane
    assert(DSourceEdit.breakpointActionLine(leftPane.subitem(0).action, 3) == 7);
    assert(DSourceEdit.breakpointActionLine(ACTION_DEBUG_ENABLE_BREAKPOINT, 3) == 3); // the Debug menu: the caret
    MenuItem atTop = new MenuItem();
    DSourceEdit.addBreakpointItems(atTop, 0, null);
    assert(DSourceEdit.breakpointActionLine(atTop.subitem(2).action, 3) == 0); // line 0 isn't "no line"

    auto bp = new Breakpoint();
    assert(!DSourceEdit.canSwitchBreakpoint(null, true) && !DSourceEdit.canSwitchBreakpoint(null, false));
    assert(!DSourceEdit.canSwitchBreakpoint(bp, true) && DSourceEdit.canSwitchBreakpoint(bp, false));
    bp.enabled = false;
    assert(DSourceEdit.canSwitchBreakpoint(bp, true) && !DSourceEdit.canSwitchBreakpoint(bp, false));

    // the states handleActionStateRequest gives
    alias enabled = DSourceEdit.sourceActionEnabled;
    auto on = new Breakpoint(), off = new Breakpoint();
    off.enabled = false;
    foreach (id; [IDEActions.GoToDefinition, IDEActions.FindReferences, IDEActions.CallTree, IDEActions.RenameSymbol,
            IDEActions.OrganizeImports, IDEActions.AddMissingImport, IDEActions.SortImports,
            IDEActions.GetCompletionSuggestions, IDEActions.GetDocComments,
            IDEActions.GetParenCompletion, IDEActions.DebugToggleBreakpoint, IDEActions.DebugAddWatch]) {
        assert(enabled(id, true, null) && enabled(id, true, on) && enabled(id, true, off));
        assert(!enabled(id, false, null));
    }
    assert(!enabled(IDEActions.DebugEnableBreakpoint, true, null) && !enabled(IDEActions.DebugEnableBreakpoint, true, on));
    assert(enabled(IDEActions.DebugEnableBreakpoint, true, off) && !enabled(IDEActions.DebugEnableBreakpoint, false, off));
    assert(!enabled(IDEActions.DebugDisableBreakpoint, true, null) && !enabled(IDEActions.DebugDisableBreakpoint, true, off));
    assert(enabled(IDEActions.DebugDisableBreakpoint, true, on) && !enabled(IDEActions.DebugDisableBreakpoint, false, on));
}
