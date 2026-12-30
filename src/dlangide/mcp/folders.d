/// The folders whose files an AI agent may read through the MCP server (#886)
module dlangide.mcp.folders;

import dlangide.tools.realpath : realPath;

/// Folders by their place on the disk: an agent that can write into a project can name any folder in dub.json, also that of a new
/// dependency, or put a symbolic link in place of a folder. So only those count that were there when the user opened the workspace
struct KnownFolders {
    /// without symbolic links
    private string[] _folders;
    /// for the user's own commands: all folders that exist
    bool isUnlimited;

    /// those that don't exist are left out
    void add(const(string)[] folders) {
        foreach (folder; folders)
            if (string real_ = folder.length ? realPath(folder) : null)
                if (!isKnown(real_))
                    _folders ~= real_;
    }

    /// `folder` exists and is one of these or in one, after following links
    bool contains(string folder) const {
        string real_ = folder.length ? realPath(folder) : null;
        return real_ && (isUnlimited || isKnown(real_));
    }

    private bool isKnown(string real_) const {
        import dlangide.ui.renamefolder : isInFolder;
        import std.algorithm : any;
        return _folders.any!(f => isInFolder(real_, f));
    }
}

/// what the symbol tools may read
struct McpSources {
    /// the D files of the workspace's projects
    string[] files;
    /// source folders, those of libraries and of the compilers
    string[] importPaths;
    /// D files of libraries that aren't in `importPaths`. Their folders must not get there: DCD would take their modules' names from
    /// their places, and offer them in the user's editor
    string[] libraryFiles;
    /// `importPaths` and the folders of the projects and libraries
    string[] folders;
    /// folders of the projects and libraries that are left out, without those in others of them
    string[] skippedFolders;
    /// all folders with files that may be read
    KnownFolders known;
}

unittest {
    import std.conv : to;
    import std.file;
    import std.path : buildPath;
    import std.process : thisProcessID;
    string root = buildPath(tempDir, "dlangide-known-folders-" ~ to!string(thisProcessID));
    scope(exit) if (root.exists) rmdirRecurse(root);
    foreach (dir; ["app/source", "library", "private/sub"])
        mkdirRecurse(buildPath(root, dir));
    KnownFolders known;
    assert(!known.contains(root));
    known.add([buildPath(root, "app"), buildPath(root, "library"), buildPath(root, "missing"), ""]);
    assert(known.contains(buildPath(root, "app")) && known.contains(buildPath(root, "app", "source")));
    assert(!known.contains(buildPath(root, "app", "..", "private")) && !known.contains(root) && !known.contains(""));
    mkdir(buildPath(root, "missing"));
    assert(!known.contains(buildPath(root, "missing"))); // it wasn't there
    KnownFolders more = known;
    more.add([buildPath(root, "private")]);
    assert(more.contains(buildPath(root, "private", "sub")) && !known.contains(buildPath(root, "private", "sub")));
    version (Posix) {
        symlink(buildPath(root, "private"), buildPath(root, "app", "link"));
        assert(!known.contains(buildPath(root, "app", "link")) && !known.contains(buildPath(root, "app", "link", "sub")));
        // a known folder that was replaced
        rmdir(buildPath(root, "library"));
        symlink(buildPath(root, "private"), buildPath(root, "library"));
        assert(!known.contains(buildPath(root, "library")));
    }
}
