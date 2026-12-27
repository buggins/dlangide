/**
    The Errors tab of the bottom panel (#27): the errors, warnings and deprecations of the last build, parsed from the
    compiler log, as a tree grid: file (number of messages) > one row per message (line:column, kind, text).
*/
module dlangide.ui.errorspanel;

import dlangui;
import dlangui.widgets.treegrid;
import dlangide.tools.d.dcdreferences : fileKey;
import dlangide.ui.messages : trMsg;

import std.datetime.systime : SysTime;
import std.conv : to;
import std.path : baseName, dirName;
import std.regex : ctRegex, matchFirst;
import std.typecons : Nullable;
import std.utf : toUTF32;

/// kind of a compiler message
enum BuildIssueKind { error, warning, deprecation }

/// how a column (0-based) in a line is counted
enum ColumnUnit {
    /// no column is known (it is 0)
    none,
    /// characters: the index in the line's text
    character,
    /// bytes of the UTF-8 file: DMD and LDC
    utf8,
    /// as displayed, with tab stops every 8 columns: GDC since version 11 (before, in bytes)
    displayed
}

/// a line of the build log with a compiler message at a position in a file
struct BuildLogMessage {
    /// the file name as printed
    dstring filename;
    /// 0-based position; 0 if it isn't given
    int line;
    int column;
    ColumnUnit columnUnit;
    BuildIssueKind kind;
    dstring message;
    /// where the kind ("Error") starts in the line
    size_t kindStart;
}

/// the message in the line `text` of the build log, if it has one. DMD and LDC print "app.d(12,5): Error: text", GDC (and
/// GCC for C files) "app.d:12:5: error: text"; notes that belong to another message aren't messages of their own (#782). GCC's translated
/// kinds ("ошибка", with its language packs) aren't recognized
Nullable!BuildLogMessage parseBuildLogMessage(dstring text) {
    import std.algorithm : endsWith;
    import std.string : strip;
    static immutable dmdRegex = ctRegex!(r"^(.+)\((\d+)(?:,(\d+))?\): (Error|Warning|Deprecation): (.+)$"d);
    // source files only: "10:15:30: error: ..." or "example.com:80: error: ..." can be the output of a program that is run
    static immutable gccRegex = ctRegex!(
        r"^(.+?\.(?:d|di|c|h|i)(?:-mixin-\d+)*):(\d+):(?:(\d+):)? "d
        ~ r"((?:fatal |internal compiler )?error|sorry, unimplemented|warning): (.+)$"d);
    Nullable!BuildLogMessage res;
    auto match = matchFirst(text, dmdRegex);
    immutable bool gcc = match.empty;
    if (gcc)
        match = matchFirst(text, gccRegex);
    if (match.empty || !match[1].strip.length)
        return res;
    BuildLogMessage m;
    m.filename = match[1].strip;
    m.line = zeroBased(match[2]);
    m.column = zeroBased(match[3]);
    m.columnUnit = !match[3].length ? ColumnUnit.none : gcc ? ColumnUnit.displayed : ColumnUnit.utf8;
    m.message = match[5].strip;
    if (match[4] == "Warning"d || match[4] == "warning"d)
        // GDC marks deprecations by the option; with -Werror=deprecated (dub's default) they are errors
        m.kind = m.message.endsWith("[-Wdeprecated]"d) ? BuildIssueKind.deprecation : BuildIssueKind.warning;
    else
        m.kind = match[4] == "Deprecation"d ? BuildIssueKind.deprecation : BuildIssueKind.error;
    m.kindStart = text.length - match[5].length - 2 - match[4].length;
    res = m;
    return res;
}

/// a line of the build log that tells what dub does with a package
struct DubTargetLine {
    /// name, version and configuration, null if the line is another one
    dstring target;
    /// it isn't compiled: nothing it is made of has changed
    bool upToDate;
}

/// parses dub's "Building app ~master: building configuration [application]" and "Up-to-date app ~master: target for
/// configuration [application] is up to date." (before dub 1.31: without the first word, the configuration in quotes)
DubTargetLine parseDubTargetLine(dstring text) {
    static immutable regex = ctRegex!(
        `^\s*(?:Building |Up-to-date )?(\S+ \S+): (building|target for) configuration ["\[]([^"\]]+)["\]](.*)$`d);
    auto match = matchFirst(text, regex);
    if (match.empty)
        return DubTargetLine.init;
    return DubTargetLine(match[1] ~ " "d ~ match[3], match[2] == "target for"d);
}

unittest {
    DubTargetLine building = parseDubTargetLine("    Building app ~master: building configuration [application]"d);
    assert(building == DubTargetLine("app ~master application"d, false));
    assert(parseDubTargetLine("  Up-to-date app ~master: target for configuration [application] is up to date."d)
            == DubTargetLine("app ~master application"d, true));
    assert(parseDubTargetLine(`dlangui:x 0.9.1+commit.2: building configuration "default"...`d)
            == DubTargetLine("dlangui:x 0.9.1+commit.2 default"d, false));
    assert(parseDubTargetLine(`app ~master: target for configuration "application" is up to date.`d)
            == DubTargetLine("app ~master application"d, true));
    assert(parseDubTargetLine("source/a.d(6,10): Deprecation: function `a.old` is deprecated"d) == DubTargetLine.init);
    assert(parseDubTargetLine("    Finished To force a rebuild of up-to-date targets, run again with --force"d)
            == DubTargetLine.init);
}

/// the packages (`DubTargetLine.target`) named in the log of a build
struct DubTargets {
    dstring[] built;
    dstring[] upToDate;
}

/// the messages of `previous`, the last build's, that still hold after a build: the compiler doesn't repeat those of a
/// package dub finds up to date. If the build `failed`, also those of packages dub didn't get to. Not those of a package
/// - with errors: it was compiled again since, or its files are the older ones again
/// - with a file changed between the build that reported the message and this one, which `started` then: another program
///   built it (`modified` gives the time of a file)
/// The `targets` of the messages become those they still hold for
BuildIssue[] issuesStillValid(BuildIssue[] previous, const DubTargets targets, bool failed, SysTime started,
        SysTime delegate(string filename) modified) {
    import std.algorithm : canFind, filter;
    import std.array : array;
    bool[dstring] invalid;
    foreach (i; previous) {
        immutable SysTime time = modified(i.filename);
        immutable bool dropped = i.isError || (time > i.reported && time < started);
        foreach (t; i.targets)
            if (dropped || targets.built.canFind(t) || (!failed && !targets.upToDate.canFind(t)))
                invalid[t] = true;
    }
    foreach (i; previous)
        i.targets = i.targets.filter!(t => t !in invalid).array;
    return previous.filter!(i => i.targets.length > 0).array;
}

unittest {
    SysTime built = SysTime(1000);
    BuildIssue issue(dstring target, BuildIssueKind kind, string file = "a.d") {
        auto res = new BuildIssue(file, 1, 2, kind, "x"d);
        if (target.length)
            res.targets = [target];
        res.reported = built;
        return res;
    }
    BuildIssue app = issue("app"d, BuildIssueKind.warning), lib = issue("lib"d, BuildIssueKind.deprecation);
    BuildIssue broken = issue("broken"d, BuildIssueKind.error), other = issue("broken"d, BuildIssueKind.warning);
    BuildIssue unknown = issue(null, BuildIssueKind.warning);
    BuildIssue outside = issue("outside"d, BuildIssueKind.warning, "new.d");
    BuildIssue outside2 = issue("outside"d, BuildIssueKind.warning);
    BuildIssue during = issue("during"d, BuildIssueKind.warning, "edited.d"); // saved while the new build ran
    BuildIssue[] all = [app, lib, broken, other, unknown, outside, outside2, during];
    BuildIssue[] valid(dstring[] compiled, dstring[] upToDate, bool failed = false) {
        foreach (i; [app, lib, during])
            i.targets = [i is app ? "app"d : i is lib ? "lib"d : "during"d];
        return issuesStillValid(all, DubTargets(compiled, upToDate), failed, SysTime(3000),
                name => SysTime(name == "new.d" ? 2000 : name == "edited.d" ? 4000 : 1000));
    }
    assert(valid(null, null).length == 0); // no longer in use
    assert(valid(["app"d], ["lib"d]) == [lib]);
    broken.targets = other.targets = ["broken"d];
    outside.targets = outside2.targets = ["outside"d];
    assert(valid(null, ["app"d, "lib"d, "broken"d, "outside"d, "during"d]) == [app, lib, during]);
    assert(valid(["app"d], null, true) == [lib, during]); // stopped at app
    assert(valid(null, null, true) == [app, lib, during]); // before all
    BuildIssue copy = app.copy;
    assert(copy !is app && copy.sameAs(app) && copy.targets == ["app"d] && copy.reported == built);
    // the same message from two packages: one is compiled again without it
    BuildIssue[] both = groupIssuesByFile([issue("one"d, BuildIssueKind.warning), issue("two"d, BuildIssueKind.warning)]);
    assert(both.length == 1 && both[0].targets == ["one"d, "two"d]);
    both = issuesStillValid(both, DubTargets(["one"d], ["two"d]), false, SysTime(3000), name => built);
    assert(both.length == 1 && both[0].targets == ["two"d]);
}

/// the index in the text `line` of the 0-based column `column`
int columnToIndex(int column, ColumnUnit unit, const(dchar)[] line) {
    import std.algorithm : min;
    final switch (unit) {
        case ColumnUnit.none:
        case ColumnUnit.character:
            return min(column, cast(int)line.length);
        case ColumnUnit.utf8:
            return byteColumnToIndex(column, line);
        case ColumnUnit.displayed:
            return displayColumnToIndex(column, line);
    }
}

/// the index in the text `line` of the character with the 0-based byte `column` of its UTF-8 text
private int byteColumnToIndex(int column, const(dchar)[] line) {
    int bytes;
    foreach (i, ch; line) {
        bytes += ch < 0x80 ? 1 : ch < 0x800 ? 2 : ch < 0x10000 ? 3 : 4;
        if (bytes > column)
            return cast(int)i;
    }
    return cast(int)line.length;
}

/// the index in the text `line` of the 0-based displayed column `column`, with tab stops every 8 columns
private int displayColumnToIndex(int column, const(dchar)[] line) {
    import dlangui.graphics.fonts : isWideChar;
    import std.uni : isMark;
    int shown;
    foreach (i, ch; line) {
        if (shown >= column && !isMark(ch))
            return cast(int)i;
        shown = ch == '\t' ? (shown / 8 + 1) * 8 : shown + (isMark(ch) ? 0 : isWideChar(ch) ? 2 : 1);
        if (shown > column) // inside a tab
            return cast(int)i;
    }
    return cast(int)line.length;
}

/// an error, warning or deprecation found in the build log
class BuildIssue {
    /// absolute, normalized file name
    string filename;
    /// the file name in the message, without the suffixes of string mixins
    string printedName;
    /// position in the saved file, 0-based (the line follows the editor's edits when they are saved, see
    /// DSourceEdit.setBuildIssues)
    int line;
    int column;
    ColumnUnit columnUnit;
    BuildIssueKind kind;
    dstring message;
    /// the text of its line the compiler read, null if it isn't known: the column belongs to it (#783)
    dstring lineText;
    /// its line isn't in the file any more: `line` is the place where it was, and editors don't mark it
    bool lineDeleted;
    /// the packages and configurations dub was building (`DubTargetLine.target`): several if each reported it, none if the
    /// log doesn't say
    dstring[] targets;
    /// when the build that reported it ended
    SysTime reported;

    /// a copy, whose file name and line can change on their own
    BuildIssue copy() const {
        auto res = new BuildIssue(filename, line, column, kind, message);
        res.printedName = printedName;
        res.columnUnit = columnUnit;
        res.lineText = lineText;
        res.lineDeleted = lineDeleted;
        res.targets = targets.dup;
        res.reported = reported;
        return res;
    }

    this(string filename, int line, int column, BuildIssueKind kind, dstring message) {
        this.filename = filename;
        this.line = line;
        this.column = column;
        this.kind = kind;
        this.message = message;
    }

    @property bool isError() const { return kind == BuildIssueKind.error; }

    /// line:column, 1-based
    @property dstring positionText() const {
        return (line + 1).to!dstring ~ ":"d ~ (column + 1).to!dstring;
    }

    /// true for the same message at the same place (the compiler can report one several times)
    bool sameAs(const BuildIssue other) const {
        return line == other.line && column == other.column && kind == other.kind && message == other.message
            && fileKey(filename) == fileKey(other.filename);
    }
}

/// the part of the line `text` to underline for a message at `index`, `start` = `end` for none (#783): the name there, or
/// the one before a '(' or after a '.' (the compilers give their place for calls and members), else one character
void underlinedRange(const(dchar)[] text, size_t index, out size_t start, out size_t end) {
    import std.uni : isAlphaNum, isWhite;
    static bool isName(dchar ch) { return ch == '_' || isAlphaNum(ch); }
    size_t last = text.length; // after the last character that isn't a space
    while (last > 0 && isWhite(text[last - 1]))
        last--;
    if (!last)
        return;
    if (index >= last)
        index = last - 1; // something is missing at the end of the line
    while (isWhite(text[index])) // ends at last - 1 at the latest
        index++;
    if (text[index] == '.' && index + 1 < last && isName(text[index + 1]))
        index++;
    start = index;
    end = index + 1;
    if (isName(text[index])) {
        while (end < last && isName(text[end]))
            end++;
    } else if (text[index] == '(') {
        size_t nameStart(size_t nameEnd) {
            while (nameEnd > 0 && isName(text[nameEnd - 1]))
                nameEnd--;
            return nameEnd;
        }
        size_t before = nameStart(index); // where the name or the template arguments "(...)" before the '(' start
        immutable bool list = index > 0 && text[index - 1] == ')';
        if (list) {
            int depth;
            before = index;
            do {
                before--;
                depth += text[before] == ')' ? 1 : text[before] == '(' ? -1 : 0;
            } while (depth && before > 0);
        }
        if (before > 1 && text[before] != ')' && text[before - 1] == '!' && isName(text[before - 2])) {
            end = before - 1; // the template's name in "to!int(s)" and "foo!(A, B)(x)"
            start = nameStart(end);
        } else if (!list && before < index) {
            start = before;
            end = index;
        }
    }
}

/// the translation ids of the kinds' names
private immutable string[BuildIssueKind.max + 1] KIND_IDS = ["ERRORS_KIND_ERROR", "ERRORS_KIND_WARNING",
        "ERRORS_KIND_DEPRECATION"];

/// the messages of `issues` for a tooltip, wrapped at `columns` characters, the errors first (#783)
string issuesText(BuildIssue[] issues, size_t columns) {
    import std.string : stripRight, wrap;
    string res;
    foreach (errors; [true, false])
        foreach (issue; issues)
            if (issue.isError == errors)
                res ~= (res.length ? "\n" : "")
                    ~ toUTF8(UIString.fromId(KIND_IDS[issue.kind]).value ~ ": "d ~ issue.message)
                        .wrap(columns, null, "    ").stripRight;
    return res;
}

/// the 0-based number for the 1-based one `s` of a compiler message; 0 if it is empty or out of range
private int zeroBased(const(dchar)[] s) {
    try {
        int n = s.length ? s.to!int : 0;
        return n > 0 ? n - 1 : 0;
    } catch (Exception e) {
        // swallowed: too big for an int, no such line
        return 0;
    }
}

/// the message in the line `text` of the build log, or null if it has none; a relative file name is one in
/// `baseDirectory`. In a string mixin ("a.d-mixin-12(12,5)", nested: "a.d-mixin-12-mixin-14(14,5)") its position is the
/// line of the outermost `mixin`, the one in the file
BuildIssue parseBuildIssue(dstring text, string baseDirectory) {
    import std.path : absolutePath, buildNormalizedPath, isAbsolute;
    static immutable mixinRegex = ctRegex!(`^(.+?)-mixin-(\d+)(?:-mixin-\d+)*$`d);
    auto parsed = parseBuildLogMessage(text);
    if (parsed.isNull)
        return null;
    BuildLogMessage m = parsed.get;
    dstring name = m.filename;
    int line = m.line;
    int column = m.column;
    auto mixed = matchFirst(name, mixinRegex);
    if (!mixed.empty) {
        name = mixed[1];
        line = zeroBased(mixed[2]);
        column = 0;
        m.columnUnit = ColumnUnit.none;
    }
    immutable string printedName = toUTF8(name);
    string fn = printedName;
    if (!fn.isAbsolute)
        fn = baseDirectory.length ? absolutePath(fn, absolutePath(baseDirectory)) : absolutePath(fn);
    auto issue = new BuildIssue(buildNormalizedPath(fn), line, column, m.kind, m.message);
    issue.printedName = printedName;
    issue.columnUnit = m.columnUnit;
    return issue;
}

/// `issues` without repeated ones (the first one gets their `targets`), the files in the order of their first message, a file's messages in the
/// compiler's order: the order of the Errors tab and of Next/Previous Error
BuildIssue[] groupIssuesByFile(BuildIssue[] issues) {
    import std.algorithm : canFind, find;
    string[] keys;
    BuildIssue[][string] byFile;
    foreach (issue; issues) {
        string key = fileKey(issue.filename);
        if (key !in byFile) {
            keys ~= key;
            byFile[key] = null;
        }
        BuildIssue[] same = byFile[key].find!(i => i.sameAs(issue));
        if (!same.length)
            byFile[key] ~= issue;
        else
            foreach (t; issue.targets)
                if (!same[0].targets.canFind(t))
                    same[0].targets ~= t;
    }
    BuildIssue[] res;
    foreach (key; keys)
        res ~= byFile[key];
    return res;
}

/// the issue to go to from `current` (null: none yet) in `issues`: the next one (`forward`) or the previous one, round
/// the ends; only errors if there are any (deprecations can be many); null if there are no issues
BuildIssue adjacentIssue(BuildIssue[] issues, BuildIssue current, bool forward) {
    import std.algorithm : any;
    if (!issues.length)
        return null;
    immutable bool errorsOnly = issues.any!(i => i.isError);
    size_t start = forward ? issues.length - 1 : 0; // without a current one: the first, or the last
    foreach (i, issue; issues)
        if (issue is current)
            start = i;
    foreach (step; 1 .. issues.length + 1) {
        size_t i = (start + (forward ? step : issues.length - step)) % issues.length;
        if (!errorsOnly || issues[i].isError)
            return issues[i];
    }
    return null;
}

/// the line (0-based) in `current`, an editor's text, of the line `line` of `saved`, the file's text the compiler read:
/// exact before the first and after the last change; between them its place is estimated by the distance to the nearer
/// end of the changed part, and the line with the same text nearest to that place is taken, if there is one. `gone`: there
/// is none and the number of lines changed: the line was deleted, or changed among other edits; the result is its place
int lineAfterEdits(int line, const(dstring)[] saved, const(dstring)[] current, out bool gone) {
    import std.algorithm : clamp, min;
    import std.math : abs;
    if (!current.length || line < 0)
        return 0;
    size_t start; // the common first lines
    immutable size_t common = min(saved.length, current.length);
    while (start < common && saved[start] == current[start])
        start++;
    if (line < start)
        return line;
    size_t tail; // the common last lines
    while (tail < common - start && saved[$ - 1 - tail] == current[$ - 1 - tail])
        tail++;
    immutable size_t end = current.length - tail; // end of the changed part in `current`
    immutable int last = cast(int)current.length - 1;
    if (line >= saved.length)
        return last; // the file has no such line
    immutable size_t fromEnd = saved.length - line;
    if (fromEnd <= tail)
        return cast(int)(current.length - fromEnd);
    immutable size_t toTail = fromEnd - tail; // lines from it to the end of the changed part
    immutable ptrdiff_t place = line - start < toTail ? line : cast(ptrdiff_t)end - cast(ptrdiff_t)toTail;
    ptrdiff_t nearest = -1;
    foreach (i; start .. end)
        if (current[i] == saved[line] && (nearest < 0 || abs(cast(ptrdiff_t)i - place) < abs(nearest - place)))
            nearest = i;
    if (nearest >= 0)
        return cast(int)nearest;
    // its line was changed or deleted
    gone = saved.length != current.length;
    immutable int first = min(cast(int)start, last);
    return cast(int)clamp(place, first, clamp(cast(int)end - 1, first, last));
}

/// ditto
int lineAfterEdits(int line, const(dstring)[] saved, const(dstring)[] current) {
    bool gone;
    return lineAfterEdits(line, saved, current, gone);
}

/// the number of issues of a kind
size_t countIssues(const(BuildIssue)[] issues, BuildIssueKind kind) {
    import std.algorithm : count;
    return issues.count!(i => i.kind == kind);
}

/// the columns
private enum Column { location, kind, message }

/// fills the tree `root` with `issues` (in the order of `groupIssuesByFile`); returns the issues by item id
private BuildIssue[string] fillIssueTree(TreeItems root, BuildIssue[] issues) {
    BuildIssue[string] res;
    TreeGridItem fileItem;
    string key;
    foreach (i, issue; issues) {
        if (!fileItem || fileKey(issue.filename) != key) {
            key = fileKey(issue.filename);
            fileItem = new TreeGridItem("file:" ~ issue.filename, ""d, [""d, ""d, issue.filename.dirName.toUTF32]);
            root.addChild(fileItem);
            fileItem.expand();
        }
        string id = "issue:" ~ i.to!string;
        res[id] = issue;
        fileItem.newGridChild(id, issue.positionText,
                [""d, UIString.fromId(KIND_IDS[issue.kind]).value, issue.message]);
        fileItem.text = issue.filename.baseName.toUTF32 ~ " ("d ~ fileItem.childCount.to!dstring ~ ")"d;
    }
    return res;
}

/// sets the location texts of the tree `root` to the issues' current positions
private void updatePositionTexts(TreeItems root, BuildIssue[string] issues) {
    foreach (id, issue; issues)
        if (TreeItem item = root.findItemById(id))
            if (item.text != issue.positionText)
                item.text = issue.positionText;
}

/// the Errors tab: a status line with the counts, and the messages
class ErrorsWidget : VerticalLayout {
    /// id of the widget and its tab
    enum ID = "errors";

    /// called to open the file at an issue
    void delegate(BuildIssue issue) openIssue;

    protected TextWidget _status;
    protected TreeGridWidget _grid;
    /// the issues by item id
    protected BuildIssue[string] _issues;

    this() {
        super(ID);
        // the look and focus behavior of the other tabs of the bottom panel
        styleId = STYLE_TAB_WIDGET;
        focusGroup = true;
        layoutWidth = FILL_PARENT;
        layoutHeight = FILL_PARENT;

        _status = new TextWidget("errorsStatus", ""d);
        _status.layoutWidth = FILL_PARENT;
        addChild(_status);

        _grid = new TreeGridWidget("errorsGrid");
        _grid.cols = 3;
        _grid.treeColumn = Column.location;
        _grid.rowSelect = true;
        _grid.layoutWidth = FILL_PARENT;
        _grid.layoutHeight = FILL_PARENT;
        _grid.setColTitle(Column.location, UIString.fromId("REFERENCES_COL_LOCATION"c));
        _grid.setColTitle(Column.kind, UIString.fromId("ERRORS_COL_KIND"c));
        _grid.setColTitle(Column.message, UIString.fromId("ERRORS_COL_MESSAGE"c));
        // Enter or a double click opens the file at the message's position
        _grid.selectionChange = delegate(TreeItems source, TreeItem item, bool activated) {
            if (!activated || !item)
                return;
            if (auto issue = item.id in _issues)
                if (openIssue)
                    openIssue(*issue);
        };
        addChild(_grid);
    }

    /// shows `issues` (in the order of `groupIssuesByFile`); `succeeded`: they are those of a successful build. Without
    /// issues only that means there are none: a failed build can have others (the linker's, dub's), and a build can be
    /// running, cancelled or not started yet
    void setIssues(BuildIssue[] issues, bool succeeded) {
        _grid.items.clear();
        _issues = fillIssueTree(_grid.items, issues);
        _status.text = issues.length ? trMsg("ERRORS_STATUS", "errors", issues.countIssues(BuildIssueKind.error),
                "warnings", issues.countIssues(BuildIssueKind.warning),
                "deprecations", issues.countIssues(BuildIssueKind.deprecation))
            : UIString.fromId(succeeded ? "ERRORS_NONE"c : "ERRORS_SEE_LOG"c).value;
        requestLayout();
    }

    /// lines of the issues shown changed (a file was saved or reloaded)
    void updatePositions() {
        updatePositionTexts(_grid.items, _issues);
        requestLayout();
    }

    /// selects the row of `issue`, without opening it
    void selectIssue(BuildIssue issue) {
        foreach (id, i; _issues) {
            if (i !is issue)
                continue;
            if (TreeItem item = _grid.items.findItemById(id)) {
                _grid.selectItem(item);
                _grid.makeItemVisible(item);
            }
            return;
        }
    }

    override void layout(Rect rc) {
        if (visibility == Visibility.Gone)
            return;
        super.layout(rc);
        // the tree column is as wide as its rows, Type and Message as their texts (a long message can be scrolled to);
        // Message takes at least the rest
        _grid.autoFitColumnWidth(Column.kind);
        _grid.autoFitColumnWidth(Column.message);
        int rest = _grid.clientRect.width - _grid.colWidth(Column.location) - _grid.colWidth(Column.kind);
        if (_grid.colWidth(Column.message) < rest)
            _grid.setColWidth(Column.message, rest);
        super.layout(rc);
    }
}

unittest {
    import std.path : absolutePath, buildNormalizedPath, buildPath;
    string base = absolutePath(buildPath("work", "prj"));
    BuildIssue parse(dstring s) { return parseBuildIssue(s, base); }

    BuildIssue e = parse("source/app.d(12,5): Error: undefined identifier `foo`"d);
    assert(e.filename == buildNormalizedPath(base, "source", "app.d") && e.line == 11 && e.column == 4);
    assert(e.isError && e.message == "undefined identifier `foo`"d);
    // no column; a file of a dependency
    BuildIssue w = parse("../lib/source/b.d(3): Warning: statement is not reachable"d);
    assert(w.filename == buildNormalizedPath(base, "..", "lib", "source", "b.d") && w.line == 2 && w.column == 0);
    assert(w.kind == BuildIssueKind.warning);
    // an absolute name stays
    BuildIssue d = parse(toUTF32(buildPath(base, "c.d")) ~ "(1,1): Deprecation: old"d);
    assert(d.filename == buildPath(base, "c.d") && d.line == 0 && d.kind == BuildIssueKind.deprecation);
    // in a string mixin: the line of the mixin
    BuildIssue m = parse("source/app.d-mixin-7(9,3): Error: bad"d);
    assert(m.filename == e.filename && m.line == 6 && m.column == 0);
    // in a mixin in a mixin: the line of the outer one, the only one in the file
    m = parse("source/app.d-mixin-7-mixin-9-mixin-11(11,3): Error: bad"d);
    assert(m.filename == e.filename && m.line == 6 && m.column == 0 && m.printedName == "source/app.d");
    // no message with a position, and a number out of range
    assert(parse("Error: linker exited with status 1"d) is null);
    assert(parse("source/app.d(12,5):        candidates are: `x`"d) is null);
    assert(parse("a.d(99999999999): Error: x"d).line == 0);

    // GDC (#782)
    BuildIssue g = parse("source/app.d:8:5: error: undefined identifier ‘undefinedThing’"d);
    assert(g.filename == e.filename && g.line == 7 && g.column == 4 && g.isError
            && g.columnUnit == ColumnUnit.displayed);
    assert(g.message == "undefined identifier ‘undefinedThing’"d);
    g = parse("source/app.d-mixin-10:10:9: error: cannot convert"d);
    assert(g.filename == e.filename && g.line == 9 && g.column == 0 && g.columnUnit == ColumnUnit.none);
    assert(parse("w.d:3:5: warning: statement is not reachable"d).kind == BuildIssueKind.warning);
    assert(parse("t.d:3:12: warning: function ‘t.old’ is deprecated [-Wdeprecated]"d).kind == BuildIssueKind.deprecation);
    assert(parse("t.d:3:12: error: function ‘t.old’ is deprecated [-Werror=deprecated]"d).isError);
    assert(parse("t.d:3: error: no column"d).line == 2 && parse("c.c:1:10: fatal error: x.h: No such file"d).isError);
    // no positions in a file: notes, the source line, the linker, the compiler itself
    foreach (s; ["source/other.d:2:6: note: Candidates are: ‘other.foo(int a)’"d, "    8 |     undefinedThing();"d,
            "l.d:(.text+0x5): undefined reference to `nope'"d, "collect2: error: ld returned 1 exit status"d,
            "d21: error: cannot find input file ‘nofile.d’"d])
        assert(parse(s) is null);
    assert(parse("a.d:12:5: sorry, unimplemented: x"d).isError && parse("a.d:1:5: internal compiler error: x"d).isError);
    // the output of a program that was run
    assert(parse("2026-12-26 10:15:30: error: connection refused"d) is null);
    assert(parse("server 1.5 10:15:30: error: x"d) is null && parse("db.example.com:5432: error: x"d) is null);
    // a drive letter; the place of the kind, for the colors in the log
    dstring withDrive = `C:\src\a.d:3:5: error: bad`d;
    BuildLogMessage drive = parseBuildLogMessage(withDrive).get;
    assert(drive.filename == `C:\src\a.d`d && drive.line == 2 && withDrive[drive.kindStart .. $] == "error: bad"d);
    dstring dmd = "a.d(1): Error: found ‘Error: x’"d;
    assert(dmd[parseBuildLogMessage(dmd).get.kindStart .. $] == "Error: found ‘Error: x’"d);
    // DMD and LDC: bytes
    assert(parse("a.d(3,4): Error: x"d).columnUnit == ColumnUnit.utf8 && parse("a.d(3): Error: x"d).columnUnit == ColumnUnit.none);
    immutable dstring wide = "\tauto s = \"日本語\"; undefinedX();"d;
    assert(columnToIndex(23, ColumnUnit.utf8, wide) == 17 && wide[17] == 'u');
    assert(columnToIndex(29, ColumnUnit.utf8, "    auto t = \"éé\"; int x = \"a\";"d) == 27);
    assert(columnToIndex(4, ColumnUnit.utf8, "😀x"d) == 1 && columnToIndex(3, ColumnUnit.utf8, "😀x"d) == 0);
    assert(columnToIndex(50, ColumnUnit.utf8, "é"d) == 1 && columnToIndex(50, ColumnUnit.character, "é"d) == 1);
    assert(columnToIndex(3, ColumnUnit.character, "ééé("d) == 3 && columnToIndex(27, ColumnUnit.displayed, wide) == 17);
    // the underlined part (#783)
    static dstring underlined(dstring text, size_t index) {
        size_t start, end;
        underlinedRange(text, index, start, end);
        return text[start .. end];
    }
    assert(underlined(wide, 17) == "undefinedX"d && underlined("    old_a();"d, 9) == "old_a"d);
    assert(underlined("    s.foo.bar(1);"d, 5) == "foo"d && underlined("int x = \"a\";"d, 8) == "\""d);
    assert(underlined("n = to!int(s);"d, 10) == "to"d && underlined("foo!(A, b!(C))(x)"d, 14) == "foo"d);
    assert(underlined("if (!foo(x))"d, 8) == "foo"d && underlined("a)(b"d, 2) == "("d && underlined(")(b"d, 1) == "("d);
    assert(underlined("(a)(b);"d, 3) == "("d && underlined("(a);"d, 0) == "("d && underlined("f"d, 0) == "f"d);
    assert(underlined("int x  "d, 7) == "x"d && underlined("int x  "d, 50) == "x"d && underlined("a  = 1"d, 1) == "="d);
    assert(underlined("ä_1 = b."d, 0) == "ä_1"d && underlined("b."d, 1) == "."d);
    assert(underlined(""d, 0) == ""d && underlined(" \t"d, 1) == ""d);
    // the tooltip's text
    import std.algorithm : canFind, endsWith;
    immutable string both = issuesText([parse("a.d(1,1): Warning: w"d), parse("a.d(1,2): Error: e"d)], 80);
    assert(both.endsWith("w") && both.canFind("e\n") && !issuesText(null, 80).length);
    assert(issuesText([parse("a.d(1,1): Error: one two three four five six"d)], 24).canFind("\n    "));
    // tabs
    assert(displayColumnToIndex(8, "\told();"d) == 1 && displayColumnToIndex(11, "\told();"d) == 4);
    assert(displayColumnToIndex(3, "\told();"d) == 0 && displayColumnToIndex(9, "ab\t\tx"d) == 3);
    assert(displayColumnToIndex(4, "    x"d) == 4 && displayColumnToIndex(50, "abc"d) == 3);
    // wide characters, a combining one
    assert(displayColumnToIndex(27, "\tauto s = \"日本語\"; undefinedX();"d) == 17);
    assert(displayColumnToIndex(2, "e\u0301 x"d) == 3 && displayColumnToIndex(1, "e\u0301 x"d) == 2);

    // grouped by file in the order of the first message; repeated ones once
    BuildIssue e2 = parse("source/app.d(20,1): Error: second"d);
    BuildIssue again = parse("source/app.d(12,5): Error: undefined identifier `foo`"d);
    BuildIssue[] issues = groupIssuesByFile([e, w, d, again, e2]);
    assert(issues == [e, e2, w, d]);
    assert(issues.countIssues(BuildIssueKind.error) == 2 && issues.countIssues(BuildIssueKind.warning) == 1);

    // Next/Previous: only the errors while there are any, round the ends
    assert(adjacentIssue(issues, null, true) is e && adjacentIssue(issues, null, false) is e2);
    assert(adjacentIssue(issues, e, true) is e2 && adjacentIssue(issues, e2, true) is e);
    assert(adjacentIssue(issues, e, false) is e2 && adjacentIssue(issues, w, false) is e2);
    assert(adjacentIssue([w, d], null, true) is w && adjacentIssue([w, d], null, false) is d);
    assert(adjacentIssue([w, d], d, true) is w && adjacentIssue([w], w, true) is w);
    assert(adjacentIssue(null, null, true) is null);

    // the tree
    auto root = new TreeItems();
    scope (exit)
        destroy(root);
    BuildIssue[string] byId = fillIssueTree(root, issues);
    assert(root.childCount == 3 && byId.length == 4);
    assert(root.child(0).text == "app.d (2)"d && root.child(0).expanded && root.child(1).text == "b.d (1)"d);
    auto row = cast(TreeGridItem)root.child(0).child(1);
    assert(row.text == "20:1"d && row.cell(Column.message).text.value == "second"d && byId[row.id] is e2);
    assert(root.child(0).id !in byId);
    // the file was saved with lines added
    e2.line += 5;
    updatePositionTexts(root, byId);
    assert(row.text == "25:1"d && root.child(0).child(0).text == "12:5"d && root.child(0).text == "app.d (2)"d);
}

unittest {
    // the lines of a file in an editor with unsaved changes
    dstring[] file = ["a"d, "b"d, "c"d, "d"d, "e"d];
    foreach (int i; 0 .. 5)
        assert(lineAfterEdits(i, file, file) == i);
    // two lines added after "a"
    dstring[] added = ["a"d, "x"d, "y"d, "b"d, "c"d, "d"d, "e"d];
    assert(lineAfterEdits(0, file, added) == 0 && lineAfterEdits(1, file, added) == 3);
    assert(lineAfterEdits(4, file, added) == 6);
    // "b" and "c" deleted: the line now at their place
    dstring[] deleted = ["a"d, "d"d, "e"d];
    assert(lineAfterEdits(3, file, deleted) == 1 && lineAfterEdits(4, file, deleted) == 2);
    assert(lineAfterEdits(1, file, deleted) == 1 && lineAfterEdits(2, file, deleted) == 1);
    // changed at both ends: the lines between are found by their text, the nearest one
    dstring[] both = ["x"d, "a"d, "b"d, "c"d, "d"d, "E"d, "c"d];
    assert(lineAfterEdits(1, file, both) == 2 && lineAfterEdits(2, file, both) == 3);
    // "d" deleted and lines added at the top: the line before the one that followed it
    assert(lineAfterEdits(3, file, ["x"d, "y"d, "z"d, "a"d, "b"d, "c"d, "e"d]) == 5);
    // gone: its text isn't there and the number of lines changed
    bool gone;
    assert(lineAfterEdits(1, file, deleted, gone) == 1 && gone);
    assert(lineAfterEdits(1, file, added, gone) == 3 && !gone);
    assert(lineAfterEdits(2, file, ["a"d, "b"d, "C"d, "d"d, "e"d], gone) == 2 && !gone);
    // two equal lines: the one at the line's place
    dstring[] twice = ["a"d, "s"d, "b"d, "s"d, "c"d];
    dstring[] moved = ["x"d, "y"d, "a"d, "s"d, "b"d, "s"d, "C"d];
    assert(lineAfterEdits(3, twice, moved) == 5);
    // its own line changed
    assert(lineAfterEdits(2, file, ["a"d, "b"d, "C"d, "d"d, "e"d]) == 2);
    // all deleted, the last lines deleted, a line the file doesn't have
    assert(lineAfterEdits(4, file, [""d]) == 0 && lineAfterEdits(4, file, ["a"d, "b"d]) == 1);
    assert(lineAfterEdits(9, file, file) == 4 && lineAfterEdits(3, null, ["a"d, "b"d]) == 1);
    assert(lineAfterEdits(3, file, null) == 0);
}
