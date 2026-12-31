module dlangide.tools.d.dcdinterface;

import dlangui.core.logger;
import dlangui.core.files;
import dlangui.platforms.common.platform;
import ddebug.common.queue;

import core.thread;

import std.typecons;
import std.conv;
import std.string;
import std.datetime : Clock, seconds, SysTime;

import std.experimental.allocator;
import std.experimental.allocator.mallocator;
import std.experimental.allocator.gc_allocator;

import dcd.server.autocomplete;
import dcd.common.messages;
import dlangide.tools.d.symbollookup : SymbolLookup;
import dsymbol.modulecache;
public import dlangide.tools.d.dcdreferences : ReferenceTarget, SymbolReference;
import dlangide.tools.d.dcdreferences;
public import dlangide.tools.d.typeindex : TypeDeclaration;
import dlangide.tools.d.typeindex;
import dlangide.tools.d.importsearch : ImportCandidates, ImportSearch;
import dlangide.tools.d.outline : collectFileOutline, collectFileOutlineSafely, collectOutlineSafely, FileOutline, OutlineSymbol;
import dlangide.tools.d.classhierarchy;
public import dlangide.tools.d.definitionpreview : DefinitionPreview;
import dlangide.tools.d.definitionpreview : findDefinitionPreview;
import dlangide.tools.d.overview;
import dlangide.tools.d.renamechecks;
import dlangide.tools.d.symbolindex;

enum DCDResult : int {
    SUCCESS,
    NO_RESULT,
    FAIL,
}

struct CompletionSymbol {
    dstring name;
    char kind;
}

import dlangide.tools.d.codecompletion;
import dlangide.tools.editortool : CompletionTypes;

alias DocCommentsResultSet = Tuple!(DCDResult, "result", string[], "docComments");
alias FindDeclarationResultSet = Tuple!(DCDResult, "result", string, "fileName", ulong, "offset");
alias CompletionResultSet = Tuple!(DCDResult, "result", CompletionSymbol[], "output", CompletionTypes, "type");


/// Strips the decoration of /** */ and /++ +/ doc comments (leading "*" or "+" on lines,
/// like DMD's DDoc does) and leading and trailing empty lines from a doc comment returned by DCD.
/// The decoration character is taken from the first non-empty line.
string cleanDocComment(string doc) {
    import std.string : splitLines, strip, stripLeft;
    import std.array : join;
    string[] lines = doc.splitLines;
    while (lines.length && !lines[0].strip.length)
        lines = lines[1 .. $];
    while (lines.length && !lines[$ - 1].strip.length)
        lines = lines[0 .. $ - 1];
    if (!lines.length)
        return null;
    char deco = lines[0].stripLeft[0];
    if (deco == '*' || deco == '+') {
        foreach (ref line; lines) {
            string t = line.stripLeft;
            if (t.length && t[0] == deco) {
                t = t[1 .. $];
                if (t.length && t[0] == ' ')
                    t = t[1 .. $];
                line = t;
            }
        }
    }
    return lines.join("\n");
}

unittest {
    assert(cleanDocComment("Adds two numbers.\n\nReturns: the sum.") == "Adds two numbers.\n\nReturns: the sum.");
    assert(cleanDocComment(" * Equivalent to `write(args, '\\n')`.\n *\n * Params:\n *     args = items\n---\nvoid main()\n{\n}\n---\n ") ==
        "Equivalent to `write(args, '\\n')`.\n\nParams:\n    args = items\n---\nvoid main()\n{\n}\n---");
    assert(cleanDocComment("+ Text\n+ more\n") == "Text\nmore");
    assert(cleanDocComment(" \n ") is null);
}

class DCDTask {
    protected bool _cancelled;
    protected CustomEventTarget _guiExecutor;
    protected string[] _importPaths;
    protected string _filename;
    protected string _content;
    protected int _index;
    protected AutocompleteRequest request;
    this(CustomEventTarget guiExecutor, string[] importPaths, in string filename, in string content, int index) {
        _guiExecutor = guiExecutor;
        _importPaths = importPaths;
        _filename = filename;
        _content = content;
        _index = index;
    }
    @property bool cancelled() { return _cancelled; }
    /// a cancelled task never calls its callback, also when its result was already posted to the UI thread (#601):
    /// callers do their cleanup when they cancel (e.g. DEditorTool.cancelGetCompletions clears its task field)
    void cancel() {
        synchronized(this) {
            _cancelled = true;
        }
    }
    void createRequest() {
        request.sourceCode = cast(ubyte[])_content;
        request.fileName = _filename;
        request.cursorPosition = _index;
        request.importPaths = _importPaths;
    }
    void performRequest() {
        // override
    }
    void postResults() {
        // override
    }
    void execute() {
        if (_cancelled)
            return;
        createRequest();
        if (_cancelled)
            return;
        performRequest();
        synchronized(this) {
            if (_cancelled)
                return;
            if (_guiExecutor)
                _guiExecutor.executeInUiThread(&postResultsIfNotCancelled);
        }
    }
    /// runs `dg` in the UI thread unless the task is cancelled first (for results posted while it runs, #747)
    protected void postToUiThread(void delegate() dg) {
        synchronized(this) {
            if (_cancelled || !_guiExecutor)
                return;
            _guiExecutor.executeInUiThread(delegate() {
                synchronized(this) {
                    if (_cancelled)
                        return;
                }
                dg();
            });
        }
    }
    /// runs in the UI thread: a task cancelled after its result was posted doesn't deliver it (#601)
    private void postResultsIfNotCancelled() {
        synchronized(this) {
            if (_cancelled)
                return;
        }
        postResults();
    }
}

class ModuleCacheAccessor {
    protected ModuleCache _moduleCache;
    this(in string[] importPaths) {
        _moduleCache = ModuleCache();
        _moduleCache.addImportPaths(importPaths);
    }
    protected ModuleCache * getModuleCache(in string[] importPaths) {
        _moduleCache.addImportPaths(importPaths);
        return &_moduleCache;
    }
}

/// Async interface to DCD
class DCDInterface : Thread {

    import dsymbol.modulecache;
    ModuleCacheAccessor _moduleCache;
    protected BlockingQueue!DCDTask _queue;
    /// the task the DCD thread runs (null between tasks), for the destructor to cancel; guarded by `_currentTaskLock`
    private DCDTask _currentTask;
    private Object _currentTaskLock;
    /// searches taken from the queue while another search let waiting tasks run: they run after it, in queue order
    /// (DCD thread only)
    private DCDTask[] _deferredTasks;
    /// the types of each file read by Open Type, by `fileKey`, kept while the file's size and time stay (DCD thread
    /// only, #750)
    private CachedFile!(TypeDeclaration[])[string] _typeCache;
    /// the same with all declarations, for the tools of an AI agent (#854)
    private CachedFile!IndexedFile[string] _symbolCache;
    /// when the module cache was still empty, and the times of the files `readChangedFiles` has seen since, by `fileKey`
    private SysTime _started;
    private SysTime[string] _fileTimes;

    this() {
        super(&threadFunc);
        _queue = new BlockingQueue!DCDTask();
        _started = Clock.currTime;
        _currentTaskLock = new Object;
        name = "DCDthread";
        start();
    }

    ~this() {
        _queue.close();
        // a running find references task stops between files only when it is cancelled (#747): the window closes
        // without waiting for the rest of the search
        synchronized (_currentTaskLock) {
            if (_currentTask)
                _currentTask.cancel();
        }
        join();
        destroy(_queue);
        _queue = null;
        if (_moduleCache) {
            destroyModuleCache();
        }
    }

    protected void destroyModuleCache() {
        if (_moduleCache) {
            Log.d("DCD: destroying module cache");
            destroy(_moduleCache);
            _moduleCache = null;
            /*
            if (_astAllocator) {
                _astAllocator.deallocateAll();
                destroy(_astAllocator);
                _astAllocator = null;
            }
            */
        }
    }

    protected ModuleCache * getModuleCache(in string[] importPaths) {
        // TODO: clear cache if import paths removed or changed
        // hold several module cache instances - make cache of caches
        //destroyModuleCache();
        //if (!_astAllocator)
        //    _astAllocator = new ASTAllocator;
        if (!_moduleCache) {
            _moduleCache = new ModuleCacheAccessor(importPaths);
        }
        return _moduleCache.getModuleCache(importPaths);
        //return _moduleCache;
    }

    void threadFunc() {
        _moduleCache = new ModuleCacheAccessor(null);
        getModuleCache(null);
        Log.d("Starting DCD tasks thread");
        while (!_queue.closed()) {
            DCDTask task;
            if (_deferredTasks.length) {
                task = _deferredTasks[0];
                _deferredTasks = _deferredTasks[1 .. $];
            } else if (!_queue.get(task)) {
                break;
            }
            if (task && !task.cancelled) {
                // set under the lock with the check, so the destructor either cancels it or the loop ends here
                synchronized (_currentTaskLock) {
                    if (_queue.closed())
                        break;
                    _currentTask = task;
                }
                import std.file : getcwd;
                Log.d("Execute DCD task; current dir=", getcwd);
                task.execute();
                Log.d("DCD task execution finished");
                synchronized (_currentTaskLock)
                    _currentTask = null;
            }
        }
        Log.d("Exiting DCD tasks thread");
        destroyModuleCache();
    }

    /// runs the tasks waiting in the queue (completion, Go to Definition, doc comments), called by a long task between
    /// its steps in the DCD thread, so they don't wait for the end of a search (#747); other long tasks (searches,
    /// Open Type's list, #750) are deferred until the running one ends
    protected void runWaitingTasks() {
        DCDTask task;
        while (_queue.tryGet(task)) {
            if (cast(FindReferencesTask)task || cast(ReadFilesTask)task)
                _deferredTasks ~= task;
            else if (task && !task.cancelled)
                task.execute();
        }
    }

    /// puts files changed on disk into the module cache again. DCD does this itself only for the modules a file imports, not
    /// for those imported by them: their declarations would be found at their old places (DCD thread only). True if there were any
    private bool readChangedFiles(string[] files, string[] importPaths) {
        import dlangide.ui.renamefolder : isInFolder;
        import std.file : DirEntry;
        import std.path : baseName, dirName, relativePath, stripExtension;
        import std.array : replace;
        ModuleCache* cache = getModuleCache(importPaths);
        bool res;
        foreach (file; files) {
            try {
                auto entry = DirEntry(file);
                SysTime time = entry.timeLastModified;
                string key = fileKey(file);
                SysTime* known = key in _fileTimes;
                immutable bool changed = known ? *known != time : time > _started - 2.seconds;
                _fileTimes[key] = time;
                if (!changed || !entry.size) // DCD doesn't get over an empty file (its recursion guard stays)
                    continue;
                string location = file;
                foreach (path; importPaths) {
                    if (!isInFolder(file, normalizedFileName(path)))
                        continue;
                    // the spelling DCD has made from the module's name, the key in its cache
                    string name = relativePath(file, normalizedFileName(path)).stripExtension.replace("\\", "/");
                    if (name.baseName == "package" && name.dirName != ".")
                        name = name.dirName;
                    string found = cache.resolveImportLocation(name).data;
                    if (found.length && sameFile(normalizedFileName(found), file)) {
                        location = found;
                        break;
                    }
                }
                cache.cacheModule(location);
                res = true;
            } catch (Exception e) {
                // swallowed: a file that is deleted meanwhile or can't be read is no reason not to look in the others
                Log.w("DCD: can't read ", file, " again: ", e.msg);
            }
        }
        return res;
    }

    import dsymbol.modulecache;

    protected string dumpContext(string content, int pos) {
        if (pos >= 0 && pos <= content.length) {
            int start = pos;
            int end = pos;
            for (int i = 0; start > 0 && content[start - 1] != '\n' && i < 10; i++)
                start--;
            // correct utf8 codepoint bounds
            while(start + 1 < content.length && ((content[start] & 0xC0) == 0x80)) {
                start++;
            }
            for (int i = 0; end < content.length - 1 && content[end] != '\n' && i < 10; i++)
                end++;
            // correct utf8 codepoint bounds
            while(end + 1 < content.length && ((content[end] & 0xC0) == 0x80)) {
                end++;
            }
            return content[start .. pos] ~ "|" ~ content[pos .. end];
        }
        return "";
    }

    /// DCD doc comments task
    class ModuleCacheWarmupTask : DCDTask {

        this(CustomEventTarget guiExecutor, string[] importPaths) {
            super(guiExecutor, importPaths, null, null, 0);
        }

        override void performRequest() {
            debug(DCD) Log.d("DCD - warm up module cache with import paths ", _importPaths);
            getModuleCache(_importPaths);
            debug(DCD) Log.d("DCD - module cache warm up finished");
        }
        override void postResults() {
        }
    }

    DCDTask warmUp(string[] importPaths) {
        debug(DCD) Log.d("DCD warmUp: ", importPaths);
        ModuleCacheWarmupTask task = new ModuleCacheWarmupTask(null, importPaths);
        _queue.put(task);
        return task;
    }

    /// DCD doc comments task
    class DocCommentsTask : DCDTask {

        protected void delegate(DocCommentsResultSet output) _callback;
        protected DocCommentsResultSet result;

        this(CustomEventTarget guiExecutor, string[] importPaths, in string filename, in string content, int index, void delegate(DocCommentsResultSet output) callback) {
            super(guiExecutor, importPaths, filename, content, index);
            _callback = callback;
        }

        override void performRequest() {
            AutocompleteResponse response = getDoc(request, *getModuleCache(_importPaths));

            foreach (c; response.completions) {
                string doc = cleanDocComment(c.documentation);
                if (doc.length)
                    result.docComments ~= doc;
            }
            result.result = DCDResult.SUCCESS;

            debug(DCD) Log.d("DCD doc comments:\n", result.docComments);

            if (result.docComments is null) {
                result.result = DCDResult.NO_RESULT;
            }
        }
        override void postResults() {
            _callback(result);
        }
    }

    DCDTask getDocComments(CustomEventTarget guiExecutor, string[] importPaths, string filename, string content, int index, void delegate(DocCommentsResultSet output) callback) {
        debug(DCD) Log.d("getDocComments: ", dumpContext(content, index));
        DocCommentsTask task = new DocCommentsTask(guiExecutor, importPaths, filename, content, index, callback);
        _queue.put(task);
        return task;
    }

    /// the declaration and documentation of the symbol `name` in the line `line` (0-based) of `fileName`, read from disk
    /// (the MCP server's tools, #807), after files of `files` changed on disk were read again; `callback` is called in the UI thread, never after the task is cancelled
    DCDTask lookupSymbol(CustomEventTarget guiExecutor, string[] importPaths, string fileName, int line, string name,
            bool withDocumentation, string[] files, void delegate(SymbolLookup result) callback) {
        static import dlangide.tools.d.symbollookup;
        class LookupTask : DCDTask {
            private SymbolLookup _result;
            this() {
                super(guiExecutor, importPaths, fileName, null, 0);
            }
            override void createRequest() {}
            override void performRequest() {
                import std.file : read;
                static string readFile(string name) { return cast(string)read(name); }
                import std.functional : toDelegate;
                try {
                    readChangedFiles(files, _importPaths);
                    _result = dlangide.tools.d.symbollookup.lookupSymbol(*getModuleCache(_importPaths), _importPaths, _filename,
                        readFile(_filename), line, name, withDocumentation, toDelegate(&readFile));
                } catch (Exception e) {
                    _result = SymbolLookup(e.msg); // e.g. a file that can't be read
                }
            }
            override void postResults() {
                callback(_result);
            }
        }
        auto task = new LookupTask;
        _queue.put(task);
        return task;
    }

    /// what can follow `code` if it is put in front of the line (0-based) of a file as saved, see `tools/d/codecompletion.d`; changes
    /// of `files` count, too. `callback` is called in the UI thread, never after the task is cancelled
    DCDTask completeCode(CustomEventTarget guiExecutor, string[] importPaths, string fileName, int line, string code, string[] files,
            void delegate(CodeCompletions) callback) {
        class CompleteTask : DCDTask {
            private CodeCompletions _result;
            this() {
                super(guiExecutor, importPaths, fileName, null, 0);
            }
            override void createRequest() {}
            override void performRequest() {
                import std.file : read;
                try {
                    readChangedFiles(files, _importPaths);
                    _result = dlangide.tools.d.codecompletion.completeCode(*getModuleCache(_importPaths), _importPaths, _filename,
                        cast(string)read(_filename), line, code);
                } catch (Exception e) {
                    _result = CodeCompletions(e.msg); // e.g. a file that can't be read
                }
            }
            override void postResults() {
                callback(_result);
            }
        }
        auto task = new CompleteTask;
        _queue.put(task);
        return task;
    }

    /// where the name at the byte offset `index` of `content` is defined, and the text there (#112); `callback` is called
    /// in the UI thread, with no lines if nothing was found, and never after the task is cancelled
    DCDTask getDefinitionPreview(CustomEventTarget guiExecutor, string[] importPaths, string fileName, string content,
            int index, void delegate(DefinitionPreview preview) callback) {
        class PreviewTask : DCDTask {
            private DefinitionPreview _preview;
            this() {
                super(guiExecutor, importPaths, fileName, content, index);
            }
            override void createRequest() {}
            override void performRequest() {
                import std.file : read;
                ModuleCache* cache = getModuleCache(_importPaths);
                try {
                    _preview = findDefinitionPreview(*cache, _importPaths, _filename, _content, _index,
                        file => readChangedFiles([file], _importPaths), file => cast(string)read(file));
                } catch (Exception e) {
                    // swallowed: a file that can't be read, or a declaration DCD fails on: there is no preview
                    Log.e("DCD definition preview: ", e.msg);
                }
            }
            override void postResults() {
                callback(_preview);
            }
        }
        auto task = new PreviewTask;
        _queue.put(task);
        return task;
    }

    /// DCD go to definition task
    class GoToDefinitionTask : DCDTask {

        protected void delegate(FindDeclarationResultSet output) _callback;
        protected FindDeclarationResultSet result;

        this(CustomEventTarget guiExecutor, string[] importPaths, in string filename, in string content, int index, void delegate(FindDeclarationResultSet output) callback) {
            super(guiExecutor, importPaths, filename, content, index);
            _callback = callback;
        }

        override void performRequest() {
            AutocompleteResponse response = findDeclaration(request, *getModuleCache(_importPaths));

            result.fileName = response.symbolFilePath.dup;
            result.offset = response.symbolLocation;
            result.result = DCDResult.SUCCESS;

            debug(DCD) Log.d("DCD fileName:\n", result.fileName);

            if (result.fileName is null) {
                result.result = DCDResult.NO_RESULT;
            }
        }
        override void postResults() {
            _callback(result);
        }
    }

    DCDTask goToDefinition(CustomEventTarget guiExecutor, string[] importPaths, in string filename, in string content, int index, void delegate(FindDeclarationResultSet res) callback) {

        debug(DCD) Log.d("DCD GoToDefinition task Context: ", dumpContext(content, index), " importPaths:", importPaths);
        GoToDefinitionTask task = new GoToDefinitionTask(guiExecutor, importPaths, filename, content, index, callback);
        _queue.put(task);
        return task;
    }

    /// DCD get code completions task
    class GetCompletionsTask : DCDTask {

        protected void delegate(CompletionResultSet output) _callback;
        protected CompletionResultSet result;

        this(CustomEventTarget guiExecutor, string[] importPaths, in string filename, in string content, int index, void delegate(CompletionResultSet output) callback) {
            super(guiExecutor, importPaths, filename, content, index);
            _callback = callback;
        }

        override void performRequest() {
            AutocompleteResponse response = complete(request, *getModuleCache(_importPaths));
            if(response.completions is null || response.completions.length == 0){
                result.result = DCDResult.NO_RESULT;
                return;
            }

            result.result = DCDResult.SUCCESS;
            result.output.length = response.completions.length;
            // for call tips, DCD puts the function signature into `definition` (identifier is just the name)
            bool callTips = response.completionType == "calltips";
            int i=0;
            foreach(s;response.completions) {
                char type = s.kind;
                result.output[i].kind = type;
                result.output[i].name = to!dstring(callTips && s.definition.length ? s.definition : s.identifier);
                i++;
            }
            if (callTips) {
                result.type = CompletionTypes.CallTips;
            } else {
                result.type = CompletionTypes.IdentifierList;
                postProcessCompletions(result.output, isAfterDot(_content[0 .. _index < $ ? _index : $]));
            }
            debug(DCD) Log.d("DCD response:\n", response, "\nCompletion result:\n", result.output);
        }
        override void postResults() {
            _callback(result);
        }
    }

    DCDTask getCompletions(CustomEventTarget guiExecutor, string[] importPaths, string filename, string content, int index, void delegate(CompletionResultSet output) callback) {

        debug(DCD) Log.d("DCD Context: ", dumpContext(content, index));
        GetCompletionsTask task = new GetCompletionsTask(guiExecutor, importPaths, filename, content, index, callback);
        _queue.put(task);
        return task;
    }


    /// DCD find references task (#747): the declaration at the cursor, then its references in the files
    class FindReferencesTask : DCDTask {
        protected FindReferencesCallbacks _callbacks;
        protected string[] _files;
        protected int _line;
        protected int _column;
        /// the declaration to search, if given (call tree, #757); else the one at `_line` and `_column` of `_filename`
        protected ReferenceTarget _givenTarget;
        protected bool _hasTarget;

        this(CustomEventTarget guiExecutor, string[] importPaths, in string filename, int line, int column,
                string[] files, FindReferencesCallbacks callbacks) {
            super(guiExecutor, importPaths, filename, null, 0);
            _line = line;
            _column = column;
            _files = files;
            _callbacks = callbacks;
        }

        this(CustomEventTarget guiExecutor, string[] importPaths, ReferenceTarget target, string[] files,
                FindReferencesCallbacks callbacks) {
            super(guiExecutor, importPaths, target.fileName, null, 0);
            _givenTarget = target;
            _hasTarget = true;
            _files = files;
            _callbacks = callbacks;
        }

        override void performRequest() {
            import std.datetime : MonoTime, msecs;
            import std.file : read;
            ModuleCache* cache = getModuleCache(_importPaths);
            ReferenceTarget target;
            bool found;
            int declarationLine;
            bool local;
            try {
                // the file as saved, like all the files searched and the module cache: the editor's text can have
                // other line ends (CRLF files) and no byte order mark, so its offsets differ
                string text = withoutByteOrderMark(cast(string)read(_filename));
                if (_hasTarget) {
                    target = _givenTarget;
                    found = true;
                } else {
                    size_t offset = LineIndex(text).offsetOf(_line, _column);
                    found = findReferenceTarget(*cache, _importPaths, _filename, text, offset, target);
                }
                if (found) {
                    string declarationText = sameFile(target.fileName, normalizedFileName(_filename)) ? text
                        : withoutByteOrderMark(cast(string)read(target.fileName));
                    declarationLine = lineOfOffset(target, declarationText);
                    local = isLocalDeclaration(declarationText, target.fileName, target.offset);
                    target.qualifiedName = qualifiedNameOf(declarationText, target);
                }
            } catch (Exception e) {
                // swallowed: a file that can't be read, or a declaration DCD fails on, is reported as not found
                Log.e("DCD find references: declaration lookup failed: ", e.msg);
                found = false;
            }
            postTarget(found, target, declarationLine);
            if (!found)
                return;
            // a local variable, parameter or nested declaration: its own file only (searching all files for a name
            // like `i` would keep the DCD thread busy, and fill the unresolved group with other locals)
            if (local)
                _files = [target.fileName];
            SymbolReference[] pending;
            MonoTime lastPost = MonoTime.currTime;
            foreach (i, fileName; _files) {
                // completion and the other requests made meanwhile answer between files
                runWaitingTasks();
                if (cancelled)
                    return;
                try {
                    string text = withoutByteOrderMark(cast(string)read(fileName));
                    pending ~= findReferencesInText(*cache, fileName, text, target);
                } catch (Exception e) {
                    // swallowed: a file that can't be read or parsed is skipped, the others are searched; the
                    // callbacks hear of it (a rename must not claim it changed every use)
                    Log.w("DCD find references: skipped ", fileName, ": ", e.msg);
                    postSkipped(fileName);
                }
                // references at once; progress only now and then
                if (pending.length || MonoTime.currTime - lastPost > 200.msecs || i + 1 == _files.length) {
                    postProgress(pending, i + 1, _files.length);
                    pending = null;
                    lastPost = MonoTime.currTime;
                }
            }
        }

        /// the name of the declaration with its scopes if it is a function, else null
        protected static string qualifiedNameOf(string text, const ref ReferenceTarget target) {
            import dparse.lexer : StringCache;
            auto stringCache = StringCache(StringCache.defaultBucketCount);
            return FunctionRanges.collect(lexSource(text, stringCache), target.fileName).functionNameAt(target.offset);
        }

        /// the line (0-based) of the declaration in `text`, its file's text; -1 if it is outside
        protected static int lineOfOffset(const ref ReferenceTarget target, string text) {
            if (target.offset > text.length)
                return -1;
            int line, column;
            LineIndex(text).position(target.offset, line, column);
            return line;
        }

        // posted delegates take their values from these parameters, not from variables that change later
        protected void postTarget(bool found, ReferenceTarget target, int declarationLine) {
            if (_callbacks.onTarget)
                postToUiThread(() => _callbacks.onTarget(found, target, declarationLine));
        }
        protected void postProgress(SymbolReference[] references, size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(references, done, total));
        }
        protected void postSkipped(string fileName) {
            if (_callbacks.onSkipped)
                postToUiThread(() => _callbacks.onSkipped(fileName));
        }

        override void postResults() {
            if (_callbacks.onFinished)
                _callbacks.onFinished();
        }
    }

    /// find the references to the symbol at `line` and `column` (0-based, in code points, as the editor counts) of
    /// `filename`, read from disk (save it first), in `files`; the callbacks are called in the UI thread, never after
    /// the task is cancelled
    DCDTask findReferences(CustomEventTarget guiExecutor, string[] importPaths, string filename, int line, int column,
            string[] files, FindReferencesCallbacks callbacks) {
        FindReferencesTask task = new FindReferencesTask(guiExecutor, importPaths, filename, line, column, files,
                callbacks);
        _queue.put(task);
        return task;
    }

    /// find the references to a known declaration in `files` (the call tree's callers, #757); as `findReferences`,
    /// the target's file is read from disk
    DCDTask findReferencesTo(CustomEventTarget guiExecutor, string[] importPaths, ReferenceTarget target,
            string[] files, FindReferencesCallbacks callbacks) {
        FindReferencesTask task = new FindReferencesTask(guiExecutor, importPaths, target, files, callbacks);
        _queue.put(task);
        return task;
    }

    /// reads the files, then the D files under the import paths
    abstract class ReadFilesTask : DCDTask {
        protected string[] _files;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files) {
            super(guiExecutor, importPaths, null, null, 0);
            _files = files;
        }

        protected abstract void readFile(string fileName);
        /// called from time to time, and at the end (`done == total`)
        protected abstract void postProgress(size_t done, size_t total);

        /// a value made from the text of a file, from the cache while the file's size and time are as they were
        protected T cachedFor(T)(ref CachedFile!T[string] cache, string fileName, T delegate(string text) make) {
            import std.file : DirEntry, read;
            string key = fileKey(fileName);
            try {
                auto entry = DirEntry(fileName);
                ulong size = entry.size;
                auto time = entry.timeLastModified;
                if (auto cached = key in cache)
                    if (cached.size == size && cached.time == time)
                        return cached.value;
                T value = make(withoutByteOrderMark(cast(string)read(fileName)));
                cache[key] = CachedFile!T(size, time, value);
                return value;
            } catch (Exception e) {
                // swallowed: a file that can't be read is left out, the others are listed
                Log.w("DCD: skipped ", fileName, ": ", e.msg);
                cache.remove(key);
                return T.init;
            }
        }

        /// the declarations of a file, from the cache if possible
        protected IndexedFile indexOf(string fileName) {
            import dlangide.mcp.server : validText;
            return cachedFor!IndexedFile(_symbolCache, fileName,
                (string text) => indexedFile(fileName, collectFileOutline(fileName, validText(text))));
        }

        override void performRequest() {
            import std.datetime : MonoTime, msecs;
            string[] files = _files.dup;
            bool[string] seen;
            foreach (f; files)
                seen[fileKey(f)] = true;
            foreach (dir; _importPaths) {
                runWaitingTasks();
                if (cancelled)
                    return;
                foreach (f; sourceFilesUnder(dir)) {
                    string fn = normalizedFileName(f);
                    string key = fileKey(fn);
                    if (key !in seen) {
                        seen[key] = true;
                        files ~= fn;
                    }
                }
            }
            MonoTime lastPost = MonoTime.currTime;
            foreach (i, fileName; files) {
                runWaitingTasks();
                if (cancelled)
                    return;
                readFile(fileName);
                if (MonoTime.currTime - lastPost > 200.msecs || i + 1 == files.length) {
                    postProgress(i + 1, files.length);
                    lastPost = MonoTime.currTime;
                }
            }
            if (!files.length)
                postProgress(0, 0);
        }
    }

    /// Open Type's list (#750): the types declared in the files, then in the D files under the import paths
    class CollectTypesTask : ReadFilesTask {
        protected CollectTypesCallbacks _callbacks;
        private TypeDeclaration[] _pending;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, CollectTypesCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _callbacks = callbacks;
        }

        protected override void readFile(string fileName) {
            _pending ~= cachedFor!(TypeDeclaration[])(_typeCache, fileName, (string text) => collectTypes(fileName, text));
        }

        protected override void postProgress(size_t done, size_t total) {
            TypeDeclaration[] types = _pending;
            _pending = null;
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(types, done, total));
        }

        override void postResults() {
            if (_callbacks.onFinished)
                _callbacks.onFinished();
        }
    }

    /// finds declarations by name (#854)
    class FindSymbolsTask : ReadFilesTask {
        protected SymbolQuery _query;
        protected FindSymbolsCallbacks _callbacks;
        private BestSymbols _best;
        private SymbolSource[] _sources;
        private size_t _sourceCount;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, SymbolQuery query, FindSymbolsCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _query = query;
            _callbacks = callbacks;
        }

        protected override void readFile(string fileName) {
            import dlangide.mcp.server : validText;
            import std.algorithm : count;
            import std.file : read;
            if (_callbacks.isAllowed && !_callbacks.isAllowed(fileName))
                return;
            const(IndexedSymbol)[] symbols = indexOf(fileName).symbols;
            if (_callbacks.onFound) {
                foreach (ref s; symbols)
                    _best.add(s, _query.rank(s), _callbacks.limit);
                return;
            }
            immutable size_t found = symbols.count!(s => _query.matches(s));
            _sourceCount += found;
            if (!found || _sources.length >= _callbacks.limit)
                return;
            try {
                _sources ~= symbolSources(fileName, validText(withoutByteOrderMark(cast(string)read(fileName))), _query);
            } catch (Exception e) {
                // swallowed: the file was deleted meanwhile; the others are listed
                Log.w("DCD: skipped ", fileName, ": ", e.msg);
            }
        }

        protected override void postProgress(size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(done, total));
        }

        override void postResults() {
            if (_callbacks.onFound)
                _callbacks.onFound(_best.symbols, _best.count);
            else
                _callbacks.onSources(_sources.length > _callbacks.limit ? _sources[0 .. _callbacks.limit] : _sources, _sourceCount);
        }
    }

    /// finds the declarations in `files`, then in the D files under `importPaths`, that match or have the name of the query
    DCDTask findSymbols(CustomEventTarget guiExecutor, string[] importPaths, string[] files, SymbolQuery query,
            FindSymbolsCallbacks callbacks) {
        auto task = new FindSymbolsTask(guiExecutor, importPaths, files, query, callbacks);
        _queue.put(task);
        return task;
    }

    /// finds derived classes or overriding methods (#854)
    class FindDerivedTask : ReadFilesTask {
        protected FindDerivedCallbacks _callbacks;
        private ClassHierarchy _hierarchy;
        private DerivedSymbols _found;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, SymbolQuery query, string file,
                FindDerivedCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _hierarchy = ClassHierarchy(query, file);
            _callbacks = callbacks;
        }

        protected override void readFile(string fileName) {
            if (!_callbacks.isAllowed || _callbacks.isAllowed(fileName))
                _hierarchy.add(indexOf(fileName));
        }

        protected override void postProgress(size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(done, total));
        }

        override void performRequest() {
            super.performRequest();
            if (!cancelled)
                _found = _hierarchy.find();
        }

        override void postResults() {
            _callbacks.onFound(_found);
        }
    }

    /// finds the classes derived from the one `query` names, or the methods that override it, in `files` and the D files under
    /// `importPaths`; `file`: the one it is declared in, or null
    DCDTask findDerived(CustomEventTarget guiExecutor, string[] importPaths, string[] files, SymbolQuery query, string file,
            FindDerivedCallbacks callbacks) {
        auto task = new FindDerivedTask(guiExecutor, importPaths, files, query, file, callbacks);
        _queue.put(task);
        return task;
    }

    /// what a rename can miss or break (#854)
    class RenameChecksTask : ReadFilesTask {
        protected ReferenceTarget _target;
        protected int _line;
        protected int _column;
        protected string _newName;
        protected string[] _changed;
        protected RenameChecksCallbacks _callbacks;
        private ClassHierarchy _hierarchy;
        private RenameChecks _found;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, ReferenceTarget target, int line, int column,
                string newName, string[] changed, RenameChecksCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _target = target;
            _line = line;
            _column = column;
            _newName = newName;
            _changed = changed;
            _callbacks = callbacks;
            _hierarchy = ClassHierarchy.forRelated(target.name, newName);
        }

        protected override void readFile(string fileName) {
            if (!_callbacks.isAllowed || _callbacks.isAllowed(fileName))
                _hierarchy.add(indexOf(fileName));
        }

        protected override void postProgress(size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(done, total));
        }

        /// calls `check` with the text of each file; false if the task was cancelled
        private bool forEachText(string[] files, scope void delegate(string fileName, string text) check) {
            import std.file : read;
            foreach (fileName; files) {
                runWaitingTasks();
                if (cancelled)
                    return false;
                try {
                    check(fileName, withoutByteOrderMark(cast(string)read(fileName)));
                } catch (Exception e) {
                    // swallowed: the answer names the file
                    Log.w("DCD rename: skipped ", fileName, ": ", e.msg);
                    _found.skipped ~= fileName;
                }
            }
            return true;
        }

        override void performRequest() {
            import dlangide.tools.d.outline : OutlineKind;
            import dlangide.tools.d.renamesymbol : hasIdentifier;
            import std.algorithm : any;
            ParameterOwner owner;
            if (!forEachText([_target.fileName], (string fileName, string text) { owner = ownerOfParameter(text, _target.offset); })
                    || !forEachText(_changed, (string fileName, string text) {
                        if (hasIdentifier(text, _newName))
                            _found.conflicts ~= fileName;
                    }))
                return;
            if (owner.isParameter) {
                forEachText(_files, (string fileName, string text) {
                    _found.namedArguments ~= findNamedArguments(fileName, text, _target.name, owner);
                });
                return;
            }
            IndexedFile file = indexOf(_target.fileName);
            foreach (ref member; file.symbols) {
                if (member.name != _target.name || member.line != _line || member.column != _column)
                    continue;
                // all other files are only needed for a member of a class
                if (file.symbols.any!(s => (s.kind == OutlineKind.class_ || s.kind == OutlineKind.interface_)
                        && s.container ~ "." ~ s.name == member.container)) {
                    super.performRequest();
                    if (!cancelled)
                        _found.related = _hierarchy.related(member);
                }
                return;
            }
        }

        override void postResults() {
            _callbacks.onFound(_found);
        }
    }

    /// checks a rename of `target`, declared at `line` and `column` (0-based), to `newName`; `files`: the workspace's, `changed`: those
    /// with references
    DCDTask checkRename(CustomEventTarget guiExecutor, string[] importPaths, string[] files, ReferenceTarget target, int line, int column,
            string newName, string[] changed, RenameChecksCallbacks callbacks) {
        auto task = new RenameChecksTask(guiExecutor, importPaths, files, target, line, column, newName, changed, callbacks);
        _queue.put(task);
        return task;
    }

    /// finds the module to import for a name (#854)
    class FindImportTask : ReadFilesTask {
        protected FindImportCallbacks _callbacks;
        private ImportSearch _search;
        private ImportCandidates _found;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, string name, string file, FindImportCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _search = ImportSearch(name, file);
            _callbacks = callbacks;
        }

        protected override void readFile(string fileName) {
            import dlangide.mcp.server : validText;
            if (_callbacks.isAllowed && !_callbacks.isAllowed(fileName))
                return;
            if (string* text = fileKey(fileName) in _callbacks.texts) {
                try {
                    _search.add(indexedFile(fileName, collectFileOutline(fileName, validText(*text))));
                } catch (Exception e) {
                    // swallowed: half-typed code; the other files are searched
                    Log.w("DCD: skipped ", fileName, ": ", e.msg);
                }
                return;
            }
            _search.add(indexOf(fileName));
        }

        protected override void postProgress(size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(done, total));
        }

        override void performRequest() {
            super.performRequest();
            if (!cancelled)
                _found = _search.find();
        }

        override void postResults() {
            _callbacks.onFound(_found, _search);
        }
    }

    /// finds the modules that offer `name` to `file`, in `files`, which has it too, and the D files under `importPaths`
    DCDTask findImport(CustomEventTarget guiExecutor, string[] importPaths, string[] files, string name, string file,
            FindImportCallbacks callbacks) {
        auto task = new FindImportTask(guiExecutor, importPaths, files, name, file, callbacks);
        _queue.put(task);
        return task;
    }

    /// collects the public declarations of modules (#854)
    class OverviewTask : ReadFilesTask {
        protected string _name;
        protected OverviewCallbacks _callbacks;
        private ModuleOverview[] _modules;

        this(CustomEventTarget guiExecutor, string[] importPaths, string[] files, string name, OverviewCallbacks callbacks) {
            super(guiExecutor, importPaths, files);
            _name = name;
            _callbacks = callbacks;
        }

        protected override void readFile(string fileName) {
            import dlangide.mcp.server : validText;
            import std.file : read;
            if (_callbacks.isAllowed && !_callbacks.isAllowed(fileName))
                return;
            if (_name.length && !indexOf(fileName).moduleName.isModuleOf(_name))
                return;
            try {
                // the comments aren't in the cache: they are long
                string text = validText(withoutByteOrderMark(cast(string)read(fileName)));
                _modules ~= moduleOverview(fileName, collectFileOutline(fileName, text));
            } catch (Exception e) {
                // swallowed: the file was deleted meanwhile; the others are listed
                Log.w("DCD: skipped ", fileName, ": ", e.msg);
            }
        }

        protected override void postProgress(size_t done, size_t total) {
            if (_callbacks.onProgress)
                postToUiThread(() => _callbacks.onProgress(done, total));
        }

        override void postResults() {
            _callbacks.onFound(_modules);
        }
    }

    /// the public declarations of the module `name`, or of all modules of the package `name`, in `files` and the D files under
    /// `importPaths`; null: of all modules there
    DCDTask overview(CustomEventTarget guiExecutor, string[] importPaths, string[] files, string name, OverviewCallbacks callbacks) {
        auto task = new OverviewTask(guiExecutor, importPaths, files, name, callbacks);
        _queue.put(task);
        return task;
    }

    /// collects Open Type's list (#750): the types declared in `files` (the workspace's D files, listed first), then
    /// in the D files under `importPaths`; the callbacks are called in the UI thread, never after the task is
    /// cancelled
    DCDTask listTypes(CustomEventTarget guiExecutor, string[] importPaths, string[] files,
            CollectTypesCallbacks callbacks) {
        CollectTypesTask task = new CollectTypesTask(guiExecutor, importPaths, files, callbacks);
        _queue.put(task);
        return task;
    }

    /// the outline of a file (#128, #266): `content` (its text in the editor) parsed in the DCD thread; `callback` is
    /// called in the UI thread, never after the task is cancelled
    DCDTask outline(CustomEventTarget guiExecutor, string fileName, string content,
            void delegate(OutlineSymbol[] symbols) callback) {
        return parse!(collectOutlineSafely)(guiExecutor, fileName, content, callback);
    }

    /// ditto, with the details for an AI agent (#854)
    DCDTask fileOutline(CustomEventTarget guiExecutor, string fileName, string content, void delegate(FileOutline) callback) {
        return parse!(collectFileOutlineSafely)(guiExecutor, fileName, content, callback);
    }

    /// the result of `collect` for one file
    private DCDTask parse(alias collect, T)(CustomEventTarget guiExecutor, string fileName, string content, void delegate(T) callback) {
        static class ParseTask : DCDTask {
            protected void delegate(T) _callback;
            protected T _result;
            this(CustomEventTarget guiExecutor, string fileName, string content, void delegate(T) callback) {
                super(guiExecutor, null, fileName, content, 0);
                _callback = callback;
            }
            override void createRequest() {} // no DCD request: the file is parsed alone
            override void performRequest() {
                _result = collect(_filename, _content);
            }
            override void postResults() {
                if (_callback)
                    _callback(_result);
            }
        }
        auto task = new ParseTask(guiExecutor, fileName, content, callback);
        _queue.put(task);
        return task;
    }
}

/// what was made from a file in a cache of `DCDInterface`, with the size and time the file had
private struct CachedFile(T) {
    import std.datetime : SysTime;
    ulong size;
    SysTime time;
    T value;
}

/// the `.d` and `.di` files under a directory, sorted; directories starting with "." (.dub, .git) and links to
/// directories (they can form cycles) are left out
string[] sourceFilesUnder(string dir) {
    import std.file : dirEntries, SpanMode, FileException;
    import std.path : baseName, extension;
    import std.algorithm : sort, startsWith;
    string[] res;
    string[] dirs;
    try {
        foreach (entry; dirEntries(dir, SpanMode.shallow, false)) {
            string name = entry.name.baseName;
            if (entry.isDir) {
                if (!name.startsWith(".") && !entry.isSymlink)
                    dirs ~= entry.name;
            } else if (entry.name.extension == ".d" || entry.name.extension == ".di") {
                res ~= entry.name;
            }
        }
    } catch (FileException e) {
        // swallowed: an import path that doesn't exist or can't be read adds no files
        Log.d("DCD open type: can't list ", dir, ": ", e.msg);
    }
    res.sort();
    dirs.sort();
    foreach (d; dirs)
        res ~= sourceFilesUnder(d);
    return res;
}

unittest {
    import std.file : mkdirRecurse, rmdirRecurse, write, tempDir, exists;
    import std.path : buildPath, baseName;
    import std.process : thisProcessID;
    import std.conv : to;
    string root = buildPath(tempDir, "dlangide-typeindex-" ~ thisProcessID.to!string);
    if (root.exists)
        rmdirRecurse(root);
    scope (exit)
        rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "pkg", "sub"));
    mkdirRecurse(buildPath(root, ".dub", "packages"));
    write(buildPath(root, "b.d"), "");
    write(buildPath(root, "a.di"), "");
    write(buildPath(root, "notes.txt"), "");
    write(buildPath(root, "pkg", "c.d"), "");
    write(buildPath(root, "pkg", "sub", "d.d"), "");
    write(buildPath(root, ".dub", "packages", "e.d"), "");
    string[] names;
    foreach (f; sourceFilesUnder(root))
        names ~= f[root.length + 1 .. $];
    assert(names == ["a.di", "b.d", buildPath("pkg", "c.d"), buildPath("pkg", "sub", "d.d")]);
    assert(sourceFilesUnder(buildPath(root, "missing")) is null);
}

/// the callbacks of `DCDInterface.listTypes`, called in the UI thread
struct CollectTypesCallbacks {
    /// types found (maybe none), and the progress: `done` of `total` files read; `done == total` at the end
    void delegate(TypeDeclaration[] types, size_t done, size_t total) onProgress;
    /// the list is complete (not called if the task was cancelled)
    void delegate() onFinished;
}

/// the callbacks of `DCDInterface.findSymbols`, called in the UI thread; either `onFound` or `onSources`
struct FindSymbolsCallbacks {
    /// at most so many are given to `onFound` or `onSources`
    size_t limit;
    /// false for a file that must not be read; called in the DCD thread
    bool delegate(string fileName) isAllowed;
    void delegate(size_t done, size_t total) onProgress;
    /// the best matches; `count`: all that were found
    void delegate(IndexedSymbol[] symbols, size_t count) onFound;
    /// the declarations with exactly this name, with their source
    void delegate(SymbolSource[] sources, size_t count) onSources;
}

/// the callbacks of `DCDInterface.findDerived`, called in the UI thread
struct FindDerivedCallbacks {
    /// false for a file that must not be read; called in the DCD thread
    bool delegate(string fileName) isAllowed;
    void delegate(size_t done, size_t total) onProgress;
    void delegate(DerivedSymbols found) onFound;
}

/// the callbacks of `DCDInterface.checkRename`, called in the UI thread
struct RenameChecksCallbacks {
    /// false for a file that must not be read; called in the DCD thread
    bool delegate(string fileName) isAllowed;
    void delegate(size_t done, size_t total) onProgress;
    void delegate(RenameChecks found) onFound;
}

/// the callbacks of `DCDInterface.findImport`, called in the UI thread
struct FindImportCallbacks {
    /// what to read instead of the files on the disk, by `fileKey`; not changed after the call
    string[string] texts;
    /// false for a file that must not be read; called in the DCD thread
    bool delegate(string fileName) isAllowed;
    void delegate(size_t done, size_t total) onProgress;
    /// `search` can be asked for other modules
    void delegate(ImportCandidates found, ImportSearch search) onFound;
}

/// the callbacks of `DCDInterface.overview`, called in the UI thread
struct OverviewCallbacks {
    /// false for a file that must not be read; called in the DCD thread
    bool delegate(string fileName) isAllowed;
    void delegate(size_t done, size_t total) onProgress;
    /// in the order of the files
    void delegate(ModuleOverview[] modules) onFound;
}

/// the callbacks of `DCDInterface.findReferences`, called in the UI thread in this order
struct FindReferencesCallbacks {
    /// the declaration at the cursor (`found` false if there is none: then only `onFinished` follows);
    /// `declarationLine` is 0-based, -1 if unknown
    void delegate(bool found, ReferenceTarget target, int declarationLine) onTarget;
    /// references found (maybe none), and the progress: `done` of `total` files searched
    void delegate(SymbolReference[] references, size_t done, size_t total) onProgress;
    /// a file that could not be read or parsed, left out of the search (Rename Symbol, #759); optional
    void delegate(string fileName) onSkipped;
    /// the search ended (not called if it was cancelled)
    void delegate() onFinished;
}

int completionTypePriority(char t) {
    switch(t) {
        case 'c': // - class name
            return 10;
        case 'i': // - interface name
            return 10;
        case 's': // - struct name
            return 10;
        case 'u': // - union name
            return 10;
        case 'v': // - variable name
            return 5;
        case 'm': // - member variable name
            return 3;
        case 'k': // - keyword, built-in version, scope statement
            return 20;
        case 'F':
        case 'f': // - function or method
            return 2;
        case 'g': // - enum name
            return 9;
        case 'e': // - enum member
            return 8;
        case 'P': // - package name
            return 30;
        case 'M': // - module name
            return 20;
        case 'a': // - array
            return 15;
        case 'A': // - associative array
            return 15;
        case 'l': // - alias name
            return 15;
        case 't': // - template name
            return 14;
        case 'T': // - mixin template name
            return 14;
        default:
            return 50;
    }
}

int compareCompletionSymbol(ref CompletionSymbol v1, ref CompletionSymbol v2) {
    import std.algorithm : cmp;
    int p1 = v1.kind.completionTypePriority;
    int p2 = v2.kind.completionTypePriority;
    if (p1 < p2)
        return -1;
    if (p1 > p2)
        return 1;
    return v1.name.cmp(v2.name);
}

bool lessCompletionSymbol(ref CompletionSymbol v1, ref CompletionSymbol v2) {
    return compareCompletionSymbol(v1, v2) < 0;
}

/// true if the code ends with a dot, or with a dot and the first letters of a member's name; not for a slice (`0 .. n`)
/// or for the full stop of a comment above
bool isAfterDot(string text) {
    import dparse.lexer : getTokensForParser, LexerConfig, StringCache, tok;
    import std.ascii : isAlphaNum;
    while (text.length && (isAlphaNum(text[$ - 1]) || text[$ - 1] == '_' || text[$ - 1] >= 0x80))
        text = text[0 .. $ - 1];
    LexerConfig config;
    auto cache = StringCache(StringCache.defaultBucketCount);
    auto tokens = getTokensForParser(cast(ubyte[])(text ~ "\n"), config, &cache); // it reads behind `q"` at the end of the text
    return tokens.length && tokens[$ - 1] == tok!".";
}

/// sorts the names and leaves out those there are twice, and keywords if there is something else. `members`: what can follow a dot.
/// DCD's kind of built-in properties like `length` is keyword, too: they come after the members, and before functions that can be
/// called like a member (#927)
void postProcessCompletions(ref CompletionSymbol[] completions, bool members = false) {
    import std.algorithm : any, filter, sort;
    import std.array : array;
    immutable bool hasNames = completions.any!(s => s.kind != 'k');
    if (!members && hasNames)
        completions = completions.filter!(s => s.kind != 'k').array;
    static int group(char kind) {
        return kind == 'k' ? 1 : kind == 'F' ? 2 : 0;
    }
    bool isLess(ref CompletionSymbol a, ref CompletionSymbol b) {
        if (members && group(a.kind) != group(b.kind))
            return group(a.kind) < group(b.kind);
        return lessCompletionSymbol(a, b);
    }
    completions.sort!isLess;
    CompletionSymbol[] res;
    bool[dstring] found;
    foreach (s; completions) {
        if (s.name in found)
            continue;
        found[s.name] = true;
        if (members && s.kind == 'k')
            s.kind = 'm'; // the icon
        res ~= s;
    }
    completions = res;
}

unittest {
    import std.algorithm : map;
    import std.array : array;
    assert(isAfterDot("a.") && isAfterDot("a.le") && isAfterDot("f(). ") && isAfterDot("a.\u00E9"));
    assert(!isAfterDot("a") && !isAfterDot("0 .. n") && !isAfterDot("0..") && !isAfterDot("a.f(") && !isAfterDot(""));
    assert(!isAfterDot("// Text.\nre") && !isAfterDot("/* Text. */ re") && !isAfterDot("\"Text.") && isAfterDot("a. // Text\n  re"));
    foreach (code; ["auto s = q\"", "auto s = q\"EOS", "auto s = q{", "auto s = \"a", "r\"", "'", "`", "/*", "/+", "#", "0x", "x\"", "a.\\"]) // the lexer needs a line break at the end
        assert(!isAfterDot(code), code);

    CompletionSymbol[] symbols() {
        return [CompletionSymbol("sizeof"d, 'k'), CompletionSymbol("sort"d, 'F'), CompletionSymbol("size"d, 'v'), CompletionSymbol("length"d, 'k'),
            CompletionSymbol("map"d, 'F'), CompletionSymbol("map"d, 'F'), CompletionSymbol("run"d, 'f')];
    }
    CompletionSymbol[] list = symbols;
    postProcessCompletions(list, true);
    assert(list.map!(s => s.name).array == ["run"d, "size"d, "length"d, "sizeof"d, "map"d, "sort"d]);
    assert(list[2].kind == 'm');
    list = symbols;
    postProcessCompletions(list);
    assert(list.map!(s => s.name).array == ["map"d, "run"d, "sort"d, "size"d]);
    list = [CompletionSymbol("while"d, 'k'), CompletionSymbol("if"d, 'k')];
    postProcessCompletions(list);
    assert(list.map!(s => s.name).array == ["if"d, "while"d] && list[0].kind == 'k');
}

/// to test broken DCD after DUB invocation
/// run it after DCD ModuleCache is instantiated
void testDCDFailAfterThreadCreation() {
    import core.thread;

    Log.d("testDCDFailAfterThreadCreation");
    Thread thread = new Thread(delegate() {
        Thread.sleep(dur!"msecs"(2000));
    });
    thread.start();
    thread.join();
    Log.d("testDCDFailAfterThreadCreation finished");
}

/// completion for a receiver whose type isn't known, or that is only typed in part, crashed in DCD, and with it the IDE (#929);
/// a space after a name in parentheses, or an import without a module, ended the thread (#934).
/// If this test crashes: `dub.selections.json` selects an older DCD; `dub upgrade dcd` helps
unittest {
    string head = "module m;\nstruct S { int x; }\nvoid take(S s) {}\nvoid main() {\n    S s; S* p;\n    ";
    ModuleCache cache;
    size_t completions(string code) {
        AutocompleteRequest request = {fileName: "/m.d", sourceCode: cast(ubyte[])(head ~ code ~ "\n}\n"),
            cursorPosition: head.length + code.length, kind: RequestKind.autocomplete};
        return complete(request, cache).completions.length;
    }
    foreach (code; ["(*missing).", "(*missing).x", "cast(S*)p().take(", "s[.take(", "if (s ", "take(s ", "scope(exit ", "import :", "import : "])
        completions(code);
    assert(completions("(*p).") > 0 && completions("s.") > 0);
}
