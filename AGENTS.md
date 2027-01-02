# AGENTS.md — DlangIDE

Notes for AI agents and contributors working on this repository.

**Development environment.** The environment notes here come from a Windows host with WSL2 (Ubuntu): Linux builds and
tests run in WSL, Windows builds and GUI checks run on the host from the same shell (see dlangui's AGENTS.md). Notes
for other setups (pure Linux, macOS) may be added later. Machine-specific details (paths, helper scripts) belong in an
untracked `AGENTS.local.md`; maintainers may also keep local work notes (`PLAN.md`) out of git.

## Project overview

DlangIDE is a cross-platform IDE for the D programming language. Its GUI is built with **DlangUI**, whose sources
live in the sibling directory `../dlangui` (see `../dlangui/AGENTS.md` for the DlangUI API).

- Author: Vadim Lopatin (`buggins`). Repository: https://github.com/buggins/dlangide. License: Boost 1.0.
- GitHub collaborators: `dmi7ry`, `shiche`, `GrimMaple`, `and3md` (plus owner `buggins`).
  GrimMaple did the most recent maintenance (2023: dlangui 0.10.3 port, DCD bump, logger fix).
- Maintained again since Nov 2026 (releases since v0.9.0); before that mostly dormant from early 2024.
  Issue #437 (2026-08) asks about a new maintainer, or moving the repo to the `dlang-supplemental` org.
- Current version: **v0.17.0** (tagged 2027-01-01 on d71e5bb4, annotated tag, release issue #936, PR #937; v0.16.0 2026-12-30 on 80f53eae (#912, PR #913); v0.15.0 2026-12-30 on 1ba46f44 (#898, PR #899);
  v0.14.0 2026-12-29 on a092c615 (#867, PR #868); v0.13.0 2026-12-28 on d4ede6b8 (#832, PR #833); v0.12.0 2026-12-26 on f6eff97 (#795, PRs #796 and #798); v0.11.2 2026-11-27 on 60a6733, release issue #619, PR #620; v0.11.1 on 9da19c3; v0.11.0 2026-11-25 on 09ada5b; v0.10.0 2026-11-22, v0.9.0 2026-11-09).
  Old tag `v0.8.19` (`94ee171`, 2024-03-12) is not on `master` (only a dlangui dependency bump).
- Release process: an issue with the notes and a PR bumping `views/VERSION` (no trailing newline); after the merge an
  annotated tag `vX.Y.Z` (message `vX.Y.Z`) on the merge commit, then `gh release create vX.Y.Z --verify-tag
  --title vX.Y.Z --notes-file ...`. Publishing starts `package-windows.yml`, which attaches the Windows .zip files and
  installers (x86_64, x86). code.dlang.org picks up the tag through the webhook.

Features:
- DUB projects (`dub.json`, `dub.sdl`, `package.json`) and multi-project workspaces (`*.dlangidews`)
- Multi-tab source editor with D, JSON, DML, SDL, XML, INI and Diet (`.dt`) syntax highlighting, smart indent, and line/block comment toggling
- Build, run, clean, rebuild and upgrade through DUB, with compiler log navigation
- DCD-based autocompletion, go-to-definition and doc comments on hover. DCD is embedded as a library, not run as a separate process.
- GDB/MI-based debugger: breakpoints, stack, locals and watch panels. mago-mi on Windows.
- New project, file and folder wizards
- Search in files, Rename Symbol, formatting with dfmt, Organize Imports
- MCP server for AI agents (`--mcp`)
- DMD `-profile` `trace.log` viewer
- Settings dialogs and configurable keyboard shortcuts
- Light, dark and console themes. Runs in text-mode consoles with the `console` config.

## Workflow

- **Every change needs a GitHub Issue and a Pull Request.** This is the same rule as in dlangui. Never commit directly to `master`.
  1. Create an issue with `gh issue create`, or reuse an existing one.
  2. Work on a feature branch.
  3. Open a PR into `master` that references the issue (`Fixes #N`).
- **Code review before each commit.** AI agents run a code review (Claude Code: `/code-review medium`) on the
  pending changes before committing. If it reports findings that should be fixed, list them for the user (with your verdict: confirmed or
  not, fix now or separate issue) and ask which ones to apply before committing. Findings left for later get their
  own issues. Fixes for bugs found while testing something else also get their own issue and PR.
- PRs are created ready for review (as a draft only when the maintainer asks for one) and assigned to the maintainer
  (`gh pr create --assignee buggins`). Changes made with an AI agent say so: commit messages end with a
  `Co-Authored-By:` line for the agent, PR bodies with a "Generated with" line.
- CI: GitHub Actions (`.github/workflows/ci.yml`, #439, extended in #443). 9 build jobs: {ubuntu, windows} × {dmd-latest, ldc-latest},
  ubuntu dmd-2.100.2, ubuntu-24.04 ldc-1.30.0 / ldc-1.36.0 (old LDC binaries need libxml2.so.2, missing on
  ubuntu-latest = 26.04), windows dmd-2.100.2, macos ldc-latest; plus a `dscanner` job (`dscanner.ini`, #530, fails
  on any warning) and `package-windows.yml` (x86 and x86_64 packages). DUB packages cached (like dlangui).
  Repo setting since 2026-11-08: PR branches are deleted automatically on merge.
  Steps: `dub test`, `dub build`, `dub build -c console`, `dub build -c freetype` on Windows, `dub build -c x11` on Linux.
- Code style follows DlangUI's `CODING_STYLE.md` (D Style, 4 spaces, `_camelCase` private fields).
- Safer D practices for new and changed code (#627, as in dlangui's AGENTS.md; adapted from
  [camunda/safer-d](https://github.com/camunda/safer-d), whose checker and no-null style don't fit DlangUI's class-based
  API):
  - Never catch `Throwable` or `Error` (an assert, a range error, out of memory: the program is broken), except in an
    entry point's last-resort handler (DlangUI's backends have them in `DLANGUImain`/`DLANGUIWinMain`). A
    `catch (Exception)` that swallows the exception says why in a comment.
  - A `switch` over an enum whose value is always exactly one member, set by our own code, is a `final switch`: list
    the members it skips as empty cases instead of `default:`, so a new member breaks the build wherever it needs
    handling. Flag sets (`State`, `KeyFlag`, `WindowFlag`) and values from the OS, files or casts (key codes) keep
    `default:`: a `final switch` on a value that matches no member throws `SwitchError`, or is undefined in release
    builds.
  - `size_t` subtraction wraps (`0 - 1` is huge): compare before subtracting lengths, offsets and indices, or compute
    in `ptrdiff_t`; keep the comparison and the subtraction together, so an edit can't flip one side.
  - Test-only imports go into the `unittest` block or the test helper that uses them, not into a module-level
    `version (unittest)` block: non-test code that uses such an import passes `dub test` and breaks the release build.
  - A comment directly above every `@trusted` says why it is safe.
- `AGENTS.md` is tracked (since 2026-11-28; untracked before). `AGENTS.local.md` and `PLAN.md` are local files
  (`.git/info/exclude`): never commit them.

## Building and testing

```sh
dub build                 # -> bin/dlangide  (config "default": SDL2 + OpenGL on posix, Win32 on Windows)
dub build -c x11          # other configs: minimal, console, x11 (passed through to dlangui subConfigurations)
dub test                  # unittests -> bin/dlangide-test-default
dub run -- path/to/workspace.dlangidews   # first CLI arg opens a workspace or dub.json
```

Baseline on 2026-11-28 with LDC 1.36.0 and DUB 1.36.0 on Linux (WSL2):

| Command | Result |
|---|---|
| `dub build` | OK, no deprecation warnings (the DlangIDE sources have none since #439) |
| `dub test` | OK, "94 modules passed unittests" (v0.17.0) |

Dependencies (`dub.json`):
- `dlangui`: a version dependency from code.dlang.org, `"~>0.33.2"` (#940, 2027-01-01: mixed line endings, full paths in the file dialog, Alt+Enter in trees; `~>0.33.0` since #856: no crash without OpenGL; `~>0.32.0` since #824: two-step shortcuts, key codes, `SyntaxSupportBase`; `~>0.31.1` since #793: Save As after a rename; `~>0.31.0` since #767: atomic settings saves, empty-object crash; `~>0.30.1` since #719: vsync; `~>0.30.0` since #712: settings file fixes; `~>0.29.0` since #651: grid cell editing; `~>0.28.0` since #637; `~>0.27.0` since #633; `~>0.26.0` since #629, PR #631; `~>0.25.1` since #623, PR #624; `~>0.25.0` since #621; `~>0.24.0` since #617; `~>0.23.0` since #610, PR #612; `~>0.22.0` since #594, PR #595), also in
  `workspaces/tetris/dub.json`, `windows/makeicon.d` and the "DlangUI: hello world app" new-project template
  (`DUB_JSON_DLANGUI_HELLOWORLD` in `src/dlangide/ui/newproject.d`; it sat at `~>0.13.1` until PR #595). Before, it
  was a git dependency pinned to a release commit (#551 v0.19.0, #563 v0.20.0, #573 v0.21.0, #582 v0.21.1), because code.dlang.org listed only dlangui 0.13.1 until
  2026-11-24. For the next dlangui release, raise the range in those four places once code.dlang.org lists it.
  A local `dub.selections.json` (gitignored) can point dlangui to `{"path": "../dlangui"}`, so the IDE builds against
  the dlangui checkout (the path selection wins over the version range); CI fetches the release from code.dlang.org.
- `dcd` from git: commit 213f64a of the fork buggins/DCD, branch `dlangide`: DCD master 48d671d (0.19.4 +
  dlang-community/DCD#874 and DCD#877, base classes resolved in import cycles, DCD#876; #748) and two fixes: a crash that ended
  the IDE (#929, upstream PR dlang-community/DCD#881) and a range error that ended the DCD thread (#934, upstream PR
  dlang-community/DCD#883). Keep that branch: DUB fetches the commit from it, and merge further fixes into it. The source of `dcd` in
  `windows/package.ps1` and the README must name the same repository (GPL). Until a DCD release has all of it; then back to a version range (`~>0.19.4` before). This brings in
  `dsymbol`, `libdparse` 0.25.1, `msgpack-d` and `emsi_containers`. An existing `dub.selections.json` that selects
  `"dcd": "0.19.4"` or an older commit wins without a warning (the unit test for #929 and #934 then crashes): run `dub upgrade` once (the selection then names the repository and commit).
  dub needs `git` on the PATH to fetch it (#748), also for `dub run dlangide` since v0.12.0, which was released with
  this pin: the README says so (#797). When a DCD release replaces the pin, remove that from the README.
- `dfmt` `~>0.15.2` as a library (#126). Workarounds for bugs in dfmt 0.15.2 and libdparse 0.25.1 are listed in #910, with the upstream
  PRs: remove them when releases with the fixes are out.
- D-Scanner and DUB are used as programs, not as libraries (checked in Dec 2026: #914, #228).
- CI has no `dub.selections.json`, so it takes the newest dlangui of the range (0.33.2), which can differ from your local selection:
  run `dub test` with that one too.
- Version identifiers:
  - `EmbedStandardResources` (all platforms)
  - `freetype` configuration (#519): `USE_FREETYPE` on Windows. Until #519 it was set for every Windows build, but FreeType never loaded (dlangui #825, fixed by dlangui PR #826), so Windows always used Win32 GDI fonts.
  - Versions set in DlangIDE's recipe (top level or configuration) DO reach dlangui's compile, and dlangui's versions (`USE_OPENGL`, `USE_SDL`, ...) reach DlangIDE's. `dub describe` per-package `versions` shows only each recipe's own; use `dub describe --data=versions --data-list` or `dub build -v`.
- Linux links `libz`. On Windows, mago-mi with its `MagoRemote.exe` agent is copied next to the binary from `libs/windows/x86_64` or `libs/windows/x86` (by the architecture).

**Building against a local dlangui checkout.** By default, changes in `../dlangui` are **not** used (the dlangui release from code.dlang.org is). To build against them, do one of the following:
- Add `"dlangui": {"path": "../dlangui"}` to `dub.selections.json`. The file is gitignored, so this stays local.
- Run `dub add-override dlangui "~>0.25" ../dlangui` (the range must match `dub.json`).
- Run `dub add-local ../dlangui`.

Remove the override afterwards to get back to builds of the dlangui release.

**Worktrees** (the main checkout may be on someone's branch; work in `git worktree add <temp dir> origin/master`):
copy `dub.selections.json` into the worktree and make the dlangui path absolute (`"path": "/<path to>/dlangui"`),
or it points to a `../dlangui` next to the worktree.

**Windows GUI tests** (see dlangui's AGENTS.md "Windows checks" for the posted-input helper and its limits):
- `git pull` the Windows checkouts of dlangide and dlangui first; the Windows `dub.selections.json` points dlangui to
  `<win-work>/dlangui`. Check that the build succeeded (a failed build leaves the old exe). Start with
  `Start-Process -FilePath <win-work>\dlangide\bin\dlangide.exe -WorkingDirectory <win-work>\dlangide\bin
  -ArgumentList <workspace>.dlangidews`; the window title is `<workspace name> - DLangIDE`.
- Test workspace: a copy of `workspaces/tetris` outside the repo. Write its `.wssettings` so that it opens only the
  files the test needs (screenshots show the editors' text). Back up and restore `%APPDATA%\.dlangide\settings.json`
  (the recent workspaces change) and the workspace settings.
- Scenarios with changes by other programs (`git checkout`): copy the workspace to a temporary folder, `git init` it with
  two branches (`.gitignore` the `.wssettings` and `tetris.settings`), check out each branch once before starting the
  IDE (autocrlf rewrites the files on the first checkout), delete the folder afterwards.
- Menus work with posted clicks: Workspace refresh is Project > Refresh workspace items (Ctrl+R can't be sent),
  save is File > Save file, close is Window > Close document; the close dialogs take Enter (Save) and Tab.

**Tests of the MCP server** (`tools/mcptest.py <program> [tests]`, CI: Linux and Windows; all tests without names):
- On Linux they take a few minutes; groups of tests can run at the same time. A new tool must be added to `test_allowed`, a new test to `main()`.
- They need `dub` and a compiler; run them also with DMD 2.100.2 and the DUB that comes with it (1.29): it has fewer options.
- Windows CI checks the sources out with CRLF line ends: test copies on Windows need them too. Programs there print `\r\n`.
- macOS has a linked temporary folder: `TMPDIR` set to a symbolic link shows such problems of `dub test` on Linux.

Runtime requirements:
- SDL2, FreeType, fontconfig and OpenGL shared libraries (posix default config)
- `dub` and a D compiler (dmd, ldc2 or gdc) on `PATH` to build projects
- `gdb` (or `lldb-mi`, or `mago-mi` on Windows) for debugging
- `rdmd` for "run current file with rdmd"

## Repository layout

```
dub.json                 executable "dlangide" -> bin/; configs default/minimal/console/x11
src/dlangide.d           module app: APP_ENTRY_POINT + UIAppMain (font/hinting setup, theme, creates IDEFrame, opens CLI workspace or home screen)
src/dlangide/
  ui/                    GUI: main frame, panels, dialogs, editor widget
  workspace/             workspace/project model, DUB project parsing, settings files
  builders/              DUB build runner, external process wrapper
  tools/                 editor tools: DCD interface, D syntax support, dmd trace parser, (disabled) libdparse parser
  mcp/                   MCP server for AI agents (#807)
src/ddebug/              debugger abstraction + GDB/MI implementation (independent of dlangide.*, uses dlangui logger)
src/ddc/lexer/           old hand-written D tokenizer/lexer (used by syntax highlighting / smart indent)
views/
  VERSION                version string (`v0.17.0`, no newline), bumped by hand before tagging
  resources.list, console_resources.list   resources embedded in the executable
  res/                   ide_theme_default.xml, ide_theme_dark.xml, console_ide_theme_*.xml, mdpi/ + hdpi/ icons,
                         i18n/{en,ru,de,es,cs}.ini
                         dlangide-logo.32x32.svg: app logo (window icon via windowIconId, dialogs, #560)
windows/                 dlangide.ico + dlangide.res (exe icon, sourceFiles-windows), generated from the SVG logo by
                         `dub run --single windows/makeicon.d`; package.ps1 + dlangide.iss: CI packaging (zip, Inno Setup installer)
workspaces/              sample workspaces: sample1 (2 projects), tetris; rdmd test files
tools/disowntty/         helper used to run debuggee in an external terminal (GDB on posix)
tools/mcptest.py         starts the IDE with `--mcp` and checks every line on its stdout (CI: Linux, Windows)
libs/windows/x86_64/     mago-mi.exe + MagoRemote.exe (Windows debugger, 64-bit build; README with sources)
libs/windows/x86/        mago-mi.exe + MagoRemote.exe (32-bit build)
lib/win32/               old FreeImage.dll / SDL2.dll (legacy)
*.dproj, *.sln, *.visualdproj   stale Mono-D / VisualD project files (the old root dlangide.iss was removed in #577)
```

## Architecture

### Startup (`src/dlangide.d`)

1. Set up the DCD logger: `dcd.log` in debug builds, `NullLogger` in release.
2. Embed resources from `views/resources.list`.
3. Set `Platform.instance.uiTheme = "ide_theme_default"`.
4. Tune `FontManager`: hinting, gamma, subpixel rendering. The settings depend on `USE_OPENGL` / `USE_FREETYPE` (both visible from dlangui).
5. Create a 900×730 window and an `IDEFrame(window)`.
6. Open the workspace given as the first CLI argument, or show the home screen.
7. Call `window.show()`, then `frame.restoreUIStateOnStartup()`, then enter the message loop.

### UI (`src/dlangide/ui/`)

`frame.d` (the largest UI module) defines **`IDEFrame : AppFrame`**, the central controller.
- Builds the main menu, toolbars, dock panels and the editor `TabWidget`.
- Handles all `IDEActions` in `handleAction` / `handleActionStateRequest`.
- Owns the current `Workspace`, the `IDESettings` and the build, run and debug execution.
- Keeps the caret history (`CaretHistory`).
- Uses `executeInUiThread` to bring callbacks from background threads (builder, DCD, debugger) back to the UI thread.

Other modules:

| Module | Contents |
|---|---|
| `commands.d` | `enum IDEActions` + `Action` constants (`ACTION_FILE_OPEN_WORKSPACE`, …). Shortcuts are customizable through AppFrame's `shortcuts.json`. |
| `shortcutmodel.d`, `shortcutspage.d` | Settings > Keyboard shortcuts (#817): the model (no widgets, unit-tested; changes are kept there until Apply) and the page. Its list comes from the main menu, `ACTION_WINDOW_SELECT_TABS`, `STD_EDITOR_ACTIONS` and `WORKSPACE_EXPLORER_ACTIONS`: a new menu item needs nothing. A unittest in `frame.d` fails if two actions have the same default shortcut. |
| `shortcutpresets.d` | Presets of shortcuts (#818): `views/res/shortcuts/*.json`, listed in `views/shortcut_presets.list` (a new one needs only these two), and the user's in `<settings>/shortcuts`. They list only what differs from the default; an action loses a default key that a preset uses for another one. A unittest in `frame.d` checks them all: after changing a default shortcut, look there. `DebugStartOrContinue` (F5 with the debugger) exists for them. |
| `dsourceedit.d` | `DSourceEdit : SourceEdit`: D editor with breakpoints, bookmarks, completion popup (`CompletionPopupMenu`), tooltip docs, the preview of a definition while Ctrl is held with the mouse over a name (#112, `updateDefinitionPreview`; a tooltip, because a popup would take the click of Ctrl+click; the window hides tooltips at each key and mouse movement, so it is shown again) |
| `wspanel.d` | `WorkspacePanel : DockWindow`: project tree (`TreeWidget`); expanded nodes (projects, folders, library groups) are saved in the workspace settings by file name or group id and restored after each reload (#762); `selectItem` expands the collapsed ancestors (`expandAncestors`) and saves their state |
| `outputpanel.d` | `OutputPanel : DockWindow`: tabs with `CompilerLogWidget` (clickable errors), search results, and the internal terminal |
| `autobrackets.d` | Automatic closing brackets (#271; setting `editors/textEditor/autoCloseBrackets`, on): the rules and edits without the widget, for the unittests: `isCodeBracket` (highlights the text up to the caret with a new syntax support: no closing in strings, character literals, comments, or files without syntax highlight), `canCloseBefore`, `AutoClosedBrackets` (the automatic pairs the caret is in, moved by `onContentChange`, dropped by `handleEditorStateChange` when the caret leaves them: typed over, deleted by Backspace in an empty pair), brackets around a selection, Enter in `{}`. Applied by `DSourceEdit.handleBracketKey` and its `InsertNewLine`/`DelPrevChar` actions, each as one undo step |
| `errorspanel.d` | `ErrorsWidget`: the Errors tab (#27, View > Errors): the errors, warnings and deprecations of the last build (`parseBuildIssue`; `parseBuildLogMessage` reads the DMD/LDC and the GDC format, also for the compiler log's colors and clicks, #782; columns are bytes with DMD/LDC and as displayed with GDC, `columnToIndex`; a message in a string mixin at the line of its outermost `mixin` in the file), counts, `TreeGridWidget` (file > line:column, kind, message); filled when a build ends (`IDEFrame.updateBuildIssues`, with the Workspace Explorer's file marks), selected if it failed with errors, emptied when the next one starts. Messages of packages dub reports as up to date stay (`issuesStillValid`, `BuildIssue.targets`; if the build failed, also those of packages it didn't get to): the compiler doesn't repeat them; only if the project file, configuration, build type, compiler and dub parameters and `dub.selections.json` are the same (`_buildIssueSettings`). F8 / Shift+F8 go to the next/previous error (all messages if there are no errors). Editors mark the lines (`DSourceEdit.setBuildIssues`, dlangui's `LineIconType.error`): the marks move with edits, and an issue opens at its mark's line. An issue's line is the file's: the texts at the start of a build are kept in `BuildFileChanges`, and `lineAfterEdits` finds the line in the file and the editor's text when it ends; a save stores the marks' lines, a reload looks them up again (`lineDeleted`: the line is gone, no mark). A rename updates the issues' file names (`IDEFrame.buildIssuesMoved`). `DSourceEdit.drawIssueUnderlines` underlines their places (#783, `underlinedRange`; not in lines edited since the build, `BuildIssue.lineText`), after the text because only then all wraps are known; the tooltip over them and over the margin is the window's (`scheduleIssueTooltip`, `createTooltip`: dlangui's hover timer doesn't run in the margin, and a popup would take the next click) |
| `buildchanges.d` | `BuildFileChanges` (#785, `IDEFrame._buildChanges`): files edited, renamed or removed while a build runs: the texts the compiler read, by the files' current names, and the renames and removals, applied to the messages when the build ends (`updateBuildIssues`) |
| `frame.d`, automatic build | The setting `common/autoBuild` (#784, off by default): `IDEFrame.onTextSaved` starts `_autoBuildTimer`; `startAutoBuild` builds the startup project with its own `Builder` and timer, not as the frame's background operation (that disables Find, Run, Save All...). No tab switch, no jump to the first error; not while a program runs or is debugged. A manual build or run waits for it (`_afterAutoBuild`; the actions that start another are disabled meanwhile); closing the workspace or the window abandons it (`Builder.abandon`: killing dub would leave the compiler running) |
| `terminal.d` | `TerminalWidget` + `TerminalDevice` (VT emulation for program/debuggee I/O: a pty on posix, a pseudo console on Windows, `ddebug/common/conpty.d`) |
| `searchPanel.d` | `SearchWidget`: find in files |
| `referencespanel.d` | `ReferencesWidget`: the References tab of Find References (#747): status line, Stop, `TreeGridWidget` (file > line, code, enclosing function; unresolved candidates in their own group) |
| `calltreepanel.d` | `CallTreeWidget`: the Call Tree tab (#757, Navigate menu and editor context menu, Ctrl+Alt+H): the callers of the symbol at the caret, one row per function (lines of its calls, code of the first), `TreeGridWidget` with lazy children (a row's callers are searched when it is first expanded); recursive calls, constructors, destructors, unittests and uses outside functions are leaves; Enter and a double click open the call (`CallTreeGrid`), also on rows with children |
| `rename.d` | `SymbolRename`: Rename Symbol (#759, Navigate menu and editor context menu, F2): after the new name (an input box) and the References tab's search, checks that the declaration is in a workspace project's file and is the name's own identifier, asks (counts, unresolved ones, a warning if the new name is already used in a changed file), checks every occurrence again, then edits open editors (one undo step each, then saved) and rewrites the other files (`writeFileSafely`); renames resolved references and the declaration's own name |
| `renamefile.d` | `FileRename`: Workspace Explorer's Rename for files (#761, file context menu, F2 while the explorer has the focus): a plain file is renamed at once; for a D module (`.d`/`.di` under a source folder, not `package.d`) the workspace's D files are scanned for its declaration and imports, the question gives the counts and warnings (qualified uses of a module without a package, mentions in strings, unreadable files, the project file naming the old file), every file is checked again, then the file is renamed on disk (an open editor is saved under the new name: tab, project item, breakpoints and bookmarks follow, `IDEFrame.editorFileChanged`, shared with Save As) and the other files are edited like Rename Symbol's. `moveAs` makes it a Move (#328, `IDEFrame.moveProjectItem`, file context menu of a D module under a source folder): the module's new full name is typed, the new path is that name under the same source folder (`modulePath`), its folders are created (removed again if the move fails); refused when the module declares a name that isn't its path, when another module's name clashes with the new one (`moduleNamesClash`: the same name, or a package of it, or it a package of the new one; a `package.d` only by the same name or a package of it), when a folder on the way exists in another letter case (`caseMismatch`), or when the new path is in a nested source folder (of any project: names and source folders come from all the workspace's source folders); an unreadable file's name for the clash check comes from its path; the question shows the paths in the source folder, on two lines |
| `renamescope.d` | `projectsRelatedTo` (#778): the workspace projects a Rename or Move of a module or package scans, changes and checks for clashes: those that use its project (DUB dependencies named in the project file, also in configurations and subpackages, or in `dub.selections.json`; an import path or `-I` flag in the other's source folder; a source folder in common; the files are read from disk each time), directly or not, and the projects these use. `IDEFrame.renameSourceFiles` gives the other projects' files as `FileRename.otherFiles`: the question only counts their imports of the old name |
| `renamefolder.d` | `FolderRename` (a `FileRename`): Rename for folders (#289, folder context menu, F2). A folder under a source folder is a package: the start of its modules' names changes in their declarations, imports and qualified uses (not for a top-level package); refused when the folder is or holds a source folder, when a module outside the folder belongs to the package, when a file in it declares another module or can't be read, when the new package name is taken, or when the new name is no identifier and the package is used. A failed editor save moves everything back. The folder is renamed on disk, open editors of its files are saved under the new paths; tabs, breakpoints, bookmarks, expanded folders and recently closed files follow (`IDEFrame.startFolderRename`). Other folders are renamed at once (asked if the project file names them). Move (#328, folder context menu of a package): a new full package name, the folder moves under the same source folder (created folders removed again on failure), clashes checked with `moduleNamesClash`, a package can't move into itself. `movableName` decides which items have Move (D modules except `package.d`, packages; path parts without dots, identifiers); `moduleNameOf` gives a file's module name |
| `format.d` | Format document and Format selection (#126): `d/formatcode.d` on the editor's text |
| `imports.d` | Organize imports, Add missing import, Sort imports (#902): the module is searched in the DCD thread (`d/importsearch.d`), the text is changed by `d/importedit.d`; a list at the caret if several modules have the name |
| `dsourceedit.d`, `performEdits` | Several edits as one step for Undo and Redo (`UndoStep`); breakpoints, bookmarks and the caret stay at their code. `reloadChangedFile` does the same when an agent's tool has changed an open file |
| `opentype.d` | `OpenTypeDialog`: Open Type (#750, Navigate menu, Ctrl+Shift+T): a filter and a `TreeGridWidget` of the matching types (kind icon, name, module, file:line; at most 500 rows), the types opened in this run while the filter is empty |
| `quickoutline.d` | `QuickOutlineDialog`: Quick Outline (#128, Navigate menu, Ctrl+Shift+F12): a filter and a tree of the current D file's declarations (`d/outline.d`, parsed when it opens); the declaration at the caret is selected, the filter keeps matches with their parents and selects the best one; Enter (also on items with children) or a double click on a leaf moves the caret there. `OutlineTree` (also the panel's): a selection focuses its row only while the tree has the focus, so the editor and the filter keep it |
| `outlinepanel.d` | `OutlinePanel : DockWindow`: the Outline panel (#266, View > Outline; right side, hidden by default; shown state and "Sort by name" saved in `uiState`): the current D file's declarations, collected on the DCD thread (`DCDInterface.outline`) when the tab changes and 500 ms after the last edit; follows the caret, a click moves the caret, Enter also focuses the editor; collapsed items stay collapsed across updates (per file, by keys of parent/label) |
| `debuggerui.d` | `DebuggerUIHandler`: links the debugger callbacks to the UI (current line, stack, locals, breakpoints) |
| `debugprogram.d` | `DebugProgramDialog`: Debug > Debug another program (#891): a program no project builds, its arguments and working directory; the last ones are in the settings (`IDESettings.debuggedPrograms`). `IDEFrame.debugProgram` starts it, also without a workspace: breakpoints and watch expressions are then kept in a `Workspace` without a file (`IDEFrame.debugMarks`) |
| `stackpanel.d`, `watchpanel.d` | Debugger stack (`StringGridWidget`) and variables (`TreeGridWidget`: Locals, Autos, Watch; values set by cell editing, `-var-assign`, #651; full values of compound children read only for the rows in view, #641) |
| `homescreen.d` | Start page (recent workspaces, links) |
| `newproject.d`, `newfile.d`, `newfolder.d` | Wizards. Project templates: hello world app, DlangUI hello world, vibe.d hello world, empty app, empty library. Sources are embedded as D string literals. |
| `settings.d` | Builds the `SettingsDialog` pages for the IDE and project settings |
| `dmdprofilerview.d` | Viewer for DMD `-profile` `trace.log` (grid of functions, callers and callees) |

Files changed by other programs (#621/#622, #623/#624; dlangui's external change handling, see its AGENTS.md
"Files and external changes"):
- Preferences > Editors > Text Editors: `editors/textEditor/externalChanges` (`reload` = default, `notify`, `ignore`;
  `IDESettings.externalChangeMode`) and `atomicSave`, applied in `DSourceEdit.applySettings()`.
- Every user save goes through `DSourceEdit.saveChecked(afterSaveQuestion)` / `IDEFrame.saveDocument()`: File > Save,
  Save all, Save As to the same file, Save in the close-tab / close-workspace / exit dialogs (`saveAllAndClose()`).
  If the file changed on disk, the editor asks Overwrite / Reload / Cancel; the continuation (close, exit) runs,
  posted, after Overwrite (saved) or Reload, and is dropped on any other answer, an edit, or when the question is
  replaced because the file changed again.
- A deleted file shows dlangui's bar (Save / Keep) plus Close (`ACTION_CLOSE_DELETED_FILE`); Close posts
  `onTabClose`, because closing the tab destroys the bar that handles the click. The "kept open with unsaved changes"
  log line comes from `DSourceEdit.deletedFileKeptOpen` when that bar first appears.
- Workspace > Refresh (`closeRemovedDocuments`) checks all open editors and closes tabs of deleted files without
  unsaved changes, unless the user chose Keep (in `ignore` mode: whenever the file is missing).
- Bar Save / Overwrite: `DSourceEdit.saveAfterExternalChange()` calls `SourceEdit.save(fn)`, so a failure shows the
  bar's error only (this class's `save(fn)` would add a message box).
- Mixed line endings (#940): `DSourceEdit` sets `showMixedLineEndings`, so dlangui asks whether to convert them (to LF, CRLF or CR) or to
  keep them. A conversion is the edit `EditAction.ConvertLineEndings`, with empty ranges: the text, the marks and the caret stay.

### Workspace model (`src/dlangide/workspace/`)

- `workspace.d`: `Workspace`.
  - Loads and saves the `*.dlangidews` JSON file (name, description, `projects` map name → `dub.json` path, `includePath`).
  - Picks the startup project.
  - Keeps the breakpoints and bookmarks.
  - Defines `BuildOperation` (Build, Clean, Rebuild, Run, Upgrade, Test) and `BuildConfiguration` (a build type of DUB; names and order in `BUILD_TYPES`).
  - The compiler is a setting of each project (`TOOLCHAINS` in `projectsettings.d`). Change the selection with
    `IDEFrame.setToolchain` and `setBuildType`: they update the menu texts, the toolbar and the status line (#842).
- `project.d`: `Project`, `ProjectFolder`, `ProjectSourceFile`. `Project.stringImportPaths` (#348): the folders of
  `stringImportPaths` in dub.json, or DUB's default `views`, shown in the tree after the source folders. They are not in
  `sourcePaths` (DCD, module names), and `.d` files there are no modules (`IDEFrame.workspaceSourceFiles` skips them).
  - Reads `dub.json` / `dub.sdl`: configurations, source and import paths, dependencies.
  - Resolves DUB dependencies (`DubPackageFinder`, `~/.dub/packages`) and shows them as dependency projects.
  - Collects compiler import paths by compiling a dummy file in `~/.dlangide` (`CompilerImportPathsCache`).
  - Defines `ProjectConfiguration` (executable or library).
- Settings files are JSON, built on `dlangui.core.settings.SettingsFile`:
  - `idesettings.d`, `IDESettings`: `<settingsDir>/settings.json`.
    Holds editor options (tabs, smart indents, font, auto-complete) and UI options (theme, language, `screenDpiOverride`, hinting, UI font, toolbar/statusbar).
    Also holds the executables for dub, rdmd, the debugger and the terminal (default `xterm`), the toolchains dmd/ldc2/ldmd2/gdc
    (each with `dub_additional_params`), and recent workspaces.
  - `workspacesettings.d`, `WorkspaceSettings`: `<workspace>.wssettings`, next to the `.dlangidews` file (gitignored in user projects).
    Holds the open files, breakpoints, bookmarks and startup project.
  - `projectsettings.d`, `ProjectSettings`: `<project>.settings`, characters not allowed in file names replaced
    (`fileNamePart()`: subpackage `dlangui:d3d` -> `dlangui-d3d.settings`; a file of the old name is read once, #634). Holds the build and run options (arguments, working dir, external terminal).
- `settingsDir` is `AppFrame.settingsDir` from dlangui, which is `appDataPath(".dlangide")`:
  - Linux and macOS: `~/.dlangide/`
  - Windows: `%APPDATA%\.dlangide\`

  It contains `settings.json` and `shortcuts.json`.

### Build and run (`src/dlangide/builders/`)

- `builder.d`: `Builder : BackgroundOperationWatcher`. Runs `dub` in the project dir:
  - Build/Rebuild: `build [--force] [--arch=] [--compiler=] --build-mode=allAtOnce`
  - Run: `run`, or `test` for library projects
  - Clean: `clean`
  - Upgrade: `upgrade --force-remove`, which first deletes `dub.selections.json`
  - Most operations also get `--build=<type>` and `--config=<name>` when it isn't the default config.
  - Output streams to the `OutputPanel` log.
- `extprocess.d`: `ExternalProcess` plus background reader threads. It is a custom process wrapper that predates `std.process.pipeProcess` use.

Program execution without the debugger: `ddebug/common/nodebug.d`, `ProgramExecutionNoDebug`.
It runs in the internal terminal (Windows: ConPTY, Windows 10 1809+), or in an external terminal (`terminal/executable` setting, default `xterm`).
`tools/disowntty` helps with that.

### Debugger (`src/ddebug/`)

- `common/debugger.d`:
  - `Debugger` interface and `DebuggerCallback`.
  - `DebuggerProxy`: marshals calls to the debugger thread, and callbacks back to the UI through `executeInUiThread`.
  - `DebuggerBase : Thread`.
  - Data types: `Breakpoint`, `DebugFrame`, `DebugThread`, `DebugVariable`, …
- `gdb/gdbinterface.d`: `GDBInterface : ConsoleDebuggerInterface`. Drives `gdb --interpreter=mi` (works with any MI-compatible
  debugger: gdb, lldb-mi, mago-mi). The executable comes from `IDESettings.debuggerExecutable`: `gdb` by default, `mago-mi` on Windows.
- `gdb/gdbmiparser.d`: GDB/MI output parser (`MIValue` tree).
- lldb-mi ([lldb-tools/lldb-mi](https://github.com/lldb-tools/lldb-mi); the MI debugger for macOS, not packaged by Ubuntu: build it against the distribution's LLDB) is recognized by its executable name (`DebuggerBase.isLldbDebugger`: the name contains `lldb-mi`). Differences from GDB that the code handles:
  - It is started with `--interpreter=mi2` as one argument: with a separate `mi2`, lldb-mi loads `mi2` as the program (#722).
  - Frames without line information have `line="-1"` (#722).
  - A crash stops with `reason="exception-received"` and no frame (#725).
  - `-data-disassemble` has no `-a`: the code reads from the address with `-s`/`-e`. Its mode 4 has no source lines; mode 1 sends one group per instruction (#652).
  - `-data-list-register-values` reads the selected thread's selected frame and ignores `--thread`/`--frame`: `-thread-select` and `-stack-select-frame` go first (#735). `--skip-unavailable` is ignored too: registers a caller's frame can't recover come as `value="??"`.
  - D values are shown as lldb sees them (`{length = 5, ptr = ...}` for strings): lldb has no D formatters.
- Running lldb-mi on Ubuntu (LLDB 18): unset `DEBUGINFOD_URLS` (lldb hangs at `run` while it is set) and set `LLDB_DEBUGSERVER_PATH=/usr/lib/llvm-18/bin/lldb-server`. A wrapper script as the debugger executable can do both; keep `lldb-mi` in its name, so it is recognized.
- The frame always creates a `GDBInterface` (in `frame.d`). There is no Windows-native debugger. Old `USE_WIN_DEBUG` code is commented out.

### MCP server (`src/dlangide/mcp/`, #807)

`dlangide --mcp [workspace]` (`commandline.d`, with the other options): an AI agent starts the IDE and talks to it over stdin and stdout; the
window opens as usual. The console version has only HTTP.

- `stdio.d`: `takeStdio()` runs first in `UIAppMain`: it keeps the real stdin and stdout for the server and gives the
  program and its child processes an empty stdin and stderr as stdout (Windows: `NUL`). So a stray `writeln` can't break
  the protocol. `McpStdio`: a reader and a writer thread; a client that is gone is a write error, not a `SIGPIPE` (a handler:
  child processes would inherit `SIG_IGN`). `leaveClientsStderr()`: the IDE can outlive the client, whose stderr pipe would then make
  each log line throw. `surviveTermination()`: while it stays open for unsaved changes, the client's SIGTERM is ignored.
- `--mcp=<address>:<port>` (`address.d`), or for localhost the settings `mcp/http` and `mcp/port` (`http.d`, `httpclients.d`, `token.d`): agents use an IDE that the user
  has open. `IDEFrame.updateMcpServer()` starts and stops it as `mcpWantedPort` says; the page is `ui/mcppage.d`. Our own small HTTP server, one request
  per connection, a fixed number of threads (the stack of a thread that has ended stays until the GC finds it). Socket functions with a
  time limit fail with `EINTR` when the GC stops the threads (`wasInterrupted`). `checkClient`: only localhost as the host (not checked if other computers can connect), no `Origin`,
  the token of the file `mcp-token` (in the user's own settings folder, also with `--settings-dir`), which is read for each request. With handshake, clients have a session and an `McpServer` each; each message of 2026-07-28 has a server
  of its own, and the client cancels by closing the connection. An answer that takes longer, or with progress, is an event stream, but not before `HttpExchange.started()`: until then it can be an
  HTTP status or start a session.
  The folders an agent may read are recorded when a workspace is opened, also without agents (`addKnownFolders()`): don't do it again when the
  server starts. `IDEFrame.startedByAgent`: only with stdio, what makes the IDE the agent's own (it closes with
  the agent, saves before all builds, yields in shared settings).
- `server.d`: the protocol without threads or IDE: 2026-07-28 (no handshake, version in each request's `_meta`) and
  2025-11-25/2025-06-18 (`initialize`). A tool gets an `McpCall` and answers it with `succeed` or `fail`, at once or
  later; nothing is sent for a cancelled call, and a transport with a `reply` for each message gets a null line. `progress` sends only if the client gave a progress token.
- `session.d`: messages are handled in the UI thread; the tools are added here. The IDE side is `McpHost` (`IDEFrame`).
- What the user allows (`McpAccess`: `read`, `build` or `edit`): a tool names the one it needs, with `read` it's marked as read-only. The lowest one
  of the setting `mcp/allow`, `--mcp-allow` and, with `--settings-dir`, the user's own setting counts, for each request
  (`IDEFrame.mcpAllowed`). The setting is read from its file (`workspace/mcpallow.d`), as another IDE can change it; anything damaged
  means `read`. A call that waits is checked again before it starts (`McpCall.refused`).
- `tools.d`: results and output schemas. `Workspace.projects` contains the DUB packages too (`isDependency`).
- `build` (`IDEFrame.mcpBuild`): calls wait in `_mcpBuilds` until no other build or task runs, one at a time. It saves all
  files first (`saveAllForAgent`: no questions or message boxes) and fails if one was changed on disk too, or during a debug
  session. A cancelled build stays the background operation until the compiler dub started has ended. The user sees it as a build of their own, but a failed
  one doesn't move their caret. `get_errors`: the issues of the Errors tab; `_lastBuiltProject` is null before the first build
  and while one runs.
- `run_tests` (`IDEFrame.mcpTest`): `BuildOperation.Test` in the same queue as `build`. It leaves the Errors tab and `get_errors`
  alone. A test can hang: it has a timeout, and cancelling kills the test program too (`ExternalProcess.killsChildren`: a process
  group, on Windows a job object). Its output is limited (`Builder.MAX_TEST_OUTPUT`). `builders/testresults.d` reads the D runtime's output.
- `debug_start`, `debug_control` (#807, `debugsession.d`): an entry with `debugs` in the queue of `build`; then `startAgentDebug` starts the
  debugger. `AgentDebugSession` gets the events of `DebuggerUIHandler` (`DebugObserver`) and the Console tab's output
  (`TerminalWidget.onOutput`), and answers the waiting calls shortly after a stop, as the output can come later than the stop. After the
  timeout the answer is "running". The agent's breakpoints (`Breakpoint.isTemporary`) aren't saved, and are removed when the session ends.
  A refused step or continue comes as `onResponse(ResponseCode.Fail)`. The test needs GDB on Linux.
  `debug_state` reads through `Debugger.requestFrameInfo`, not `requestDebugContextInfo`: that would change the frame the user sees.
  `debug_evaluate` works in the user's sessions too, so `expressionProblem` refuses assignments and calls before the debugger gets them (GDB
  does both), and GDB's own calls are off for its requests (`may-call-functions`). `GDBInterface.ExpressionReader` has its own variable objects and stops when the program goes on. What the tests expect of
  lines and values must hold for DMD, LDC and gdc: GDB shows an object in gdc's programs as one of its base class (`*c` helps), and doesn't
  know the fields of a class's reference to itself in DMD's. DUB also takes a compiler from the folder of its own program file, not only
  from `PATH`: to test with another one, put a copy of `dub` (not a link) and that compiler into a folder of their own.
- Compiler, configuration and build type (`buildoptions.d`): `build` takes them for one build, `run_tests` only the compiler (`BuildChoice`,
  given to `startBuild`), checked when the build starts, since calls wait in a queue. `set_build_options` changes the IDE's selection, all or
  nothing, and not during a build (also an automatic one) or with a dialog open. The configurations are read from the
  project files again for these calls (`Project.reloadConfigurations`). `list_compilers` runs `--version` in a thread of its own.
- Several IDEs at the same time (#850): settings, workspace, workspace settings and project settings are `SharedSettingsFile`s
  (`settingsmerge.d`): `save()` merges the changes into the file, which another IDE can have written. Arrays are one value.
  `--settings-dir`: a folder of settings of its own. `IDEFrame.checkOpenedTwice()` tells the user about a second IDE.
- Setting `common/saveBeforeBuild` (off; always on with `--mcp`, not over HTTP): `savedBeforeBuild()` before builds and runs the user starts.
- `symbols.d`: the tools for symbols, all through `DCDInterface` in the DCD thread. They read the files as saved, not the
  editors' text, and only files under the projects' folders and import paths. A symbol is given by file, line and name
  (`tools/d/symbollookup.d`): agents count columns badly. Links are followed before the folder check (`tools/realpath.d`).
  `find_symbol` and `get_source` (#854) use `tools/d/symbolindex.d`: `DCDInterface.findSymbols` keeps the declarations of each file
  while its size and time stay, next to Open Type's cache. `OutlineSymbol` has attributes, comments and the source's place only in a
  `FileOutline`, not for the Outline panel.
  `overview` (`tools/d/overview.d`): the public declarations of modules, shortened in steps (`OverviewContent`) until the answer isn't longer than `MAX_SOURCE`.
  `call_tree` (`calltree.d`): one `findReferencesTo` after the other, level by level, each function once (`CallerList`). Unresolved callers are
  listed only for the function asked for, and not followed: common names have too many.
  `complete` (`completion.d`, `tools/d/codecompletion.d`): the code is put in front of the line in a copy of the text. Without a letter after
  the dot, functions that can be called like a member are only counted: often more than 100. DCD's kind of `length` and `sizeof` is `keyword`.
  `readChangedFiles` in `DCDInterface`: DCD itself doesn't notice changes of modules that are imported only indirectly.
- `check` (`builders/check.d`): `dub describe`, then the compiler without writing files. `lint` (`lint.d`): D-Scanner as a program.
- Tools that change files (`edit`): `set_dependency` (`dependencies.d`), `add_import` and `sort_imports` (`imports.d`), `format` (`format.d`),
  `rename_symbol` and `rename_module` (`rename.d`, on `d/renamesymbol.d`, `d/renamechecks.d`, `d/renamemodule.d`). Only files in the folders of the
  workspace's projects that were there when it was opened (`folders.d`, #886), and none with unsaved changes. The renames show the places first
  and then change all files or none. Files that aren't valid UTF-8 are refused, not damaged (#903).
- `ui/mcpstatus.d`: the icon in the status line (#843), green while a call runs and for half a second after it. The tooltip has the
  client's name (`McpServer.onChange`) and the last tool.
- When the client closes the connection, the IDE closes, but stays open with unsaved changes. It waits for an open modal
  dialog, a running program or debug session, and a background operation such as a build.
- Console version: only over HTTP (its user interface is on stdout). Test: `tools/mcptest.py --console <program>`, which runs it in a pseudo-terminal.
- Don't listen at `0.0.0.0` in tests on Windows and macOS: the system can ask the user about the firewall.
- Test: `tools/mcptest.py bin/dlangide` (own home directory; on Linux without a display with `xvfb-run -a`).

### D language tooling (`src/dlangide/tools/`)

- `editortool.d`: `EditorTool` abstraction (go to definition, completions, doc comments). `DefaultEditorTool` is the no-op version.
- `d/deditortool.d`: `DEditorTool`, which routes requests to DCD.
- `d/dcdinterface.d`: `DCDInterface : Thread`.
  - Runs DCD **in-process**: `dcd.server.autocomplete`, `dsymbol.modulecache`.
  - Requests are tasks on a queue: `ModuleCacheWarmupTask`, `GetCompletionsTask`, `GoToDefinitionTask`, `DocCommentsTask`,
    `FindReferencesTask` (#747; also from a known declaration, `findReferencesTo`: the call tree's callers),
    `CollectTypesTask` (Open Type's list, #750).
  - Results are posted back to the UI thread (`FindReferencesTask` also while it runs, through `postToUiThread`: per
    file with references, progress at most every 200 ms; nothing after `cancel()`).
  - One thread for all tasks: `FindReferencesTask` and `CollectTypesTask` call `runWaitingTasks()` between files, so
    completion and Go to Definition answer during a search (other long tasks are deferred until it ends: Open Type
    opened during a search shows its list after the search); the destructor cancels the running task before `join()`,
    so closing the window doesn't wait for a search.
  - Import paths come from the project, its dependencies, the compiler, and the workspace `includePath`.
- `d/definitionpreview.d`: the file and the lines of that preview (`findDefinitionPreview`, in the DCD thread). DCD gives a place in the editor's text ("stdin", `ReferenceTarget.isInGivenText`) or in a file on disk, which can be the same file if a module it imports imports it.
- `d/dcdreferences.d`: Find References (#747) with DCD as a library: `findReferenceTarget` (the declaration at the
  cursor), `findReferencesInText` (the uses in one file: the steps of DCD's `localUse`, plus the enclosing function from
  the libdparse AST). DCD reads other files from disk, so the frame saves modified D editors first (after asking),
  and doesn't search while the current file differs from its editor (changed on disk, or just reloaded; not checked when
  the editors ignore external changes). Files are
  read without a UTF-8 byte order mark (DCD's offsets count from after it); UTF-16/32 files are not supported (DCD
  reads UTF-8 only). Declarations whose innermost scope is a function are searched in their own file only.
  Limits from DCD: overloads count as one symbol, overrides are separate, `foreach` variables with inferred types and
  string mixins are not resolved (listed as unresolved candidates).
  For the call tree (#757) each reference also has its caller (`callerName`, `callerOffset`: the enclosing
  function's name and its offset, the declaration DCD gives for it; none for constructors, destructors and
  unittests) and `isDeclaration` (the name of a declaration: the target, its overloads); a caller's callers are the
  references to that declaration. A row expanded later reads the files as they are then: run Call Tree again after
  editing.
- `d/renamesymbol.d`: Rename Symbol's edits (#759) as pure functions: `isIdentifierName` (the new name lexes to one
  identifier token), `renameInText` (a file's bytes: offsets after a UTF-8 byte order mark, which stays, as do line
  ends), `renameInLines` (an editor's lines, columns in code points: one replacement from the first to the last
  changed line), `renamedPosition` (the caret after it), `hasIdentifier` (the conflict warning). Each occurrence must
  still hold the old name as a whole identifier, else nothing is renamed. The DCD limits of Find References apply:
  overloads are renamed together, unresolved candidates, comments, strings and token strings are not renamed.
- `d/renamemodule.d`: a renamed module's edits (#761) as pure functions, found with the lexer (no DCD):
  `moduleRenameEdits` (imports in every form, the file's own `module` declaration, fully qualified uses of a module
  with a package; names split over lines and string literals with the name are only counted), `applyTextEdits`
  (checks each edit's old text), `declaredModuleName`, `implicitModuleName` (the path under a source folder),
  `isModuleName`, `isFileName`, `moduleNamesClash` (#328).
  `packageRenameEdits` (#289): the same for a package, matching the start of module names.
- `d/outline.d`: the declarations of one file for Quick Outline and the Outline panel (#128, #266), parsed with
  libdparse like `typeindex.d`: types, templates, functions with parameters and return type, constructors and
  destructors, variables, manifest constants and enum members, aliases, with their line, column and last line;
  anonymous struct/union members go to the parent, declarations inside functions, unittests and invariants are left
  out. `symbolPathAt` gives the innermost declaration at a position, `filterOutline` the matches (ranked like Open
  Type) with their parents. libdparse tokens of keywords and operators have no text: their end comes from
  `str(type)`.
- `d/parsecode.d` (#907): `codeTokens` and `parseCode`, to be used instead of libdparse's `getTokensForParser` and `parseModule` for text that can be
  half-typed: libdparse 0.25.1 reads behind the end of code such as `alias f = delegate`. Tokens are added after the text, so ignore those from
  `codeEnd()` on. DCD parses the text itself, without this.
- `d/formatcode.d` (#126): dfmt with an own `.editorconfig` reader. The result is only used if nothing but spaces and line breaks differs.
- `d/importedit.d`, `d/importsearch.d` (#854, #902): adds and sorts imports at module level as pure functions; finds the modules that have a name.
- `d/classhierarchy.d` (#854): derived classes and overriding methods, for `find_derived`.
- `d/typeindex.d`: Open Type (#750): `collectTypes` lists the classes, interfaces, structs, unions, named enums,
  templates (also eponymous `enum`/`alias` templates), mixin templates and aliases of a file, parsed with libdparse
  (not DCD's module cache: lines come straight from the tokens, no semantic step); declarations inside functions,
  unittests and invariants are left out. `CollectTypesTask` reads the workspace's D files, then the `.d`/`.di` files
  under the import paths (directories starting with "." and links to directories skipped), and keeps each file's
  types in `DCDInterface._typeCache` (by `fileKey`, while size and time are unchanged): the first list of a workspace
  with Phobos takes seconds, later ones milliseconds. The filter (`filterTypes`) ranks exact name, prefix (ignoring
  case), capitals (`STW` for `SourceTabWidget`, `camelCaseMatch`), then substring. In tests on Xvfb, `HOME` set to
  a test directory hides DUB's packages (no dependencies listed): set `DUB_HOME=~/.dub` too.
- `d/dsyntax.d`: `SimpleDSyntaxSupport : SyntaxSupport`. Token highlighting, bracket matching, smart indent, comment toggling. Uses `ddc.lexer.tokenizer`.
- `sdlsyntax.d`, `inisyntax.d`: `SdlSyntaxSupport` (`dub.sdl`; follows DUB's own lexer) and `IniSyntaxSupport`, both on dlangui's
  `SyntaxSupportBase`. File names are mapped to languages in `DSourceEdit.createSyntaxSupport()`.
- `d/dietsyntax.d`: `DietSyntaxSupport : SimpleDSyntaxSupport` for Diet templates (`.dt`, #806). Follows diet-ng's parser line by line; the D code in it (`- `, `=`, `!=`, `#{}`, attribute values) is highlighted by the base class, one piece at a time. Line comments are `//-` (`//` comments get into the generated HTML).
- `d/dparser.d`: libdparse-based module parser. Compiled only with `version(USE_LIBDPARSE)`, which is off by default.
- `d/dmdtrace.d`: parser for DMD `trace.log` (profiler), run as a background operation.

## Cross-platform notes

- **Linux**: default SDL2 + OpenGL + FreeType backend, or `-c x11`. Internal terminal available. Debugging with gdb.
- **Windows**: Win32 backend with Win32 GDI fonts; FreeType with `-c freetype` (`libfreetype-6.dll` is always copied to `bin` by dlangui's copyFiles). Programs run in the Output panel via ConPTY (#509) or an external console. Debugged programs too, if mago-mi lists the `pseudo-console` feature (mago creates the console on two named pipes of the terminal, `PseudoConsolePipes`, #508); with an older mago-mi they get a console window. Debugging with mago-mi (bundled, x86_64 and x86, with the MagoRemote.exe agent) or gdb. Old DMD OPTILINK issues mean `--arch=x86_mscoff` or `x86_64` is recommended.
- **macOS**: SDL2 backend (`brew install sdl2`). Debugging with gdb or lldb-mi. Untested recently (open issues #434, #435).
- **Console** (`-c console`): runs in a text terminal with the console themes. Many features are limited.

## Known issues and gotchas
- `version (Windows)` code is compiled only on Windows: build and test it there too (see dlangui's AGENTS.md,
  "Windows checks"; the Windows checkouts have CRLF line endings). macOS is covered only by CI.
- Testing dlangui changes in the IDE: point `dub.selections.json` at `../dlangui` (see above), and check the exit log
  for leak reports ("Non-zero ... instance count") after closing the IDE.

- i18n: `views/res/i18n/<lang>.ini` is loaded after dlangui's `std_<lang>.ini` and overrides the same keys. dlangui
  ships en/ru/pl only, so es/cs/de here also carry translations of dlangui's external change, mixed line endings and "File not found" strings and of
  `ACTION_SAVE`/`ACTION_CLOSE`/`ACTION_IGNORE`/`ACTION_CANCEL`; add new dlangui UI strings there when dlangui adds some.
  Every key of `en.ini` must be in all translations (ru, de, es, cs) with the same `{name}` placeholders; a
  unittest in `ui/messages.d` checks this, and also duplicate keys, byte order marks (dlangui reads one as part of
  the first key) and keys that are neither in `en.ini` nor in dlangui's `std_en.ini` (#669). The es/cs/de texts
  added in #669 are AI translations.
- By default the IDE builds against the **dlangui release from code.dlang.org** (`~>0.33.2`, #940), not `../dlangui`. Use a path override when testing dlangui changes.
- The `libs-windows` gdi32/user32 workaround (#439) is removed in #449: dlangui 0.11 links them itself (buggins/dlangui#711).
- `src/dlangide.d` has a lot of commented-out test code (`USE_WIN_DEBUG`, `USE_GDB_DEBUG`, lldb tests).
- A debug build writes `dcd.log` to the current directory. It is gitignored as `*.log`.
- The `ddc/lexer` tokenizer duplicates functionality now available in libdparse and dlangui (`dmlhighlight`).
- The Mono-D and VisualD project files are stale.
- DMD 2.100.2 on Windows: the IDE crashed a few times in the MCP tests while closing (#871, open).
