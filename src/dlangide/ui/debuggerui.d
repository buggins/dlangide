module dlangide.ui.debuggerui;

import dlangui.core.logger;
import dlangui.core.events;
import dlangui.core.i18n : UIString;
import std.utf : toUTF32;
import dlangui.widgets.docks;
import dlangide.workspace.project;
import dlangide.workspace.workspace;
import dlangide.ui.frame;
import dlangide.ui.messages;
import dlangide.ui.commands;
import dlangide.ui.dsourceedit;
import dlangide.ui.disassemblyview;
import dlangide.ui.memoryview;
import dlangide.ui.stackpanel;
import dlangide.ui.watchpanel;
import dlangide.mcp.debugsession : DebugAction, DebugObserver;
import dlangide.tools.d.dcdreferences : normalizedFileName, sameFile;
import ddebug.common.execution;
import ddebug.common.debugger;

class DebuggerUIHandler : DebuggerCallback, StackFrameSelectedHandler {

    private IDEFrame _ide;
    private Debugger _debugger;
    private DebuggingState _state = DebuggingState.loaded;
    private DebugFrame _location;
    private WatchPanel _watchPanel;
    private StackPanel _stackPanel;
    private DebugThreadList _debugInfo;
    private ulong _currentThreadId;
    /// true after the session ended: callbacks queued before it ended are ignored (#642)
    private bool _finished;
    /// the frame of the last context received
    private int _currentFrame;
    /// the watch expressions (#650)
    private string[] _watchExpressions;
    /// an instruction step was requested: its stop shows the Disassembly tab (#652)
    private bool _instructionStep;
    /// the address of a disassembly requested and not answered yet, 0 if none (#652)
    private ulong _disassemblyRequested;
    /// the Disassembly tab is in front only because the last location had no source: the next location with source
    /// brings its source file to the front (#652)
    private bool _disassemblyAuto;

    /// the session was started by an AI agent (#807): it is told what happens; null otherwise
    private DebugObserver _observer;
    /// the program ended by itself
    private bool _programExited;
    /// `_debugInfo` and `_currentThreadId` are those of the last stop
    private bool _contextKnown;
    /// the thread of the last stop; the user can look at another one
    private ulong _stoppedThreadId;

    this(IDEFrame ide, Debugger debugger, DebugObserver observer = null) {
        _observer = observer;
        _ide = ide;
        _debugger = debugger;
        _debugger.setDebuggerCallback(this);
    }

    /// called when program execution is stopped
    void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {
        Log.d("Debugger exit status: ", status, " ", exitCode);
        if (_observer)
            _observer.onEnded(_programExited, status == ExecutionStatus.Error, exitCode);
        endSession();
        _ide.debugFinished(process, status, exitCode);
        //_callbackDelegate( delegate() { _callback.onProgramExecutionStatus(this, status, exitCode); } );
    }

    /**
        Ends the session's UI (execution line, debug panels and layout); later callbacks are ignored. Called at the
        exit status, or before it when the IDE stops the session to run another program (#663): the exit status
        comes later, maybe while the other program runs.
    */
    void endSession() {
        if (_finished)
            return;
        _finished = true;
        dropFrameInfoRequests();
        if (_observer)
            _observer.onEnded(false, false, 0);
        updateLocation(null);
        if (_ide)
            _ide.closeDisassembly(); // its addresses are the session's (#652)
        if (_ide)
            _ide.closeMemory(); // as the Memory tab's (#653)
        if (_ide)
            _ide.setBreakpointStates(null); // hit counts are the session's (#78)
        switchToDevelopPerspective();
    }

    /// gets the answer of `requestFrameInfo`; `error` is null if there is none
    alias FrameInfoHandler = void delegate(DebugThreadList threads, ulong threadId, int frame, string error);
    private FrameInfoHandler[ulong] _frameInfoHandlers;
    private ulong _frameInfoToken;

    @property bool paused() const { return !_finished && _state == DebuggingState.paused; }

    /// reads threads, stack and variables for an AI agent (#807), while the program is paused; the panels don't change.
    /// `threadId` 0: the thread that has stopped
    void requestFrameInfo(ulong threadId, int frame, FrameInfoHandler handler) {
        _frameInfoHandlers[++_frameInfoToken] = handler;
        _debugger.requestFrameInfo(threadId, frame, _frameInfoToken);
    }

    void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {
        if (FrameInfoHandler* p = token in _frameInfoHandlers) {
            FrameInfoHandler handler = *p;
            _frameInfoHandlers.remove(token);
            handler(threads, threadId, frame, error);
        }
    }

    /// gets the answer of `requestExpression`; `error` is null if there is none
    alias ExpressionHandler = void delegate(DebugVariable value, string error);
    private ExpressionHandler[ulong] _expressionHandlers;

    /// reads the value of an expression for an AI agent (#807), as `requestFrameInfo`; see `Debugger.requestExpression`
    void requestExpression(ulong threadId, int frame, string expression, int depth, int maxChildren, ExpressionHandler handler) {
        _expressionHandlers[++_frameInfoToken] = handler;
        _debugger.requestExpression(threadId, frame, expression, depth, maxChildren, _frameInfoToken);
    }

    void onExpression(ulong token, DebugVariable value, string error) {
        if (ExpressionHandler* p = token in _expressionHandlers) {
            ExpressionHandler handler = *p;
            _expressionHandlers.remove(token);
            handler(value, error);
        }
    }

    /// what was asked for is no longer true, or no answer comes
    private void dropFrameInfoRequests() {
        auto handlers = _frameInfoHandlers;
        _frameInfoHandlers = null;
        foreach (handler; handlers)
            handler(null, 0, 0, "The program has gone on meanwhile");
        auto expressions = _expressionHandlers;
        _expressionHandlers = null;
        foreach (handler; expressions)
            handler(null, "The program has gone on meanwhile");
    }

    /// send debug context (threads, stack frames, local vars...)
    void onDebugContextInfo(DebugThreadList info, ulong threadId, int frameId) {
        Log.d("Debugger context received threadId=", threadId, " frameId=", frameId);
        if (_finished)
            return;
        _debugInfo = info;
        if (!_contextKnown) // the first one after a stop
            _stoppedThreadId = threadId;
        _contextKnown = true;
        _currentThreadId = threadId;
        _currentFrame = frameId;
        // a context requested before the program exited can arrive after switchToDevelopPerspective()
        // has removed the panels (#642)
        if (_stackPanel)
            _stackPanel.updateDebugInfo(info, threadId, frameId);
        if (_watchPanel)
            _watchPanel.updateDebugInfo(info, threadId, frameId);
    }

    /// the children of a variable (#637)
    void onVariableChildren(ulong generation, string id, DebugVariable[] children) {
        if (_watchPanel && !_finished)
            _watchPanel.onVariableChildren(generation, id, children);
    }

    /// the breakpoints' states (#78): hit counts and functions in the Breakpoints panel
    void onBreakpointStates(BreakpointState[] states) {
        if (_ide && !_finished)
            _ide.setBreakpointStates(states);
        if (_observer)
            _observer.onBreakpointStates(states);
    }

    /// full values of variables shown in a short form (#641)
    void onVariableValues(ulong generation, string[] ids, string[] values) {
        if (_watchPanel && !_finished)
            _watchPanel.onVariableValues(generation, ids, values);
    }

    /// the locals with their types and numbers of children (#637)
    void onVariableInfo(ulong generation, DebugVariable[] variables) {
        if (_watchPanel && !_finished)
            _watchPanel.onVariableInfo(generation, variables);
    }

    /**
        A disassembly (#652): shown with the current location's instruction highlighted, also when the location
        changed while it was read (a later stop in the same function). An error is shown only for the current
        location: an error for an older one doesn't replace what is shown. The current location is requested if it
        isn't shown.
    */
    void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {
        if (_disassemblyRequested == address)
            _disassemblyRequested = 0;
        if (_finished)
            return;
        DisassemblyView view = _ide.disassemblyView;
        if (!view)
            return;
        bool current = !_location || _location.address == address;
        if (error is null)
            view.setDisassembly(lines);
        else if (current)
            view.setMessage(UIString.fromId("MSG_DISASSEMBLY_NOT_AVAILABLE"c).value ~ ": "d ~ toUTF32(error));
        if (!current)
            updateDisassembly(_location, false);
    }

    /// true if F10/F11 step by instruction: the Disassembly tab is in front and shows instructions (#652)
    private @property bool instructionStepping() {
        DisassemblyView view = _ide.disassemblyView;
        return view && _ide.disassemblyActive && view.hasDisassembly;
    }

    /**
        Updates the Disassembly tab (#652) for a location: only its highlight if the location's instruction is
        shown, else the location's function is requested. `show` opens and selects the tab; without it, a tab
        that isn't open stays closed.
    */
    private void updateDisassembly(DebugFrame location, bool show) {
        DisassemblyView view = _ide.disassemblyView;
        if (!view && !show)
            return;
        if (show)
            view = _ide.showDisassembly(true);
        if (!location || !location.address)
            return;
        view.currentAddress = location.address;
        if (!view.contains(location.address) && _disassemblyRequested != location.address) {
            _disassemblyRequested = location.address;
            _debugger.requestDisassembly(location.address);
        }
    }

    /// registers (#735)
    void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {
        if (_watchPanel && !_finished)
            _watchPanel.onRegisters(token, registers, hasOthers, error);
    }

    /// an expression's address for the Memory tab (#653)
    void onAddress(ulong token, string expression, ulong address, string error) {
        if (_finished)
            return;
        if (MemoryPanel view = _ide.memoryView)
            view.onAddress(token, address, error);
    }

    /// memory for the Memory tab (#653)
    void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {
        if (_finished)
            return;
        if (MemoryPanel view = _ide.memoryView)
            view.hexView.onMemory(token, address, length, blocks, error);
    }

    /// a byte written in the Memory tab (#653): the tab reads its rows again after the last pending write; if one of
    /// the writes succeeded, the context of the frame shown is requested again (the panels update their values in
    /// place)
    void onMemoryWritten(ulong token, ulong address, size_t length, string error) {
        if (_finished)
            return;
        // the variables and registers are read again once, after the last of the bytes typed is written
        MemoryPanel view = _ide.memoryView;
        if (view && view.hexView.onMemoryWritten(token, error) && _state == DebuggingState.paused)
            _debugger.requestDebugContextInfo(currentThreadId, _currentFrame);
    }

    /**
        Opens the Memory tab (#653) and connects it: memory is read and written and expressions are evaluated (in the
        frame shown) only while the program is paused.
    */
    private void showMemory() {
        MemoryPanel view = _ide.showMemory();
        view.addressRequested = delegate(string expression, ulong token) {
            if (_finished || _state != DebuggingState.paused)
                return false;
            _debugger.requestAddress(currentThreadId, _currentFrame, expression, token);
            return true;
        };
        view.hexView.memoryRequested = delegate(ulong address, size_t length, ulong token) {
            if (_finished || _state != DebuggingState.paused)
                return false;
            _debugger.requestMemory(address, length, token);
            return true;
        };
        view.hexView.memoryWriteRequested = delegate(ulong address, const(ubyte)[] bytes, ulong token) {
            if (_finished || _state != DebuggingState.paused)
                return false;
            _debugger.writeMemory(address, bytes, token);
            return true;
        };
        if (view.hexView.hasAddress)
            view.hexView.setFocus();
        else
            view.focusAddress();
    }

    /// the values of the watch expressions (#650)
    void onWatchValues(ulong generation, DebugVariable[] values) {
        if (_watchPanel && !_finished)
            _watchPanel.onWatchValues(generation, values);
    }

    /**
        The result of an assignment (#651): after a successful one the context of the frame shown is requested again
        (other values may depend on the changed one; the panels update in place) and the Memory tab reads its rows
        again (#653); a failed one shows the debugger's error.
    */
    void onVariableAssigned(ulong generation, string id, bool success, string message) {
        Log.d("Variable assigned: ", id, " ", success, " ", message);
        if (_finished)
            return;
        if (success) {
            if (_state == DebuggingState.paused)
                _debugger.requestDebugContextInfo(currentThreadId, _currentFrame);
            if (MemoryPanel memory = _ide.memoryView)
                memory.hexView.refresh(); // the variable's bytes (#653)
            return;
        }
        if (_ide && _ide.window)
            _ide.window.showMessageBox(UIString.fromId("ERROR_CANNOT_SET_VALUE"c),
                message.length ? UIString.fromRaw(toUTF32(message)) : UIString.fromId("ERROR_VARIABLES_CHANGED"c));
    }

    /**
        Sets the watch expressions (#650): shown in the Watch tab, sent to the debugger once the program is loaded,
        and evaluated at once while the program is paused (the context of the frame shown is requested again).
    */
    void setWatchExpressions(string[] expressions, bool showWatches = false) {
        if (_watchPanel && showWatches)
            _watchPanel.showWatches();
        if (expressions == _watchExpressions)
            return; // e.g. an expression added again: nothing to evaluate
        _watchExpressions = expressions.dup;
        if (_watchPanel)
            _watchPanel.watchExpressions = _watchExpressions;
        if (_finished)
            return;
        // queued by the proxy; onProgramLoaded() sends them too, for the debugger's first stop
        _debugger.setWatchExpressions(_watchExpressions);
        if (_state == DebuggingState.paused)
            _debugger.requestDebugContextInfo(currentThreadId, _currentFrame);
    }

    void onStackFrameSelected(ulong threadId, int frame) {
        Log.d("Stack frame selected threadId=", threadId, " frameId=", frame);
        if (_debugInfo && !_finished) {
            if (DebugThread t = _debugInfo.findThread(threadId)) {
                frame = frameOrTop(frame, t.length); // as the debugger does (#673)
                updateLocation(t[frame]);
                _debugger.requestDebugContextInfo(threadId, frame);
            }
        }
    }

    void onResponse(ResponseCode code, string msg) {
        Log.d("Debugger response: ", code, " ", msg);
        if (!_observer || _finished || code != ResponseCode.Fail)
            return;
        if (_state == DebuggingState.loaded) { // the program wasn't started: there is nothing to debug
            _observer.onMessage(msg);
            _observer.onEnded(false, true, 0);
            _debugger.stop();
        } else
            _observer.onRefused(msg);
        //_callbackDelegate( delegate() { _callback.onResponse(code, msg); } );
    }

    void onDebuggerMessage(string msg) {
        _ide.logPanel.logLine("DBG: " ~ msg);
        if (_observer)
            _observer.onMessage(msg);
    }

    /// debugger is started and loaded program, you can set breakpoints at this time
    void onProgramLoaded(bool successful, bool debugInfoLoaded) {
        if (_finished)
            return;
        _ide.logPanel.logLine(trMsg("MSG_PROGRAM_LOADED"));
        _ide.statusLine.setStatusText(trMsg("MSG_STATUS_LOADED"));
        switchToDebugPerspective();
        // TODO: check succes status and debug info
        if (_breakpoints.length) {
            Log.v("Setting breakpoints");
            _debugger.setBreakpoints(_breakpoints);
        }
        _debugger.setWatchExpressions(_watchExpressions); // before the first stop (#650)
        Log.v("Starting execution");
        _debugger.execStart();
    }

    /**
        Shows a location: the execution line in its source file, and in the Disassembly tab (#652). The Disassembly
        tab opens where the source file isn't found, or with `showDisassembly` (after an instruction step); it stays
        selected when it is (the source file is opened or updated behind it), unless it was selected only because
        the source of an earlier location wasn't found. The Memory tab (#653) stays selected too; only an instruction
        step brings the Disassembly tab in front of it.
    */
    void updateLocation(DebugFrame location, bool showDisassembly = false) {
        _location = location;
        ProjectSourceFile sourceFile = location ? _ide.findSourceFile(location.projectFilePath, location.fullFilePath) : null;
        bool disassemblyWasActive = _ide.disassemblyActive;
        if (!disassemblyWasActive || showDisassembly)
            _disassemblyAuto = false; // another tab was selected, or an instruction step keeps the tab in front
        bool memoryActive = _ide.memoryActive;
        bool activateSource = !showDisassembly && !memoryActive && (!disassemblyWasActive || _disassemblyAuto);
        bool sourceShown;
        if (location) {
            if (sourceFile) {
                sourceShown = _ide.openSourceFile(sourceFile.filename, sourceFile, activateSource);
            } else {
                import std.file : exists;
                if (location.fullFilePath.length && exists(location.fullFilePath)) {
                    sourceShown = _ide.openSourceFile(location.fullFilePath, null, activateSource);
                } else {
                    Log.d("can not update location sourcefile does not exists:" ~ location.fullFilePath);
                }
            }
        }
        DSourceEdit[] editors = _ide.allOpenedEditors;
        foreach(ed; editors) {
            // a file without a project by its name: others have no project, too (#891)
            if (location && (sourceFile ? ed.projectSourceFile is sourceFile
                    : sameFile(normalizedFileName(ed.filename), normalizedFileName(location.fullFilePath))))
                ed.executionLine = location.line - 1;
            else
                ed.executionLine = -1;
        }
        if (location) {
            if (sourceShown && activateSource)
                _disassemblyAuto = false;
            else if (!sourceShown && !showDisassembly && !disassemblyWasActive && !memoryActive)
                _disassemblyAuto = true;
            updateDisassembly(location, showDisassembly || (!sourceShown && !memoryActive));
        }
    }

    /// state changed: running / paused / stopped
    void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {
        Log.d("onDebugState: ", state, " reason=", reason);
        if (_finished)
            return; // e.g. a stop reported before the exit: no execution line in the editors after the session
        _state = state;
        dropFrameInfoRequests();
        if (state == DebuggingState.stopped)
            _programExited = reason == StateChangeReason.exited;
        if (state == DebuggingState.paused)
            _contextKnown = false;
        if (_observer)
            _observer.onState(state, reason, location);
        if (_watchPanel)
            _watchPanel.paused = state == DebuggingState.paused; // values are edited while paused (#651)
        // the toolbar asks for the action states (Continue, steps, Stop) only when an update is requested (#647);
        // window.update() handles the request: below, or after this UI thread event for stopped
        _ide.requestActionsUpdate();
        if (state == DebuggingState.stopped) {
            _ide.logPanel.logLine(trMsg("MSG_PROGRAM_STOPPED"));
            _ide.statusLine.setStatusText(trMsg("MSG_STATUS_STOPPED"));
            _debugger.stop();
        } else if (state == DebuggingState.running) {
            //_ide.logPanel.logLine("Program is started");
            _ide.statusLine.setStatusText(trMsg("MSG_STATUS_RUNNING"));
            _ide.window.update();
        } else if (state == DebuggingState.paused) {
            _currentFrame = 0; // a new stop shows its top frame: a watch added before its context comes (#673)
            if (_watchPanel)
                _watchPanel.newStop(); // before the variables of this stop arrive
            if (MemoryPanel memory = _ide.memoryView)
                memory.hexView.newStop(); // read again: bytes that changed are marked
            updateLocation(location, _instructionStep);
            _instructionStep = false;
            //_ide.logPanel.logLine("Program is paused.");
            if (reason == StateChangeReason.exception)
                _ide.statusLine.setStatusText(trMsg("MSG_STATUS_SIGNAL"));
            else
                _ide.statusLine.setStatusText(trMsg("MSG_STATUS_PAUSED"));
            _ide.window.update();
        }
    }

    private Breakpoint[] _breakpoints;
    /// the breakpoints to set in the debugger: those whose file is known, not those of projects that are no longer
    /// in the workspace (#706)
    void onBreakpointListUpdated(Breakpoint[] breakpoints) {
        import std.algorithm : filter;
        import std.array : array;
        _breakpoints = breakpoints.filter!(bp => bp.fullFilePath.length > 0).array;
        if (_state == DebuggingState.running || _state == DebuggingState.paused) {
            _debugger.setBreakpoints(_breakpoints);
        }
    }

    void run() {
        _debugger.run();
    }

    /// one instruction, into or over calls; the stop shows the Disassembly tab (#652)
    private void stepInstruction(bool into) {
        _instructionStep = true;
        if (into)
            _debugger.execStepInstruction(currentThreadId);
        else
            _debugger.execNextInstruction(currentThreadId);
    }

    /// one source line, into or over calls; a failed instruction step before it doesn't open the tab (#652)
    private void stepLine(bool into) {
        _instructionStep = false;
        if (into)
            _debugger.execStepIn(currentThreadId);
        else
            _debugger.execStepOver(currentThreadId);
    }

    /// Run to cursor (#727): continues to `line` (1-based) of `file`
    void runToLine(string file, int line) {
        if (_state != DebuggingState.paused)
            return;
        _currentThreadId = 0;
        _instructionStep = false;
        _debugger.execRunToLine(file, line);
    }

    /// what an AI agent wants (#807). As the actions of the user, but steps are always by line, also while the Disassembly tab is in front
    void control(DebugAction action, string file, int line) {
        // the agent was told about the thread that has stopped. If its context hasn't come yet, `_debugInfo` is that of the stop
        // before; without a thread, the debugger takes the one that has stopped
        void selectStoppedThread() {
            _currentThreadId = _contextKnown ? _stoppedThreadId : 0;
            if (!_contextKnown)
                _debugInfo = null;
        }
        final switch (action) {
            case DebugAction.continue_:
                _currentThreadId = 0;
                _instructionStep = false;
                _debugger.execContinue();
                break;
            case DebugAction.stepOver:
                selectStoppedThread();
                stepLine(false);
                break;
            case DebugAction.stepInto:
                selectStoppedThread();
                stepLine(true);
                break;
            case DebugAction.stepOut:
                selectStoppedThread();
                _instructionStep = false;
                _debugger.execStepOut(currentThreadId);
                break;
            case DebugAction.runToLine:
                runToLine(file, line);
                break;
            case DebugAction.pause:
                _currentThreadId = 0;
                _debugger.execPause();
                break;
            case DebugAction.stop:
                _currentThreadId = 0;
                _debugger.stop();
                break;
            case DebugAction.wait:
                break;
        }
    }

    @property ulong currentThreadId() {
        if (_currentThreadId)
            return _currentThreadId;
        return _debugInfo ? _debugInfo.currentThreadId : 0;
    }
    bool handleAction(const Action a) {
        switch(a.id) {
            case IDEActions.DebugPause:
                if (_state == DebuggingState.running) {
                    _currentThreadId = 0;
                    _debugger.execPause();
                }
                return true;
            case IDEActions.DebugContinue:
            case IDEActions.DebugStartOrContinue:
                if (_state == DebuggingState.paused) {
                    _currentThreadId = 0;
                    _instructionStep = false; // a failed instruction step doesn't open the tab at the next stop
                    _debugger.execContinue();
                }
                return true;
            case IDEActions.DebugStop:
                //_debugger.execStop();
                Log.d("Trying to stop debugger");
                _currentThreadId = 0;
                _debugger.stop();
                return true;
            case IDEActions.DebugStepInto:
                if (_state == DebuggingState.paused) {
                    Log.d("DebugStepInto threadId=", currentThreadId);
                    if (instructionStepping) // by instruction while the Disassembly tab is in front (#652)
                        stepInstruction(true);
                    else
                        stepLine(true);
                }
                return true;
            case IDEActions.DebugStepOver:
                if (_state == DebuggingState.paused) {
                    Log.d("DebugStepOver threadId=", currentThreadId);
                    if (instructionStepping)
                        stepInstruction(false);
                    else
                        stepLine(false);
                }
                return true;
            case IDEActions.DebugShowDisassembly:
                if (_state == DebuggingState.paused) {
                    _disassemblyAuto = false; // selected by the user: stays in front
                    updateDisassembly(_location, true);
                }
                return true;
            case IDEActions.DebugShowMemory:
                if (_state == DebuggingState.paused)
                    showMemory();
                return true;
            case IDEActions.DebugStepOut:
                if (_state == DebuggingState.paused) {
                    Log.d("DebugStepOut threadId=", currentThreadId);
                    _instructionStep = false;
                    _debugger.execStepOut(currentThreadId);
                }
                return true;
            case IDEActions.DebugStepIntoInstruction:
                if (_state == DebuggingState.paused) {
                    Log.d("DebugStepIntoInstruction threadId=", currentThreadId);
                    stepInstruction(true);
                }
                return true;
            case IDEActions.DebugStepOverInstruction:
                if (_state == DebuggingState.paused) {
                    Log.d("DebugStepOverInstruction threadId=", currentThreadId);
                    stepInstruction(false);
                }
                return true;
            default:
                return false;
        }
    }

    /// override to handle specific actions state (e.g. change enabled state for supported actions)
    bool handleActionStateRequest(const Action a) {
        switch (a.id) {
            case IDEActions.DebugStop:
            case IDEActions.DebugPause:
                if (_state == DebuggingState.running)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugContinue:
            case IDEActions.DebugStartOrContinue:
            case IDEActions.DebugStepInto:
            case IDEActions.DebugStepOver:
            case IDEActions.DebugStepOut:
            case IDEActions.DebugStepIntoInstruction:
            case IDEActions.DebugStepOverInstruction:
            case IDEActions.DebugShowDisassembly:
            case IDEActions.DebugShowMemory:
            case IDEActions.DebugRunToCursor:
                if (_state == DebuggingState.paused)
                    a.state = ACTION_STATE_ENABLED;
                else
                    a.state = ACTION_STATE_DISABLE;
                return true;
            case IDEActions.DebugRestart: // a new session, started by the IDE frame (#728)
                a.state = ACTION_STATE_ENABLED;
                return true;
            default:
                return true;
        }
    }



    void switchToDebugPerspective() {
        _ide.dockHost.layoutPriority = [DockAlignment.Bottom, DockAlignment.Top, DockAlignment.Left, DockAlignment.Right];
        _watchPanel = new WatchPanel("watch");
        _watchPanel.dockAlignment = DockAlignment.Bottom;
        _watchPanel.variableChildrenRequested = delegate(ulong threadId, int frame, ulong generation, string id) {
            _debugger.requestVariableChildren(threadId, frame, generation, id);
        };
        _watchPanel.variableValuesRequested = delegate(ulong threadId, int frame, ulong generation, string[] ids) {
            if (!_finished && _state == DebuggingState.paused)
                _debugger.requestVariableValues(threadId, frame, generation, ids);
        };
        _watchPanel.variableAssignRequested = delegate(ulong threadId, int frame, ulong generation, string id,
                string expression) {
            if (!_finished && _state == DebuggingState.paused)
                _debugger.assignVariable(threadId, frame, generation, id, expression);
        };
        _watchPanel.registersRequested = delegate(ulong threadId, int frame, ulong token, bool all) {
            if (!_finished && _state == DebuggingState.paused)
                _debugger.requestRegisters(threadId, frame, token, all);
        };
        // "Show in memory" (#653): the variable's address in the frame shown
        _watchPanel.showMemoryRequested = delegate(string addressExpression) {
            if (_finished || _state != DebuggingState.paused)
                return;
            showMemory();
            if (MemoryPanel view = _ide.memoryView)
                view.showExpression(addressExpression);
        };
        _watchPanel.paused = _state == DebuggingState.paused;
        _watchPanel.watchExpressions = _watchExpressions;
        // kept in the workspace; the frame sets them here again (#650)
        _watchPanel.watchExpressionsChanged = delegate(string[] expressions) {
            _ide.setWatchExpressions(expressions);
        };
        _ide.dockHost.addDockedWindow(_watchPanel);
        _stackPanel = new StackPanel("stack");
        _stackPanel.dockAlignment = DockAlignment.Right;
        _ide.dockHost.addDockedWindow(_stackPanel);
        _stackPanel.stackFrameSelected = this;
    }

    void switchToDevelopPerspective() {
        _ide.dockHost.layoutPriority = IDEFrame.DEVELOP_DOCK_LAYOUT;
        _watchPanel = null;
        auto w = _ide.dockHost.removeDockedWindow("watch");
        if (w)
            destroy(w);
        _stackPanel = null;
        w = _ide.dockHost.removeDockedWindow("stack");
        if (w)
            destroy(w);
    }
}

// debugger callbacks that arrive while the debug panels don't exist don't crash (#642): no asserts, a
// regression is a null dereference
unittest {
    import ddebug.gdb.gdbinterface : GDBInterface;
    auto proxy = new DebuggerProxy(new GDBInterface(), delegate(void delegate() runnable) { runnable(); });
    auto handler = new DebuggerUIHandler(null, proxy); // not in debug perspective: no panels
    handler.onDebugContextInfo(new DebugThreadList, 1, 0);
    handler.onVariableInfo(1, null);
    handler.onVariableChildren(1, "var1", null);
    handler.onVariableValues(1, ["var1"], [null]);

    // after the exit status, late callbacks change nothing (they return before using the IDE frame, which is null)
    auto finished = new DebuggerUIHandler(null, proxy);
    finished._finished = true;
    finished.onDebugContextInfo(new DebugThreadList, 1, 0);
    finished.onDebugState(DebuggingState.paused, StateChangeReason.breakpointHit, new DebugFrame, null);
    finished.onProgramLoaded(true, true);
    finished.onStackFrameSelected(1, 0);
    assert(finished._debugInfo is null && finished._currentThreadId == 0 && finished._state == DebuggingState.loaded);
}
