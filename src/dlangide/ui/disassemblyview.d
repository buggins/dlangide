module dlangide.ui.disassemblyview;

import dlangui.core.config;
import dlangui.core.types;
import dlangui.core.logger;
import dlangui.graphics.drawbuf;
import dlangui.widgets.editors;
import dlangui.widgets.srcedit;
import dlangui.widgets.scroll : ScrollBarMode;
import dlangide.ui.settings;
import ddebug.common.debugger : DisassemblyLine;

/**
    The Disassembly tab (#652): the debugger's disassembly of the current function in address order, with the source
    lines of the instructions; the instruction at the current address is highlighted. Read-only; the text lines are
    built from `DisassemblyLine`s, a function's name before its first instruction.
*/
class DisassemblyView : SourceEdit {
    private DisassemblyLine[] _lines;
    /// the `_lines` index of each text line, -1 for function names
    private ptrdiff_t[] _textLineItems;
    private ulong _currentAddress;
    private int _currentLine = -1;
    /// the text of source files, by full path, read when first needed; null for files that can't be read
    private string[][string] _sources;
    private int _previousFontSizeSetting;

    this(string ID) {
        super(ID);
        _hscrollbarMode = ScrollBarMode.Auto;
        _vscrollbarMode = ScrollBarMode.Auto;
        static if (BACKEND_GUI) {
            styleId = null;
            backgroundColor = style.customColor("edit_background");
        }
        readOnly = true;
        showLineNumbers = false;
        showModificationMarks = false;
        showIcons = false;
        showFolding = false;
        wantTabs = false;
    }

    override void onThemeChanged() {
        static if (BACKEND_GUI) backgroundColor = style.customColor("edit_background");
        super.onThemeChanged();
    }

    /// the editor font of the settings, as in source editors
    void applySettings(IDESettings settings) {
        string face = settings.editorFontFace;
        if (face == "Default")
            face = null;
        else if (face)
            face ~= ",";
        face ~= DEFAULT_SOURCE_EDIT_FONT_FACES;
        fontFace = face;
        int newFontSizeSetting = settings.editorFontSize;
        bool needChangeFontSize = _previousFontSizeSetting == 0 || (_previousFontSizeSetting != newFontSizeSetting
            && _previousFontSizeSetting.pointsToPixels == fontSize);
        if (needChangeFontSize) {
            fontSize = newFontSizeSetting.pointsToPixels;
            _previousFontSizeSetting = newFontSizeSetting;
        }
    }

    /// true if an instruction at `address` is shown
    bool contains(ulong address) const {
        foreach (ref l; _lines)
            if (!l.isSource && l.address == address)
                return true;
        return false;
    }

    /// true if instructions are shown (not a message, not empty)
    @property bool hasDisassembly() const {
        foreach (ref l; _lines)
            if (!l.isSource)
                return true;
        return false;
    }

    /// shows a disassembly; the current address stays
    void setDisassembly(DisassemblyLine[] lines) {
        _lines = lines;
        _textLineItems = null;
        dstring[] text;
        string func;
        foreach (i, ref l; lines) {
            if (!l.isSource && l.func.length && l.func != func) {
                func = l.func;
                text ~= toUTF32(func ~ ":");
                _textLineItems ~= -1;
            }
            text ~= toUTF32(formatLine(l));
            _textLineItems ~= cast(ptrdiff_t)i;
        }
        _currentLine = -1;
        setText(text);
        currentAddress = _currentAddress;
    }

    /// shows a message instead of a disassembly, e.g. that the debugger can't disassemble
    void setMessage(dstring message) {
        _lines = null;
        _textLineItems = null;
        _currentLine = -1;
        setText([message]);
    }

    /// the address of the instruction to highlight; the view scrolls to it
    @property ulong currentAddress() const { return _currentAddress; }
    @property void currentAddress(ulong address) {
        _currentAddress = address;
        _currentLine = -1;
        foreach (i, item; _textLineItems) {
            if (item >= 0 && !_lines[item].isSource && _lines[item].address == address) {
                _currentLine = cast(int)i;
                break;
            }
        }
        if (_currentLine >= 0)
            setCaretPos(_currentLine, 0, true, true);
        invalidate();
    }

    /// the text line of the current instruction, -1 if it isn't shown
    @property int currentLine() const { return _currentLine; }

    private void setText(dstring[] lines) {
        import std.array : join;
        text = lines.join("\n"d);
    }

    /// `    0x0000555555568626 <+4>   push %rbp`, or `app.d:7  <source line>`
    private string formatLine(ref DisassemblyLine l) {
        import std.format : format;
        import std.path : baseName;
        import std.string : stripRight;
        if (l.isSource) {
            string src = sourceLine(l.file, l.line);
            return format("%s:%d  %s", l.file.length ? baseName(l.file) : "??", l.line, src.stripRight);
        }
        string offset = l.offset >= 0 ? format("<+%d>", l.offset) : "";
        return format("    0x%016x %-8s %s", l.address, offset, l.instruction);
    }

    /// the text of a source line, empty if the file can't be read
    private string sourceLine(string file, int line) {
        if (!file.length || line < 1)
            return null;
        string[]* p = file in _sources;
        if (!p) {
            _sources[file] = readSourceLines(file);
            p = file in _sources;
        }
        return line <= p.length ? (*p)[line - 1] : null;
    }

    private static string[] readSourceLines(string file) {
        import std.file : readText;
        import std.string : splitLines;
        try {
            string s = readText(file);
            return s.splitLines;
        } catch (Exception e) {
            // a missing file, or not UTF-8: the source lines show only the file name and line number
            Log.d("Disassembly: cannot read source file ", file, ": ", e.msg);
            return null;
        }
    }

    override protected void drawLineBackground(DrawBuf buf, int lineIndex, Rect lineRect, Rect visibleRect) {
        if (lineIndex == _currentLine)
            buf.fillRect(visibleRect, _currentLineHighlightColor);
        super.drawLineBackground(buf, lineIndex, lineRect, visibleRect);
    }

    /// as the execution line of source editors
    private uint _currentLineHighlightColor = BACKEND_GUI ? 0x808080FF : 0x000080;
}

private dstring toUTF32(string s) {
    import std.utf : toUTF32;
    return s.toUTF32;
}
