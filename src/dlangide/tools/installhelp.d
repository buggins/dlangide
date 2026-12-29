/// How to install a D compiler and DUB on this system (#851)
module dlangide.tools.installhelp;

immutable string DMD_DOWNLOAD_URL = "https://dlang.org/download.html";
immutable string LDC_DOWNLOAD_URL = "https://github.com/ldc-developers/ldc/releases/latest";
immutable string GDC_DOWNLOAD_URL = "https://gdcproject.org/downloads";

/// the command that installs a compiler and DUB, or only DUB; null if none is known for this system
string installCommand(bool onlyDub) {
    version (Windows) {
        return "winget install --exact --id Dlang.DMD"; // DUB comes with it
    } else version (OSX) {
        return onlyDub ? "brew install dub" : "brew install ldc dub";
    } else version (linux) {
        import std.file : readText;
        try {
            return linuxInstallCommand(readText("/etc/os-release"), onlyDub);
        } catch (Exception e) { // no such file, or not in UTF-8: an unknown distribution
            return null;
        }
    } else {
        return null;
    }
}

/// `osRelease`: the text of /etc/os-release. Only distributions whose own repositories have the packages `ldc` and `dub`
/// (looked up in December 2026): e.g. those based on RHEL need another one for DUB
private string linuxInstallCommand(string osRelease, bool onlyDub) {
    import std.algorithm.searching : canFind, startsWith;
    import std.array : split;
    import std.string : lineSplitter, strip;
    string id;
    string[] like;
    foreach (line; osRelease.lineSplitter) {
        if (line.startsWith("ID="))
            id = line[3 .. $].strip(` "'`);
        else if (line.startsWith("ID_LIKE="))
            like = line[8 .. $].strip(` "'`).split;
    }
    string packages = onlyDub ? "dub" : "ldc dub";
    bool basedOn(string name) {
        return id == name || like.canFind(name);
    }
    if (basedOn("debian") || basedOn("ubuntu"))
        return "sudo apt install " ~ packages;
    if (id == "fedora")
        return "sudo dnf install " ~ packages;
    if (basedOn("arch"))
        return "sudo pacman -S " ~ packages;
    if (id == "alpine")
        return "sudo apk add " ~ packages;
    return null;
}

unittest {
    assert(linuxInstallCommand("NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\nVERSION_ID=\"24.04\"\n", false) == "sudo apt install ldc dub");
    assert(linuxInstallCommand("ID=linuxmint\nID_LIKE=\"ubuntu debian\"\n", true) == "sudo apt install dub");
    assert(linuxInstallCommand("ID='debian'", false) == "sudo apt install ldc dub");
    assert(linuxInstallCommand("VERSION_ID=45\nID=fedora\n", false) == "sudo dnf install ldc dub");
    assert(linuxInstallCommand("ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"\n", false) is null);
    assert(linuxInstallCommand("ID=manjaro\nID_LIKE=arch\n", false) == "sudo pacman -S ldc dub");
    assert(linuxInstallCommand("ID=alpine\n", false) == "sudo apk add ldc dub");
    assert(linuxInstallCommand("VERSION_ID=1\nBUILD_ID=debian\n", false) is null);
    assert(linuxInstallCommand("", false) is null);
}
