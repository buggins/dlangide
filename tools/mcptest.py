#!/usr/bin/env python3
"""Tests the MCP server of DlangIDE from outside: starts the program as an agent does and checks that every line it
writes to stdout is a protocol message.

usage: mcptest.py <dlangide program>

DlangIDE opens its window: on Linux without a display, run it with xvfb-run."""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time

TIMEOUT = 60
MODERN = "2026-07-28"


class Server:
    def __init__(self, program, *args):
        # a home directory of its own: settings and recent files of the user aren't touched
        self.home = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        env = dict(os.environ, HOME=self.home.name, APPDATA=self.home.name, LOCALAPPDATA=self.home.name)
        self.log = tempfile.TemporaryFile()
        self.process = subprocess.Popen([program, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=self.log, env=env, cwd=self.home.name)
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.last_id = 0
        self.progress = []

    def _read(self):
        for line in self.process.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, message):
        self.process.stdin.write(json.dumps(message).encode() + b"\n")
        self.process.stdin.flush()

    def request(self, method, params=None):
        self.start(method, params)
        return self.answer()

    def start(self, method, params=None):
        self.last_id += 1
        self.send({"jsonrpc": "2.0", "id": self.last_id, "method": method, "params": params or {}})

    def answer(self):
        while True:
            line = self.lines.get(timeout=TIMEOUT)
            assert line is not None, "the server ended: " + self.how_it_ended()
            answer = json.loads(line)  # fails for anything that isn't a message
            if "method" not in answer:
                break
            assert answer["method"] == "notifications/progress" and "id" not in answer, answer
            self.progress.append(answer["params"])
        assert answer["jsonrpc"] == "2.0" and answer["id"] == self.last_id, answer
        return answer

    def how_it_ended(self):
        code = self.process.wait(timeout=TIMEOUT)
        self.log.seek(0)
        log = self.log.read().decode(errors="replace")
        ui_log = os.path.join(self.home.name, "ui.log")  # debug builds on Windows
        if os.path.exists(ui_log):
            with open(ui_log, errors="replace") as f:
                log += f.read()
        return "exit code %d (0x%X)\n%s" % (code, code & 0xFFFFFFFF, log[-6000:])

    def modern_request(self, method, **params):
        params["_meta"] = {"io.modelcontextprotocol/protocolVersion": MODERN,
                           "io.modelcontextprotocol/clientCapabilities": {}}
        return self.request(method, params)

    def close(self):
        """the agent goes away: the IDE has to end by itself, without another word"""
        self.process.stdin.close()
        code = self.process.wait(timeout=TIMEOUT)
        rest = self.lines.get(timeout=TIMEOUT)
        assert rest is None, rest
        assert code == 0, code
        self.log.seek(0)
        log = self.log.read().decode(errors="replace")
        for text in "Resource leak", "instance count", "destroyed by the GC":
            assert text not in log, text


def make_project(directory):
    os.mkdir(os.path.join(directory, "source"))
    with open(os.path.join(directory, "source", "app.d"), "w") as f:
        f.write("void main() {}\n")
    os.mkdir(os.path.join(directory, "subsource"))
    with open(os.path.join(directory, "subsource", "sub.d"), "w") as f:
        f.write("module sub;\n")
    project = os.path.join(directory, "dub.json")
    with open(project, "w") as f:
        json.dump({"name": "mcptest", "targetType": "executable", "mainSourceFile": "source/app.d",
                   "configurations": [{"name": "one"}, {"name": "two"}],
                   "dependencies": {"mcplib": {"path": "lib"}},
                   "subPackages": [{"name": "sub", "targetType": "library", "sourcePaths": ["subsource"],
                                    "importPaths": ["subsource"], "configurations": [{"name": "c"}]}]}, f)
    os.makedirs(os.path.join(directory, "lib", "source"))
    with open(os.path.join(directory, "lib", "dub.json"), "w") as f:
        json.dump({"name": "mcplib"}, f)
    with open(os.path.join(directory, "dub.selections.json"), "w") as f:
        json.dump({"fileVersion": 1, "versions": {"mcplib": {"path": "lib"}}}, f)
    with open(os.path.join(directory, "test.dlangidews"), "w") as f:
        json.dump({"name": "test", "projects": {"mcptest": "dub.json"}}, f)
    return project


def test_handshake(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        project = make_project(directory)
        server = Server(program, "--mcp", directory)
        result = server.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                               "clientInfo": {"name": "mcptest", "version": "1"}})["result"]
        assert result["protocolVersion"] == "2025-11-25" and result["serverInfo"]["name"] == "DlangIDE", result
        server.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        tools = server.request("tools/list")["result"]["tools"]
        assert "workspace_info" in [tool["name"] for tool in tools], tools
        result = server.request("tools/call", {"name": "workspace_info"})["result"]
        assert not result["isError"], result
        info = result["structuredContent"]
        assert json.loads(result["content"][0]["text"]) == info
        assert os.path.samefile(info["workspace"], os.path.join(directory, "test.dlangidews")), info
        assert info["startupProject"] == "mcptest", info
        [subpackage] = [p for p in info["projects"] if p["subpackage"]]
        assert subpackage["name"] == "mcptest:sub" and os.path.samefile(subpackage["file"], project), info
        [found] = [p for p in info["projects"] if not p["subpackage"]]
        assert os.path.samefile(found["file"], project), info
        assert found["configurations"] == ["one", "two"] and found["configuration"] == "one", info
        assert os.path.samefile(found["sourcePaths"][0], os.path.join(directory, "source")), info
        [library] = found["dependencies"]
        assert library["name"] == "mcplib" and library["direct"], info
        assert os.path.samefile(library["sourcePaths"][0], os.path.join(directory, "lib", "source")), info
        server.close()


def initialize(server):
    server.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                  "clientInfo": {"name": "mcptest", "version": "1"}})


def test_build(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        source = os.path.join(directory, "source", "app.d")

        def write(text):
            with open(source, "w") as f:
                f.write(text)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments,
                                                 "_meta": {"progressToken": "p"}})["result"]

        write("void main() {\n    int x = missing;\n}\n")
        server = Server(program, "--mcp", directory)
        initialize(server)
        assert call("get_errors")["structuredContent"] == {"building": False}
        result = call("build")
        assert not result["isError"], result
        built = result["structuredContent"]
        assert not built["success"] and built["errors"] == 1 and built["project"] == "mcptest", built
        message = built["messages"][0]
        assert message["kind"] == "error" and message["line"] == 2 and "missing" in message["message"], built
        assert os.path.samefile(message["file"], source), built
        assert server.progress and server.progress[0]["progressToken"] == "p", server.progress
        last = call("get_errors")["structuredContent"]
        assert not last["building"] and not last["success"] and last["messages"] == built["messages"], last

        # an error of the linker has no place in a file
        write("extern (C) void missingFunction();\nvoid main() {\n    missingFunction();\n}\n")
        built = call("build", project="mcptest")["structuredContent"]
        assert not built["success"] and built["messages"] == [] and "missingFunction" in built["log"], built

        write("void main() {\n}\n")
        built = call("build", rebuild=True)["structuredContent"]
        assert built["success"] and built["messages"] == [] and "log" not in built, built
        assert call("get_errors")["structuredContent"]["success"]

        result = call("build", project="nothing")
        assert result["isError"] and "mcptest" in result["content"][0]["text"], result
        assert call("build", project=1)["isError"]

        # the subpackage, not the main package in the same folder
        with open(os.path.join(directory, "subsource", "sub.d"), "w") as f:
            f.write("module sub;\nint x = wrong;\n")
        built = call("build", project="mcptest:sub")["structuredContent"]
        assert not built["success"] and built["errors"] == 1 and "wrong" in built["messages"][0]["message"], built

        # a cancelled call isn't answered; the next one works
        server.start("tools/call", {"name": "build", "arguments": {"rebuild": True}})
        server.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": server.last_id}})
        assert call("build")["structuredContent"]["success"]

        # cancelled while the compiler runs, which goes on for a while: the server answers all the same
        write("int f() {\n    int s;\n    foreach (i; 0 .. 20_000_000)\n        s += i % 7;\n    return s;\n}\n"
              "enum x = f();\nvoid main() {\n}\n")
        server.start("tools/call", {"name": "build", "arguments": {}})
        time.sleep(2)
        server.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": server.last_id}})
        time.sleep(0.5)
        start = time.monotonic()
        server.request("ping")
        assert time.monotonic() - start < 2, "the server is blocked"
        server.close()


def test_run_tests(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        source = os.path.join(directory, "source", "tested.d")

        def run(text, **arguments):
            with open(source, "w") as f:
                f.write("module tested;\n" + text)
            return server.request("tools/call", {"name": "run_tests", "arguments": arguments})["result"]

        server = Server(program, "--mcp", directory)
        initialize(server)
        result = run("unittest {\n    assert(1 + 1 == 2);\n}\n")["structuredContent"]
        assert result["success"] and result["started"] and result["failures"] == [], result
        result = run('unittest {\n    assert(1 + 1 == 3, "wrong sum");\n}\n')["structuredContent"]
        assert not result["success"] and result["started"] and len(result["failures"]) == 1, result
        failure = result["failures"][0]
        assert os.path.samefile(failure["file"], source) and failure["line"] == 3, result
        assert failure["message"] == "wrong sum" and failure["type"].endswith("AssertError"), result
        result = run("unittest {\n    missing();\n}\n")["structuredContent"]
        assert not result["started"] and result["errors"] == 1 and result["messages"][0]["line"] == 3, result

        # a test that hangs is stopped, and doesn't block the next run
        beat = os.path.join(directory, "beat")
        hang = ("unittest {\n    import core.thread, std.file;\n    for (;;) {\n        append(`" + beat + "`, `x`);\n"
                "        Thread.sleep(50.msecs);\n    }\n}\n")
        result = run(hang, timeout=10)
        assert result["isError"] and "10 seconds" in result["content"][0]["text"], result
        size = os.path.getsize(beat)
        time.sleep(1)
        assert os.path.getsize(beat) == size, "the test still runs"
        assert run("unittest {}\n")["structuredContent"]["success"]
        assert run("", timeout=0)["isError"]

        # nor is it kept by a process that a test leaves running, or by endless output
        start = time.monotonic()
        child = "ping -n 60 127.0.0.1" if os.name == "nt" else "sleep 60"
        assert run('unittest {\n    import std.process;\n    spawnShell("' + child + '");\n}\n')["structuredContent"]["success"]
        assert time.monotonic() - start < 40, "waited for the child process"
        for function in "writeln", "write":
            result = run("unittest {\n    import std.stdio;\n    for (;;) " + function + '("waiting");\n}\n')
            assert result["isError"] and "printed more than" in result["content"][0]["text"], result

        # and when the client goes
        os.remove(beat)
        with open(source, "w") as f:
            f.write("module tested;\n" + hang)
        server.start("tools/call", {"name": "run_tests", "arguments": {}})
        end = time.monotonic() + TIMEOUT
        while not os.path.exists(beat) and time.monotonic() < end:
            time.sleep(0.1)
        server.close()
        size = os.path.getsize(beat)
        time.sleep(1)
        assert os.path.getsize(beat) == size, "the test still runs"


def test_symbols(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        source = os.path.join(directory, "source", "app.d")
        library = os.path.join(directory, "lib", "source", "mcplib.d")
        with open(library, "w") as f:
            f.write("module mcplib;\n\n/// Doubles a number.\nint twice(int n) {\n    return n * 2;\n}\n\n"
                    "/// A thing.\nclass LibraryThing {\n    int size;\n}\n")
        with open(source, "w") as f:
            f.write("import mcplib;\n\nvoid main() {\n    int a = twice(1);\n    int b = twice(a);\n}\n")
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments,
                                                 "_meta": {"progressToken": "p"}})["result"]

        def good(name, /, **arguments):
            result = call(name, **arguments)
            assert not result["isError"], result
            return result["structuredContent"]

        place = good("find_definition", file=source, line=4, name="twice")
        assert os.path.samefile(place["file"], library) and (place["line"], place["column"]) == (4, 5), place
        assert place["text"] == "int twice(int n) {", place
        doc = good("get_documentation", file=source, line=5, name="mcplib.twice")
        assert doc["documentation"] == ["Doubles a number."] and doc["line"] == 4, doc
        uses = good("find_references", file=library, line=4, name="twice")
        found = sorted((os.path.basename(r["file"]), r["line"], r["declaration"]) for r in uses["references"])
        assert found == [("app.d", 4, False), ("app.d", 5, False), ("mcplib.d", 4, True)], uses
        assert uses["count"] == 3 and uses["references"][0]["resolved"] and uses["skippedFiles"] == [], uses
        types = good("find_type", name="LibraryTh")
        assert types["types"][0]["name"] == "LibraryThing" and types["types"][0]["container"] == "mcplib", types
        outline = good("file_outline", file=os.path.join("lib", "source", "mcplib.d"))  # relative to the workspace
        assert [d["name"] for d in outline["declarations"]] == ["twice", "LibraryThing", "size"], outline
        assert outline["declarations"][2]["container"] == "LibraryThing", outline

        # changed on disk, as an agent does
        with open(library, "w") as f:
            f.write("module mcplib;\n\n\n\n\nint twice(int n) { return n; }\n")
        os.utime(library, (time.time() + 5, time.time() + 5))
        assert good("find_definition", file=source, line=4, name="twice")["line"] == 6

        # a file DCD knows only through another one, and a new file in the library
        for name, text in (("inner", "module inner;\n\n\n\nstruct Inner {\n    int size;\n}\n"),
                           ("outer", "module outer;\nimport inner;\nstruct Outer {\n    Inner field;\n}\n"
                                     "struct Other {\n    int size;\n}\n")):
            with open(os.path.join(directory, "lib", "source", name + ".d"), "w") as f:
                f.write(text)
        with open(source, "w") as f:
            f.write("import outer;\nvoid main() {\n    Outer o;\n    Other p;\n    o.field.size = p.size;\n}\n")
        assert good("find_definition", file=source, line=5, name="field.size")["line"] == 6
        assert good("find_definition", file=source, line=5, name="p.size")["line"] == 7
        result = call("find_definition", file=source, line=5, name="size")
        assert result["isError"] and "o.field.size" in result["content"][0]["text"], result
        inner = os.path.join(directory, "lib", "source", "inner.d")
        with open(inner, "w") as f:
            f.write("module inner; struct Inner { int size; }\n")
        os.utime(inner, (time.time() + 9, time.time() + 9))
        place = good("find_definition", file=source, line=5, name="field.size")
        assert (place["line"], place["column"]) == (1, 34), place
        uses = good("find_references", file=inner, line=1, name="size")
        assert sorted(os.path.basename(r["file"]) for r in uses["references"]) == ["app.d", "inner.d"], uses

        if os.name != "nt":  # links need a permission there
            link = directory + "-link"
            os.symlink(directory, link)
            try:
                outline = good("file_outline", file=os.path.join(link, "source", "app.d"))
                assert outline["declarations"][0]["name"] == "main", outline
            finally:
                os.remove(link)
            os.symlink(os.path.abspath(__file__), os.path.join(directory, "source", "link.d"))
            assert call("file_outline", file=os.path.join(directory, "source", "link.d"))["isError"]
            os.remove(os.path.join(directory, "source", "link.d"))
            with tempfile.TemporaryDirectory() as other:
                with open(os.path.join(other, "far.d"), "w") as f:
                    f.write("int size;\nstruct FarAway {}\n")
                os.symlink(os.path.join(other, "far.d"), os.path.join(directory, "source", "link.d"))
                uses = good("find_references", file=inner, line=1, name="size")
                assert not any(r["file"].endswith("link.d") for r in uses["references"]), uses
                os.remove(os.path.join(directory, "source", "link.d"))

        result = call("find_definition", file=source, line=2, name="size")
        assert result["isError"] and "with it: 5" in result["content"][0]["text"], result
        with tempfile.TemporaryDirectory() as other:
            outside = os.path.join(other, "secret.d")
            with open(outside, "w") as f:
                f.write("int secret;\n")
            for tool in ("file_outline", "find_definition"):
                assert call(tool, file=outside, line=1, name="secret")["isError"]
        assert call("find_definition", file=source, line=0, name="twice")["isError"]
        assert call("find_type")["isError"]
        server.close()


def test_modern(program):
    server = Server(program, "--mcp=stdio")
    result = server.modern_request("server/discover")["result"]
    assert MODERN in result["supportedVersions"], result
    result = server.modern_request("tools/call", name="workspace_info", arguments={})["result"]
    assert result["structuredContent"] == {"projects": []} and result["resultType"] == "complete", result
    assert "error" in server.modern_request("nonsense")
    server.close()


def test_refused(program):
    result = subprocess.run([program, "--mcp=http"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=TIMEOUT)
    assert result.returncode == 2 and result.stdout == b"" and b"--mcp=http" in result.stderr, result


def main():
    program = os.path.abspath(sys.argv[1])
    for test in test_refused, test_handshake, test_modern, test_build, test_symbols, test_run_tests:
        test(program)
        print(test.__name__, "ok", flush=True)


main()
