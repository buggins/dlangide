module ddebug.common.debugger;

import core.thread;
import dlangui.core.logger;
import ddebug.common.queue;
import ddebug.common.execution;
import std.array : empty;
import std.algorithm : startsWith, endsWith, equal;
import std.string : format;

enum DebuggingState {
    loaded,
    running,
    paused,
    stopped
}

enum StateChangeReason {
    unknown,
    breakpointHit,
    endSteppingRange,
    exception,
    exited,
}

class LocationBase {
    string file;
    string fullFilePath;
    string projectFilePath;
    string from;
    int line;
    this() {}
    this(LocationBase v) {
        file = v.file;
        fullFilePath = v.fullFilePath;
        projectFilePath = v.projectFilePath;
        line = v.line;
        from = v.from;
    }
    LocationBase clone() { return new LocationBase(this); }
}

class Breakpoint : LocationBase {
    int id;
    bool enabled = true;
    string projectName;
    /// stops only when this expression is true (empty: always) (#78)
    string condition;
    /// in a file of a DUB package: its version when the breakpoint was set, and `projectName` is the package's name
    /// without a version (empty in other files) (#700)
    string dependencyVersion;
    /// only for the debug session of an AI agent, which has set it (#807): isn't saved
    bool isTemporary;
    this() {
        id = _nextBreakpointId++;
    }
    this(Breakpoint v) {
        super(v);
        id = v.id;
        enabled = v.enabled;
        projectName = v.projectName;
        condition = v.condition;
        dependencyVersion = v.dependencyVersion;
        isTemporary = v.isTemporary;
    }
    override Breakpoint clone() {
        return new Breakpoint(this);
    }
}

/// what the debugger reports about a breakpoint during a session (#78)
struct BreakpointState {
    /// `Breakpoint.id`
    int id;
    /// times the program stopped there in this session
    int hitCount;
    /// set in the program's code (false: pending, e.g. in a library not loaded yet, or refused)
    bool bound;
    /// the function it is in, if the debugger reports it
    string func;
    /// the debugger's error (the breakpoint or its condition was refused) or a note about it, empty if none
    string message;
    /// the debugger hasn't said yet if it has set it: `bound` is only false for now
    bool unanswered;
}

/// a line of a disassembly (#652): an instruction, or the source line (`isSource`) of the instructions after it
struct DisassemblyLine {
    bool isSource;
    /// the instruction's address
    ulong address;
    /// the function of the instruction, demangled; its offset in it, -1 if unknown
    string func;
    int offset = -1;
    /// the instruction, as the debugger shows it
    string instruction;
    /// the source line: the full path of its file (may be empty), its number (from 1)
    string file;
    int line;
}

/// a CPU register and its value in a frame (#735)
struct DebugRegister {
    /// the debugger's number of the register
    int number;
    string name;
    /// as the debugger prints it in hex; a vector register's lists its views (`{v4_float = {...}, ...}`)
    string value;
    /// one of the general registers of the architecture (`generalRegisters()`): shown first
    bool general;
}

/// bytes read from the debugged program's memory (#653): `bytes.length` bytes from `address`
struct MemoryBlock {
    ulong address;
    ubyte[] bytes;
}

private struct GeneralRegisterSet {
    /// a register only this architecture has
    string marker;
    string[] names;
}

// CTFE: prefix ~ first .. prefix ~ last
private string[] numberedNames(string prefix, int first, int last) {
    import std.conv : to;
    string[] res;
    foreach (i; first .. last + 1)
        res ~= prefix ~ to!string(i);
    return res;
}

/// the general registers of the architectures, as GDB and LLDB name them (#735); the first set whose marker the
/// target has applies (AArch64 before 32-bit ARM: both have cpsr)
private immutable GeneralRegisterSet[] GENERAL_REGISTER_SETS = [
    GeneralRegisterSet("rip", ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp"] ~ numberedNames("r", 8, 15)
        ~ ["rip", "eflags", "rflags", "cs", "ss", "ds", "es", "fs", "gs", "fs_base", "gs_base"]),
    GeneralRegisterSet("eip", ["eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip", "eflags",
        "cs", "ss", "ds", "es", "fs", "gs"]),
    GeneralRegisterSet("x28", numberedNames("x", 0, 30) ~ ["fp", "lr", "sp", "pc", "cpsr"]),
    GeneralRegisterSet("cpsr", numberedNames("r", 0, 12) ~ ["sp", "lr", "pc", "cpsr"]),
];

/**
    Which registers of `names` (the debugger's names by register number; empty for numbers without a register)
    are general registers (#735): the integer, pointer, flags and segment registers, without the parts of them
    (`eax` of `rax`), the floating point and the vector registers. An architecture not listed: all registers.
*/
bool[] generalRegisters(const string[] names) {
    import std.algorithm : canFind;
    bool[] res = new bool[names.length];
    foreach (set; GENERAL_REGISTER_SETS) {
        if (!names.canFind(set.marker))
            continue;
        foreach (i, n; names)
            res[i] = n.length && set.names.canFind(n);
        return res;
    }
    foreach (i, n; names)
        res[i] = n.length > 0;
    return res;
}

// general registers by architecture (#735)
unittest {
    // GDB, x86-64: the sub-registers (eax), x87, vector and mask registers are others
    assert(generalRegisters(["rax", "rip", "eflags", "st0", "xmm0", "", "ymm0h", "k0", "fs_base", "eax", "al", "r15"])
        == [true, true, true, false, false, false, false, false, true, false, false, true]);
    // LLDB, x86-64: rflags
    assert(generalRegisters(["rax", "rflags", "rip", "eax"]) == [true, true, true, false]);
    // x86
    assert(generalRegisters(["eax", "esp", "eip", "eflags", "st0", "xmm0", "ax"])
        == [true, true, true, true, false, false, false]);
    // AArch64 (not as ARM, which has cpsr too), ARM
    assert(generalRegisters(["x0", "x28", "x30", "sp", "pc", "cpsr", "v0", "d0", "w0"])
        == [true, true, true, true, true, true, false, false, false]);
    assert(generalRegisters(["r0", "r12", "sp", "lr", "pc", "cpsr", "d0", "s0"])
        == [true, true, true, true, true, true, false, false]);
    // not known: all, without the numbers that have no register
    assert(generalRegisters(["a", "", "b"]) == [true, false, true]);
}

class DebugFrame : LocationBase {
    ulong address;
    string func;
    int level;
    /// the signal that has stopped the program here, e.g. SIGSEGV; null if none did
    string signal;
    DebugVariableList locals;

    @property string formattedAddress() {
        if (address < 0x100000000) {
            return "%08x".format(address);
        } else {
            return "%016x".format(address);
        }
    }

    this() {}
    this(DebugFrame v) {
        super(v);
        address = v.address;
        func = v.func;
        level = v.level;
        signal = v.signal;
        if (v.locals)
            locals = new DebugVariableList(v.locals);
    }
    override DebugFrame clone() { return new DebugFrame(this); }

    void fillMissingFields(LocationBase v) {
        if (file.empty)
            file = v.file;
        if (fullFilePath.empty)
            fullFilePath = v.fullFilePath;
        if (projectFilePath.empty)
            projectFilePath = v.projectFilePath;
        if (!line)
            line = v.line;
    }
}

class DebugThread {
    ulong id;
    string name;
    DebugFrame frame;
    DebuggingState state;
    DebugStack stack;

    this() {
    }
    this(DebugThread v) {
        id = v.id;
        name = v.name;
        if (v.frame)
            frame = new DebugFrame(v.frame);
        state = v.state;
        if (v.stack)
            stack = new DebugStack(v.stack);
    }
    DebugThread clone() { return new DebugThread(this); }

    @property string displayName() {
        return "%u: %s".format(id, name);
    }

    @property int length() { 
        if (stack && stack.length > 0)
            return stack.length;
        if (frame)
            return 1;
        return 0; 
    }
    /// the frame at `index` (0 = top), null if there is none (#640)
    DebugFrame opIndex(int index) { 
        if (index < 0 || index >= length)
            return null;
        if (stack && stack.length > 0)
            return stack[index];
        if (frame && index == 0)
            return frame;
        return null; 
    }
}

unittest {
    auto t = new DebugThread();
    assert(t.length == 0 && t[0] is null);
    t.frame = new DebugFrame();
    assert(t.length == 1 && t[0] is t.frame && t[1] is null);
    t.stack = new DebugStack();
    t.stack.frames = [new DebugFrame(), new DebugFrame()];
    assert(t.length == 2 && t[1] is t.stack.frames[1]);
    assert(t[2] is null && t[-1] is null); // #640: stack[length] was read
}

/// `frame` if a stack of `stackLength` frames has it, else the top frame 0 (#673): a frame index kept from a longer
/// stack (a selection made before the program stopped again)
int frameOrTop(int frame, int stackLength) {
    return frame >= 0 && frame < stackLength ? frame : 0;
}

unittest {
    assert(frameOrTop(1, 3) == 1 && frameOrTop(2, 3) == 2);
    assert(frameOrTop(3, 3) == 0 && frameOrTop(5, 3) == 0 && frameOrTop(-1, 3) == 0);
    assert(frameOrTop(0, 0) == 0 && frameOrTop(1, 0) == 0);
}

class DebugThreadList {
    DebugThread[] threads;
    ulong currentThreadId;
    this() {}
    this(DebugThreadList v) {
        currentThreadId = v.currentThreadId;
        foreach(t; v.threads)
            threads ~= new DebugThread(t);
    }
    DebugThreadList clone() { return new DebugThreadList(this); }

    @property DebugThread currentThread() {
        return findThread(currentThreadId);
    }
    DebugThread findThread(ulong id) {
        foreach(t; threads)
            if (t.id == id)
                return t;
        return null;
    }
    @property int length() { return cast(int)threads.length; }
    DebugThread opIndex(int index) { return threads[index]; }
}

class DebugStack {
    DebugFrame[] frames;

    this() {}
    this(DebugStack v) {
        foreach(t; v.frames)
            frames ~= new DebugFrame(t);
    }

    @property int length() { return cast(int)frames.length; }
    DebugFrame opIndex(int index) { return frames[index]; }
}

class DebugVariable {
    string name;
    string type;
    string value;
    /// identifies the variable in its frame (#637): the name of a local, then `.field` or `[index]` for children
    string id;
    /// number of children: 0 for a leaf, -1 if not known yet; the children are requested with
    /// `Debugger.requestVariableChildren()`
    int numChildren;
    /// a D expression for the variable, to watch it (#650); null if there is none (e.g. a pointer target, base
    /// class parts, one of two locals with the same name)
    string expr;
    /// true if a new value can be assigned with `Debugger.assignVariable()` (#651): a variable object without
    /// children, or a pointer
    bool editable;
    /// true if `value` is the debugger's short form (GDB's `{...}` for a compound value): the full value is read
    /// with `Debugger.requestVariableValues()` when the row is in view (#641)
    bool valueIncomplete;
    DebugVariable[] children;

    this() {}
    /// deep copy
    this(DebugVariable v) {
        name = v.name;
        type = v.type;
        value = v.value;
        id = v.id;
        numChildren = v.numChildren;
        expr = v.expr;
        editable = v.editable;
        valueIncomplete = v.valueIncomplete;
        // deep copy of child vars
        foreach(item; v.children)
            children ~= new DebugVariable(item);
    }
}

class DebugVariableList {
    DebugVariable[] variables;
    /// the debugger's variable generation these variables belong to: children requests pass it back (#637)
    ulong generation;
    this() {}
    this(DebugVariableList v) {
        generation = v.generation;
        foreach(t; v.variables)
            variables ~= new DebugVariable(t);
    }

    @property int length() { return variables ? cast(int)variables.length : 0; }

    DebugVariable opIndex(int index) { 
        if (!variables || index < 0 || index > variables.length)
            return null;
        return variables[index];
    }
}

static __gshared _nextBreakpointId = 1;

interface Debugger : ProgramExecution {
    void setDebuggerCallback(DebuggerCallback callback);
    void setDebuggerExecutable(string debuggerExecutable);

    /// can be called after program is loaded
    void execStart();
    /// continue execution
    void execContinue();
    /// stop program execution
    void execStop();
    /// interrupt execution
    void execPause();
    /// step over
    void execStepOver(ulong threadId);
    /// step in
    void execStepIn(ulong threadId);
    /// step out
    void execStepOut(ulong threadId);
    /// step one machine instruction, into calls (#652)
    void execStepInstruction(ulong threadId);
    /// step one machine instruction, over calls (#652)
    void execNextInstruction(ulong threadId);
    /// continue to `file`:`line` (1-based; Run to cursor, #727): a temporary breakpoint, deleted at the next stop
    void execRunToLine(string file, int line);

    /// update list of breakpoints
    void setBreakpoints(Breakpoint[] bp);

    /// request stack trace and local vars for thread and frame
    void requestDebugContextInfo(ulong threadId, int frame);
    /// request the children of a variable (`DebugVariable.id`) of the variables of `generation` (#637); answered
    /// with `DebuggerCallback.onVariableChildren()`, not at all if the generation is no longer current
    void requestVariableChildren(ulong threadId, int frame, ulong generation, string id);
    /// the watch expressions (#650): evaluated in the frame of each `DebuggerCallback.onDebugContextInfo()` and sent
    /// with `DebuggerCallback.onWatchValues()`
    void setWatchExpressions(string[] expressions);
    /// assigns an expression to a variable (`DebugVariable.id`, `editable`) of the variables of `generation` (#651);
    /// answered with `DebuggerCallback.onVariableAssigned()`
    void assignVariable(ulong threadId, int frame, ulong generation, string id, string expression);
    /// reads the full values of variables (`DebugVariable.id`, `valueIncomplete`) of the variables of `generation`
    /// (#641); answered with `DebuggerCallback.onVariableValues()`, not if the variables were replaced meanwhile
    void requestVariableValues(ulong threadId, int frame, ulong generation, string[] ids);
    /// disassembles the function at `address`, or the code after it (#652); answered with
    /// `DebuggerCallback.onDisassembly()`
    void requestDisassembly(ulong address);
    /// reads the registers of a frame (#735): the general ones (`DebugRegister.general`), or all of them with `all`;
    /// answered with `DebuggerCallback.onRegisters()` with the same `token`
    void requestRegisters(ulong threadId, int frame, ulong token, bool all);
    /// the address an expression gives in a frame (#653): of the memory it points to, as `-data-read-memory-bytes`
    /// takes it, or its value as a number; answered with `DebuggerCallback.onAddress()` with the same `token`
    void requestAddress(ulong threadId, int frame, string expression, ulong token);
    /// reads the threads, and the stack and the variables of a frame (#807) without changing the frame shown; `threadId` 0:
    /// the thread that has stopped. Answered with `DebuggerCallback.onFrameInfo()` with the same `token`
    void requestFrameInfo(ulong threadId, int frame, ulong token);
    /// reads the value of an expression in a frame (#807), with its fields or elements down to `depth` levels and at most
    /// `maxChildren` of each value; `threadId` 0: the thread that has stopped. Answered with `DebuggerCallback.onExpression()`
    /// with the same `token`, not if the program goes on before
    void requestExpression(ulong threadId, int frame, string expression, int depth, int maxChildren, ulong token);
    /// reads `length` bytes of memory from `address` (#653); answered with `DebuggerCallback.onMemory()` with the
    /// same `token`
    void requestMemory(ulong address, size_t length, ulong token);
    /// writes `bytes` to memory at `address` (#653); answered with `DebuggerCallback.onMemoryWritten()` with the
    /// same `token`
    void writeMemory(ulong address, const(ubyte)[] bytes, ulong token);
}

interface DebuggerCallback : ProgramExecutionStatusListener {
    /// debugger message line
    void onDebuggerMessage(string msg);

    /// debugger is started and loaded program, you can set breakpoints at this time
    void onProgramLoaded(bool successful, bool debugInfoLoaded);

    /// state changed: running / paused / stopped
    void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp);

    /// `ResponseCode.Fail`: the debugger refused to start or continue the program, or a step; `msg` is its error
    void onResponse(ResponseCode code, string msg);

    /// send debug context (threads, stack frames, local vars...)
    void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame);
    /// the children of a variable requested with `Debugger.requestVariableChildren()`; empty if it has none or they
    /// can't be read (#637)
    void onVariableChildren(ulong generation, string id, DebugVariable[] children);
    /// the locals sent with `onDebugContextInfo()` again, with their types and numbers of children (#637)
    void onVariableInfo(ulong generation, DebugVariable[] variables);
    /// the values of the watch expressions in the frame sent with `onDebugContextInfo()` (#650), in their order:
    /// ids are `watchExpressionId(expression)`, an expression that can't be evaluated has the error as its value
    /// and no children; the children are requested with `Debugger.requestVariableChildren()`
    void onWatchValues(ulong generation, DebugVariable[] values);
    /// the result of `Debugger.assignVariable()` (#651): the new value, or the debugger's error message (null if
    /// the variables were replaced before the assignment)
    void onVariableAssigned(ulong generation, string id, bool success, string message);
    /// the full values requested with `Debugger.requestVariableValues()` (#641): `values[i]` for `ids[i]`, null if
    /// it couldn't be read
    void onVariableValues(ulong generation, string[] ids, string[] values);
    /// the states of all breakpoints of the session (#78), after each change: inserted, hit, condition set
    void onBreakpointStates(BreakpointState[] states);
    /// the disassembly requested for `address` with `Debugger.requestDisassembly()` (#652), in address order with
    /// the source lines; empty and the debugger's error if it can't disassemble
    void onDisassembly(ulong address, DisassemblyLine[] lines, string error);
    /// the registers requested with `Debugger.requestRegisters()` (#735), in the debugger's order; `hasOthers`: the
    /// target has registers that aren't general; empty and the debugger's error if they can't be read
    void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error);
    /// the address of an expression requested with `Debugger.requestAddress()` (#653), or the debugger's error
    void onAddress(ulong token, string expression, ulong address, string error);
    /// what was requested with `Debugger.requestFrameInfo()` (#807): the thread `threadId` of `threads` has its stack, and the
    /// frame `frame` its variables; or the debugger's error, null if there is none
    void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error);
    /// the value requested with `Debugger.requestExpression()` (#807); `DebugVariable.numChildren` is larger than the number of
    /// `children` if not all are there, and -1 if it isn't known. Or null and the debugger's error
    void onExpression(ulong token, DebugVariable value, string error);
    /// the memory requested with `Debugger.requestMemory()` (#653): the readable parts of the range, in address
    /// order; bytes that aren't in a block can't be read. Empty and the debugger's error if none can be read
    void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error);
    /// the result of `Debugger.writeMemory()` (#653): null, or the debugger's error
    void onMemoryWritten(ulong token, ulong address, size_t length, string error);
}

/// the `DebugVariable.id` of a watch expression's value (#650): not a D identifier, so it can't be the id of a local
string watchExpressionId(string expression) {
    return "watch:" ~ expression;
}

enum ResponseCode : int {
    /// Operation finished successfully
    Ok = 0,

    // more success codes here

    /// General purpose failure code
    Fail = 1000,
    /// method is not implemented
    NotImplemented,
    /// error running debugger
    CannotRunDebugger,

    // more error codes here
}

alias Runnable = void delegate();

//interface Debugger {
//    /// start debugging
//    void startDebugging(string debuggerExecutable, string executable, string[] args, string workingDir, DebuggerResponse response);
//}



/// proxy for debugger interface implementing async calls
class DebuggerProxy : Debugger, DebuggerCallback {
    private DebuggerBase _debugger;
    private void delegate(void delegate() runnable) _callbackDelegate;

    this(DebuggerBase debugger, void delegate(void delegate() runnable) callbackDelegate) {
        _debugger = debugger;
        _callbackDelegate = callbackDelegate;
    }

    /// returns true if it's debugger
    @property bool isDebugger() { return true; }
    /// returns true if it's mago debugger
    @property bool isMagoDebugger() { return _debugger.isMagoDebugger; }

    /// executable file
    @property string executableFile() { return _debugger.executableFile; }
    /// returns execution status
    //@property ExecutionStatus status();

    void setExecutableParams(string executableFile, string[] args, string workingDir, ProgramEnvironment environment) {
        _debugger.setExecutableParams(executableFile, args, workingDir, environment);
    }

    /// set external terminal parameters before execution
    void setTerminalExecutable(string terminalExecutable) {
        _debugger.setTerminalExecutable(terminalExecutable);
    }

    /// set terminal device name before execution
    void setTerminalTty(string terminalTty) {
        _debugger.setTerminalTty(terminalTty);
    }

    /// set debugger executable
    void setDebuggerExecutable(string debuggerExecutable) {
        _debugger.setDebuggerExecutable(debuggerExecutable);
    }

    protected DebuggerCallback _callback;
    /// set debugger callback
    void setDebuggerCallback(DebuggerCallback callback) {
        _callback = callback;
        _debugger.setDebuggerCallback(this);
    }

    /// called when program execution is stopped
    void onProgramExecutionStatus(ProgramExecution process, ExecutionStatus status, int exitCode) {
        DebuggerProxy proxy = this;
        _callbackDelegate( delegate() { _callback.onProgramExecutionStatus(proxy, status, exitCode); } );
    }

    /// debugger is started and loaded program, you can set breakpoints at this time
    void onProgramLoaded(bool successful, bool debugInfoLoaded) {
        _callbackDelegate( delegate() { _callback.onProgramLoaded(successful, debugInfoLoaded); } );
    }

    /// state changed: running / paused / stopped
    void onDebugState(DebuggingState state, StateChangeReason reason, DebugFrame location, Breakpoint bp) {
        _callbackDelegate( delegate() { _callback.onDebugState(state, reason, location, bp); } );
    }

    /// send debug context (threads, stack frames, local vars...)
    void onDebugContextInfo(DebugThreadList info, ulong threadId, int frame) {
        _callbackDelegate( delegate() { _callback.onDebugContextInfo(info, threadId, frame); } );
    }

    /// the children of a variable (#637)
    void onVariableChildren(ulong generation, string id, DebugVariable[] children) {
        _callbackDelegate( delegate() { _callback.onVariableChildren(generation, id, children); } );
    }

    /// the locals with their types and numbers of children (#637)
    void onVariableInfo(ulong generation, DebugVariable[] variables) {
        _callbackDelegate( delegate() { _callback.onVariableInfo(generation, variables); } );
    }
    /// the values of the watch expressions (#650)
    void onWatchValues(ulong generation, DebugVariable[] values) {
        _callbackDelegate( delegate() { _callback.onWatchValues(generation, values); } );
    }
    /// the result of an assignment (#651)
    void onVariableAssigned(ulong generation, string id, bool success, string message) {
        _callbackDelegate( delegate() { _callback.onVariableAssigned(generation, id, success, message); } );
    }
    /// the breakpoints' states (#78)
    void onBreakpointStates(BreakpointState[] states) {
        _callbackDelegate( delegate() { _callback.onBreakpointStates(states); } );
    }
    /// full values of variables (#641)
    void onVariableValues(ulong generation, string[] ids, string[] values) {
        _callbackDelegate( delegate() { _callback.onVariableValues(generation, ids, values); } );
    }
    /// a disassembly (#652)
    void onDisassembly(ulong address, DisassemblyLine[] lines, string error) {
        _callbackDelegate( delegate() { _callback.onDisassembly(address, lines, error); } );
    }
    /// registers (#735)
    void onRegisters(ulong token, DebugRegister[] registers, bool hasOthers, string error) {
        _callbackDelegate( delegate() { _callback.onRegisters(token, registers, hasOthers, error); } );
    }
    /// an expression's address (#653)
    void onAddress(ulong token, string expression, ulong address, string error) {
        _callbackDelegate( delegate() { _callback.onAddress(token, expression, address, error); } );
    }

    void onFrameInfo(ulong token, DebugThreadList threads, ulong threadId, int frame, string error) {
        _callbackDelegate( delegate() { _callback.onFrameInfo(token, threads, threadId, frame, error); } );
    }

    void onExpression(ulong token, DebugVariable value, string error) {
        _callbackDelegate( delegate() { _callback.onExpression(token, value, error); } );
    }
    /// memory (#653)
    void onMemory(ulong token, ulong address, size_t length, MemoryBlock[] blocks, string error) {
        _callbackDelegate( delegate() { _callback.onMemory(token, address, length, blocks, error); } );
    }
    /// a memory write (#653)
    void onMemoryWritten(ulong token, ulong address, size_t length, string error) {
        _callbackDelegate( delegate() { _callback.onMemoryWritten(token, address, length, error); } );
    }

    void onResponse(ResponseCode code, string msg) {
        _callbackDelegate( delegate() { _callback.onResponse(code, msg); } );
    }

    void onDebuggerMessage(string msg) {
        _callbackDelegate( delegate() { _callback.onDebuggerMessage(msg); } );
    }

    /// start execution
    void run() {
        Log.d("DebuggerProxy.run()");
        _debugger.run();
        //_debugger.postRequest(delegate() { _debugger.run();    });
    }
    /// stop execution
    void stop() {
        Log.d("DebuggerProxy.stop()");
        _debugger.stop();
        //_debugger.postRequest(delegate() { _debugger.stop(); });
    }

    /// start execution, can be called after program is loaded
    void execStart() {
        _debugger.postRequest(delegate() { _debugger.execStart(); });
    }
    /// continue program
    void execContinue() {
        _debugger.postRequest(delegate() { _debugger.execContinue(); });
    }
    /// stop program execution
    void execStop() {
        _debugger.postRequest(delegate() { _debugger.execStop(); });
    }
    /// interrupt execution
    void execPause() {
        _debugger.postRequest(delegate() { _debugger.execPause(); });
    }
    /// step over
    void execStepOver(ulong threadId) {
        _debugger.postRequest(delegate() { _debugger.execStepOver(threadId); });
    }
    /// step in
    void execStepIn(ulong threadId) {
        _debugger.postRequest(delegate() { _debugger.execStepIn(threadId); });
    }
    /// step out
    void execStepOut(ulong threadId) {
        _debugger.postRequest(delegate() { _debugger.execStepOut(threadId); });
    }
    /// step one machine instruction, into calls (#652)
    void execStepInstruction(ulong threadId) {
        _debugger.postRequest(delegate() { _debugger.execStepInstruction(threadId); });
    }
    /// step one machine instruction, over calls (#652)
    void execNextInstruction(ulong threadId) {
        _debugger.postRequest(delegate() { _debugger.execNextInstruction(threadId); });
    }
    /// continue to `file`:`line` (Run to cursor, #727)
    void execRunToLine(string file, int line) {
        _debugger.postRequest(delegate() { _debugger.execRunToLine(file, line); });
    }
    /// request stack trace and local vars for thread and frame
    void requestDebugContextInfo(ulong threadId, int frame) {
        _debugger.postRequest(delegate() { _debugger.requestDebugContextInfo(threadId, frame); });
    }
    /// request the children of a variable (#637)
    void requestVariableChildren(ulong threadId, int frame, ulong generation, string id) {
        _debugger.postRequest(delegate() { _debugger.requestVariableChildren(threadId, frame, generation, id); });
    }
    /// the watch expressions (#650)
    void setWatchExpressions(string[] expressions) {
        string[] copy = expressions.dup;
        _debugger.postRequest(delegate() { _debugger.setWatchExpressions(copy); });
    }
    /// assigns an expression to a variable (#651)
    void assignVariable(ulong threadId, int frame, ulong generation, string id, string expression) {
        _debugger.postRequest(delegate() { _debugger.assignVariable(threadId, frame, generation, id, expression); });
    }
    /// reads full values of variables (#641)
    void requestVariableValues(ulong threadId, int frame, ulong generation, string[] ids) {
        string[] copy = ids.dup;
        _debugger.postRequest(delegate() { _debugger.requestVariableValues(threadId, frame, generation, copy); });
    }
    /// disassembles the function at `address` (#652)
    void requestDisassembly(ulong address) {
        _debugger.postRequest(delegate() { _debugger.requestDisassembly(address); });
    }
    /// reads the registers of a frame (#735)
    void requestRegisters(ulong threadId, int frame, ulong token, bool all) {
        _debugger.postRequest(delegate() { _debugger.requestRegisters(threadId, frame, token, all); });
    }
    /// an expression's address (#653)
    void requestAddress(ulong threadId, int frame, string expression, ulong token) {
        _debugger.postRequest(delegate() { _debugger.requestAddress(threadId, frame, expression, token); });
    }

    void requestFrameInfo(ulong threadId, int frame, ulong token) {
        _debugger.postRequest(delegate() { _debugger.requestFrameInfo(threadId, frame, token); });
    }

    void requestExpression(ulong threadId, int frame, string expression, int depth, int maxChildren, ulong token) {
        _debugger.postRequest(delegate() { _debugger.requestExpression(threadId, frame, expression, depth, maxChildren, token); });
    }
    /// reads memory (#653)
    void requestMemory(ulong address, size_t length, ulong token) {
        _debugger.postRequest(delegate() { _debugger.requestMemory(address, length, token); });
    }
    /// writes memory (#653)
    void writeMemory(ulong address, const(ubyte)[] bytes, ulong token) {
        immutable(ubyte)[] copy = bytes.idup; // the caller may change its array before the request runs
        _debugger.postRequest(delegate() { _debugger.writeMemory(address, copy, token); });
    }

    /// update list of breakpoints
    void setBreakpoints(Breakpoint[] breakpoints) {
        Breakpoint[] cloned;
        foreach(bp; breakpoints)
            cloned ~= bp.clone;
        _debugger.postRequest(delegate() { _debugger.setBreakpoints(cloned); });
    }
}

abstract class DebuggerBase : Thread, Debugger {
    protected bool _runRequested;
    protected bool _stopRequested;
    private bool _finished;
    protected BlockingQueue!Runnable _queue;

    protected ExecutionStatus _status = ExecutionStatus.NotStarted;
    protected int _exitCode = 0;

    /// provides _executableFile, _executableArgs, _executableWorkingDir, _executableEnvironment parameters and setter function setExecutableParams
    mixin ExecutableParams;
    /// provides _terminalExecutable, _terminalTty, setTerminalExecutable, and setTerminalTty
    mixin TerminalParams;

    protected DebuggerCallback _callback;
    void setDebuggerCallback(DebuggerCallback callback) {
        _callback = callback;
    }

    protected string _debuggerExecutable;
    void setDebuggerExecutable(string debuggerExecutable) {
        _debuggerExecutable = debuggerExecutable;
    }

    /// returns true if it's mago debugger
    @property bool isMagoDebugger() {
        import std.string;
        return _debuggerExecutable.indexOf("mago-mi") >= 0;
    }

    /// true if the debugger is lldb-mi (#735)
    @property bool isLldbDebugger() {
        import std.string;
        return _debuggerExecutable.indexOf("lldb-mi") >= 0;
    }


    @property bool isDebugger() { return true; }

    @property string executableFile() {
        return _executableFile;
    }

    void postRequest(Runnable request) {
        _queue.put(request);
    }

    this() {
        super(&threadFunc);
        _queue = new BlockingQueue!Runnable();
    }

    ~this() {
        //stop();
        //destroy(_queue);
        _queue = null;
    }

    // call from GUI thread
    void run() {
        Log.d("DebuggerBase.run()");
        assert(!_runRequested);
        _runRequested = true;
        postRequest(&startDebugging);
        start();
    }

    void startDebugging() {
        // override to implement
    }

    void stop() {
        Log.i("Debugger.stop()");
        if (_stopRequested)
            return;
        _stopRequested = true;
        _queue.close();
    }

    bool _threadStarted;
    protected void onDebuggerThreadStarted() {
        _threadStarted = true;
    }

    protected void onDebuggerThreadFinished() {
        _callback.onProgramExecutionStatus(this, _status, _exitCode);
    }
    
    /// thread func: execute all tasks from queue
    private void threadFunc() {
        onDebuggerThreadStarted();
        Log.i("Debugger thread started");
        try {
            while (!_stopRequested) {
                Runnable task;
                if (_queue.get(task, 0)) {
                    task();
                }
            }
        } catch (Exception e) {
            Log.e("Exception in debugger thread", e);
        }
        Log.i("Debugger thread finished");
        _finished = true;
        onDebuggerThreadFinished();
    }

}

/// helper for removing class array item by ref
T removeItem(T)(ref T[]array, T item) {
    for (int i = cast(int)array.length - 1; i >= 0; i--) {
        if (array[i] is item) {
            for (int j = i; j < array.length - 1; j++)
                array[j] = array[j + 1];
            array.length = array.length - 1;
            return item;
        }
    }
    return null;
}

/// helper for removing array item by index
T removeItem(T)(ref T[]array, ulong index) {
    if (index >= 0 && index < array.length) {
        T res = array[index];
        for (int j = cast(int)index; j < array.length - 1; j++)
            array[j] = array[j + 1];
        array.length = array.length - 1;
        return res;
    }
    return null;
}

