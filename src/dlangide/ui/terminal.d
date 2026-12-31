module dlangide.ui.terminal;

import dlangui.widgets.widget;
import ddebug.common.programenv : ProgramEnvironment;
import dlangui.widgets.controls;
import dlangui.widgets.scrollbar;

struct TerminalAttr {
    ubyte bgColor = 0;
    ubyte textColor = 7;
    ubyte flags = 0;
}

struct TerminalChar {
    TerminalAttr attr;
    dchar ch = ' ';
}

__gshared static uint[16] TERMINAL_PALETTE = [
    0x000000, // black
    0xFF0000,
    0x00FF00,
    0xFFFF00,
    0x0000FF,
    0xFF00FF,
    0x00FFFF,
    0xC0C0C0, // white
    0x808080,
    0x800000,
    0x008000,
    0x808000,
    0x000080,
    0x800080,
    0x008080,
    0xFFFFFF,
];

uint attrToColor(ubyte v) {
    if (v >= 16)
        return 0;
    return TERMINAL_PALETTE[v];
}

struct TerminalLine {
    TerminalChar[] line;
    bool overflowFlag;
    bool eolFlag;
    void clear() {
        line.length = 0;
        overflowFlag = false;
        eolFlag = false;
    }
    /// the text continues on the next line (wrapped at the terminal width): joined without a line break when copied
    void markLineOverflow() { overflowFlag = true; }
    void markLineEol() { eolFlag = true; }
    void putCharAt(dchar ch, int x, TerminalAttr currentAttr) {
        if (x >= line.length) {
            TerminalChar d;
            d.attr = currentAttr;
            d.ch = ' ';
            while (x >= line.length) {
                line.assumeSafeAppend;
                line ~= d;
            }
        }
        line[x].attr = currentAttr;
        line[x].ch = ch;
    }
}

/// a cell boundary (or a cell) in the terminal buffer: line index in TerminalContent.lines, column
struct TerminalPos {
    int line;
    int col;
    int opCmp(const TerminalPos b) const {
        if (line != b.line)
            return line < b.line ? -1 : 1;
        return col < b.col ? -1 : (col > b.col ? 1 : 0);
    }
}

/// characters that end a word for selection by double-click (paths and file:line:column stay one word)
private bool isTerminalWordChar(dchar ch) {
    import std.algorithm : canFind;
    return ch > ' ' && !"()[]{}<>\"'`,;|"d.canFind(ch);
}

struct TerminalContent {
    TerminalLine[] lines;
    Rect rc;
    FontRef font;
    TerminalAttr currentAttr;
    TerminalAttr defAttr;
    int maxBufferLines = 3000;
    // selection by mouse (#401): from selectionAnchor to selectionEnd (cell boundaries, in either order)
    bool hasSelection;
    TerminalPos selectionAnchor;
    TerminalPos selectionEnd;
    uint selectionColor = 0xB060A0FF;
    int topLine;
    int width; // width in chars
    int height; // height in chars
    int charw; // single char width
    int charh; // single char height
    int cursorx;
    int cursory;
    bool focused;
    bool _lineWrap = true;
    @property void lineWrap(bool v) {
        _lineWrap = v;
    }
    void clear() {
        hasSelection = false;
        lines.length = 0;
        cursorx = cursory = topLine= 0;
    }
    /// set default colors (e.g. from the UI theme); cells and current attributes using the old default get the new one
    void setDefaultAttr(TerminalAttr attr) {
        TerminalAttr old = defAttr;
        if (old == attr)
            return;
        foreach (ref l; lines)
            foreach (ref ch; l.line)
                if (ch.attr == old)
                    ch.attr = attr;
        if (currentAttr == old)
            currentAttr = attr;
        defAttr = attr;
    }
    /// background color for areas without characters
    @property uint defaultBackgroundColor() {
        return attrToColor(defAttr.bgColor);
    }
    void resetTerminal() {
        for (int i = topLine; i < cast(int)lines.length; i++) {
            lines[i] = TerminalLine.init;
        }
        cursorx = 0;
        cursory = topLine;
    }
    @property int screenTopLine() {
        int y = cast(int)lines.length - height;
        if (y < 0)
            y = 0;
        return y;
    }
    void eraseScreen(int direction, bool forLine) {
        if (forLine) {
            for (int x = 0; x < width; x++) {
                if ((direction == 1 && x <= cursorx) || (direction < 1 && x >= cursorx) || (direction == 2))
                    putCharAt(' ', x, cursory);
            }
        } else {
            int screenTop = screenTopLine;
            for (int y = 0; y < height; y++) {
                int yy = screenTop + y;
                if ((direction == 1 && yy <= cursory) || (direction < 1 && yy >= cursory) || (direction == 2)) {
                    for (int x = 0; x < width; x++) {
                        putCharAt(' ', x, yy);
                    }
                }
            }
            if (direction == 2) {
                cursorx = 0;
                cursory = screenTop;
            }
        }
    }
    /// move cursor to column x (1-based) of the current line (ESC [ n G)
    void moveCursorToColumn(int x) {
        cursorx = x < 1 ? 0 : (x > width ? width - 1 : x - 1);
    }
    /// erase n characters from the cursor on, without moving it (ESC [ n X)
    void eraseChars(int n) {
        if (cursory < 0 || cursory >= lines.length)
            return;
        TerminalChar[] line = lines[cursory].line;
        for (int x = cursorx; x < cursorx + n && x < line.length; x++) {
            line[x].ch = ' ';
            line[x].attr = currentAttr;
        }
    }
    void moveCursorBy(int x, int y) {
        if (x) {
            cursorx += x;
            if (cursorx < 0)
                cursorx = 0;
            if (cursorx > width)
                cursorx = width;
        } else if (y) {
            int screenTop = screenTopLine;
            cursory += y;
            if (cursory < screenTop)
                cursory = screenTop;
            else if (cursory >= screenTop + height)
                cursory = screenTop + height - 1;
        }
    }
    void setAttributes(int[] attrs) {
        foreach (attr; attrs) {
            if (attr < 0)
                continue;
            if (attr >= 30 && attr <= 37) {
                currentAttr.textColor = cast(ubyte)(attr - 30);
            } else if (attr >= 40 && attr <= 47) {
                currentAttr.bgColor = cast(ubyte)(attr - 40);
            } else if (attr == 39) { // default foreground
                currentAttr.textColor = defAttr.textColor;
            } else if (attr == 49) { // default background
                currentAttr.bgColor = defAttr.bgColor;
            } else if (attr >= 0 && attr <= 10) {
                switch(attr) {
                    case 0:
                        currentAttr = defAttr;
                        break;
                    case 1:
                    case 2:
                    case 4:
                    case 5:
                    case 7:
                    case 8:
                    default:
                        break;

                }
            }
        }
    }
    void moveCursorTo(int x, int y) {
        int screenTop = screenTopLine;
        if (x < 0 || y < 0) {
            cursorx = 0;
            cursory = screenTop;
            return;
        }
        if (x >= 1 && x <= width + 1 && y >= 1 && y <= height) {
            cursorx = x - 1;
            cursory = screenTop + y - 1;
        }
    }
    void layout(FontRef font, Rect rc) {
        this.rc = rc;
        this.font = font;
        this.charw = font.charWidth('0');
        this.charh = font.height;
        int w = rc.width / charw;
        int h = rc.height / charh;
        setViewSize(w, h);
    }
    void setViewSize(int w, int h) {
        if (h < 2)
            h = 2;
        if (w < 16)
            w = 16;
        width = w;
        height = h;
    }
    void draw(DrawBuf buf) {
        Rect lineRect = rc;
        dchar[] text;
        text.length = 1;
        text[0] = ' ';
        int screenTopLine = cast(int)lines.length - height;
        if (screenTopLine < 0)
            screenTopLine = 0;
        for (uint i = 0; i < height && i + topLine < lines.length; i++) {
            lineRect.bottom = lineRect.top + charh;
            TerminalLine * p = &lines[i + topLine];
            // draw line in rect
            for (int x = 0; x < width; x++) {
                bool isCursorPos = x == cursorx && i + topLine == cursory;
                TerminalChar ch = x < p.line.length ? p.line[x] : TerminalChar(defAttr, ' ');
                uint bgcolor = attrToColor(ch.attr.bgColor);
                uint textcolor = attrToColor(ch.attr.textColor);
                if (isCursorPos && focused) {
                    // invert
                    uint tmp = bgcolor;
                    bgcolor = textcolor;
                    textcolor = tmp;
                }
                Rect charrc = lineRect;
                charrc.left = lineRect.left + x * charw;
                charrc.right = charrc.left + charw;
                charrc.bottom = charrc.top + charh;
                buf.fillRect(charrc, bgcolor);
                if (isSelected(i + topLine, x))
                    buf.fillRect(charrc, selectionColor);
                if (isCursorPos) {
                    buf.drawFrame(charrc, focused ? (textcolor | 0xC0000000) : (textcolor | 0x80000000), Rect(1,1,1,1));
                }
                if (ch.ch >= ' ') {
                    text[0] = ch.ch;
                    font.drawText(buf, charrc.left, charrc.top, text, textcolor);
                }
            }
            lineRect.top = lineRect.bottom;
        }
    }

    void clearExtraLines(ref int yy) {
        int y = cast(int)lines.length;
        if (y >= maxBufferLines) {
            int delta = y - maxBufferLines;
            for (uint i = 0; i + delta < maxBufferLines && i + delta < lines.length; i++) {
                lines[i] = lines[i + delta];
            }
            lines.length = lines.length - delta;
            if (hasSelection) {
                // the selection stays on its text; cut where its lines were dropped
                selectionAnchor.line -= delta;
                selectionEnd.line -= delta;
                if (selectionAnchor.line < 0 && selectionEnd.line < 0)
                    hasSelection = false;
                if (selectionAnchor.line < 0)
                    selectionAnchor = TerminalPos(0, 0);
                if (selectionEnd.line < 0)
                    selectionEnd = TerminalPos(0, 0);
            }
            yy -= delta;
            topLine -= delta;
            if (topLine < 0)
                topLine = 0;
        }
    }

    TerminalLine * getLine(ref int yy) {
        if (yy < 0)
            yy = 0;
        while(yy >= cast(int)lines.length) {
            lines ~= TerminalLine.init;
        }
        clearExtraLines(yy);
        return &lines[yy];
    }
    void putCharAt(dchar ch, ref int x, ref int y) {
        if (x < 0)
            x = 0;
        TerminalLine * line = getLine(y);
        if (x >= width) {
            line.markLineOverflow();
            y++;
            line = getLine(y);
            x = 0;
        }
        line.putCharAt(ch, x, currentAttr);
        ensureCursorIsVisible();
    }
    int tabSize = 8;
    // supports printed characters and \r \n \t
    void putChar(dchar ch) {
        if (ch == '\a') {
            // bell
            return;
        }
        if (ch == '\b') {
            // backspace
            if (cursorx > 0) {
                cursorx--;
                putCharAt(' ', cursorx, cursory);
                ensureCursorIsVisible();
            }
            return;
        }
        if (ch == '\r') {
            cursorx = 0;
            ensureCursorIsVisible();
            return;
        }
        if (ch == '\n' || ch == '\f' || ch == '\v') {
            TerminalLine * line = getLine(cursory);
            line.markLineEol();
            cursory++;
            line = getLine(cursory);
            cursorx = 0;
            ensureCursorIsVisible();
            return;
        }
        if (ch == '\t') {
            int newx = (cursorx + tabSize) / tabSize * tabSize;
            if (newx > width) {
                TerminalLine * line = getLine(cursory);
                line.markLineEol();
                cursory++;
                line = getLine(cursory);
                cursorx = 0;
            } else {
                for (int x = cursorx; x < newx; x++) {
                    putCharAt(' ', cursorx, cursory);
                    cursorx++;
                }
            }
            ensureCursorIsVisible();
            return;
        }
        putCharAt(ch, cursorx, cursory);
        cursorx++;
        ensureCursorIsVisible();
    }

    void ensureCursorIsVisible() {
        topLine = cast(int)lines.length - height;
        if (topLine < 0)
            topLine = 0;
        if (cursory < topLine)
            cursory = topLine;
    }

    /// selection start and end in text order (end exclusive)
    void orderedSelection(out TerminalPos start, out TerminalPos end) const {
        start = selectionAnchor < selectionEnd ? selectionAnchor : selectionEnd;
        end = selectionAnchor < selectionEnd ? selectionEnd : selectionAnchor;
    }

    /// true if the cell at column x of line lineIndex is selected
    bool isSelected(int lineIndex, int x) const {
        if (!hasSelection)
            return false;
        TerminalPos start, end;
        orderedSelection(start, end);
        TerminalPos cell = TerminalPos(lineIndex, x);
        return start <= cell && cell < end;
    }

    void setSelection(TerminalPos anchor, TerminalPos end) {
        hasSelection = true;
        selectionAnchor = anchor;
        selectionEnd = end;
    }

    /// selected text: trailing spaces of lines removed; lines wrapped at the terminal width are joined without
    /// a line break
    @property dstring selectedText() const {
        if (!hasSelection)
            return null;
        TerminalPos start, end;
        orderedSelection(start, end);
        dchar[] res;
        for (int l = start.line < 0 ? 0 : start.line; l <= end.line && l < cast(int)lines.length; l++) {
            const(TerminalChar)[] chars = lines[l].line;
            int from = l == start.line ? start.col : 0;
            int to = l == end.line ? end.col : int.max;
            dchar[] text;
            for (int x = from; x < to && x < cast(int)chars.length; x++)
                text ~= chars[x].ch >= ' ' ? chars[x].ch : ' ';
            bool wrapped = lines[l].overflowFlag && l < end.line;
            if (!wrapped) {
                while (text.length && text[$ - 1] == ' ')
                    text.length = text.length - 1;
            }
            res ~= text;
            if (l < end.line && !wrapped)
                res ~= '\n';
        }
        return res.idup;
    }

    /// line index for a y coordinate (may be outside the buffer)
    private int lineAtY(int y) const {
        int dy = y - rc.top;
        int row = dy >= 0 ? dy / charh : -1 - (-dy - 1) / charh;
        return topLine + row;
    }

    /// nearest cell boundary to a point, inside the buffer
    TerminalPos posAt(int x, int y) const {
        if (!lines.length || charw <= 0 || charh <= 0)
            return TerminalPos(0, 0);
        int line = lineAtY(y);
        if (line < 0)
            return TerminalPos(0, 0);
        if (line >= cast(int)lines.length)
            return TerminalPos(cast(int)lines.length - 1, width);
        int col = (x - rc.left + charw / 2) / charw;
        if (x < rc.left || col < 0)
            col = 0;
        if (col > width)
            col = width;
        return TerminalPos(line, col);
    }

    /// the word under a point (or the single character there, if it isn't a word character): start and end
    TerminalPos[2] wordAt(int x, int y) const {
        TerminalPos p = posAt(x, y);
        if (charw > 0 && x >= rc.left)
            p.col = (x - rc.left) / charw; // the cell under the point, not the nearest boundary
        if (p.line >= cast(int)lines.length || p.col >= cast(int)lines[p.line].line.length)
            return [p, p];
        const(TerminalChar)[] chars = lines[p.line].line;
        if (!isTerminalWordChar(chars[p.col].ch))
            return [p, TerminalPos(p.line, p.col + 1)];
        int start = p.col, end = p.col + 1;
        while (start > 0 && isTerminalWordChar(chars[start - 1].ch))
            start--;
        while (end < cast(int)chars.length && isTerminalWordChar(chars[end].ch))
            end++;
        return [TerminalPos(p.line, start), TerminalPos(p.line, end)];
    }

    /// the whole line under a point, with its line break: start and end
    TerminalPos[2] lineAt(int x, int y) const {
        TerminalPos p = posAt(x, y);
        if (p.line + 1 < cast(int)lines.length)
            return [TerminalPos(p.line, 0), TerminalPos(p.line + 1, 0)];
        int len = p.line < cast(int)lines.length ? cast(int)lines[p.line].line.length : 0;
        return [TerminalPos(p.line, 0), TerminalPos(p.line, len)];
    }

    void updateScrollBar(ScrollBar sb) {
        sb.pageSize = height;
        sb.maxValue = cast(int)lines.length;
        sb.position = topLine;
    }

    void scrollTo(int y) {
        if (y + height > lines.length)
            y = cast(int)lines.length - height;
        if (y < 0)
            y = 0;
        topLine = y;
    }

}

/// selection by mouse and selected text (#401)
unittest {
    TerminalContent c;
    c.width = 10;
    c.height = 4;
    c.charw = 10;
    c.charh = 20;
    c.rc = Rect(0, 0, 100, 80);
    void put(dstring s) {
        foreach (ch; s)
            c.putChar(ch);
    }
    put("abc   \nline two\n0123456789ABC\n"d); // the third text line wraps: lines 2 and 3
    alias P = TerminalPos;
    c.setSelection(P(1, 4), P(0, 1)); // either order
    assert(c.selectedText == "bc\nline"d); // trailing spaces of "abc   " removed
    assert(c.isSelected(0, 1) && c.isSelected(0, 9) && c.isSelected(1, 3) && !c.isSelected(1, 4) && !c.isSelected(0, 0));
    c.setSelection(P(2, 5), P(3, 2));
    assert(c.selectedText == "56789AB"d); // wrapped line: no line break
    // mouse positions: nearest cell boundary, clamped to the buffer
    c.topLine = 0; // writing 5 lines into the 4 line view scrolled it
    assert(c.posAt(14, 25) == P(1, 1) && c.posAt(16, 25) == P(1, 2));
    assert(c.posAt(-5, -5) == P(0, 0));
    assert(c.posAt(50, 500) == P(cast(int)c.lines.length - 1, 10));
    // double-click: word (paths and file:line stay one word), triple-click: line with its line break
    c.clear();
    put("x src/app.d:12: error\nnext\n"d);
    c.topLine = 0;
    // wrapped at 10 columns: "x src/app.", "d:12: erro", "r"; a word ends at the end of its screen line
    c.setSelection(c.wordAt(55, 5)[0], c.wordAt(55, 5)[1]);
    assert(c.selectedText == "src/app."d);
    c.setSelection(c.wordAt(15, 25)[0], c.wordAt(15, 25)[1]);
    assert(c.selectedText == "d:12:"d); // ':' keeps file:line together
    TerminalPos[2] w = c.wordAt(5, 5);
    assert(w[0] == P(0, 0) && w[1] == P(0, 1)); // "x"
    w = c.wordAt(15, 5);
    assert(w[0] == P(0, 1) && w[1] == P(0, 2)); // a space: just that cell
    TerminalPos[2] l = c.lineAt(30, 45);
    c.setSelection(l[0], l[1]);
    assert(c.selectedText == "r\n"d); // line 2 is the rest of the wrapped line: "r"
    // old lines dropped from the buffer: the selection stays on its text
    c.clear();
    c.maxBufferLines = 4;
    put("one\ntwo\nthree\n"d);
    c.setSelection(P(1, 0), P(2, 5));
    assert(c.selectedText == "two\nthree"d);
    put("four\n"d); // "one" is dropped
    assert(c.selectedText == "two\nthree"d);
    put("five\n"d); // "two" is dropped: the selection is cut
    assert(c.selectedText == "three"d);
    put("six\n"d); // all selected lines are dropped
    assert(!c.hasSelection);
}

class TerminalWidget : WidgetGroup, OnScrollHandler {
    protected ScrollBar _verticalScrollBar;
    protected TerminalContent _content;
    protected TerminalDevice _device;
    /// called on the UI thread when a debugger runs its program in this terminal (mago-mi, #508)
    void delegate() onDebuggerConsoleOpened;
    this() {
        this(null);
    }
    this(string ID) {
        super(ID);
        styleId = "TERMINAL";
        focusable = true;
        _verticalScrollBar = new ScrollBar("VERTICAL_SCROLLBAR", Orientation.Vertical);
        _verticalScrollBar.minValue = 0;
        _verticalScrollBar.scrollEvent = this;
        addChild(_verticalScrollBar);
        updateColorsFromTheme();
        _device = new TerminalDevice();
        TerminalWidget _this = this;
        if (_device.create()) {
            _device.onBytesRead = delegate (string data) {
                import dlangui.platforms.common.platform;
                Window w = window;
                if (w) {
                    //w.exe
                    w.executeInUiThread(delegate() {
                        if (w.isChild(_this)) {
                            if (onOutput)
                                onOutput(data);
                            write(data);
                            w.update(true);
                        }
                    });
                }
            };
            _device.onDebuggerConsoleOpened = delegate() {
                import dlangui.platforms.common.platform;
                Window w = window;
                if (w) {
                    w.executeInUiThread(delegate() {
                        if (w.isChild(_this) && onDebuggerConsoleOpened)
                            onDebuggerConsoleOpened();
                    });
                }
            };
        }
    }
    /// gets what the program in the terminal prints; called in the UI thread
    void delegate(string data) onOutput;

    ~this() {
        if (_device)
            destroy(_device);
    }

    /// terminal colors follow the UI theme: black on white for light themes, light gray on black for dark ones
    void updateColorsFromTheme() {
        uint bg = style.customColor("edit_background", 0xFFFFFF);
        uint r = (bg >> 16) & 0xFF, g = (bg >> 8) & 0xFF, b = bg & 0xFF;
        bool dark = (r * 299 + g * 587 + b * 114) / 1000 < 128;
        TerminalAttr attr;
        attr.bgColor = dark ? 0 : 15;   // TERMINAL_PALETTE: black / bright white
        attr.textColor = dark ? 7 : 0;  // white (0xC0C0C0) / black
        _content.setDefaultAttr(attr);
        _content.selectionColor = style.customColor("editor_selection_focused", 0xB060A0FF);
        invalidate();
    }

    override void onThemeChanged() {
        super.onThemeChanged();
        updateColorsFromTheme();
    }

    /// returns terminal/tty device (or named pipe for windows) name
    @property string deviceName() { return _device ? _device.deviceName : null; }

    /// restores the mode of the terminal (echo, line editing etc.) before a program starts
    void resetMode() {
        if (_device)
            _device.resetMode();
    }

    void scrollTo(int y) {
        _content.scrollTo(y);
    }

    /// handle scroll event
    bool onScrollEvent(AbstractSlider source, ScrollEvent event) {
        switch(event.action) {
            /// space above indicator pressed
            case ScrollAction.PageUp:
                scrollTo(_content.topLine - (_content.height ? _content.height - 1 : 1));
                break;
            /// space below indicator pressed
            case ScrollAction.PageDown:
                scrollTo(_content.topLine + (_content.height ? _content.height - 1 : 1));
                break;
            /// up/left button pressed
            case ScrollAction.LineUp:
                scrollTo(_content.topLine - 1);
                break;
            /// down/right button pressed
            case ScrollAction.LineDown:
                scrollTo(_content.topLine + 1);
                break;
            /// slider pressed
            case ScrollAction.SliderPressed:
                break;
            /// dragging in progress
            case ScrollAction.SliderMoved:
                scrollTo(event.position);
                break;
            /// dragging finished
            case ScrollAction.SliderReleased:
                break;
            default:
                break;
        }
        return true;
    }

    /// check echo mode
    @property bool echo() { return _echo; }
    /// set echo mode
    @property void echo(bool b) { _echo = b; }

    Signal!TerminalInputHandler onBytesRead;
    protected bool _echo = false;
    bool handleTextInput(dstring str) {
        import std.utf;
        string s8 = toUTF8(str);
        if (_echo)
            write(s8);
        if (_device)
            _device.write(s8);
        if (onBytesRead.assigned) {
            onBytesRead(s8);
        }
        return true;
    }

    /// what dragging with the left button selects: characters, or whole words or lines after a double or triple click
    protected enum SelectionMode { characters, words, lines }
    protected SelectionMode _selectionMode;
    protected bool _mouseSelecting;
    /// the word or line selected by the double or triple click: dragging keeps it selected
    protected TerminalPos[2] _selectionClicked;

    /// selected text (empty if nothing is selected)
    @property dstring selectedText() { return _content.selectedText; }

    /// extend the selection to the mouse position while dragging
    protected void extendSelection(int x, int y) {
        if (_selectionMode == SelectionMode.characters) {
            _content.setSelection(_content.selectionAnchor, _content.posAt(x, y));
            return;
        }
        TerminalPos[2] r = _selectionMode == SelectionMode.words ? _content.wordAt(x, y) : _content.lineAt(x, y);
        TerminalPos start = r[0] < _selectionClicked[0] ? r[0] : _selectionClicked[0];
        TerminalPos end = _selectionClicked[1] < r[1] ? r[1] : _selectionClicked[1];
        _content.setSelection(start, end);
    }

    /// select text by mouse (#401): drag; double-click selects a word, triple-click a line. The selection is copied
    /// to the clipboard (and the X11 primary selection) when the button is released, as in many terminals.
    /// The mouse wheel scrolls the terminal output, 3 lines per wheel step.
    override bool onMouseEvent(MouseEvent event) {
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left) {
            setFocus();
            if (event.tripleClick || event.doubleClick) {
                _selectionMode = event.tripleClick ? SelectionMode.lines : SelectionMode.words;
                _selectionClicked = event.tripleClick ? _content.lineAt(event.x, event.y) : _content.wordAt(event.x, event.y);
                _content.setSelection(_selectionClicked[0], _selectionClicked[1]);
            } else {
                _selectionMode = SelectionMode.characters;
                TerminalPos p = _content.posAt(event.x, event.y);
                _content.setSelection(p, p);
            }
            _mouseSelecting = true;
            invalidate();
            return true;
        }
        // while selecting: moves, also outside the widget (FocusOut must return true to keep getting them), and back in
        if (_mouseSelecting && (event.action == MouseAction.FocusOut || event.action == MouseAction.FocusIn
                || event.action == MouseAction.Move)) {
            // only with the button down: a FocusOut made from a mouse Leave has no position (0, 0) and no buttons
            if ((event.flags & MouseButton.Left) != 0) {
                // dragging above or below the text scrolls it
                if (event.y < _content.rc.top || event.y >= _content.rc.bottom) {
                    scrollTo(_content.topLine + (event.y < _content.rc.top ? -1 : 1));
                    _content.updateScrollBar(_verticalScrollBar);
                }
                extendSelection(event.x, event.y);
                invalidate();
            }
            return true;
        }
        if (event.action == MouseAction.Cancel && _mouseSelecting) {
            _mouseSelecting = false; // the selection stays, not copied
            return true;
        }
        if (event.action == MouseAction.ButtonUp && event.button == MouseButton.Left && _mouseSelecting) {
            _mouseSelecting = false;
            dstring text = _content.selectedText;
            if (text.length) {
                platform.setClipboardText(text);
                platform.setClipboardText(text, true); // X11 primary selection (middle-click paste)
            } else {
                _content.hasSelection = false;
            }
            invalidate();
            return true;
        }
        if (event.action == MouseAction.Wheel && event.wheelDelta != 0) {
            scrollTo(_content.topLine - event.wheelDelta * 3);
            _content.updateScrollBar(_verticalScrollBar);
            invalidate();
            return true;
        }
        return super.onMouseEvent(event);
    }

    /// control character sent for Ctrl+key: Ctrl+A .. Ctrl+Z, Ctrl+[ \ ] (0x01 .. 0x1D), or 0 for other keys (#539)
    static dchar controlCharFor(uint keyCode) {
        if (keyCode >= KeyCode.KEY_A && keyCode <= KeyCode.KEY_Z)
            return cast(dchar)(keyCode - KeyCode.KEY_A + 1);
        switch (keyCode) {
            case KeyCode.KEY_BRACKETOPEN:
                return 0x1B;
            case KeyCode.BACKSLASH:
            case 0xDC: // backslash on Windows with dlangui before 0.32 (VK_OEM_5) (#819)
                return 0x1C;
            case KeyCode.KEY_BRACKETCLOSE:
                return 0x1D;
            default:
                return 0;
        }
    }

    /// keys the terminal leaves to the frame: Alt+Enter (full screen, #326), Ctrl+Alt+PageDown/PageUp (next/previous
    /// tab, #141), and Cmd+Alt with them (dlangui adds a Cmd variant of Ctrl shortcuts on macOS); the terminal doesn't encode these modifiers, the
    /// program got a plain Enter or PageDown/PageUp
    static bool isFrameKey(uint keyCode, uint flags) {
        immutable uint mods = flags & KeyFlag.MainFlags;
        if (keyCode == KeyCode.RETURN)
            return mods == KeyFlag.Alt;
        return (keyCode == KeyCode.PAGEUP || keyCode == KeyCode.PAGEDOWN)
            && (mods == (KeyFlag.Control | KeyFlag.Alt) || mods == (KeyFlag.Menu | KeyFlag.Alt));
    }

    /// whether an action of `w` or of a widget around it, e.g. of the main menu, has this shortcut: without one,
    /// Alt+Enter goes to the program (#326)
    static bool isShortcut(Widget w, uint keyCode, uint flags) {
        for (; w; w = w.parent)
            if (w.findKeyAction(keyCode, flags))
                return true;
        return false;
    }

    /// true for the keys other than characters that `onKeyEvent()` sends to the program, with or without Shift, Ctrl etc.
    static bool isProgramKey(uint keyCode) {
        switch (keyCode) {
            case KeyCode.ESCAPE, KeyCode.RETURN, KeyCode.TAB, KeyCode.BACK, KeyCode.INS, KeyCode.DEL:
            case KeyCode.LEFT, KeyCode.RIGHT, KeyCode.UP, KeyCode.DOWN:
            case KeyCode.HOME, KeyCode.END, KeyCode.PAGEUP, KeyCode.PAGEDOWN:
                return true;
            default:
                return keyCode >= KeyCode.F1 && keyCode <= KeyCode.F12;
        }
    }

    /// keys of the program go there also if a shortcut with two steps starts with them (see `onKeyEvent()`)
    override bool handlesShortcutKey(uint keyCode, uint flags) {
        return isShortcutKeyOfProgram(keyCode, flags);
    }

    static bool isShortcutKeyOfProgram(uint keyCode, uint flags) {
        if (isFrameKey(keyCode, flags))
            return false;
        return isProgramKey(keyCode)
            || ((flags & KeyFlag.MainFlags) == KeyFlag.Control && controlCharFor(keyCode) != 0);
    }

    override bool onKeyEvent(KeyEvent event) {
        if ((event.action == KeyAction.KeyDown || event.action == KeyAction.KeyUp)
                && isFrameKey(event.keyCode, event.flags)
                && (event.keyCode != KeyCode.RETURN || isShortcut(this, event.keyCode, event.flags)))
            return super.onKeyEvent(event);
        // Ctrl+letter goes to the program as a control character (Ctrl+C interrupts it, Ctrl+D ends its input)
        // instead of reaching the frame's actions (Copy, Undo, ...) (#539)
        if ((event.action == KeyAction.KeyDown || event.action == KeyAction.KeyUp)
                && (event.flags & KeyFlag.MainFlags) == KeyFlag.Control) {
            dchar ch = controlCharFor(event.keyCode);
            if (ch) {
                if (event.action == KeyAction.KeyDown)
                    handleTextInput([ch].idup);
                return true;
            }
        }
        if (event.action == KeyAction.Text) {
            // control characters (Enter, Tab, Backspace, Escape) are sent on KeyDown below; the Win32 backend
            // also reports them as text (WM_CHAR), which would send them twice
            dchar[] text;
            foreach (ch; event.text)
                if (ch >= ' ' && ch != 0x7f)
                    text ~= ch;
            if (text.length)
                handleTextInput(cast(dstring)text);
            return true;
        }
        if (event.action == KeyAction.KeyDown) {
            dstring flagsstr;
            dstring flagsstr2;
            dstring flagsstr3;
            if ((event.flags & KeyFlag.MainFlags) == KeyFlag.Menu) {
                flagsstr = "1;1";
                flagsstr2 = ";1";
                flagsstr3 = "1";
            }
            if ((event.flags & KeyFlag.MainFlags) == KeyFlag.Shift) {
                flagsstr = "1;2";
                flagsstr2 = ";2";
                flagsstr3 = "2";
            }
            if ((event.flags & KeyFlag.MainFlags) == KeyFlag.Alt) {
                flagsstr = "1;3";
                flagsstr2 = ";3";
                flagsstr3 = "3";
            }
            if ((event.flags & KeyFlag.MainFlags) == KeyFlag.Control) {
                flagsstr = "1;5";
                flagsstr2 = ";5";
                flagsstr3 = ";5";
            }
            switch (event.keyCode) {
                case KeyCode.ESCAPE:
                    return handleTextInput("\x1b");
                case KeyCode.RETURN:
                    // CR, as terminals send: a pty turns it into LF (ICRNL), a Windows pseudo console needs it (#507)
                    return handleTextInput("\r");
                case KeyCode.TAB:
                    return handleTextInput("\t");
                case KeyCode.BACK:
                    return handleTextInput("\x7f"); // DEL: the default erase character
                case KeyCode.F1:
                    return handleTextInput("\x1bO" ~ flagsstr3 ~ "P");
                case KeyCode.F2:
                    return handleTextInput("\x1bO" ~ flagsstr3 ~ "Q");
                case KeyCode.F3:
                    return handleTextInput("\x1bO" ~ flagsstr3 ~ "R");
                case KeyCode.F4:
                    return handleTextInput("\x1bO" ~ flagsstr3 ~ "S");
                case KeyCode.F5:
                    return handleTextInput("\x1b[15" ~ flagsstr2 ~ "~");
                case KeyCode.F6:
                    return handleTextInput("\x1b[17" ~ flagsstr2 ~ "~");
                case KeyCode.F7:
                    return handleTextInput("\x1b[18" ~ flagsstr2 ~ "~");
                case KeyCode.F8:
                    return handleTextInput("\x1b[19" ~ flagsstr2 ~ "~");
                case KeyCode.F9:
                    return handleTextInput("\x1b[20" ~ flagsstr2 ~ "~");
                case KeyCode.F10:
                    return handleTextInput("\x1b[21" ~ flagsstr2 ~ "~");
                case KeyCode.F11:
                    return handleTextInput("\x1b[23" ~ flagsstr2 ~ "~");
                case KeyCode.F12:
                    return handleTextInput("\x1b[24" ~ flagsstr2 ~ "~");
                case KeyCode.LEFT:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "D");
                case KeyCode.RIGHT:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "C");
                case KeyCode.UP:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "A");
                case KeyCode.DOWN:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "B");
                case KeyCode.INS:
                    return handleTextInput("\x1b[2" ~ flagsstr2 ~ "~");
                case KeyCode.DEL:
                    return handleTextInput("\x1b[3" ~ flagsstr2 ~ "~");
                case KeyCode.HOME:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "H");
                case KeyCode.END:
                    return handleTextInput("\x1b[" ~ flagsstr ~ "F");
                case KeyCode.PAGEUP:
                    return handleTextInput("\x1b[5" ~ flagsstr2 ~ "~");
                case KeyCode.PAGEDOWN:
                    return handleTextInput("\x1b[6" ~ flagsstr2 ~ "~");
                default:
                    break;
            }
        }
        if (event.action == KeyAction.KeyUp && isProgramKey(event.keyCode))
            return true;
        return super.onKeyEvent(event);
    }

    /** 
    Measure widget according to desired width and height constraints. (Step 1 of two phase layout). 

    */
    override void measure(int parentWidth, int parentHeight) {
        int w = (parentWidth == SIZE_UNSPECIFIED) ? font.charWidth('0') * 80 : parentWidth;
        int h = (parentHeight == SIZE_UNSPECIFIED) ? font.height * 10 : parentHeight;
        Rect rc = Rect(0, 0, w, h);
        applyMargins(rc);
        applyPadding(rc);
        _verticalScrollBar.measure(rc.width, rc.height);
        rc.right -= _verticalScrollBar.measuredWidth;
        measuredContent(parentWidth, parentHeight, rc.width, rc.height);
    }

    /// Set widget rectangle to specified value and layout widget contents. (Step 2 of two phase layout).
    override void layout(Rect rc) {
        if (visibility == Visibility.Gone) {
            return;
        }
        _pos = rc;
        _needLayout = false;
        applyMargins(rc);
        applyPadding(rc);
        Rect sbrc = rc;
        sbrc.left = sbrc.right - _verticalScrollBar.measuredWidth;
        _verticalScrollBar.layout(sbrc);
        rc.right = sbrc.left;
        _content.layout(font, rc);
        // programs started in the terminal get its size (Windows pseudo console)
        if (_device)
            _device.setSize(_content.width, _content.height);
        if (outputChars.length) {
            // push buffered text
            write(""d);
            _needLayout = false;
        }
    }
    /// Draw widget at its position to buffer
    override void onDraw(DrawBuf buf) {
        if (visibility != Visibility.Visible)
            return;
        Rect rc = _pos;
        applyMargins(rc);
        auto _ = ClipRectSaver(buf, rc, alpha); // keep until the end of the scope
        // whole pane in the terminal's default background, so that the area below the last line matches the text
        buf.fillRect(rc, _content.defaultBackgroundColor);
        applyPadding(rc);
        _verticalScrollBar.onDraw(buf);
        _content.draw(buf);
    }

    private char[] outputBuffer;
    // write utf 8
    void write(string bytes) {
        if (!bytes.length)
            return;
        import std.utf;
        outputBuffer.assumeSafeAppend;
        outputBuffer ~= bytes;
        size_t index = 0;
        dchar[] decoded;
        decoded.assumeSafeAppend;
        dchar ch = 0;
        while (index < outputBuffer.length) {
            size_t oldindex = index;
            try {
                ch = decode(outputBuffer, index);
                decoded ~= ch;
            } catch (UTFException e) {
                if (index + 4 <= outputBuffer.length) {
                    // just append invalid character
                    ch = '?';
                    index++;
                }
            }
            if (oldindex == index)
                break;
        }
        if (index > 0) {
            // move content
            for (size_t i = 0; i + index < outputBuffer.length; i++)
                outputBuffer[i] = outputBuffer[i + index];
            outputBuffer.length = outputBuffer.length - index;
        }
        if (decoded.length)
            write(cast(dstring)decoded);
    }

    static bool parseParam(dchar[] buf, ref int index, ref int value) {
        if (index >= buf.length)
            return false;
        if (buf[index] < '0' || buf[index] > '9')
            return false;
        value = 0;
        while (index < buf.length && buf[index] >= '0' && buf[index] <= '9') {
            value = value * 10 + (buf[index] - '0');
            index++;
        }
        return true;
    }

    void handleInput(dstring chars) {
        import std.utf;
        _device.write(chars.toUTF8);
    }

    void resetTerminal() {
        _content.clear();
        _content.updateScrollBar(_verticalScrollBar);
    }

    private dchar[] outputChars;
    // write utf32
    void write(dstring chars) {
        if (!chars.length && !outputChars.length)
            return;
        outputChars.assumeSafeAppend;
        outputChars ~= chars;
        if (!_content.width)
            return;
        uint i = 0;
        for (; i < outputChars.length; i++) {
            bool unfinished = false;
            dchar ch = outputChars[i];
            dchar ch2 = i + 1 < outputChars.length ? outputChars[i + 1] : 0;
            dchar ch3 = i + 2 < outputChars.length ? outputChars[i + 2] : 0;
            //dchar ch4 = i + 3 < outputChars.length ? outputChars[i + 3] : 0;
            if (ch < ' ') {
                // control character
                if (ch == 27) {
                    if (ch2 == 0)
                        break; // unfinished ESC sequence
                    // ESC sequence
                    if (ch2 == '[') {
                        // ESC [
                        if (!ch3)
                            break; // unfinished
                        int param1 = -1;
                        int param2 = -1;
                        int[] extraParams;
                        int index = i + 2;
                        bool questionMark = false;
                        if (index < outputChars.length && outputChars[index] == '?') {
                            questionMark = true;
                            index++;
                        }
                        parseParam(outputChars, index, param1);
                        if (index < outputChars.length && outputChars[index] == ';') {
                            index++;
                            parseParam(outputChars, index, param2);
                        }
                        while (index < outputChars.length && outputChars[index] == ';') {
                            index++;
                            int n = -1;
                            parseParam(outputChars, index, n);
                            if (n >= 0)
                                extraParams ~= n;
                        }
                        if (index >= outputChars.length)
                            break; // unfinished sequence: not enough chars
                        int param1def1 = param1 >= 1 ? param1 : 1;
                        ch3 = outputChars[index];
                        i = index;
                        if (ch3 == 'm') {
                            // set attributes
                            _content.setAttributes([param1, param2]);
                            if (extraParams.length)
                                _content.setAttributes(extraParams);
                        }
                        // command is parsed completely, ch3 == command type char

                        // ESC[7h and ESC[7l -- enable/disable line wrap
                        if (param1 == '7' && (ch3 == 'h' || ch3 == 'l')) {
                            _content.lineWrap(ch3 == 'h');
                            continue;
                        }
                        if (ch3 == 'H' || ch3 == 'f') {
                            _content.moveCursorTo(param2, param1);
                            continue;
                        }
                        if (ch3 == 'A') { // cursor up
                            _content.moveCursorBy(0, -param1def1);
                            continue;
                        }
                        if (ch3 == 'B') { // cursor down
                            _content.moveCursorBy(0, param1def1);
                            continue;
                        }
                        if (ch3 == 'C') { // cursor forward
                            _content.moveCursorBy(param1def1, 0);
                            continue;
                        }
                        if (ch3 == 'D') { // cursor back
                            _content.moveCursorBy(-param1def1, 0);
                            continue;
                        }
                        if (ch3 == 'K' || ch3 == 'J') {
                            _content.eraseScreen(param1, ch3 == 'K');
                            continue;
                        }
                        if (ch3 == 'G') { // cursor to column
                            _content.moveCursorToColumn(param1def1);
                            continue;
                        }
                        if (ch3 == 'X') { // erase characters
                            _content.eraseChars(param1def1);
                            continue;
                        }
                    } else switch(ch2) {
                    case ']':
                        // OSC (e.g. window title from ConPTY): ESC ] ... BEL or ESC ] ... ESC \ -- ignored
                        {
                            uint j = i + 2;
                            bool found = false;
                            for (; j < outputChars.length; j++) {
                                if (outputChars[j] == 7) {
                                    found = true;
                                    break;
                                }
                                if (outputChars[j] == 27 && j + 1 < outputChars.length && outputChars[j + 1] == '\\') {
                                    j++;
                                    found = true;
                                    break;
                                }
                            }
                            if (!found && j - i < 4096)
                                unfinished = true; // wait for the rest
                            else
                                i = found ? j : j - 1; // an unterminated sequence that long is dropped
                        }
                        break;
                    case 'c':
                        _content.resetTerminal();
                        i++;
                        break;
                    case '=': // Set alternate keypad mode
                    case '>': // Set numeric keypad mode
                    case 'N': // Set single shift 2
                    case 'O': // Set single shift 3
                    case 'H': // Set a tab at the current column
                    case '<': // Enter/exit ANSI mode (VT52)
                        i++;
                        // ignore
                        break;
                    case '(': // default font
                    case ')': // alternate font
                        i++;
                        i++;
                        // ignore
                        break;
                    default:
                        // unsupported
                        break;
                    }
                    if (unfinished)
                        break;
                } else switch(ch) {
                    case '\a': // bell
                    case '\f': // form feed
                    case '\v': // vtab
                    case '\r': // cr
                    case '\n': // lf
                    case '\t': // tab
                    case '\b': // backspace
                        _content.putChar(ch);
                        break;
                    default:
                        break;
                }
            } else {
                _content.putChar(ch);
            }
        }
        if (i > 0) {
            if (i == outputChars.length)
                outputChars.length = 0;
            else {
                for (uint j = 0; j + i < outputChars.length; j++)
                    outputChars[j] = outputChars[j + i];
                outputChars.length = outputChars.length - i;
            }
        }
        _content.updateScrollBar(_verticalScrollBar);
    }

    /// override to handle focus changes
    override protected void handleFocusChange(bool focused, bool receivedFocusFromKeyboard = false) {
        if (focused)
            _content.focused = true;
        else {
            _content.focused = false;
        }
        super.handleFocusChange(focused);
    }

}

import core.thread;

interface TerminalInputHandler {
    void onBytesReceived(string data);
}

class TerminalDevice : Thread {
    Signal!TerminalInputHandler onBytesRead;
    /// called on a pipe reader thread when a debugger has opened this terminal's pseudo console pipes (#508)
    void delegate() onDebuggerConsoleOpened;
    version (Windows) {
        import core.sys.windows.windows;
        import ddebug.common.conpty;
        /// the program run currently attached to this terminal: a pseudo console per run (#507), or the pipes of
        /// a pseudo console mago-mi created for the program it debugs (#508)
        private TerminalConsole _session;
        private ConPtyHost _host;
        private short _cols = 80;
        private short _rows = 25;

        /// starts programs in a pseudo console showing in this terminal
        private static class ConPtyHost : PseudoConsoleHost {
            private TerminalDevice _device;
            this(TerminalDevice device) { _device = device; }
            HANDLE startProcess(string[] args, string workingDir, ProgramEnvironment environment, out string error) {
                return _device.startProcess(args, workingDir, environment, error);
            }
            string openDebuggerConsole(out string error) {
                return _device.openDebuggerConsole(error);
            }
        }

        /// replaces the console shown in this terminal, closes the old one; false (and the new one is closed) if
        /// the terminal is closed
        private bool setSession(TerminalConsole session) {
            TerminalConsole old;
            bool accepted;
            synchronized (this) {
                accepted = !closed;
                if (accepted) {
                    old = _session;
                    _session = session;
                }
            }
            if (!accepted)
                session.close();
            if (old)
                old.close();
            return accepted;
        }

        private string openDebuggerConsole(out string error) {
            if (closed) {
                error = "terminal is closed";
                return null;
            }
            PseudoConsolePipes pipes;
            pipes = new PseudoConsolePipes(delegate(string data) {
                if (!closed && onBytesRead.assigned)
                    onBytesRead(data);
            }, delegate() {
                // only now: mago-mi opens the pipes only if its agent supports pseudo consoles; not for pipes that a
                // new run has replaced meanwhile
                bool current;
                synchronized (this)
                    current = _session is pipes;
                if (current && !closed && onDebuggerConsoleOpened)
                    onDebuggerConsoleOpened();
            });
            string spec = pipes.open(_cols, _rows, error);
            if (spec.length == 0)
                return null;
            // the terminal can be closed on the UI thread meanwhile
            if (!setSession(pipes)) {
                error = "terminal is closed";
                return null;
            }
            return spec;
        }

        private HANDLE startProcess(string[] args, string workingDir, ProgramEnvironment environment, out string error) {
            if (closed) {
                error = "terminal is closed";
                return null;
            }
            PseudoConsoleSession session = new PseudoConsoleSession(delegate(string data) {
                if (!closed && onBytesRead.assigned)
                    onBytesRead(data);
            });
            if (!setSession(session)) {
                error = "terminal is closed";
                return null;
            }
            return session.start(args, workingDir, environment, _cols, _rows, error);
        }
    } else {
        int masterfd;
        /// slave side of the pty, kept open by the IDE itself: while it's open, read() on masterfd blocks
        /// instead of failing with EIO after a program that used the terminal has exited (busy loop, #363)
        int slavefd = -1;
        import core.sys.posix.fcntl: open_=open, O_WRONLY;
        import core.sys.posix.unistd: close_=close;
        import core.sys.posix.unistd: write_=write;
        import core.sys.posix.unistd: read_=read;
    }
    @property string deviceName() { return _name; }
    private string _name;

    version (Posix) {
        import core.sys.posix.termios : termios;
        private termios _initialMode; /// echo, line editing etc. of the new terminal
        private bool _hasInitialMode;
    }

    /// Restores echo, line editing etc. before a program starts: the previous one may have changed them and then been
    /// killed, e.g. by Ctrl+C at a password prompt (#821). A new pseudo console on Windows has its own mode.
    void resetMode() {
        version (Posix) {
            import core.sys.posix.termios : tcsetattr, TCSANOW;
            if (_hasInitialMode && slavefd != -1 && tcsetattr(slavefd, TCSANOW, &_initialMode) != 0)
                Log.w("cannot reset the mode of terminal ", _name);
        }
    }
    private bool started;
    private bool closed;
    private bool connected;

    this() {
        super(&threadProc);
    }
    ~this() {
        close();
    }

    /// terminal size in character cells, used for programs started in it
    void setSize(int cols, int rows) {
        version (Windows) {
            if (cols < 1 || rows < 1)
                return;
            if (cols == _cols && rows == _rows)
                return;
            _cols = cast(short)cols;
            _rows = cast(short)rows;
            TerminalConsole session;
            synchronized (this)
                session = _session;
            if (session)
                session.resize(_cols, _rows);
        }
    }

    void threadProc() {
        started = true;
        Log.d("TerminalDevice threadProc() enter");
        version(Windows) {
            // not used: each pseudo console session has its own reader thread
        } else {
            // posix
            import core.time : msecs;
            char[4096] buf;
            while(!closed) {
                auto bytesRead = read_(masterfd, buf.ptr, buf.length);
                if (closed)
                    break;
                if (bytesRead > 0) {
                    if (onBytesRead.assigned)
                        onBytesRead(buf[0 .. bytesRead].dup);
                } else {
                    // EOF or error (e.g. EIO when no process has the slave side open): don't spin
                    Thread.sleep(20.msecs);
                }
            }
        }
        Log.d("TerminalDevice threadProc() exit");
    }

    bool write(string msg) {
        if (!msg.length)
            return true;
        if (closed || !started)
            return false;
        version (Windows) {
            TerminalConsole session;
            synchronized (this)
                session = _session;
            if (!session || !session.running)
                return false;
            session.write(msg);
        } else {
            // linux/posix
            if (masterfd && masterfd != -1) {
                write_(masterfd, msg.ptr, msg.length);
            }
            
        }
        return true;
    }
    void close() {
        if (closed)
            return;
        closed = true;
        if (!started)
            return;
        version (Windows) {
            unregisterPseudoConsoleHost(_name);
            TerminalConsole session;
            synchronized (this) {
                session = _session;
                _session = null;
            }
            if (session)
                session.close();
        } else {
            if (masterfd && masterfd != -1) {
                import std.string;
                int clientfd = open_(_name.toStringz, O_WRONLY);
                write_(clientfd, "1".ptr, 1);
                close_(clientfd);
            }
            join(false);
            if (slavefd != -1) {
                close_(slavefd);
                slavefd = -1;
            }
            if (masterfd && masterfd != -1) {
                close_(masterfd);
                masterfd = 0;
            }
        }
        _name = null;
    }
    bool create() {
        import std.string;
        version (Windows) {
            // ConPTY: Windows 10 1809 or later; without it there is no internal terminal and programs get a console window
            if (!pseudoConsoleAvailable())
                return false;
            import std.uuid;
            _name = CONPTY_DEVICE_PREFIX ~ randomUUID().toString;
            _host = new ConPtyHost(this);
            registerPseudoConsoleHost(_name, _host);
            started = true; // no device thread on Windows
            Log.i("pseudo console terminal created: ", _name);
            return true;
        } else {
            const(char) * s = null;
            {
                import core.sys.posix.fcntl;
                import core.sys.posix.stdio;
                import core.sys.posix.stdlib;
                //import core.sys.posix.unistd;
                masterfd = posix_openpt(O_RDWR | O_NOCTTY | O_SYNC);
                if (masterfd == -1) {
                    Log.e("posix_openpt failed - cannot open terminal");
                    close();
                    return false;
                }
                if (grantpt(masterfd) == -1 || unlockpt(masterfd) == -1) {
                    Log.e("grantpt / unlockpt failed - cannot open terminal");
                    close();
                    return false;
                }
                s = ptsname(masterfd);
                if (!s) {
                    Log.e("ptsname failed - cannot open terminal");
                    close();
                    return false;
                }
                // keep the slave side open ourselves, so that read() on the master blocks between programs
                slavefd = open(s, O_RDWR | O_NOCTTY);
                if (slavefd == -1)
                    Log.w("cannot open pty slave ", fromStringz(s), " - terminal reader will poll");
                import core.sys.posix.termios : tcgetattr;
                _hasInitialMode = slavefd != -1 && tcgetattr(slavefd, &_initialMode) == 0;
            }
            _name = fromStringz(s).dup;
            Log.i("ptty device created: ", _name);
            start();
            return true;
        }
    }
}

version (Posix) {
    /// the terminal's mode is reset for the next program (#821)
    unittest {
        import core.sys.posix.termios : ECHO, ICANON, tcgetattr, tcsetattr, TCSANOW, termios;
        import core.time : msecs;
        auto device = new TerminalDevice;
        scope (exit)
            destroy(device);
        assert(device.create());
        while (!device.started) // close() needs the running thread
            Thread.sleep(1.msecs);
        termios mode;
        assert(tcgetattr(device.slavefd, &mode) == 0);
        assert((mode.c_lflag & (ECHO | ICANON)) == (ECHO | ICANON));
        mode.c_lflag &= ~(ECHO | ICANON);
        assert(tcsetattr(device.slavefd, TCSANOW, &mode) == 0);
        device.resetMode();
        assert(tcgetattr(device.slavefd, &mode) == 0);
        assert((mode.c_lflag & (ECHO | ICANON)) == (ECHO | ICANON));
    }
}

/// Ctrl+key control characters (#539)
unittest {
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_A) == 0x01);
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_C) == 0x03); // interrupt
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_D) == 0x04); // end of input
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_Z) == 0x1A);
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_BRACKETOPEN) == 0x1B);
    assert(TerminalWidget.controlCharFor(0xDC) == 0x1C);
    assert(TerminalWidget.controlCharFor(KeyCode.BACKSLASH) == 0x1C);
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_BRACKETCLOSE) == 0x1D);
    assert(TerminalWidget.controlCharFor(KeyCode.KEY_0) == 0);
    assert(TerminalWidget.controlCharFor(KeyCode.RETURN) == 0);
}

/// the first key of a shortcut with two steps
unittest {
    alias toProgram = TerminalWidget.isShortcutKeyOfProgram;
    assert(toProgram(KeyCode.KEY_K, KeyFlag.Control) && !toProgram(KeyCode.KEY_K, KeyFlag.Control | KeyFlag.Shift));
    assert(!toProgram(KeyCode.KEY_K, KeyFlag.Alt));
    assert(toProgram(KeyCode.F2, 0) && toProgram(KeyCode.F10, KeyFlag.Control) && toProgram(KeyCode.ESCAPE, 0));
    assert(toProgram(KeyCode.PAGEUP, 0) && !toProgram(KeyCode.PAGEUP, KeyFlag.Control | KeyFlag.Alt));
}

/// keys left to the frame (#141)
unittest {
    assert(TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, KeyFlag.Control | KeyFlag.Alt));
    assert(TerminalWidget.isFrameKey(KeyCode.PAGEUP, KeyFlag.Control | KeyFlag.Alt | KeyFlag.LControl));
    assert(!TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, 0));
    assert(!TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, KeyFlag.Control));
    assert(!TerminalWidget.isFrameKey(KeyCode.PAGEUP, KeyFlag.Alt));
    assert(!TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, KeyFlag.Control | KeyFlag.Alt | KeyFlag.Shift));
    assert(!TerminalWidget.isFrameKey(KeyCode.HOME, KeyFlag.Control | KeyFlag.Alt));
    assert(TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, KeyFlag.Menu | KeyFlag.Alt)); // Cmd+Alt on macOS
    assert(!TerminalWidget.isFrameKey(KeyCode.PAGEDOWN, KeyFlag.Menu));
    // full screen (#326)
    assert(TerminalWidget.isFrameKey(KeyCode.RETURN, KeyFlag.Alt | KeyFlag.LAlt));
    assert(!TerminalWidget.isFrameKey(KeyCode.RETURN, 0) && !TerminalWidget.isFrameKey(KeyCode.RETURN, KeyFlag.Shift));
    assert(!TerminalWidget.isFrameKey(KeyCode.RETURN, KeyFlag.Control | KeyFlag.Alt));
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit) {
        if (themeCreated)
            currentTheme = null;
    }
    auto frame = new WidgetGroup();
    scope(exit) destroy(frame);
    Widget inner = frame.addChild(new Widget());
    assert(!TerminalWidget.isShortcut(inner, KeyCode.RETURN, KeyFlag.Alt));
    frame.acceleratorMap.add([new Action(1, "full screen"c, null, KeyCode.RETURN, KeyFlag.Alt)]);
    assert(TerminalWidget.isShortcut(inner, KeyCode.RETURN, KeyFlag.Alt));
    assert(!TerminalWidget.isShortcut(inner, KeyCode.RETURN, 0));
}
