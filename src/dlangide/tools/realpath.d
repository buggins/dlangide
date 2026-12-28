/// The path of a file or folder without symbolic links (the MCP server's check of file names, #807)
module dlangide.tools.realpath;

/// the absolute path of `path`, an existing file or folder, with all symbolic links (Windows: also junctions and short names)
/// resolved; null if it doesn't exist or can't be opened
string realPath(string path) {
    version (Windows) {
        import core.sys.windows.windows;
        import std.algorithm : startsWith;
        import std.utf : toUTF8, toUTF16z;
        HANDLE file = CreateFileW(path.toUTF16z, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS, null);
        if (file == INVALID_HANDLE_VALUE)
            return null;
        scope(exit) CloseHandle(file);
        wchar[] buffer = new wchar[1024];
        DWORD length = GetFinalPathNameByHandleW(file, buffer.ptr, cast(DWORD)buffer.length, 0);
        if (length > buffer.length) { // the size it needs
            buffer = new wchar[length];
            length = GetFinalPathNameByHandleW(file, buffer.ptr, cast(DWORD)buffer.length, 0);
        }
        if (!length || length > buffer.length)
            return null;
        string res = buffer[0 .. length].toUTF8;
        enum string UNC = `\\?\UNC\`;
        enum string LONG = `\\?\`;
        if (res.startsWith(UNC))
            return `\\` ~ res[UNC.length .. $];
        return res.startsWith(LONG) ? res[LONG.length .. $] : res;
    } else {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.string : fromStringz, toStringz;
        char* res = realpath(path.toStringz, null);
        if (!res)
            return null;
        scope(exit) free(res);
        return res.fromStringz.idup;
    }
}

version (Windows) {
    import core.sys.windows.basetsd : HANDLE;
    import core.sys.windows.windef : DWORD;
    // druntime declares it only for programs that need Windows Vista or later
    private extern (Windows) DWORD GetFinalPathNameByHandleW(HANDLE file, wchar* path, DWORD length, DWORD flags) nothrow @nogc;
}

unittest {
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : baseName, buildPath, dirName;
    import std.process : thisProcessID;
    string dir = buildPath(tempDir, "dlangide-realpath-" ~ thisProcessID.to!string);
    scope(exit) if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "real"));
    string file = buildPath(dir, "real", "a.d");
    write(file, "");
    string real_ = realPath(file);
    assert(real_ && real_.baseName == "a.d" && real_.dirName == realPath(buildPath(dir, "real")));
    assert(realPath(real_) == real_);
    assert(realPath(buildPath(dir, "missing.d")) is null);
    version (Posix) {
        import std.file : symlink;
        symlink(buildPath(dir, "real"), buildPath(dir, "link"));
        assert(realPath(buildPath(dir, "link", "a.d")) == real_);
    }
}
