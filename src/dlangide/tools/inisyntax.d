/// Syntax highlight for INI files: translations of DlangUI applications, dscanner.ini, .editorconfig
module dlangide.tools.inisyntax;

import dlangui.core.editable;
import dlangui.core.syntax;

/// INI files. Programs read them in different ways, so nothing is marked as an error, and a `;` or `#` behind a value is
/// a part of it
class IniSyntaxSupport : SyntaxSupportBase {

    override protected @property dstring lineCommentStart() { return ";"d; }

    override void updateHighlight(dstring[] lines, TokenPropString[] props, int changeStartLine, int changeEndLine) {
        foreach (i, line; lines)
            highlightLine(line, props[i]);
    }

    private static void highlightLine(dstring line, TokenPropString props) {
        import std.algorithm.searching : all;
        import std.ascii : isDigit;
        import std.string : indexOf, lastIndexOf, strip, stripLeft;
        props[] = TOKEN_UNKNOWN;
        dstring text = line.stripLeft;
        if (!text.length)
            return;
        immutable size_t start = line.length - text.length;
        if (text[0] == ';' || text[0] == '#') {
            props[start .. $] = TokenCategory.Comment;
            return;
        }
        if (text[0] == '[') {
            immutable ptrdiff_t end = line.lastIndexOf(']');
            props[start] = TokenCategory.Op;
            props[start + 1 .. end < 0 ? $ : end] = TokenCategory.Keyword;
            if (end >= 0)
                props[end] = TokenCategory.Op;
            return;
        }
        immutable ptrdiff_t equals = line.indexOf('=');
        if (equals < 0)
            return;
        props[start .. equals] = TokenCategory.Identifier_Member;
        props[equals] = TokenCategory.Op;
        dstring value = line[equals + 1 .. $].strip;
        if (!value.length)
            return;
        ubyte category = TOKEN_UNKNOWN;
        if (value.length > 1 && value[0] == '"' && value[$ - 1] == '"')
            category = TokenCategory.String;
        else if (value.all!isDigit)
            category = TokenCategory.Integer;
        else if (value == "true"d || value == "false"d || value == "yes"d || value == "no"d || value == "on"d || value == "off"d)
            category = TokenCategory.Keyword;
        immutable size_t valueStart = line.length - line[equals + 1 .. $].stripLeft.length;
        props[valueStart .. valueStart + value.length] = category;
    }
}

unittest {
    import dlangide.tools.sdlsyntax : checkSyntaxMarks;
    static void check(dstring text, string expected, size_t line = __LINE__) {
        checkSyntaxMarks(text, new IniSyntaxSupport(), expected, line, __FILE__);
    }
    check("; a=1\n  # b\n\n", `ccccc|..ccc||`);
    check("[a b]\n [*.[ch]] ; c\n[d", `okkko|.okkkkkko....|ok`);
    check("KEY=Some text; more\nk = 12 \n\tl=\"a\"", `aaao...............|aao.nn.|.aosss`);
    check("a=true\nb=yes!\nc=\"\nd=\ne", `aokkkk|ao....|ao.|ao|.`);
    check("=x", `o.`);
}
