/// Looks for programs named in the preferences or in PATH
module dlangide.tools.executables;

/// true if `name`, a path or the name of a program in PATH, exists
bool executableExists(string name) {
    import std.file : exists, isFile;
    import std.path : baseName;
    import dlangui.core.files : findExecutablePath;
    if (!name.length)
        return false;
    if (name.baseName == name)
        return findExecutablePath(name) !is null;
    version (Windows)
        if (exists(name ~ ".exe"))
            return true;
    return exists(name) && isFile(name);
}

/// the path of a program from the preferences, a path or a name in PATH; null if it doesn't exist
string toolPath(string executable) {
    import dlangui.core.files : findExecutablePath;
    if (!executableExists(executable))
        return null;
    string path = findExecutablePath(executable);
    return path ? path : executable;
}

/// The compiler for projects with the compiler "default"; null: DUB chooses one. `preferences`: the executables of DMD and the
/// others in their order, a path or the name in PATH. `dubFindsOne`: DUB has one without the preferences
string defaultCompiler(string[] preferences, bool delegate(string executable) exists, bool delegate() dubFindsOne) {
    // DUB tries dmd first: the DMD from the preferences if it was set (#364)
    immutable string dmd = preferences[0] == "dmd" ? null : preferences[0];
    if ((dmd && exists(dmd)) || dubFindsOne())
        return dmd;
    // the first one from the preferences that exists (#860)
    foreach (executable; preferences) {
        // its path: a compiler in the IDE's folder isn't in DUB's PATH
        if (exists(executable))
            return toolPath(executable);
    }
    return dmd;
}

/// ditto, with the programs of this system, the DUB from the preferences and the settings in `projectFolder`. Asked for each
/// completion, and PATH can have many slow folders: an answer is used for 10 seconds
string defaultCompiler(string[] preferences, string dub, string projectFolder) {
    import core.time : MonoTime, seconds;
    static struct Answer {
        string[] preferences;
        string dub;
        string projectFolder;
        string compiler;
        MonoTime time;
    }
    static Answer last;
    immutable now = MonoTime.currTime;
    if (last.preferences != preferences || last.dub != dub || last.projectFolder != projectFolder
            || now - last.time > 10.seconds) {
        string compiler = defaultCompiler(preferences, name => executableExists(name),
            () => dubFindsCompiler(toolPath(dub), projectFolder));
        last = Answer(preferences.dup, dub, projectFolder, compiler, now);
    }
    return last.compiler;
}

/// true if DUB finds a compiler without `--compiler`; `dub`: the path of its executable, or null
private bool dubFindsCompiler(string dub, string projectFolder = null) {
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : any;
    import std.path : buildPath, dirName, pathSeparator;
    import std.process : environment;
    string[] folders;
    foreach (folder; environment.get("PATH").splitter(pathSeparator))
        if (folder.length)
            folders ~= folder;
    if (dub) {
        dub = realPathOf(dub);
        folders ~= dub.dirName;
    }
    // a path, or a name that DUB finds: it ignores others
    string dc = environment.get("DC");
    if (dc.length && (dc != baseNameOf(dc) ? isProgram(dc) : folders.any!(folder => isProgram(buildPath(folder, dc)))))
        return true;
    foreach (name; ["dmd", "gdc", "gdmd", "ldc2", "ldmd2"])
        if (folders.any!(folder => isProgram(buildPath(folder, name))))
            return true;
    if (projectFolder.length && setsCompiler(buildPath(projectFolder, "dub.settings.json")))
        return true;
    return dubSettingsFiles(dub).any!setsCompiler;
}

private string baseNameOf(string path) {
    import std.path : baseName;
    return path.baseName;
}

/// DUB looks beside the file a link points to
private string realPathOf(string path) {
    version (Posix) {
        import dlangide.tools.realpath : realPath;
        string res = realPath(path);
        return res ? res : path;
    } else {
        return path;
    }
}

private bool isProgram(string path) {
    import std.file : exists, isFile;
    version (Windows)
        if (exists(path ~ ".exe"))
            return true;
    return exists(path) && isFile(path);
}

/// The program that DUB takes if no compiler is named; null if it isn't found. As `determineDefaultCompiler()` in DUB: the variable
/// `DC`, else `defaultCompiler` in its settings, else a known one; beside DUB first, then in `PATH`
string compilerOfDub(string dub, string projectFolder) {
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : startsWith;
    import std.path : buildNormalizedPath, buildPath, dirName, expandTilde, isAbsolute, pathSeparator;
    import std.process : environment;
    string beside = dub.length ? realPathOf(dub).dirName : null;
    string name = environment.get("DC");
    if (!name.length) {
        foreach (file; dubSettingsFiles(dub.length ? realPathOf(dub) : null) ~ buildPath(projectFolder, "dub.settings.json"))
            if (string value = compilerIn(file)) // a later file counts more
                name = value;
        name = name.expandTilde;
    }
    static string programIn(string folder, string name) {
        string path = buildPath(folder, name);
        return isProgram(path) ? path : null;
    }
    enum string BESIDE = "$DUB_BINARY_PATH";
    if (name.startsWith(BESIDE))
        name = buildNormalizedPath(beside ~ name[BESIDE.length .. $]);
    if (name.isAbsolute)
        return isProgram(name) ? name : null;
    static immutable string[] KNOWN = ["dmd", "gdc", "gdmd", "ldc2", "ldmd2"];
    if (beside.length)
        foreach (n; name.length ? [name] : KNOWN)
            if (string path = programIn(beside, n))
                return path;
    if (name.length)
        foreach (folder; environment.get("PATH").splitter(pathSeparator))
            if (folder.length)
                if (string path = programIn(folder, name))
                    return path;
    foreach (folder; environment.get("PATH").splitter(pathSeparator))
        if (folder.length)
            foreach (n; KNOWN)
                if (string path = programIn(folder, n))
                    return path;
    return null;
}

/// `defaultCompiler` in one of DUB's settings files, null if it isn't there
private string compilerIn(string settingsFile) {
    import std.array : replace;
    import std.file : exists, readText;
    import std.regex : matchFirst, regex;
    try {
        if (!exists(settingsFile))
            return null;
        // JSON with comments, as in setsCompiler()
        auto m = readText(settingsFile).matchFirst(regex(`"defaultCompiler"\s*:\s*"([^"]+)"`));
        return m ? m[1].replace(`\\`, `\`) : null;
    } catch (Exception e) { // DUB reports it itself
        return null;
    }
}

/// where DUB reads its settings, without those of a project; a later one counts more
private string[] dubSettingsFiles(string dub) {
    import std.path : buildNormalizedPath, dirName;
    import std.process : environment;
    string[] folders;
    string besideDub = dub ? buildNormalizedPath(dub.dirName, "..", "etc", "dub") : null;
    string home = environment.get("DUB_HOME");
    if (!home.length && environment.get("DPATH").length)
        home = buildNormalizedPath(environment.get("DPATH"), "dub");
    version (Windows) {
        if (environment.get("ProgramData").length)
            folders ~= buildNormalizedPath(environment.get("ProgramData"), "dub");
        if (besideDub)
            folders ~= besideDub;
        foreach (name; ["LOCALAPPDATA", "APPDATA"])
            if (!home.length && environment.get(name).length)
                folders ~= buildNormalizedPath(environment.get(name), "dub");
    } else {
        folders ~= ["/var/lib/dub", "/etc/dub"];
        if (besideDub)
            folders ~= besideDub;
        if (!home.length && environment.get("HOME").length)
            folders ~= buildNormalizedPath(environment.get("HOME"), ".dub");
    }
    if (home.length)
        folders ~= home;
    foreach (ref folder; folders)
        folder = buildNormalizedPath(folder, "settings.json");
    return folders;
}

/// DUB reads JSON with comments and more: only the names are looked for. Settings that move DUB's folder ("dubHome") count too: the
/// ones there aren't read
private bool setsCompiler(string settingsFile) {
    import std.algorithm.searching : canFind;
    import std.file : exists, read;
    try {
        if (!exists(settingsFile))
            return false;
        auto text = cast(const(char)[])read(settingsFile);
        return text.canFind(`"defaultCompiler"`) || text.canFind(`"dubHome"`);
    } catch (Exception e) { // DUB reports it itself
        return false;
    }
}

unittest {
    import std.file : thisExePath;
    assert(executableExists(thisExePath) && !executableExists(thisExePath ~ "-missing"));
    assert(!executableExists("") && !executableExists("no-such-compiler-842"));
    assert(toolPath(thisExePath) == thisExePath && toolPath("no-such-compiler-842") is null);
}

unittest {
    import std.algorithm.searching : canFind;
    import std.file : thisExePath;
    string[] existing;
    bool dubFindsOne;
    string choose(string[] preferences...) {
        return defaultCompiler(preferences, name => existing.canFind(name), () => dubFindsOne);
    }
    string program = thisExePath; // one that exists
    assert(choose("dmd", "ldc2", "ldmd2", "gdc") is null);
    existing = [program, "/opt/dmd"];
    assert(choose("dmd", "ldc2", program, "gdc") == program);
    existing ~= "dmd"; // in the IDE's folder
    assert(choose("dmd", program, "ldmd2", "gdc") == toolPath("dmd"));
    existing = existing[0 .. $ - 1];
    assert(choose("/opt/missing", "ldc2", program, "gdc") == program);
    assert(choose("/opt/dmd", program, "ldmd2", "gdc") == "/opt/dmd");
    assert(choose("/opt/missing", "ldc2", "ldmd2", "gdc") == "/opt/missing");
    // DUB finds one: a DMD that was set is still used, also a missing one: the error names it
    dubFindsOne = true;
    assert(choose("dmd", program, "ldmd2", "gdc") is null);
    assert(choose("/opt/missing", program, "ldmd2", "gdc") == "/opt/missing");
}

// what DUB finds
unittest {
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    string dir = buildPath(tempDir, "dlangide-test-860-" ~ thisProcessID.to!string);
    foreach (name; ["empty", "bin", "home", "dub/bin", "dub/etc/dub"])
        mkdirRecurse(buildPath(dir, name));
    scope(exit) rmdirRecurse(dir);
    string[string] old;
    foreach (name; ["PATH", "DC", "DUB_HOME"])
        old[name] = environment.get(name);
    scope(exit) foreach (name, value; old)
        environment[name] = value; // null removes it
    version (Windows)
        enum EXE = ".exe";
    else
        enum EXE = "";
    string dub = buildPath(dir, "dub", "bin", "dub" ~ EXE);
    write(dub, "");
    environment["PATH"] = buildPath(dir, "empty");
    environment["DUB_HOME"] = buildPath(dir, "home");
    environment.remove("DC");
    if (dubFindsCompiler(null))
        return; // this system's own DUB settings set one
    assert(!dubFindsCompiler(dub));
    // DC
    string compiler = buildPath(dir, "bin", "my-compiler" ~ EXE);
    write(compiler, "");
    environment["DC"] = "my-compiler";
    assert(!dubFindsCompiler(dub));
    environment["DC"] = compiler;
    assert(dubFindsCompiler(dub) && compilerOfDub(dub, dir) == compiler);
    environment["DC"] = "my-compiler";
    environment["PATH"] = buildPath(dir, "bin");
    assert(dubFindsCompiler(dub) && compilerOfDub(dub, dir) == buildPath(dir, "bin", "my-compiler"));
    environment.remove("DC");
    assert(!dubFindsCompiler(dub));
    // its settings
    string settings = buildPath(dir, "home", "settings.json");
    write(settings, `{"defaultCompiler":"ldc2"}`);
    assert(dubFindsCompiler(dub));
    write(settings, "{ # my compiler\n\"defaultCompiler\":\"ldc2\"}");
    assert(dubFindsCompiler(dub));
    write(settings, `{"defaultCompiler" : "my-compiler"}`);
    assert(compilerOfDub(dub, dir) == buildPath(dir, "bin", "my-compiler"));
    write(settings, `{"dubHome":"/data/dub"}`);
    assert(dubFindsCompiler(dub));
    write(settings, `{"defaultArchitecture":"x86"}`);
    assert(!dubFindsCompiler(dub, dir));
    write(buildPath(dir, "dub.settings.json"), `{"defaultCompiler":"ldc2"}`);
    assert(dubFindsCompiler(dub, dir));
    write(buildPath(dir, "dub", "etc", "dub", "settings.json"), `{"defaultCompiler":"ldc2"}`);
    assert(dubFindsCompiler(dub) && !dubFindsCompiler(null));
    write(buildPath(dir, "dub", "etc", "dub", "settings.json"), `{}`);
    // beside DUB, in PATH
    write(buildPath(dir, "dub", "bin", "ldc2-1.36" ~ EXE), "");
    environment["DC"] = "ldc2-1.36";
    assert(dubFindsCompiler(dub) && !dubFindsCompiler(null));
    environment.remove("DC");
    write(buildPath(dir, "dub", "bin", "ldmd2" ~ EXE), "");
    assert(dubFindsCompiler(dub) && !dubFindsCompiler(null));
    write(buildPath(dir, "bin", "gdc" ~ EXE), "");
    assert(dubFindsCompiler(null));
}
