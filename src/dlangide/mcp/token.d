/// The access token of the MCP server over HTTP (#807)
module dlangide.mcp.token;

/// the file's name in the user's own settings folder
enum string TOKEN_FILE = "mcp-token";

/// 32 random bytes from the system as text that is safe in a header or a command line
string randomText() {
    import std.digest : LetterCase, toHexString;
    ubyte[32] bytes;
    version (Windows) {
        import core.sys.windows.wincrypt;
        import std.exception : enforce;
        HCRYPTPROV provider;
        enforce(CryptAcquireContextW(&provider, null, null, PROV_RSA_FULL, CRYPT_VERIFYCONTEXT | CRYPT_SILENT),
            "Windows gives no random numbers");
        scope(exit) CryptReleaseContext(provider, 0);
        enforce(CryptGenRandom(provider, bytes.length, bytes.ptr), "Windows gives no random numbers");
    } else {
        import std.stdio : File;
        import std.exception : enforce;
        auto file = File("/dev/urandom", "rb");
        file.setvbuf(null, 2); // _IONBF: no more than needed
        enforce(file.rawRead(bytes[]).length == bytes.length, "/dev/urandom gives no random numbers");
    }
    return toHexString!(LetterCase.lower)(bytes[]).idup;
}

/// The token in `file`, which is created if it's missing, so that only the user can read it. Throws if that isn't possible
string accessToken(string file) {
    import core.thread : Thread;
    import core.time : msecs;
    import std.exception : enforce;
    import std.file : exists, mkdirRecurse;
    import std.path : dirName;
    mkdirRecurse(file.dirName);
    foreach (attempt; 0 .. 20) {
        if (!file.exists && createPrivate(file, randomText()))
            continue; // read below, as any other one
        string token = readToken(file);
        if (token)
            return token;
        Thread.sleep(50.msecs); // another IDE is writing it
    }
    enforce(false, file ~ " has no valid token. Delete it to get a new one");
    assert(false);
}

/// The token in `file` now, null if there is none: the user can have made a new one, also in another IDE
string currentToken(string file) {
    import core.thread : Thread;
    import core.time : msecs;
    foreach (attempt; 0 .. 5) {
        if (string token = readToken(file))
            return token;
        Thread.sleep(10.msecs); // Windows: also for a moment while the file is replaced
    }
    return null;
}

/// Puts a new token into `file` and returns it. Throws if that isn't possible
string newToken(string file) {
    import core.thread : Thread;
    import core.time : msecs;
    import std.conv : text;
    import std.exception : enforce;
    import std.file : exists, FileException, mkdirRecurse, remove, rename;
    import std.path : dirName;
    import std.process : thisProcessID;
    mkdirRecurse(file.dirName);
    string token = randomText();
    string part = text(file, ".", thisProcessID, ".tmp");
    if (part.exists) // of an IDE that ended in between
        remove(part);
    enforce(createPrivate(part, token), "Can't create " ~ part);
    scope(failure) if (part.exists) remove(part);
    for (int attempt; ; attempt++) {
        try {
            rename(part, file);
            return token;
        } catch (FileException e) { // Windows: another IDE reads the old one just now
            if (attempt >= 20)
                throw e;
            Thread.sleep(20.msecs);
        }
    }
}

/// null if the file is missing or there is no token in it
private string readToken(string file) {
    import std.algorithm : all;
    import std.ascii : isAlphaNum;
    import std.file : exists, FileException, getSize, read;
    import std.string : strip;
    try {
        if (!file.exists || getSize(file) > 1000)
            return null;
        version (Posix)
            makePrivate(file);
        string text = (cast(string)read(file)).strip;
        return text.length >= 32 && text.all!(c => isAlphaNum(c) || c == '-' || c == '_') ? text : null;
    } catch (FileException e) {
        return null; // the caller tries again
    }
}

/// also if the user has restored it from somewhere
version (Posix) private void makePrivate(string file) {
    import std.conv : octal;
    import std.file : getAttributes, setAttributes;
    immutable uint attributes = getAttributes(file);
    if (attributes & octal!77)
        setAttributes(file, attributes & octal!7700);
}

/// false if the file exists. Windows: in the user's own settings folder, which others can't read
private bool createPrivate(string file, string text) {
    import std.exception : enforce, errnoEnforce;
    version (Windows) {
        import core.sys.windows.windows;
        import std.utf : toUTF16z;
        import std.windows.syserror : wenforce;
        HANDLE handle = CreateFileW(file.toUTF16z, GENERIC_WRITE, 0, null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null);
        if (handle == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_EXISTS)
            return false;
        wenforce(handle != INVALID_HANDLE_VALUE, "Can't create " ~ file);
        scope(exit) CloseHandle(handle);
        DWORD written;
        wenforce(WriteFile(handle, text.ptr, cast(DWORD)text.length, &written, null), "Can't write " ~ file);
        enforce(written == text.length, "Can't write " ~ file);
    } else {
        import core.stdc.errno : EEXIST, errno;
        import core.sys.posix.fcntl : O_CREAT, O_EXCL, O_WRONLY, open;
        import core.sys.posix.unistd : close, write;
        import std.conv : octal;
        import std.string : toStringz;
        immutable int handle = open(file.toStringz, O_CREAT | O_EXCL | O_WRONLY, octal!600);
        if (handle < 0 && errno == EEXIST)
            return false;
        errnoEnforce(handle >= 0, "Can't create " ~ file);
        scope(exit) close(handle);
        errnoEnforce(write(handle, text.ptr, text.length) == text.length, "Can't write " ~ file);
    }
    return true;
}

unittest {
    import std.conv : octal, to;
    import std.exception : assertThrown;
    import std.file;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.range : walkLength;
    string dir = buildPath(tempDir, "dlangide-token-" ~ to!string(thisProcessID));
    mkdirRecurse(dir);
    scope(exit) rmdirRecurse(dir);
    string file = buildPath(dir, TOKEN_FILE);
    string token = accessToken(file);
    assert(token.length == 64 && accessToken(file) == token && randomText() != randomText());
    version (Posix) {
        assert((getAttributes(file) & octal!777) == octal!600);
        setAttributes(file, octal!644);
        assert(accessToken(file) == token && (getAttributes(file) & octal!777) == octal!600);
    }
    write(file, token ~ "\r\n"); // changed in an editor
    assert(accessToken(file) == token && !createPrivate(file, "x"));
    assert(currentToken(file) == token);
    string other = newToken(file);
    assert(other != token && currentToken(file) == other && accessToken(file) == other && dirEntries(dir, SpanMode.shallow).walkLength == 1);
    version (Posix)
        assert((getAttributes(file) & octal!777) == octal!600);
    token = other;
    write(file, "short");
    assert(readToken(file) is null);
    remove(file);
    assert(currentToken(file) is null && accessToken(file) != token && newToken(buildPath(dir, "new", TOKEN_FILE)).length == 64
        && accessToken(buildPath(dir, "other", TOKEN_FILE)).length == 64);
    assertThrown(accessToken(buildPath(file, TOKEN_FILE))); // a file instead of the folder
}
