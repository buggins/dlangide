/// The command line of DlangIDE, see COMMAND_LINE_HELP
module dlangide.commandline;

import dlangide.mcp.server : McpAccess, readMcpAccess;
import dlangui.core.logger : LogLevel;

/// follows the message about a wrong command line
immutable string COMMAND_LINE_HELP = "Usage: dlangide [options] [workspace, project file or folder]\n"
    ~ "  --mcp               serve an AI agent on stdin and stdout\n"
    ~ "  --mcp=localhost:<port>  serve AI agents of this computer over HTTP\n"
    ~ "  --mcp-allow=<what>  read: the agent can't build or run anything; build: it can't change files; edit: as the preferences allow\n"
    ~ "  --log-file=<file>   write the log to this file\n"
    ~ "  --log-level=<level> error, warn, info, debug or trace\n"
    ~ "  --settings-dir=<folder> use the settings in this folder; one without settings gets a copy of yours\n"
    ~ "A workspace file (.dlangidews) that doesn't exist is created.";

///
struct IDECommandLine {
    /// workspace, project file or directory to open; null: none
    string workspace;
    /// serve an AI agent on stdin and stdout (#807)
    bool mcp;
    /// serve AI agents over HTTP at this port of localhost; 0: don't
    ushort mcpPort;
    /// the most the agent can do, also if the preferences allow more
    McpAccess mcpAllow = McpAccess.max;
    /// null: the user's settings
    string settingsDir;
    /// null: the default log
    string logFile;
    /// used if `hasLogLevel`
    LogLevel logLevel;
    bool hasLogLevel;
    /// null: the command line is fine
    string error;
}

/// Splits the command line of a Windows program, the program's name included. A quote only begins or ends a part with spaces,
/// also inside an argument: `--log-file="C:\My Logs\a.log"`. Windows' own rules (CommandLineToArgvW) also read `\"` as a quote,
/// but Explorer passes the folder of a drive as `"D:\"`, and no argument of the IDE has quotes. (dlangui 0.32 loses the text
/// before a quote, and characters that aren't in the ANSI code page: dlangui #1511)
string[] splitWindowsCommandLine(string line) {
    string[] res;
    string arg;
    bool inQuotes, inArgument;
    foreach (char ch; line) {
        if (ch == '"') {
            inQuotes = !inQuotes;
            inArgument = true; // "" is an argument, too
        } else if (!inQuotes && (ch == ' ' || ch == '\t')) {
            if (inArgument)
                res ~= arg;
            arg = null;
            inArgument = false;
        } else {
            arg ~= ch;
            inArgument = true;
        }
    }
    if (inArgument)
        res ~= arg;
    return res;
}

unittest {
    assert(splitWindowsCommandLine(`"C:\Program Files\dlangide.exe" "D:\" --mcp`) == [`C:\Program Files\dlangide.exe`, `D:\`, "--mcp"]);
    assert(splitWindowsCommandLine(`a.exe  --log-file="C:\My Logs\п.log"  C:\p\ `) == ["a.exe", `--log-file=C:\My Logs\п.log`, `C:\p\`]);
    assert(splitWindowsCommandLine(`a.exe "" "b`) == ["a.exe", "", "b"] && splitWindowsCommandLine("") == []);
}

/// `args`: without the program's name
IDECommandLine parseCommandLine(const(string)[] args) {
    import std.algorithm : findSplit, min, startsWith;
    IDECommandLine res;
    bool hasAllow;
    foreach (arg; args) {
        if (!arg.startsWith("-") || arg.startsWith("-psn_")) { // macOS adds -psn_... when Finder starts a program
            if (!res.workspace && !arg.startsWith("-"))
                res.workspace = arg; // the first one only, as ever
            continue;
        }
        auto parts = arg.findSplit("=");
        string value = parts[2];
        switch (parts[0]) {
            case "--mcp":
                if (!parts[1].length || value == "stdio")
                    res.mcp = true;
                else if (!readLocalPort(value, res.mcpPort))
                    res.error = "Unknown option " ~ arg ~ ". Supported: --mcp, --mcp=stdio, --mcp=localhost:<port>";
                if (res.mcp && res.mcpPort)
                    res.error = "Only one of --mcp and --mcp=localhost:<port> is possible";
                break;
            case "--mcp-allow":
                hasAllow = true;
                McpAccess allow;
                if (!readMcpAccess(value, allow))
                    res.error = "--mcp-allow must be read, build or edit";
                res.mcpAllow = min(res.mcpAllow, allow); // given twice: the lower one
                break;
            case "--log-file":
                if (value.length)
                    res.logFile = value;
                else
                    res.error = "The file is missing: --log-file=<file>";
                break;
            case "--settings-dir":
                if (value.length)
                    res.settingsDir = value;
                else
                    res.error = "The folder is missing: --settings-dir=<folder>";
                break;
            case "--log-level":
                res.hasLogLevel = readLogLevel(value, res.logLevel);
                if (!res.hasLogLevel)
                    res.error = "--log-level must be error, warn, info, debug or trace";
                break;
            default:
                res.error = "Unknown option " ~ arg;
                break;
        }
        if (res.error)
            return res;
    }
    if (hasAllow && !res.mcp && !res.mcpPort)
        res.error = "--mcp-allow is for --mcp";
    return res;
}

/// `localhost:` and a number from 1 to 65535
private bool readLocalPort(string address, ref ushort port) {
    import std.algorithm : all, startsWith;
    import std.ascii : isDigit;
    import std.conv : to;
    enum HOST = "localhost:";
    string number = address.startsWith(HOST) ? address[HOST.length .. $] : null;
    if (!number.length || number.length > 5 || !number.all!isDigit || number.to!uint == 0 || number.to!uint > ushort.max)
        return false;
    port = number.to!ushort;
    return true;
}

private bool readLogLevel(string name, out LogLevel level) {
    switch (name) with (LogLevel) {
        case "error": level = Error; return true;
        case "warn": level = Warn; return true;
        case "info": level = Info; return true;
        case "debug": level = Debug; return true;
        case "trace": level = Trace; return true;
        default: return false;
    }
}

unittest {
    import std.algorithm : canFind;
    static IDECommandLine line(string workspace, bool mcp = false) {
        IDECommandLine res;
        res.workspace = workspace;
        res.mcp = mcp;
        return res;
    }
    assert(parseCommandLine([]) == IDECommandLine.init);
    assert(parseCommandLine(["a", "b"]) == line("a"));
    assert(parseCommandLine(["--mcp"]) == line(null, true));
    assert(parseCommandLine(["--mcp=stdio", "dir"]) == line("dir", true));
    assert(parseCommandLine(["dir", "--mcp"]) == line("dir", true));
    assert(parseCommandLine(["-psn_0_12345", "dir"]) == line("dir"));
    IDECommandLine http = parseCommandLine(["dir", "--mcp=localhost:8765", "--mcp-allow=read"]);
    assert(!http.error && !http.mcp && http.mcpPort == 8765 && http.mcpAllow == McpAccess.read);
    assert(parseCommandLine(["--mcp=localhost:65535"]).mcpPort == 65_535);
    foreach (both; [["--mcp", "--mcp=localhost:1"], ["--mcp=localhost:1", "--mcp=stdio"]])
        assert(parseCommandLine(both).error);
    foreach (wrong; ["--mcp=localhost", "--mcp=localhost:", "--mcp=localhost:0", "--mcp=localhost:65536", "--mcp=localhost:1x", "--mcp=localhost:-1", "--mcp=0.0.0.0:1", "--mcp=1",
            "--mcp=http", "--mcp=", "--mcpx", "--mcp-allow", "--mcp-allow=all", "--mcp-allow=read", "--log-file", "--log-file=", "--log-level", "--log-level=loud", "--settings-dir=", "-x", "--help"]) {
        IDECommandLine res = parseCommandLine([wrong, "dir"]);
        assert(res.error.length && !res.mcp && !res.hasLogLevel, wrong);
    }
    assert(parseCommandLine(["--what"]).error.canFind("--what"));

    assert(parseCommandLine(["--settings-dir=s", "dir"]).settingsDir == "s");
    assert(parseCommandLine(["--mcp"]).mcpAllow == McpAccess.edit); // as the preferences allow
    assert(parseCommandLine(["--mcp", "--mcp-allow=edit", "--mcp-allow=build"]).mcpAllow == McpAccess.build);
    IDECommandLine allow = parseCommandLine(["--mcp-allow=read", "--mcp"]);
    assert(!allow.error && allow.mcp && allow.mcpAllow == McpAccess.read);
    foreach (args; [["--mcp", "--mcp-allow=read", "--mcp-allow=build"], ["--mcp", "--mcp-allow=build", "--mcp-allow=read"]])
        assert(parseCommandLine(args).mcpAllow == McpAccess.read);
    IDECommandLine log = parseCommandLine(["--log-file=a=b.log", "--log-level=trace", "dir"]);
    assert(!log.error && log.logFile == "a=b.log" && log.hasLogLevel && log.logLevel == LogLevel.Trace && log.workspace == "dir");
}
