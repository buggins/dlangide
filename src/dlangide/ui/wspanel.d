module dlangide.ui.wspanel;

import std.string;
import dlangui;
import dlangide.workspace.workspace;
import dlangide.workspace.project;
import dlangide.workspace.folderwatch;
import dlangide.ui.commands;

enum ProjectItemType : int {
    None,
    SourceFile,
    SourceFolder,
    Project,
    Workspace,
    /// "Standard Library" and "DUB Libraries" nodes of a project (#279)
    LibraryGroup
}

/// marks of files in the Workspace Explorer (flags of TreeItem.marks); folders and projects show what their files have
enum FileMark : uint {
    /// open in an editor with unsaved changes
    Unsaved = 1,
    /// the last build reported errors in the file
    Error = 2,
    /// the last build reported warnings or deprecations in the file
    Warning = 4,
}

interface SourceFileSelectionHandler {
    bool onSourceFileSelected(ProjectSourceFile file, bool activate);
}

interface WorkspaceActionHandler {
    bool onWorkspaceAction(const Action a);
}

class WorkspacePanel : DockWindow {
    protected Workspace _workspace;
    protected TreeWidget _tree;
    /// import folders of the standard library for a project (the project's compiler), for the "Standard Library" node
    string[] delegate(Project project) standardLibraryPaths;
    /// title bar toggle: the tree follows the active editor (#341)
    protected ImageCheckButton _linkWithEditorButton;
    /// called when the user switches "Link with Editor" on or off
    void delegate(bool linked) onLinkWithEditorChange;

    /// true if the tree selection follows the active editor (title bar toggle button)
    @property bool linkWithEditor() { return _linkWithEditorButton.checked; }
    @property void linkWithEditor(bool linked) { _linkWithEditorButton.checked = linked; }

    /// handle source file selection change
    Signal!SourceFileSelectionHandler sourceFileSelectionListener;
    Signal!WorkspaceActionHandler workspaceActionListener;

    this(string id) {
        super(id);
        workspace = null;
        //layoutWidth = 200;
        _caption.text = UIString.fromId("PANEL_WORKSPACE_EXPLORER"c);
        // "Link with Editor" toggle left of the Close button, as in Eclipse
        _linkWithEditorButton = new ImageCheckButton("LINK_WITH_EDITOR", "link-with-editor");
        _linkWithEditorButton.tooltipText = UIString.fromId("HINT_LINK_WITH_EDITOR"c);
        _linkWithEditorButton.checked = true;
        _linkWithEditorButton.click = delegate(Widget source) {
            if (onLinkWithEditorChange)
                onLinkWithEditorChange(_linkWithEditorButton.checked);
            return true;
        };
        _captionLayout.insertChild(_linkWithEditorButton, _captionLayout.childIndex(_closeButton));
        acceleratorMap.add([ACTION_PROJECT_FOLDER_EXPAND_ALL, ACTION_PROJECT_FOLDER_COLLAPSE_ALL,
            ACTION_PROJECT_FOLDER_REFRESH, ACTION_PROJECT_FOLDER_RENAME_ITEM,
            ACTION_PROJECT_FOLDER_REMOVE_ITEM, ACTION_PROJECT_FOLDER_OPEN_ITEM]);
    }

    /// selects the item of the file or folder `path` (normalized), as `selectItem`
    bool selectPath(string path) {
        TreeItem item = _tree.findItemById(path);
        if (!item)
            return false;
        foreach (expanded; expandAncestors(item))
            onTreeExpandedStateChange(_tree.items, expanded);
        _tree.makeItemVisible(item);
        _tree.selectItem(item);
        return true;
    }

    /// the folder `oldDir` was renamed to `newDir` (#289): the expanded states of it and of its folders go with it
    void folderMoved(string oldDir, string newDir) {
        import dlangide.ui.renamefolder : movedPath;
        if (!_workspace)
            return;
        bool[string] states;
        foreach (path, expanded; _itemStates)
            states[movedPath(path, oldDir, newDir)] = expanded;
        _itemStates = states;
        _workspace.expandedItems = _itemStates.keys;
    }

    bool selectItem(ProjectItem projectItem) {
        if (projectItem) {
            TreeItem item = _tree.findItemById(projectItem.filename);
            if (!item && fillLibraryGroupOf(projectItem.filename))
                item = _tree.findItemById(projectItem.filename); // a library file (#633)
            if (item) {
                // expandedChange is sent only for toggles: the expanded ancestors' states are saved here
                foreach (expanded; expandAncestors(item))
                    onTreeExpandedStateChange(_tree.items, expanded);
                _tree.makeItemVisible(item);
                _tree.selectItem(item);
                return true;
            }
        } else {
            _tree.clearSelection();
            return true;
        }
        return false;
    }

    /// expands every collapsed ancestor of an item, so that it is shown; an expanded one stays expanded (a toggle of
    /// the parent collapsed it when only a grandparent was collapsed, #762); returns the items it expanded
    static TreeItem[] expandAncestors(TreeItem item) {
        TreeItem[] collapsed;
        for (TreeItem p = item.parent; p; p = p.parent)
            if (!p.expanded)
                collapsed ~= p;
        if (item.parent)
            item.parent.expand(); // expands its parents too
        TreeItem[] expanded;
        foreach (p; collapsed)
            if (p.expanded) // a lazy item that couldn't be filled stays collapsed
                expanded ~= p;
        return expanded;
    }

    unittest {
        auto items = new TreeItems();
        scope(exit) destroy(items);
        TreeItem project = items.newChild("project", "project"d);
        TreeItem source = project.newChild("source", "source"d);
        TreeItem pkg = source.newChild("pkg", "pkg"d);
        TreeItem file = pkg.newChild("file", "file.d"d);
        // a project collapsed above expanded folders (after a reload): only the project is expanded
        source.expand();
        pkg.expand();
        project.collapse();
        assert(!file.isVisible);
        assert(expandAncestors(file) == [project]);
        assert(file.isVisible && pkg.expanded && source.expanded);
        // all shown: nothing changes
        assert(expandAncestors(file).length == 0 && file.isVisible);
        // several collapsed levels
        project.collapse();
        source.collapse();
        assert(expandAncestors(file) == [source, project]);
        assert(file.isVisible);
    }

    void onTreeItemSelected(TreeItems source, TreeItem selectedItem, bool activated) {
        if (!selectedItem)
            return;
        if (_workspace) {
            // save selected item id
            ProjectItem item = cast(ProjectItem)selectedItem.objectParam;
            if (item) {
                string id = item.filename;
                if (id)
                    _workspace.selectedWorkspaceItem = id;
            }
        }
        if (selectedItem.intParam == ProjectItemType.SourceFile) {
            // file selected
            if (sourceFileSelectionListener.assigned) {
                ProjectSourceFile sourceFile = cast(ProjectSourceFile)selectedItem.objectParam;
                if (sourceFile) {
                    sourceFileSelectionListener(sourceFile, activated);
                }
            }
        } else if (selectedItem.intParam == ProjectItemType.SourceFolder) {
            // folder selected
        }
    }

    override protected Widget createBodyWidget() {
        _tree = new TreeWidget("wstree", ScrollBarMode.Auto, ScrollBarMode.Auto);
        _tree.layoutWidth(FILL_PARENT).layoutHeight(FILL_PARENT);
        // rows drawn by one reused widget, only the visible ones: large workspaces have thousands of items (#633)
        _tree.adapter = new TreeItemsAdapter();
        _tree.childrenNeeded = &onTreeChildrenNeeded;
        _tree.selectionChange = &onTreeItemSelected;
        _tree.expandedChange.connect(&onTreeExpandedStateChange);
        _tree.fontSize = WIDGET_STYLE_CONSOLE ? 16 : makePointSize(12); // 16 px at 100% (#547)
        _tree.noCollapseForSingleTopLevelItem = true;
        _tree.popupMenu = &onTreeItemPopupMenu;
        _tree.items.markDefs = [
            TreeItemMark(FileMark.Unsaved, "emblem-modified", OverlayCorner.TopRight, 0, UIString.fromId("MARK_UNSAVED_CHANGES"c).value, '*'),
            TreeItemMark(FileMark.Error, "emblem-error", OverlayCorner.BottomLeft, 10, UIString.fromId("MARK_BUILD_ERRORS"c).value, '!'),
            TreeItemMark(FileMark.Warning, "emblem-warning", OverlayCorner.BottomLeft, 5, UIString.fromId("MARK_BUILD_WARNINGS"c).value, '?'),
        ];

        _workspacePopupMenu = workspacePopupMenuItems();
        _projectPopupMenu = projectPopupMenuItems();
        _folderPopupMenu = folderPopupMenuItems();
        _packagePopupMenu = folderPopupMenuItems(true);
        _filePopupMenu = filePopupMenuItems();
        _modulePopupMenu = filePopupMenuItems(true);
        return _tree;
    }

    /// the context menus of the tree: workspace, project, folder and file (functions for the unittest of the
    /// access keys, #630)
    package static MenuItem workspacePopupMenuItems() {
        MenuItem res = new MenuItem();
        res.add(ACTION_FILE_NEW_PROJECT,
                ACTION_PROJECT_FOLDER_REFRESH,
                ACTION_FILE_WORKSPACE_CLOSE,
                ACTION_PROJECT_FOLDER_EXPAND_ALL,
                ACTION_PROJECT_FOLDER_COLLAPSE_ALL
                );
        return res;
    }

    package static MenuItem projectPopupMenuItems() {
        MenuItem res = new MenuItem();
        res.add(ACTION_PROJECT_SET_STARTUP,
                ACTION_PROJECT_FOLDER_REFRESH,
                //ACTION_FILE_NEW_DIRECTORY,
                //ACTION_PROJECT_FOLDER_OPEN_ITEM,
                ACTION_PROJECT_BUILD,
                ACTION_PROJECT_REBUILD,
                ACTION_PROJECT_CLEAN,
                ACTION_PROJECT_UPDATE_DEPENDENCIES,
                ACTION_PROJECT_REVEAL_IN_EXPLORER,
                ACTION_PROJECT_SETTINGS,
                ACTION_PROJECT_FOLDER_EXPAND_ALL,
                ACTION_PROJECT_FOLDER_COLLAPSE_ALL
                //ACTION_PROJECT_FOLDER_REMOVE_ITEM
                );
        return res;
    }

    /// ditto; `movable`: a package, with Move (#328)
    package static MenuItem folderPopupMenuItems(bool movable = false) {
        MenuItem res = new MenuItem();
        res.add(ACTION_FILE_NEW_SOURCE_FILE, 
                ACTION_FILE_NEW_DIRECTORY,
                ACTION_PROJECT_FOLDER_REFRESH, ACTION_PROJECT_FOLDER_OPEN_ITEM,
                ACTION_PROJECT_REVEAL_IN_EXPLORER,
                ACTION_PROJECT_FOLDER_EXPAND_ALL, ACTION_PROJECT_FOLDER_COLLAPSE_ALL,
                //ACTION_PROJECT_FOLDER_REMOVE_ITEM,
                ACTION_PROJECT_FOLDER_RENAME_ITEM // a package's modules follow (#289)
                );
        if (movable)
            res.add(ACTION_PROJECT_FOLDER_MOVE_ITEM);
        return res;
    }

    /// ditto; `movable`: a D module, with Move (#328)
    package static MenuItem filePopupMenuItems(bool movable = false) {
        MenuItem res = new MenuItem();
        res.add(ACTION_FILE_NEW_SOURCE_FILE, 
                ACTION_PROJECT_FOLDER_REFRESH,
                ACTION_PROJECT_FOLDER_OPEN_ITEM,
                ACTION_PROJECT_REVEAL_IN_EXPLORER,
                ACTION_PROJECT_FOLDER_REMOVE_ITEM,
                ACTION_PROJECT_FOLDER_RENAME_ITEM // a module's declaration and imports follow (#761)
                );
        if (movable)
            res.add(ACTION_PROJECT_FOLDER_MOVE_ITEM);
        return res;
    }

    protected MenuItem _workspacePopupMenu;
    protected MenuItem _projectPopupMenu;
    protected MenuItem _folderPopupMenu;
    protected MenuItem _packagePopupMenu;
    protected MenuItem _filePopupMenu;
    protected MenuItem _modulePopupMenu;
    // the item of the context menu or of a key action, by id: the tree can be rebuilt meanwhile (#486)
    protected string _popupMenuSelectedItemId;
    protected void onPopupMenuItem(MenuItem item) {
        if (item.action)
            handleAction(item.action);
    }

    protected MenuItem onTreeItemPopupMenu(TreeItems source, TreeItem selectedItem) {
        MenuItem menu = null;
        _popupMenuSelectedItemId = selectedItem.id;
        ProjectItem projectItem = cast(ProjectItem)selectedItem.objectParam;
        bool library = projectItem && projectItem.readOnly && cast(Project)projectItem is null;
        if (library || selectedItem.intParam == ProjectItemType.LibraryGroup) {
            menu = null; // library files and folders are read-only (#279)
        } else if (selectedItem.intParam == ProjectItemType.SourceFolder) {
            menu = movableItemName(projectItem) ? _packagePopupMenu : _folderPopupMenu;
        } else if (selectedItem.intParam == ProjectItemType.SourceFile) {
            menu = movableItemName(projectItem) ? _modulePopupMenu : _filePopupMenu;
        } else if (selectedItem.intParam == ProjectItemType.Project) {
            menu = _projectPopupMenu;
        } else if (selectedItem.intParam == ProjectItemType.Workspace) {
            menu = _workspacePopupMenu;
        }
        if (menu && menu.subitemCount) {
            for (int i = 0; i < menu.subitemCount; i++) {
                Action a = menu.subitem(i).action.clone();
                a.objectParam = selectedItem.objectParam;
                menu.subitem(i).action = a;
                //menu.subitem(i).menuItemAction = &handleAction;
            }
            //menu.onMenuItem = &onPopupMenuItem;
            //menu.menuItemClick = &onPopupMenuItem;
            menu.menuItemAction = &handleAction;
            menu.updateActionState(this);
            return menu;
        }
        return null;
    }

    /// the full name of a D module or package Move starts from (#328), or null if it can't be moved
    static string movableItemName(ProjectItem item) {
        import dlangide.tools.d.dcdreferences : normalizedFileName;
        import dlangide.ui.renamefolder : movableName;
        if (!item || !item.project || item.readOnly || (!cast(ProjectFolder)item && !cast(ProjectSourceFile)item))
            return null;
        // the innermost source folder of all the workspace's projects: another project's may be nested in this one's
        string[] sourcePaths;
        if (item.project.workspace)
            foreach (p; item.project.workspace.projects)
                sourcePaths ~= p.sourcePaths;
        else
            sourcePaths = item.project.sourcePaths.dup;
        return movableName(normalizedFileName(item.filename), cast(ProjectFolder)item !is null, sourcePaths);
    }

    @property Workspace workspace() {
        return _workspace;
    }

    /// returns currently selected project item
    @property ProjectItem selectedProjectItem() {
        TreeItem ti = _tree.items.selectedItem;
        if (!ti)
            return null;
        Object obj = ti.objectParam;
        if (!obj)
            return null;
        return cast(ProjectItem)obj;
    }

    ProjectSourceFile findSourceFileItem(string filename, bool fullFileName=true, dstring projectName=null) {
        if (_workspace)
            return _workspace.findSourceFileItem(filename, fullFileName, projectName);
        return null;
    }

    /// expand or collapse a tree item as saved; call it after adding the item's children
    protected void restoreExpandedState(TreeItem item, string itemPath) {
        if (restoreItemState(itemPath))
            item.expand();
        else
            item.collapse();
    }

    /// a library group node (#633): the project, and the folders whose files it shows (for lookups and marks
    /// while it is not filled)
    protected static struct LibraryGroup {
        Project project;
        string[] folders;
    }
    /// the library group nodes by id; they get their children when first expanded, or when a file in them is
    /// selected (#633)
    protected LibraryGroup[string] _libraryGroups;
    /// true when the saved selection was found in a library group while the tree is loaded: the other groups with
    /// the same folders stay unfilled
    protected bool _selectionGroupFilled;

    /// "Standard Library" and "DUB Libraries" nodes of a project, collapsed unless saved expanded (#279); filled
    /// when first expanded (#633: each project has its own, so a workspace of 10 projects had the standard library
    /// and its DUB libraries ten times in the tree, also while collapsed)
    protected void addLibraryItems(TreeItem projectItem, Project project) {
        string[] stdPaths = existingStandardLibraryPaths(project);
        if (stdPaths.length)
            addLibraryGroup(projectItem, project, stdPaths, project.filename ~ STDLIB_SUFFIX,
                    "WORKSPACE_STANDARD_LIBRARY");
        string[] depFolders;
        foreach (dep; project.dependencies)
            depFolders ~= dep.dir;
        if (depFolders.length)
            addLibraryGroup(projectItem, project, depFolders, project.filename ~ DUB_LIBRARIES_SUFFIX,
                    "WORKSPACE_DUB_LIBRARIES");
    }

    /// ids of the library group nodes: the project file name and a suffix
    protected enum STDLIB_SUFFIX = "#stdlib";
    /// ditto
    protected enum DUB_LIBRARIES_SUFFIX = "#dub";

    /// the standard library folders of the project's compiler that exist
    protected string[] existingStandardLibraryPaths(Project project) {
        import std.file : exists, isDir;
        string[] res;
        foreach (path; standardLibraryPaths ? standardLibraryPaths(project) : null)
            if (exists(path) && isDir(path))
                res ~= path;
        return res;
    }

    protected void addLibraryGroup(TreeItem projectItem, Project project, string[] folders, string id,
            string labelId) {
        // lazy before it is in the tree: made lazy there, a new (expanded) item would be reported collapsed
        auto group = new TreeItem(id, UIString.fromId(labelId).value, "folder");
        group.intParam = ProjectItemType.LibraryGroup;
        group.lazyChildren = true;
        projectItem.addChild(group);
        _libraryGroups[id] = LibraryGroup(project, folders);
        // filled now if it holds the saved selection (the first such group only), so that it is selected again
        string selected = _workspace ? _workspace.selectedWorkspaceItem : null;
        if (!_selectionGroupFilled && selected.length && isInFolders(selected, folders)) {
            _selectionGroupFilled = true;
            fillLibraryGroup(group);
        }
        restoreExpandedState(group, id); // a saved expanded group is filled now
    }

    /// true if `filename` is in one of the folders (or below)
    protected static bool isInFolders(string filename, string[] folders) {
        import std.path : filenameCmp;
        // compared by path components: a cut at the folder's length in bytes could end inside a character that
        // the file name spells with another number of bytes (#646)
        string[] fn = pathComponents(filename);
        foreach (folder; folders) {
            string[] dir = pathComponents(folder);
            if (!dir.length || fn.length <= dir.length)
                continue; // (an empty folder name contains nothing)
            bool inside = true;
            foreach (i, part; dir) {
                // as `std.path.filenameCmp` compares names: case-insensitive on Windows and macOS (by
                // character, close to the file systems' rules)
                if (filenameCmp(fn[i], part) != 0) {
                    inside = false;
                    break;
                }
            }
            if (inside)
                return true;
        }
        return false;
    }

    /// the components of a normalized path; on macOS in Unicode normalization form C (HFS+ stores names
    /// decomposed, the same name may come precomposed from elsewhere)
    protected static string[] pathComponents(string path) {
        import std.path : buildNormalizedPath, pathSplitter;
        import std.array : array;
        string p = buildNormalizedPath(path);
        version (OSX) {
            import std.uni : normalize, NFC;
            p = normalize!NFC(p);
        }
        return pathSplitter(p).array;
    }

    unittest {
        version (Windows) {
            string[] folders = [`C:\D\dmd2\src\phobos`, `C:\dub\inilike\1.2.3\inilike\`];
            assert(isInFolders(`C:\D\dmd2\src\phobos\std\array.d`, folders));
            assert(isInFolders(`c:\d\DMD2\src\phobos\std\array.d`, folders)); // case-insensitive file names
            assert(isInFolders(`C:/D/dmd2/src/phobos/std/array.d`, folders));
            assert(isInFolders(`C:\dub\inilike\1.2.3\inilike\source\inilike\common.d`, folders));
            assert(!isInFolders(`C:\D\dmd2\src\phobos2\std\array.d`, folders)); // a longer folder name
            assert(!isInFolders(`C:\D\dmd2\src\phobos`, folders)); // the folder itself
            // a character whose other case (as std.uni.toLower maps it) has another length in UTF-8: U+1E9E (3
            // bytes), lower case U+00DF (2 bytes) (#646)
            assert(isInFolders("C:\\stra\u00DFe\\x.d", ["C:\\STRA\u1E9EE"]));
            assert(isInFolders("C:\\STRA\u1E9EE\\x.d", ["C:\\stra\u00DFe"]));
        } else {
            string[] folders = ["/usr/include/dlang/dmd", "/home/u/.dub/packages/inilike/1.2.3/inilike/"];
            assert(isInFolders("/usr/include/dlang/dmd/std/array.d", folders));
            assert(isInFolders("/usr//include/dlang/./dmd/std/array.d", folders)); // normalized
            assert(isInFolders("/home/u/.dub/packages/inilike/1.2.3/inilike/source/inilike/common.d", folders));
            assert(!isInFolders("/usr/include/dlang/dmd2/std/array.d", folders)); // a longer folder name
            assert(!isInFolders("/usr/include/dlang/dmd", folders)); // the folder itself
            // file names as std.path.filenameCmp compares them: case-insensitive on macOS (#644)
            version (OSX) {
                assert(isInFolders("/usr/include/dlang/DMD/std/array.d", folders));
                // other lengths in UTF-8: another case (U+1E9E, lower case U+00DF), decomposed `e` + U+0301 (#646)
                assert(isInFolders("/stra\u00DFe/x.d", ["/STRA\u1E9EE"]));
                assert(isInFolders("/caf\u00E9/x.d", ["/cafe\u0301"]) && isInFolders("/cafe\u0301/x.d", ["/caf\u00E9"]));
            } else {
                assert(!isInFolders("/usr/include/dlang/DMD/std/array.d", folders));
                assert(!isInFolders("/caf\u00E9/x.d", ["/cafe\u0301"])); // other names on Linux
            }
            assert(isInFolders("/a/b\u00E9c/x.d", ["/a/b\u00E9c"]) && !isInFolders("/a/b\u00E9cd/x.d", ["/a/b\u00E9c"]));
        }
        assert(!isInFolders("array.d", null));
        assert(!isInFolders("array.d", [""]) && !isInFolders("/a/array.d", [""])); // (#646)
        version (Windows)
            assert(isInFolders(`C:\a\array.d`, [`C:\`]));
        else
            assert(isInFolders("/a/array.d", ["/"])); // the root contains every absolute path
    }

    /// fills a library group node when it is first expanded (#633)
    protected void onTreeChildrenNeeded(TreeItems source, TreeItem item) {
        if (item.intParam == ProjectItemType.LibraryGroup)
            fillLibraryGroup(item);
    }

    /// adds the children of a library group node; its expanded state doesn't change
    protected void fillLibraryGroup(TreeItem group) {
        group.lazyChildren = false; // when not called for its first expand
        LibraryGroup* g = group.id in _libraryGroups;
        if (!g)
            return;
        if (group.id.endsWith(STDLIB_SUFFIX))
            addStandardLibraryFolders(group, g.project, g.folders);
        else
            addDubLibraries(group, g.project);
        applyMarks(); // marks of the new files, and of the group and its parents from them
    }

    /// fills the first unfilled library group, in tree order, that holds `filename`; false if none does
    protected bool fillLibraryGroupOf(string filename) {
        TreeItem found;
        void walk(TreeItem item) {
            if (found)
                return;
            if (item.intParam == ProjectItemType.LibraryGroup) {
                if (LibraryGroup* g = item.id in _libraryGroups)
                    if (item.lazyChildren && isInFolders(filename, g.folders))
                        found = item;
                return;
            }
            for (int i = 0; i < item.childCount; i++)
                walk(item.child(i));
        }
        walk(_tree.items);
        if (found)
            fillLibraryGroup(found);
        return found !is null;
    }

    /// the standard library folders, read now
    protected void addStandardLibraryFolders(TreeItem group, Project project, string[] paths) {
        foreach (path; paths) {
            auto folder = new ProjectFolder(path);
            folder.project = project; // completion in its files uses the project's import paths
            folder.readOnly = true;
            folder.loadItems();
            TreeItem f = group.newChild(folder.filename, libraryFolderName(folder.filename), "folder");
            f.intParam = ProjectItemType.SourceFolder;
            f.objectParam = folder;
            addProjectItems(f, folder);
            restoreExpandedState(f, folder.filename);
        }
    }

    /// the project's DUB packages
    protected void addDubLibraries(TreeItem group, Project project) {
        foreach (dep; sortedDependencies(project)) {
            TreeItem d = group.newChild(dep.filename, dep.originalName ~ " "d ~ toUTF32(dep.dependencyVersion), "project-d-dependency");
            d.intParam = ProjectItemType.Project;
            d.objectParam = dep;
            addProjectItems(d, dep.items);
            restoreExpandedState(d, dep.filename);
        }
    }

    /// the project's DUB packages: direct dependencies first, each group by name
    protected static Project[] sortedDependencies(Project project) {
        import std.algorithm : sort, canFind;
        import std.uni : icmp;
        string[] direct = project.directDependencyNames;
        Project[] res = project.dependencies.dup;
        bool isDirect(Project p) { return direct.canFind(toUTF8(p.originalName)); }
        sort!((a, b) => isDirect(a) != isDirect(b) ? isDirect(a) : icmp(a.originalName, b.originalName) < 0)(res);
        return res;
    }

    /// shown name of a standard library folder: "druntime/import" for generic last names, else the folder name
    protected static dstring libraryFolderName(string path) {
        import std.algorithm : canFind;
        import std.path : baseName, dirName;
        string name = baseName(path);
        if (["import", "include", "d", "src"].canFind(name))
            name = baseName(dirName(path)) ~ "/" ~ name;
        return toUTF32(name);
    }

    /// Adding elements to the tree
    void addProjectItems(TreeItem root, ProjectItem items) {
        for (int i = 0; i < items.childCount; i++) {
            ProjectItem child = items.child(i);
            if (child.isFolder) {
                TreeItem p = root.newChild(child.filename, child.name, "folder");
                p.intParam = ProjectItemType.SourceFolder;
                p.objectParam = child;
                addProjectItems(p, child);
                // after the children: expanding a child expands its parents too, so a collapsed folder with an
                // expanded subfolder was shown expanded (#342)
                restoreExpandedState(p, child.filename);
            } else {
                string icon = "text-other";
                if (child.isDSourceFile)
                    icon = "text-d";
                if (child.isJsonFile)
                    icon = "text-json";
                if (child.isDMLFile)
                    icon = "text-dml";
                TreeItem p = root.newChild(child.filename, child.name, icon);
                p.intParam = ProjectItemType.SourceFile;
                p.objectParam = child;
            }
        }
    }

    void updateDefault() {
        TreeItem defaultItem = null;
        if (_workspace && _tree.items.childCount && _workspace.startupProject) {
            for (int i = 0; i < _tree.items.child(0).childCount; i++) {
                TreeItem p = _tree.items.child(0).child(i);
                if (p.objectParam is _workspace.startupProject)
                    defaultItem = p;
            }
        }
        _tree.items.setDefaultItem(defaultItem);
    }

    /// map key to action
    override Action findKeyAction(uint keyCode, uint flags) {
        Action action = _acceleratorMap.findByKey(keyCode, flags);
        return action ? forSelectedItem(action) : super.findKeyAction(keyCode, flags);
    }

    /// ditto, for shortcuts with two steps
    override Action findStepsAction(const Accelerator pressed) {
        Action action = _acceleratorMap.findBySteps(pressed);
        return action ? forSelectedItem(action) : null;
    }

    /// the action, set up for the selected tree item; null if there is none
    private Action forSelectedItem(Action action) {
        TreeItem ti = _tree.items.selectedItem;
        if (!ti)
            return null;
        _popupMenuSelectedItemId = ti.id;
        action.objectParam = ti.objectParam;
        return action;
    }

    void expandAll(const Action a) {
        if (!_workspace)
            return;
        if (TreeItem ti = _tree.items.findItemById(_popupMenuSelectedItemId))
            ti.expandAll();
    }

    void collapseAll(const Action a) {
        if (!_workspace)
            return;
        if (TreeItem ti = _tree.items.findItemById(_popupMenuSelectedItemId))
            ti.collapseAll();
    }

    protected bool[string] _itemStates;
    protected bool _itemStatesDirty;
    protected void readExpandedStateFromWorkspace() {
        _itemStates.clear();
        if (_workspace) {
            string[] items = _workspace.expandedItems;
            foreach(item; items)
                _itemStates[item] = true;
        }
    }

    /// Saving items collapse/expand state
    protected void saveItemState(string itemPath, bool expanded) {
        bool changed = restoreItemState(itemPath) != expanded;
        if (!_itemStatesDirty && changed)
            _itemStatesDirty = true;
        if (changed) {
            if (expanded) {
                _itemStates[itemPath] = true;
            } else {
                _itemStates.remove(itemPath);
            }
            string[] items;
            items.assumeSafeAppend;
            foreach(k,v; _itemStates) {
                items ~= k;
            }
            _workspace.expandedItems = items;
            debug Log.d("stored Expanded state ", expanded, " for ", itemPath);
        }
    }
    /// Is need to expand item?
    protected bool restoreItemState(string itemPath) {
        if (auto p = itemPath in _itemStates) {
            // Item itself must expand, but upper items may be collapsed
            return *p;
            /*
            auto path = itemPath;
            while (path.length > 0 && !path.endsWith("src") && path in _itemStates) {
                auto pos = lastIndexOf(path, '/');
                path = pos > -1 ? path[ 0 ..  pos ] : "";
            }
            if (path.length == 0 || path.endsWith("src")) {
                debug Log.d("restored Expanded state for ", itemPath);
                return *p;
            }
            */
        }
        return false;
    }

    void onTreeExpandedStateChange(TreeItems source, TreeItem item) {
        bool expanded = item.expanded;
        ProjectItem prjItem = cast(ProjectItem)item.objectParam;
        // a project node's is the project: saved by its file name, as reloadItems restores it (#762)
        Project project = cast(Project)item.objectParam;
        // library group nodes have no project item: their state is saved by id (#279)
        string fn = prjItem ? prjItem.filename : project ? project.filename
            : (item.intParam == ProjectItemType.LibraryGroup ? item.id : null);
        if (fn) {
            debug Log.d("onTreeExpandedStateChange expanded=", expanded, " fn=", fn);
            saveItemState(fn, expanded);
        }
    }

    /// marks of files, by normalized full path
    protected uint[string] _fileMarks;

    /// set or clear a mark of a file
    void setFileMark(string filename, uint flag, bool on) {
        import std.path : buildNormalizedPath;
        string key = buildNormalizedPath(filename);
        uint m = _fileMarks.get(key, 0);
        uint nm = on ? (m | flag) : (m & ~flag);
        if (nm == m)
            return;
        if (nm)
            _fileMarks[key] = nm;
        else
            _fileMarks.remove(key);
        applyMarks();
    }

    /// clear the given flags of all files, then set flags for the given files
    void replaceFileMarks(uint flags, uint[string] fileFlags) {
        import std.path : buildNormalizedPath;
        foreach (key; _fileMarks.keys) {
            uint m = _fileMarks[key] & ~flags;
            if (m)
                _fileMarks[key] = m;
            else
                _fileMarks.remove(key);
        }
        foreach (fn, f; fileFlags) {
            string key = buildNormalizedPath(fn);
            uint m = _fileMarks.get(key, 0) | (f & flags);
            if (m)
                _fileMarks[key] = m;
        }
        applyMarks();
    }

    /// set tree item marks from the file marks; folders, projects and the workspace get the marks of their files
    protected void applyMarks() {
        import std.path : buildNormalizedPath;
        uint walk(TreeItem item) {
            if (item.intParam == ProjectItemType.SourceFile) {
                uint m = _fileMarks.get(buildNormalizedPath(item.id), 0);
                item.marks = m;
                return m;
            }
            uint m = 0;
            if (item.intParam == ProjectItemType.LibraryGroup && item.lazyChildren) {
                // not filled: the marks of the files in its folders (#633)
                if (LibraryGroup* g = item.id in _libraryGroups)
                    foreach (fn, fm; _fileMarks)
                        if (isInFolders(fn, g.folders))
                            m |= fm;
            }
            for (int i = 0; i < item.childCount; i++)
                m |= walk(item.child(i));
            if (item !is _tree.items)
                item.marks = m;
            return m;
        }
        walk(_tree.items);
    }

    void reloadItems() {
        _tree.expandedChange.disconnect(&onTreeExpandedStateChange);
        _tree.selectionChange.disconnect(&onTreeItemSelected);
        _tree.clearAllItems();
        _libraryGroups = null;
        _selectionGroupFilled = false;

        if (_workspace) {
            TreeItem defaultItem = null;
            TreeItem root = _tree.items.newChild(_workspace.filename, _workspace.name, "project-development");
            root.intParam = ProjectItemType.Workspace;
            root.objectParam = _workspace;
            foreach(project; _workspace.projects) {
                if (project.isDependency)
                    continue; // shown in "DUB Libraries" of the projects that use them (#279)
                TreeItem p = root.newChild(project.filename, project.name, "project-d");
                p.intParam = ProjectItemType.Project;
                p.objectParam = project;
                if (project && _workspace.startupProject is project)
                    defaultItem = p;
                addProjectItems(p, project.items);
                addLibraryItems(p, project);
                restoreExpandedState(p, project.filename); // after the children, see addProjectItems

            }
            _tree.items.setDefaultItem(defaultItem);
        } else {
            _tree.items.newChild("none", UIString.fromId("WORKSPACE_NONE"c).value, "project-development");
        }
        _tree.expandedChange.connect(&onTreeExpandedStateChange);
        _tree.selectionChange.connect(&onTreeItemSelected);
        applyMarks();

        // expand default project if no information about expanded items
        if (!_itemStates.length) {
            if (_workspace && _workspace.startupProject) {
                string fn = _workspace.startupProject.filename;
                TreeItem startupProjectItem = _tree.items.findItemById(fn);
                if (startupProjectItem) {
                    startupProjectItem.expand();
                    saveItemState(fn, true);
                }
            }
        }
        if (_workspace) {
            // restore selection
            string id = _workspace.selectedWorkspaceItem;
            _tree.selectItem(id);
        }

        updateDefault();
        syncFolderWatch();
    }

    protected WorkspaceFolderWatch _folderWatch;
    protected bool _watchFolders = true;

    /// watch the source folders of the workspace's projects and update the tree when other programs add or delete
    /// files there (#486); on by default
    @property void watchFolders(bool on) {
        _watchFolders = on;
        syncFolderWatch();
    }

    /// watches the source folders shown now (called after each rebuild of the tree: projects and folders change)
    protected void syncFolderWatch() {
        ProjectFolder[] folders;
        if (_watchFolders && _workspace) {
            foreach (project; _workspace.projects) {
                // libraries are read-only; path dependencies aren't (#559), but their files are shown in library
                // groups with items of their own: not updated, Refresh reads them again
                if (project.isDependency || !project.items)
                    continue;
                foreach (i; 0 .. project.items.childCount)
                    if (auto f = cast(ProjectFolder)project.items.child(i))
                        folders ~= f; // the source folders (see Project.findItems)
            }
        }
        if (!folders.length) {
            if (_folderWatch)
                _folderWatch.cancelAll();
            return;
        }
        if (!_folderWatch)
            _folderWatch = new WorkspaceFolderWatch(window, &onWatchedFoldersChanged);
        _folderWatch.sync(folders);
    }

    /// called after the project items changed (Refresh, changes on disk): items of files deleted and created again
    /// are new objects, open editors have to use them
    void delegate() sourceFilesChanged;

    /// folders were reloaded after changes on disk: their tree items are made again, the rest of the tree stays (the
    /// scroll position, the library groups, expanded folders and the selection); open editors of deleted files stay
    /// open with their "file deleted" message
    protected void onWatchedFoldersChanged(ProjectFolder[] folders) {
        TreeItem[] items;
        foreach (f; folders) {
            TreeItem item = folderItem(f);
            if (!item) {
                reloadItems(); // not in the tree as expected
                if (sourceFilesChanged)
                    sourceFilesChanged();
                return;
            }
            items ~= item;
        }
        TreeItem selected = _tree.items.selectedItem;
        string selectedId = selected ? selected.id : null;
        _tree.expandedChange.disconnect(&onTreeExpandedStateChange);
        _tree.selectionChange.disconnect(&onTreeItemSelected);
        foreach (i, item; items) {
            item.clear(); // clears the selection if it is below
            addProjectItems(item, folders[i]);
        }
        if (selectedId && !_tree.items.selectedItem)
            _tree.selectItem(selectedId, false); // the same file, if it is still there; no scrolling
        _tree.expandedChange.connect(&onTreeExpandedStateChange);
        _tree.selectionChange.connect(&onTreeItemSelected);
        applyMarks();
        if (sourceFilesChanged)
            sourceFilesChanged();
    }

    /// the tree item of a folder of the workspace's projects (not of a library group), null if there is none
    protected TreeItem folderItem(ProjectFolder folder) {
        TreeItem walk(TreeItem item) {
            if (item.objectParam is folder)
                return item;
            if (item.intParam == ProjectItemType.LibraryGroup)
                return null;
            for (int i = 0; i < item.childCount; i++)
                if (TreeItem res = walk(item.child(i)))
                    return res;
            return null;
        }
        return walk(_tree.items);
    }

    ~this() {
        if (inGCFinalizer())
            return;
        if (_folderWatch)
            _folderWatch.cancelAll();
    }

    @property void workspace(Workspace w) {
        _workspace = w;
        readExpandedStateFromWorkspace();
        reloadItems();
    }

    /// override to handle specific actions
    override bool handleAction(const Action a) {
        if (workspaceActionListener.assigned)
            return workspaceActionListener(a);
        return false;
    }

    override protected bool onCloseButtonClick(Widget source) {
        hide();
        return true;
    }

    /// hide workspace panel
    void hide() {
        visibility = Visibility.Gone;
        parent.layout(parent.pos);
    }

    // activate workspace panel if hidden
    void activate() {
        if (visibility == Visibility.Gone) {
            visibility = Visibility.Visible;
            parent.layout(parent.pos);
        }
        setFocus();
    }
}
