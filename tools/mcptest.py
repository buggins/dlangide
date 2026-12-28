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
        json.dump({"name": "mcptest", "targetType": "executable", "configurations": [{"name": "one"}, {"name": "two"}],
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

        def call(name, **arguments):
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
    for test in test_refused, test_handshake, test_modern, test_build:
        test(program)
        print(test.__name__, "ok", flush=True)


main()
