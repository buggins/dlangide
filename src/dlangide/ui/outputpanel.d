module dlangide.ui.outputpanel;

import dlangui;
import dlangide.workspace.workspace;
import dlangide.workspace.project;
import dlangide.ui.errorspanel;
import dlangide.ui.frame;
import dlangide.ui.terminal;

import std.utf;
import std.regex;
import std.algorithm : startsWith;
import std.string;

//static if (BACKEND_CONSOLE) {
//    enum ENABLE_INTERNAL_TERMINAL = true;
//} else {
    // Windows: a pseudo console (ConPTY, Windows 10 1809+); without it the terminal has no device (#507)
    enum ENABLE_INTERNAL_TERMINAL = true;
//}

enum ENABLE_INTERNAL_TERMINAL_TEST = false;

/// event listener to navigate by error/warning position
interface CompilerLogIssueClickHandler {
    bool onCompilerLogIssueClick(dstring projectname, dstring filename, int line, int column, ColumnUnit columnUnit);
}

class ErrorPosition {
    dstring projectname;
    dstring filename;
    int line;
    int pos;
    ColumnUnit columnUnit;
    this(dstring pname, dstring fn, int l, int p, ColumnUnit unit) {
        projectname = pname;
        filename = fn;
        line = l;
        pos = p;
        columnUnit = unit;
    }
}

/// Log widget with parsing of compiler output
class CompilerLogWidget : LogWidget {

    Signal!CompilerLogIssueClickHandler compilerLogIssueClickHandler;

    protected string _baseDirectory;
    @property string baseDirectory() { return _baseDirectory; }
    @property void baseDirectory(string dir) { _baseDirectory = dir; }

    /// forward to super c'tor
    this(string ID) {
        super(ID);
        _hscrollbarMode = ScrollBarMode.Auto;
        _vscrollbarMode = ScrollBarMode.Auto;
    }

    protected uint _filenameColor = 0x0000C0;
    protected uint _errorColor = 0xFF0000;
    protected uint _warningColor = 0x606000;
    protected uint _deprecationColor = 0x802040;

    /// handle theme change: e.g. reload some themed resources
    override void onThemeChanged() {
        super.onThemeChanged();
        _filenameColor = style.customColor("build_log_filename_color", 0x0000C0);
        _errorColor = style.customColor("build_log_error_color", 0xFF0000);
        _warningColor = style.customColor("build_log_warning_color", 0x606000);
        _deprecationColor = style.customColor("build_log_deprecation_color", 0x802040);
    }

    /** 
    Custom text color and style highlight (using text highlight) support.

    Return null if no syntax highlight required for line.
    */
    override protected CustomCharProps[] handleCustomLineHighlight(int line, dstring txt, ref CustomCharProps[] buf) {
        auto parsed = parseBuildLogMessage(txt);
        uint defColor = textColor;
        uint flags = 0;
        if (!parsed.isNull) {
            if (buf.length < txt.length)
                buf.length = txt.length;
            CustomCharProps[] colors = buf[0..txt.length];
            uint kindColor;
            final switch (parsed.get.kind) {
                case BuildIssueKind.error: kindColor = _errorColor; break;
                case BuildIssueKind.warning: kindColor = _warningColor; break;
                case BuildIssueKind.deprecation: kindColor = _deprecationColor; break;
            }
            foreach (i, ref color; colors) {
                immutable bool position = i + 1 < parsed.get.kindStart; // "app.d(12,5):", without the space after it
                color.color = position ? _filenameColor : kindColor;
                color.textFlags = position ? TextFlag.Underline : 0;
            }
            return colors;
        } else if (txt.startsWith("Building ")) {
            CustomCharProps[] colors = new CustomCharProps[txt.length];
            uint cl = defColor;
            for (int i = 0; i < txt.length; i++) {
                dstring rest = txt[i..$];
                if (i == 9) {
                    cl = _filenameColor;
                    flags = TextFlag.Underline;
                } else if (rest.startsWith(" configuration"d)) {
                    cl = defColor;
                    flags = 0;
                }
                colors[i].color = cl;
                colors[i].textFlags = flags;
            }
            return colors;
        } else if ((txt.startsWith("Performing ") && txt.indexOf(" build using ") > 0)
                   || txt.startsWith("Upgrading project in ")
                   ) {
            CustomCharProps[] colors = new CustomCharProps[txt.length];
            uint cl = defColor;
            flags |= TextFlag.Underline;
            for (int i = 0; i < txt.length; i++) {
                colors[i].color = cl;
                colors[i].textFlags = flags;
            }
            return colors;
        } else if (txt.indexOf(": building configuration ") > 0) {
            CustomCharProps[] colors = new CustomCharProps[txt.length];
            uint cl = _filenameColor;
            flags |= TextFlag.Underline;
            for (int i = 0; i < txt.length; i++) {
                dstring rest = txt[i..$];
                if (rest.startsWith(": building configuration "d)) {
                    //cl = defColor;
                    flags &= ~TextFlag.Underline;
                }
                colors[i].color = cl;
                colors[i].textFlags = flags;
            }
            return colors;
        }
        return null;
    }

    ErrorPosition errorFromLine(int line) {
        if (line >= this.content.length || line < 0)
            return null; // invalid line number
        auto logLine = this.content.line(line);

        //src\tetris.d(49): Error: found 'return' when expecting ';' following statement

        auto parsed = parseBuildLogMessage(logLine);
        if (!parsed.isNull) {
            import std.conv : to;
            BuildLogMessage message = parsed.get;
            dstring filename = message.filename;
            dstring projectname = findProjectForLine(line).to!dstring;
            if (filename.startsWith("../") || filename.startsWith("..\\")) {
                import dlangui.core.types : toUTF8;
                string fn = filename.toUTF8;
                resolveRelativePath(fn, line);
                filename = fn.toUTF32;
            }
            return new ErrorPosition(projectname, filename, message.line, message.column, message.columnUnit);
        }
    
        return null;
    }

    /// all errors, warnings and deprecations in the log; relative file names are resolved against baseDirectory;
    /// `targets`: the packages dub names
    BuildIssue[] collectIssues(out DubTargets targets) {
        BuildIssue[] res;
        dstring target;
        for (int i = 0; i < _content.length; i++) {
            if (BuildIssue issue = parseBuildIssue(_content[i], _baseDirectory)) {
                if (target.length)
                    issue.targets = [target];
                res ~= issue;
                continue;
            }
            DubTargetLine line = parseDubTargetLine(_content[i]);
            if (!line.target.length)
                continue;
            if (line.upToDate) {
                targets.upToDate ~= line.target;
            } else {
                targets.built ~= line.target;
                target = line.target;
            }
        }
        return res;
    }

    //dlangui ~master: building configuration "default"...
    string findProjectForLine(int line) {
        for (int i = line - 1; i >= 0; i--) {
            dstring s = _content[i];
            int p = cast(int)s.indexOf(": building configuration "d);
            if (p >= 0) {
                int p0 = cast(int)s.indexOf(" ");
                if (p0 > 0 && p0 < p) {
                    import dlangui.core.types : toUTF8;
                    return s[0 .. p0].toUTF8;
                }
            }
        }
        return null;
    }
    
    void resolveRelativePath(ref string path, int line) {
        import std.path : absolutePath;
        Log.d("resolveRelativePath ", path);
        string prjName = findProjectForLine(line);
        if (prjName) {
            Log.d("Error is in project ", prjName);
        }
        string base = _baseDirectory;
        if (!base)
            path = absolutePath(path, base);
        else
            path = absolutePath(path);
        Log.d("converted to absolute path: ", path);
    }
    ///
    override bool onMouseEvent(MouseEvent event) {

        if (event.action == MouseAction.ButtonDown && event.button == MouseButton.Left) {
            super.onMouseEvent(event);

            auto errorPos = errorFromLine(_caretPos.line);
            if (errorPos) {
                if (compilerLogIssueClickHandler.assigned) {
                    compilerLogIssueClickHandler(errorPos.projectname, errorPos.filename, errorPos.line, errorPos.pos,
                            errorPos.columnUnit);
                }
            }
            return false;
        }
        return super.onMouseEvent(event);
    }
}

///
class OutputPanel : DockWindow {

    Signal!CompilerLogIssueClickHandler compilerLogIssueClickHandler;

    protected CompilerLogWidget _logWidget;
    protected TerminalWidget _terminalWidget;

    TabWidget _tabs;

    @property TabWidget getTabs() { return _tabs;}

    /// errors and warnings in the compiler log (see CompilerLogWidget.collectIssues)
    BuildIssue[] compilerLogIssues(out DubTargets targets) {
        return _logWidget ? _logWidget.collectIssues(targets) : null;
    }

    /// the text of the compiler log
    @property dstring compilerLogText() {
        return _logWidget ? _logWidget.text : null;
    }

    /// the last line of the compiler log that isn't empty
    @property dstring lastLogLine() {
        import std.string : strip;
        if (!_logWidget)
            return null;
        for (int i = _logWidget.content.length - 1; i >= 0; i--) {
            dstring line = _logWidget.content.line(i).strip;
            if (line.length)
                return line;
        }
        return null;
    }

    void setLogWidgetBaseDirectory(string baseDir) {
        _logWidget.baseDirectory = baseDir;
    }

    void activateLogTab() {
        ensureLogVisible();
        _tabs.selectTab("logwidget");
    }

    void activateTerminalTab(bool clear = false) {
        static if (ENABLE_INTERNAL_TERMINAL) {
            ensureLogVisible();
            _tabs.selectTab("TERMINAL");
            if (clear)
                _terminalWidget.resetTerminal();
        }
    }

    this(string id) {
        _showCloseButton = false;
        dockAlignment = DockAlignment.Bottom;
        super(id);
    }

    /// terminal device for Console tab
    @property string terminalDeviceName() {
        static if (ENABLE_INTERNAL_TERMINAL) {
            if (_terminalWidget)
                return _terminalWidget.deviceName;
        }
        return null;
    }

    /// `handler` gets what programs print in the Console tab's terminal, in the UI thread; null: nothing does
    void setTerminalOutputHandler(void delegate(string data) handler) {
        static if (ENABLE_INTERNAL_TERMINAL) {
            if (_terminalWidget)
                _terminalWidget.onOutput = handler;
        }
    }

    /// restores the mode of the Console tab's terminal (echo, line editing etc.) before a program starts; the output handler
    /// was for the program before
    void resetTerminalMode() {
        setTerminalOutputHandler(null);
        static if (ENABLE_INTERNAL_TERMINAL) {
            if (_terminalWidget)
                _terminalWidget.resetMode();
        }
    }

    void onTabClose(string tabId) {
        Log.d("OutputPanel onTabClose ", tabId);
        // the Breakpoints tab (#78), the Errors tab (#27), the References tab (#747) and the Call Tree tab (#757; their
        // destructors cancel running searches)
        if (tabId == "search" || tabId == "breakpoints" || tabId == ErrorsWidget.ID || tabId == "references"
                || tabId == "calltree") {
            _tabs.removeTab(tabId);
        }
    }

    bool onCloseButton(Widget source) {
        visibility = Visibility.Gone;
        return true;
    }

    override protected Widget createBodyWidget() {
        layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tabs = new TabWidget("OutputPanelTabs", Align.Bottom);
        //_tabs.setStyles(STYLE_DOCK_HOST_BODY, STYLE_TAB_UP_DARK, STYLE_TAB_UP_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT);
        _tabs.setStyles(STYLE_DOCK_WINDOW, STYLE_TAB_DOWN_DARK, STYLE_TAB_DOWN_BUTTON_DARK, STYLE_TAB_UP_BUTTON_DARK_TEXT, STYLE_DOCK_HOST_BODY);
        _tabs.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tabs.tabHost.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _tabs.tabClose = &onTabClose;
        _tabs.tabControl.moreButtonIcon = "close";
        _tabs.tabControl.enableMoreButton = true;
        _tabs.tabControl.autoMoreButtonMenu = false;
        _tabs.tabControl.moreButtonClick = &onCloseButton;

        _logWidget = new CompilerLogWidget("logwidget");
        _logWidget.readOnly = true;
        _logWidget.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        _logWidget.compilerLogIssueClickHandler = &onIssueClick;
        _logWidget.styleId = "EDIT_BOX_NO_FRAME";

        //_tabs.tabHost.styleId = STYLE_DOCK_WINDOW_BODY;
        _tabs.addTab(_logWidget, UIString.fromId("OUTPUT_TAB_COMPILER_LOG"c), null, false);
        _tabs.selectTab("logwidget");

        static if (ENABLE_INTERNAL_TERMINAL) {
            _terminalWidget = new TerminalWidget("TERMINAL");
            _terminalWidget.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
            // mago-mi runs the debugged program in the terminal only if it and its agent support pseudo consoles: shown
            // when mago-mi opens the terminal's pipes (#508)
            _terminalWidget.onDebuggerConsoleOpened = delegate() { activateTerminalTab(true); };
            _tabs.addTab(_terminalWidget, UIString.fromId("OUTPUT_TAB_OUTPUT"c));
        }
        static if (ENABLE_INTERNAL_TERMINAL_TEST) {
            _terminalWidget.write("Hello\nSecond line\nTest\n"d);
            _terminalWidget.write("SomeString 123456789\rAwesomeString\n"d); // test \r
            // testing tabs
            _terminalWidget.write("id\tname\tdescription\n"d);
            _terminalWidget.write("1\tFoo\tFoo line\n"d);
            _terminalWidget.write("2\tBar\tBar line\n"d);
            _terminalWidget.write("3\tFoobar\tFoo bar line\n"d);
            _terminalWidget.write("\n\n\n"d);
            // testing line wrapping
            _terminalWidget.write("Testing very long line. Юникод. Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum.\n"c);
            // testing cursor position changes
            _terminalWidget.write("\x1b[4;4HCURSOR(4,4)\x1b[HHOME\x1b[B*A\x1b[B*B\x1b[5C\x1b[D***\x1b[A*UP\x1b[3B*DOWN"d);
            //_terminalWidget.write("\x1b[Jerased down"d);
            //_terminalWidget.write("\x1b[1Jerased up"d);
            //_terminalWidget.write("\x1b[2Jerased screen"d);
            //_terminalWidget.write("\x1b[Kerased eol"d);
            //_terminalWidget.write("\x1b[1Kerased bol"d);
            //_terminalWidget.write("\x1b[2Kerased line"d);
            //_terminalWidget.write("Юникод Unicode"d);
            _terminalWidget.write("\x1b[34;45m blue on magenta "d);
            _terminalWidget.write("\x1b[31;46m red on cyan "d);
            //_terminalWidget.write("\x1b[2Jerased screen"d);
            //TerminalDevice term = new TerminalDevice();
            //if (!term.create()) {
            //    Log.e("Cannot create terminal device");
            //}
            _terminalWidget.write("\n\n\n\nDevice: "d ~ toUTF32(_terminalWidget.deviceName));
            _terminalWidget.write("\x1b[0m\nnormal text\n"d);
        }
        return _tabs;
    }

    override protected void initialize() {
        
        //styleId = STYLE_DOCK_WINDOW;
        styleId = null;
        _bodyWidget = createBodyWidget();
        //_bodyWidget.styleId = STYLE_DOCK_WINDOW_BODY;
        addChild(_bodyWidget);
    }

    //TODO: Refactor OutputPanel to expose CompilerLogWidget

    void ensureLogVisible() {
        if (visibility == Visibility.Gone) {
            visibility = Visibility.Visible;
            parent.layout(parent.pos);
        }
    }

    /// `show`: also if the panel or the log's tab was closed; an automatic build doesn't open them (#784)
    void appendText(string category, dstring msg, bool show = true) {
        if (show)
            ensureLogVisible();
        _logWidget.appendText(msg);
    }

    void logLine(string category, dstring msg) {
        appendText(category, msg ~ "\n");
    }

    void logLine(dstring msg) {
        logLine(null, msg);
    }

    void logLine(string category, string msg) {
        appendText(category, toUTF32(msg ~ "\n"));
    }

    void logLine(string msg) {
        logLine(null, msg);
    }

    void clear(string category = null) {
        _logWidget.text = ""d;
    }

    private bool onIssueClick(dstring projectname, dstring fn, int line, int column, ColumnUnit columnUnit)
    {
        if (compilerLogIssueClickHandler.assigned) {
            compilerLogIssueClickHandler(projectname, fn, line, column, columnUnit);
        }

        return true;
    }
}
