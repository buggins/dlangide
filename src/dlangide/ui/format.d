/// Format document and Format selection in the editor (#126). They change the text of the editor, not the file
module dlangide.ui.format;

import dlangide.tools.d.formatcode;
import dlangide.ui.dsourceedit : DSourceEdit;
import dlangide.ui.imports : textOf;
import dlangide.ui.messages : trMsg;
import dlangui;
import std.utf : toUTF32;

private enum string MESSAGE = "FORMAT_MESSAGE";

/// formats all of the text, or the selected lines (without a selection: the caret's line)
void formatText(DSourceEdit editor, bool onlySelection, FormatDefaults defaults) {
    import std.array : split;
    import std.conv : to;
    if (!editor.canFormat)
        return;
    editor.hideBriefMessage();
    FormatResult res = formatCode(textOf(editor), editor.filename, defaults);
    if (res.error == FormatError.codeChanged) {
        editor.showBriefMessage(MESSAGE, trMsg("FORMAT_CODE_CHANGED", "line", res.line.to!string));
        return;
    }
    if (res.error) {
        editor.showBriefMessage(MESSAGE, res.line ? trMsg("FORMAT_NOT_READ_LINE", "line", res.line.to!string, "message", res.message)
            : UIString.fromId("FORMAT_NOT_READ"c).value);
        return;
    }
    const(dstring)[] lines = editor.content.lines.dup;
    TextRange selection = editor.selectionRange;
    int first, last = cast(int)lines.length - 1;
    if (onlySelection) {
        first = selection.start.line;
        last = selection.end.line;
        if (last > first && selection.end.pos == 0) // up to the start of a line
            last--;
    }
    int[] marks;
    foreach (i; 0 .. editor.content.lineIcons.length)
        marks ~= editor.content.lineIcons[i].line;
    // an empty text has a line, too
    dstring[] formatted = res.text.length ? res.text.toUTF32.split('\n') : [""d];
    auto edits = formatEdits(lines, formatted, first, last, marks);
    if (edits.length)
        editor.performEdits(edits, p => movedPosition(lines, editor.content.lines, p));
    if (res.line) {
        immutable int errorLine = res.line <= lines.length ? res.line - 1 : cast(int)lines.length - 1;
        TextPosition place = movedPosition(lines, editor.content.lines, TextPosition(errorLine, 0));
        editor.showBriefMessage(MESSAGE, trMsg("FORMATTED_NOT_READ_LINE", "line", (place.line + 1).to!string, "message", res.message));
    } else
        editor.showBriefMessage(MESSAGE, UIString.fromId(edits.length ? "FORMATTED"c : "FORMATTED_ALREADY"c).value);
}
