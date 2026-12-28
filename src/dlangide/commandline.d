/// The command line of DlangIDE: `dlangide [--mcp[=stdio]] [workspace, project file or directory]`
module dlangide.commandline;

///
struct IDECommandLine {
    /// workspace, project file or directory to open; null: none
    string workspace;
    /// serve an AI agent on stdin and stdout (#807)
    bool mcp;
    /// null: the command line is fine
    string error;
}

/// `args`: without the program's name
IDECommandLine parseCommandLine(const(string)[] args) {
    import std.algorithm : startsWith;
    IDECommandLine res;
    foreach (arg; args) {
        if (arg == "--mcp" || arg == "--mcp=stdio")
            res.mcp = true;
        else if (arg.startsWith("--mcp"))
            res.error = "Unknown option " ~ arg ~ ". Supported: --mcp, --mcp=stdio";
        else if (!res.workspace)
            res.workspace = arg; // the first one only, as ever
    }
    return res;
}

unittest {
    assert(parseCommandLine([]) == IDECommandLine.init);
    assert(parseCommandLine(["a", "b"]) == IDECommandLine("a"));
    assert(parseCommandLine(["--mcp"]) == IDECommandLine(null, true));
    assert(parseCommandLine(["--mcp=stdio", "dir"]) == IDECommandLine("dir", true));
    assert(parseCommandLine(["dir", "--mcp"]) == IDECommandLine("dir", true));
    assert(parseCommandLine(["--mcp=http"]).error.length);
    assert(!parseCommandLine(["--mcp=http"]).mcp);
}
