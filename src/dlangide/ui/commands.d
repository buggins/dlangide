module dlangide.ui.commands;

public import dlangui.core.events;
import dlangui.widgets.appframe : NO_SHORTCUT;
import dlangui.widgets.editors;
import dlangui.core.settings : Setting;

enum IDEActions : int {
    //ProjectOpen = 1010000,
    FileNew = 1010000,
    FileNewDirectory,
    FileNewWorkspace,
    FileNewProject,
    FileOpen,
    FileOpenWorkspace,
    FileSave,
    FileSaveAs,
    FileSaveAll,
    FileClose,
    FileExit,
    EditPreferences,
    ProjectConfigurations,
    BuildConfigurations,
    BuildWorkspace,
    RebuildWorkspace,
    CleanWorkspace,
    BuildProject,
    RebuildProject,
    CleanProject,
    RefreshProject,
    UpdateProjectDependencies,
    SetStartupProject,
    RevealProjectInExplorer,
    ProjectSettings,
    RunWithRdmd,

    BuildSetConfiguration,
    ProjectSetConfiguration,
    ProjectSetToolchain,

    DebugStart,
    DebugRestart,
    DebugStartNoDebug,
    DebugUnittests,
    DebugProgram,
    DebugContinue,
    DebugStartOrContinue,
    DebugStop,
    DebugPause,
    DebugToggleBreakpoint,
    DebugEnableBreakpoint,
    DebugDisableBreakpoint,
    DebugStepInto,
    DebugStepOver,
    DebugStepOut,
    DebugRunToCursor,
    DebugStepIntoInstruction,
    DebugStepOverInstruction,
    DebugShowDisassembly,
    DebugShowMemory,
    DebugAddWatch,
    DebugAddVariableWatch,
    DebugNewWatch,
    DebugEditWatch,
    DebugRemoveWatch,
    DebugRemoveAllWatches,

    HelpAbout,
    HelpViewHelp,
    HelpDonate,
    WindowCloseDocument,
    WindowCloseAllDocuments,
    WindowShowHomeScreen,
    WindowShowWorkspaceExplorer,
    WindowShowLogWindow,

    CreateNewWorkspace,
    AddToCurrentWorkspace,
    //ProjectFolderAddItem,
    ProjectFolderRemoveItem,
    ProjectFolderOpenItem,
    ProjectFolderRenameItem,
    ProjectFolderRefresh,
    ProjectFolderExpandAll,
    ProjectFolderCollapseAll,

    GoToDefinition,
    GetCompletionSuggestions,
    GetDocComments,
    GetParenCompletion,
    GotoLine,
    GotoNextPosition,
    GotoPrevPosition,

    InsertCompletion,
    FindInFiles,
    CloseWorkspace,

    ViewToggleWhitespaceMarks,
    ViewToggleTabPositionMarks,
    ViewToggleToolbar,
    ViewToggleStatusbar,

    ToolsOpenDMDTraceLog,

    DebugSetVariableValue, // (appended: action ids are numbers)
    WindowShowBreakpoints,
    BreakpointGoTo,
    BreakpointEnable,
    BreakpointDisable,
    BreakpointDelete,
    BreakpointsEnableAll,
    BreakpointsDisableAll,
    BreakpointsDeleteAll,
    BreakpointEditCondition,
    DebugShowVariableInMemory,
    FindReferences,
    OpenType,
    CallTree,
    RenameSymbol,
    /// the imports of the D file in the editor (#902)
    OrganizeImports,
    AddMissingImport,
    SortImports,
    /// with dfmt (#126)
    FormatDocument,
    FormatSelection,
    /// File > Open recent: the submenu (no `stringParam`) and its workspaces (#119)
    FileOpenRecent,
    /// Window > Next tab / Previous tab, Ctrl+1..9 (#141)
    WindowNextTab,
    WindowPreviousTab,
    WindowSelectTab1,
    WindowSelectTab2,
    WindowSelectTab3,
    WindowSelectTab4,
    WindowSelectTab5,
    WindowSelectTab6,
    WindowSelectTab7,
    WindowSelectTab8,
    WindowSelectTab9,
    /// File > Recently closed files: the submenu (no `stringParam`) and its files (#331)
    FileReopenClosed,
    /// File > Reopen closed file: the file closed last (#331)
    FileReopenLastClosed,
    /// Navigate > Quick outline: the current file's declarations in a popup (#128)
    QuickOutline,
    /// View > Outline: the Outline panel (#266)
    WindowShowOutline,
    /// Workspace Explorer's Move for D modules and packages (#328)
    ProjectFolderMoveItem,
    /// View > Errors: the Errors tab; Navigate > Next error / Previous error (#27)
    WindowShowErrors,
    GotoNextError,
    GotoPrevError,
    /// Project > Dependencies: versions and local folders (#844)
    ProjectDependencies,
    /// View > Full screen (#326)
    ViewToggleFullscreen,
}

__gshared static this() {
    // register editor action names and ids
    registerActionEnum!IDEActions();
}


//const Action ACTION_PROJECT_FOLDER_ADD_ITEM = new Action(IDEActions.ProjectFolderAddItem, "MENU_PROJECT_FOLDER_ADD_ITEM"c);
const Action ACTION_PROJECT_FOLDER_OPEN_ITEM = new Action(IDEActions.ProjectFolderOpenItem, "MENU_PROJECT_FOLDER_OPEN_ITEM"c);
const Action ACTION_PROJECT_FOLDER_REMOVE_ITEM = new Action(IDEActions.ProjectFolderRemoveItem, "MENU_PROJECT_FOLDER_REMOVE_ITEM"c);
/// Workspace Explorer's Rename for files (#761); F2 while the explorer has the focus (in an editor: Rename Symbol)
const Action ACTION_PROJECT_FOLDER_RENAME_ITEM = new Action(IDEActions.ProjectFolderRenameItem, "MENU_PROJECT_FOLDER_RENAME_ITEM"c, null, KeyCode.F2, 0);
/// Workspace Explorer's Move for D modules and packages: a new full name, the imports follow (#328)
const Action ACTION_PROJECT_FOLDER_MOVE_ITEM = new Action(IDEActions.ProjectFolderMoveItem,
    "MENU_PROJECT_FOLDER_MOVE_ITEM"c);
const Action ACTION_PROJECT_FOLDER_REFRESH = new Action(IDEActions.ProjectFolderRefresh, "MENU_PROJECT_FOLDER_REFRESH"c);
const Action ACTION_PROJECT_FOLDER_EXPAND_ALL = new Action(IDEActions.ProjectFolderExpandAll, "MENU_PROJECT_FOLDER_EXPAND_ALL"c, null, KeyCode.KEY_ADD, KeyFlag.Control);
const Action ACTION_PROJECT_FOLDER_COLLAPSE_ALL = new Action(IDEActions.ProjectFolderCollapseAll, "MENU_PROJECT_FOLDER_COLLAPSE_ALL"c, null, KeyCode.KEY_SUBTRACT, KeyFlag.Control);

const Action ACTION_FILE_WORKSPACE_CLOSE = new Action(IDEActions.CloseWorkspace, "MENU_FILE_WORKSPACE_CLOSE"c).disableByDefault();

const Action ACTION_FILE_NEW_DIRECTORY = new Action(IDEActions.FileNewDirectory, "MENU_FILE_NEW_DIRECTORY"c);
const Action ACTION_FILE_NEW_SOURCE_FILE = new Action(IDEActions.FileNew, "MENU_FILE_NEW_SOURCE_FILE"c, "document-new", KeyCode.KEY_N, KeyFlag.Control);
const Action ACTION_FILE_NEW_PROJECT = new Action(IDEActions.FileNewProject, "MENU_FILE_NEW_PROJECT"c);
const Action ACTION_FILE_NEW_WORKSPACE = new Action(IDEActions.FileNewWorkspace, "MENU_FILE_NEW_WORKSPACE"c);
const Action ACTION_FILE_OPEN = new Action(IDEActions.FileOpen, "MENU_FILE_OPEN"c, "document-open", KeyCode.KEY_O, KeyFlag.Control);
const Action ACTION_FILE_OPEN_WORKSPACE = withTwoSteps(new Action(IDEActions.FileOpenWorkspace, "MENU_FILE_OPEN_WORKSPACE"c, null),
    KeyCode.KEY_K, KeyCode.KEY_O); // as VS Code's Open Folder
/// File > Open recent; its items are clones with the workspace file in `stringParam` (#119)
const Action ACTION_FILE_OPEN_RECENT = new Action(IDEActions.FileOpenRecent, "MENU_FILE_OPEN_RECENT"c);
/// File > Recently closed files; its items are clones with the file in `stringParam` (#331)
const Action ACTION_FILE_REOPEN_CLOSED = new Action(IDEActions.FileReopenClosed, "MENU_FILE_REOPEN_CLOSED"c).disableByDefault();
/// File > Reopen closed file: no shortcut by default, one can be set in shortcuts.json (#331; Ctrl+Shift+T is Open type)
const Action ACTION_FILE_REOPEN_LAST_CLOSED = new Action(IDEActions.FileReopenLastClosed, "MENU_FILE_REOPEN_LAST_CLOSED"c).disableByDefault();
const Action ACTION_FILE_SAVE = (new Action(IDEActions.FileSave, "MENU_FILE_SAVE"c, "document-save", KeyCode.KEY_S, KeyFlag.Control)).disableByDefault();
const Action ACTION_FILE_SAVE_AS = (new Action(IDEActions.FileSaveAs, "MENU_FILE_SAVE_AS"c)).disableByDefault().disableByDefault();
const Action ACTION_FILE_SAVE_ALL = (new Action(IDEActions.FileSaveAll, "MENU_FILE_SAVE_ALL"c, null, KeyCode.KEY_S, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
const Action ACTION_FILE_EXIT = new Action(IDEActions.FileExit, "MENU_FILE_EXIT"c, "document-close"c, KeyCode.KEY_X, KeyFlag.Alt);
const Action ACTION_WORKSPACE_BUILD = new Action(IDEActions.BuildWorkspace, "MENU_BUILD_WORKSPACE_BUILD"c);
const Action ACTION_WORKSPACE_REBUILD = new Action(IDEActions.RebuildWorkspace, "MENU_BUILD_WORKSPACE_REBUILD"c);
const Action ACTION_WORKSPACE_CLEAN = new Action(IDEActions.CleanWorkspace, "MENU_BUILD_WORKSPACE_CLEAN"c);
const Action ACTION_PROJECT_CONFIGURATIONS = new Action(IDEActions.ProjectConfigurations, "MENU_PROJECT_CONFIGURATIONS"c);
const Action ACTION_BUILD_CONFIGURATIONS = new Action(IDEActions.BuildConfigurations, "MENU_BUILD_CONFIGURATIONS"c);
const Action ACTION_PROJECT_BUILD = new Action(IDEActions.BuildProject, "MENU_BUILD_PROJECT_BUILD"c, "run-build", KeyCode.F7, 0);
const Action ACTION_PROJECT_REBUILD = new Action(IDEActions.RebuildProject, "MENU_BUILD_PROJECT_REBUILD"c, "run-build-clean", KeyCode.F7, KeyFlag.Control);
const Action ACTION_PROJECT_CLEAN = new Action(IDEActions.CleanProject, "MENU_BUILD_PROJECT_CLEAN"c, null);
const Action ACTION_PROJECT_SET_STARTUP = new Action(IDEActions.SetStartupProject, "MENU_PROJECT_SET_AS_STARTUP"c, null);
const Action ACTION_PROJECT_REVEAL_IN_EXPLORER = new Action(IDEActions.RevealProjectInExplorer, "MENU_PROJECT_REVEAL_IN_EXPLORER"c);
const Action ACTION_PROJECT_SETTINGS = (new Action(IDEActions.ProjectSettings, "MENU_PROJECT_SETTINGS"c, null)).disableByDefault();
const Action ACTION_PROJECT_REFRESH = new Action(IDEActions.RefreshProject, "MENU_PROJECT_REFRESH"c, null, KeyCode.KEY_R, KeyFlag.Control);
const Action ACTION_PROJECT_UPDATE_DEPENDENCIES = new Action(IDEActions.UpdateProjectDependencies, "MENU_PROJECT_UPDATE_DEPENDENCIES"c);
const Action ACTION_PROJECT_DEPENDENCIES = (new Action(IDEActions.ProjectDependencies, "MENU_PROJECT_DEPENDENCIES"c)).disableByDefault();
const Action ACTION_RUN_WITH_RDMD = new Action(IDEActions.RunWithRdmd, "MENU_BUILD_RUN_WITH_RDMD"c, "run-rdmd").disableByDefault();

const Action ACTION_PROJECT_BUILD_CONFIGURATION = new Action(IDEActions.BuildSetConfiguration, "MENU_BUILD_CONFIGURATION"c).disableByDefault();
const Action ACTION_PROJECT_TOOLCHAIN = new Action(IDEActions.ProjectSetToolchain, "MENU_PROJECT_TOOLCHAIN"c).disableByDefault();
const Action ACTION_PROJECT_CONFIGURATION = new Action(IDEActions.ProjectSetConfiguration, "MENU_PROJECT_CONFIGURATION"c).disableByDefault();

const Action ACTION_DEBUG_START = new Action(IDEActions.DebugStart, "MENU_DEBUG_START_DEBUGGING"c, "debug-start"c, KeyCode.F5, KeyFlag.Control | KeyFlag.Shift);
const Action ACTION_DEBUG_START_NO_DEBUG = new Action(IDEActions.DebugStartNoDebug, "MENU_DEBUG_START_NO_DEBUGGING"c, "run-project"c, KeyCode.F5, KeyFlag.Control);
/// builds the project's unit tests and starts them in the debugger (#200)
const Action ACTION_DEBUG_UNITTESTS = new Action(IDEActions.DebugUnittests, "MENU_DEBUG_UNITTESTS"c);
/// a program that no project builds (#891)
const Action ACTION_DEBUG_PROGRAM = new Action(IDEActions.DebugProgram, "MENU_DEBUG_PROGRAM"c);
/// F5 as in Visual Studio (#728)
const Action ACTION_DEBUG_CONTINUE = new Action(IDEActions.DebugContinue, "MENU_DEBUG_CONTINUE"c, "debug-continue", KeyCode.F5, 0);
/// F5 as in Visual Studio, for its preset of shortcuts (#818): starts with the debugger, which `ACTION_DEBUG_CONTINUE`
/// doesn't. In no menu, and without a shortcut by default
const Action ACTION_DEBUG_START_OR_CONTINUE = new Action(IDEActions.DebugStartOrContinue, "ACTION_DEBUG_START_OR_CONTINUE"c);
const Action ACTION_DEBUG_STOP = (new Action(IDEActions.DebugStop, "MENU_DEBUG_STOP"c, "debug-stop")).disableByDefault();
const Action ACTION_DEBUG_PAUSE = (new Action(IDEActions.DebugPause, "MENU_DEBUG_PAUSE"c, "debug-pause")).disableByDefault();
/// no shortcut (#728): Ctrl+Shift+F5 (Visual Studio's) is Start debugging's, and the first action with a shortcut
/// in menu order gets the key even when it is disabled
const Action ACTION_DEBUG_RESTART = new Action(IDEActions.DebugRestart, "MENU_DEBUG_RESTART"c, "debug-restart"c);
const Action ACTION_DEBUG_STEP_INTO = (new Action(IDEActions.DebugStepInto, "MENU_DEBUG_STEP_INTO"c, "debug-step-into"c, KeyCode.F11, 0)).disableByDefault();
const Action ACTION_DEBUG_STEP_OVER = (new Action(IDEActions.DebugStepOver, "MENU_DEBUG_STEP_OVER"c, "debug-step-over"c, KeyCode.F10, 0)).disableByDefault();
const Action ACTION_DEBUG_STEP_OUT = (new Action(IDEActions.DebugStepOut, "MENU_DEBUG_STEP_OUT"c, "debug-step-out"c, KeyCode.F11, KeyFlag.Shift)).disableByDefault();
/// continue to the caret's line, or the line where the editor's context menu was opened (#727); no shortcut:
/// Visual Studio's Ctrl+F10 is a KDE shortcut
const Action ACTION_DEBUG_RUN_TO_CURSOR = (new Action(IDEActions.DebugRunToCursor, "MENU_DEBUG_RUN_TO_CURSOR"c, null)).disableByDefault();
/// one machine instruction, into or over calls (#652); Ctrl+Shift: Ctrl+F10 is a KDE shortcut, Shift+F10 opens
/// context menus
const Action ACTION_DEBUG_STEP_INTO_INSTRUCTION = (new Action(IDEActions.DebugStepIntoInstruction, "MENU_DEBUG_STEP_INTO_INSTRUCTION"c, null, KeyCode.F11, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
const Action ACTION_DEBUG_STEP_OVER_INSTRUCTION = (new Action(IDEActions.DebugStepOverInstruction, "MENU_DEBUG_STEP_OVER_INSTRUCTION"c, null, KeyCode.F10, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
/// the Disassembly tab of the current frame (#652)
const Action ACTION_DEBUG_SHOW_DISASSEMBLY = (new Action(IDEActions.DebugShowDisassembly, "MENU_DEBUG_SHOW_DISASSEMBLY"c)).disableByDefault();
/// the Memory tab (#653)
const Action ACTION_DEBUG_SHOW_MEMORY = (new Action(IDEActions.DebugShowMemory, "MENU_DEBUG_SHOW_MEMORY"c)).disableByDefault();

/// the editor's expression at the caret, the right click or the selection as a watch (#650)
const Action ACTION_DEBUG_ADD_WATCH = (new Action(IDEActions.DebugAddWatch, "MENU_DEBUG_ADD_WATCH"c, null)).disableByDefault();
/// a variable of the Variables panel as a watch (#650): its own id, so the main menu's Add watch (the editor's
/// expression) isn't enabled by the panel
const Action ACTION_DEBUG_ADD_VARIABLE_WATCH = new Action(IDEActions.DebugAddVariableWatch, "MENU_DEBUG_ADD_WATCH"c, null);
/// a new value for a variable of the Variables or Watch panel (#651)
const Action ACTION_DEBUG_SET_VARIABLE_VALUE = new Action(IDEActions.DebugSetVariableValue, "MENU_DEBUG_SET_VALUE"c, null);
/// the memory of a variable of the Variables or Watch panel in the Memory tab (#653)
const Action ACTION_DEBUG_SHOW_VARIABLE_IN_MEMORY = new Action(IDEActions.DebugShowVariableInMemory,
    "MENU_DEBUG_SHOW_IN_MEMORY"c, null);
/// a watch expression typed in (#650)
const Action ACTION_DEBUG_NEW_WATCH = new Action(IDEActions.DebugNewWatch, "MENU_DEBUG_NEW_WATCH"c, null);
const Action ACTION_DEBUG_EDIT_WATCH = new Action(IDEActions.DebugEditWatch, "MENU_DEBUG_EDIT_WATCH"c, null);
const Action ACTION_DEBUG_REMOVE_WATCH = new Action(IDEActions.DebugRemoveWatch, "MENU_DEBUG_REMOVE_WATCH"c, null);
const Action ACTION_DEBUG_REMOVE_ALL_WATCHES = new Action(IDEActions.DebugRemoveAllWatches, "MENU_DEBUG_REMOVE_ALL_WATCHES"c, null);
const Action ACTION_DEBUG_TOGGLE_BREAKPOINT = (new Action(IDEActions.DebugToggleBreakpoint, "MENU_DEBUG_BREAKPOINT_TOGGLE"c, null, KeyCode.F9, 0)).disableByDefault();
const Action ACTION_DEBUG_ENABLE_BREAKPOINT = (new Action(IDEActions.DebugEnableBreakpoint, "MENU_DEBUG_BREAKPOINT_ENABLE"c, null, KeyCode.F9, KeyFlag.Shift)).disableByDefault();
const Action ACTION_DEBUG_DISABLE_BREAKPOINT = (new Action(IDEActions.DebugDisableBreakpoint, "MENU_DEBUG_BREAKPOINT_DISABLE"c, null, KeyCode.F9, KeyFlag.Control)).disableByDefault();

const Action ACTION_EDIT_COPY = (new Action(EditorActions.Copy, "MENU_EDIT_COPY"c, "edit-copy"c, KeyCode.KEY_C, KeyFlag.Control)).addAccelerator(KeyCode.INS, KeyFlag.Control).disableByDefault();
const Action ACTION_EDIT_PASTE = (new Action(EditorActions.Paste, "MENU_EDIT_PASTE"c, "edit-paste"c, KeyCode.KEY_V, KeyFlag.Control)).addAccelerator(KeyCode.INS, KeyFlag.Shift).disableByDefault();
const Action ACTION_EDIT_CUT = (new Action(EditorActions.Cut, "MENU_EDIT_CUT"c, "edit-cut"c, KeyCode.KEY_X, KeyFlag.Control)).addAccelerator(KeyCode.DEL, KeyFlag.Shift).disableByDefault();
const Action ACTION_EDIT_UNDO = (new Action(EditorActions.Undo, "MENU_EDIT_UNDO"c, "edit-undo"c, KeyCode.KEY_Z, KeyFlag.Control)).disableByDefault();
const Action ACTION_EDIT_REDO = (new Action(EditorActions.Redo, "MENU_EDIT_REDO"c, "edit-redo"c, KeyCode.KEY_Y, KeyFlag.Control)).addAccelerator(KeyCode.KEY_Z, KeyFlag.Control|KeyFlag.Shift).disableByDefault();
const Action ACTION_EDIT_INDENT = (new Action(EditorActions.Indent, "MENU_EDIT_INDENT"c, "edit-indent"c, KeyCode.TAB, 0)).addAccelerator(KeyCode.KEY_BRACKETCLOSE, KeyFlag.Control).disableByDefault();
const Action ACTION_EDIT_UNINDENT = (new Action(EditorActions.Unindent, "MENU_EDIT_UNINDENT"c, "edit-unindent", KeyCode.TAB, KeyFlag.Shift)).addAccelerator(KeyCode.KEY_BRACKETOPEN, KeyFlag.Control).disableByDefault();
const Action ACTION_EDIT_TOGGLE_LINE_COMMENT = (new Action(EditorActions.ToggleLineComment, "MENU_EDIT_TOGGLE_LINE_COMMENT"c, null, KeyCode.KEY_DIVIDE, KeyFlag.Control)).disableByDefault();
const Action ACTION_EDIT_TOGGLE_BLOCK_COMMENT = (new Action(EditorActions.ToggleBlockComment, "MENU_EDIT_TOGGLE_BLOCK_COMMENT"c, null, KeyCode.KEY_DIVIDE, KeyFlag.Control|KeyFlag.Shift)).disableByDefault();
const Action ACTION_EDIT_PREFERENCES = (new Action(IDEActions.EditPreferences, "MENU_EDIT_PREFERENCES"c, null)).disableByDefault();

const Action ACTION_VIEW_TOGGLE_SHOW_WHITESPACES = (new Action(IDEActions.ViewToggleWhitespaceMarks, "MENU_VIEW_SHOW_WHITESPACE_MARKS"c, null));
const Action ACTION_VIEW_TOGGLE_TAB_POSITIONS = (new Action(IDEActions.ViewToggleTabPositionMarks, "MENU_VIEW_SHOW_TAB_POSITIONS"c, null));
const Action ACTION_VIEW_TOGGLE_TOOLBAR = (new Action(IDEActions.ViewToggleToolbar, "MENU_VIEW_SHOW_TOOLBAR"c, null)).disableByDefault();
const Action ACTION_VIEW_TOGGLE_STATUSBAR = (new Action(IDEActions.ViewToggleStatusbar, "MENU_VIEW_SHOW_STATUSBAR"c, null)).disableByDefault();
const Action ACTION_VIEW_TOGGLE_FULLSCREEN = new Action(IDEActions.ViewToggleFullscreen, "MENU_VIEW_FULLSCREEN"c, null, KeyCode.RETURN, KeyFlag.Alt);

const Action ACTION_HELP_ABOUT = new Action(IDEActions.HelpAbout, "MENU_HELP_ABOUT"c);
const Action ACTION_HELP_VIEW_HELP = new Action(IDEActions.HelpViewHelp, "MENU_HELP_VIEW_HELP"c);
const Action ACTION_HELP_DONATE = new Action(IDEActions.HelpDonate, "MENU_HELP_DONATE"c);

const Action ACTION_WINDOW_CLOSE_DOCUMENT = new Action(IDEActions.WindowCloseDocument, "MENU_WINDOW_CLOSE_DOCUMENT"c, null, KeyCode.KEY_W, KeyFlag.Control).disableByDefault();
/// Close on the "file deleted" bar of an editor; not StandardAction.Close, so the bar stays if closing is cancelled
const Action ACTION_CLOSE_DELETED_FILE = new Action(IDEActions.WindowCloseDocument, "ACTION_CLOSE"c);
/// the next and the previous tab in the order of the tab bar, around at the ends (#141); Ctrl+Tab goes by last use.
/// Tabs that don't fit in the bar are included: selecting one shows it in the bar.
/// Not Ctrl+PageDown/PageUp: editors use them (top and bottom of the page)
const Action ACTION_WINDOW_NEXT_TAB = new Action(IDEActions.WindowNextTab, "MENU_WINDOW_NEXT_TAB"c, null, KeyCode.PAGEDOWN, KeyFlag.Control | KeyFlag.Alt).disableByDefault();
const Action ACTION_WINDOW_PREVIOUS_TAB = new Action(IDEActions.WindowPreviousTab, "MENU_WINDOW_PREVIOUS_TAB"c, null, KeyCode.PAGEUP, KeyFlag.Control | KeyFlag.Alt).disableByDefault();
/// Ctrl+1..8: the tab at that place in the tab bar, Ctrl+9: the last one, as in web browsers (#141). Not in the menu:
/// the frame's accelerator map
const Action[] ACTION_WINDOW_SELECT_TABS = () {
    Action[] res;
    foreach (i; 0 .. 9)
        res ~= new Action(IDEActions.WindowSelectTab1 + i, KeyCode.KEY_1 + i, KeyFlag.Control).disableByDefault();
    return res;
}();
const Action ACTION_WINDOW_CLOSE_ALL_DOCUMENTS = new Action(IDEActions.WindowCloseAllDocuments, "MENU_WINDOW_CLOSE_ALL_DOCUMENTS"c).disableByDefault();
const Action ACTION_WINDOW_SHOW_HOME_SCREEN = new Action(IDEActions.WindowShowHomeScreen, "MENU_WINDOW_SHOW_HOME_SCREEN"c);
const Action ACTION_WINDOW_SHOW_WORKSPACE_EXPLORER = new Action(IDEActions.WindowShowWorkspaceExplorer, "MENU_WINDOW_SHOW_WORKSPACE_EXPLORER"c).disableByDefault();
const Action ACTION_WINDOW_SHOW_LOG_WINDOW = new Action(IDEActions.WindowShowLogWindow, "MENU_WINDOW_SHOW_LOG_WINDOW"c);
const Action ACTION_WINDOW_SHOW_BREAKPOINTS = new Action(IDEActions.WindowShowBreakpoints, "MENU_WINDOW_SHOW_BREAKPOINTS"c).disableByDefault();
/// the Outline panel of the current D file (#266)
/// the Errors tab: the messages of the last build (#27)
const Action ACTION_WINDOW_SHOW_ERRORS = new Action(IDEActions.WindowShowErrors, "MENU_WINDOW_SHOW_ERRORS"c).disableByDefault();
const Action ACTION_WINDOW_SHOW_OUTLINE = new Action(IDEActions.WindowShowOutline, "MENU_WINDOW_SHOW_OUTLINE"c);
// the Breakpoints panel's context menu (#78)
const Action ACTION_BREAKPOINT_GO_TO = new Action(IDEActions.BreakpointGoTo, "MENU_BREAKPOINT_GO_TO"c);
const Action ACTION_BREAKPOINT_ENABLE = new Action(IDEActions.BreakpointEnable, "MENU_BREAKPOINT_ENABLE"c);
const Action ACTION_BREAKPOINT_DISABLE = new Action(IDEActions.BreakpointDisable, "MENU_BREAKPOINT_DISABLE"c);
const Action ACTION_BREAKPOINT_EDIT_CONDITION = new Action(IDEActions.BreakpointEditCondition, "MENU_BREAKPOINT_EDIT_CONDITION"c);
const Action ACTION_BREAKPOINT_DELETE = new Action(IDEActions.BreakpointDelete, "MENU_BREAKPOINT_DELETE"c);
const Action ACTION_BREAKPOINTS_ENABLE_ALL = new Action(IDEActions.BreakpointsEnableAll, "MENU_BREAKPOINTS_ENABLE_ALL"c);
const Action ACTION_BREAKPOINTS_DISABLE_ALL = new Action(IDEActions.BreakpointsDisableAll, "MENU_BREAKPOINTS_DISABLE_ALL"c);
const Action ACTION_BREAKPOINTS_DELETE_ALL = new Action(IDEActions.BreakpointsDeleteAll, "MENU_BREAKPOINTS_DELETE_ALL"c);

const Action ACTION_CREATE_NEW_WORKSPACE = new Action(IDEActions.CreateNewWorkspace, "OPTION_CREATE_NEW_WORKSPACE"c);
const Action ACTION_ADD_TO_CURRENT_WORKSPACE = new Action(IDEActions.AddToCurrentWorkspace, "OPTION_ADD_TO_CURRENT_WORKSPACE"c);

const Action ACTION_GET_DOC_COMMENTS = (new Action(IDEActions.GetDocComments,  "SHOW_DOC_COMMENTS"c, ""c, KeyCode.KEY_D, KeyFlag.Control|KeyFlag.Shift)).addAccelerator(KeyCode.F12, KeyFlag.Control).disableByDefault();
const Action ACTION_GO_TO_DEFINITION = (new Action(IDEActions.GoToDefinition,  "GO_TO_DEFINITION"c, ""c, KeyCode.KEY_G, KeyFlag.Control)).addAccelerator(KeyCode.F12, 0).disableByDefault();
/// all uses of the symbol at the cursor in the workspace (#747); Shift+F12 as in Visual Studio
const Action ACTION_FIND_REFERENCES = (new Action(IDEActions.FindReferences, "FIND_REFERENCES"c, ""c, KeyCode.F12, KeyFlag.Shift)).disableByDefault();
/// a type of the workspace by name (#750); Ctrl+Shift+T as in Eclipse
const Action ACTION_OPEN_TYPE = (new Action(IDEActions.OpenType, "OPEN_TYPE"c, ""c, KeyCode.KEY_T, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
/// the declarations of the current D file in a popup, filtered as you type (#128); next to the F12 navigation keys
const Action ACTION_QUICK_OUTLINE = (new Action(IDEActions.QuickOutline, "QUICK_OUTLINE"c, ""c, KeyCode.F12, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
const Action ACTION_CALL_TREE = (new Action(IDEActions.CallTree, "CALL_TREE"c, ""c, KeyCode.KEY_H, KeyFlag.Control | KeyFlag.Alt)).disableByDefault();
/// rename the symbol at the cursor and its references in the workspace (#759); F2 as in VS Code
const Action ACTION_RENAME_SYMBOL = (new Action(IDEActions.RenameSymbol, "RENAME_SYMBOL"c, ""c, KeyCode.F2, 0)).disableByDefault();
/// adds a missing import and sorts them (#902); Ctrl+Shift+O as in Eclipse
const Action ACTION_ORGANIZE_IMPORTS = (new Action(IDEActions.OrganizeImports, "ORGANIZE_IMPORTS"c, ""c, KeyCode.KEY_O, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
const Action ACTION_ADD_MISSING_IMPORT = (new Action(IDEActions.AddMissingImport, "ADD_MISSING_IMPORT"c)).disableByDefault();
const Action ACTION_SORT_IMPORTS = (new Action(IDEActions.SortImports, "SORT_IMPORTS"c)).disableByDefault();
/// with dfmt (#126); Ctrl+K Ctrl+D and Ctrl+K Ctrl+F as in Visual Studio
const Action ACTION_FORMAT_DOCUMENT = withTwoSteps(new Action(IDEActions.FormatDocument, "FORMAT_DOCUMENT"c), KeyCode.KEY_K, KeyCode.KEY_D).disableByDefault();
const Action ACTION_FORMAT_SELECTION = withTwoSteps(new Action(IDEActions.FormatSelection, "FORMAT_SELECTION"c), KeyCode.KEY_K, KeyCode.KEY_F).disableByDefault();
const Action ACTION_GET_COMPLETIONS = (new Action(IDEActions.GetCompletionSuggestions,  "SHOW_COMPLETIONS"c, ""c, KeyCode.KEY_G, KeyFlag.Control|KeyFlag.Shift)).addAccelerator(KeyCode.SPACE, KeyFlag.Control).disableByDefault();
const Action ACTION_GET_PAREN_COMPLETION = (new Action(IDEActions.GetParenCompletion,  "SHOW_PAREN_COMPLETION"c, ""c, KeyCode.SPACE, KeyFlag.Control|KeyFlag.Shift)).disableByDefault();
const Action ACTION_GO_TO_LINE = (new Action(IDEActions.GotoLine,  "GO_TO_LINE"c, ""c, KeyCode.KEY_L,  KeyFlag.Control|KeyFlag.Option)).disableByDefault();
const Action ACTION_GO_TO_PREV_POSITION = (new Action(IDEActions.GotoPrevPosition,  "GO_TO_PREV_POSITION"c, ""c, KeyCode.LEFT,  KeyFlag.Alt)).disableByDefault();
const Action ACTION_GO_TO_NEXT_POSITION = (new Action(IDEActions.GotoNextPosition,  "GO_TO_NEXT_POSITION"c, ""c, KeyCode.RIGHT,  KeyFlag.Alt)).disableByDefault();
/// the errors of the last build (#27); F8 as in VS Code
const Action ACTION_GO_TO_NEXT_ERROR = (new Action(IDEActions.GotoNextError, "GO_TO_NEXT_ERROR"c, ""c, KeyCode.F8, 0)).disableByDefault();
const Action ACTION_GO_TO_PREV_ERROR = (new Action(IDEActions.GotoPrevError, "GO_TO_PREV_ERROR"c, ""c, KeyCode.F8, KeyFlag.Shift)).disableByDefault();

const Action ACTION_FIND_TEXT = (new Action(IDEActions.FindInFiles,  "FIND_IN_FILES"c, "edit-find"c, KeyCode.KEY_F, KeyFlag.Control | KeyFlag.Shift)).disableByDefault();
const Action ACTION_TOOLS_OPEN_DMD_TRACE_LOG = (new Action(IDEActions.ToolsOpenDMDTraceLog,  "OPEN_DMD_TRACE_LOG"c));


/// the actions of the Workspace Explorer that work with their shortcuts while it has the focus
const Action[] WORKSPACE_EXPLORER_ACTIONS = [
    ACTION_PROJECT_FOLDER_OPEN_ITEM, ACTION_PROJECT_FOLDER_RENAME_ITEM, ACTION_PROJECT_FOLDER_REMOVE_ITEM,
    ACTION_PROJECT_FOLDER_REFRESH, ACTION_PROJECT_FOLDER_EXPAND_ALL, ACTION_PROJECT_FOLDER_COLLAPSE_ALL,
];

const Action[] STD_IDE_ACTIONS = [
    ACTION_EDIT_COPY, ACTION_EDIT_PASTE, ACTION_EDIT_CUT,
    ACTION_EDIT_UNDO, ACTION_EDIT_REDO,
    ACTION_EDIT_INDENT, ACTION_EDIT_UNINDENT,
    ACTION_EDIT_TOGGLE_LINE_COMMENT, ACTION_EDIT_TOGGLE_BLOCK_COMMENT,
    ACTION_EDIT_PREFERENCES, 
    ACTION_FILE_NEW_SOURCE_FILE, ACTION_FILE_NEW_WORKSPACE, ACTION_FILE_NEW_PROJECT, ACTION_FILE_OPEN_WORKSPACE, ACTION_FILE_OPEN,
    ACTION_FILE_SAVE, ACTION_FILE_SAVE_AS, ACTION_FILE_SAVE_ALL, ACTION_FILE_EXIT,
    ACTION_PROJECT_SET_STARTUP, ACTION_PROJECT_REFRESH, ACTION_PROJECT_UPDATE_DEPENDENCIES,
    ACTION_PROJECT_DEPENDENCIES,
    ACTION_VIEW_TOGGLE_FULLSCREEN, ACTION_PROJECT_SETTINGS, ACTION_WORKSPACE_BUILD, ACTION_WORKSPACE_REBUILD, ACTION_WORKSPACE_CLEAN,
    ACTION_PROJECT_BUILD, ACTION_PROJECT_REBUILD, ACTION_PROJECT_CLEAN, ACTION_RUN_WITH_RDMD,
    ACTION_DEBUG_START, ACTION_DEBUG_START_NO_DEBUG, ACTION_DEBUG_UNITTESTS, ACTION_DEBUG_PROGRAM, ACTION_DEBUG_CONTINUE, ACTION_DEBUG_STOP, ACTION_DEBUG_PAUSE,
    ACTION_DEBUG_START_OR_CONTINUE,
    ACTION_DEBUG_RESTART,
    ACTION_DEBUG_STEP_INTO,
    ACTION_DEBUG_STEP_OVER,
    ACTION_DEBUG_STEP_OUT,
    ACTION_DEBUG_RUN_TO_CURSOR,
    ACTION_DEBUG_STEP_INTO_INSTRUCTION,
    ACTION_DEBUG_STEP_OVER_INSTRUCTION,
    ACTION_DEBUG_SHOW_DISASSEMBLY,
    ACTION_DEBUG_SHOW_MEMORY,
    ACTION_WINDOW_CLOSE_DOCUMENT, ACTION_WINDOW_CLOSE_ALL_DOCUMENTS, ACTION_HELP_ABOUT,
    ACTION_WINDOW_NEXT_TAB, ACTION_WINDOW_PREVIOUS_TAB,
    ACTION_GET_DOC_COMMENTS,
    ACTION_GO_TO_DEFINITION,
    ACTION_FIND_REFERENCES,
    ACTION_CALL_TREE,
    ACTION_RENAME_SYMBOL,
    ACTION_ORGANIZE_IMPORTS,
    ACTION_ADD_MISSING_IMPORT,
    ACTION_SORT_IMPORTS,
    ACTION_FORMAT_DOCUMENT,
    ACTION_FORMAT_SELECTION,
    ACTION_OPEN_TYPE,
    ACTION_QUICK_OUTLINE,
    ACTION_GET_COMPLETIONS,
    ACTION_GET_PAREN_COMPLETION,
    ACTION_GO_TO_LINE,
    ACTION_GO_TO_PREV_POSITION,
    ACTION_GO_TO_NEXT_POSITION,
    ACTION_GO_TO_NEXT_ERROR,
    ACTION_GO_TO_PREV_ERROR,
    ACTION_FIND_TEXT,
] ~ ACTION_WINDOW_SELECT_TABS;

/// with the default shortcut Ctrl+`first` Ctrl+`second`; on macOS also with Cmd, as `Action` does it for those with one step
private Action withTwoSteps(Action action, uint first, uint second) {
    version (OSX)
        action.addAccelerator(Accelerator(first, KeyFlag.Command, second, KeyFlag.Command));
    return action.addAccelerator(Accelerator(first, KeyFlag.Control, second, KeyFlag.Control));
}

/// a default shortcut that was changed (#731): `shortcuts.json` saved with it still has it
private struct RetiredShortcut {
    string action; /// action name, e.g. "IDEActions.DebugRestart"
    string value;  /// the old default, as saved
}

/// shortcuts whose default changed: a saved value equal to the old default is taken for the default of that time,
/// not for the user's choice, and is dropped, so the current default applies (#731)
private immutable RetiredShortcut[] RETIRED_SHORTCUTS = [
    RetiredShortcut("IDEActions.DebugRestart", "F5"), // F5 continues since #728; Restart has no shortcut
    RetiredShortcut("IDEActions.DebugStart", "F5"), // until 2015: Ctrl+Shift+F5 since
    RetiredShortcut("IDEActions.GetCompletionSuggestions", "Shift+G"), // until 2015: typing G opened completion
    RetiredShortcut("IDEActions.GetCompletionSuggestions", "Ctrl+Shift+G"), // Ctrl+Space added later
    RetiredShortcut("IDEActions.FileOpenWorkspace", "Ctrl+Shift+O"), // Organize imports has it since #902
    RetiredShortcut("IDEActions.GoToDefinition", "Ctrl+G"), // F12 added later
];

/**
    Brings the saved shortcuts (`shortcuts.json`, written once with the defaults of that time) up to date (#731):
    drops values that are the old default of an action whose default changed (`RETIRED_SHORTCUTS`), and adds the
    `actions` with shortcuts that the file doesn't list yet (added later), with their defaults, so that the file
    lists them. Values the user changed stay: if the user gave the default shortcut of an added action to another one,
    the added action doesn't get it (#326). Call it before the shortcuts are applied: an action's default comes
    from `Action.accelerators`, which returns an applied override instead. Returns whether `settings` changed.
 */
bool updateShortcutSettings(Setting settings, const(Action)[] actions) {
    bool changed;
    foreach (r; RETIRED_SHORTCUTS) {
        Setting s = settings[r.action];
        if (s && (s.isArray ? s.length > 0 && textsOf(s) == macDefault(r.value) : s.str == r.value)) {
            settings.remove(r.action);
            changed = true;
        }
    }
    foreach (a; actions) {
        string name = actionIdToName(a.id);
        const(Accelerator)[] acc = a.accelerators;
        if (!name || !acc.length || settings[name])
            continue;
        const(Accelerator)[] free;
        foreach (key; acc)
            if (!isChosenShortcut(settings, actions, key))
                free ~= key;
        if (free.length)
            writeShortcuts(settings, name, free);
        else
            settings[name] = NO_SHORTCUT;
        changed = true;
    }
    return changed;
}

private string[] textsOf(Setting array) {
    string[] res;
    foreach (i; 0 .. array.length)
        res ~= array[cast(int)i].str;
    return res;
}

/// how a default with Ctrl was saved on macOS, where the action has one with Cmd, too (#902); null for others
private string[] macDefault(string value) {
    Accelerator key;
    if (!key.parse(value) || !(key.keyFlags & KeyFlag.Control))
        return null;
    return [Accelerator(key.keyCode, (key.keyFlags & ~KeyFlag.Control) | KeyFlag.Command).toString, value];
}

/// whether a saved action has the shortcut `key`, or one that hides it (#902), that isn't one of its defaults: the user, or a preset, chose it.
/// Actions with the same default, for different widgets, don't take it from each other
private bool isChosenShortcut(Setting settings, const(Action)[] actions, const Accelerator key) {
    import dlangide.ui.shortcutmodel : hidesShortcut;
    import std.algorithm.searching : canFind;

    foreach (name, value; settings.map)
        foreach (text; value.isArray ? textsOf(value) : [value.str]) {
            Accelerator saved;
            if (saved.parse(text) && (saved == key || hidesShortcut(saved, key))
                    && !actions.canFind!(a => actionIdToName(a.id) == name && a.accelerators.canFind(saved)))
                return true;
        }
    return false;
}

/// Writes the shortcuts of an action, at least one, as `shortcuts.json` has them: one as a text, several as an array.
/// One that is also an old default is written as an array: `updateShortcutSettings()` takes only a text for the default
/// of that time, and would drop what the user has chosen (#817). A pair as `macDefault` has it is written the other way round
void writeShortcuts(Setting settings, string name, const(Accelerator)[] shortcuts) {
    string[] values;
    foreach (key; shortcuts)
        values ~= key.toString;
    bool retired;
    foreach (r; RETIRED_SHORTCUTS) {
        if (r.action != name)
            continue;
        retired = retired || values == [r.value];
        if (values.length == 2 && values == macDefault(r.value))
            values = [values[1], values[0]];
    }
    if (values.length == 1 && !retired)
        settings[name] = values[0];
    else
        settings[name] = values;
}

// saved shortcuts brought up to date (#731): an old default dropped, user values kept, new actions added
unittest {
    // whether `s` holds the shortcuts of `a` as saved: one as a string, several as an array (on macOS each Ctrl one
    // has a Cmd one too)
    bool savedAs(Setting s, const Action a) {
        const(Accelerator)[] keys = a.accelerators;
        if (!s)
            return false;
        if (keys.length == 1)
            return !s.isArray && s.str == keys[0].toString;
        if (!s.isArray || s.length != keys.length)
            return false;
        foreach (i, k; keys)
            if (s[cast(int)i].str != k.toString)
                return false;
        return true;
    }
    auto settings = new Setting();
    settings["IDEActions.DebugRestart"] = "F5";         // the old default
    settings["IDEActions.DebugStepOver"] = "Ctrl+F10";  // changed by the user
    settings["IDEActions.DebugStart"] = "Ctrl+Shift+F5";
    const(Action)[] actions = [ACTION_DEBUG_START, ACTION_DEBUG_CONTINUE, ACTION_DEBUG_RESTART,
        ACTION_DEBUG_STEP_OVER, ACTION_DEBUG_RUN_TO_CURSOR, ACTION_GO_TO_DEFINITION];
    assert(updateShortcutSettings(settings, actions));
    assert(settings["IDEActions.DebugRestart"] is null);
    assert(settings["IDEActions.DebugStepOver"] && settings["IDEActions.DebugStepOver"].str == "Ctrl+F10");
    assert(settings["IDEActions.DebugStart"].str == "Ctrl+Shift+F5");
    assert(settings["IDEActions.DebugContinue"] && settings["IDEActions.DebugContinue"].str == "F5"); // added
    assert(settings["IDEActions.DebugRunToCursor"] is null);      // no shortcut
    // several shortcuts
    Setting goTo = settings["IDEActions.GoToDefinition"];
    assert(ACTION_GO_TO_DEFINITION.accelerators.length >= 2 && savedAs(goTo, ACTION_GO_TO_DEFINITION));
    assert(goTo[goTo.length - 1].str == "F12");
    assert(!updateShortcutSettings(settings, actions));           // up to date now

    // Restart with a shortcut the user chose stays
    auto chosen = new Setting();
    chosen["IDEActions.DebugRestart"] = "Shift+F5";
    updateShortcutSettings(chosen, [ACTION_DEBUG_RESTART]);
    assert(chosen["IDEActions.DebugRestart"] && chosen["IDEActions.DebugRestart"].str == "Shift+F5");
    // the other old defaults: dropped (the defaults apply, then added as the current ones)
    auto old = new Setting();
    old["IDEActions.DebugStart"] = "F5";
    old["IDEActions.GetCompletionSuggestions"] = "Shift+G";
    old["IDEActions.GoToDefinition"] = "Ctrl+G";
    assert(updateShortcutSettings(old, []));
    assert(old["IDEActions.DebugStart"] is null && old["IDEActions.GetCompletionSuggestions"] is null
        && old["IDEActions.GoToDefinition"] is null);
    old["IDEActions.GetCompletionSuggestions"] = "Ctrl+Shift+G";
    assert(updateShortcutSettings(old, []) && old["IDEActions.GetCompletionSuggestions"] is null);
    updateShortcutSettings(old, [ACTION_DEBUG_START]);
    assert(savedAs(old["IDEActions.DebugStart"], ACTION_DEBUG_START));
    assert(!savedAs(old["IDEActions.DebugStart"], ACTION_DEBUG_CONTINUE));
    // only an action added: changed too (saved)
    auto added = new Setting();
    added["IDEActions.DebugStart"] = "Ctrl+Shift+F5";
    assert(updateShortcutSettings(added, [ACTION_DEBUG_START, ACTION_DEBUG_CONTINUE]));
    assert(added["IDEActions.DebugContinue"].str == "F5");
}

// "Open workspace" gave its shortcut to Organize imports (#902)
unittest {
    const(Action)[] actions = [ACTION_FILE_OPEN_WORKSPACE, ACTION_ORGANIZE_IMPORTS];
    enum string open = "IDEActions.FileOpenWorkspace", organize = "IDEActions.OrganizeImports";
    static string last(Setting s) {
        return s.isArray ? textsOf(s)[$ - 1] : s.str; // on macOS after the one with Cmd
    }
    foreach (saved; [["Ctrl+Shift+O"], macDefault("Ctrl+Shift+O")]) {
        auto old = new Setting();
        if (saved.length == 1)
            old[open] = saved[0];
        else
            old[open] = saved;
        assert(updateShortcutSettings(old, actions) && last(old[open]) == "Ctrl+K Ctrl+O" && last(old[organize]) == "Ctrl+Shift+O");
        assert(!updateShortcutSettings(old, actions));
        // chosen by the user later
        Accelerator[] keys;
        foreach (text; saved) {
            Accelerator key;
            assert(key.parse(text));
            keys ~= key;
        }
        auto chosen = new Setting();
        writeShortcuts(chosen, open, keys);
        updateShortcutSettings(chosen, actions);
        assert(textsOf(chosen[open]).length == saved.length && last(chosen[open]).length);
    }
    // removed by the user
    auto removed = new Setting();
    string[] none;
    removed["IDEActions.DebugStart"] = none;
    updateShortcutSettings(removed, [ACTION_DEBUG_START]);
    assert(removed["IDEActions.DebugStart"].isArray && !removed["IDEActions.DebugStart"].length);
    // Ctrl+K alone would not work any more
    auto eclipse = new Setting();
    eclipse["EditorActions.FindNext"] = "Ctrl+K";
    eclipse[open] = "Ctrl+Shift+O";
    assert(updateShortcutSettings(eclipse, actions) && last(eclipse[organize]) == "Ctrl+Shift+O");
    version (OSX) {} else
        assert(eclipse[open].str == NO_SHORTCUT);
}

// an added action doesn't take a shortcut that the user gave to another one (#326)
unittest {
    static string[] shortcutsOf(Setting s) {
        if (!s.isArray)
            return [s.str];
        string[] res;
        foreach (i; 0 .. s.length)
            res ~= s[cast(int)i].str;
        return res;
    }
    const(Action)[] actions = STD_IDE_ACTIONS;
    enum string name = "IDEActions.ViewToggleFullscreen";
    auto free = new Setting();
    assert(updateShortcutSettings(free, actions) && shortcutsOf(free[name]) == ["Alt+Enter"]);
    auto text = new Setting();
    text["IDEActions.ProjectSettings"] = "Alt+Enter"; // as the Eclipse preset
    assert(updateShortcutSettings(text, actions) && shortcutsOf(text[name]) == [NO_SHORTCUT]);
    assert(shortcutsOf(text["IDEActions.ProjectSettings"]) == ["Alt+Enter"]);
    assert(!updateShortcutSettings(text, actions));
    auto array = new Setting();
    array["IDEActions.ProjectSettings"] = ["Ctrl+F9", "Alt+Enter"];
    array["IDEActions.DebugStepOver"] = "F12"; // one of several: the others stay
    assert(updateShortcutSettings(array, actions) && shortcutsOf(array[name]) == [NO_SHORTCUT]);
    const string[] goTo = shortcutsOf(array["IDEActions.GoToDefinition"]);
    assert(goTo.length == ACTION_GO_TO_DEFINITION.accelerators.length - 1 && goTo[$ - 1] != "F12");
    // the same default of two actions
    const(Action)[] same = [new Action(IDEActions.ViewToggleFullscreen, "a"c, null, KeyCode.F9, 0),
        new Action(IDEActions.ProjectSettings, "b"c, null, KeyCode.F9, 0)];
    auto both = new Setting();
    assert(updateShortcutSettings(both, same) && shortcutsOf(both[name]) == ["F9"]
        && shortcutsOf(both["IDEActions.ProjectSettings"]) == ["F9"]);
}
