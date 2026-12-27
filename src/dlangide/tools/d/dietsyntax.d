module dlangide.tools.d.dietsyntax;

import dlangide.tools.d.dsyntax;

import dlangui.core.editable;

/// Syntax highlight for Diet templates of vibe.d (`.dt`, #806)
///
/// Follows the parser of diet-ng. D code (after `-`, `=` and `!=`, in `#{}` and `!{}`, values of attributes) is
/// highlighted by the D syntax support.
class DietSyntaxSupport : SimpleDSyntaxSupport {

    this(string filename) {
        super(filename);
    }

    // only while updateHighlight() runs
    private dstring[] _text;
    private TokenPropString[] _marks;

    /// a line whose more indented following lines are not parsed: a comment, or text (`p.`, a filter)
    private enum Block {
        none,
        comment,
        text
    }
    private Block _block;

    /// categorize characters in content by token types
    override void updateHighlight(dstring[] lines, TokenPropString[] props, int changeStartLine, int changeEndLine) {
        _text = lines;
        _marks = props;
        scope (exit) {
            _text = null;
            _marks = null;
        }
        // a change can affect all following lines; the old marks of unchanged lines are still there
        foreach (ref p; props)
            p[] = TOKEN_UNKNOWN;
        _block = Block.none;
        int blockIndent;
        auto p = TextPosition(0, 0);
        while (p.line < cast(int)lines.length) {
            p.pos = 0;
            immutable int end = lineLength(p.line);
            skipSpaces(p, end);
            if (p.pos >= end) {
                p.line++;
                continue;
            }
            immutable int indent = p.pos;
            if (_block != Block.none && indent > blockIndent) {
                if (_block == Block.comment)
                    mark(p, end, TokenCategory.Comment);
                else
                    markText(p, end);
            } else {
                _block = Block.none;
                blockIndent = indent;
                markLine(p); // an attribute list can end in another line
            }
            p.line++;
        }
    }

    private int lineLength(int line) {
        return cast(int)_text[line].length;
    }

    /// the character at `p`, '\n' at the end of its line
    private dchar at(TextPosition p) {
        return p.pos < lineLength(p.line) ? _text[p.line][p.pos] : '\n';
    }

    private bool startsWith(TextPosition p, int end, dstring s) {
        return p.pos + cast(int)s.length <= end && _text[p.line][p.pos .. p.pos + s.length] == s;
    }

    /// marks the characters from `p` to `end` in its line
    private void mark(TextPosition p, int end, TokenCategory category) {
        if (p.pos < end)
            _marks[p.line][p.pos .. end] = category;
    }

    /// marks `length` characters and goes behind them
    private void take(ref TextPosition p, int length, TokenCategory category) {
        mark(p, p.pos + length, category);
        p.pos += length;
    }

    private void skipSpaces(ref TextPosition p, int end) {
        while (p.pos < end && isSpace(at(p)))
            p.pos++;
    }

    private static bool isSpace(dchar ch) {
        return ch == ' ' || ch == '\t';
    }

    /// length of the identifier at `p`; `additional`: characters allowed besides ASCII letters and digits
    private int identLength(TextPosition p, int end, dstring additional) {
        import std.algorithm.searching : canFind;
        import std.ascii : isAlphaNum;
        int n;
        while (p.pos + n < end && (isAlphaNum(_text[p.line][p.pos + n]) || additional.canFind(_text[p.line][p.pos + n])))
            n++;
        return n;
    }

    /// D code from `start` to `end`, maybe in several lines
    private void markCode(TextPosition start, TextPosition end) {
        if (start >= end)
            return;
        dstring[] lines;
        TokenPropString[] props; // slices: the D syntax support writes to _marks
        foreach (i; start.line .. end.line + 1) {
            immutable int from = i == start.line ? start.pos : 0;
            immutable int to = i == end.line ? end.pos : lineLength(i);
            lines ~= _text[i][from .. to];
            props ~= _marks[i][from .. to];
        }
        super.updateHighlight(lines, props, 0, cast(int)lines.length);
    }

    private void markCode(TextPosition start, int end) {
        markCode(start, TextPosition(start.line, end));
    }

    /// a line that isn't inside of a block; `p` goes to its last line
    private void markLine(ref TextPosition p) {
        immutable int end = lineLength(p.line);
        if (startsWith(p, end, "//"d)) {
            mark(p, end, TokenCategory.Comment);
            _block = Block.comment;
            return;
        }
        switch (at(p)) {
            case '-':
                take(p, 1, TokenCategory.Op);
                markCode(p, end);
                break;
            case ':':
                // filters: `:filter1 :filter2 text`
                while (startsWith(p, end, ":"d)) {
                    take(p, 1, TokenCategory.Op);
                    take(p, identLength(p, end, "-_"d), TokenCategory.Keyword);
                    if (startsWith(p, end, " "d))
                        p.pos++;
                }
                markText(p, end);
                _block = Block.text;
                break;
            default:
                markTags(p, TextPosition(cast(int)_text.length - 1, lineLength(cast(int)_text.length - 1)), false);
                break;
        }
    }

    /// what can be in the place of a tag: `| text`, HTML, and the old form of doctype; false if there is none at `p`
    private bool markTextLine(ref TextPosition p, int end) {
        if (startsWith(p, end, "|"d)) {
            take(p, 1, TokenCategory.Op);
            if (startsWith(p, end, "&"d))
                take(p, 1, TokenCategory.Op);
            if (!markAssignment(p, end))
                markText(p, end);
        } else if (startsWith(p, end, "<"d)) {
            markText(p, end);
        } else if (startsWith(p, end, "!!! "d)) {
            take(p, 3, TokenCategory.Keyword);
            mark(p, end, TokenCategory.String);
        } else {
            return false;
        }
        return true;
    }

    /// `= expression` and `!= expression`; false if there is none at `p`
    private bool markAssignment(ref TextPosition p, int end) {
        immutable int length = startsWith(p, end, "!="d) ? 2 : startsWith(p, end, "="d) ? 1 : 0;
        if (!length)
            return false;
        take(p, length, TokenCategory.Op);
        markCode(p, end);
        return true;
    }

    /// a tag with its contents, or several ones: `li: a(href="#") text`; `limit`: end of the template, or of the inline tag
    private void markTags(ref TextPosition p, TextPosition limit, bool inlineTag) {
        int end() { // attributes can move p to another line
            return p.line == limit.line ? limit.pos : lineLength(p.line);
        }
        for (;;) {
            if (markTextLine(p, end))
                return;
            int length = identLength(p, end, ":-_"d);
            if (length && _text[p.line][p.pos + length - 1] == ':')
                length--; // a nested tag follows
            if (!inlineTag && markDirective(p, length, end))
                return;
            take(p, length, TokenCategory.Keyword);
            bool textBlock;
            while (startsWith(p, end, "#"d) || startsWith(p, end, "."d)) {
                immutable next = TextPosition(p.line, p.pos + 1);
                if (at(p) == '.' && (next.pos >= end || isSpace(at(next)))) {
                    textBlock = true;
                    break;
                }
                immutable int n = identLength(next, end, "-_"d);
                if (!n)
                    break;
                take(p, n + 1, TokenCategory.Identifier_Class);
            }
            if (!textBlock) {
                if (startsWith(p, end, "("d))
                    markAttributes(p, limit);
                while (startsWith(p, end, "<"d) || startsWith(p, end, ">"d) || startsWith(p, end, "&"d))
                    take(p, 1, TokenCategory.Op);
            }
            if (startsWith(p, end, "."d) && !inlineTag) {
                take(p, 1, TokenCategory.Op);
                _block = Block.text;
                return; // the rest of the line is ignored
            }
            if (!startsWith(p, end, ":"d))
                break;
            take(p, 1, TokenCategory.Op);
            skipSpaces(p, end);
            if (p.pos >= end)
                return;
        }
        if (markAssignment(p, end))
            return;
        if (p.pos < end && !isSpace(at(p)))
            mark(p, end, TokenCategory.Error); // text must be separated by a space
        else
            markText(p, end);
    }

    /// `doctype html`, `include file`, `extends file`, `block name`; `length`: of the word at `p`
    private bool markDirective(ref TextPosition p, int length, int end) {
        TokenCategory argument;
        switch (_text[p.line][p.pos .. p.pos + length]) {
            case "doctype"d:
            case "include"d:
            case "extends"d:
                argument = TokenCategory.String;
                break;
            case "block"d:
            case "append"d:
            case "prepend"d:
                argument = TokenCategory.Identifier_Class;
                break;
            default:
                return false;
        }
        if (p.pos + length < end && !isSpace(_text[p.line][p.pos + length]))
            return false;
        take(p, length, TokenCategory.Keyword);
        skipSpaces(p, end);
        mark(p, end, argument);
        return true;
    }

    /// text with `#{expression}`, `!{expression}` and `#[tag]`
    private void markText(TextPosition p, int end) {
        while (p.pos < end) {
            if (startsWith(p, end, "\\#"d) || startsWith(p, end, "\\!"d)) {
                p.pos += 2;
            } else if (markInterpolation(p, end)) {
                continue;
            } else if (startsWith(p, end, "#["d)) {
                take(p, 2, TokenCategory.Op);
                immutable int close = closingBracketPos(p, end);
                auto tag = p;
                markTags(tag, TextPosition(p.line, close), true);
                p.pos = close;
                if (close < end)
                    take(p, 1, TokenCategory.Op);
            } else {
                p.pos++;
            }
        }
    }

    /// `#{expression}` and `!{expression}`; false if there is none at `p`
    private bool markInterpolation(ref TextPosition p, int end) {
        if (!startsWith(p, end, "#{"d) && !startsWith(p, end, "!{"d))
            return false;
        take(p, 2, TokenCategory.Op);
        immutable int close = closingBracketPos(p, end);
        markCode(p, close);
        p.pos = close;
        if (close < end)
            take(p, 1, TokenCategory.Op);
        return true;
    }

    /// the bracket that closes the one before `p`, or `end`; as in Diet, brackets in strings count too
    private int closingBracketPos(TextPosition p, int end) {
        immutable dchar open = _text[p.line][p.pos - 1];
        immutable dchar close = pairedBracket(open);
        int level;
        for (; p.pos < end; p.pos++) {
            if (at(p) == open)
                level++;
            else if (at(p) == close && --level < 0)
                return p.pos;
        }
        return end;
    }

    private void next(ref TextPosition p) {
        if (p.pos < lineLength(p.line)) {
            p.pos++;
        } else {
            p.line++;
            p.pos = 0;
        }
    }

    /// goes behind the string whose opening quote is at `p`; false if it isn't closed before `limit`
    private bool skipString(ref TextPosition p, TextPosition limit) {
        immutable dchar quote = at(p);
        next(p);
        while (p < limit) {
            immutable dchar ch = at(p);
            next(p);
            if (ch == quote)
                return true;
            if (ch == '\\' && p < limit)
                next(p);
        }
        p = limit;
        return false;
    }

    /// goes to the end of an expression: a `)` that closes no bracket of it, or a comma if `atComma`; false if there is
    /// none before `limit`
    private bool skipExpression(ref TextPosition p, TextPosition limit, bool atComma) {
        int level;
        while (p < limit) {
            switch (at(p)) {
                case '"':
                case '\'':
                    if (!skipString(p, limit))
                        return false;
                    continue;
                case '(':
                case '[':
                case '{':
                    level++;
                    break;
                case ')':
                    if (!level)
                        return true;
                    level--;
                    break;
                case ']':
                case '}':
                    if (level)
                        level--;
                    break;
                case ',':
                    if (atComma && !level)
                        return true;
                    break;
                default:
                    break;
            }
            next(p);
        }
        return false;
    }

    /// where an attribute list that isn't closed (yet) ends, so that not all following lines are taken for attributes:
    /// before the first line that is not more indented than the line of the tag
    private TextPosition unclosedListEnd(TextPosition p, TextPosition limit) {
        import std.algorithm.searching : countUntil;
        static ptrdiff_t indentOf(dstring s) {
            return s.countUntil!(ch => !isSpace(ch)); // -1: nothing but spaces
        }
        immutable ptrdiff_t indent = indentOf(_text[p.line]);
        int last = p.line;
        foreach (i; p.line + 1 .. limit.line + 1) {
            immutable ptrdiff_t lineIndent = indentOf(_text[i]);
            if (lineIndent < 0)
                continue;
            if (lineIndent <= indent)
                break;
            last = i;
        }
        return last == limit.line ? limit : TextPosition(last, lineLength(last));
    }

    /// `(name=value, name)`, maybe in several lines
    private void markAttributes(ref TextPosition p, TextPosition limit) {
        import std.algorithm.searching : canFind;
        immutable TextPosition open = p;
        take(p, 1, TokenCategory.Op);
        TextPosition close = p;
        immutable bool closed = skipExpression(close, limit, false);
        if (!closed)
            close = unclosedListEnd(open, limit);

        static bool isSeparator(dchar ch) {
            return isSpace(ch) || ch == '\n';
        }
        void skipSeparators() {
            while (p < close && isSeparator(at(p)))
                next(p);
        }
        while (p < close) {
            immutable dchar ch = at(p);
            if (isSeparator(ch)) {
                next(p);
            } else if (ch == ',') {
                take(p, 1, TokenCategory.Op);
            } else if (ch != '=') {
                immutable TextPosition name = p;
                while (p < close && !isSeparator(at(p)) && !",="d.canFind(at(p)))
                    p.pos++;
                mark(name, p.pos, TokenCategory.Identifier_Member);
            } else {
                take(p, 1, TokenCategory.Op);
                skipSeparators();
                immutable TextPosition value = p;
                skipExpression(p, close, true);
                markValue(value, p);
            }
        }
        p = close;
        if (closed)
            take(p, 1, TokenCategory.Op);
    }

    /// the value of an attribute: a string in single or double quotes with `#{}`, or a D expression
    private void markValue(TextPosition start, TextPosition end) {
        if (start >= end)
            return;
        TextPosition p = start;
        bool terminated;
        if (at(p) == '"' || at(p) == '\'') {
            terminated = skipString(p, end);
            immutable TextPosition stringEnd = p;
            while (p < end && (isSpace(at(p)) || at(p) == '\n'))
                next(p);
            if (p < end) { // more than a string: "a" ~ b
                markCode(start, end);
                return;
            }
            end = stringEnd;
        } else {
            markCode(start, end);
            return;
        }
        foreach (i; start.line .. end.line + 1)
            mark(TextPosition(i, i == start.line ? start.pos : 0), i == end.line ? end.pos : lineLength(i),
                    TokenCategory.String);
        if (terminated)
            end.pos--; // the closing quote
        p = start;
        while (p < end) {
            if (at(p) == '\\') {
                next(p);
                next(p);
            } else if (!markInterpolation(p, p.line == end.line ? end.pos : lineLength(p.line))) {
                next(p);
            }
        }
    }

    /// brackets of code and attribute lists only, not those of text
    override TextPosition findPairedBracket(TextPosition p) {
        return tokenCategory(content.tokenProp(p)) == TokenCategory.Op ? super.findPairedBracket(p) : p;
    }

    /// uncommentLine() removes a space behind the comment characters too
    private bool _spaceAfterComment;

    override void toggleLineComment(TextRange range, Object source) {
        _spaceAfterComment = hasSpaceAfterComment(content.fullLinesRange(range));
        super.toggleLineComment(range, source);
    }

    /// true if the comments in `range` have a space that isn't part of the indent: `//- p`. Comments of
    /// toggleLineComment() have none, except for the additional indent of nested lines
    private bool hasSpaceAfterComment(TextRange range) {
        import std.algorithm.comparison : min;
        import std.algorithm.searching : countUntil;
        static ptrdiff_t spaces(dstring s) {
            return s.countUntil!(ch => ch != ' ');
        }
        ptrdiff_t least = ptrdiff_t.max;
        foreach (i; range.start.line .. range.end.pos > 0 ? range.end.line + 1 : range.end.line) {
            dstring s = content.line(i);
            immutable ptrdiff_t start = commentPos(s);
            if (start < 0)
                continue;
            immutable ptrdiff_t n = spaces(s[start + commentLength(s, start) .. $]);
            if (n >= 0)
                least = min(least, n);
        }
        if (least == 0 || least == ptrdiff_t.max)
            return false;
        // as in Diet, the first indented line has the indent of one level
        foreach (s; content.lines) {
            immutable ptrdiff_t indent = s.countUntil!(ch => !isSpace(ch));
            if (indent > 0)
                return s[0] != ' ' || least % indent == 1;
        }
        return true;
    }

    /// position of the comment characters if `s` is a comment, or -1
    private static ptrdiff_t commentPos(dstring s) {
        import std.algorithm.searching : countUntil, startsWith;
        immutable ptrdiff_t p = s.countUntil!(ch => !isSpace(ch));
        return p >= 0 && s[p .. $].startsWith("//"d) ? p : -1;
    }

    private static size_t commentLength(dstring s, size_t pos) {
        return pos + 2 < s.length && s[pos + 2] == '-' ? 3 : 2;
    }

    /// inserts `//-` at `commentX` (`//` comments get into the generated HTML); keeps the indent, which is syntax here
    override protected dstring commentLine(dstring s, int commentX) {
        int x;
        foreach (i, ch; s) {
            immutable int next = ch == '\t' ? (x / content.tabSize + 1) * content.tabSize : x + 1;
            if (next > commentX)
                return s[0 .. i] ~ "//-"d ~ s[i .. $];
            x = next;
        }
        return x == commentX ? s ~ "//-"d : s; // else an empty line between more indented ones
    }

    override protected dstring uncommentLine(dstring s) {
        immutable ptrdiff_t start = commentPos(s);
        if (start < 0)
            return s;
        size_t end = start + commentLength(s, start);
        if (_spaceAfterComment && end < s.length && s[end] == ' ')
            end++;
        return s[0 .. start] ~ s[end .. $];
    }

    /// there are no block comments
    override protected bool isInsideBlockComment(TextPosition pos) {
        return false;
    }
    /// ditto
    override @property bool supportsToggleBlockComment() {
        return false;
    }
    /// ditto
    override bool canToggleBlockComment(TextRange range) {
        return false;
    }
    /// ditto
    override void toggleBlockComment(TextRange range, Object source) {
    }

    /// a new line keeps the indent; `}` ends no block here
    override void applySmartIndent(EditOperation op, Object source) {
        if (!op.isInsertNewLine)
            return;
        if (_opInProgress)
            return;
        // Enter in front of a line's text moves the line down with its own indent: another one would make it a child of
        // another tag
        immutable int line = op.newRange.end.line;
        if (line > 0 && content.measureLine(line - 1).empty && !content.measureLine(line).empty) {
            dstring before = content.line(line - 1); // the part of the indent in front of the caret
            if (before.length) {
                _opInProgress = true;
                scope (exit)
                    _opInProgress = false;
                content.performOperation(new EditOperation(EditAction.Replace,
                        TextRange(TextPosition(line - 1, 0), TextPosition(line, 0)), [""d, before]), source);
            }
            return;
        }
        super.applySmartIndent(op, source);
    }
}

version (unittest) {
    /// the categories of all characters, a letter for each: Keyword, Identifier, cLass or id, Attribute, String, Comment, Op, Number, cHaracter,
    /// Error, `.` for the rest
    private string dietMarks(dstring text) {

        auto content = new EditableContent(true);
        scope (exit)
            destroy(content);
        content.syntaxSupport = new DietSyntaxSupport("test.dt");
        content.text = text;
        return marksOf(content);
    }

    private string marksOf(EditableContent content) {
        string res;
        foreach (i; 0 .. content.length) {
            if (i)
                res ~= '\n';
            foreach (prop; content.lineTokenProps(i)) {
                if (prop == TokenCategory.Identifier_Class || prop == TokenCategory.Identifier_Member) {
                    res ~= prop == TokenCategory.Identifier_Class ? 'L' : 'A';
                    continue;
                }
                switch (tokenCategory(prop)) {
                    case TokenCategory.Keyword: res ~= 'K'; break;
                    case TokenCategory.Identifier: res ~= 'I'; break;
                    case TokenCategory.String: res ~= 'S'; break;
                    case TokenCategory.Comment: res ~= 'C'; break;
                    case TokenCategory.Op: res ~= 'O'; break;
                    case TokenCategory.Integer: res ~= 'N'; break;
                    case TokenCategory.Character: res ~= 'H'; break;
                    case TokenCategory.Error: res ~= 'E'; break;
                    default: res ~= '.'; break;
                }
            }
        }
        return res;
    }

    private void checkMarks(dstring text, string expected, size_t line = __LINE__) {
        import core.exception : AssertError;
        string marks = dietMarks(text);
        if (marks != expected)
            throw new AssertError("marks:\n" ~ marks ~ "\nexpected:\n" ~ expected, __FILE__, line);
    }
}

/// Tags, ids, classes, text, directives (#806)
unittest {
    checkMarks("p"d, "K");
    checkMarks("p Text (a) = b"d, "K.............");
    checkMarks("h1#top.big-one Text"d, "KKLLLLLLLLLLLL.....");
    checkMarks(".box"d, "LLLL");
    checkMarks("  li: a.x: b y"d, "..KKO.KLLO.K..");
    checkMarks("ns:tag x"d, "KKKKKK..");
    checkMarks("li: | a #{b}"d, "KKO.O...OOIO");
    checkMarks("li: <b>#{x}</b>"d, "KKO....OOIO....");
    checkMarks("p #[| a] #[<i>]"d, "K.OOO..O.OO...O");
    checkMarks("p<> x"d, "KOO..");
    checkMarks("h1& key"d, "KKO....");
    checkMarks("p,x"d, "KEE");
    checkMarks("| a #b"d, "O.....");
    checkMarks("<b>#{x}</b>"d, "...OOIO....");
    checkMarks("doctype html"d, "KKKKKKK.SSSS");
    checkMarks("!!! 5"d, "KKKSS");
    checkMarks("include a.b"d, "KKKKKKK.SSS");
    checkMarks("extends layout"d, "KKKKKKK.SSSSSS");
    checkMarks("block body"d, "KKKKK.LLLL");
    checkMarks("include.x"d, "KKKKKKKLL");
    checkMarks(""d, "");
    checkMarks("  "d, "..");
}

/// D code in Diet templates (#806)
unittest {
    checkMarks("- int i = 1;"d, "O.KKK.I.O.NO");
    checkMarks("- if (a)\n  p= a ~ \"x\""d, "O.KK.OIO\n..KO.I.O.SSS");
    checkMarks("p!= a"d, "KOO.I");
    checkMarks("|= a"d, "OO.I");
    checkMarks("p a#{b[1]}c !{d}"d, "K..OOIONOO..OOIO");
    checkMarks("p \\#{b} # !"d, "K..........");
    checkMarks("p \\\\#{b} \\a#{b}"d, "K..........OOIO");
    checkMarks("p #[b.c x] y #[i= z]"d, "K.OOKLL..O...OOKO.IO");
    checkMarks("p #[a(b=\"]\")"d, "K.OOKOAOSO.."); // Diet doesn't look for strings here
    checkMarks("p #{a"d, "K.OOI");
    checkMarks("- s = \"a\nb"d, "O.I.O.SS\nK"); // an unfinished string ends with its line
}

/// Attributes of tags in Diet templates (#806)
unittest {
    checkMarks("a(href=\"x\", b) y"d, "KOAAAAOSSSO.AO..");
    checkMarks("a(b='x', c=d ? 'e' : 1)= f"d, "KOAOSSSO.AOI.O.HHH.O.NOO.I");
    checkMarks("a(b=\"x#{c}y\")"d, "KOAOSSOOIOSSO");
    checkMarks("a(b='x\\'#{c}')"d, "KOAOSSSSOOIOSO");
    checkMarks("a(b=c(1, 2), d)"d, "KOAOIONO.NOO.AO");
    checkMarks("a(b=\")\")."d, "KOAOSSSOO");
    checkMarks("a(b=\"x\" ~ c)"d, "KOAOSSS.O.IO");
    checkMarks("a(\n  b=\"x\",\n  c=\"y\n  z\"\n) t\nb"d, "KO\n..AOSSSO\n..AOSS\nSSSS\nO..\nK");
    checkMarks("li: a(\n  b) t"d, "KKO.KO\n..AO..");
    // not closed yet: the next tags aren't attributes
    checkMarks("a(b=\nb x"d, "KOAO\nK..");
    checkMarks("a(b=\"x\nb x"d, "KOAOSS\nK..");
    checkMarks("a(b=\"x\n  c\n\nb x"d, "KOAOSS\nSSS\n\nK..");
    checkMarks("a("d, "KO");
    checkMarks("a(="d, "KOO");
    checkMarks("a(b=\"#{"d, "KOAOSOO");
    checkMarks("a(b=\"x\\"d, "KOAOSSS");
}

/// Comments, text blocks and filters of Diet templates take the more indented lines (#806)
unittest {
    checkMarks("// a\n  b\n\n    c\nd"d, "CCCC\n..C\n\n....C\nK");
    checkMarks("  //- a\n    b\n  c"d, "..CCCCC\n....C\n..K");
    checkMarks("p.\n  a #{b}\n   - c\np d"d, "KO\n....OOIO\n......\nK..");
    checkMarks("p(a).\n  - c\n- c"d, "KOAOO\n.....\nO.I");
    checkMarks("script. \n\tvar a;\nb"d, "KKKKKKO.\n.......\nK");
    checkMarks(":css a\n  b\nc"d, "OKKK..\n...\nK");
}

/// Marks of a changed Diet template are the same as those of its text set at once: nothing old is left (#806)
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    content.syntaxSupport = new DietSyntaxSupport("test.dt");
    content.text = "p x\n  a(b=1) c\nd"d;
    auto range = TextRange(TextPosition(0, 0), TextPosition(0, 0));
    content.performOperation(new EditOperation(EditAction.Replace, range, ["//"d]), null);
    assert(marksOf(content) == "CCCCC\n..CCCCCCCC\nK", marksOf(content));
    content.performOperation(new EditOperation(EditAction.Replace, TextRange(TextPosition(0, 0), TextPosition(0, 3)),
            ["p."d]), null);
    assert(content.text == "p. x\n  a(b=1) c\nd"d);
    assert(marksOf(content) == "KO..\n..........\nK", marksOf(content));
}

/// Paired brackets, line comments and the indent of new lines in Diet templates (#806)
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    auto syntax = new DietSyntaxSupport("test.dt");
    content.syntaxSupport = syntax;
    content.text = "a(b=\"(\") (x) #{c}"d;
    TextPosition paired(int pos) {
        return syntax.findPairedBracket(TextPosition(0, pos));
    }
    assert(paired(1).pos == 7 && paired(7).pos == 1);
    assert(paired(9).pos == 9); // text
    assert(paired(14).pos == 16);

    content.text = "ul\n  li a\n    - b\n"d;
    auto range = TextRange(TextPosition(1, 0), TextPosition(3, 0));
    assert(syntax.canToggleLineComment(range) && !syntax.canToggleBlockComment(range));
    syntax.toggleLineComment(range, null);
    assert(content.text == "ul\n  //-li a\n  //-  - b\n"d);
    syntax.toggleLineComment(range, null);
    assert(content.text == "ul\n  li a\n    - b\n"d);
    // the indent is syntax: it is the same after toggling twice
    void checkToggle(dstring text, dstring commented) {
        import std.utf : toUTF8;
        content.text = text;
        auto all = TextRange(TextPosition(0, 0), content.endOfFile());
        syntax.toggleLineComment(all, null);
        assert(content.text == commented, toUTF8(content.text));
        syntax.toggleLineComment(all, null);
        assert(content.text == text, toUTF8(content.text));
    }
    checkToggle("ul\n\tli\n\t\tb"d, "//-ul\n//-\tli\n//-\t\tb"d);
    checkToggle("\tul\n\n\t\tli"d, "\t//-ul\n\n\t//-\tli"d);
    checkToggle("p.\n  a\n   b"d, "//-p.\n//-  a\n//-   b"d);
    checkToggle("  - f()"d, "  //-- f()"d);
    checkToggle(""d, "//-"d);
    // comments written by hand
    void checkUncomment(dstring text, dstring expected, int line) {
        import std.utf : toUTF8;
        content.text = text;
        syntax.toggleLineComment(TextRange(TextPosition(line, 0), content.endOfFile()), null);
        assert(content.text == expected, toUTF8(content.text));
    }
    checkUncomment("ul\n  //- p a"d, "ul\n  p a"d, 1);
    checkUncomment("ul\n  // p a"d, "ul\n  p a"d, 1);
    checkUncomment("ul\n\t//- p a"d, "ul\n\tp a"d, 1);
    checkUncomment("//- ul\n//-   li"d, "ul\n  li"d, 0);
    checkUncomment("ul\n  //-li\n  //-  b"d, "ul\n  //-li\n    b"d, 2); // a nested line alone

    content.text = "ul\n  li a"d;
    auto enter = new EditOperation(EditAction.Replace, TextRange(TextPosition(1, 6), TextPosition(1, 6)), [""d, ""d]);
    auto other = new Object;
    content.performOperation(enter, other);
    syntax.applySmartIndent(enter, other);
    assert(content.text == "ul\n  li a\n  "d);
    // text behind the caret gets the indent, a line moved down keeps its own one
    void checkEnter(dstring text, int line, int pos, dstring expected) {
        import std.utf : toUTF8;
        content.text = text;
        auto op = new EditOperation(EditAction.Replace, TextRange(TextPosition(line, pos), TextPosition(line, pos)),
                [""d, ""d]);
        content.performOperation(op, other);
        syntax.applySmartIndent(op, other);
        assert(content.text == expected, toUTF8(content.text));
    }
    checkEnter("ul\n  li a b"d, 1, 6, "ul\n  li a\n  b"d);
    checkEnter("ul\n    a\nli"d, 2, 0, "ul\n    a\n\nli"d);
    foreach (pos; 0 .. 3)
        checkEnter("ul\n    a\n  li"d, 2, pos, "ul\n    a\n\n  li"d);
}
