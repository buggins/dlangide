module dlangide.workspace.projectsettings;

import dlangui.core.settings;
import dlangui.core.i18n;

import ddebug.common.programenv : EnvironmentVariable;
import dlangide.workspace.idesettings;
import dlangide.workspace.project : splitCommandLine;
import dlangide.workspace.settingsmerge;

import std.string;
import std.array;
import std.algorithm : equal;

/// a compiler that a project can be built with
struct Toolchain {
    /// in the project settings
    string id;
    /// in menus and settings; null for "default": DUB chooses
    dstring label;
}

/// in the order of the menu and the project settings
immutable Toolchain[] TOOLCHAINS = [Toolchain("default"), Toolchain("dmd", "DMD"d), Toolchain("ldc", "LDC"d),
    Toolchain("ldmd", "LDMD"d), Toolchain("gdc", "GDC"d)];
const AVAILABLE_ARCH = ["default", "x86", "x86_64", "arm", "arm64"];

/// local settings for project (not supposed to put under source control)
class ProjectSettings : SharedSettingsFile {

    this(string filename) {
        super(filename);
    }

    /// override to do something after loading - e.g. set defaults
    override void afterLoad() {
    }

    override protected void setDefaults() {
        Setting build = buildSettings();
        build.setStringDef("toolchain", "default");
        build.setStringDef("arch", "default");
        build.setBooleanDef("verbose", false);
        build.setStringDef("dub_additional_params", "");
        Setting dbg = debugSettings();
        dbg.setBooleanDef("inherit_environment", true);
        dbg.setBooleanDef("external_console", false); // the Output panel terminal
    }

    @property Setting buildSettings() {
        Setting res = _setting.objectByPath("build", true);
        return res;
    }

    @property Setting debugSettings() {
        Setting res = _setting.objectByPath("debug", true);
        return res;
    }

    @property string projectConfiguration() {
        return buildSettings.getString("configuration", "default");
    }

    @property void projectConfiguration(string newConfiguration) {
        buildSettings.setString("configuration", newConfiguration);
    }

    @property bool buildVerbose() {
        return buildSettings.getBoolean("verbose", false);
    }

    /// the id of the project's toolchain, see TOOLCHAINS
    @property string toolchain() {
        string id = buildSettings.getString("toolchain");
        return id.empty ? "default" : id;
    }

    @property void toolchain(string id) {
        buildSettings.setString("toolchain", id);
    }

    /// compiler executable for the project's toolchain, or null to let DUB choose
    string getToolchain(IDESettings idesettings) {
        return getToolchain(idesettings, toolchain);
    }

    /// ditto, for the toolchain `cfg` instead of the project's
    string getToolchain(IDESettings idesettings, string cfg) {
        if (cfg.equal("default")) {
            import dlangide.tools.executables : defaultCompiler;
            import std.path : dirName;
            string[] executables;
            foreach (ref t; TOOLCHAINS)
                if (t.id != "default")
                    executables ~= idesettings.getToolchainCompilerExecutable(t.id);
            return defaultCompiler(executables, idesettings.dubExecutable, filename.length ? filename.dirName : null);
        }
        return idesettings.getToolchainCompilerExecutable(cfg);
    }

    /// The additional DUB parameters of the preferences, the toolchain and the project, and the verbose option. Each setting
    /// is split for itself: a missing quote in one doesn't affect the others (#877)
    string[] getDubAdditionalParams(IDESettings idesettings) {
        return getDubAdditionalParams(idesettings, toolchain);
    }

    /// ditto, for the toolchain `cfg` instead of the project's
    string[] getDubAdditionalParams(IDESettings idesettings, string cfg) {
        string globalparams = idesettings.dubAdditionalParams;
        string globaltoolchainparams = idesettings.getToolchainAdditionalDubParams(cfg);
        string projectparams = buildSettings.getString("dub_additional_params", "");
        string[] res = splitCommandLine(globalparams) ~ splitCommandLine(globaltoolchainparams) ~ splitCommandLine(projectparams);
        if (buildVerbose)
            res ~= "-v";
        return res;
    }

    string getArch(IDESettings idesettings) {
        string cfg = buildSettings.getString("arch");
        if (cfg.equal("default"))
            return null;
        return cfg;
    }

    @property bool runInExternalConsole() {
        return debugSettings.getBoolean("external_console", false);
    }

    /// command line arguments for running and debugging (Project Settings -> Run/Debug -> Command line)
    @property string runArgs() {
        return debugSettings.getString("run_args", "");
    }

    /// working directory for running and debugging (Project Settings -> Run/Debug -> Working directory);
    /// empty if not set
    @property string workingDir() {
        return debugSettings.getString("working_dir", "");
    }

    /// Project Settings -> Run/Debug: the program gets the IDE's environment variables too (#852)
    @property bool inheritEnvironment() {
        return debugSettings.getBoolean("inherit_environment", true);
    }

    /// environment variables for running and debugging, in the order of the table
    @property EnvironmentVariable[] environmentVariables() {
        return readEnvironment(debugSettings.settingByPath("environment", SettingType.ARRAY, false));
    }
}

/// `setting`: an array of objects with name and value, or null
EnvironmentVariable[] readEnvironment(Setting setting) {
    EnvironmentVariable[] res;
    if (setting && setting.isArray)
        foreach (item; setting.array)
            if (item.isObject)
                res ~= EnvironmentVariable(item.getString("name", "").strip, item.getString("value", ""));
    return res;
}

/// rows without a name and a value aren't saved
void writeEnvironment(Setting setting, const EnvironmentVariable[] variables) {
    Setting[] list;
    foreach (ref variable; variables) {
        if (!variable.name.length && !variable.value.length)
            continue;
        auto item = new Setting();
        item.setString("name", variable.name);
        item.setString("value", variable.value);
        list ~= item;
    }
    setting.clear(SettingType.ARRAY);
    setting.array = list;
}

unittest {
    auto settings = new ProjectSettings(null);
    scope(exit) destroy(settings);
    settings.updateDefaults();
    assert(settings.inheritEnvironment && !settings.environmentVariables.length);
    auto copy = settings.copySettings();
    auto rows = [EnvironmentVariable("B", " x=\"1\""), EnvironmentVariable("A", "")];
    writeEnvironment(copy.settingByPath("debug/environment", SettingType.ARRAY), [EnvironmentVariable(" B ", rows[0].value), rows[1], EnvironmentVariable()]);
    settings.applySettings(copy);
    assert(settings.environmentVariables == rows);
    copy = settings.copySettings();
    writeEnvironment(copy.settingByPath("debug/environment", SettingType.ARRAY), null);
    settings.applySettings(copy);
    assert(!settings.environmentVariables.length);
}

// several additional DUB parameters; a missing quote in one setting doesn't affect the others (#877)
unittest {
    auto ide = new IDESettings(null);
    scope(exit) destroy(ide);
    ide.updateDefaults();
    auto project = new ProjectSettings(null);
    scope(exit) destroy(project);
    project.updateDefaults();
    assert(project.getDubAdditionalParams(ide) == []);
    ide.dubSettings.setString("additional_params", `--cache="my cache" "--x`);
    ide.dmdToolchainSettings.setString("dub_additional_params", "--force");
    project.buildSettings.setString("dub_additional_params", ` --d-version=A  --d-version="B" `);
    project.buildSettings.setBoolean("verbose", true);
    assert(project.getDubAdditionalParams(ide, "dmd")
        == ["--cache=my cache", `"--x`, "--force", "--d-version=A", "--d-version=B", "-v"]);
}

/// the Default toolchain uses the DMD executable from Preferences when it was set (#364)
unittest {
    auto ide = new IDESettings(null);
    ide.updateDefaults();
    auto project = new ProjectSettings(null);
    project.updateDefaults();
    assert(project.getToolchain(ide) is null); // DMD executable "dmd": DUB chooses the compiler
    ide.dmdToolchainSettings.setString("executable", "/opt/dmd/bin/dmd");
    assert(project.getToolchain(ide) == "/opt/dmd/bin/dmd");
    project.buildSettings.setString("toolchain", "ldc");
    assert(project.getToolchain(ide) == "ldc2");
    project.buildSettings.setString("toolchain", "dmd");
    assert(project.getToolchain(ide) == "/opt/dmd/bin/dmd");
}
