module dlangide.ui.memoryview;

import dlangui.core.config;
import dlangui.core.events;
import dlangui.core.i18n;
import dlangui.core.types;
import dlangui.graphics.drawbuf;
import dlangui.graphics.fonts;
import dlangui.widgets.controls;
import dlangui.widgets.editors;
import dlangui.widgets.layouts;
import dlangui.widgets.scroll;
import dlangui.widgets.srcedit : DEFAULT_SOURCE_EDIT_FONT_FACES;
import dlangui.widgets.widget;
import dlangide.ui.settings;
import ddebug.common.debugger : MemoryBlock;

/// bytes in a row of the Memory tab (#653)
enum MEMORY_ROW_BYTES = 16;
/// the highest address of a first row shown: rows after it would pass the end of the address space
enum ulong MEMORY_MAX_TOP = (ulong.max - 0xFFFF) & ~cast(ulong)(MEMORY_ROW_BYTES - 1);

/// the token of a new memory or address request: unique among all Memory tabs of the session, so an answer for a
/// tab that was closed and opened again isn't taken for one of the new tab's requests (UI thread only)
private ulong nextMemoryToken() {
    static ulong last;
    return ++last;
}

/// a row of memory as read: `readable` has bit i set if byte i could be read
struct MemoryRow {
    ubyte[MEMORY_ROW_BYTES] bytes;
    uint readable;
}

/**
    The hex rows of the Memory tab (#653): the address, 16 bytes in hex and as characters. Rows are read when they
    come into view (`memoryRequested`) and kept until the next stop (`newStop()`), whose rows mark the bytes that
    changed. Bytes that can't be read show as `??`. The cursor is a byte: arrow keys, Page Up/Down, Home/End; the
    mouse wheel scrolls; any address can be scrolled to. Two hex digits typed on a byte write it
    (`memoryWriteRequested`) and move the cursor to the next byte; the rows are read again when all writes are
    answered.
*/
class HexView : Widget {
    /// asks for `length` bytes from `address`, answered with `onMemory()` with the same `token`; false if they
    /// can't be read now (the program isn't paused)
    bool delegate(ulong address, size_t length, ulong token) memoryRequested;
    /// the last error of a read, null after a read with readable bytes; the error of a failed write, kept until the
    /// next write, address or stop
    void delegate(string error) memoryError;
    /// asks to write `bytes` at `address`, answered with `onMemoryWritten()` with the same `token`; false if they
    /// can't be written now
    bool delegate(ulong address, const(ubyte)[] bytes, ulong token) memoryWriteRequested;

    private bool _hasAddress;
    /// the address of the first row shown, a multiple of MEMORY_ROW_BYTES
    private ulong _top;
    private ulong _cursor;
    /// the rows read at this stop, by address
    private MemoryRow[ulong] _rows;
    /// the rows of the previous stop: bytes that differ from them are marked
    private MemoryRow[ulong] _previous;
    /// rows requested and not answered
    private bool[ulong] _pending;
    /// rows shown with the bytes read before a write: read again, shown until their new bytes arrive
    private bool[ulong] _stale;
    /// writes not answered, by token
    private bool[ulong] _writes;
    /// a write succeeded since the rows were last read again after writes
    private bool _written;
    /// the error of the last failed write, shown again after reads with readable bytes
    private string _writeError;
    /// the first digit typed on the cursor's byte, -1 if none
    private int _typedDigit = -1;
    /// new at each stop: answers to older requests (and to another tab's) are dropped
    private ulong _token;
    private int _visibleRows = 1;
    private int _charWidth = 8;
    private int _lineHeight = 16;

    this(string ID) {
        super(ID);
        _token = nextMemoryToken();
        focusable = true;
        static if (BACKEND_GUI) {
            backgroundColor = style.customColor("edit_background");
            padding = Rect(4, 2, 4, 2);
        }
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
        fontSize = settings.editorFontSize.pointsToPixels;
        requestLayout();
    }

    @property bool hasAddress() const { return _hasAddress; }
    @property ulong topAddress() const { return _top; }
    @property ulong cursorAddress() const { return _cursor; }
    @property int visibleRows() const { return _visibleRows; }

    /// shows the memory at `address`: its row first, the cursor on it
    void goTo(ulong address) {
        _hasAddress = true;
        _typedDigit = -1;
        _writeError = null;
        _cursor = address;
        _top = rowAddress(address) > MEMORY_MAX_TOP ? MEMORY_MAX_TOP : rowAddress(address);
        requestMissingRows();
        invalidate();
    }

    /// a new stop: the rows are read again, the current ones are kept to mark the bytes that change
    void newStop() {
        _previous = _rows;
        _rows = null;
        _pending = null;
        _stale = null;
        _typedDigit = -1;
        _writeError = null;
        _token = nextMemoryToken();
        requestMissingRows();
        invalidate();
    }

    /// the program runs again or the panel is shown: rows not read yet are requested (if they can be now)
    void requestMissingRows() {
        if (!_hasAddress || !memoryRequested)
            return;
        // the first and last rows shown that aren't read or requested; the rows between them are read again
        ulong first = 0, last = 0;
        bool any;
        foreach (i; 0 .. _visibleRows + 1) {
            ulong row = _top + cast(ulong)i * MEMORY_ROW_BYTES;
            if ((row in _rows && !(row in _stale)) || row in _pending)
                continue;
            if (!any)
                first = row;
            last = row;
            any = true;
        }
        if (!any)
            return;
        size_t length = cast(size_t)(last - first) + MEMORY_ROW_BYTES;
        if (!memoryRequested(first, length, _token))
            return;
        for (ulong row = first; row <= last; row += MEMORY_ROW_BYTES)
            _pending[row] = true;
    }

    /// the memory requested with `memoryRequested`: bytes outside the blocks can't be read
    void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {
        if (token != _token)
            return; // requested before the last stop
        ulong end = address + length;
        for (ulong row = rowAddress(address); row < end; row += MEMORY_ROW_BYTES) {
            MemoryRow r;
            foreach (ref b; blocks) {
                foreach (i; 0 .. MEMORY_ROW_BYTES) {
                    ulong a = row + i;
                    if (a >= b.address && a - b.address < b.bytes.length) {
                        r.bytes[i] = b.bytes[cast(size_t)(a - b.address)];
                        r.readable |= 1u << i;
                    }
                }
            }
            _rows[row] = r;
            _pending.remove(row);
            _stale.remove(row);
        }
        if (memoryError)
            memoryError(blocks.length ? _writeError : error);
        invalidate();
    }

    /**
        Reads the rows again (after a write, or a variable set to a value): the rows shown stay until their new bytes
        arrive, the others are dropped; bytes are still marked against the previous stop.
    */
    void refresh() {
        MemoryRow[ulong] shown;
        _stale = null;
        foreach (i; 0 .. _visibleRows + 1) {
            ulong row = _top + cast(ulong)i * MEMORY_ROW_BYTES;
            if (MemoryRow* r = row in _rows) {
                shown[row] = *r;
                _stale[row] = true;
            }
        }
        _rows = shown;
        _pending = null;
        _token = nextMemoryToken(); // answers to reads before the write are dropped
        requestMissingRows();
        invalidate();
    }

    /// a hex digit typed on the cursor's byte: the second one writes the byte; false if the byte can't be written
    /// (not read, unreadable, a write can't be requested now)
    bool typeDigit(int digit) {
        ubyte old;
        if (!_hasAddress || digit < 0 || digit > 15 || !byteAt(_cursor, old) || !memoryWriteRequested)
            return false;
        if (_typedDigit < 0) {
            _typedDigit = digit;
            invalidate();
            return true;
        }
        ubyte value = cast(ubyte)(_typedDigit << 4 | digit);
        _typedDigit = -1;
        ulong token = nextMemoryToken();
        ubyte[1] bytes = [value];
        if (!memoryWriteRequested(_cursor, bytes[], token)) {
            invalidate();
            return false;
        }
        _writes[token] = true;
        _writeError = null;
        // shown until the row is read again
        ulong row = rowAddress(_cursor);
        _rows[row].bytes[cast(size_t)(_cursor - row)] = value;
        _token = nextMemoryToken(); // a read sent before the write would show the old byte
        _pending = null;
        moveCursor(1); // (stays on the last byte of the address space)
        return true;
    }

    /// the first digit typed on the cursor's byte, -1 if none
    @property int typedDigit() const { return _typedDigit; }

    /**
        The result of a write asked for with `memoryWriteRequested`: an error is shown; when no other write is
        pending, the rows are read again. True if the written memory has changed since this last returned true: all
        writes are answered and at least one succeeded (variables and registers may show other values now).
    */
    bool onMemoryWritten(ulong token, string error) {
        if (!(token in _writes))
            return false;
        _writes.remove(token);
        if (error !is null) {
            _writeError = error;
            if (memoryError)
                memoryError(error);
        } else {
            _written = true;
        }
        if (_writes.length)
            return false;
        refresh();
        bool written = _written;
        _written = false;
        return written;
    }

    /// true if the byte at `address` is read and differs from the previous stop's
    bool isChanged(ulong address) const {
        ulong row = rowAddress(address);
        size_t i = cast(size_t)(address - row);
        const MemoryRow* cur = row in _rows;
        const MemoryRow* prev = row in _previous;
        return cur && prev && (cur.readable & prev.readable & (1u << i)) && cur.bytes[i] != prev.bytes[i];
    }

    /// the byte at `address` if it is read and readable
    bool byteAt(ulong address, out ubyte value) const {
        ulong row = rowAddress(address);
        size_t i = cast(size_t)(address - row);
        const MemoryRow* r = row in _rows;
        if (!r || !(r.readable & (1u << i)))
            return false;
        value = r.bytes[i];
        return true;
    }

    /// true if the row at `row` is read (its bytes may be unreadable)
    bool isRowRead(ulong row) const {
        return (row in _rows) !is null;
    }

    /// moves the cursor by `delta` bytes, within the address space; the rows scroll to keep it shown
    void moveCursor(long delta) {
        if (!_hasAddress)
            return;
        _typedDigit = -1;
        if (delta < 0)
            _cursor = _cursor < cast(ulong)(-delta) ? 0 : _cursor - cast(ulong)(-delta);
        else
            _cursor = _cursor > ulong.max - cast(ulong)delta ? ulong.max : _cursor + cast(ulong)delta;
        ensureCursorShown();
        requestMissingRows();
        invalidate();
    }

    /// scrolls by `rows` rows (negative: to lower addresses); the cursor stays
    void scrollRows(long rows) {
        if (!_hasAddress)
            return;
        ulong n = cast(ulong)(rows < 0 ? -rows : rows);
        // more than the address space: to its start or end
        ulong bytes = n > MEMORY_MAX_TOP / MEMORY_ROW_BYTES ? MEMORY_MAX_TOP : n * MEMORY_ROW_BYTES;
        if (rows < 0)
            _top = _top < bytes ? 0 : _top - bytes;
        else
            _top = _top > MEMORY_MAX_TOP - bytes ? MEMORY_MAX_TOP : _top + bytes;
        requestMissingRows();
        invalidate();
    }

    private void ensureCursorShown() {
        ulong row = rowAddress(_cursor);
        ulong shown = cast(ulong)(_visibleRows - 1) * MEMORY_ROW_BYTES;
        if (row < _top)
            _top = row;
        else if (row - _top > shown)
            _top = row - shown;
        if (_top > MEMORY_MAX_TOP)
            _top = MEMORY_MAX_TOP;
    }

    override bool onKeyEvent(KeyEvent event) {
        // with Ctrl or Alt the keys are shortcuts: Ctrl+Alt+PageDown/PageUp (next/previous tab, #141), Alt+Left/Right
        if (event.action == KeyAction.KeyDown && _hasAddress && !(event.flags & (KeyFlag.Control | KeyFlag.Alt))) {
            long page = cast(long)(_visibleRows > 1 ? _visibleRows - 1 : 1) * MEMORY_ROW_BYTES;
            long inRow = cast(long)(_cursor % MEMORY_ROW_BYTES);
            switch (event.keyCode) {
                case KeyCode.LEFT: moveCursor(-1); return true;
                case KeyCode.RIGHT: moveCursor(1); return true;
                case KeyCode.UP: moveCursor(-MEMORY_ROW_BYTES); return true;
                case KeyCode.DOWN: moveCursor(MEMORY_ROW_BYTES); return true;
                case KeyCode.PAGEUP: moveCursor(-page); return true;
                case KeyCode.PAGEDOWN: moveCursor(page); return true;
                case KeyCode.HOME: moveCursor(-inRow); return true;
                case KeyCode.END: moveCursor(MEMORY_ROW_BYTES - 1 - inRow); return true;
                case KeyCode.ESCAPE:
                    if (_typedDigit < 0)
                        break;
                    _typedDigit = -1;
                    invalidate();
                    return true;
                default:
                    break;
            }
        }
        if (event.action == KeyAction.Text && _hasAddress && event.text.length == 1
                && !(event.flags & (KeyFlag.Control | KeyFlag.Alt))) {
            int digit = hexDigitValue(event.text[0]);
            if (digit >= 0) {
                typeDigit(digit);
                return true;
            }
        }
        return super.onKeyEvent(event);
    }

    override bool onMouseEvent(MouseEvent event) {
        if (event.action == MouseAction.Wheel) {
            scrollRows(event.wheelDelta > 0 ? -3 : 3);
            return true;
        }
        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left) {
            setFocus();
            Rect rc = _pos;
            applyMargins(rc);
            applyPadding(rc);
            int row = (event.y - rc.top) / _lineHeight;
            int b = byteAtColumn((event.x - rc.left) / _charWidth);
            if (_hasAddress && row >= 0 && b >= 0) {
                _cursor = _top + cast(ulong)row * MEMORY_ROW_BYTES + b; // _top <= MEMORY_MAX_TOP: no overflow
                _typedDigit = -1;
                ensureCursorShown();
                requestMissingRows();
                invalidate();
            }
            return true;
        }
        return super.onMouseEvent(event);
    }

    override void measure(int parentWidth, int parentHeight) {
        FontRef f = font;
        _charWidth = f.charWidth('0');
        if (_charWidth <= 0)
            _charWidth = 8;
        _lineHeight = f.height > 0 ? f.height : 16;
        measuredContent(parentWidth, parentHeight, _charWidth * ROW_COLUMNS, _lineHeight * 4);
    }

    override void layout(Rect rc) {
        super.layout(rc);
        applyMargins(rc);
        applyPadding(rc);
        int rows = rc.height / (_lineHeight > 0 ? _lineHeight : 16);
        if (rows < 1)
            rows = 1;
        if (rows != _visibleRows) {
            _visibleRows = rows;
            requestMissingRows();
        }
    }

    override void onDraw(DrawBuf buf) {
        super.onDraw(buf);
        if (!_hasAddress)
            return;
        Rect rc = _pos;
        applyMargins(rc);
        applyPadding(rc);
        auto _ = ClipRectSaver(buf, rc, alpha);
        FontRef f = font;
        uint textColor = this.textColor;
        uint changedColor = style.customColor("grid_cell_text_color_changed");
        uint cursorColor = style.customColor(focused ? "editor_selection_focused" : "editor_selection_normal");
        foreach (r; 0 .. _visibleRows + 1) {
            ulong row = _top + cast(ulong)r * MEMORY_ROW_BYTES;
            int y = rc.top + r * _lineHeight;
            if (y >= rc.bottom)
                break;
            f.drawText(buf, rc.left, y, rowAddressText(row), textColor);
            bool read = isRowRead(row);
            foreach (i; 0 .. MEMORY_ROW_BYTES) {
                ulong a = row + i;
                if (a == _cursor) {
                    buf.fillRect(Rect(rc.left + hexColumn(i) * _charWidth, y, rc.left + (hexColumn(i) + 2) * _charWidth,
                        y + _lineHeight), cursorColor);
                    buf.fillRect(Rect(rc.left + asciiColumn(i) * _charWidth, y,
                        rc.left + (asciiColumn(i) + 1) * _charWidth, y + _lineHeight), cursorColor);
                }
                if (!read)
                    continue; // not read yet: empty
                ubyte v;
                bool readable = byteAt(a, v);
                uint color = readable && isChanged(a) ? changedColor : textColor;
                dstring hex = readable ? hexByte(v) : "??"d;
                if (a == _cursor && _typedDigit >= 0)
                    hex = [hexByte(cast(ubyte)_typedDigit)[1], '_'];
                f.drawText(buf, rc.left + hexColumn(i) * _charWidth, y, hex, color);
                dchar[1] ch = [readable ? printableChar(v) : '?'];
                f.drawText(buf, rc.left + asciiColumn(i) * _charWidth, y, ch[], color);
            }
        }
    }
}

/// the expression of a variable's address for "Show in memory": `&x`, `&s.a[1]`, `&(*p)`
string addressOfExpression(string expr) {
    foreach (char ch; expr)
        if (!(ch == '_' || ch == '.' || ch == '[' || ch == ']' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z')
                || (ch >= 'A' && ch <= 'Z') || ch >= 0x80))
            return "&(" ~ expr ~ ")";
    return "&" ~ expr;
}

/// the value of a hex digit, -1 for other characters
int hexDigitValue(dchar ch) {
    if (ch >= '0' && ch <= '9')
        return ch - '0';
    if (ch >= 'a' && ch <= 'f')
        return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F')
        return ch - 'A' + 10;
    return -1;
}

/// the address of the row of `address`
ulong rowAddress(ulong address) {
    return address & ~cast(ulong)(MEMORY_ROW_BYTES - 1);
}

/// columns of a row: the address (18), two spaces, 16 bytes of 3 (with an extra space after 8), a space, 16
/// characters
enum ROW_HEX_COLUMN = 20;
enum ROW_ASCII_COLUMN = ROW_HEX_COLUMN + MEMORY_ROW_BYTES * 3 + 2;
enum ROW_COLUMNS = ROW_ASCII_COLUMN + MEMORY_ROW_BYTES;

/// the column of byte `i` of a row in hex
int hexColumn(size_t i) {
    return ROW_HEX_COLUMN + cast(int)i * 3 + (i >= MEMORY_ROW_BYTES / 2 ? 1 : 0);
}

/// the column of byte `i` of a row as a character
int asciiColumn(size_t i) {
    return ROW_ASCII_COLUMN + cast(int)i;
}

/// the byte of a row at a column, in hex or as a character; -1 for the address and the spaces
int byteAtColumn(int column) {
    foreach (i; 0 .. MEMORY_ROW_BYTES)
        if ((column >= hexColumn(i) && column < hexColumn(i) + 2) || column == asciiColumn(i))
            return cast(int)i;
    return -1;
}

/// `0x00007fffffffdb20`
dstring rowAddressText(ulong row) {
    import std.format : format;
    import std.utf : toUTF32;
    return format("0x%016x", row).toUTF32;
}

/// two hex digits
dstring hexByte(ubyte v) {
    static immutable dstring digits = "0123456789abcdef"d;
    return [digits[v >> 4], digits[v & 15]].idup;
}

/// the byte as a character: printable ASCII, else `.`
dchar printableChar(ubyte v) {
    return v >= 0x20 && v < 0x7f ? cast(dchar)v : '.';
}

/// an address typed as a number: hex with `0x`, or decimal; false for an expression the debugger evaluates
bool parseAddressText(string text, out ulong address) {
    import std.ascii : isDigit, isHexDigit;
    import std.conv : to, ConvException;
    import std.string : strip;
    string s = text.strip;
    if (s.length > 2 && (s[0 .. 2] == "0x" || s[0 .. 2] == "0X")) {
        string digits = s[2 .. $];
        if (digits.length > 16)
            return false;
        foreach (ch; digits)
            if (!isHexDigit(ch))
                return false;
        address = to!ulong(digits, 16);
        return true;
    }
    if (!s.length || s.length > 19)
        return false;
    foreach (ch; s)
        if (!isDigit(ch))
            return false;
    address = to!ulong(s);
    return true;
}

/// the hex rows with a horizontal scroll bar where the tab is narrower than a row; the rows get the whole height
private class HexScroll : ScrollWidget {
    this(string ID) {
        super(ID, ScrollBarMode.Auto, ScrollBarMode.Invisible);
    }

    override Point fullContentSize() {
        Point sz = super.fullContentSize();
        if (sz.y < _clientRect.height) {
            sz.y = _clientRect.height;
            _fullScrollableArea.bottom = sz.y;
        }
        return sz;
    }
}

/**
    The Memory tab (#653): an address or expression field above the hex rows (`HexView`) and a line for messages
    (an error of the debugger, a hint). A number is shown at once; an expression is evaluated by the debugger in the
    frame shown (`addressRequested`, answered with `onAddress()`).
*/
class MemoryPanel : VerticalLayout {
    /// asks for the address of an expression, answered with `onAddress()` with the same `token`; false if it can't
    /// be evaluated now
    bool delegate(string expression, ulong token) addressRequested;

    private EditLine _addressEdit;
    private TextWidget _message;
    private HexView _hex;
    /// of the last expression asked for: older answers are dropped
    private ulong _addressToken;

    this(string ID) {
        super(ID);
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;
        auto row = new HorizontalLayout();
        row.layoutWidth = FILL_PARENT;
        row.addChild(new TextWidget(null, UIString.fromId("MEMORY_ADDRESS"c)));
        _addressEdit = new EditLine("memoryAddress");
        _addressEdit.layoutWidth = FILL_PARENT;
        _addressEdit.enterKey = delegate(EditWidgetBase editor) {
            import std.utf : toUTF8;
            goToText(toUTF8(_addressEdit.text));
            return true;
        };
        row.addChild(_addressEdit);
        addChild(row);
        _message = new TextWidget("memoryMessage");
        _message.text = UIString.fromId("MSG_MEMORY_ENTER_ADDRESS"c);
        addChild(_message);
        _hex = new HexView("memoryRows");
        _hex.memoryError = delegate(string error) { showError(error); };
        auto scroll = new HexScroll("memoryScroll");
        scroll.layoutWidth = FILL_PARENT;
        scroll.layoutHeight = FILL_PARENT;
        scroll.contentWidget = _hex;
        addChild(scroll);
    }

    @property HexView hexView() { return _hex; }

    void applySettings(IDESettings settings) {
        _hex.applySettings(settings);
    }

    /// moves the focus to the address field
    void focusAddress() {
        _addressEdit.setFocus();
    }

    /// puts `text` into the address field and goes to it ("Show in memory" of a variable)
    void showExpression(string text) {
        import std.utf : toUTF32;
        _addressEdit.text = toUTF32(text);
        goToText(text);
    }

    /// shows a number at once; asks the debugger for the address of an expression
    void goToText(string text) {
        import std.string : strip;
        ulong address;
        if (parseAddressText(text, address)) {
            _addressToken = nextMemoryToken(); // an expression asked for before doesn't move the rows later
            _hex.goTo(address);
            showError(null);
            _hex.setFocus();
        } else if (text.strip.length && addressRequested) {
            _addressToken = nextMemoryToken();
            if (addressRequested(text.strip, _addressToken))
                showError(null);
        }
    }

    /// the address of an expression asked for with `addressRequested`
    void onAddress(ulong token, ulong address, string error) {
        if (token != _addressToken)
            return;
        if (error !is null) {
            showError(error);
            return;
        }
        _hex.goTo(address);
        showError(null);
        _hex.setFocus();
    }

    private void showError(string error) {
        import std.utf : toUTF32;
        if (error !is null)
            _message.text = UIString.fromId("MSG_MEMORY_NOT_AVAILABLE"c).value ~ ": "d ~ toUTF32(error);
        else if (_hex.hasAddress)
            _message.text = ""d;
        else
            _message.text = UIString.fromId("MSG_MEMORY_ENTER_ADDRESS"c);
    }
}

// the rows shown are read once per stop, in one request; answers of an older stop are dropped; changed bytes are
// marked; the cursor and the rows stay within the address space
unittest {
    import std.algorithm : canFind;
    // a theme for the widget (dlangui's useTestTheme is only in its own unittest build); nothing is drawn
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    auto view = new HexView("rows");
    scope (exit) destroy(view);
    string[] requests;
    ulong[] tokens;
    bool paused = true;
    view.memoryRequested = delegate(ulong address, size_t length, ulong token) {
        import std.format : format;
        if (!paused)
            return false;
        // the tokens are numbered from the first: #1, #2...
        if (!tokens.length || tokens[$ - 1] != token)
            tokens ~= token;
        requests ~= format("0x%x %d #%d", address, length, tokens.length);
        return true;
    };
    string lastError = "none";
    view.memoryError = delegate(string error) { lastError = error; };
    view.requestMissingRows();
    assert(!requests.length); // no address yet
    view.layout(Rect(0, 0, 800, 4 + 16 * 4)); // 4 rows of the default line height, with the padding
    assert(view.visibleRows == 4);

    view.goTo(0x1005);
    assert(view.topAddress == 0x1000 && view.cursorAddress == 0x1005);
    assert(requests == ["0x1000 80 #1"]); // the rows shown and the one partly shown
    view.requestMissingRows();
    assert(requests.length == 1); // requested: not again
    view.onMemory(tokens[0], 0x1000, 80, [MemoryBlock(0x1000, [0x41, 0x00]), MemoryBlock(0x1010, [0xff])], null);
    ubyte v;
    assert(view.byteAt(0x1000, v) && v == 0x41 && view.byteAt(0x1001, v) && v == 0);
    assert(!view.byteAt(0x1002, v) && view.isRowRead(0x1040) && !view.isRowRead(0x1050));
    assert(view.byteAt(0x1010, v) && v == 0xff && lastError is null);

    // the next stop: read again; an answer of the previous stop is dropped
    view.newStop();
    assert(requests == ["0x1000 80 #1", "0x1000 80 #2"]);
    view.onMemory(tokens[0], 0x1000, 80, [MemoryBlock(0x1000, [0x42])], null);
    assert(!view.isRowRead(0x1000));
    view.onMemory(tokens[1], 0x1000, 80, [MemoryBlock(0x1000, [0x41, 0x07, 0x09])], null);
    assert(!view.isChanged(0x1000) && view.isChanged(0x1001)); // 0x00 -> 0x07
    assert(!view.isChanged(0x1002) && !view.isChanged(0x1010)); // not readable before; not readable now
    // nothing readable: the error
    view.newStop();
    view.onMemory(tokens[2], 0x1000, 80, null, "Unable to read memory.");
    assert(lastError == "Unable to read memory." && view.isRowRead(0x1000) && !view.byteAt(0x1000, v));

    // while running nothing is requested; the rows are requested when they can be
    paused = false;
    view.newStop();
    view.requestMissingRows();
    assert(requests.length == 3);
    paused = true;
    view.requestMissingRows();
    assert(requests[$ - 1] == "0x1000 80 #4");

    // the cursor: to the start of the address space, then down past the rows shown (they scroll)
    view.moveCursor(-0x2000);
    assert(view.cursorAddress == 0 && view.topAddress == 0 && requests[$ - 1] == "0x0 80 #4");
    view.moveCursor(16 * 10);
    assert(view.cursorAddress == 0xa0 && view.topAddress == 0x70);
    // only the rows not read or requested yet (0x70 to 0xb0 shown: 0x50..0xb0 aren't)
    assert(requests[$ - 1] == "0x70 80 #4");
    view.scrollRows(-100);
    assert(view.topAddress == 0 && view.cursorAddress == 0xa0);
    view.scrollRows(cast(long)(MEMORY_MAX_TOP / MEMORY_ROW_BYTES) - 1);
    assert(view.topAddress == MEMORY_MAX_TOP - MEMORY_ROW_BYTES);
    view.scrollRows(long.max);
    assert(view.topAddress == MEMORY_MAX_TOP);
    view.scrollRows(-long.max);
    assert(view.topAddress == 0);
    view.goTo(ulong.max);
    assert(view.topAddress == MEMORY_MAX_TOP && view.cursorAddress == ulong.max);
    view.moveCursor(1);
    assert(view.cursorAddress == ulong.max);

    // keys
    view.goTo(0x2008);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.RIGHT, 0));
    assert(view.cursorAddress == 0x2009);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.HOME, 0));
    assert(view.cursorAddress == 0x2000);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.END, 0));
    assert(view.cursorAddress == 0x200f);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.UP, 0));
    assert(view.cursorAddress == 0x1fff && view.topAddress == 0x1ff0);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.PAGEDOWN, 0));
    assert(view.cursorAddress == 0x1fff + 3 * 16);
    view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.DOWN, 0));
    assert(view.cursorAddress == 0x1fff + 4 * 16 && view.topAddress == 0x2000);
    // shortcuts with Ctrl or Alt pass: next tab (#141), go to the previous position
    assert(!view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.PAGEDOWN, KeyFlag.Control | KeyFlag.Alt)));
    assert(!view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.LEFT, KeyFlag.Alt)));
    assert(view.cursorAddress == 0x1fff + 4 * 16);

    // a tab opened again: an answer for the closed tab's request isn't taken for one of the new tab's
    auto reopened = new HexView("rows");
    scope (exit) destroy(reopened);
    ulong newToken;
    reopened.memoryRequested = delegate(ulong address, size_t length, ulong token) {
        newToken = token;
        return true;
    };
    reopened.goTo(0x1000);
    assert(newToken != 0 && !tokens.canFind(newToken));
    reopened.onMemory(tokens[0], 0x1000, 32, [MemoryBlock(0x1000, [0x01])], null);
    assert(!reopened.isRowRead(0x1000));
    reopened.onMemory(newToken, 0x1000, 32, [MemoryBlock(0x1000, [0x01])], null);
    assert(reopened.isRowRead(0x1000));
}

// editing (#653): two hex digits write the cursor's byte, shown at once, and move the cursor; the rows are read
// again after the answer (the rows shown stay until then, others when shown again; reads sent before the write are
// dropped); bytes not read or unreadable can't be typed over; Escape, moving the cursor or the next stop drops a
// first digit
unittest {
    import dlangui.widgets.styles : currentTheme, createDefaultTheme;
    bool themeCreated = currentTheme is null;
    if (themeCreated)
        currentTheme = createDefaultTheme();
    scope(exit)
        if (themeCreated)
            currentTheme = null;
    auto view = new HexView("rows");
    scope (exit) destroy(view);
    import std.format : format;
    string[] log;
    ulong readToken, writeToken;
    bool paused = true;
    view.memoryRequested = delegate(ulong address, size_t length, ulong token) {
        if (!paused)
            return false;
        readToken = token;
        log ~= format("read 0x%x %d", address, length);
        return true;
    };
    view.memoryWriteRequested = delegate(ulong address, const(ubyte)[] bytes, ulong token) {
        if (!paused)
            return false;
        writeToken = token;
        log ~= format("write 0x%x %(%02x%)", address, bytes);
        return true;
    };
    string lastError;
    view.memoryError = delegate(string error) { lastError = error; };
    view.layout(Rect(0, 0, 800, 4 + 16 * 2)); // 2 rows
    view.goTo(0x100e);
    assert(log == ["read 0x1000 48"]);
    ulong firstRead = readToken;
    // not read yet: nothing typed
    assert(!view.typeDigit(1) && view.typedDigit == -1);
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x50, 0x51])], null);
    ubyte v;

    // two digits (typed as characters): the byte is written and shown, the cursor moves on
    view.onKeyEvent(new KeyEvent(KeyAction.Text, 0, 0, "a"d));
    assert(view.typedDigit == 10 && log.length == 1 && view.byteAt(0x100e, v) && v == 0x4f);
    view.onKeyEvent(new KeyEvent(KeyAction.Text, 0, 0, "B"d));
    assert(log == ["read 0x1000 48", "write 0x100e ab"] && view.typedDigit == -1);
    assert(view.byteAt(0x100e, v) && v == 0xab && view.cursorAddress == 0x100f);
    ulong firstWrite = writeToken;
    // the next byte while the first write isn't answered; not a digit, with Ctrl: not typed
    assert(!view.onKeyEvent(new KeyEvent(KeyAction.Text, 0, 0, "g"d)) && view.typedDigit == -1);
    view.onKeyEvent(new KeyEvent(KeyAction.Text, 0, KeyFlag.Control, "1"d));
    assert(view.typedDigit == -1);
    view.typeDigit(0);
    view.typeDigit(7);
    assert(log[$ - 1] == "write 0x100f 07" && view.cursorAddress == 0x1010);
    // a read answered after the write was sent is dropped (it has the old byte)
    view.onMemory(firstRead, 0x1000, 48, [MemoryBlock(0x1000, [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x4f])], null);
    assert(view.byteAt(0x100e, v) && v == 0xab);

    // the answers: the rows shown are read again after the last one, and shown until then
    size_t reads = log.length;
    ulong secondWrite = writeToken;
    assert(!view.onMemoryWritten(firstWrite, null) && log.length == reads);
    assert(!view.onMemoryWritten(firstWrite, null) && log.length == reads); // answered: not again
    assert(view.onMemoryWritten(secondWrite, null));
    assert(log.length == reads + 1 && log[$ - 1] == "read 0x1000 48" && lastError is null);
    assert(view.byteAt(0x100e, v) && v == 0xab && view.byteAt(0x1010, v) && v == 0x51);
    assert(!view.onMemoryWritten(secondWrite, null) && log.length == reads + 1);
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0xab, 0x07, 0x51])], null);
    assert(view.byteAt(0x100f, v) && v == 0x07);

    // a failed write: its error, kept after the rows are read again; the byte read again shows the old value
    view.goTo(0x1001);
    view.typeDigit(0xf);
    view.typeDigit(0xf);
    assert(!view.onMemoryWritten(writeToken, "Could not write memory"));
    assert(lastError == "Could not write memory" && log[$ - 1] == "read 0x1000 48");
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42])], null);
    assert(view.byteAt(0x1001, v) && v == 0x42 && lastError == "Could not write memory");
    // one failed, one written: changed; the error stays until the next write
    view.goTo(0x1000);
    view.typeDigit(0xf);
    view.typeDigit(0xf);
    ulong failedWrite = writeToken;
    view.typeDigit(1);
    view.typeDigit(1);
    assert(!view.onMemoryWritten(writeToken, null));
    assert(view.onMemoryWritten(failedWrite, "Could not write memory"));
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42, 0x11])], null);
    assert(lastError == "Could not write memory");
    view.typeDigit(2);
    view.typeDigit(2);
    assert(view.onMemoryWritten(writeToken, null));
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42, 0x11, 0x22])], null);
    assert(lastError is null);
    // a new address or stop drops the error
    view.typeDigit(0xf);
    view.typeDigit(0xf);
    view.onMemoryWritten(writeToken, "Could not write memory");
    view.goTo(0x1001);
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42])], null);
    assert(lastError is null);
    view.typeDigit(0xf);
    view.typeDigit(0xf);
    view.onMemoryWritten(writeToken, "Could not write memory");
    view.newStop();
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41, 0x42])], null);
    assert(lastError is null);

    // a first digit is dropped by Escape, by moving the cursor, by the next stop
    view.goTo(0x1001);
    assert(view.typeDigit(1) && view.typedDigit == 1);
    assert(view.onKeyEvent(new KeyEvent(KeyAction.KeyDown, KeyCode.ESCAPE, 0)) && view.typedDigit == -1);
    view.typeDigit(1);
    view.moveCursor(-1);
    assert(view.typedDigit == -1);
    view.typeDigit(1);
    view.newStop();
    assert(view.typedDigit == -1);
    // unreadable: not typed over; not paused: no write, nothing changed
    view.onMemory(readToken, 0x1000, 48, [MemoryBlock(0x1000, [0x41])], null);
    view.goTo(0x1001);
    assert(!view.typeDigit(1));
    view.goTo(0x1000);
    paused = false;
    reads = log.length;
    view.typeDigit(1);
    assert(!view.typeDigit(2) && log.length == reads && view.byteAt(0x1000, v) && v == 0x41);
    assert(view.cursorAddress == 0x1000 && view.typedDigit == -1);

    // after a write's answer: rows requested before it are requested again, rows not shown are read again when
    // shown, rows read again aren't requested once more
    paused = true;
    view.typeDigit(1);
    view.typeDigit(2);
    assert(log[$ - 1] == "write 0x1000 12");
    ulong lastWrite = writeToken;
    view.scrollRows(2);
    assert(log[$ - 1] == "read 0x1030 32"); // not answered
    view.onMemoryWritten(lastWrite, null);
    assert(log[$ - 1] == "read 0x1020 48");
    view.onMemory(readToken, 0x1020, 48, [MemoryBlock(0x1020, [1])], null);
    reads = log.length;
    view.requestMissingRows();
    assert(log.length == reads);
    view.scrollRows(-2);
    assert(log.length == reads + 1 && log[$ - 1] == "read 0x1000 32");
}

unittest {
    assert(hexColumn(0) == 20 && hexColumn(7) == 41 && hexColumn(8) == 45 && hexColumn(15) == 66);
    assert(asciiColumn(0) == 70 && asciiColumn(15) == 85 && ROW_COLUMNS == 86);
    assert(byteAtColumn(20) == 0 && byteAtColumn(21) == 0 && byteAtColumn(22) == -1 && byteAtColumn(44) == -1);
    assert(byteAtColumn(45) == 8 && byteAtColumn(67) == 15 && byteAtColumn(70) == 0 && byteAtColumn(85) == 15);
    assert(byteAtColumn(0) == -1 && byteAtColumn(69) == -1 && byteAtColumn(86) == -1);
    assert(rowAddressText(0x7fffffffdb20) == "0x00007fffffffdb20"d && hexByte(0x0a) == "0a"d && hexByte(0xff) == "ff"d);
    assert(printableChar('A') == 'A' && printableChar(0x1f) == '.' && printableChar(0x7f) == '.');
    assert(rowAddress(0x1234) == 0x1230);
    assert(hexDigitValue('0') == 0 && hexDigitValue('9') == 9 && hexDigitValue('a') == 10 && hexDigitValue('F') == 15);
    assert(hexDigitValue('g') == -1 && hexDigitValue('/') == -1 && hexDigitValue(':') == -1 && hexDigitValue('`') == -1);
    assert(hexDigitValue('@') == -1 && hexDigitValue('G') == -1);
    assert(addressOfExpression("x") == "&x" && addressOfExpression("s.a[1]") == "&s.a[1]");
    assert(addressOfExpression("*p") == "&(*p)" && addressOfExpression("(cast(int*)q)[0]") == "&((cast(int*)q)[0])");

    ulong a;
    assert(parseAddressText("0x1F", a) && a == 31 && parseAddressText(" 0X10 ", a) && a == 16);
    assert(parseAddressText("42", a) && a == 42 && parseAddressText("0xffffffffffffffff", a) && a == ulong.max);
    assert(!parseAddressText("&x", a) && !parseAddressText("0x", a) && !parseAddressText("p + 1", a));
    assert(!parseAddressText("0x12345678901234567", a) && !parseAddressText("", a) && !parseAddressText("0xg", a));
}
