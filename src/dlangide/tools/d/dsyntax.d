module dlangide.tools.d.dsyntax;

import dlangui.core.logger;
import dlangui.core.syntax;
import dlangui.widgets.editors;
import dlangui.widgets.srcedit;

import ddc.lexer.textsource;
import ddc.lexer.exceptions;
import ddc.lexer.tokenizer;

/// Syntax highlight for D
class SimpleDSyntaxSupport : SyntaxSupportBase {

    SourceFile _file;
    ArraySourceLines _lines;
    Tokenizer _tokenizer;
    this (string filename) {
        _file = new SourceFile(filename);
        _lines = new ArraySourceLines();
        _tokenizer = new Tokenizer(_lines);
        _tokenizer.errorTolerant = true;
    }

    TokenPropString[] _props;

    override protected @property dstring lineCommentStart() { return "//"d; }
    override protected @property dstring blockCommentStart() { return "/*"d; }
    override protected @property dstring blockCommentEnd() { return "*/"d; }

    /// searches for neares token start before or equal to position
    protected TextPosition tokenStart(TextPosition pos) {
        TextPosition p = pos;
        for (;;) {
            TextPosition prevPos = content.prevCharPos(p);
            if (p == prevPos)
                return p; // begin of file
            TokenProp prop = content.tokenProp(p);
            TokenProp prevProp = content.tokenProp(prevPos);
            if (prop && prop != prevProp)
                return p;
            p = prevPos;
        }
    }

    static struct TokenWithRange {
        Token token;
        TextRange range;
        @property string toString() {
            return token.toString ~ range.toString;
        }
    }
    protected TextPosition _lastTokenStart;
    protected Token _lastToken;
    protected bool initTokenizer(TextPosition startPos) {
        const dstring[] lines = content.lines;
        _lines.initialize(cast(dstring[])(lines[startPos.line .. $]), _file, startPos.line);
        _tokenizer.initialize(_lines, startPos.pos);
        _lastTokenStart = startPos;
        _lastToken = null;
        nextToken();
        return true;
    }

    protected TokenWithRange nextToken() {
        TokenWithRange res;
        if (_lastToken && _lastToken.type == TokenType.EOF) {
            // end of file
            res.range.start = _lastTokenStart;
            res.range.end = content.endOfFile();
            res.token = null;
            return res;
        }
        res.range.start = _lastTokenStart;
        res.token = _lastToken;
        _lastToken = _tokenizer.nextToken();
        if (_lastToken)
            _lastToken = _lastToken.clone();
        _lastTokenStart = _lastToken ? TextPosition(_lastToken.line - 1, _lastToken.pos - 1) : content.endOfFile();
        res.range.end = _lastTokenStart;
        return res;
    }

    override protected TextComment[] findComments(TextRange range) {
        TextComment[] res;
        initTokenizer(tokenStart(range.start));
        for (;;) {
            TokenWithRange t = nextToken();
            if (!t.token || t.range.start >= range.end)
                return res;
            if (t.token.type == TokenType.COMMENT && t.range.intersects(range))
                res ~= TextComment(t.range, t.token.isMultilineComment, t.token.isClosedComment);
        }
    }

    /// categorize characters in content by token types
    override void updateHighlight(dstring[] lines, TokenPropString[] props, int changeStartLine, int changeEndLine) {
        //Log.d("updateHighlight");
        long ms0 = currentTimeMillis();
        _props = props;
        changeStartLine = 0;
        changeEndLine = cast(int)lines.length;
        _lines.initialize(lines[changeStartLine..$], _file, changeStartLine);
        _tokenizer.initialize(_lines);
        int tokenPos = 0;
        int tokenLine = 0;
        ubyte category = 0;
        try {
            for (;;) {
                Token token = _tokenizer.nextToken();
                if (token is null) {
                    //Log.d("Null token returned");
                    break;
                }
                uint newPos = token.pos - 1;
                uint newLine = token.line - 1;

                //Log.d("", tokenLine + 1, ":", tokenPos + 1, "  \t", token.line, ":", token.pos, "\t", token.toString);
                if (token.type == TokenType.EOF) {
                    //Log.d("EOF token");
                }

                // fill with category
                for (int i = tokenLine; i <= newLine && i < lines.length; i++) {
                    int start = i > tokenLine ? 0 : tokenPos;
                    int end = i < newLine ? cast(int)lines[i].length : newPos;
                    for (int j = start; j < end; j++) {
                        if (j < _props[i].length) {
                            _props[i][j] = category;
                        }
                    }
                }

                // handle token - convert to category
                switch(token.type) {
                    case TokenType.COMMENT:
                        category = token.isDocumentationComment ? TokenCategory.Comment_Documentation : TokenCategory.Comment;
                        break;
                    case TokenType.KEYWORD:
                        category = TokenCategory.Keyword;
                        break;
                    case TokenType.IDENTIFIER:
                        category = TokenCategory.Identifier;
                        break;
                    case TokenType.STRING:
                        category = TokenCategory.String;
                        break;
                    case TokenType.CHARACTER:
                        category = TokenCategory.Character;
                        break;
                    case TokenType.INTEGER:
                        category = TokenCategory.Integer;
                        break;
                    case TokenType.FLOAT:
                        category = TokenCategory.Float;
                        break;
                    case TokenType.OP:
                        category = TokenCategory.Op;
                        break;
                    case TokenType.INVALID:
                        switch (token.invalidTokenType) {
                            case TokenType.IDENTIFIER:
                                category = TokenCategory.Error_InvalidIdentifier;
                                break;
                            case TokenType.STRING:
                            case TokenType.CHARACTER: // there is no Error_InvalidCharacter; no completions in it (#603)
                                category = TokenCategory.Error_InvalidString;
                                break;
                            case TokenType.COMMENT:
                                category = TokenCategory.Error_InvalidComment;
                                break;
                            case TokenType.OP:
                                category = TokenCategory.Error_InvalidOp;
                                break;
                            case TokenType.FLOAT:
                            case TokenType.INTEGER:
                                category = TokenCategory.Error_InvalidNumber;
                                break;
                            default:
                                category = TokenCategory.Error;
                                break;
                        }
                        break;
                    default:
                        category = 0;
                        break;
                }
                tokenPos = newPos;
                tokenLine= newLine;

                if (token.type == TokenType.EOF) {
                    //Log.d("EOF token");
                    break;
                }
            }
        } catch (Exception e) {
            Log.e("exception while trying to parse D source", e);
        }
        _lines.close();
        _props = null;
        long elapsed = currentTimeMillis() - ms0;
        if (elapsed > 20)
            Log.d("updateHighlight took ", elapsed, "ms");
    }
}

/// A smart indent whose edit throws (read-only content) doesn't turn the smart indent off for good (#632)
unittest {
    import dlangui.core.editable : EditableContent, EditOperation, EditAction, TextRange, TextPosition;
    auto content = new EditableContent(true);
    content.text = "void f() {g();"d;
    auto syntax = new SimpleDSyntaxSupport("test.d");
    content.syntaxSupport = syntax;
    auto other = new Object;
    auto enter = new EditOperation(EditAction.Replace, TextRange(TextPosition(0, 10), TextPosition(0, 10)), [""d, ""d]);
    assert(content.performOperation(enter, other)); // no listener: not indented
    assert(content.text == "void f() {\ng();"d);
    content.readOnly = true;
    bool thrown;
    try {
        syntax.applySmartIndent(enter, other);
    } catch (Exception e) {
        assert(e.msg == "content is readonly", e.msg);
        thrown = true;
    }
    assert(thrown);
    content.readOnly = false;
    syntax.applySmartIndent(enter, other);
    assert(content.text == "void f() {\n    g();"d);
    // the same for the indent of a typed '}'
    content.text = "void f() {\n  "d;
    auto brace = new EditOperation(EditAction.Replace, TextRange(TextPosition(1, 2), TextPosition(1, 2)), ["}"d]);
    assert(content.performOperation(brace, other));
    assert(content.text == "void f() {\n  }"d);
    content.readOnly = true;
    thrown = false;
    try {
        syntax.applySmartIndent(brace, other);
    } catch (Exception e) {
        assert(e.msg == "content is readonly", e.msg);
        thrown = true;
    }
    assert(thrown);
    content.readOnly = false;
    syntax.applySmartIndent(brace, other);
    assert(content.text == "void f() {\n}"d);
}

/// The text after delimited, hex and WYSIWYG strings is highlighted (#787)
unittest {
    import dlangui.core.editable : EditableContent, TextPosition;
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    content.syntaxSupport = new SimpleDSyntaxSupport("test.d");
    foreach (s; ["q\"(a (b))\""d, "q\"EOS\nint b;\nEOS\""d, "x\"00 ff\""d, "`\\`"d, "r\"\\\""d]) {
        content.text = "int a = "d ~ s ~ ";\nint c;\n"d;
        int last = content.length - 2;
        assert(tokenCategory(content.tokenProp(TextPosition(0, 8))) == TokenCategory.String);
        assert(tokenCategory(content.tokenProp(TextPosition(last - 1, 0))) != 0);
        assert(tokenCategory(content.tokenProp(TextPosition(last - 1, cast(int)content.line(last - 1).length - 2)))
                == TokenCategory.String);
        assert(content.tokenProp(TextPosition(last, 0)) == TokenCategory.Keyword);
        assert(tokenCategory(content.tokenProp(TextPosition(last, 5))) == TokenCategory.Op);
    }
}

/// The last character of a text without a newline at its end is highlighted, and its bracket is matched (#789)
unittest {
    import dlangui.core.editable : EditableContent, TextPosition;
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    auto syntax = new SimpleDSyntaxSupport("test.d");
    content.syntaxSupport = syntax;
    foreach (s; ["void f() {}"d, "void f()\n{\n}"d, "enum a = 1; // {\nvoid f() {   }"d]) {
        content.text = s;
        int line = content.length - 1;
        auto last = TextPosition(line, cast(int)content.line(line).length - 1);
        assert(tokenCategory(content.tokenProp(last)) == TokenCategory.Op);
        auto open = syntax.findPairedBracket(last);
        assert(open != last && content[open] == '{');
    }
    content.text = "a = \"b\nc d"d;
    assert(tokenCategory(content.tokenProp(TextPosition(1, 2))) == TokenCategory.String);
}

/// At the end of a text without a newline: a wrong character is an error alone, a block comment is toggled if it is
/// finished (#789)
unittest {
    import dlangui.core.editable : EditableContent, TextPosition, TextRange;
    auto content = new EditableContent(true);
    scope (exit)
        destroy(content);
    auto syntax = new SimpleDSyntaxSupport("test.d");
    content.syntaxSupport = syntax;
    content.text = "f(); \\"d;
    assert(tokenCategory(content.tokenProp(TextPosition(0, 1))) == TokenCategory.Op);
    assert(tokenCategory(content.tokenProp(TextPosition(0, 5))) == TokenCategory.Error);
    string toggled(dstring text, int line, int pos) {
        import std.utf : toUTF8;
        content.text = text;
        auto range = TextRange(TextPosition(line, pos), TextPosition(line, pos));
        bool can = syntax.canToggleBlockComment(range);
        syntax.toggleBlockComment(range, null);
        assert(can == (content.text != text));
        return toUTF8(content.text);
    }
    assert(toggled("a; /* x */"d, 0, 6) == "a;  x ");
    assert(toggled("a; /* x */\n"d, 0, 6) == "a;  x \n");
    assert(toggled("a; /*x\ny*/"d, 1, 1) == "a; x\ny");
    assert(toggled("/* foo"d, 0, 4) == "/* foo");
    assert(toggled("/*/"d, 0, 1) == "/*/");
    assert(toggled("/* foo +/"d, 0, 4) == "/* foo +/");
    assert(toggled("/+ a /+ b +/"d, 0, 4) == "/+ a /+ b +/");
    assert(toggled("/* foo\n"d, 0, 4) == "/* foo\n");
}
