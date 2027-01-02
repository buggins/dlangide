[![Gitter](https://badges.gitter.im/Join%20Chat.svg)](https://gitter.im/buggins/dlangide?utm_source=badge&utm_medium=badge&utm_campaign=pr-badge&utm_content=badge)  [![CI](https://github.com/buggins/dlangide/actions/workflows/ci.yml/badge.svg)](https://github.com/buggins/dlangide/actions/workflows/ci.yml) [![PayPayl donate button](https://img.shields.io/badge/paypal-donate-yellow.svg)](https://www.paypal.com/cgi-bin/webscr?cmd=_s-xclick&hosted_button_id=H2ADZV8S6TDHQ "Donate once-off to this project using Paypal")

Dlang IDE
=========

Cross platform D language IDE written in D using the [DlangUI](https://github.com/buggins/dlangui) library.
It works on Windows, Linux and macOS, and can also run in a text console.

Features
--------

* Projects:
  * DUB project format (dub.json or dub.sdl); dependency projects are shown in the workspace tree
  * New project wizard
  * Project specific settings: configuration, command line arguments, working directory
* Build and run:
  * Build, rebuild, clean and run projects with DUB; DUB package configuration selection (contributed by NCrashed); DUB dependencies update
  * Toolchain settings for DMD, LDC and GDC
  * Build log highlight and navigation to the place of an error or warning by clicking on a log line (contributed by Extrawurst)
  * Programs run in the internal terminal (Output panel; on Windows it needs Windows 10 version 1809 or newer), or in an external terminal
  * Run single files with rdmd
* Debugging with GDB (Linux, macOS) or mago-mi (Windows): breakpoints, stepping, call stack, local variables and function parameters
* Source editor:
  * Syntax highlight for D, JSON, DML, SDL (`dub.sdl`), XML, INI and Diet templates (`.dt`)
  * Autocompletion while typing and by Ctrl+Space or Ctrl+Shift+G (using DCD)
  * Call tips with function signatures (Ctrl+Shift+Space)
  * Go to definition by Ctrl+G or F12, back and forward by Alt+Left and Alt+Right (using DCD)
  * Doc comments on mouse hover, or by Ctrl+Shift+D or Ctrl+F12 (using DCD)
  * Preview of a definition, its file and first lines, while Ctrl is held with the mouse over a name; Ctrl+click goes to it (using DCD)
  * Smart indents; indent / unindent with Tab and Shift+Tab or Ctrl+\] and Ctrl+\[
  * Toggle line or block comments by Ctrl+/ and Ctrl+Shift+/
  * Format the document (Ctrl+K Ctrl+D) or the selection (Ctrl+K Ctrl+F) with dfmt, see [below](#formatting-and-imports)
  * Organize imports (Ctrl+Shift+O): adds the import for the name at the cursor and sorts the imports
  * Find, replace, find in files (Ctrl+Shift+F), bookmarks, go to line
* [MCP server for AI coding agents](#use-with-ai-coding-agents) such as Claude Code (`dlangide --mcp`). The preferences say whether agents can only read, also build, or also change files. Tools to:
  * build and check projects, run unit tests, get errors and D-Scanner warnings
  * find definitions, references, callers, derived classes and symbols by name, and read documentation, sources and overviews of modules and libraries
  * complete code: members, parameters, names
  * list dependencies and select their versions
  * rename symbols and modules, add and sort imports, format code
* Other:
  * Light and dark themes
  * Configurable keyboard shortcuts
  * Viewer for DMD profiler logs (trace.log)
  * "Reveal in Explorer" for projects, folders and files

Screenshot of Default theme

![screenshot](http://buggins.github.io/dlangui/screenshots/screenshot-dlangide.png "screenshot")

Screenshot of Dark theme

![screenshot](http://buggins.github.io/dlangui/screenshots/screenshot-dlangide-dark.png "screenshot")

Screenshot of console mode (running in windows console)

![screenshot](http://buggins.github.io/dlangui/screenshots/screenshot-dlangide-console-win32.png "screenshot")

Links:

* GitHub page: [https://github.com/buggins/dlangide](https://github.com/buggins/dlangide)
* Wiki: [https://github.com/buggins/dlangide/wiki](https://github.com/buggins/dlangide/wiki)
* DlangUI project GitHub page: [https://github.com/buggins/dlangui](https://github.com/buggins/dlangui)
* Mago debugger GitHub page: [https://github.com/rainers/mago](https://github.com/rainers/mago)


Try DlangIDE
============

You need a D compiler, DUB and git (DUB fetches one of the libraries, DCD, with it). Install DMD from [https://dlang.org/download.html](https://dlang.org/download.html)
(DUB is included), or LDC or GDC. DlangIDE needs DMD 2.100.2 or newer, or LDC 1.30 or newer.

Fetch, build and run the latest released version of DlangIDE:

    dub run dlangide --build=release

Windows: each [release](https://github.com/buggins/dlangide/releases) also has an installer and a .zip file, for x86_64 and x86.
They need no git or D compiler to run DlangIDE; building projects needs a D compiler and DUB.

Linux notes
-----------

DlangIDE loads SDL2, FreeType and fontconfig at runtime. Most desktop distributions already have them.
Otherwise install them, e.g. on Debian / Ubuntu:

    sudo apt-get install libsdl2-2.0-0 libfreetype6 libfontconfig1

On Fedora and other RPM based distributions:

    sudo dnf install SDL2 freetype fontconfig

Other DUB configurations:

    dub run dlangide --build=release -c x11        # native X11 backend instead of SDL2
    dub run dlangide --build=release -c console    # text mode, runs in a terminal

The x11 configuration needs the X11 and GLX development packages to build (e.g. `libx11-dev libglx-dev`).

macOS notes
-----------

Install SDL2, which is used as the default backend, e.g. with Homebrew:

    brew install sdl2

If everything looks too small or too large, choose the screen DPI manually in
Edit / Preferences / Interface: Override screen DPI.

Windows notes
-------------

No additional libraries are needed: the default backend uses the Win32 API and the native Win32 font engine.
To render fonts with FreeType instead, build the `freetype` configuration (`libfreetype-6.dll` is copied next to `dlangide.exe`):

    dub run dlangide --build=release -c freetype

The 64-bit mago-mi debugger and its `MagoRemote.exe` agent are included in `libs/windows/x86_64` and copied next to `dlangide.exe` by `dub build`. It debugs 64-bit programs built with `-g` by DMD or LDC; see [its README](libs/windows/x86_64/README.md).


Build tools
===========

DlangIDE uses DUB as build tool, and its dub.json or dub.sdl as project file format.
You can select DMD, LDC or GDC compiler toolchain.


DCD integration
===============

Symbol lookup and autocompletion is using DCD (D completion daemon).

Hans-Albert Maritz (Freakazo) implementated DCD integration using DCD client/server.

Keywan Ghadami improved it to use DCD as a library.

Now DCD is embedded into DlangIDE, and no separate executables are needed.


Importing of existing project
=============================

DlangIDE supports only DUB project format.

To import existing DUB project, use menu item "File" / "Open project or workspace" and select dub.json or dub.sdl of your project to import.


Debugger support
================

* Linux and macOS: GDB
* Windows: mago-mi with the `MagoRemote.exe` agent, 64-bit ([libs/windows/x86_64](libs/windows/x86_64/README.md)), for 64-bit programs built by DMD or LDC

Set the debugger executable in Edit / Preferences / D / Debugger.

Debug / Debug another program starts a program that no project of the workspace builds, e.g. one built by a script, with its arguments and working directory. It needs no open workspace: open the source files in the editor to set breakpoints (without a workspace, they are kept until the IDE is closed). Build the program with debug information (`-g`).

Programs started without the debugger run in the internal terminal (Output panel), or in an external one if the project's settings say so.
On Windows, the internal terminal needs Windows 10 version 1809 or newer.


Building DlangIDE
=================

Build and run with DUB:

    git clone https://github.com/buggins/dlangide.git
    cd dlangide
    dub run

If you see build errors, try to upgrade dependencies:

    dub upgrade
    dub build --force

HINT: Try to open sample project Tetris, from workspaces/tetris with DlangIDE.


Formatting and imports
======================

The commands are in the Edit menu, most of them also in the context menu of the editor. Each is one step for Undo, and breakpoints and
bookmarks stay at their code.

* **Format document** (Ctrl+K Ctrl+D) and **Format selection** (Ctrl+K Ctrl+F) use [dfmt](https://github.com/dlang-community/dfmt),
  which is built in. The style comes from the project's `.editorconfig`; without one, it is dfmt's default style with the tab settings
  of the editor. Only spaces and line breaks are changed: if dfmt would change more, or the code is incomplete, the text stays as it is and a
  message names the line.
* **Organize imports** (Ctrl+Shift+O) adds the import for the name at the cursor, if it needs one, and sorts the imports. If several modules
  have the name, a list shows them. **Add missing import** and **Sort imports** do only one of the two. Unused imports stay, and imports
  in functions, `version` and `static if` aren't sorted.


Keyboard shortcut settings
==========================

Shortcuts can be changed in Edit > Preferences, on the page "Keyboard shortcuts", or in a file.

The page has presets with the shortcuts of Eclipse, IntelliJ IDEA, Qt Creator and Visual Studio. Select one, press
"Use preset", then "Apply". Own presets are `*.json` files in the folder `shortcuts` next to `shortcuts.json`; they list
only what differs from the default (on macOS, a shortcut with Ctrl works with Command, too):

```json
{
    "name": "My shortcuts",
    "shortcuts": {
        "IDEActions.GotoLine": "Ctrl+L",
        "EditorActions.DeleteLine": ["Ctrl+D", "Ctrl+K Ctrl+X"],
        "IDEActions.FileExit": "none"
    }
}
```

For Linux and macOS, keyboard shortcut settings are placed in file

    ~/.dlangide/shortcuts.json

For Windows, in directory like

    C:\Users\user\AppData\Roaming\.dlangide\shortcuts.json

If no such file exists, it's being created on DlangIDE start,
filling with default values to simplify configuration.

Edit its content to redefine some key bindings, and restart DlangIDE. `"none"` removes the shortcut of an action, and
`"Ctrl+K Ctrl+C"` is a shortcut with two keys pressed one after the other.

File format is simple and intuitive. Example:

```json
{
    "EditorActions.Copy": "Ctrl+C",
    "EditorActions.Paste": "Ctrl+V",
    "EditorActions.Cut": "Ctrl+X",
    "EditorActions.Undo": "Ctrl+Z",
    "EditorActions.Redo": [
        "Ctrl+Y",
        "Ctrl+Shift+Z"
    ],
    "EditorActions.Indent": [
        "Tab",
        "Ctrl+]"
    ],
    "EditorActions.Unindent": [
        "Shift+Tab",
        "Ctrl+["
    ],
    "EditorActions.ToggleLineComment": "Ctrl+/",
    "EditorActions.ToggleBlockComment": "Ctrl+Shift+/"
}
```


Command line
============

    dlangide [options] [workspace, project file or folder]

| Option | |
|---|---|
| `--mcp` | serves an AI agent, see below |
| `--mcp=localhost:<port>` | AI agents can use this window over HTTP, see below |
| `--mcp=<IP address>:<port>` | also agents on other computers, without encryption, see below |
| `--mcp-allow=read` | with `--mcp`: the agent can't build or run anything, whatever the preferences say; `build`: it can't change files |
| `--settings-dir=<folder>` | uses the settings in this folder instead of yours; a folder without settings gets a copy of them |
| `--log-file=<file>` | writes the log to this file |
| `--log-level=<level>` | `error`, `warn`, `info`, `debug` or `trace` |

A folder is opened with its workspace, or with its `dub.json` or `dub.sdl` and a new workspace next to it. A workspace file
(`.dlangidews`) that doesn't exist is created, with the DUB project in its folder if there is one.

Several IDEs can run at the same time, also with the same workspace. Each saves only the settings that were changed in it, and
doesn't use changes made in another one before its next start. If the same setting was changed in several IDEs, the last one saved
is kept; for the settings of a workspace, such as open files and breakpoints, yours goes before the one of an IDE that an AI agent
has started. If you log to a file, give each its own `--log-file`. For an agent that must
not change your settings, use `--settings-dir`.


Use with AI coding agents
=========================

DlangIDE can be an [MCP](https://modelcontextprotocol.io) server: an AI agent such as Claude Code starts it and uses what the IDE
knows about a D workspace. It is the normal IDE with its window, so you see the builds the agent starts. The console version
can't be started by the agent, but agents can connect to it, see below.

Give the agent's program this command, with the full path if `dlangide` isn't in the `PATH`:

    dlangide --mcp /path/to/project

The path is a workspace file, or a folder with one or with a `dub.json` or `dub.sdl`. For Claude Code:

    claude mcp add dlangide -- dlangide --mcp /path/to/project

Other programs have a configuration file, often in this form:

```json
{
  "mcpServers": {
    "dlangide": {
      "command": "dlangide",
      "args": ["--mcp", "/path/to/project"]
    }
  }
}
```

Agents can also use a DlangIDE window that you have open yourself, over HTTP. It is off by default. To switch it on, go to the
preferences, "AI agents (MCP)", tick "AI agents on this computer can connect" and choose Apply. For Claude Code, "Copy command for Claude Code"
there gives you the command to run in a terminal in your project's folder:

    claude mcp add --transport http dlangide "http://localhost:8765/mcp" --header "Authorization: Bearer <access token>"

- **Access token:** each agent needs it. It is in the file `mcp-token` of your settings folder (`~/.dlangide`, on Windows `%APPDATA%\.dlangide`).
  Who has it can build projects, and a build runs the commands in their `dub.json`: don't share it. "New access token" in the
  preferences replaces it at once in all windows, but calls that already run go on; your agents then need the new one. For Claude Code, also after a change of the port, run
  `claude mcp remove dlangide` first and then the new command.
- **Switching off:** counts for all open windows, except for those with their own port on the command line.
- **Who can connect:** only programs on the same computer, and no web pages. Several agents can be connected at once.
- **Agents on another computer:** best through an SSH tunnel, which is encrypted. Run this on the agent's computer and use `http://localhost:8765/mcp` there:
  `ssh -N -L 8765:localhost:8765 user@your-computer`. In a network that you trust, or for a virtual machine or container,
  `dlangide --mcp=0.0.0.0:8765 /path/to/project` lets others connect directly (`0.0.0.0` stands for all IPv4 addresses of your computer, `[::]` for all
  IPv6 ones; one of them is possible, too). There is no encryption then: others in the network may be able to read your code and the access token.
- **In a terminal:** the console version can be used over HTTP, too. It has no button that copies the command.
- **Several windows:** a port can be used by one window only, the first one that is open. Give another one its own port on the command line, which
  counts instead of the preferences: `dlangide --mcp=localhost:8766 /path/to/project`.
- **Your window stays yours:** it doesn't close when the agents leave, and a program that an agent debugs goes on then.
- **New dependencies:** an agent can only read the folders that belonged to your projects when you opened the workspace. After adding a dependency,
  open it again.

| Tool | What it does |
|---|---|
| `workspace_info` | projects, configurations, source folders and dependencies |
| `list_compilers` | the D compilers with paths and versions |
| `set_build_options` | selects compiler, configuration and build type in the IDE |
| `build` | builds a project with DUB, also with another compiler, configuration or build type for this build only; errors and warnings with file, line and column |
| `check` | finds errors and warnings in a project or in some of its files without building it, which is much faster; if asked for, also in the unit tests |
| `lint` | the warnings of [D-Scanner](https://github.com/dlang-community/D-Scanner) for a project or some of its files, with the project's `dscanner.ini`. D-Scanner has to be installed: in a folder of `PATH`, or its path is set in the preferences (D, D-Scanner) |
| `run_tests` | runs a project's unit tests with `dub test`, also with another compiler; failures with file, line and message |
| `debug_start` | builds a project and runs its program or its unit tests in the debugger, with breakpoints and other arguments if given, until it stops or ends: where, why, the source around it and what was printed |
| `debug_control` | continues, steps, runs to a line, pauses or stops the program started with `debug_start`, and answers when it stops again |
| `debug_breakpoints` | lists the breakpoints with their hits, and adds or removes the agent's own while its program is paused |
| `debug_state` | the threads, the stack, and the variables of a frame while the program is paused, also in a debug session of yours |
| `debug_evaluate` | the value of a variable or an expression in a frame while the program is paused, with its fields or elements; it can't assign or call functions |
| `get_errors` | the messages of the last build, without building |
| `find_definition`, `find_references`, `get_documentation` | for a symbol given by file, line and name |
| `call_tree` | the functions that call a function, those that call them, and so on, as deep as asked for |
| `complete` | what can follow a piece of code at a line, without writing it into the file: members with their types, the parameters of a function, names, modules |
| `find_symbol` | types, functions, variables and enum members by name, also in libraries |
| `find_derived` | the classes and interfaces derived from one, or the methods that override one, also in libraries |
| `get_source` | the source of a declaration by its name, e.g. `Shape.area`, with its comments and overloads |
| `overview` | what a module, a package or a library offers: its modules and their public declarations with the start of their comments, also of the standard library |
| `list_dependencies` | a project's dependencies: the selected version, local folder or commit, the versions that the packages ask for, and the downloaded ones |
| `set_dependency` | selects a version or a local folder for a dependency, or lets DUB select it, in `dub.selections.json`; has to be allowed first |
| `add_import` | finds the module that offers a name and adds its import to a file, at the right place; has to be allowed first |
| `sort_imports` | sorts the imports of a file, each group by itself; has to be allowed first |
| `format` | formats a file or some of its lines with dfmt, in the style of the project's `.editorconfig`; has to be allowed first |
| `rename_symbol` | renames a symbol and its uses in the files of the workspace's projects, all or none; first it only shows the places. Has to be allowed first |
| `rename_module` | renames or moves a module or package with its file or folder, and the imports in the workspace's projects, all or nothing; first it only shows the places. Has to be allowed first |
| `file_outline` | the declarations and unit tests of a file, with types, attributes and, if asked for, the first line of each comment |

What an agent can do is set in the preferences, "AI agents (MCP)": only read, or also build, run tests and select build options (the
default), or also change files of the projects: `dub.selections.json`, and D files (imports, names, formatting). It takes effect at once, also for agents that use another DlangIDE window; only a build that has begun goes on. `--mcp-allow=read`
limits a single agent to reading, `--mcp-allow=build` to what doesn't change files. Your preferences count for all agents, also with `--settings-dir`. Tools that aren't
allowed aren't offered to the agent.

An icon in the status line shows that an agent can use the IDE. It is green while the agent does something; its tooltip has the
agent's name.

Only `add_import`, `sort_imports`, `format`, `rename_symbol` and `rename_module` edit source files: those in the folders of the workspace's projects, not libraries, and no file with
unsaved changes in the IDE. In an open editor, Undo brings the old text back. `build`, `check`, `run_tests` and `debug_start` save all files that are open in the IDE first, unless one was changed on disk too, and
run the commands in the project's `dub.json` (`check`: only the `preGenerateCommands`). `set_build_options` changes the selection in the menu and the toolbar.
`set_dependency` changes `dub.selections.json`, and DUB then downloads what is missing; if that fails, the file is put back.
You see a debug session of the agent in the IDE and can control it, too. Its breakpoints are removed at the end of the session, and
the session ends with the agent. The agent can't control a session that you have started.
The other tools change nothing. The IDE closes when the agent does, but stays open with
unsaved changes or while a program runs.


Workspace include path setting
==============================

You can set additional import paths (for correct work with DCD) in the workspace settings file (e.g. newworkspace.dlangidews):

```json
{
    "name" : "newworkspace",
    "description" : null,
    "projects" : {
        "newproject" : "newproject/dub.json"
    },
    "includePath" : [
        "/usr/include/dlang/dmd/"
    ]
}
```


Development
===========

Clone the repository and build it with DUB (see above). Use any editor or IDE with D support,
e.g. DlangIDE itself, or VS Code with the code-d extension.

To work on DlangIDE together with DlangUI, clone both repositories next to each other:

    git clone https://github.com/buggins/dlangui.git
    git clone https://github.com/buggins/dlangide.git

and point DlangIDE to the local DlangUI checkout: in `dlangide/dub.selections.json`, replace the dlangui version
with `"dlangui": {"path": "../dlangui"}`.

Coding style: [https://github.com/buggins/dlangui/blob/master/CODING_STYLE.md](https://github.com/buggins/dlangui/blob/master/CODING_STYLE.md)

Please report bugs and feature requests in [GitHub issues](https://github.com/buggins/dlangide/issues).
Pull requests are welcome.


License
=======

Boost Software License 1.0, see [LICENSE.txt](LICENSE.txt).

Some icons are icons of the JetBrains IntelliJ Platform (Apache License 2.0), see
[LICENSE_JetBrains_icons.txt](LICENSE_JetBrains_icons.txt).

DlangIDE links [DCD](https://github.com/dlang-community/DCD), which is licensed under the GNU GPL v3, so DlangIDE binaries
are distributed under the GPL v3 as a whole. For now it uses DCD from [a fork](https://github.com/buggins/DCD) with two more fixes. The Windows packages include `GPL-3.0.txt` and `THIRD-PARTY.txt`, which lists all
included components with their licenses and sources.
