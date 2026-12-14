module ddebug.gdb.gdbmiparser;

import dlangui.core.logger;
import std.utf;
import std.conv : to;
import std.array : empty;
import std.algorithm : startsWith, endsWith, equal;
import std.string : format;
import ddebug.common.debugger;

/// result class
enum ResultClass {
    done,
    running,
    connected,
    error,
    exit,
    other
}

/// async message class
enum AsyncClass {
    running,
    stopped,
    library_loaded,
    library_unloaded,
    thread_group_added,
    thread_group_started,
    thread_group_exited,
    thread_created,
    thread_exited,
    other
}

/// Parse GDB MI output string
MIValue parseMI(string s) {
    string src = s;
    try {
        bool err = false;
        //Log.e("Tokenizing MI output: " ~ src);
        MIToken[] tokens = tokenizeMI(s, err);
        if (err) {
            // tokenizer error
            Log.e("Cannot tokenize MI output `" ~ src ~ "`");
            return null;
        }
        //Log.v("Parsing tokens " ~ tokens.dumpTokens);
        MIValue[] items = parseMIList(tokens);
        //Log.v("Found " ~ to!string(items.length) ~ " values in list");
        return new MIList(items);
    } catch (Exception e) {
        Log.e("Cannot parse MI output `" ~ src ~ "`", e.msg);
        return null;
    }
}

string demangleFunctionName(string mangledName) {
    import std.ascii;
    if (!mangledName)
        return mangledName;
    string fn = mangledName;
    if (!fn.startsWith("_D")) {
        // trying to fix strange corrupted mangling under OSX/dmd/lldb
    	if (fn.length < 3 || fn[0]!='D' || !isDigit(fn[1]))
        	return mangledName;
        fn = "_" ~ mangledName;
    }
    import std.demangle;
    import std.ascii;
    //import core.demangle : Demangle;
    uint i = 0;
    for(; i < fn.length && (fn[i] == '_' || isAlphaNum(fn[i])); i++) {
        // next
    }
    string rest = i < fn.length ? fn[i .. $] : null;
    try {
        return demangle(fn[0..i]) ~ rest;
    } catch (Exception e) {
        // cannot demangle
        Log.v("Failed to demangle " ~ fn[0..i]);
        return mangledName;
    }
}

/*
    frame = {
            addr = "0x00000000004015b2",
            func = "D main",
            args = [],
            file = "source\app.d",
            fullname = "D:\projects\d\dlangide\workspaces\helloworld\helloworld/source\app.d",
            line = "8"
    },
*/
DebugFrame parseFrame(MIValue frame) {
    import std.path;
    if (!frame)
        return null;
    DebugFrame location = new DebugFrame();
    location.file = baseName(toNativeDelimiters(frame.getString("file")));
    location.projectFilePath = toNativeDelimiters(frame.getString("file"));
    location.fullFilePath = toNativeDelimiters(frame.getString("fullname"));
    location.line = frame.getInt("line");
    location.func = demangleFunctionName(frame.getString("func"));
    location.address = frame.getUlong("addr");
    location.from = toNativeDelimiters(frame.getString("from"));
    location.level = frame.getInt("level");
    return location;
}

DebugVariableList parseVariableList(MIValue params, string paramName = "variables") {
    if (!params)
        return null;
    DebugVariableList res = new DebugVariableList();
    MIValue list = params[paramName];
    if (list && list.isList) {
        for(int i = 0; i < list.length; i++) {
            if (DebugVariable t = parseVariable(list[i]))
                res.variables ~= t;
        }
    }
    return res;
}

DebugVariable parseVariable(MIValue params) {
    if (!params)
        return null;
    DebugVariable res = new DebugVariable();
    res.name = params.getString("name");
    res.value = params.getString("value");
    res.type = params.getString("type");
    return res;
}

/// a GDB/MI variable object: a `-var-create` result or a child of `-var-list-children` (#637)
struct MIVarObj {
    /// the variable object's name in GDB
    string name;
    /// the child's expression relative to its parent: a field name, an index, `*name` for a pointer target
    string exp;
    int numChild;
    string value;
    string type;
}

/// parses a variable object from a `-var-create` result or a `child={...}` map
MIVarObj parseVarObj(MIValue v) {
    MIVarObj res;
    if (!v)
        return res;
    res.name = v.getString("name");
    res.exp = v.getString("exp");
    res.numChild = v.getInt("numchild");
    res.value = v.getString("value");
    res.type = v.getString("type");
    return res;
}

/// parses the children of a `-var-list-children` result
MIVarObj[] parseVarChildren(MIValue params) {
    MIVarObj[] res;
    MIValue list = params ? params["children"] : null;
    if (!list || !list.isList)
        return res;
    for (int i = 0; i < list.length; i++) {
        MIValue item = list[i];
        if (item && item.isKeyValue)
            item = item.value; // child={...}
        if (item && item.isMap)
            res ~= parseVarObj(item);
    }
    return res;
}

/// the type without spaces and without mago-mi's length suffix (`int[] {length=3}`)
private string withoutSpaces(string type) {
    import std.array : replace;
    import std.string : lastIndexOf;
    ptrdiff_t suffix = type.lastIndexOf(" {length=");
    if (suffix >= 0)
        type = type[0 .. suffix];
    return type.replace(" ", "");
}

/// true if the result of `-list-features` (`features=[...]`) lists the feature
bool hasMIFeature(MIValue params, string feature) {
    if (!params)
        return false;
    MIValue features = params["features"];
    if (!features || !features.isList)
        return false;
    for (int i = 0; i < features.length; i++)
        if (features.getString(i) == feature)
            return true;
    return false;
}

unittest {
    MIValue magoFeatures = parseMI(`features=["frozen - varobjs","pending - breakpoints","thread-info","pseudo-console"]`);
    assert(hasMIFeature(magoFeatures, "pseudo-console"));
    assert(hasMIFeature(magoFeatures, "thread-info"));
    assert(!hasMIFeature(magoFeatures, "pseudo"));
    // an older mago-mi
    assert(!hasMIFeature(parseMI(`features=["frozen - varobjs","pending - breakpoints","thread-info"]`), "pseudo-console"));
    assert(!hasMIFeature(parseMI(`features=[]`), "pseudo-console"));
    assert(!hasMIFeature(parseMI(`msg="unknown command"`), "pseudo-console"));
    assert(!hasMIFeature(null, "pseudo-console"));
}

/**
    true if variable objects report no children for compound values (structs, classes, non-empty arrays): a mago-mi
    from before variable objects with children (#639). Locals with the same name (ids with `#`) have no variable
    objects and are skipped.
*/
bool reportsNoChildren(DebugVariable[] vars) {
    import std.string : indexOf;
    foreach (v; vars) {
        if (v.numChildren != 0 || v.id.indexOf('#') >= 0 || isDStringType(v.type))
            continue;
        string value = v.value;
        // "{}" and "[]" have no children
        if (value.length > 2 && (value[0] == '{' || value[0] == '['))
            return true;
    }
    return false;
}

/// true for D string types (string, wstring, dstring, char arrays): shown as text, not as length and pointer
bool isDStringType(string type) {
    string t = withoutSpaces(type);
    return t == "string" || t == "wstring" || t == "dstring" || t.endsWith("char[]") || t.endsWith("char)[]");
}

/// true if a variable object can get a new value with `-var-assign` (#651): one without children (GDB and mago-mi
/// refuse compound values: structs, arrays, strings as length and pointer), or a pointer (its child is the target)
bool isAssignableVarObj(string type, int numChild) {
    return numChild == 0 || withoutSpaces(type).endsWith("*");
}

/// the names of `-data-list-register-names` (`register-names`), by register number; empty for numbers without a
/// register (#735)
string[] parseRegisterNames(MIValue list) {
    string[] res;
    if (!list)
        return res;
    for (int i = 0; i < list.length; i++)
        res ~= list[i] ? list[i].str : null;
    return res;
}

/// the values of `-data-list-register-values` (`register-values`) with the names by number (#735); numbers without
/// a name are left out
DebugRegister[] parseRegisterValues(MIValue list, const string[] names, const bool[] general) {
    DebugRegister[] res;
    if (!list)
        return res;
    for (int i = 0; i < list.length; i++) {
        MIValue v = list[i];
        if (!v)
            continue;
        int n = v.getInt("number", -1);
        if (n < 0 || n >= names.length || !names[n].length)
            continue;
        res ~= DebugRegister(n, names[n], v.getString("value"), n < general.length && general[n]);
    }
    return res;
}

/**
    The `asm_insns` of a `-data-disassemble` answer (#652): instructions (modes 0 and 2), or `src_and_asm_line`
    groups of a source line and its instructions (modes 1, 4 and 5), in the debugger's order. A group of the same
    line as the group before it (lldb-mi's mode 1 sends one group per instruction) doesn't repeat the source line.
*/
DisassemblyLine[] parseDisassembly(MIValue insns) {
    DisassemblyLine[] res;
    if (!insns)
        return res;
    string lastFile;
    int lastLine;
    void addInstructions(MIValue list) {
        if (!list)
            return;
        for (int i = 0; i < list.length; i++) {
            MIValue v = list[i];
            DisassemblyLine d;
            d.address = v.getUlong("address");
            d.func = demangleFunctionName(v.getString("func-name"));
            d.offset = v.getInt("offset", -1);
            d.instruction = v.getString("inst");
            res ~= d;
        }
    }
    for (int i = 0; i < insns.length; i++) {
        MIValue item = insns[i];
        if (item.isKeyValue && item.key == "src_and_asm_line") {
            MIValue group = item.value;
            string file = group.getString("fullname");
            if (!file.length)
                file = group.getString("file");
            int line = group.getInt("line");
            if (line != lastLine || file != lastFile) {
                DisassemblyLine d;
                d.isSource = true;
                d.file = file;
                d.line = line;
                res ~= d;
                lastFile = file;
                lastLine = line;
            }
            addInstructions(group["line_asm_insn"]);
        } else {
            // an instruction between groups doesn't belong to the source line before it
            lastFile = null;
            lastLine = 0;
            addInstructions(new MIList([item]));
        }
    }
    return res;
}

/// the blocks of a `-data-read-memory-bytes` answer (`memory`), in address order (#653); a block whose contents
/// aren't pairs of hex digits is left out
MemoryBlock[] parseMemoryBlocks(MIValue list) {
    import std.algorithm : sort;
    MemoryBlock[] res;
    if (!list)
        return res;
    for (int i = 0; i < list.length; i++) {
        MIValue v = list[i];
        if (!v)
            continue;
        string contents = v.getString("contents");
        if (!contents.length || contents.length % 2)
            continue;
        auto bytes = new ubyte[contents.length / 2];
        bool valid = true;
        foreach (j, ref b; bytes) {
            uint hi = decodeHexDigit(contents[2 * j]);
            uint lo = decodeHexDigit(contents[2 * j + 1]);
            if (hi > 15 || lo > 15) {
                valid = false;
                break;
            }
            b = cast(ubyte)(hi * 16 + lo);
        }
        if (valid) // `begin` is the block's address; `offset` is relative to the address asked for
            res ~= MemoryBlock(v.getUlong("begin"), bytes);
    }
    res.sort!((a, b) => a.address < b.address);
    return res;
}

/**
    The address in a value of `-data-evaluate-expression` (#653): its first hex number (a pointer, with the string
    or symbol GDB adds after it; the `ptr` of a D array), else the value if it is a decimal number. False if it has
    neither (a struct, a string).
*/
bool parseAddressValue(string value, out ulong address) {
    import std.ascii : isAlphaNum, isHexDigit, isDigit;
    for (size_t i = 0; i + 2 < value.length; i++) {
        if (value[i] != '0' || value[i + 1] != 'x' || !isHexDigit(value[i + 2]) || (i > 0 && (isAlphaNum(value[i - 1])
                || value[i - 1] == '_')))
            continue;
        size_t end = i + 2;
        while (end < value.length && isHexDigit(value[end]))
            end++;
        if (end - (i + 2) > 16 || (end < value.length && (isAlphaNum(value[end]) || value[end] == '_')))
            continue;
        address = decodeNumber(value[i .. end], 0);
        return true;
    }
    if (!value.length || value.length > 19)
        return false;
    foreach (ch; value)
        if (!isDigit(ch))
            return false;
    address = to!ulong(value);
    return true;
}

// GDB and lldb-mi answer the same (#653); a block that isn't hex is dropped
unittest {
    auto v = parseMI(`memory=[{begin="0x00007fffffffdb30",offset="0x0000000000000000",end="0x00007fffffffdb34",`
        ~ `contents="48656c6c"},{begin="0x0000000000001000",offset="0x0",end="0x1001",contents="0F"},`
        ~ `{begin="0x2000",offset="0x0",end="0x2001",contents="zz"},{begin="0x3000",contents="abc"}]`);
    MemoryBlock[] b = parseMemoryBlocks(v["memory"]);
    assert(b.length == 2);
    assert(b[0].address == 0x1000 && b[0].bytes == [0x0f]);
    assert(b[1].address == 0x7fffffffdb30 && b[1].bytes == [0x48, 0x65, 0x6c, 0x6c]);
    assert(parseMemoryBlocks(null).length == 0);

    ulong a;
    assert(parseAddressValue("0x7fffffffdb20", a) && a == 0x7fffffffdb20);
    assert(parseAddressValue(`0x7fffffffdb08 "0\\333"`, a) && a == 0x7fffffffdb08); // GDB: char*
    assert(parseAddressValue("(int *) 0x00007fffffffdb1c", a) && a == 0x7fffffffdb1c);
    assert(parseAddressValue("{length = 3, ptr = 0x7ffff7a42000}", a) && a == 0x7ffff7a42000); // D array
    assert(parseAddressValue("{void (void)} 0x555555556340 <main>", a) && a == 0x555555556340);
    assert(parseAddressValue("287454020", a) && a == 287454020);
    assert(!parseAddressValue(`"hello"`, a) && !parseAddressValue("{x = 1, y = 2}", a));
    assert(!parseAddressValue("-5", a) && !parseAddressValue("", a) && !parseAddressValue("abc0x10", a));
    assert(!parseAddressValue("0x12345678901234567", a)); // more than 64 bits
}

// GDB's mode 4 and lldb-mi's mode 1 give the source line once; plain instructions (mode 0) have no source lines
unittest {
    auto gdb = parseMI(`asm_insns=[src_and_asm_line={line="7",file="source/app.d",fullname="/w/source/app.d",`
        ~ `line_asm_insn=[{address="0x00005555555686a8",func-name="_Dmain",offset="130",inst="movl   $0x5,-0x60(%rbp)"}]},`
        ~ `src_and_asm_line={line="8",file="source/app.d",fullname="/w/source/app.d",line_asm_insn=[`
        ~ `{address="0x00005555555686af",func-name="_Dmain",offset="137",inst="mov    -0x38(%rbp),%rax"},`
        ~ `{address="0x00005555555686b3",func-name="_Dmain",offset="141",inst="mov    -0x40(%rbp),%rdx"}]},`
        ~ `src_and_asm_line={line="9",file="source/app.d",fullname="/w/source/app.d",line_asm_insn=[]}]`);
    DisassemblyLine[] g = parseDisassembly(gdb["asm_insns"]);
    assert(g.length == 6);
    assert(g[0].isSource && g[0].file == "/w/source/app.d" && g[0].line == 7);
    assert(!g[1].isSource && g[1].address == 0x00005555555686a8 && g[1].func == "_Dmain" && g[1].offset == 130
        && g[1].instruction == "movl   $0x5,-0x60(%rbp)");
    assert(g[2].isSource && g[2].line == 8 && g[3].offset == 137 && g[4].address == 0x00005555555686b3);
    assert(g[5].isSource && g[5].line == 9); // a line without code

    auto lldb = parseMI(`asm_insns=[src_and_asm_line={line="7",file="app.d",line_asm_insn=[{address="0x10",`
        ~ `func-name="D main",offset="130",size="7",inst="movl $0x5, -0x60(%rbp)"}],fullname="/w/app.d"},`
        ~ `src_and_asm_line={line="8",file="app.d",line_asm_insn=[{address="0x17",func-name="D main",offset="137",`
        ~ `size="4",inst="a"}],fullname="/w/app.d"},src_and_asm_line={line="8",file="app.d",line_asm_insn=[`
        ~ `{address="0x1b",func-name="D main",offset="141",size="4",inst="b"}],fullname="/w/app.d"}]`);
    DisassemblyLine[] l = parseDisassembly(lldb["asm_insns"]);
    assert(l.length == 5 && l[0].isSource && l[2].isSource && l[2].line == 8 && l[2].file == "/w/app.d");
    assert(!l[3].isSource && !l[4].isSource && l[4].address == 0x1b && l[4].instruction == "b");

    auto plain = parseMI(`asm_insns=[{address="0x7ffff7b59d53",inst="nop"},{address="0x7ffff7b59d54",inst="ret"}]`);
    DisassemblyLine[] p = parseDisassembly(plain["asm_insns"]);
    assert(p.length == 2 && !p[0].isSource && p[0].offset == -1 && p[0].func is null && p[1].instruction == "ret");
    assert(parseDisassembly(null).length == 0);
}

unittest {
    assert(isAssignableVarObj("int", 0) && isAssignableVarObj("double", 0) && isAssignableVarObj("Foo *", 1));
    assert(isAssignableVarObj("char*", 1) && !isAssignableVarObj("Foo", 2) && !isAssignableVarObj("string", 2));
    assert(!isAssignableVarObj("int[]", 2) && !isAssignableVarObj("int[3]", 3));
}

/// true for D dynamic arrays other than strings (`int[]`, `P[]`), which GDB shows as length and pointer
bool isDDynamicArrayType(string type) {
    string t = withoutSpaces(type);
    return t.endsWith("[]") && !isDStringType(type);
}

unittest {
    assert(isDStringType("string") && isDStringType("dstring") && isDStringType("char []"));
    assert(isDStringType("immutable(char)[]") && isDStringType("const(wchar)[]"));
    // mago-mi's types of dynamic arrays end with their length
    assert(isDStringType("string {length=5}") && !isDDynamicArrayType("string {length=5}"));
    assert(isDDynamicArrayType("int[] {length=3}") && !isDStringType("int[] {length=3}"));
    assert(!isDDynamicArrayType("int[4]") && !isDDynamicArrayType("app.Point"));
    // only a trailing length suffix is cut: GDB's anonymous structs keep their braces
    assert(isDDynamicArrayType("struct {...} []") && !isDStringType("struct {...} []"));
    assert(isDDynamicArrayType("struct {...} [] {length=2}"));
}

unittest {
    DebugVariable v(string id, string value, string type, int numChildren) {
        auto res = new DebugVariable();
        res.id = id;
        res.name = id;
        res.value = value;
        res.type = type;
        res.numChildren = numChildren;
        return res;
    }
    // a mago-mi with children support, or GDB
    assert(!reportsNoChildren([v("p", "{x = 1, y = 2}", "P", 2), v("arr", "[1, 2]", "int[] {length=2}", 2)]));
    // values without children
    assert(!reportsNoChildren([v("e", "{}", "E", 0), v("a", "[]", "int[] {length=0}", 0), v("n", "3", "int", 0),
        v("s", "\"hello\"", "string {length=5}", 0), v("s2", "[104, 105]", "char[]", 0), v("x#2", "{x = 1}", "", 0)]));
    // children not known yet
    assert(!reportsNoChildren([v("p", "{x = 1, y = 2}", "P", -1)]));
    // an older mago-mi: compound values without children
    assert(reportsNoChildren([v("n", "3", "int", 0), v("p", "{x = 1, y = 2}", "P", 0)]));
    assert(reportsNoChildren([v("arr", "[10, 20, 30]", "int[]", 0)]));
    assert(!isDStringType("int []") && !isDStringType("char") && !isDStringType("char[4]") && !isDStringType("int[string]"));
    assert(isDDynamicArrayType("int []") && isDDynamicArrayType("t2.P[]") && isDDynamicArrayType("int[][]"));
    assert(!isDDynamicArrayType("string") && !isDDynamicArrayType("char []") && !isDDynamicArrayType("immutable(char)[]"));
    assert(!isDDynamicArrayType("int [4]") && !isDDynamicArrayType("int[string]"));
    // a -var-list-children result
    MIValue params = parseMI(`numchild="2",children=[child={name="var4.topLeft",exp="topLeft",numchild="2",value="{...}",`
        ~ `type="t.P",thread-id="1"},child={name="var4.n",exp="n",numchild="0",value="3",type="int",thread-id="1"}],has_more="0"`);
    MIVarObj[] c = parseVarChildren(params);
    assert(c.length == 2 && c[0] == MIVarObj("var4.topLeft", "topLeft", 2, "{...}", "t.P"));
    assert(c[1] == MIVarObj("var4.n", "n", 0, "3", "int"));
    assert(parseVarObj(parseMI(`name="var1",numchild="0",value="3",type="int",thread-id="1",has_more="0"`))
        == MIVarObj("var1", null, 0, "3", "int"));
    assert(parseVarChildren(parseMI(`numchild="0",has_more="0"`)).length == 0);
    // names with underscores and digits
    MIValue path = parseMI(`path_expr="(c)->vals",has_more="1",x2="3"`);
    assert(path && path.getString("path_expr") == "(c)->vals" && path.getInt("has_more") == 1 && path.getInt("x2") == 3);
}

DebugThreadList parseThreadList(MIValue params) {
    if (!params)
        return null;
    DebugThreadList res = new DebugThreadList();
    res.currentThreadId = params.getUlong("current-thread-id");
    MIValue threads = params["threads"];
    if (threads && threads.isList) {
        for(int i = 0; i < threads.length; i++) {
            if (DebugThread t = parseThread(threads[i]))
                res.threads ~= t;
        }
    }
    return res;
}

DebugThread parseThread(MIValue params) {
    if (!params)
        return null;
    DebugThread res = new DebugThread();
    res.id = params.getUlong("id");
    res.name = params.getString("target-id");
    if (res.name.empty)
        res.name = "Thread%d".format(res.id);
    string stateName = params.getString("state");
    if (stateName == "stopped")
        res.state = DebuggingState.paused;
    else if (stateName == "running")
        res.state = DebuggingState.running;
    else
        res.state = DebuggingState.stopped;
    res.frame = parseFrame(params["frame"]);
    return res;
}

DebugStack parseStack(MIValue params) {
    if (!params)
        return null;
    MIValue stack = params["stack"];
    if (!stack)
        return null;
    DebugStack res = new DebugStack();
    for (int i = 0; i < stack.length; i++) {
        MIValue item = stack[i];
        if (item && item.isKeyValue && item.key.equal("frame")) {
            DebugFrame location = parseFrame(item.value);
            if (location) {
                res.frames ~= location;
            }
        }
    }
    return res;
}

string toNativeDelimiters(string s) {
    version(Windows) {
        char[] buf;
        foreach(ch; s) {
            if (ch == '/')
                buf ~= '\\';
            else
                buf ~= ch;
        }
        return buf.dup;
    } else {
        return s;
    }
}

string parseIdent(ref string s) {
    string res = null;
    int len = 0;
    for(; len < s.length; len++) {
        char ch = s[len];
        // MI variable names: has_more, path_expr (#637)
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '-' || ch == '_' || (len > 0 && ch >= '0' && ch <= '9')))
            break;
    }
    if (len > 0) {
        res = s[0..len];
        s = s[len .. $];
    }
    return res;
}

bool skipComma(ref string s) {
    if (s.length > 0 && s[0] == ',') {
        s = s[1 .. $];
        return true;
    }
    return false;
}

string parseIdentAndSkipComma(ref string s) {
    string res = parseIdent(s);
    skipComma(s);
    return res;
}

ResultClass resultByName(string s) {
    if (s.equal("done")) return ResultClass.done;
    if (s.equal("running")) return ResultClass.running;
    if (s.equal("connected")) return ResultClass.connected;
    if (s.equal("error")) return ResultClass.error;
    if (s.equal("exit")) return ResultClass.exit;
    return ResultClass.other;
}

AsyncClass asyncByName(string s) {
    if (s.equal("stopped")) return AsyncClass.stopped;
    if (s.equal("running")) return AsyncClass.running;
    if (s.equal("library-loaded")) return AsyncClass.library_loaded;
    if (s.equal("library-unloaded")) return AsyncClass.library_unloaded;
    if (s.equal("thread-group-added")) return AsyncClass.thread_group_added;
    if (s.equal("thread-group-started")) return AsyncClass.thread_group_started;
    if (s.equal("thread-group-exited")) return AsyncClass.thread_group_exited;
    if (s.equal("thread-created")) return AsyncClass.thread_created;
    if (s.equal("thread-exited")) return AsyncClass.thread_exited;
    return AsyncClass.other;
}

enum MITokenType {
    /// end of line
    eol,
    /// error
    error,
    /// identifier
    ident,
    /// C string
    str,
    /// = sign
    eq,
    /// , sign
    comma,
    /// { brace
    curlyOpen,
    /// } brace
    curlyClose,
    /// [ brace
    squareOpen,
    /// ] brace
    squareClose,
}

struct MIToken {
    MITokenType type;
    string str;
    this(MITokenType type, string str = null) {
        this.type = type;
        this.str = str;
    }
    string toString() {
        //return type == MITokenType.str ? to!string(type) ~ ":\"" ~ str ~ "\"": to!string(type) ~ ":" ~ str;
        return (type == MITokenType.str) ? "\"" ~ str ~ "\"" : str;
    }
}

MIToken parseMIToken(ref string s) {
    if (s.empty)
        return MIToken(MITokenType.eol);
    char ch = s[0];
    if (ch == ',') {
        s = s[1..$];
        return MIToken(MITokenType.comma, ",");
    }
    if (ch == '=') {
        s = s[1..$];
        return MIToken(MITokenType.eq, "=");
    }
    if (ch == '{') {
        s = s[1..$];
        return MIToken(MITokenType.curlyOpen, "{");
    }
    if (ch == '}') {
        s = s[1..$];
        return MIToken(MITokenType.curlyClose, "}");
    }
    if (ch == '[') {
        s = s[1..$];
        return MIToken(MITokenType.squareOpen, "[");
    }
    if (ch == ']') {
        s = s[1..$];
        return MIToken(MITokenType.squareClose, "]");
    }
    // C string
    if (ch == '\"') {
        string str = parseCString(s);
        if (!str.ptr) {
            return MIToken(MITokenType.error);
        }
        return MIToken(MITokenType.str, str);
    }
    // identifier
    string str = parseIdent(s);
    if (!str.empty)
        return MIToken(MITokenType.ident, str);
    return MIToken(MITokenType.error);
}

/// tokenize GDB MI output into array of tokens
MIToken[] tokenizeMI(string s, out bool error) {
    error = false;
    string src = s;
    MIToken[] res;
    for(;;) {
        MIToken token = parseMIToken(s);
        if (token.type == MITokenType.eol)
            break;
        if (token.type == MITokenType.error) {
            error = true;
            Log.e("Error while tokenizing GDB output ", src, " near ", s);
            break;
        }
        res ~= token;
    }
    return res;
}

string dumpTokens(MIToken[] tokens, int maxTokens = 40, int maxChars = 80) {
    char[] buf;
    for (int i = 0; i < maxTokens && i < tokens.length && buf.length < maxChars; i++) {
        buf ~= tokens[i].toString;
        buf ~= ' ';
    }
    return buf.dup;
}

MIValue parseMIValue(ref MIToken[] tokens) {
    MIToken[] srctokens;
    if (tokens.length == 0)
        throw new Exception("parseMIValue: Unexpected end of line when value is expected");
    MITokenType tokenType = tokens.length > 0 ? tokens[0].type : MITokenType.eol;
    MITokenType nextTokenType = tokens.length > 1 ? tokens[1].type : MITokenType.eol;
    if (tokenType == MITokenType.ident) {
        string ident = tokens[0].str;
        if (nextTokenType == MITokenType.eol || nextTokenType == MITokenType.comma) {
            MIValue res = new MIIdent(ident);
            tokens = tokens[1..$];
            return res;
        } else if (nextTokenType == MITokenType.eq) {
            tokens = tokens[1..$]; // skip ident
            tokens = tokens[1..$]; // skip =
            MIValue value = parseMIValue(tokens);
            //tokens = tokens[1..$]; // skip value
            MIValue res = new MIKeyValue(ident, value);
            return res;
        }
        throw new Exception("parseMIValue: Unexpected token " ~ tokens[0].toString ~ " near " ~ srctokens.dumpTokens);
    } else if (tokenType == MITokenType.str) {
        string str = tokens[0].str;
        tokens = tokens[1..$];
        return new MIString(str);
    } else if (tokenType == MITokenType.curlyOpen) {
        tokens = tokens[1..$];
        MIValue[] list = parseMIList(tokens, MITokenType.curlyClose);
        return new MIMap(list);
    } else if (tokenType == MITokenType.squareOpen) {
        tokens = tokens[1..$];
        MIValue[] list = parseMIList(tokens, MITokenType.squareClose);
        return new MIList(list);
    }
    throw new Exception("parseMIValue: unexpected token " ~ tokens[0].toString ~ " near " ~ srctokens.dumpTokens);
}

private MIValue[] parseMIList(ref MIToken[] tokens, MITokenType closingToken = MITokenType.eol) {
    //Log.v("parseMIList: " ~ tokens.dumpTokens);
    MIValue[] res;
    if (!tokens.length)
        return res;
    for (;;) {
        MITokenType tokenType = tokens.length > 0 ? tokens[0].type : MITokenType.eol;
        if (tokenType == closingToken) {
            if (tokenType != MITokenType.eol)
                tokens = tokens[1..$];
            return res;
        }
        if (tokenType == MITokenType.eol)
            throw new Exception("parseMIList: Unexpected eol in list");
        if (res.length > 0) {
            // comma required
            if (tokenType != MITokenType.comma)
                throw new Exception("parseMIList: comma expected, found " ~ tokens[0].toString ~ " near " ~ tokens.dumpTokens);
            tokens = tokens[1..$];
        }
        MIValue value = parseMIValue(tokens);
        res ~= value;
    }
}

enum MIValueType {
    /// ident
    empty,
    /// ident
    ident,
    /// c-string
    str,
    /// key=value pair
    keyValue,
    /// list []
    list,
    /// map {key=value, ...}
    map,
}

private void dumpLevel(ref char[] buf, int level) {
    for (int i = 0; i < level; i++)
        buf ~= "    ";
}

class MIValue {
    MIValueType type;
    this(MIValueType type) {
        this.type = type;
    }
    @property string str() { return null; }
    @property int length() { return 0; }
    MIValue opIndex(int index) { return null; }
    MIValue opIndex(string key) { return null; }
    @property bool isIdent() { return type == MIValueType.list; }
    @property bool isString() { return type == MIValueType.str; }
    @property bool isKeyValue() { return type == MIValueType.keyValue; }
    @property bool isMap() { return type == MIValueType.map; }
    @property bool isList() { return type == MIValueType.list; }
    @property string key() { return str; }
    @property MIValue value() { return this; }

    string getString(string name) {
        MIValue v = opIndex(name);
        if (!v)
            return null;
        return v.str;
    }

    int getInt(string name, int defValue = 0) {
        MIValue v = opIndex(name);
        if (!v)
            return defValue;
        string s = v.str;
        if (s.empty)
            return defValue;
        return cast(int)decodeNumber(s, defValue);
    }

    ulong getUlong(string name, ulong defValue = 0) {
        MIValue v = opIndex(name);
        if (!v)
            return defValue;
        string s = v.str;
        if (s.empty)
            return defValue;
        return decodeNumber(s, defValue);
    }

    string getString(int index) {
        MIValue v = opIndex(index);
        if (!v)
            return null;
        return v.str;
    }

    void dump(ref char[] buf, int level) {
        //dumpLevel(buf, level);
        buf ~= str;
    }
    override string toString() {
        char[] buf;
        dump(buf, 0);
        return buf.dup;
    }
}

class MIKeyValue : MIValue {
    private string _key;
    private MIValue _value;
    this(string key, MIValue value) {
        super(MIValueType.keyValue);
        _key = key;
        _value = value;
    }
    override @property string key() { return _key; }
    override @property MIValue value() { return _value; }
    override @property string str() { return _key; }
    override void dump(ref char[] buf, int level) {
        //dumpLevel(buf, level);
        buf ~= _key;
        buf ~= " = ";
        if (!value)
            buf ~= "null";
        else
            _value.dump(buf, level + 1);
    }
}

class MIIdent : MIValue {
    private string _ident;
    this(string ident) {
        super(MIValueType.ident);
        _ident = ident;
    }
    override @property string str() { return _ident; }
}

class MIString : MIValue {
    private string _str;
    this(string str) {
        super(MIValueType.str);
        _str = str;
    }
    override @property string str() { return _str; }
    override void dump(ref char[] buf, int level) {
        //dumpLevel(buf, level);
        buf ~= '\"';
        buf ~= str;
        buf ~= '\"';
    }
}

class MIList : MIValue {
    private MIValue[] _items;
    private MIValue[string] _map;
    
    override @property int length() { return cast(int)_items.length; }
    override MIValue opIndex(int index) { 
        if (index < 0 || index >= _items.length)
            return null;
        return _items[index];
    }
    
    override MIValue opIndex(string key) {
        if (key in _map) {
            MIValue res = _map[key];
            return res;
        }
        return null; 
    }
    
    this(MIValue[] items) {
        super(MIValueType.list);
        _items = items;
        // fill map
        foreach(item; _items) {
            if (item.type == MIValueType.keyValue) {
                if (!item.str.empty)
                    _map[item.str] = (cast(MIKeyValue)item).value;
            }
        }
    }
    override void dump(ref char[] buf, int level) {
        buf ~= (type == MIValueType.map) ? "{" : "[";
        if (length) {
            buf ~= "\n";
            for (int i = 0; i < length; i++) {
                dumpLevel(buf, level + 1);
                _items[i].dump(buf, level + 1);
                if (i < length - 1)
                    buf ~= ",";
                buf ~= "\n";
            }
            //buf ~= "\n";
            dumpLevel(buf, level - 1);
        }
        buf ~= (type == MIValueType.map) ? "}" : "]";
    }
}

class MIMap : MIList {
    this(MIValue[] items) {
        super(items);
        type = MIValueType.map;
    }
}

private char nextChar(ref string s) {
    if (s.empty)
        return 0;
    char ch = s[0];
    s = s[1 .. $];
    return ch;
}

string parseCString(ref string s) {
    char[] res;
    // skip opening "
    char ch = nextChar(s);
    if (!ch)
        return null;
    if (ch != '\"')
        return null;
    for (;;) {
        if (s.empty) {
            // unexpected end of string
            return null;
        }
        ch = nextChar(s);
        if (ch == '\"')
            break;
        if (ch == '\\') {
            // escape sequence
            ch = nextChar(s);
            if (ch >= '0' && ch <= '7') {
                // octal
                int number = (ch - '0');
                char ch2 = nextChar(s);
                char ch3 = nextChar(s);
                if (ch2 < '0' || ch2 > '7')
                    return null;
                if (ch3 < '0' || ch3 > '7')
                    return null;
                number = number * 8 + (ch2 - '0');
                number = number * 8 + (ch3 - '0');
                if (number > 255)
                    return null; // invalid octal number
                res ~= cast(char)number;
            } else {
                switch (ch) {
                    case 'n':
                        res ~= '\n';
                        break;
                    case 'r':
                        res ~= '\r';
                        break;
                    case 't':
                        res ~= '\t';
                        break;
                    case 'a':
                        res ~= '\a';
                        break;
                    case 'b':
                        res ~= '\b';
                        break;
                    case 'f':
                        res ~= '\f';
                        break;
                    case 'v':
                        res ~= '\v';
                        break;
                    case 'x': {
                        // 2 digit hex number
                        uint ch2 = decodeHexDigit(nextChar(s));
                        uint ch3 = decodeHexDigit(nextChar(s));
                        if (ch2 > 15 || ch3 > 15)
                            return null;
                        res ~= cast(char)((ch2 << 4) | ch3);
                        break;
                    }
                    default:
                        res ~= ch;
                        break;
                }
            }
        } else {
            res ~= ch;
        }
    }
    if (!res.length)
        return "";
    return res.dup;
}

/// decodes hex digit (0..9, a..f, A..F), returns uint.max if invalid
private uint decodeHexDigit(T)(T ch) {
    if (ch >= '0' && ch <= '9')
        return ch - '0';
    else if (ch >= 'a' && ch <= 'f')
        return ch - 'a' + 10;
    else if (ch >= 'A' && ch <= 'F')
        return ch - 'A' + 10;
    return uint.max;
}

/// decimal or 0x hex number; `defValue` for anything else, such as lldb-mi's `line="-1"` for frames without line
/// information (#722)
private ulong decodeNumber(string s, ulong defValue) {
    if (s.empty)
        return defValue;
    if (s.length > 2 && s.startsWith("0x")) {
        s = s[2..$];
        ulong res = 0;
        foreach(ch; s) {
            uint digit = decodeHexDigit(ch);
            if (digit > 15)
                return defValue;
            res = res * 16 + digit;
        }
        return res;
    } else {
        foreach (ch; s)
            if (ch < '0' || ch > '9')
                return defValue;
        if (s.length > 19) // more digits may not fit a ulong
            return defValue;
        return to!ulong(s);
    }
}

// lldb-mi reports frames without line information with line="-1" (#722); GDB leaves the field out
unittest {
    auto v = parseMI(`frame={level="8",addr="0x00005555555683c5",func="_start",args=[],file="??",fullname="??",`
        ~ `line="-1"}`);
    DebugFrame f = parseFrame(v["frame"]);
    assert(f.line == 0 && f.level == 8 && f.address == 0x00005555555683c5);
    assert(decodeNumber("42", 7) == 42 && decodeNumber("0x1F", 7) == 31 && decodeNumber("-1", 7) == 7);
    assert(decodeNumber("1x", 7) == 7 && decodeNumber("99999999999999999999", 7) == 7);
}
