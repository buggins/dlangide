module app;

import dlangui;
import std.stdio;
import std.conv;
import dlangide.ui.frame;
import dlangide.ui.commands;
import dlangide.workspace.workspace;
import dlangide.commandline;
import dlangide.workspace.settingsmerge : lockSettingsFile;
import dlangide.mcp.stdio;

static if(__VERSION__ > 2100)
{
    import std.logger;
}
else
{
    import std.experimental.logger;
}

mixin APP_ENTRY_POINT;

/// --log-file and --log-level (#850): returns why the file can't be written, null if there is no problem
private string startLog(ref IDECommandLine commandLine) {
    if (commandLine.logFile) {
        try {
            Log.setFileLogger(new File(commandLine.logFile, "w"));
        } catch (Exception e) {
            return "Can't write the log file: " ~ e.msg;
        }
    }
    if (commandLine.hasLogLevel)
        Log.setLogLevel(commandLine.logLevel);
    return null;
}

/// --settings-dir (#850): a folder without settings gets a copy of the user's, so that paths of compilers are known; returns what
/// is wrong with it, null if nothing is
private string prepareSettingsDir(ref string dir) {
    import std.file : dirEntries, exists, isDir, isFile, mkdirRecurse, SpanMode;
    import std.path : baseName, buildPath;
    dir = dir.toAbsolutePath;
    try {
        if (dir.exists && !dir.isDir)
            return "Not a folder: " ~ dir;
        mkdirRecurse(dir);
        if (buildPath(dir, "settings.json").exists)
            return null;
        // another IDE may do the same at this moment: it must not replace the settings after they were used here
        bool free;
        auto _ = lockSettingsFile(buildPath(dir, "settings.json"), true, free);
        string from = appDataPath(".dlangide");
        string presets = buildPath(from, "shortcuts");
        if (presets.exists && presets.isDir) {
            mkdirRecurse(buildPath(dir, "shortcuts"));
            foreach (e; dirEntries(presets, SpanMode.shallow))
                if (e.isFile)
                    copyNewFile(e.name, buildPath(dir, "shortcuts", e.name.baseName));
        }
        // settings.json last: without it, the next start goes on with an interrupted copy
        foreach (name; ["shortcuts.json", "settings.json"])
            copyNewFile(buildPath(from, name), buildPath(dir, name));
    } catch (Exception e) {
        return "Can't use the settings folder: " ~ e.msg;
    }
    return null;
}

/// a complete copy or none; nothing if there is no such file, or `to` exists
private void copyNewFile(string from, string to) {
    import std.conv : text;
    import std.file : copy, exists, remove, rename;
    import std.process : thisProcessID;
    if (!from.exists || to.exists)
        return;
    string part = text(to, ".", thisProcessID, ".tmp");
    scope(failure) if (part.exists) remove(part);
    copy(from, part);
    rename(part, to);
}

/// the log of the DCD library in debug builds: next to the file of --log-file, so that several IDEs don't share it
debug private string dcdLogFile(ref IDECommandLine commandLine) {
    return commandLine.logFile ? commandLine.logFile ~ ".dcd.log" : "dcd.log";
}

/// a workspace file that has to be created (#850)
private bool isNewWorkspace(string file) {
    import std.file : exists;
    return file.isWorkspaceFile && !file.exists;
}

/// returns why the new workspace `file` can't be created, null if it can or isn't new
private string checkNewWorkspace(string file) {
    import std.file : exists, isDir;
    import std.path : dirName;
    if (!file || !isNewWorkspace(file))
        return null;
    string dir = file.toAbsolutePath.dirName;
    return dir.exists && dir.isDir ? null : "The folder of the new workspace doesn't exist: " ~ dir;
}

/// on stderr; on Windows in a message box if there is none: the IDE has no console there
private void reportCommandLineError(string text) {
    version (Windows) {
        import core.sys.windows.windows : GetStdHandle, INVALID_HANDLE_VALUE, MB_ICONERROR, MB_OK, MessageBoxW, STD_ERROR_HANDLE;
        import std.utf : toUTF16z;
        auto handle = GetStdHandle(STD_ERROR_HANDLE);
        if (!handle || handle == INVALID_HANDLE_VALUE) {
            MessageBoxW(null, text.toUTF16z, "DlangIDE", MB_OK | MB_ICONERROR);
            return;
        }
    }
    stderr.writeln(text);
}

/// entry point for dlangui based application
extern (C) int UIAppMain(string[] args) {
    version (Windows) {
        // not as dlangui splits it: see splitWindowsCommandLine()
        import core.sys.windows.winbase : GetCommandLineW;
        import std.string : fromStringz;
        import std.utf : toUTF8;
        args = splitWindowsCommandLine(GetCommandLineW().fromStringz.toUTF8);
    }
    IDECommandLine commandLine = parseCommandLine(args.length ? args[1 .. $] : null);
    McpStreams mcpStreams;
    static if (BACKEND_CONSOLE)
        if (!commandLine.error && commandLine.mcpPort)
            commandLine.error = "--mcp isn't supported by the console version yet";
    if (!commandLine.error && commandLine.mcp) {
        static if (BACKEND_CONSOLE) {
            commandLine.error = "--mcp isn't supported by the console version: its user interface is on stdout";
        } else {
            try {
                mcpStreams = takeStdio(); // first of all: nothing else may write to stdout (#807)
            } catch (Exception e) { // reported below
                commandLine.error = "--mcp: " ~ e.msg;
            }
        }
    }
    if (!commandLine.error && commandLine.settingsDir) // before the log, which can be in this folder
        commandLine.error = prepareSettingsDir(commandLine.settingsDir);
    if (!commandLine.error)
        commandLine.error = startLog(commandLine);
    if (!commandLine.error)
        commandLine.error = checkNewWorkspace(commandLine.workspace);
    if (commandLine.error) {
        static if (BACKEND_CONSOLE)
            Platform.setInstance(null); // restores the terminal, which clears it
        reportCommandLineError("dlangide: " ~ commandLine.error ~ "\n\n" ~ COMMAND_LINE_HELP);
        return 2;
    }

    //debug(TestDMDTraceParser) {
    //    import dlangide.tools.d.dmdtrace;
    //    long start = currentTimeMillis;
    //    DMDTraceLogParser parser = parseDMDTraceLog("trace.log");
    //    if (parser) {
    //        Log.d("trace.log is parsed ok in ", currentTimeMillis - start, " seconds");
    //    }
    //}
    debug(TestParser) {
        import ddc.lexer.parser;
        runParserTests();
    }

    static if(__VERSION__ > 2100) {
        debug {
            sharedLog = cast(shared)new FileLogger(dcdLogFile(commandLine));
        } else {
            sharedLog = cast(shared)new NullLogger();
        }
    }
    else
    {
        debug {
            sharedLog = new FileLogger(dcdLogFile(commandLine));
        } else {
            sharedLog = new NullLogger();
        }
    }

    //version (Windows) {
    //    import derelict.lldb.lldbtest;
    //    runLldbTests();
    //}

    // embed non-standard resources listed in views/resources.list into executable
    embeddedResourceList.addResources(embedResourcesFromList!("resources.list")());

    Platform.instance.uiTheme = "ide_theme_default";
    // the icon of all windows: main window, dialogs, message boxes; SVG, rendered in each size the desktop uses (#560, #569)
    Platform.instance.defaultWindowIcon = "dlangide-logo";

    // you can override default hinting mode here
    //FontManager.hintingMode = HintingMode.Light;
    //FontManager.hintingMode = HintingMode.AutoHint;
    FontManager.hintingMode = HintingMode.Normal;
    //FontManager.hintingMode = HintingMode.Disabled;
    // you can override antialiasing setting here
    FontManager.minAnitialiasedFontSize = 0;
    /// set font gamma (1.0 is neutral, < 1.0 makes glyphs lighter, >1.0 makes glyphs bolder)
    FontManager.fontGamma = 1.0;
    // subpixel rendering: dlangui's default follows the system settings (ClearType on Windows, #529)
    version (USE_OPENGL) {
        FontManager.fontGamma = 0.9;
        FontManager.hintingMode = HintingMode.AutoHint;
    } else {
        version (USE_FREETYPE) {
            // you can turn on subpixel font rendering (ClearType) here
            FontManager.fontGamma = 0.8;
            //FontManager.subpixelRenderingMode = SubpixelRenderingMode.BGR; //SubpixelRenderingMode.None; //
            FontManager.hintingMode = HintingMode.AutoHint;
        }
    }

    //version(USE_WIN_DEBUG) {
    //    debuggerTest();
    //}
    //version(USE_GDB_DEBUG) {
    //    debuggerTestGDB();
    //}
    version(unittest) {
        return 0;
    } else {

        // create window
        Window window = Platform.instance.createWindow("Dlang IDE", null, WindowFlag.Resizable, 900, 730);

        //Widget w = new Widget();
        //pragma(msg, w.click.return_t, "", w.click.params_t);

        IDEFrame frame = new IDEFrame(window, commandLine.settingsDir);
        frame.startedByAgent = commandLine.mcp;
        frame.servesAgents = commandLine.mcp || commandLine.mcpPort;
        static if (BACKEND_GUI) {
            // the smallest window size the IDE is usable at, without window scrollbars for the toolbar row (#573):
            // dlangui limits a resizable window to the main widget's min size; in points, so it scales with the DPI
            // (console builds measure in cells)
            frame.minWidth(makePointSize(520)).minHeight(makePointSize(360));
        }

        // Open project, if it specified in command line
        if (commandLine.workspace)
        {
            string file = commandLine.workspace.toAbsolutePath;
            if (isNewWorkspace(file)) {
                frame.createWorkspaceFile(file);
            } else {
                Action a = ACTION_FILE_OPEN_WORKSPACE.clone();
                a.stringParam = file;
                frame.handleAction(a);
            }
            // Mark that workspace opened to prevent auto open
            frame.isOpenedWorkspace(true);
        }

        // open home screen tab
        if (!frame.isOpenedWorkspace)
            frame.showHomeScreen();
        // for testing: load workspace at startup
        //frame.openFileOrWorkspace(appendPath(exePath, "../workspaces/sample1/sample1.dlangidews"));

        // show window
        window.show();
        static if (BACKEND_GUI) {
            // show() measured the content with no width limit, where the tab bar reports all its tabs side by side,
            // and took that as the content's minimum size: with many files open, the content was laid out wider
            // than the window, with a window scrollbar (#773). The content needs only the frame's min size (the tab
            // bar puts tabs that don't fit into its "more" menu): window scrollbars appear only for a window
            // smaller than that, e.g. on a small screen. show() may have laid out the content at the old size
            // already (Win32: WM_SIZE), and a resize to the same size doesn't lay it out again: request a layout
            window.adjustWindowOrContentSize(frame.minWidth, frame.minHeight);
            frame.requestLayout();
        }
        // restore window state, size, position
        frame.restoreUIStateOnStartup();
        if (commandLine.mcp)
            frame.startMcpServer(mcpStreams, commandLine.mcpAllow);
        else if (commandLine.mcpPort)
            frame.startMcpServer(commandLine.mcpPort, commandLine.mcpAllow);

        //jsonTest();

        // run message loop
        return Platform.instance.enterMessageLoop();
    }
}

/*
version(USE_WIN_DEBUG) {
    void debuggerTest() {
        import ddebug.windows.windebug;
        WinDebugger debugger = new WinDebugger("test\\dmledit.exe", "");
        debugger.start();
    }
}

version(USE_GDB_DEBUG) {
    void debuggerTestGDB() {
        import ddebug.gdb.gdbinterface;
        import core.thread;
        Log.d("Testing GDB debugger");
        DebuggerBase debugger = new DebuggerBase();
        debugger.startDebugging("gdb", "test", [], "", delegate(ResponseCode code, string msg) {
                Log.d("startDebugging result: ", code, " : ", msg);
                //assert(code == ResponseCode.NotImplemented);
            });
        debugger.stop();
        destroy(debugger);

        // async

        debugger = new GDBInterface();
        DebuggerProxy proxy = new DebuggerProxy(debugger, delegate(Runnable runnable) {
                runnable();
            });
        Log.d("calling debugger.start()");
        debugger.start();
        Log.d("calling proxy.startDebugging()");
        proxy.startDebugging("gdb", "/home/lve/src/d/dlangide/test/gdbtest", ["param1", "param2"], "/home/lve/src/d/dlangide/test", delegate(ResponseCode code, string msg) {
                Log.d("startDebugging result: ", code, " : ", msg);
                //assert(code == ResponseCode.NotImplemented);
            });
        Thread.sleep(dur!"msecs"(200000));
        debugger.stop();
        Thread.sleep(dur!"msecs"(200000));
        destroy(debugger);
        Log.d("Testing of GDB debugger is finished");
    }
}
*/

unittest {
    void jsonTest() {
        import dlangui.core.settings;
        Setting s = new Setting();
        s["param1_ulong"] = cast(ulong)1543453u;
        s["param2_long"] = cast(long)-22934;
        s["param3_double"] = -39.123e-10;
        s["param4_string"] = "some string value";
        s["param5_bool_true"] = true;
        s["param6_bool_false"] = false;
        s["param7_null"] = new Setting();
        Setting a = new Setting();
        a[0] = cast(ulong)1u;
        a[1] = cast(long)-2;
        a[2] = 3.3;
        a[3] = "some string value";
        a[4] = true;
        a[5] = false;
        a[6] = new Setting();
        Setting mm = new Setting();
        mm["n"] = cast(ulong)5u;
        mm["name"] = "test";
        a[7] = mm;
        s["param8_array"] = a;
        Setting m = new Setting();
        m["aaa"] = "bbb";
        m["aaa2"] = cast(ulong)5u;
        m["aaa3"] = false;
        s["param9_object"] = m;
        s.save("test_file.json");

        Setting loaded = new Setting();
        loaded.load("test_file.json");
        loaded.save("test_file2.json");
    }

}
