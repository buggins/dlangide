/**
    Automatic closing brackets of the editor (#271): a typed `(`, `[` or `{` gets its closing bracket; the edits and the
    rules, without the widget (DSourceEdit applies them).
*/
module dlangide.ui.autobrackets;

import dlangui.core.editable;
import dlangui.core.xmlsyntax : XMLSyntaxSupport;
import dlangide.tools.d.dietsyntax : DietSyntaxSupport;
import dlangide.tools.sdlsyntax : SdlSyntaxSupport;
import dlangide.tools.d.dsyntax : SimpleDSyntaxSupport;

/// the closing bracket for `(`, `[` and `{`, or 0
dchar closingBracket(dchar ch) {
    return SimpleDSyntaxSupport.isOpenBracket(ch) ? SimpleDSyntaxSupport.pairedBracket(ch) : 0;
}

private dchar charAt(EditableContent content, TextPosition p) {
    if (p.line < 0 || p.line >= content.length)
        return 0;
    dstring line = content.line(p.line);
    return p.pos >= 0 && p.pos < line.length ? line[p.pos] : 0;
}

/// the position `count` characters after `p` on its line
private TextPosition offset(TextPosition p, int count) {
    return TextPosition(p.line, p.pos + count);
}

/// the pairs of brackets closed automatically that the caret is in: typing the closing bracket moves the caret over it,
/// and Backspace in an empty pair deletes both. Their positions move with the text; a pair the caret left is normal text
struct AutoClosedBrackets {
    private static struct Pair {
        TextPosition open;
        TextPosition close;
    }
    private Pair[] _pairs;

    /// a pair was inserted: the opening bracket is directly before `close`
    void add(TextPosition close) {
        _pairs ~= Pair(close.offset(-1), close);
    }

    /// true if there is an automatic closing bracket at `p`
    bool contains(TextPosition p) const {
        foreach (pair; _pairs)
            if (pair.close == p)
                return true;
        return false;
    }

    /// forgets the pairs that `caret` isn't in
    void caretMoved(TextPosition caret) {
        keepPairs((ref Pair pair) => pair.open < caret && caret <= pair.close);
    }

    /// the text of the range `before` was replaced, and is the range `after` now
    void textChanged(EditAction action, TextRange before, TextRange after) {
        if (action == EditAction.SaveContent || action == EditAction.ConvertLineEndings) // the text stays
            return;
        if (action == EditAction.ReplaceContent) {
            _pairs = null;
            return;
        }
        // false if the bracket at pos was replaced
        bool move(ref TextPosition pos) {
            if (pos < before.start)
                return true;
            if (pos < before.end)
                return false;
            if (pos.line == before.end.line)
                pos.pos += after.end.pos - before.end.pos;
            pos.line += after.end.line - before.end.line;
            return true;
        }
        keepPairs((ref Pair pair) => move(pair.open) && move(pair.close));
    }

    private void keepPairs(scope bool delegate(ref Pair pair) keep) {
        if (!_pairs.length)
            return;
        Pair[] kept;
        foreach (pair; _pairs)
            if (keep(pair))
                kept ~= pair;
        _pairs = kept;
    }
}

/// true if a bracket typed at `p` can be closed there: at the end of the line, or before a space, a closing bracket or
/// a separator; not in front of a word, which the user may want to put in brackets
bool canCloseBefore(EditableContent content, TextPosition p) {
    import std.algorithm : canFind;
    import std.uni : isWhite;
    dchar next = content.charAt(p);
    return next == 0 || isWhite(next) || ")]},;:"d.canFind(next);
}

/// true if `bracket` typed at `p` would be a bracket of the code, not a character of a string, a character literal or a
/// comment, nor of `<![CDATA[` in XML: that ends with `]]>`, and its `]` are text while it is unfinished.
/// `syntax`: a new syntax support for the language of `content` (null: none, the result is false)
bool isCodeBracket(EditableContent content, TextPosition p, dchar bracket, SyntaxSupport syntax) {
    if (!syntax || p.line < 0 || p.line >= content.length || p.pos > content.line(p.line).length)
        return false;
    if (cast(XMLSyntaxSupport)syntax) {
        import std.algorithm : endsWith;
        dstring before = content.line(p.line)[0 .. p.pos];
        if (bracket == '[' && (before.endsWith("<!"d) || before.endsWith("<![CDATA"d)))
            return false;
    }
    if (auto sdl = cast(SdlSyntaxSupport)syntax)
        sdl.textIsCut = true;
    // the text up to the bracket is enough: what follows doesn't change what it is
    dstring[] lines = content.lines[0 .. p.line].dup;
    lines ~= content.line(p.line)[0 .. p.pos] ~ bracket;
    lines ~= ""d;
    auto probe = new EditableContent(true);
    scope (exit)
        destroy(probe);
    probe.text = concatDStrings(lines, "\n"d);
    probe.syntaxSupport = syntax;
    // in an unfinished character literal, '( or '\u00(, the D lexer takes the bracket for an operator; after a finished
    // wrong one, 'abc', it is one
    static bool isInvalid(EditableContent text, TextPosition pos) {
        return pos.pos >= 0 && text.tokenProp(pos) == TokenCategory.Error_InvalidString;
    }
    if (isInvalid(probe, p.offset(-1))) {
        immutable bool finished = probe.charAt(p.offset(-1)) == '\'' && isInvalid(probe, p.offset(-2))
                && probe.charAt(p.offset(-2)) != '\\';
        if (!finished)
            return false;
    }
    return tokenCategory(probe.tokenProp(p)) == TokenCategory.Op;
}

/// CDATA sections in XML (#816)
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    bool opens(dstring text) {
        content.text = text;
        return isCodeBracket(content, content.lineEnd(content.length - 1), '[', new XMLSyntaxSupport());
    }
    assert(!opens("<a><!"d));
    assert(!opens("<a><![CDATA"d));
    assert(opens("<!DOCTYPE a "d));
}

/// raw strings with more than one line in dub.sdl
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    bool opens(dstring text) {
        content.text = text;
        return isCodeBracket(content, content.lineEnd(1), '{', new SdlSyntaxSupport());
    }
    assert(!opens("a `b\nforeach (c; d) \n`"d));
    assert(!opens("a `b\nforeach (c; d) "d));
    assert(opens("a `b`\nconfiguration \"c\" \n"d));
}

/// puts brackets around the text of `range`; `inner` is its place then
EditOperation surroundWithBrackets(EditableContent content, TextRange range, dchar bracket, out TextRange inner) {
    dstring[] text = content.rangeText(range).dup;
    if (!text.length)
        text = [""d];
    text[0] = bracket ~ text[0];
    text[$ - 1] ~= closingBracket(bracket);
    inner.start = range.start.offset(1);
    inner.end = range.end.line == range.start.line ? range.end.offset(1) : range.end;
    return new EditOperation(EditAction.Replace, range, text);
}

/// Enter between `{` and `}`, with nothing or only spaces between them: the brace goes to its own line, and `caret` to an
/// indented line between them; null if `p` isn't between them, or in a Diet template (its code can't span lines, #806)
EditOperation newLineInBraces(EditableContent content, TextPosition p, out TextPosition caret) {
    if (cast(DietSyntaxSupport)content.syntaxSupport)
        return null;
    static bool isSpace(dchar ch) {
        return ch == ' ' || ch == '\t';
    }
    TextPosition start = p;
    while (isSpace(content.charAt(start.offset(-1))))
        start.pos--;
    TextPosition end = p;
    while (isSpace(content.charAt(end)))
        end.pos++;
    if (content.charAt(end) != '}' || content.charAt(start.offset(-1)) != '{'
            || tokenCategory(content.tokenProp(start.offset(-1))) != TokenCategory.Op)
        return null;
    int indent = content.measureLine(p.line).firstNonSpaceX;
    dstring inner = content.fillSpace(content.nextTab(indent));
    caret = TextPosition(p.line + 1, cast(int)inner.length);
    return new EditOperation(EditAction.Replace, TextRange(start, end), [""d, inner, content.fillSpace(indent)]);
}

/// Backspace at `p` between an opening bracket and its automatic closing one: deletes both; null if `p` isn't there
EditOperation deleteEmptyPair(EditableContent content, TextPosition p, ref const AutoClosedBrackets closed) {
    if (p.pos < 1 || !closed.contains(p))
        return null;
    dchar closing = closingBracket(content.charAt(p.offset(-1)));
    if (!closing || content.charAt(p) != closing)
        return null;
    return new EditOperation(EditAction.Replace, TextRange(p.offset(-1), p.offset(1)), [""d]);
}

unittest {
    import dlangui.dml.dmlhighlight : DMLSyntaxSupport;
    import std.utf : toUTF8;
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    bool code(dstring text, SyntaxSupport syntax = new SimpleDSyntaxSupport("a.d")) {
        content.text = text;
        return isCodeBracket(content, content.lineEnd(content.length - 1), '(', syntax);
    }
    assert(closingBracket('(') == ')' && closingBracket('[') == ']' && closingBracket('{') == '}');
    assert(closingBracket(')') == 0 && closingBracket('<') == 0);

    // in code only
    assert(code("foo"d) && code(""d) && code("int a;\nfoo"d));
    assert(code("s = \"abc\""d) && code("/* a */ foo"d) && code("// a\nfoo"d) && code("c = 'x' + f"d));
    assert(!code("s = \"abc"d) && !code("s = `abc\ndef"d) && !code("c = '"d));
    assert(!code("c = '\\x"d) && !code("c = '\\u00"d) && !code("c = '\\"d));
    assert(!code("// a"d) && !code("/* a\n b"d) && !code("/** a\n b"d) && !code("/+ a"d));
    assert(code("mixin(q{ f"d)); // a token string is code
    assert(!code("foo"d, null)); // no syntax highlight
    assert(code("{ a: "d, new DMLSyntaxSupport("a.json")) && !code("{ \"a"d, new DMLSyntaxSupport("a.json")));
    // a closing bracket: after a complete character literal too
    bool closes(dstring text) {
        content.text = text;
        return isCodeBracket(content, content.lineEnd(content.length - 1), ')', new SimpleDSyntaxSupport("a.d"));
    }
    foreach (s; ["f("d, "f('a'"d, "f('\\''"d, "f('\\\\'"d, "f('a', ','"d, "f('\\x41'"d, "f('abc'"d, "f('\\u00e9'"d, "f(\"it's\", 'a'"d, "f(`\\`, 'a'"d, "f(q\"[x]\""d])
        assert(closes(s));
    foreach (s; ["f('"d, "f('\\'"d, "f('a','"d, "f(\"a"d, "f(\"a'b'"d, "f(`a"d, "f(/* a"d, "// 'a'"d, "f(q\"[(a"d])
        assert(!closes(s));
    content.text = "A { b: 'c'"d;
    assert(isCodeBracket(content, content.lineEnd(0), '}', new DMLSyntaxSupport("a.dml")));
    // in Diet templates: attribute lists and D code, not text (#806)
    foreach (s; ["p"d, "p #{a"d, "- foo"d, "p= a"d, "a(b=c"d, "a(\n  b=1,\n  c=d"d])
        assert(code(s, new DietSyntaxSupport("a.dt")), toUTF8(s));
    foreach (s; ["p a "d, "// a"d, "a(b=\""d, "p.\n  a"d])
        assert(!code(s, new DietSyntaxSupport("a.dt")), toUTF8(s));
    content.text = "p #"d;
    assert(isCodeBracket(content, content.lineEnd(0), '{', new DietSyntaxSupport("a.dt")));
    // what follows doesn't matter
    content.text = "f \"text\nint b;\""d;
    assert(isCodeBracket(content, TextPosition(0, 2), '[', new SimpleDSyntaxSupport("a.d")));

    // not in front of a word
    content.text = "a b)"d;
    assert(!canCloseBefore(content, TextPosition(0, 0)) && canCloseBefore(content, TextPosition(0, 1)));
    assert(!canCloseBefore(content, TextPosition(0, 2)) && canCloseBefore(content, TextPosition(0, 3)));
    assert(canCloseBefore(content, TextPosition(0, 4)));
}

unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    AutoClosedBrackets closed;
    void change(TextPosition start, TextPosition end, dstring[] text) {
        auto op = new EditOperation(EditAction.Replace, TextRange(start, end), text);
        content.performOperation(op, null);
        closed.textChanged(op.action, op.range, op.newRange);
    }
    // f(|): the closing bracket moves with the text before it, on its line and by lines
    content.text = "f()"d;
    closed.add(TextPosition(0, 2));
    change(TextPosition(0, 2), TextPosition(0, 2), ["ab"d]);
    assert(closed.contains(TextPosition(0, 4)) && !closed.contains(TextPosition(0, 2)));
    change(TextPosition(0, 5), TextPosition(0, 5), [";"d]); // after it
    assert(closed.contains(TextPosition(0, 4)));
    change(TextPosition(0, 3), TextPosition(0, 3), [""d, "  "d]);
    assert(content.text == "f(a\n  b);"d && closed.contains(TextPosition(1, 3)));
    change(TextPosition(0, 0), TextPosition(0, 0), ["x"d, ""d]);
    assert(closed.contains(TextPosition(2, 3)));
    closed.textChanged(EditAction.SaveContent, TextRange.init, TextRange.init);
    closed.textChanged(EditAction.ConvertLineEndings, TextRange.init, TextRange.init);
    assert(closed.contains(TextPosition(2, 3)));
    // replaced: it is normal text then
    change(TextPosition(2, 2), TextPosition(2, 4), [")"d]);
    assert(content.text == "x\nf(a\n  );"d && !closed.contains(TextPosition(2, 2)) && !closed.contains(TextPosition(2, 3)));
    // the opening bracket replaced
    content.text = "f()"d;
    closed.add(TextPosition(0, 2));
    change(TextPosition(0, 0), TextPosition(0, 2), ["gg"d]);
    assert(!closed.contains(TextPosition(0, 2)));

    // f([|]): kept while the caret is in the pair, up to the closing bracket
    closed.add(TextPosition(0, 2));
    closed.textChanged(EditAction.Replace, TextRange(TextPosition(0, 2), TextPosition(0, 2)),
            TextRange(TextPosition(0, 2), TextPosition(0, 4)));
    closed.add(TextPosition(0, 3));
    closed.caretMoved(TextPosition(0, 3));
    assert(closed.contains(TextPosition(0, 3)) && closed.contains(TextPosition(0, 4)));
    closed.caretMoved(TextPosition(0, 4)); // left the inner one
    assert(!closed.contains(TextPosition(0, 3)) && closed.contains(TextPosition(0, 4)));
    closed.caretMoved(TextPosition(0, 2));
    assert(closed.contains(TextPosition(0, 4)));
    closed.caretMoved(TextPosition(0, 1)); // before the opening bracket
    assert(!closed.contains(TextPosition(0, 4)));
    closed.add(TextPosition(5, 1));
    closed.textChanged(EditAction.ReplaceContent, TextRange.init, TextRange.init);
    assert(!closed.contains(TextPosition(5, 1)));

    // Backspace in an empty pair, only for an automatic closing bracket
    content.text = "f[]"d;
    assert(deleteEmptyPair(content, TextPosition(0, 2), closed) is null);
    closed.add(TextPosition(0, 2));
    assert(deleteEmptyPair(content, TextPosition(0, 1), closed) is null);
    content.performOperation(deleteEmptyPair(content, TextPosition(0, 2), closed), null);
    assert(content.text == "f"d);
    content.undo(null);
    assert(content.text == "f[]"d);

    // brackets around a selection
    TextRange inner;
    content.text = "x = a + b;"d;
    content.performOperation(surroundWithBrackets(content, TextRange(TextPosition(0, 4), TextPosition(0, 9)), '(', inner), null);
    assert(content.text == "x = (a + b);"d && content.rangeText(inner) == ["a + b"d]);
    content.text = "ab\ncd"d;
    content.performOperation(surroundWithBrackets(content, TextRange(TextPosition(0, 1), TextPosition(1, 1)), '{', inner), null);
    assert(content.text == "a{b\nc}d"d && content.rangeText(inner) == ["b"d, "c"d]);
}

// Enter between braces
unittest {
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    content.syntaxSupport = new SimpleDSyntaxSupport("a.d");
    content.tabSize = 4;
    content.useSpacesForTabs = true;
    TextPosition caret;
    content.text = "    if (a) {}\nb();"d;
    assert(newLineInBraces(content, TextPosition(0, 11), caret) is null);
    assert(newLineInBraces(content, TextPosition(0, 13), caret) is null);
    content.performOperation(newLineInBraces(content, TextPosition(0, 12), caret), null);
    assert(content.text == "    if (a) {\n        \n    }\nb();"d && caret.line == 1 && caret.pos == 8);
    content.undo(null); // one step
    assert(content.text == "    if (a) {}\nb();"d);
    // spaces between them
    foreach (pos; 6 .. 9) {
        content.text = "  f({  });"d;
        content.performOperation(newLineInBraces(content, TextPosition(0, pos - 1), caret), null);
        assert(content.text == "  f({\n    \n  });"d && caret.line == 1 && caret.pos == 4);
    }
    content.text = "void f() {}"d; // the last character of the file
    content.performOperation(newLineInBraces(content, TextPosition(0, 10), caret), null);
    assert(content.text == "void f() {\n    \n}"d);
    content.text = "{ a }"d;
    assert(newLineInBraces(content, TextPosition(0, 2), caret) is null);
    // not in a string or a comment
    content.text = "s = \"{}\"; // {}"d;
    assert(newLineInBraces(content, TextPosition(0, 6), caret) is null);
    assert(newLineInBraces(content, TextPosition(0, 14), caret) is null);
    // not in Diet templates (#806)
    content.text = "- a {}"d;
    content.syntaxSupport = new DietSyntaxSupport("a.dt");
    assert(newLineInBraces(content, TextPosition(0, 5), caret) is null);
    content.syntaxSupport = new SimpleDSyntaxSupport("a.d");
    assert(newLineInBraces(content, TextPosition(0, 5), caret) !is null);
}
