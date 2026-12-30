/// The results in the output of `dub test` (the MCP server's `run_tests`, #807)
module dlangide.builders.testresults;

import std.regex : ctRegex, matchFirst;

/// a test that failed: the exception or error that ended it. The other tests of its module didn't run then
struct TestFailure {
    /// "core.exception.AssertError"
    string type;
    /// as printed: relative to the project's folder
    string file;
    /// from 1
    int line;
    string message;
}

/// DUB can't build the test program without running it. With this option, a value that the D runtime doesn't know, the runtime
/// ends the program before its first module constructor and test (#200)
enum string NO_START_OPTION = "--DRT-oncycle=none";

/// the test program that `dub test -- NO_START_OPTION` has built and started, as printed in its `log`: relative to its
/// working directory; null if it wasn't built
string builtTestProgram(string log) {
    import std.string : endsWith, lastIndexOf, lineSplitter, startsWith, stripRight;
    enum string RUNNING = "Running ", END = " " ~ NO_START_OPTION;
    enum string PADDED = "     " ~ RUNNING; // as printed by DUB since 1.31
    foreach (line; log.lineSplitter) {
        line = line.stripRight;
        if (!line.endsWith(END) || line.endsWith(" --" ~ END)) // the latter: the IDE's own line with DUB's parameters
            continue;
        line = line[0 .. $ - END.length];
        // the output of a build command can come before it, without a line end
        ptrdiff_t at = line.lastIndexOf(PADDED);
        if (at >= 0)
            at += PADDED.length;
        else if (line.startsWith(RUNNING)) // the path can have the word, too
            at = RUNNING.length;
        else if ((at = line.lastIndexOf(RUNNING)) >= 0)
            at += RUNNING.length;
        if (at > 0 && at < line.length)
            return line[at .. $];
    }
    return null;
}

/// true if the tests ran although the program was started with NO_START_OPTION, in a `log` with a `builtTestProgram`: it has
/// switched off the options of the D runtime (`rt_cmdline_enabled`). Also if they were ended by the IDE: DUB hasn't printed
/// the program's exit code then
bool testsRan(string log, int exitCode) {
    import std.algorithm : canFind;
    return exitCode == 0 || !log.canFind("Program exited with code ") || parseTestResults(log).passedModules >= 0;
}

/// true for the parameters of DUB that switch off its line with the test program
bool hidesTestProgram(string dubParameter) {
    import std.algorithm : among;
    import std.string : startsWith, stripLeft, toLower;
    return dubParameter.startsWith("-") && dubParameter.stripLeft("-").toLower.among("q", "quiet", "verror", "vquiet") != 0;
}

/// true if DUB itself has read the option after "--" and ended, as old versions for Windows do (seen with 1.29)
bool dubTookOption(string log) {
    import std.algorithm : canFind;
    return !builtTestProgram(log) && log.canFind("DRT invalid cycle handling option");
}

unittest {
    enum string LOG = "Running (in /x): /usr/bin/dub test -- " ~ NO_START_OPTION ~ "\n    Starting Performing \"unittest\" build\n     Linking a-test\r\n";
    assert(builtTestProgram(LOG ~ "     Running my out/a-test " ~ NO_START_OPTION ~ "\r\nError Program exited with code -4\n") == "my out/a-test");
    assert(!builtTestProgram(LOG) && !builtTestProgram(null) && !builtTestProgram("Running " ~ NO_START_OPTION));
    // output of a build command before it, without a line end; "Running" in the path; DUB before 1.31
    assert(builtTestProgram("generating...     Running ../a-test " ~ NO_START_OPTION) == "../a-test");
    assert(builtTestProgram("Running it     Running my Running out/a " ~ NO_START_OPTION) == "my Running out/a");
    assert(builtTestProgram("Running my Running out/a " ~ NO_START_OPTION) == "my Running out/a");
    assert(builtTestProgram("generating...Running ./a " ~ NO_START_OPTION) == "./a");

    enum string STARTED = LOG ~ "     Running a-test " ~ NO_START_OPTION ~ "\n";
    assert(testsRan(STARTED ~ "1 modules passed unittests\n", 0));
    assert(testsRan(STARTED ~ "1/2 modules FAILED unittests\nError Program exited with code 1\n", 2));
    assert(testsRan(STARTED ~ "waiting...\n", -9));
    assert(!testsRan(STARTED ~ "Error Program exited with code -4\n", 2));

    assert(hidesTestProgram("-q") && hidesTestProgram("--quiet") && hidesTestProgram("--vquiet") && hidesTestProgram("--verror"));
    assert(!hidesTestProgram("-v") && !hidesTestProgram("quiet") && !hidesTestProgram("--force") && !hidesTestProgram(""));

    assert(dubTookOption("\nobject.Error#(0): DRT invalid cycle handling option: none\n") && !dubTookOption(LOG));
}

struct TestResults {
    /// the tests were built and started
    bool started;
    TestFailure[] failures;
    /// modules with tests; -1: not printed, e.g. by another test runner, or because the program crashed
    int passedModules = -1;
    int failedModules = -1;
}

/// reads the `log` of `dub test`; the texts of the D runtime since 2.090
TestResults parseTestResults(string log) {
    import std.algorithm : canFind, endsWith;
    import std.conv : ConvException, to;
    import std.string : indexOf, splitLines, startsWith, strip, stripRight;
    // "Running app-test-library", not "Running pre-build commands..."
    static immutable runRegex = ctRegex!(`^\s*Running (?!.*commands\.\.\.)\S`);
    // printed instead of the exception if the path of the file starts with the module's name
    static immutable shortRegex = ctRegex!(`^([^@]+?\.di?)(?:-mixin-(\d+))?(?:-mixin-\d+)*\((\d+)\): \[unittest\] (.*)$`);
    enum string PASSED = " modules passed unittests", FAILED = " modules FAILED unittests";
    enum string STACK = "----------------";
    enum size_t MAX_MESSAGE_LINES = 50;
    TestResults res;
    bool ran; // the test program has started, not only a build command that prints "Running ..."
    string[] lines = log.splitLines;
    foreach (i, l; lines) {
        string line = l.stripRight;
        if (!res.started) {
            res.started = !matchFirst(line, runRegex).empty;
            continue;
        }
        try {
            TestFailure failure;
            if (parseFailure(line, failure)) {
                // the message can have several lines; the stack comes after it
                foreach (k; i + 1 .. lines.length) {
                    TestFailure next;
                    if (k > i + MAX_MESSAGE_LINES || parseFailure(lines[k].stripRight, next))
                        break;
                    if (lines[k].startsWith(STACK)) {
                        foreach (more; lines[i + 1 .. k])
                            failure.message ~= "\n" ~ more.stripRight;
                        break;
                    }
                }
                failure.message = failure.message.strip;
                res.failures ~= failure;
            } else if (line.canFind("): [unittest] ")) {
                if (auto m = matchFirst(line, shortRegex))
                    res.failures ~= TestFailure("core.exception.AssertError", m[1], (m[2].length ? m[2] : m[3]).to!int,
                        m[4].strip);
            } else if (line.endsWith(PASSED)) {
                res.passedModules = numberAtEnd(line[0 .. $ - PASSED.length]).to!int;
                res.failedModules = 0;
                ran = true;
            } else if (line.endsWith(FAILED)) {
                string total = numberAtEnd(line[0 .. $ - FAILED.length]);
                string failed = line[0 .. $ - FAILED.length - total.length];
                if (failed.endsWith("/")) {
                    immutable int count = numberAtEnd(failed[0 .. $ - 1]).to!int;
                    res.passedModules = total.to!int - count;
                    res.failedModules = count;
                    ran = true;
                }
            } else if (line.canFind("Program exited with code ")) { // DUB's, if the tests failed; not for the compiler
                ran = true;
            }
        } catch (ConvException e) {
            continue; // swallowed: no number, or too large for an int: it is the output of a test
        }
    }
    if (!ran) {
        res.started = false;
        res.failures = null;
    }
    return res;
}

/// the digits at the end of `s`
private string numberAtEnd(string s) {
    size_t start = s.length;
    while (start > 0 && s[start - 1] >= '0' && s[start - 1] <= '9')
        start--;
    return s[start .. $];
}

/// reads "type@file(line): message"; there can be output of the test before it that didn't end its line
private bool parseFailure(string line, out TestFailure failure) {
    import std.algorithm : canFind;
    import std.ascii : isAlphaNum;
    import std.conv : to;
    import std.string : indexOf, lastIndexOf;
    // in a string mixin ("a.d-mixin-12(14)") the line is the one of the outermost `mixin`, as in the file
    static immutable placeRegex = ctRegex!(`^([^@]+?\.di?)(?:-mixin-(\d+))?(?:-mixin-\d+)*\((\d+)\)(?:: (.*))?$`);
    for (ptrdiff_t at = line.indexOf('@'); at >= 0; at = line.indexOf('@', at + 1)) {
        size_t start = at;
        while (start > 0 && (isAlphaNum(line[start - 1]) || "_.!()".canFind(line[start - 1])))
            start--;
        string type = line[start .. at];
        type = type[type.lastIndexOf("..") + 1 .. $]; // "parsing...a.E"
        while (type.length && ".!()".canFind(type[0]))
            type = type[1 .. $];
        if (!type.canFind('.')) // it has the name of its module
            continue;
        if (auto m = matchFirst(line[at + 1 .. $], placeRegex)) {
            failure = TestFailure(type, m[1], (m[2].length ? m[2] : m[3]).to!int, m[4]);
            return true;
        }
    }
    return false;
}

unittest {
    TestResults r = parseTestResults(q"END
    Building ut ~master: building configuration [ut-test-library]
Running pre-build commands...
x.Error@no.d(1): not a test
     Running ut-test-library 
object.Exception@source/b.d(2): boom
second line

last line
----------------
source/b.d:2 void b.__unittest_L2_C1() [0x622a4f578983]
core.exception.AssertError@source\a.d(6)
----------------
??:? _d_unittest_msg [0x622a4f578c2c]
me@example.com wrote f(1): x
2/3 modules FAILED unittests
Error Program exited with code 1
END");
    assert(r.started && r.passedModules == 1 && r.failedModules == 2 && r.failures.length == 2);
    assert(r.failures[0] == TestFailure("object.Exception", "source/b.d", 2, "boom\nsecond line\n\nlast line"));
    assert(r.failures[1] == TestFailure("core.exception.AssertError", `source\a.d`, 6, ""));

    r = parseTestResults("Running ut-test-library \r\n3 modules passed unittests\r\n");
    assert(r.started && r.passedModules == 3 && r.failedModules == 0 && !r.failures.length);
    r = parseTestResults("source/a.d(3,4): Error: undefined identifier `x`\nldc2 failed with exit code 1.\n");
    assert(!r.started && r.passedModules == -1);
    enum string END = "Program exited with code 1\n";
    r = parseTestResults("Running t\na.E@b.d-mixin-12-mixin-14(3): x\n" ~ END);
    assert(r.failures == [TestFailure("a.E", "b.d", 12, "x")]);
    r = parseTestResults("Running t \na.E@b.d(99999999999): x\na.E@b.d(1): one\na.E@b.d(2): two\n" ~ END);
    assert(r.failures.length == 2 && r.failures[0].message == "one" && r.failures[1].message == "two");

    // output without a line end before the texts; the module in the root folder; not an address
    r = parseTestResults("Running t \nparsing €a.E@b.d(1): one\nparsing...a.T!(int).E@b.d(2)\nfoo.d(3): [unittest] bad\n"
        ~ "me@b.d(4): x\nstep 3 of 4: 3/5 modules FAILED unittests\n");
    assert(r.failures == [TestFailure("a.E", "b.d", 1, "one"), TestFailure("a.T!(int).E", "b.d", 2, ""),
        TestFailure("core.exception.AssertError", "foo.d", 3, "bad")]);
    assert(r.failedModules == 3 && r.passedModules == 2);

    // a build command that prints "Running", and the build fails
    r = parseTestResults("Running codegen\na.E@b.d(1): x\nsource/a.d(2,9): Error: bad\nError ldc2 failed with exit code 1.\n");
    assert(!r.started && !r.failures.length);
}
