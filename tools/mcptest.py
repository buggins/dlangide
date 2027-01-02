#!/usr/bin/env python3
"""Tests the MCP server of DlangIDE from outside: starts the program as an agent does and checks that every line it
writes to stdout is a protocol message.

usage: mcptest.py <dlangide program>

DlangIDE opens its window: on Linux without a display, run it with xvfb-run."""

import atexit
import glob
import http.client
import io
import json
import os
import queue
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

TIMEOUT = 60
MODERN = "2026-07-28"


class Server:
    def __init__(self, program, *args, home=None):
        """`program`: also a list, or on Windows a command line, with all arguments"""
        # a home directory of its own: settings and recent files of the user aren't touched
        self.home = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        home = home or self.home.name
        env = dict(os.environ, HOME=home, APPDATA=home, LOCALAPPDATA=home)
        self.log = tempfile.TemporaryFile()
        self.log_files = [os.path.join(self.home.name, "ui.log")]  # debug builds on Windows
        self.log_files += [a[len("--log-file="):] for a in args if a.startswith("--log-file=")]
        self.start_program([program, *args] if args else program, env)
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.last_id = 0
        self.progress = []
        self.tools_changed = 0

    def start_program(self, command, env):
        # GitHub's shell turns off error reports for the programs it starts: then Windows writes no crash dump (#871)
        flags = subprocess.CREATE_DEFAULT_ERROR_MODE if os.name == "nt" and "CI" in os.environ else 0
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=self.log, env=env, cwd=self.home.name, creationflags=flags)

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
            assert "id" not in answer, answer
            if answer["method"] == "notifications/tools/list_changed":
                self.tools_changed += 1
                continue
            assert answer["method"] == "notifications/progress", answer
            self.progress.append(answer["params"])
        assert answer["jsonrpc"] == "2.0" and answer["id"] == self.last_id, answer
        return answer

    def how_it_ended(self):
        code = self.process.wait(timeout=TIMEOUT)
        self.log.seek(0)
        log = self.log.read().decode(errors="replace")
        for file in self.log_files:
            if os.path.exists(file):
                with open(file, errors="replace") as f:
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
        assert code == 0, self.how_it_ended()
        rest = self.lines.get(timeout=TIMEOUT)
        assert rest is None, rest
        self.log.seek(0)
        log = self.log.read().decode(errors="replace")
        for text in "Resource leak", "instance count", "destroyed by the GC":
            assert text not in log, text


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class HttpServer(Server):
    """the same over HTTP: an IDE of the user, which doesn't end when the agent goes away"""

    def __init__(self, program, *args, home=None, port=None):
        """`port`: the one in the settings; None: it is on the command line, after "--mcp" or "--mcp=<IP address>" """
        self.port = port or free_port()
        if "--mcp=0.0.0.0" in args:
            args = [a + ":%d" % self.port if a == "--mcp=0.0.0.0" else a for a in args]
        self.session = None
        self.token = None
        super().__init__(program, *["--mcp=localhost:%d" % self.port if a in ("--mcp", "--mcp=stdio") else a for a in args], home=home)
        atexit.register(self.process.kill)  # after a failed test it would stay
        self.process.stdin.close()
        self.token_file = file = os.path.join(home or self.home.name, ".dlangide", "mcp-token")
        end = time.time() + TIMEOUT
        while True:
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=5).close()
                break
            except OSError:
                assert self.process.poll() is None, self.how_it_ended()
                assert time.time() < end, "nothing listens at the port"
                time.sleep(0.1)
        if os.name != "nt":
            assert os.stat(file).st_mode & 0o77 == 0, oct(os.stat(file).st_mode)
        with open(file) as f:
            self.token = f.read()
        assert len(self.token) == 64, len(self.token)

    def headers(self, message):
        headers = {"Accept": "application/json, text/event-stream", "Content-Type": "application/json",
                   "Authorization": "Bearer " + self.token}
        params = message.get("params", {})
        version = params.get("_meta", {}).get("io.modelcontextprotocol/protocolVersion")
        if version:
            headers.update({"MCP-Protocol-Version": version, "Mcp-Method": message["method"]})
            if message["method"] == "tools/call":
                headers["Mcp-Name"] = params["name"]
        elif self.session and message["method"] != "initialize":
            headers.update({"MCP-Protocol-Version": "2025-11-25", "Mcp-Session-Id": self.session})
        return headers

    def http(self, method="POST", body="", headers=None, path="/mcp", host="127.0.0.1"):
        """an open connection and its response"""
        connection = http.client.HTTPConnection(host, self.port, timeout=TIMEOUT)
        connection.request(method, path, body, headers or {})
        return connection, connection.getresponse()

    def send(self, message):
        if "id" not in message:
            connection, response = self.http(body=json.dumps(message), headers=self.headers(message))
            assert response.status == 202 and response.read() == b"", response.status
            connection.close()
            return
        thread = threading.Thread(target=self.exchange, args=(message, self.headers(message)), daemon=True)
        thread.start()
        if message["method"] == "tools/call":
            time.sleep(0.1)  # the next message has to arrive after this one

    def exchange(self, message, headers):
        try:
            connection, response = self.http(body=json.dumps(message), headers=headers)
            if message["method"] == "initialize":
                self.session = response.headers["Mcp-Session-Id"]
            if response.headers["Content-Type"] == "text/event-stream":
                for line in response:
                    if line.startswith(b"data: "):
                        self.lines.put(line[len(b"data: "):])
                    else:
                        assert line in (b"\n", b":\n"), line
            else:
                assert response.headers["Content-Type"] == "application/json", response.headers
                self.lines.put(response.read())
            connection.close()
        except Exception as e:
            self.lines.put(json.dumps({"failed": repr(e)}).encode())

    def close_window(self):
        if os.name != "nt":
            self.process.send_signal(signal.SIGTERM)
            return
        import ctypes
        from ctypes import wintypes
        user32 = ctypes.WinDLL("user32")

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def found(window, _):
            pid = wintypes.DWORD()
            user32.GetWindowThreadProcessId(wintypes.HWND(window), ctypes.byref(pid))
            if pid.value == self.process.pid and user32.IsWindowVisible(wintypes.HWND(window)):
                user32.PostMessageW(wintypes.HWND(window), 0x10, 0, 0)  # WM_CLOSE
            return True

        user32.EnumWindows(found, 0)

    def close(self):
        time.sleep(0.5)
        assert self.process.poll() is None, "it closed with the agent: " + self.how_it_ended()
        self.close_window()
        code = self.process.wait(timeout=TIMEOUT)
        assert code == 0, self.how_it_ended()
        self.log.seek(0)
        log = self.log.read().decode(errors="replace")
        for file in self.log_files:
            if os.path.exists(file):
                with open(file, errors="replace") as f:
                    log += f.read()
        for text in "Resource leak", "instance count", "destroyed by the GC", self.token:
            assert text not in log, "a token in the log" if text == self.token else text


class ConsoleServer(HttpServer):
    """the console version, in a terminal of its own"""

    def start_program(self, command, env):
        self.screen = b""
        self.terminal = None
        if os.name == "nt":  # a console without a window. Nothing is redirected: the IDE needs the console's own handles
            self.process = subprocess.Popen(command, env=env, cwd=self.home.name, creationflags=subprocess.CREATE_NO_WINDOW)
            self.process.stdin = io.BytesIO()  # for close() of the other servers
            return
        import fcntl
        import pty
        import struct
        import termios
        self.terminal, other = pty.openpty()
        fcntl.ioctl(other, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 160, 0, 0))
        self.process = subprocess.Popen(command, env=dict(env, TERM="xterm"), cwd=self.home.name, start_new_session=True,
                                        stdin=other, stdout=other, stderr=self.log)
        self.process.stdin = open(os.dup(other), "wb")  # for close() of the other servers
        os.close(other)
        self.log_files.append(os.path.join(self.home.name, "ui.log"))

    def _read(self):
        """what the IDE draws"""
        try:
            while self.terminal:
                self.screen += os.read(self.terminal, 65536)
        except OSError:  # the terminal is closed
            pass

    def close_window(self):
        if self.terminal:
            os.write(self.terminal, b"\x1bx")  # Alt+X
        else:
            self.process.kill()

    def close(self):
        if self.terminal:
            super().close()
            assert self.token.encode() not in self.screen, "the token on the screen"
        else:  # there is no window for a message, and no keyboard
            self.close_window()
            self.process.wait(timeout=TIMEOUT)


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
                   "configurations": [{"name": "one"}, {"name": "two", "versions": ["Two"]}],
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


def test_build_options(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        # not in app.d, which `dub test` leaves out
        with open(os.path.join(directory, "source", "used.d"), "w") as f:
            f.write('module used;\nversion (Two) enum c = "two"; else enum c = "one";\n'
                    'debug enum t = "debug"; else enum t = "release";\n'
                    'static assert(0, "used " ~ __VENDOR__ ~ "|" ~ c ~ "|" ~ t);\n')
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments})["result"]

        def used(tool="build", **arguments):
            result = call(tool, **arguments)
            assert not result["isError"], result
            messages = [m["message"] for m in result["structuredContent"]["messages"] if "used " in m["message"]]
            assert messages, result
            return messages[0].split("used ")[1].strip(' "`').split("|")

        def selected():
            info = call("workspace_info")["structuredContent"]
            project = [p for p in info["projects"] if p["name"] == "mcptest"][0]
            return project["compiler"], project["configuration"], info["buildType"]

        listed = call("list_compilers")["structuredContent"]
        assert listed["selected"] == "default", listed
        found = [c for c in listed["compilers"] if c["found"]]
        missing = [c["name"] for c in listed["compilers"] if not c["found"]]
        assert found and all(c["version"] and os.path.exists(c["path"]) for c in found), listed
        assert "release-debug" in call("workspace_info")["structuredContent"]["buildTypes"]
        vendor = {"dmd": "Digital Mars D", "ldc": "LDC", "ldmd": "LDC", "gdc": "GNU D"}

        # for one build each; the selection stays
        for compiler in found:
            name = compiler["name"]
            assert used(compiler=name, configuration="two", buildType="release") == [vendor[name], "two", "release"], name
        assert used("run_tests", compiler=found[-1]["name"])[0] == vendor[found[-1]["name"]]
        assert used()[1:] == ["one", "debug"] and selected() == ("default", "one", "debug"), selected()

        # what is wrong is refused with what is possible, and nothing is changed
        for tool in "build", "set_build_options":
            for wrong, listing in (({"compiler": "tcc"}, found[0]["name"]), ({"configuration": "three"}, "one, two"),
                                   ({"buildType": "fast"}, "release-debug"), ({"buildType": ""}, ""), ({"compiler": 1}, "")):
                result = call(tool, **{"buildType": "release", **wrong})
                assert result["isError"] and listing in result["content"][0]["text"], result
            for name in missing:
                assert "wasn't found" in call(tool, compiler=name)["content"][0]["text"], name
        assert selected() == ("default", "one", "debug"), selected()

        # the IDE's selection; what is left out stays
        name = found[0]["name"]
        result = call("set_build_options", compiler=name, buildType="release")["structuredContent"]
        assert result == {"project": "mcptest", "compiler": name, "configuration": "one", "buildType": "release"}, result
        call("set_build_options", configuration="two")
        assert selected() == (name, "two", "release") and used() == [vendor[name], "two", "release"], selected()
        assert call("list_compilers")["structuredContent"]["selected"] == name

        # `dub test` can't choose these
        for option in {"configuration": "two"}, {"buildType": "release"}:
            assert "run_tests can't" in call("run_tests", **option)["content"][0]["text"], option

        # configurations added while the IDE runs, also of a subpackage
        path = os.path.join(directory, "dub.json")
        with open(path) as f:
            project = json.load(f)
        project["configurations"].append({"name": "three", "versions": ["Two"]})
        project["subPackages"][0]["configurations"].append({"name": "d"})
        with open(path, "w") as f:
            json.dump(project, f)
        assert used(configuration="three")[1] == "two"
        assert not call("build", project="mcptest:sub", configuration="d")["isError"]
        configurations = {p["name"]: p["configurations"] for p in call("workspace_info")["structuredContent"]["projects"]}
        assert configurations["mcptest"] == ["one", "two", "three"], configurations
        assert configurations["mcptest:sub"] == ["c", "d"], configurations
        for text in "{", "{}":  # half written
            with open(path, "w") as f:
                f.write(text)
            assert call("set_build_options", configuration="two")["structuredContent"]["configuration"] == "two"
        with open(path, "w") as f:
            json.dump(project, f)

        # not while something is built
        server.start("tools/call", {"name": "build", "arguments": {}})
        build = server.last_id
        server.start("tools/call", {"name": "set_build_options", "arguments": {"buildType": "debug"}})
        server.last_id, change = build, server.last_id
        answers = {}
        while len(answers) < 2:
            answer = json.loads(server.lines.get(timeout=TIMEOUT))
            if "id" in answer:
                answers[answer["id"]] = answer["result"]
        assert answers[change]["isError"] and "Not changed" in answers[change]["content"][0]["text"], answers
        server.last_id = change
        assert selected()[2] == "release"
        server.close()


def test_additional_parameters(program):
    """several additional DUB parameters in the project settings, one of them quoted (#877)"""
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        with open(os.path.join(directory, "source", "used.d"), "w") as f:
            f.write('module used;\ndebug (A) debug (B) static assert(0, "both parameters");\n')
        with open(os.path.join(directory, "mcptest.settings"), "w") as f:
            json.dump({"build": {"dub_additional_params": '--force --debug=A "--debug=B"', "verbose": True}}, f)
        server = Server(program, "--mcp", directory)
        initialize(server)
        # DUB before --d-version, e.g. 1.29, leaves --debug out of its description, which `check` uses
        described = b"--d-version" in subprocess.run(["dub", "build", "-h"], stdout=subprocess.PIPE).stdout
        for tool in ["build", "run_tests"] + ["check"] * described:
            result = server.request("tools/call", {"name": tool, "arguments": {}})["result"]
            messages = [m["message"] for m in result["structuredContent"]["messages"]]
            assert any("both parameters" in m for m in messages), (tool, result)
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


DEBUGGED_LIB = """module calc;
int twice(int x) {
    int y = x * 2;
    return y;
}
unittest {
    assert(twice(2) == 4);
}
"""
DEBUGGED = """import calc;
import core.thread;
import std.stdio;

// line 5
int main(string[] args) {
    writeln("args ", args[1 .. $]);
    stdout.flush();
    int a = twice(3);
    int b = twice(a);
    writeln("result ", b);
    stdout.flush();
    if (args.length > 1 && args[1] == "long")
        foreach (i; 0 .. 600)
            Thread.sleep(100.msecs);
    if (args.length > 1 && args[1] == "crash")
        *cast(int*)null = 1;
    version (Other) enum code = 9; else enum code = 3;
    return code;
}
"""


EVALUATED = """import std.stdio;

struct P { int x; int y; string label; }
class B { int base = 1; string title = "of the base"; int[] nums; }
class C : B { P p; C next; int[] list; string name = "own"; string title = "hides it"; }
__gshared int[] sharedNumbers;
__gshared int sink;

void qualified(ref int[] refNumbers, in int[] inNumbers, in string inText, ref string refText, ref P refPoint) {
    sink = 1; // line 10
}

int side(int a) { return a + 1; }

int show(int n, C c, P[] points, int[] big, string text, string longText) {
    int[4] fixed = [1, 2, 3, 4];
    int[][] nested = [[1, 2], [3]];
    int[] none;
    C nothing;
    P* noPoint;
    writeln("shown ", n, fixed, nested, none, nothing is null, noPoint is null); // line 21
    return n;
}

int main() {
    P[] points;
    foreach (i; 0 .. 3)
        points ~= P(i, i * 2, "n");
    auto big = new int[2000];
    big[7] = 77;
    string longText;
    foreach (i; 0 .. 1500)
        longText ~= cast(char)('a' + i % 26);
    auto c = new C;
    c.p = P(1, 2, "in");
    c.next = c;
    c.list = [5, 6];
    c.nums = [7, 8, 9];
    sharedNumbers = [3, 4];
    string text = "by ref";
    qualified(c.nums, c.nums, "const", text, points[1]);
    show(side(3), c, points, big, "a \\"b\\"", longText);
    return 0;
}
"""


def test_debug_evaluate(program):
    """debug_evaluate: values with fields and elements, what is cut, and what isn't evaluated; needs a debugger"""
    if os.name != "nt" and not shutil.which("gdb"):
        assert "CI" not in os.environ, "GDB isn't installed"
        print("(without GDB nothing is tested)")
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        with open(os.path.join(directory, "source", "app.d"), "w") as f:
            f.write(EVALUATED)
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(name, /, **arguments):
            result = server.request("tools/call", {"name": name, "arguments": arguments})["result"]
            return result["content"][0]["text"] if result["isError"] else result["structuredContent"]

        def value(expression, **arguments):
            return call("debug_evaluate", expression=expression, **arguments)

        def children(result):
            return {c["name"]: c for c in result["children"]}

        assert "no debug session" in value("n")
        stop = call("debug_start", breakpoints=[{"file": "source/app.d", "line": 21}])
        assert isinstance(stop, dict) and stop["line"] == 21, stop
        # simple values; nothing changes
        n = value("n")
        assert (n["name"], n["type"], n["value"]) == ("n", "int", "4") and "children" not in n, n
        assert value("n + 1")["value"] == "5"
        for wrong in "n = 9", "side(4)", "n++", "", "a\nb", "`\\` ~ `, n=9, `\\`a`":
            assert isinstance(value(wrong), str), wrong
        assert value("n")["value"] == "4"
        for unknown in value("nosuch"), value("n", frame=99), value("n", thread=99):
            assert isinstance(unknown, str) and unknown, unknown
        # another frame
        assert value("big.length", frame=1)["value"] == "2000"
        # a class with a base class, a struct, itself and an array
        c = value("c", depth=2)
        if "p" not in children(c):  # gdc's program: GDB takes the object for one of the base class
            c = value("*c", depth=2)
        fields = children(c)
        assert children(fields["p"])["y"]["value"] == "2" and "in" in children(fields["p"])["label"]["value"], c
        assert [e["value"] for e in fields["list"]["children"]] == ["5", "6"], c
        # (GDB doesn't know the fields of `next` in DMD's program)
        assert "children" not in children(fields["next"]).get("p", {}) if "children" in fields["next"] else fields["next"]["value"], c
        # the fields of the base class are one level deeper
        c = value(c["name"], depth=3)
        base = [children(f) for f in c["children"] if "children" in f and "base" in children(f)]
        assert len(base) == 1 and "of the base" in base[0]["title"]["value"], c
        assert [e["value"] for e in base[0]["nums"]["children"]] == ["7", "8", "9"], c
        assert "hides it" in children(c)["title"]["value"], c
        assert "own" in children(value("*c") if os.name != "nt" else c)["name"]["value"]
        assert "children" not in value("c", depth=0)
        # arrays: all of it, a part, no elements
        points = value("points", depth=2)
        assert [children(p)["x"]["value"] for p in points["children"]] == ["0", "1", "2"] and "childCount" not in points, points
        assert [p["name"] for p in points["children"]] == ["[0]", "[1]", "[2]"], points
        big = value("big", maxChildren=8)
        assert big["children"][7]["value"] == "77" and len(big["children"]) == 8 and big["childrenCut"], big
        assert big.get("childCount", 2000) == 2000, big
        if os.name == "nt":  # in DMD's programs a parameter is a pointer to the array
            assert value("(*big)[7]" if big["type"].endswith("*") else "big[7]")["value"] == "77", big
        else:
            assert value("big.ptr[7]")["value"] == "77" and "a.ptr[7]" in value("big[7]")
        for name in "app.sharedNumbers", "sharedNumbers":
            shared = value(name)
            if isinstance(shared, dict):  # not every debugger knows both names
                assert [e["value"] for e in shared["children"]] == ["3", "4"], shared
        # what can't be read is an error, not an empty value
        assert isinstance(value("*noPoint.label.ptr"), str), value("*noPoint.label.ptr")
        assert [e["value"] for e in value("fixed")["children"]] == ["1", "2", "3", "4"]
        assert [[e["value"] for e in row["children"]] for row in value("nested", depth=2)["children"]] == [["1", "2"], ["3"]]
        assert "children" not in value("none") and "children" not in value("nothing", depth=3)
        # texts
        assert "a " in value("text")["value"] and "children" not in value("text", depth=3)
        for name in ["longText"] + (["*longText"] if os.name == "nt" and value("longText")["type"].endswith("*") else []):
            assert "children" not in value(name) and "abcdef" in value(name)["value"], value(name)
        text = value("longText")
        assert len(text["value"]) >= 1500 or text["cut"], text
        # parameters that are `ref` or `in`; the debuggers don't find `ref` in LDC's programs
        def missing(shown):
            return "optimized out" in str(shown) or shown == "D0014: Symbol not found"

        assert call("debug_control", action="stop")["state"] == "ended"
        stop = call("debug_start", breakpoints=[{"file": "source/app.d", "line": 10}, {"file": "source/app.d", "line": 21}])
        assert stop["line"] == 10, stop
        for name in "refNumbers", "inNumbers":
            numbers = value(name)
            if name == "inNumbers" or not missing(numbers):
                assert [e["value"] for e in numbers["children"]] == ["7", "8", "9"], numbers
        for name, text in ("inText", "const"), ("refText", "by ref"):
            shown = value(name)
            assert name == "refText" and missing(shown) or text in shown["value"] and "children" not in shown, shown
        point = value("*refPoint" if os.name == "nt" else "refPoint")  # a pointer for mago-mi
        assert missing(point) or children(point)["y"]["value"] == "2", point
        assert call("debug_control", action="continue")["line"] == 21
        # the session goes on; then there is nothing to evaluate
        assert call("debug_state")["variables"]
        end = call("debug_control", action="continue")
        assert end["state"] == "ended" and "shown 4" in end["output"], end
        assert "ended" in value("n")
        server.close()


def test_debug(program):
    """debug_start and debug_control: breakpoints, steps, output, the end; needs a debugger"""
    if os.name != "nt" and not shutil.which("gdb"):
        assert "CI" not in os.environ, "GDB isn't installed"
        print("(without GDB nothing is tested)")
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        source = os.path.join(directory, "source", "app.d")
        lib = os.path.join(directory, "source", "calc.d")  # not app.d: DUB leaves it out of the tests
        with open(source, "w") as f:
            f.write(DEBUGGED)
        with open(lib, "w") as f:
            f.write(DEBUGGED_LIB)
        with open(os.path.join(directory, "dub.json"), "w") as f:
            json.dump({"name": "mcptest", "targetType": "executable", "mainSourceFile": "source/app.d", "configurations": [
                {"name": "app"}, {"name": "other", "targetName": "other", "versions": ["Other"]}]}, f)
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(name, /, **arguments):
            result = server.request("tools/call", {"name": name, "arguments": arguments})["result"]
            if result["isError"]:
                return result["content"][0]["text"]
            return result["structuredContent"]

        assert "no debug session" in call("debug_control", action="continue")
        assert "no debug session" in call("debug_state")
        assert "no debug session" in call("debug_breakpoints", action="add", file="source/app.d", line=9)
        assert call("debug_breakpoints") == {"breakpoints": []}
        for wrong in {"breakpoints": [{"file": "source/app.d"}]}, {"arguments": "x"}, {"timeout": 0}, {"project": "none"}, \
                {"breakpoints": [{"file": "source/none.d", "line": 1}]}, {"arguments": ["a\nb"]}, \
                {"tests": True, "configuration": "app"}:
            assert isinstance(call("debug_start", **wrong), str), wrong

        # a breakpoint, steps, the end
        stop = call("debug_start", breakpoints=[{"file": "source/calc.d", "line": 3}, {"file": lib, "line": 900}], arguments=["a b", "c"])
        assert isinstance(stop, dict), stop
        assert (stop["state"], stop["reason"], stop["line"]) == ("paused", "breakpoint", 3), stop
        assert os.path.samefile(stop["file"], lib) and "twice" in stop["function"], stop
        assert ">     3      int y = x * 2;" in stop["source"], stop
        assert 'args ["a b", "c"]' in stop["output"], stop
        assert stop["breakpoints"][0]["set"], stop
        # the state: the frame in twice(), main() and what doesn't exist
        state = call("debug_state")
        assert (state["state"], state["owner"], state["frame"]) == ("paused", "agent", 0) and ">     3 " in state["source"], state
        assert "twice" in state["stack"][0]["function"] and state["stack"][1]["line"] == 9, state
        assert [(v["name"], v["value"]) for v in state["variables"] if v["name"] == "x"] == [("x", "3")], state
        assert [t for t in state["threads"] if t["id"] == state["thread"] and t["line"] == 3], state
        state = call("debug_state", frame=1)
        args = [v for v in state["variables"] if v["name"] == "args"]
        assert os.path.samefile(state["stack"][1]["file"], source) and args and "a b" in args[0]["value"], state
        assert "no frame 999" in call("debug_state", frame=999)
        assert "no thread 999" in call("debug_state", thread=999)
        # breakpoints: one more, the same one again, and without both
        marks = call("debug_breakpoints")["breakpoints"]
        assert [(b["line"], b["owner"], b["set"]) for b in marks][0] == (3, "agent", True) and marks[0]["hits"] == 1, marks
        # (line 11 of app.d: every compiler has code for it, unlike for the last line of a function)
        added = call("debug_breakpoints", action="add", file="source/app.d", line=11)["breakpoints"]
        assert len(added) == 1 and added[0]["set"] and added[0]["line"] == 11, added
        assert "condition stays" in call("debug_breakpoints", action="add", file=source, line=11, condition="x == 1")["breakpoints"][0]["message"]
        assert "no breakpoint" in call("debug_breakpoints", action="remove", file=lib, line=2)
        assert "no file" in call("debug_breakpoints", action="add", file="none.d", line=2)
        assert 11 not in [b["line"] for b in call("debug_breakpoints", action="remove", file=source, line=11)["breakpoints"]]
        assert "still runs" in call("debug_start")
        assert "debug_control" in call("build")
        stop = call("debug_control", action="step_over")
        assert (stop["state"], stop["reason"]) == ("paused", "step") and "output" not in stop, stop
        assert stop["line"] in (4, 5), stop  # DMD has no code for line 4, other compilers have
        stop = call("debug_control", action="step_out")
        assert stop["state"] == "paused" and stop["line"] in (9, 10) and "breakpoints" not in stop, stop
        stop = call("debug_control", action="run_to_line", line=11)
        # the breakpoint in twice() is on the way
        assert (stop["reason"], stop["line"]) == ("breakpoint", 3), stop
        stop = call("debug_control", action="run_to_line", line=11, file="source/app.d")
        assert (stop["reason"], stop["line"]) == ("breakpoint", 11), stop
        stop = call("debug_control", action="step_over")
        assert stop["line"] == 12 and "result 12" in stop.get("output", "result 12"), stop
        end = call("debug_control", action="continue")
        assert (end["state"], end["reason"], end["exitCode"]) == ("ended", "exited", 3), end
        assert call("debug_control", action="wait")["exitCode"] == 3
        with open(os.path.join(directory, "test.dlangidews")) as f:
            assert "app.d" not in f.read()

        # it runs for long, is paused, goes on and is stopped; without its breakpoints of before
        start = time.time()
        running = call("debug_start", arguments=["long"], timeout=2)
        assert running["state"] == "running" and "result 12" in running["output"], running
        assert "is running" in call("debug_control", action="step_over")
        assert "is running" in call("debug_breakpoints", action="add", file=lib, line=3)
        assert call("debug_state") == {"state": "running", "owner": "agent"}
        assert call("debug_breakpoints") == {"breakpoints": []}
        paused = call("debug_control", action="pause")
        assert (paused["state"], paused["reason"]) == ("paused", "pause"), paused
        assert call("debug_control", action="wait")["state"] == "paused"
        assert call("debug_control", action="continue", timeout=1)["state"] == "running"
        end = call("debug_control", action="stop")
        assert (end["state"], end["reason"]) == ("ended", "stopped"), end
        assert time.time() - start < 50

        # started again at once
        assert call("debug_start", arguments=["long"], timeout=1)["state"] == "running"
        assert call("debug_control", action="stop")["state"] == "ended"

        # a crash
        stop = call("debug_start", arguments=["crash"])
        assert (stop["state"], stop["reason"]) == ("paused", "signal") and stop["line"] == 17, stop
        end = call("debug_control", action="stop")
        assert end["state"] == "ended", end

        # another configuration than the selected one
        end = call("debug_start", configuration="other", arguments=["x"])
        assert (end["state"], end["exitCode"]) == ("ended", 9) and 'args ["x"]' in end["output"], end

        assert call("debug_state")["state"] == "ended"

        # a build that fails
        with open(source, "a") as f:
            f.write("int x = nothing;\n")
        assert "nothing" in call("debug_start")
        with open(source, "w") as f:
            f.write(DEBUGGED)

        # the unit tests; the session ends with the agent
        stop = call("debug_start", tests=True, breakpoints=[{"file": "source/calc.d", "line": 3}])
        if isinstance(stop, str):
            assert "DUB" in stop, stop  # the one that is too old
        else:
            assert (stop["state"], stop["line"]) == ("paused", 3), stop
        server.close()


def test_check(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        os.mkdir(os.path.join(directory, "my views"))
        with open(os.path.join(directory, "my views", "a.txt"), "w") as f:
            f.write("text")
        with open(os.path.join(directory, "dub.json")) as f:
            project = json.load(f)
        project["stringImportPaths"] = ["my views"]

        def write_project():
            with open(os.path.join(directory, "dub.json"), "w") as f:
                json.dump(project, f)

        def write(name, text):
            with open(os.path.join(directory, "source", name), "w") as f:
                f.write(text)

        write_project()
        write("used.d", 'module used;\nenum text = import("a.txt");\nversion (Two) static assert(0, "in two");\n'
                        'debug {} else static assert(0, "in release");\nunittest { int x = "in a test"; }\n')
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments})["result"]

        def check(**arguments):
            result = call("check", **arguments)
            assert not result["isError"], result
            return result["structuredContent"]

        def refused(**arguments):
            result = call("check", **arguments)
            assert result["isError"], result
            return result["content"][0]["text"]

        def files():
            return {os.path.join(folder, name) for folder, _, names in os.walk(directory) for name in names}

        version = subprocess.run(["dub", "--version"], stdout=subprocess.PIPE).stdout.decode()
        dub_version = [int(n) for n in re.search(r"(\d+)\.(\d+)", version).groups()]
        before = files()
        result = check()
        assert result["success"] and result["files"] == 2 and not result["messages"], result
        assert not [n for n in files() - before if n.endswith((".o", ".obj", ".exe", ".a", ".lib", "mcptest"))], files() - before
        assert "success" not in call("get_errors")["structuredContent"]  # it isn't a build

        # each compiler gets its own flags
        compilers = [c["name"] for c in call("list_compilers")["structuredContent"]["compilers"] if c["found"]]
        for compiler in compilers:
            assert check(compiler=compiler)["success"], compiler
            result = check(compiler=compiler, tests=True)
            message = result["messages"][0]
            assert not result["success"] and result["errors"] and message["line"] == 5, (compiler, result)
            assert os.path.samefile(message["file"], os.path.join(directory, "source", "used.d")), (compiler, message)
        assert "in two" in str(check(configuration="two")["messages"])
        assert "in release" in str(check(buildType="release")["messages"])

        # some files; others aren't looked at
        write("broken.d", "module broken;\nint x = y;\n")
        assert not check()["success"]
        result = check(files=["source/app.d", os.path.join(directory, "source", "used.d")])
        assert result["success"] and result["files"] == 2, result
        assert check(files=["source/broken.d"])["messages"][0]["line"] == 2
        assert "no file" in refused(files=["source/nothing.d"]) and "isn't a D file" in refused(files=["dub.json"])
        for wrong in [], "source/app.d", [1], [""]:
            assert "files must be" in refused(files=wrong), wrong
        assert "tests must be" in refused(tests="yes") and "no project" in refused(project="nothing")
        os.remove(os.path.join(directory, "source", "broken.d"))
        assert check(project="mcptest:sub")["files"] == 1
        assert check(files=["source/app.d", os.path.join(directory, "source", "app.d")])["files"] == 1  # named twice

        # C files; the configuration that `dub test` prefers
        os.mkdir(os.path.join(directory, "csource"))
        with open(os.path.join(directory, "csource", "cfile.c"), "w") as f:
            f.write("int fromC(void) { return 1; }\n")
        write("usesc.d", "module usesc;\nimport cfile;\nint x() { return fromC(); }\n")
        write("used.d", 'module used;\nversion (unittest) { version (ForTests) {} else static assert(0, "not for tests"); }\n')
        project["cSourcePaths"] = project["cImportPaths"] = ["csource"]
        project["configurations"].append({"name": "unittest", "versions": ["ForTests"]})
        write_project()
        if dub_version >= [1, 33]:  # older ones don't know C files
            for compiler in set(compilers) & {"dmd", "ldc"}:
                result = check(compiler=compiler)
                assert result["success"], (compiler, result)
        os.remove(os.path.join(directory, "source", "usesc.d"))
        del project["cSourcePaths"], project["cImportPaths"]
        write_project()
        assert check(tests=True)["success"] and not check(tests=True, configuration="one")["success"]

        # too long for a command line on Windows
        project["versions"] = ["AVeryLongVersionIdentifier%d" % i for i in range(1500)]
        write_project()
        assert check()["success"]
        del project["versions"]

        # a source library is only compiled with a project; DUB's own errors
        project["targetType"] = "sourceLibrary"
        project["configurations"] = []
        write_project()
        assert "by itself" in refused() and "by itself" in refused(files=["source/used.d"])
        project["dependencies"]["dlangide-no-such-package"] = {"path": "nothing"}
        write_project()
        result = check()
        assert not result["success"] and not result["files"] and result["log"], result
        server.close()


# instead of D-Scanner, which isn't installed everywhere: a warning for each file, or as the files want it
FAKE_DSCANNER = r"""/+ dub.sdl: name "fakescanner" +/
import core.thread, std.algorithm, std.file, std.json, std.stdio;
void main(string[] args) {
    assert(args[1] == "--report");
    JSONValue[] issues;
    foreach (file; args[2 .. $]) {
        string text = readText(file);
        if (text.canFind("SLEEP")) {
            std.file.write("sleeping", "");
            Thread.sleep(60.seconds);
        }
        if (text.canFind("BROKEN")) {
            stderr.writeln("out of order");
            return;
        }
        issues ~= JSONValue(["type": JSONValue("warn"), "name": JSONValue("fake_check"), "message": JSONValue(getcwd),
            "fileName": JSONValue(file), "line": JSONValue(2), "column": JSONValue(3)]);
    }
    writeln(JSONValue(["issues": issues]));
}
"""


def test_lint(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        fake = os.path.join(directory, "fake")
        project = os.path.join(directory, "my project")
        home = os.path.join(directory, "home")
        for folder in fake, project, os.path.join(home, ".dlangide"):
            os.makedirs(folder)
        make_project(project)
        with open(os.path.join(fake, "fakescanner.d"), "w") as f:
            f.write(FAKE_DSCANNER)
        subprocess.run(["dub", "build", "--single", "fakescanner.d"], cwd=fake, check=True, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL)
        scanner = os.path.join(fake, "fakescanner" + (".exe" if os.name == "nt" else ""))

        def write(name, text):
            with open(os.path.join(project, "source", name), "w") as f:
                f.write(text)

        def start(executable):
            with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
                json.dump({"dlang": {"dscanner": {"executable": executable}}}, f)
            server = Server(program, "--mcp", project, home=home)
            initialize(server)
            return server

        def lint(server, **arguments):
            return server.request("tools/call", {"name": "lint", "arguments": arguments})["result"]

        def refused(server, **arguments):
            result = lint(server, **arguments)
            assert result["isError"], result
            return result["content"][0]["text"]

        server = start("dlangide-no-such-scanner")
        assert "Ask the user to install it" in refused(server)
        server.close()

        server = start(scanner)
        write("used.d", "module used;\n")
        with open(os.path.join(project, "dscanner.ini"), "w"):
            pass
        result = lint(server)["structuredContent"]
        sources = [os.path.join(project, "source", name) for name in ("app.d", "used.d")]
        assert result["files"] == result["count"] == 2 and result["checks"] == [{"check": "fake_check", "count": 2}], result
        assert sorted(os.path.normcase(m["file"]) for m in result["messages"]) == [os.path.normcase(s) for s in sources], result
        message = result["messages"][0]
        assert (message["kind"], message["line"], message["column"]) == ("warning", 2, 3), result
        assert os.path.samefile(message["message"], project), result  # it ran there
        assert os.path.samefile(result["config"], os.path.join(project, "dscanner.ini")), result
        result = lint(server, files=["source/used.d", sources[1]])["structuredContent"]
        assert result["files"] == 1 and result["count"] == 1, result
        assert "there is no file" in refused(server, files=["source/other.d"])
        assert "isn't a D file" in refused(server, files=["dub.json"])
        assert "files must be" in refused(server, files=[])
        assert "There is no project x" in refused(server, project="x")
        write("used.d", "// BROKEN\n")
        result = lint(server)["structuredContent"]
        assert result["files"] == result["count"] == 1 and result["unreadable"][0]["reason"] == "out of order", result
        assert os.path.samefile(result["unreadable"][0]["file"], sources[1]), result
        assert "no report: out of order" in refused(server, files=["source/used.d"])

        # the project file changes while it is open: a new folder, and a file that is only text
        write("used.d", "module used;\n")
        os.mkdir(os.path.join(project, "more"))
        os.mkdir(os.path.join(project, "source", "data"))
        for name in os.path.join("more", "new.d"), os.path.join("source", "data", "text.d"):
            with open(os.path.join(project, name), "w"):
                pass
        with open(os.path.join(project, "dub.json")) as f:
            settings = json.load(f)
        settings.update(sourcePaths=["source", "more"], stringImportPaths=["source/data"], excludedSourceFiles=["source/data/*"])
        with open(os.path.join(project, "dub.json"), "w") as f:
            json.dump(settings, f)
        result = lint(server)["structuredContent"]
        assert sorted(os.path.basename(m["file"]) for m in result["messages"]) == ["app.d", "new.d", "used.d"], result

        # the program is stopped when the agent goes
        write("used.d", "// SLEEP\n")
        server.start("tools/call", {"name": "lint", "arguments": {}})
        sleeping = os.path.join(project, "sleeping")
        end = time.monotonic() + TIMEOUT
        while not os.path.exists(sleeping):
            assert time.monotonic() < end, "it wasn't started"
            time.sleep(0.05)
        begin = time.monotonic()
        server.close()
        assert time.monotonic() - begin < 30


def test_dependencies(program):
    package = "dlangide-mcptest-package"
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}}')
        project = os.path.join(directory, "app")

        def write(folder, content):
            os.makedirs(os.path.join(project, folder, "source"))
            with open(os.path.join(project, folder, "dub.json"), "w") as f:
                json.dump(content, f)
            with open(os.path.join(project, folder, "source", "m.d"), "w") as f:
                f.write("module m;\n")

        write("", {"name": "app", "targetType": "library", "dependencies": {package: "~>1.0.0"}})
        # as if DUB had downloaded them for this project
        for version in "1.0.0", "1.0.1", "1.1.0":
            # DUB before 1.31 knows only the second folder, newer ones only the first
            for folder in os.path.join(package, version), package + "-" + version:
                write(os.path.join(".dub", "packages", folder, package), {"name": package, "version": version})
        write("local", {"name": package})
        write("other", {"name": "other"})
        selections = os.path.join(project, "dub.selections.json")
        with open(selections, "w") as f:
            json.dump({"fileVersion": 1, "versions": {package: "1.0.0"}}, f)
        server = Server(program, "--mcp", project, home=home)
        initialize(server)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments})["result"]

        def change(**arguments):
            result = call("set_dependency", name=package, **arguments)
            assert not result["isError"], result
            return result["structuredContent"]["dependency"]

        def selected():
            with open(selections) as f:
                return json.load(f)["versions"]

        listed = call("list_dependencies")["structuredContent"]
        assert os.path.samefile(listed["file"], selections) and listed["project"] == "app", listed
        assert listed["dependencies"] == [{
            "name": package, "direct": True, "version": "1.0.0", "fits": True, "downloadedVersions": ["1.1.0", "1.0.1", "1.0.0"],
            "requirements": [{"from": "app", "range": "~>1.0.0"}]}], listed

        assert change(version="1.0.1")["version"] == "1.0.1" and selected() == {package: "1.0.1"}, selected()
        # refused: nothing is changed
        for arguments, text in (({"version": "1.1.0"}, "allowOutsideRange"), ({"version": "1.0.77"}, "Does the version exist"),
                                ({"path": "other"}, "is other"), ({"path": "nothing"}, "no DUB project"),
                                ({"version": "1.0.0", "reset": True}, "one of"), ({}, "one of")):
            result = call("set_dependency", name=package, **arguments)
            assert result["isError"] and text in result["content"][0]["text"], (arguments, result)
            assert selected() == {package: "1.0.1"}, (arguments, selected())
        assert package in call("set_dependency", name="nothing", reset=True)["content"][0]["text"]

        assert not change(version="1.1.0", allowOutsideRange=True)["fits"] and selected() == {package: "1.1.0"}
        for path in "local", os.path.join(project, "local"):
            assert change(path=path)["path"] == "local" and selected() == {package: {"path": "local"}}, selected()
        change(reset=True)
        assert selected() == {package: "1.0.1"}, selected()

        # listed while DUB works on a change that it refuses: the IDE keeps the package
        server.start("tools/call", {"name": "set_dependency", "arguments": {"name": package, "version": "1.0.77"},
                                    "_meta": {"progressToken": "p"}})
        change_id = server.last_id
        server.start("tools/call", {"name": "list_dependencies", "arguments": {}})
        answers, progress = {}, 0
        while len(answers) < 2:
            message = json.loads(server.lines.get(timeout=TIMEOUT))
            if "id" in message:
                answers[message["id"]] = message["result"]
            else:
                progress += message["method"] == "notifications/progress"
        assert "Try again" in answers[server.last_id]["content"][0]["text"], answers
        assert answers[change_id]["isError"] and progress, (answers, progress)
        used = [p for p in call("workspace_info")["structuredContent"]["projects"] if p["name"] == "app"][0]["dependencies"]
        assert [d["name"] for d in used] == [package], used

        # the file was changed by another program, or is damaged
        with open(selections, "w") as f:
            json.dump({"fileVersion": 1, "versions": {package: "1.0.0"}}, f)
        assert call("list_dependencies")["structuredContent"]["dependencies"][0]["version"] == "1.0.0"
        with open(selections, "w") as f:
            f.write("<<<<<<< HEAD")
        for tool, arguments in ("list_dependencies", {}), ("set_dependency", {"name": package, "reset": True}):
            assert "can't be read" in call(tool, **arguments)["content"][0]["text"], tool
        with open(selections) as f:
            assert f.read() == "<<<<<<< HEAD"
        server.close()


def test_symbols(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory, tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as elsewhere:
        make_project(directory)
        source = os.path.join(directory, "source", "app.d")
        library = os.path.join(directory, "lib", "source", "mcplib.d")
        with open(library, "w") as f:
            f.write("module mcplib;\n\n/// Doubles a number.\nint twice(int n) {\n    return n * 2;\n}\n\n"
                    "/// A thing.\nclass LibraryThing {\n    int size;\n}\n")
        with open(source, "w") as f:
            f.write("import mcplib;\n\nvoid main() {\n    int a = twice(1);\n    int b = twice(a);\n}\n")
        # outside of the project, but there from the start (#886): a dependency for which DUB has selected nothing yet, a linked file
        os.makedirs(os.path.join(elsewhere, "late", "source"))
        with open(os.path.join(elsewhere, "late", "dub.json"), "w") as f:
            json.dump({"name": "late"}, f)
        with open(os.path.join(elsewhere, "late", "source", "late.d"), "w") as f:
            f.write("module late;\nclass LateThing {}\n")
        os.mkdir(os.path.join(directory, "lib2"))
        with open(os.path.join(directory, "lib2", "dub.json"), "w") as f:
            json.dump({"name": "onlyfiles", "targetType": "none",
                       "subPackages": [{"name": n, "targetType": "library", "sourceFiles": [n + ".d"]} for n in ("one", "two")]}, f)
        for file in "one", "two":
            with open(os.path.join(directory, "lib2", file + ".d"), "w") as f:
                f.write("module only.%s;\nvoid %sOfThem() {}\n" % (file, file))
        with open(os.path.join(directory, "single.d"), "w") as f:
            f.write("module single;\nvoid ofTheProject() {}\n")
        with open(os.path.join(directory, "dub.selections.json")) as f:
            selected = json.load(f)
        selected["versions"]["onlyfiles"] = {"path": "lib2"}
        with open(os.path.join(directory, "dub.selections.json"), "w") as f:
            json.dump(selected, f)
        with open(os.path.join(directory, "dub.json")) as f:
            package = json.load(f)
        package["dependencies"]["onlyfiles:one"] = {"path": "lib2"}
        package["sourceFiles"] = ["single.d"]
        package["dependencies"]["late"] = {"path": os.path.join(elsewhere, "late")}
        with open(os.path.join(directory, "dub.json"), "w") as f:
            json.dump(package, f)
        if sys.platform != "win32":
            with open(os.path.join(elsewhere, "shared.d"), "w") as f:
                f.write("module shared_;\nclass SharedThing {}\n")
            os.symlink(os.path.join(elsewhere, "shared.d"), os.path.join(directory, "source", "shared_.d"))
            with open(os.path.join(directory, "source", "useshared.d"), "w") as f:
                f.write("module useshared;\nimport shared_;\nSharedThing x;\n")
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
        types = good("find_symbol", name="LibraryTh", kind="type")
        assert types["symbols"][0]["name"] == "LibraryThing" and types["symbols"][0]["container"] == "mcplib", types
        found = good("find_symbol", name="mcplib.LibraryThing.size")
        assert found["count"] == 1 and found["symbols"][0]["kind"] == "variable" and found["symbols"][0]["detail"] == " : int", found
        found = good("find_symbol", name="writeln", kind="function")  # the standard library
        assert "std.stdio" in [s["container"] for s in found["symbols"]], found
        selections_file = os.path.join(directory, "dub.selections.json")
        with open(selections_file) as f:
            selections = f.read()
        changed = json.loads(selections)
        changed["versions"]["late"] = {"path": os.path.join(elsewhere, "late")}
        with open(selections_file, "w") as f:  # as DUB does in the first build
            json.dump(changed, f)
        good("list_dependencies")
        found = good("find_symbol", name="late.LateThing")
        assert found["count"] == 1 and "skippedFolders" not in found, found
        with open(selections_file, "w") as f:
            f.write(selections)
        good("list_dependencies")
        if sys.platform != "win32":
            found = good("find_definition", file="source/useshared.d", line=3, name="SharedThing")
            assert found["text"] == "class SharedThing {}", found
        # what a module, a package or a library offers
        found = good("overview", module="mcplib")
        assert found["content"] == "all" and found["count"] == 1 and "version" not in found, found
        [module] = found["modules"]
        assert os.path.samefile(module["file"], library) and module["count"] == 3, module
        assert [(d["name"], d["line"], d.get("comment"), d.get("container")) for d in module["declarations"]] == \
            [("twice", 4, "Doubles a number.", None), ("LibraryThing", 9, "A thing.", None), ("size", 10, None, "LibraryThing")], module
        assert good("overview", library="mcplib")["modules"] == found["modules"]
        assert [m["module"] for m in good("overview", library="mcptest:sub")["modules"]] == ["sub"]
        assert {"app", "sub"} <= {m["module"] for m in good("overview", library="mcptest")["modules"]}
        found = good("overview", module="std.algorithm")  # a package of the standard library
        assert found["count"] > 5 and "std.algorithm.sorting" in [m["module"] for m in found["modules"]], found
        [module] = [m for m in found["modules"] if m["module"] == "std.algorithm"]
        assert "std.algorithm.sorting" in module["publicImports"], module
        assert good("overview", module="std")["content"] in ("only names", "only modules")
        found = good("overview", module="core")
        assert found["count"] == len(found["modules"]) > 100 and "core.thread" in [m["module"] for m in found["modules"]], found["count"]
        # a package that names only files, as arsd-official
        for library_name, modules in ("onlyfiles", ["only.one", "only.two"]), ("onlyfiles:one", ["only.one"]):
            found = good("overview", library=library_name)
            assert [m["module"] for m in found["modules"]] == modules, found
        assert good("file_outline", file="lib2/one.d")["module"] == "only.one"
        assert good("overview", module="single")["count"] == 1 and good("find_symbol", name="ofTheProject")["count"] == 1
        assert "single" in [m["module"] for m in good("overview", library="mcptest")["modules"]]
        assert good("overview", module="only.one")["count"] == 1
        assert good("get_source", name="oneOfThem")["count"] == 1 and good("find_symbol", name="only.one.oneOfThem")["count"] == 1
        assert "There are: " in call("overview", library="nothing")["content"][0]["text"] and call("overview", module="mcpli")["isError"]
        assert call("overview")["isError"] and call("overview", module="mcplib", library="mcplib")["isError"]
        # derived classes and overriding methods, in files the IDE doesn't know yet
        with open(os.path.join(directory, "source", "derived.d"), "w") as f:
            f.write("module derived;\nimport mcplib;\n\nclass Child : LibraryThing {\n    void grow() {}\n}\nclass GrandChild : Child {\n"
                    "    override void grow() {}\n}\nclass MyError : Exception {}\n")
        found = good("find_derived", name="LibraryThing")
        assert found["symbol"]["container"] == "mcplib" and found["count"] == 2, found
        assert [(d["name"], d["base"], d["direct"], d["line"]) for d in found["derived"]] == \
            [("Child", "mcplib.LibraryThing", True, 4), ("GrandChild", "derived.Child", False, 7)], found
        [found] = good("find_derived", name="Child.grow")["derived"]
        assert (found["container"], found["line"]) == ("derived.GrandChild", 8) and "uncertain" not in found, found
        assert "derived.MyError" in [d["container"] + "." + d["name"] for d in good("find_derived", name="object.Exception")["derived"]]
        assert good("find_derived", name="LibraryThing", file=library)["count"] == 2
        assert call("find_derived", name="LibraryThing", file="source/derived.d")["isError"] and call("find_derived", name="Child", file="/none.d")["isError"]
        found = good("find_derived", name="object.Object")
        assert found["count"] > 100 and "object.Throwable" in [d["container"] + "." + d["name"] for d in found["derived"]], found["count"]
        assert "derived.Child.grow, derived.GrandChild.grow" in call("find_derived", name="grow")["content"][0]["text"] and call("find_derived")["isError"]
        os.remove(os.path.join(directory, "source", "derived.d"))
        # a source folder just added to dub.json (#884)
        project_file = os.path.join(directory, "dub.json")
        with open(project_file) as f:
            package = f.read()
        os.mkdir(os.path.join(directory, "more"))
        with open(os.path.join(directory, "more", "fresh.d"), "w") as f:
            f.write("module fresh;\nimport app;\nclass Fresh {}\nclass Fresher : Fresh {}\n")
        # but not one outside of the projects, also by a link: the agent could read any file
        outside = tempfile.mkdtemp()
        with open(os.path.join(outside, "secret.d"), "w") as f:
            f.write("module secret;\nclass FreshSecret {}\n/// Hidden.\nvoid mixed(string s) {}\n")
        links = [] if sys.platform == "win32" else ["linked"]
        for link in links:
            os.symlink(outside, os.path.join(directory, link))
        with open(project_file, "w") as f:
            f.write(json.dumps(dict(json.loads(package), sourcePaths=["source", "more", outside] + links)))
        assert good("find_symbol", name="fresh.Fresh")["count"] == 2 and good("find_derived", name="Fresh")["count"] == 1
        assert good("find_references", file="more/fresh.d", line=3, name="Fresh")["count"] == 2
        for file in [os.path.join(outside, "secret.d")] + [link + "/secret.d" for link in links]:
            assert call("get_source", name="FreshSecret", file=file)["isError"], file
        assert good("find_symbol", name="secret.FreshSecret")["count"] == 0
        assert call("overview", module="secret")["isError"]
        found = good("overview", library="mcptest")  # also files the IDE doesn't know yet
        assert {"app", "fresh"} <= {m["module"] for m in found["modules"]} and "secret" not in str(found["modules"]), found
        # nor by its name
        with open(project_file, "w") as f:
            f.write(json.dumps(dict(json.loads(package), sourceFiles=[os.path.join(outside, "secret.d")])))
        assert call("overview", module="secret")["isError"] and good("find_symbol", name="FreshSecret")["count"] == 0
        assert call("file_outline", file=os.path.join(outside, "secret.d"))["isError"]
        with open(project_file, "w") as f:
            f.write(package)
        for link in links:
            os.remove(os.path.join(directory, link))
        # also not by the source folder of a new dependency, one that is a dependency itself, or a link in place of a source folder (#886)
        os.mkdir(os.path.join(directory, "extra"))
        with open(os.path.join(directory, "extra", "dub.json"), "w") as f:
            json.dump({"name": "extra", "sourcePaths": ["code", outside]}, f)
        os.mkdir(os.path.join(directory, "extra", "code"))
        with open(os.path.join(directory, "extra", "code", "allowed.d"), "w") as f:
            f.write("module allowed;\nclass FreshAllowed {}\n")
        with open(os.path.join(outside, "dub.json"), "w") as f:
            json.dump({"name": "outside", "sourcePaths": ["."]}, f)
        with open(selections_file, "w") as f:
            changed = json.loads(selections)
            changed["versions"].update({"extra": {"path": "extra"}, "outside": {"path": outside}})
            json.dump(changed, f)
        assert {"extra", "outside"} <= {d["name"] for d in good("list_dependencies")["dependencies"]}
        assert good("find_symbol", name="allowed.FreshAllowed")["count"] == 1
        # the results tell what wasn't searched
        real_outside = os.path.realpath(outside)
        for tool, arguments in ("find_symbol", {"name": "secret.FreshSecret"}), ("find_references", {"file": library, "line": 4, "name": "twice"}), \
                ("find_derived", {"name": "LibraryThing"}), ("get_source", {"name": "twice"}):
            found = good(tool, **arguments)
            assert [os.path.realpath(f) for f in found["skippedFolders"]] == [real_outside], found
            assert tool != "find_symbol" or found["count"] == 0, found
        for arguments in {"module": "secret"}, {"library": "outside"}:
            error = call("overview", **arguments)
            assert error["isError"] and "Not searched: " in error["content"][0]["text"], error
        error = call("get_source", name="FreshSecret")
        assert error["isError"] and "Not searched: " in error["content"][0]["text"], error
        error = call("get_source", name="FreshSecret", file=os.path.join(outside, "secret.d"))
        assert error["isError"] and "when the workspace was opened" in error["content"][0]["text"], error
        with open(selections_file, "w") as f:
            f.write(selections)
        good("list_dependencies")
        assert "skippedFolders" not in good("find_symbol", name="twice")
        shutil.rmtree(os.path.join(directory, "extra"))
        if links:
            # an import that leads outside by a link in a source folder
            link, use = os.path.join(directory, "source", "linked"), os.path.join(directory, "source", "useit.d")
            os.symlink(outside, link)
            with open(use, "w") as f:
                f.write("module useit;\nimport linked.secret;\nFreshSecret x;\n")
            for tool in "find_definition", "find_references", "get_documentation":
                error = call(tool, file=use, line=3, name="FreshSecret")
                assert error["isError"] and "can't be read" in error["content"][0]["text"] and "class" not in error["content"][0]["text"], error
            # the comments of overloads that are declared in several modules
            mine = os.path.join(directory, "source", "mine.d")
            with open(mine, "w") as f:
                f.write("module mine;\n/// Mine.\nvoid mixed(int n) {}\n")
            for imports in "import mine; import linked.secret;", "import linked.secret; import mine;":
                with open(use, "w") as f:
                    f.write("module useit;\n" + imports + "\nvoid f() { mixed(1); }\n")
                assert "Hidden" not in str(call("get_documentation", file=use, line=3, name="mixed")), imports
            for file in link, use, mine:
                os.remove(file)
            source_folder = os.path.join(directory, "source")
            os.rename(source_folder, source_folder + "-old")
            os.symlink(outside, source_folder)
            assert call("get_source", name="FreshSecret", file="source/secret.d")["isError"]
            assert good("find_symbol", name="secret.FreshSecret")["count"] == 0
            os.remove(source_folder)
            os.rename(source_folder + "-old", source_folder)
        shutil.rmtree(outside)
        os.remove(os.path.join(directory, "more", "fresh.d"))
        os.rmdir(os.path.join(directory, "more"))
        assert good("find_symbol", name="fresh.Fresh")["count"] == 0
        assert call("find_symbol", name="twice", kind="class")["isError"] and call("find_symbol", name="mcplib.")["isError"]
        for arguments in {}, {"file": library}:
            [found] = good("get_source", name="twice", **arguments)["declarations"]
            assert found["source"] == "/// Doubles a number.\nint twice(int n) {\n    return n * 2;\n}", found
            assert (found["line"], found["firstLine"], found["lastLine"]) == (4, 3, 6), found
        assert good("get_source", name="std.stdio.writeln")["count"] > 0
        for arguments in {"name": "Twice"}, {"name": "twice", "file": source}:
            result = call("get_source", **arguments)
            assert result["isError"] and "no declaration" in result["content"][0]["text"], result
        outline = good("file_outline", file=os.path.join("lib", "source", "mcplib.d"))  # relative to the workspace
        assert [d["name"] for d in outline["declarations"]] == ["twice", "LibraryThing", "size"], outline
        assert outline["declarations"][2]["container"] == "LibraryThing" and outline["module"] == "mcplib", outline
        outline = good("file_outline", file=library, comments=True)
        assert outline["declarations"][1]["comment"] == "A thing.", outline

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
                assert call("get_source", name="FarAway")["isError"]
                assert good("find_symbol", name="FarAway")["count"] == 0
                os.remove(os.path.join(directory, "source", "link.d"))

        # not UTF-8: only the bad bytes are replaced
        old = os.path.join(directory, "source", "old.d")
        with open(old, "wb") as f:
            f.write(b"module old;\n//\xc4ndern\nint \xe9A;\nvoid oldFunction() {}\n")
        [found] = good("get_source", name="oldFunction")["declarations"]
        assert found["line"] == 4 and good("find_symbol", name="old", kind="function")["count"] > 0, found
        assert "oldFunction" in [d["name"] for d in good("file_outline", file=old)["declarations"]]
        os.remove(old)

        result = call("find_definition", file=source, line=2, name="size")
        assert result["isError"] and "with it: 5" in result["content"][0]["text"], result
        with tempfile.TemporaryDirectory() as other:
            outside = os.path.join(other, "secret.d")
            with open(outside, "w") as f:
                f.write("int secret;\n")
            for tool in ("file_outline", "find_definition", "get_source"):
                assert call(tool, file=outside, line=1, name="secret")["isError"]
        assert call("find_definition", file=source, line=0, name="twice")["isError"]
        assert call("find_symbol")["isError"]
        server.close()


def test_imports(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}}')
        project = os.path.join(directory, "app")

        def write(file, content):
            path = os.path.join(directory, file)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as f:
                f.write(content.encode())
            return path

        def content(path):
            with open(path, "rb") as f:
                return f.read().decode()

        write("app/dub.json", json.dumps({"name": "app", "targetType": "library", "dependencies": {"lib": {"path": "lib"}},
                                          "subPackages": ["./other"], "sourceFiles": ["named.d"]}))
        named = write("app/named.d", "module named;\nimport std.string;\nimport std.array;\n")
        write("app/notnamed.d", "module notnamed;\n")
        write("app/dub.selections.json", '{"fileVersion": 1, "versions": {"lib": {"path": "lib"}}}')
        write("app/lib/dub.json", '{"name": "lib", "targetType": "library"}')
        library = write("app/lib/source/lib/names.d", "module lib.names;\nvoid libraryName() {}\nprivate int hiddenName;\n")
        write("app/other/dub.json", '{"name": "other", "targetType": "library"}')
        write("app/other/source/otherproject.d", "module otherproject;\nvoid otherName() {}\nvoid twice() {}\n")
        write("app/source/app/first.d", "module app.first;\nvoid twice() {}\n")
        write("app/source/app/second.d", "module app.second;\nvoid twice() {}\npackage int packageName;\n")
        write("elsewhere/x.d", "module x;\n")
        file = write("app/source/app/main.d", "\ufeffmodule app.main;\r\n\r\nimport std.string : splitLines;\r\nimport std.array;\r\n")
        server = Server(program, "--mcp", project, home=home)
        initialize(server)

        def call(name, /, **arguments):
            return server.request("tools/call", {"name": name, "arguments": arguments})["result"]

        def add(**arguments):
            result = call("add_import", **{"file": file, **arguments})
            assert not result["isError"], result
            result = result["structuredContent"]
            assert not result["changed"] or content(file).splitlines()[result["line"] - 1].lstrip("\ufeff") == result["text"], result
            return result["changed"], result["module"]

        start = content(file)
        # refused: nothing is changed
        for arguments, text in (({"name": "twice"}, "app.first, app.second"), ({"name": "otherName"}, "No module"),
                                ({"name": "hiddenName"}, "private"), ({"name": "string"}, "needs no import"), ({"name": "a.b"}, "single name"),
                                ({"name": "twice", "module": "lib.names"}, "doesn't offer"), ({"name": "x", "file": library}, "Not changed"),
                                ({"name": "x", "file": "../elsewhere/x.d"}, "Not changed"), ({"name": "x", "file": "source/none.d"}, "no file"),
                                ({"name": "x", "file": "dub.json"}, "Not changed"),
                                ({"name": "x", "file": "notnamed.d"}, "Not changed")):
            result = call("add_import", **{"file": file, **arguments})
            assert result["isError"] and text in result["content"][0]["text"], (arguments, result)
            assert content(file) == start
        assert add(name="strip") == (True, "std.string")
        assert add(name="strip") == (False, "std.string")
        assert add(name="twice", module="app.second") == (True, "app.second")
        assert add(name="packageName") == (False, "app.second")
        assert add(name="libraryName", selective=True, file="source/app/main.d") == (True, "lib.names")
        assert content(file) == ("\ufeffmodule app.main;\r\n\r\nimport std.string : splitLines, strip;\r\nimport std.array;\r\n"
                                 "import app.second;\r\nimport lib.names : libraryName;\r\n"), content(file)
        result = call("sort_imports", file=file)["structuredContent"]
        assert result["changed"] and (result["firstLine"], result["lastLine"]) == (3, 6), result
        assert content(file) == ("\ufeffmodule app.main;\r\n\r\nimport app.second;\r\nimport lib.names : libraryName;\r\n"
                                 "import std.array;\r\nimport std.string : splitLines, strip;\r\n"), content(file)
        assert not call("sort_imports", file=file)["structuredContent"]["changed"]
        assert os.path.samefile(call("sort_imports", file="named.d")["structuredContent"]["file"], named)
        assert content(named) == "module named;\nimport std.array;\nimport std.string;\n"
        if os.name == "posix":
            os.symlink(library, os.path.join(project, "source", "link.d"))
            result = call("sort_imports", file="source/link.d")
            assert result["isError"] and "Not changed" in result["content"][0]["text"], result
            # the same file by another name: it isn't searched twice
            own = write("app/source/app/own.d", "module app.own;\nvoid onlyHere() {}\n")
            os.symlink(project, os.path.join(directory, "applink"))
            result = call("add_import", file="../applink/source/app/own.d", name="onlyHere")
            assert result["isError"] and "needs no import" in result["content"][0]["text"], result
            assert call("sort_imports", file="../applink/source/app/own.d")["structuredContent"]["file"] == own
        # one for a condition only
        file = write("app/source/app/condition.d", "module app.condition;\nversion (unittest) import std.string;\n")
        assert add(name="strip", module="std.string") == (True, "std.string")
        server.close()
        # the user forbids it while the search runs: the first one of a server takes some seconds
        file = write("app/source/app/late.d", "module app.late;\n")
        server = Server(program, "--mcp", project, home=home)
        initialize(server)
        server.start("tools/call", {"name": "add_import", "arguments": {"file": file, "name": "strip", "module": "std.string"}})
        time.sleep(0.3)
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "read"}}')
        late = server.answer()["result"]
        assert late["isError"] and "doesn't allow" in late["content"][0]["text"] and content(file) == "module app.late;\n", late
        server.close()


def test_format(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}, "editors": {"textEditor": {"tabSize": 2, "useSpacesForTabs": true}}}')
        project = os.path.join(directory, "app")
        os.makedirs(os.path.join(project, "source", "tabs"))

        def write(name, text):
            path = os.path.join(directory, *name.split("/"))
            with open(path, "w", newline="", encoding="utf-8") as f:
                f.write(text)
            return path

        def content(path):
            with open(path, newline="", encoding="utf-8") as f:
                return f.read()

        write("app/dub.json", '{"name": "app"}')
        write("elsewhere.d", "int  a;\n")
        main = write("app/source/app.d", "\ufeffmodule app;\r\nvoid main( ) { int  a; }\r\n")
        server = Server(program, "--mcp", project, home=home)
        initialize(server)

        def call(**arguments):
            result = server.request("tools/call", {"name": "format", "arguments": arguments})["result"]
            return result["content"][0]["text"] if result["isError"] else result["structuredContent"]

        # the byte order mark and the line ends stay; the indent is the one of the preferences
        result = call(file="source/app.d")
        assert result["changed"] and os.path.samefile(result["file"], main) and (result["firstLine"], result["lastLine"]) == (2, 5), result
        formatted = "\ufeffmodule app;\r\nvoid main()\r\n{\r\n  int a;\r\n}\r\n"
        assert content(main) == formatted, content(main)
        result = call(file=main)
        assert not result["changed"] and "firstLine" not in result, result
        # .editorconfig
        write("app/.editorconfig", "root = true\n[*.d]\nindent_style = tab\n")
        file = write("app/source/tabs/x.d", "module tabs.x;\nint  a;\nvoid f() { a  = 1; }\nint  b;\n")
        result = call(file=file, firstLine=3, lastLine=3)
        assert result["changed"] and content(file) == "module tabs.x;\nint  a;\nvoid f()\n{\n\ta = 1;\n}\n\nint  b;\n", (result, content(file))
        # nothing is changed
        for text, arguments, message in (("int  a;\nauto s = \"x;\n", {}, "line 2"), ("int  a;\nvoid f() {\n", {}, "line 2"),
                                         ("int  a;\n", {"firstLine": 0}, "line numbers"), ("int  a;\n", {"firstLine": 100}, "only 1 lines"), ("int  a;\n", {"firstLine": 3, "lastLine": 2}, "greater")):
            file = write("app/source/tabs/y.d", text)
            result = call(file=file, **arguments)
            assert isinstance(result, str) and message in result and content(file) == text, (text, result)
        for name in "../elsewhere.d", "dub.json", "source/none.d":
            assert isinstance(call(file=name), str), name
        # formatted, but not all of it could be read
        file = write("app/source/tabs/z.d", "int  a;\nvoid f(int) if {\n}\n")
        result = call(file=file)
        assert result["changed"] and result["syntaxError"]["line"] >= 2 and result["syntaxError"]["message"], result
        server.close()


def test_call_tree(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        library = os.path.join(directory, "lib", "source", "mcplib.d")
        with open(library, "w") as f:
            f.write("module mcplib;\n\nint twice(int n) {\n    return n ? twice(n - 1) + 2 : 0;\n}\n\n"
                    "class Thing {\n    int size;\n    this() {\n        size = twice(1);\n    }\n"
                    "    int grow() {\n        return twice(size)\n            + twice(3);\n    }\n}\n")
        with open(os.path.join(directory, "source", "app.d"), "w") as f:
            f.write("import mcplib;\n\nint one = twice(1);\n\nvoid run(Thing t) {\n    t.grow();\n    if (one)\n        again(t);\n}\n\n"
                    "void again(Thing t) {\n    run(t);\n}\n\nvoid main() {\n    run(new Thing);\n}\n")
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(**arguments):
            return server.request("tools/call", {"name": "call_tree", "arguments": arguments, "_meta": {"progressToken": "p"}})["result"]

        def tree(result):
            assert not result["isError"], result
            result = result["structuredContent"]
            assert not result["truncated"] and result["skippedFiles"] == [] and os.path.samefile(result["definition"]["file"], library), result
            callers = result["callers"]
            assert [c["id"] for c in callers] == list(range(1, len(callers) + 1)) and all(c["resolved"] for c in callers), result
            names = {c["id"]: c.get("function") for c in callers}
            names[0] = "twice"
            return sorted((names[c["calls"]], c.get("function", ""), c["lines"], c["callers"], names.get(c.get("sameAs"))) for c in callers)

        direct = [("twice", "", [3], "unknown", None), ("twice", "Thing.this", [10], "unknown", None), ("twice", "twice", [4], "repeated", "twice")]
        assert tree(call(file=library, line=3, name="twice", depth=1)) == sorted(direct + [("twice", "Thing.grow", [13, 14], "not searched", None)])
        two = [("twice", "Thing.grow", [13, 14], "listed", None)]
        assert tree(call(file=library, line=3, name="twice")) == sorted(direct + two + [("Thing.grow", "run", [6], "not searched", None)])
        assert tree(call(file="source/app.d", line=3, name="twice", depth=10)) == sorted(direct + two + [
            ("Thing.grow", "run", [6], "listed", None), ("run", "again", [12], "listed", None), ("run", "main", [16], "none", None),
            ("again", "run", [8], "repeated", "run")])
        # overloads are one function; many unresolved uses of a name don't keep its callers from being followed
        with open(os.path.join(directory, "source", "more.d"), "w") as f:
            f.write("module more;\nstruct Adder { void add() {} void add(int n) { add(); } }\nvoid first(Adder a) { a.add(1); }\nvoid second() { first(Adder()); }\n"
                    + "".join("void t%d(T)(T x) { x.add(); }\n" % i for i in range(250)))
        result = call(file="source/more.d", line=3, name="add")["structuredContent"]
        assert [(c.get("function"), c["calls"], c["callers"], c.get("sameAs")) for c in result["callers"] if c["resolved"]] == [
            ("Adder.add", 0, "repeated", 0), ("first", 0, "listed", None), ("second", 2, "not searched", None)], result
        assert not result["truncated"] and result["unresolvedCount"] == 250 and len(result["callers"]) == 53, result
        # DCD finds the uses of this setter for the getter: not "none"
        with open(os.path.join(directory, "source", "property.d"), "w") as f:
            f.write("module property;\nvoid changed() {}\nstruct P {\n    @property void size(int n) { changed(); }\n    @property int size() { return 1; }\n}\n"
                    "void user() {\n    P p;\n    p.size = 3;\n}\n")
        result = call(file="source/property.d", line=2, name="changed")["structuredContent"]
        assert [(c["function"], c["callers"]) for c in result["callers"]] == [("P.size", "unknown")], result
        for wrong in 0, 11, "2", 1.5:
            assert "depth" in call(file=library, line=3, name="twice", depth=wrong)["content"][0]["text"], wrong
        assert call(file=library, line=1, name="twice")["isError"] and call(file="/none.d", line=1, name="twice")["isError"]
        server.close()


def test_complete(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        library = os.path.join(directory, "lib", "source", "mcplib.d")
        with open(library, "w") as f:
            f.write("module mcplib;\n\n/// A thing.\nclass LibraryThing {\n    /// Its size.\n    int size;\n    /// Grows.\n    void grow(int by) {}\n"
                    "    void grow(double factor) {}\n}\nvoid paint(LibraryThing t) {}\n")
        source = os.path.join(directory, "source", "app.d")
        text = "import mcplib;\n\nvoid main() {\n    auto thing = new LibraryThing;\n    int[] numbers;\n}\n"
        with open(source, "w") as f:
            f.write(text)
        server = Server(program, "--mcp", directory)
        initialize(server)

        def call(code, line=6, file="source/app.d"):
            return server.request("tools/call", {"name": "complete", "arguments": {"file": file, "line": line, "code": code}})["result"]

        def good(*arguments):
            result = call(*arguments)
            assert not result["isError"], result
            return result["structuredContent"]

        found = good("thing.")
        items = {i["name"]: i for i in found["items"]}
        assert not found["signatures"] and items["size"]["detail"] == "int size" and items["size"]["comment"] == "Its size.", found
        assert "paint" not in items and found["functionsLeftOut"] >= 1, found
        assert [i["name"] for i in good("thing.pai")["items"]] == ["paint"]
        found = good("auto other = new LibraryThing;\nother.grow(")
        assert found["signatures"] and [i["detail"] for i in found["items"]] == ["void grow(int by)", "void grow(double factor)"], found
        assert "length" in [i["name"] for i in good("numbers.")["items"]]
        assert "stdio" in [i["name"] for i in good("import std.", 2)["items"]]
        assert [i["name"] for i in good("thing.grow(numb")["items"]] == ["numbers"]
        assert [i["name"] for i in good("import mcplib : pai", 2)["items"]] == ["paint"]
        assert good("(*missing).")["count"] == 0  # ended the IDE (#929)
        assert good("missing.")["count"] == 0 and good("thing.si", 3)["count"] == 0  # not declared there
        # a library changed meanwhile
        with open(library, "a") as f:
            f.write("struct Later { int later; }\n")
        assert "later" in [i["name"] for i in good("Later l; l.")["items"]]
        assert "no line 99" in call("thing.", 99)["content"][0]["text"] and "white space" in call(" ")["content"][0]["text"]
        assert call("", 6)["isError"] and call("a.", 0)["isError"] and call("a.", 1, "/none.d")["isError"]
        with open(source) as f:
            assert f.read() == text
        server.close()


def test_rename(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}}')
        project = os.path.join(directory, "app")
        sources = {
            "dub.json": '{"name": "app", "targetType": "library", "dependencies": {"lib": {"path": "../lib"}}}',
            "dub.selections.json": '{"fileVersion": 1, "versions": {"lib": {"path": "../lib"}}}',
            "../lib/dub.json": '{"name": "lib", "targetType": "library"}',
            "../lib/source/lib/names.d": "module lib.names;\nvoid libraryName() {}\n",
            "source/app/shapes.d": "\ufeffmodule app.shapes;\r\n// area\r\nstruct Shape {\r\n    int area() { return 1; }\r\n    int size;\r\n}\r\n",
            "source/app/sub/use.d": "module app.sub.use;\nimport app.shapes;\nimport lib.names;\nint both(Shape a, Shape b) {\n"
                                    "    libraryName();\n    return a.area + b.area();\n}\n",
            "source/app/other.d": "module app.other;\nint area;\nint extent;\n",
        }

        def path(file):
            return os.path.normpath(os.path.join(project, file))

        def contents():
            res = {}
            for file in sources:
                with open(path(file), "rb") as f:
                    res[file] = f.read().decode()
            return res

        for file, content in sources.items():
            os.makedirs(os.path.dirname(path(file)), exist_ok=True)
            with open(path(file), "wb") as f:
                f.write(content.encode())
        server = Server(program, "--mcp", project, home=home)
        initialize(server)

        def call(**arguments):
            return server.request("tools/call", {"name": "rename_symbol", "arguments": arguments})["result"]

        def rename(**arguments):
            result = call(**arguments)
            assert not result["isError"], result
            return result["structuredContent"]

        area = {"file": "source/app/shapes.d", "line": 4, "name": "area"}
        # refused: nothing is changed
        for arguments, text in (({**area, "newName": "a b"}, "identifier"), ({**area, "newName": "int"}, "identifier"),
                                ({**area, "newName": "area"}, "already"), ({**area, "newName": "x", "apply": 1}, "true or false"),
                                ({"file": "source/app/sub/use.d", "line": 5, "name": "libraryName", "newName": "x", "apply": True}, "isn't declared in a project")):
            result = call(**arguments)
            assert result["isError"] and text in result["content"][0]["text"], (arguments, result)
        seen = rename(**area, newName="extent")
        assert not seen["renamed"] and seen["count"] == 3 and len(seen["files"]) == 2 and not seen["problems"] and not seen["unresolved"], seen
        assert [(os.path.basename(p["file"]), p["line"], p["column"]) for p in sorted(seen["places"], key=lambda p: (p["file"], p["column"]))] \
            == [("shapes.d", 4, 9), ("use.d", 6, 14), ("use.d", 6, 23)], seen
        # the new name is there already
        seen = rename(**area, newName="size", apply=True)
        assert not seen["renamed"] and "used already" in seen["problems"][0] and contents() == sources, seen
        if os.name == "posix" and os.geteuid():
            # one file can't be written: the other one is changed back
            folder = path("source/app/sub")
            os.chmod(path("source/app/sub/use.d"), 0o444)
            os.chmod(folder, 0o555)
            result = call(**area, newName="extent", apply=True)
            os.chmod(folder, 0o755)
            os.chmod(path("source/app/sub/use.d"), 0o644)
            assert result["isError"] and "can't be written" in result["content"][0]["text"] and contents() == sources, result
        if os.name == "posix":
            # the same file by two names is written once
            os.symlink("shapes.d", path("source/app/link.d"))
        seen = rename(**area, newName="extent", apply=True)
        assert seen["renamed"] and seen["count"] == 3 and len(seen["files"]) == 2, seen
        renamed = dict(sources)
        renamed["source/app/shapes.d"] = sources["source/app/shapes.d"].replace("int area()", "int extent()")
        renamed["source/app/sub/use.d"] = sources["source/app/sub/use.d"].replace("a.area", "a.extent").replace("b.area", "b.extent")
        assert contents() == renamed, contents()
        # methods that override it, a name that a base class has, named arguments: nothing is changed
        with open(path("source/app/base.d"), "w") as f:
            f.write("module app.base;\nclass Base { void foo() {} void bar() {} }\nvoid draw(int width) {}\n")
        with open(path("source/app/derived.d"), "w") as f:
            f.write("module app.derived;\nimport app.base;\nclass Derived : Base { override void foo() {} void own() {} }\nvoid g() { draw(width: 3); }\n")
        for file, line, name, new_name, text in (("base.d", 2, "foo", "x", "app.derived.Derived.foo"), ("derived.d", 3, "foo", "x", "app.base.Base.foo"),
                                                 ("derived.d", 3, "own", "bar", "have the name bar already: app.base.Base.bar"),
                                                 ("base.d", 3, "width", "x", "1 places")):
            seen = rename(file="source/app/" + file, line=line, name=name, newName=new_name, apply=True)
            assert not seen["renamed"] and len(seen["problems"]) == 1 and text in seen["problems"][0], seen
        assert [(os.path.basename(p["file"]), p["line"], p["column"]) for p in seen["unresolved"]] == [("derived.d", 4, 17)], seen
        # from a use, and in spite of problems
        seen = rename(file="source/app/sub/use.d", line=6, name="a.extent", newName="size", apply=True, ignoreProblems=True)
        assert seen["renamed"] and "int size()" in contents()["source/app/shapes.d"], seen
        server.close()


def test_rename_module(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}}')
        project = os.path.join(directory, "app")
        sources = {
            "dub.json": '{"name": "app", "targetType": "library", "dependencies": {"lib": {"path": "../lib"}}}',
            "dub.selections.json": '{"fileVersion": 1, "versions": {"lib": {"path": "../lib"}}}',
            "../lib/dub.json": '{"name": "lib", "targetType": "library"}',
            "../lib/source/lib/names.d": "module lib.names;\n",
            "source/app/shapes.d": "\ufeffmodule app.shapes;\r\nint area;\r\n",
            "source/app/ui/frame.d": "module app.ui.frame;\nimport app.shapes : area;\nimport app.ui.panel;\nint f() { return app.shapes.area; }\n",
            "source/app/ui/panel.d": "module app.ui.panel;\n",
            "source/app/main.d": "module app.main;\nimport app.ui.frame, app.shapes;\n",
            "source/single.d": "module single;\n",
            "source/user.d": "module user;\nimport single;\n",
        }

        def path(file):
            return os.path.normpath(os.path.join(project, file))

        def check(expected):
            for file, content in expected.items():
                with open(path(file), "rb") as f:
                    text = f.read().decode()
                assert text == content, (file, text)
            count = sum(len(files) for _, _, files in os.walk(os.path.join(project, "source")))
            assert count == sum(file.startswith("source") for file in expected), count

        for file, content in sources.items():
            os.makedirs(os.path.dirname(path(file)), exist_ok=True)
            with open(path(file), "wb") as f:
                f.write(content.encode())
        server = Server(program, "--mcp", project, home=home)
        initialize(server)

        def call(file, name, **arguments):
            return server.request("tools/call", {"name": "rename_module", "arguments": {"path": file, "newName": name, **arguments}})["result"]

        def rename(file, name, **arguments):
            result = call(file, name, **arguments)
            assert not result["isError"], result
            return result["structuredContent"]

        # refused: nothing is changed. Some messages are in the language of the user
        for file, name, text in (("source/app/shapes.d", "app.a b", ""), ("source/app/shapes.d", "app.shapes", "already"),
                                 ("source/app/shapes.d", "app.main", ""), ("source/app/shapes.d", "app.main.shapes", "app.main"),
                                 ("source/app/ui", "app.ui.inner", ""), ("source/app/missing.d", "app.x", "There is no file"),
                                 ("source", "app.x", "not a module or package"), ("dub.json", "app.x", "not a module or package"),
                                 ("../lib/source/lib/names.d", "lib.x", "Not changed"), ("../lib/source/lib", "x", "Not changed")):
            result = call(file, name, apply=True, ignoreProblems=True)
            assert result["isError"] and text in result["content"][0]["text"], (file, name, result)
        check(sources)
        if os.name == "posix":
            # through a link out of the project
            os.symlink(os.path.join(directory, "home"), path("source/link"))
            result = call("source/app/shapes.d", "link.shapes", apply=True)
            assert result["isError"] and "the new place" in result["content"][0]["text"], result
            os.remove(path("source/link"))

        if os.name == "posix":
            # another name of the module, and one in a package
            for link, file, name in (("source/alias.d", "source/app/shapes.d", "app.x"), ("source/app/ui/alias.d", "source/app/ui", "app.x")):
                os.symlink(path("source/app/shapes.d"), path(link))
                result = call(file, name, apply=True, ignoreProblems=True)
                assert result["isError"] and "symbolic link" in result["content"][0]["text"] and "alias.d" in result["content"][0]["text"], result
                os.remove(path(link))
        elif os.name == "nt":
            # the name as it is on disk
            seen = rename("Source/App/Shapes.d", "app.geometry.forms")
            assert seen["oldName"] == "app.shapes" and seen["count"] == 4, seen
        seen = rename("source/app/shapes.d", "app.geometry.forms")
        assert not seen["renamed"] and seen["oldName"] == "app.shapes" and seen["count"] == 4 and not seen["problems"], seen
        assert [(os.path.basename(p["file"]), p["line"], p["column"]) for p in sorted(seen["places"], key=lambda p: (os.path.basename(p["file"]), p["line"]))] \
            == [("frame.d", 2, 8), ("frame.d", 4, 18), ("main.d", 2, 22), ("shapes.d", 1, 8)], seen
        check(sources)
        if os.name == "posix" and os.geteuid():
            # the new folder can't be made: the names in the files are changed back
            os.chmod(path("source/app"), 0o555)
            result = call("source/app/shapes.d", "app.geometry.forms", apply=True)
            os.chmod(path("source/app"), 0o755)
            assert result["isError"] and "Not changed" in result["content"][0]["text"], result
            check(sources)
        seen = rename("source/app/shapes.d", "app.geometry.forms", apply=True)
        assert seen["renamed"] and os.path.samefile(seen["newPath"], path("source/app/geometry/forms.d")), seen
        expected = {file: text.replace("app.shapes", "app.geometry.forms") for file, text in sources.items()}
        expected["source/app/geometry/forms.d"] = expected.pop("source/app/shapes.d")
        check(expected)

        # a package
        seen = rename("source/app/ui", "app.gui", apply=True)
        assert seen["renamed"] and seen["oldName"] == "app.ui" and seen["count"] == 4, seen
        expected = {file.replace("app/ui/", "app/gui/"): text.replace("app.ui", "app.gui") for file, text in expected.items()}
        check(expected)

        # names without a package could be variables: only with ignoreProblems
        seen = rename("source/single.d", "app.single", apply=True)
        assert not seen["renamed"] and len(seen["problems"]) == 1, seen
        check(expected)
        seen = rename("source/single.d", "app.single", apply=True, ignoreProblems=True)
        expected["source/app/single.d"] = "module app.single;\n"
        del expected["source/single.d"]
        expected["source/user.d"] = "module user;\nimport app.single;\n"
        assert seen["renamed"], seen
        check(expected)
        server.close()


def test_rename_open_files(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        directory = os.path.realpath(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            f.write('{"mcp": {"allow": "edit"}}')
        # a project in another one
        os.makedirs(os.path.join(directory, "sub", "source", "app", "ui"))

        def path(file):
            return os.path.join(directory, *file.split("/"))

        for file, content in (("dub.json", b'{"name": "outer", "targetType": "library", "sourcePaths": ["."], "importPaths": ["."]}'),
                              ("sub/dub.json", b'{"name": "inner", "mainSourceFile": "source/start.d"}'),
                              ("sub/source/start.d", b"module start;\nimport app.ui.panel;\nvoid main() {}\n"),
                              ("sub/source/app/ui/panel.d", b"module app.ui.panel;\n"), ("sub/source/app/ui/old.d", b"module app.ui.old;\n"),
                              ("sub/source/app/ui/notes.txt", b"f\xfcr\n"),
                              ("w.dlangidews", b'{"name": "w", "projects": {"outer": "dub.json", "inner": "sub/dub.json"}}')):
            with open(path(file), "wb") as f:
                f.write(content)

        def start(*files):
            with open(path("w.dlangidews.wssettings"), "w") as f:
                json.dump({"startupProject": "inner", "files": [{"file": path(file), "column": 0, "row": 0} for file in files]}, f)
            server = Server(program, "--mcp", path("w.dlangidews"), home=home)
            initialize(server)
            return server

        def rename(server, file, name):
            return server.request("tools/call", {"name": "rename_module", "arguments": {"path": file, "newName": name, "apply": True}})["result"]

        server = start("sub/source/app/ui/notes.txt")
        result = rename(server, "sub/source/start.d", "begin")
        assert not result["isError"] and not result["structuredContent"]["renamed"] and len(result["structuredContent"]["problems"]) == 1, result
        result = rename(server, "sub/source/app/ui", "app.gui")
        assert result["isError"] and "isn't valid UTF-8" in result["content"][0]["text"], result
        server.close()
        # saving keeps mixed line ends since DlangUI 0.33.1, else it would make them the same
        with open(path("sub/source/app/ui/mixed.d"), "wb") as f:
            f.write(b"module app.ui.mixed;\r\nint x;\n")
        server = start("sub/source/app/ui/mixed.d")
        result = rename(server, "sub/source/app/ui", "app.gui")
        if result["isError"]:
            assert "mixed line endings" in result["content"][0]["text"], result
        else:
            with open(path("sub/source/app/gui/mixed.d"), "rb") as f:
                assert f.read() == b"module app.gui.mixed;\r\nint x;\n"
            result = rename(server, "sub/source/app/gui", "app.ui")
            assert not result["isError"], result
        server.close()
        os.remove(path("sub/source/app/ui/mixed.d"))
        server = start("sub/source/app/ui/panel.d", "sub/source/app/ui/old.d")
        os.remove(path("sub/source/app/ui/old.d"))
        result = rename(server, "sub/source/app/ui", "app.gui")
        assert result["isError"] and "deleted" in result["content"][0]["text"], result
        with open(path("sub/source/app/ui/panel.d")) as f:
            assert f.read() == "module app.ui.panel;\n"
        with open(path("sub/source/app/ui/old.d"), "w") as f:
            f.write("module app.ui.old;\n")
        result = rename(server, "sub/source/app/ui", "app.gui")
        assert not result["isError"] and result["structuredContent"]["renamed"], result
        assert sorted(os.listdir(path("sub/source/app/gui"))) == ["notes.txt", "old.d", "panel.d"] and not os.path.exists(path("sub/source/app/ui"))
        with open(path("sub/source/app/gui/notes.txt"), "rb") as f:
            assert f.read() == b"f\xfcr\n"
        with open(path("sub/source/app/gui/panel.d")) as f:
            assert f.read() == "module app.gui.panel;\n"
        # a source folder that was just added; an import in a string, though nothing else has the name
        for file, content in (("sub/gen/proto/ids.d", "int id;\n"), ("sub/source/mixed_in.d", 'module mixed_in;\nmixin("import proto.ids;");\n'),
                              ("sub/dub.json", '{"name": "inner", "sourcePaths": ["source", "gen"]}')):
            os.makedirs(os.path.dirname(path(file)), exist_ok=True)
            with open(path(file), "w") as f:
                f.write(content)
        result = rename(server, "sub/gen/proto", "names")
        assert not result["isError"], result
        result = result["structuredContent"]
        assert not result["renamed"] and result["oldName"] == "proto" and result["count"] == 0 and len(result["problems"]) == 1, result
        server.close()


def test_modern(program):
    server = Server(program, "--mcp=stdio")
    result = server.modern_request("server/discover")["result"]
    assert MODERN in result["supportedVersions"], result
    result = server.modern_request("tools/call", name="workspace_info", arguments={})["result"]
    assert result["structuredContent"] == {"projects": []} and result["resultType"] == "complete", result
    assert "error" in server.modern_request("nonsense")
    server.close()


def over_http(test, program):
    global Server
    stdio = Server
    Server = HttpServer
    try:
        test(program)
    finally:
        Server = stdio


def test_http_tools(program):
    for test in test_handshake, test_modern, test_build:
        over_http(test, program)


def test_http_debug(program):
    over_http(test_debug, program)


def test_http(program):
    """who may connect, several agents at once, and agents that leave"""
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        settings = os.path.join(directory, "settings")
        server = HttpServer(program, "--mcp", "--mcp-allow=build", "--settings-dir=" + settings, directory)
        assert os.path.exists(os.path.join(settings, "settings.json")) and not os.path.exists(os.path.join(settings, "mcp-token"))
        meta = {"io.modelcontextprotocol/protocolVersion": MODERN, "io.modelcontextprotocol/clientCapabilities": {}}

        def call(name, /, **arguments):
            return {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments, "_meta": meta}}

        info = call("workspace_info")
        good = server.headers(info)

        def status(headers=None, remove=None, body=None, **more):
            sent = {k: v for k, v in {**good, **(headers or {})}.items() if k != remove}
            connection, response = server.http(body=json.dumps(info) if body is None else body, headers=sent, **more)
            text = response.read().decode()
            connection.close()
            assert server.token not in text
            return response.status, text

        code, text = status()
        assert code == 200 and "mcptest" in text, text
        assert status({"Host": "localhost:%d" % server.port})[0] == 200
        for host in "example.com", "localhost.example.com:%d" % server.port:
            assert status({"Host": host})[0] == 403, host
        for origin in "http://localhost:%d" % server.port, "null":
            assert status({"Origin": origin})[0] == 403, origin
        for token in "", "Bearer", "Bearer " + "0" * 64, "Basic " + server.token:
            assert status({"Authorization": token})[0] == 401, token
        assert status(remove="Authorization")[0] == 401
        assert status(path="/")[0] == 404 and status(path="/.well-known/oauth-protected-resource", method="GET")[0] == 404
        assert status(method="GET")[0] == 405 and status(method="OPTIONS")[0] == 405
        code, text = status(remove="Mcp-Name")
        assert code == 400 and json.loads(text)["error"]["code"] == -32020, text
        code, text = status(body="{")
        assert code == 400 and json.loads(text)["error"]["code"] == -32700, text
        assert status(body="x" * 5_000_000)[0] == 413
        nonsense = {"jsonrpc": "2.0", "id": 1, "method": "nonsense", "params": {"_meta": meta}}
        code, text = status({"Mcp-Method": "nonsense"}, body=json.dumps(nonsense))
        assert code == 404 and json.loads(text)["error"]["code"] == -32601, text
        refused = call("set_dependency", name="a", reset=True)
        code, text = status({"Mcp-Name": "set_dependency"}, body=json.dumps(refused))
        assert code == 200 and "change no files" in text, text
        # not at the other addresses of this computer
        for address in {a[4][0] for a in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)}:
            if not address.startswith("127."):
                try:
                    socket.create_connection((address, server.port), timeout=2).close()
                    raise AssertionError("reachable from the network")
                except OSError:
                    pass

        # connections that say nothing don't block the others
        silent = [socket.create_connection(("127.0.0.1", server.port)) for _ in range(5)]
        silent[0].sendall(b"POST /mcp HTTP/1.1\r\nHo")
        assert status()[0] == 200

        # an agent with a session, and another one with the same ids
        initialize(server)
        first = server.session
        initialize(server)
        assert first and first != server.session
        assert len(server.request("tools/list")["result"]["tools"]) > 10

        def session_status(method="POST", session=first):
            body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}) if method == "POST" else ""
            connection, response = server.http(method, body, {"Authorization": "Bearer " + server.token, "Mcp-Session-Id": session})
            response.read()
            connection.close()
            return response.status

        assert session_status() == 200 and session_status("DELETE") == 204 and session_status() == 404
        assert session_status(session=server.session) == 200 and session_status(session="x") == 404

        # two agents build at the same time
        results = []

        def build():
            message = call("build", rebuild=True)
            connection, response = server.http(body=json.dumps(message), headers=server.headers(message))
            results.append(response.read().decode())
            connection.close()

        threads = [threading.Thread(target=build) for _ in range(2)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(TIMEOUT)
        assert len(results) == 2 and all('"success":true' in r for r in results), results

        # an agent leaves while a test hangs: that is ended, and the next build doesn't wait for its time limit
        started = os.path.join(directory, "started")
        with open(os.path.join(directory, "source", "hangs.d"), "w") as f:  # `dub test` leaves app.d out
            f.write("module hangs;\nunittest {\n    import std.file : write;\n    write(`%s`, `x`);\n    for (;;) {\n    }\n}\n" % started)
        message = call("run_tests")
        message["params"]["_meta"] = dict(meta, progressToken="p")
        connection, response = server.http(body=json.dumps(message), headers=server.headers(message))
        assert response.headers["Content-Type"] == "text/event-stream" and response.readline().startswith(b"data: ")
        deadline = time.time() + TIMEOUT
        while not os.path.exists(started):
            assert time.time() < deadline, "the test doesn't run"
            time.sleep(0.1)
        response.close()
        connection.close()
        deadline = time.time() + 30
        while json.loads(status({"Mcp-Name": "get_errors"}, body=json.dumps(call("get_errors")))[1])["result"]["structuredContent"]["building"]:
            assert time.time() < deadline, "the test wasn't ended"
            time.sleep(0.2)
        results.clear()
        build()
        assert '"success":true' in results[0], results

        # a second IDE can't use the port, and opens all the same
        log = os.path.join(directory, "second.log")
        second = subprocess.Popen([program, "--mcp=localhost:%d" % server.port, "--log-level=info", "--log-file=" + log],
                                  env=dict(os.environ, HOME=server.home.name, APPDATA=server.home.name, LOCALAPPDATA=server.home.name),
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.time() + TIMEOUT
            while not (os.path.exists(log) and "can't be used" in open(log, errors="replace").read()):
                assert time.time() < deadline and second.poll() is None, "the second IDE doesn't say that the port is taken"
                time.sleep(0.2)
        finally:
            second.kill()
            second.wait(timeout=TIMEOUT)
        assert status()[0] == 200

        # the port is free again at once, and the token stays
        for s in silent:
            s.close()
        server.close()
        with socket.socket() as probe:
            if os.name != "nt":
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            probe.bind(("127.0.0.1", server.port))


def test_http_settings(program):
    """switched on in the preferences; a new token counts at once"""
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        home = os.path.join(directory, "home")
        os.makedirs(os.path.join(home, ".dlangide"))
        port = free_port()
        with open(os.path.join(home, ".dlangide", "settings.json"), "w") as f:
            json.dump({"mcp": {"http": True, "port": port}}, f)

        # an IDE that an agent has started doesn't use the port
        agents = Server(program, "--mcp", directory, home=home)
        initialize(agents)
        try:
            socket.create_connection(("127.0.0.1", port), timeout=2).close()
            raise AssertionError("the agent's IDE listens at the port")
        except OSError:
            pass
        agents.close()

        server = HttpServer(program, directory, home=home, port=port)
        initialize(server)
        info = server.request("tools/call", {"name": "workspace_info"})["result"]["structuredContent"]
        assert info["startupProject"] == "mcptest", info
        # a file of the project can be read: its folders are known
        result = server.request("tools/call", {"name": "file_outline", "arguments": {"file": os.path.join(directory, "source", "app.d")}})["result"]
        assert not result["isError"], result

        def status(token):
            connection, response = server.http(body="{", headers={"Authorization": "Bearer " + token})
            response.read()
            connection.close()
            return response.status

        new = "0" * 64
        assert status(server.token) == 400 and status(new) == 401
        with open(server.token_file, "w") as f:
            f.write(new)
        assert status(server.token) == 401 and status(new) == 400
        os.remove(server.token_file)
        assert status(new) == 401

        # switched off in the preferences of another window
        file = os.path.join(home, ".dlangide", "settings.json")
        with open(file) as f:
            settings = json.load(f)
        settings["mcp"]["http"] = False
        with open(file, "w") as f:
            json.dump(settings, f)
        end = time.monotonic() + 15
        while True:
            try:
                socket.create_connection(("127.0.0.1", port), timeout=2).close()
            except OSError:
                break
            assert time.monotonic() < end, "the server goes on"
            time.sleep(0.2)
        server.close()


def test_http_network(program):
    """also for other computers"""
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        server = HttpServer(program, "--mcp=0.0.0.0", directory)
        initialize(server)
        allowed = {"Authorization": "Bearer " + server.token, "Host": "pc.example.com"}
        for headers, status in (allowed, 400), ({"Host": "pc.example.com"}, 401), (dict(allowed, Origin="http://pc.example.com"), 403):
            connection, response = server.http(body="{", headers=headers, host="127.0.0.2")
            assert response.status == status, (response.status, status)
            connection.close()
        server.close()


def test_console(program):
    """the console version: nobody presses a key while the agent works"""
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        server = ConsoleServer(program, "--mcp", directory)
        initialize(server)

        def call(name, **arguments):
            result = server.request("tools/call", {"name": name, "arguments": arguments, "_meta": {"progressToken": "p"}})["result"]
            assert not result["isError"], result
            return result["structuredContent"]

        start = time.monotonic()
        for _ in range(10):
            assert call("workspace_info")["startupProject"] == "mcptest"
        assert time.monotonic() - start < 10, "slow: %s s" % (time.monotonic() - start)
        built = call("build")
        assert built["success"] and server.progress, built
        source = os.path.join(directory, "source", "app.d")
        assert call("file_outline", file=source)["count"] == 1
        server.close()


def test_allowed(program):
    """the tools offered: the lower one of `--mcp-allow` and the settings"""
    def tools(server):
        return {t["name"]: t["annotations"]["readOnlyHint"] for t in server.request("tools/list")["result"]["tools"]}

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        for allow, option in (None, "build"), (None, "read"), ("read", "build"), ("read", None), ("later", None), \
                (None, "edit"), ("edit", None), ("edit", "build"), ("edit", "read"):
            folder = os.path.join(directory, "%s-%s" % (allow, option))
            os.mkdir(folder)
            home = folder + "-home"
            os.makedirs(os.path.join(home, ".dlangide"))
            for settings in folder, os.path.join(home, ".dlangide"):
                with open(os.path.join(settings, "settings.json"), "w") as f:
                    json.dump({"mcp": {"allow": allow}} if allow else {}, f)
            server = Server(program, "--mcp", "--settings-dir=" + folder, *(["--mcp-allow=" + option] if option else []),
                            home=home)
            initialize(server)
            offered = tools(server)
            assert offered["workspace_info"] and offered["get_errors"] and offered["find_symbol"], offered
            changing = {name for name, only_reads in offered.items() if not only_reads}
            result = server.request("tools/call", {"name": "build"})["result"]
            assert result["isError"], result
            text = result["content"][0]["text"]
            if allow in ("read", "later") or option == "read":
                assert not changing and "doesn't allow build" in text, (changing, text)
            else:
                edit = {"set_dependency", "add_import", "sort_imports", "format", "rename_symbol", "rename_module"} if allow == "edit" and option is None else set()
                assert changing == {"build", "check", "lint", "run_tests", "set_build_options", "debug_start", "debug_control", "debug_breakpoints",
                                    "debug_evaluate"} | edit and "No workspace" in text, (changing, text)
                result = server.request("tools/call", {"name": "set_dependency", "arguments": {"name": "a", "reset": True}})["result"]
                assert result["isError"] and ("No workspace" if edit else "that change no files") in result["content"][0]["text"], result
            server.close()

        # damaged settings, also after the IDE has saved them; another folder's settings can't allow more than the user's
        def write(folder, text):
            os.makedirs(folder, exist_ok=True)
            with open(os.path.join(folder, "settings.json"), "w") as f:
                f.write(text)

        home = os.path.join(directory, "home")
        user = os.path.join(home, ".dlangide")
        other = os.path.join(directory, "other")
        write(other, '{"mcp": {"allow": "build"}}')
        for text, args in ('{"mcp": "build"}', []), ("{ broken", []), ('{"mcp": {"allow": "read"}}', ["--settings-dir=" + other]):
            write(user, text)
            for _ in range(2):
                server = Server(program, "--mcp", *args, home=home)
                initialize(server)
                assert all(tools(server).values()), (text, tools(server))
                server.close()

        # changed by another IDE: noticed at once, and the client is told
        project = os.path.join(directory, "project")
        os.mkdir(project)
        make_project(project)
        write(user, '{"mcp": {"allow": "build"}}')
        server = Server(program, "--mcp", project, home=home)
        initialize(server)
        assert "build" in tools(server)

        def allow(value):
            with open(os.path.join(user, "settings.json")) as f:
                settings = json.load(f)
            settings["mcp"]["allow"] = value
            write(user, json.dumps(settings))

        def told(times):
            end = time.time() + TIMEOUT
            while server.tools_changed < times:
                assert time.time() < end
                time.sleep(0.2)
                server.request("ping")

        # a call that waits: for the first build
        for name in "build", "build":
            server.start("tools/call", {"name": name, "arguments": {"rebuild": True}})
        time.sleep(0.05)
        allow("read")
        answers = {}
        while len(answers) < 2:
            message = json.loads(server.lines.get(timeout=TIMEOUT))
            if "id" in message:
                answers[message["id"]] = message["result"]
            else:
                server.tools_changed += message["method"] == "notifications/tools/list_changed"
        last = answers[server.last_id]
        assert last["isError"] and "doesn't allow build" in last["content"][0]["text"], last
        told(1)
        assert "build" not in tools(server)
        allow("build")
        told(2)
        assert "build" in tools(server)
        server.close()


def test_refused(program):
    result = subprocess.run([program, "--mcp=http"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=TIMEOUT)
    assert result.returncode == 2 and result.stdout == b"" and b"--mcp=http" in result.stderr, result


def test_command_line(program):
    def refused(*args):
        result = subprocess.run([program, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=TIMEOUT)
        assert result.returncode == 2 and result.stdout == b"" and b"Usage: dlangide" in result.stderr, result
        return result.stderr.decode()

    def workspace(server):
        return server.request("tools/call", {"name": "workspace_info", "arguments": {}})["result"]["structuredContent"]

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        assert "--what" in refused("--what")
        assert "--mcp-allow" in refused("--mcp", "--mcp-allow=all")
        assert "log file" in refused("--log-file=" + os.path.join(directory, "missing", "a.log"))
        assert "missing" in refused(os.path.join(directory, "missing", "a.dlangidews"))

        # a project that can't be read: no empty workspace instead
        broken = os.path.join(directory, "broken")
        os.mkdir(broken)
        with open(os.path.join(broken, "dub.json"), "w") as f:
            f.write("{")
        # the settings of a workspace whose file is gone are kept; quotes inside an argument, and other letters
        old = os.path.join(directory, "old \u043f\u0440")
        os.mkdir(old)
        settings = os.path.join(old, "w.dlangidews.wssettings")
        with open(settings, "w") as f:
            f.write('{"marker": 1}')
        for folder, created in (broken, False), (old, True):
            log = os.path.join(folder, "a b.log")
            file = os.path.join(folder, "w.dlangidews")
            args = [program, "--mcp", "--log-file=" + log, file]
            if os.name == "nt":
                args = '"%s" --mcp --log-file="%s" "%s"' % (program, log, file)
            server = Server(args)
            initialize(server)
            assert ("workspace" in workspace(server)) == created
            assert os.path.exists(file) == created and os.path.getsize(log) > 0, os.listdir(folder)
            server.process.kill()  # a message box is open
            server.process.wait(timeout=TIMEOUT)
        with open(settings + ".bak") as f:
            assert "marker" in f.read()

        make_project(directory)
        if os.name == "nt":  # as Explorer passes the folder of a drive: the backslash isn't part of the quote
            server = Server('"%s" "%s\\" --mcp' % (program, directory))
            initialize(server)
            assert os.path.samefile(os.path.dirname(workspace(server)["workspace"]), directory)
            server.close()

        # two IDEs at the same time: new workspace files, with and without a project, and a log each
        empty = os.path.join(directory, "empty")
        os.mkdir(empty)
        files = [os.path.join(directory, "agent.dlangidews"), os.path.join(empty, "other.dlangidews")]
        servers = [Server(program, "--mcp", "--log-level=trace", "--log-file=" + f + ".log", f) for f in files]
        for server, file, names in zip(servers, files, (["mcptest", "mcptest:sub"], [])):
            initialize(server)
            info = workspace(server)
            assert os.path.samefile(info["workspace"], file), info
            assert [p["name"] for p in info["projects"]] == names, info
            server.close()
            with open(file + ".log", errors="replace") as f:
                assert len(f.read()) > 1000, file


def test_shared_settings(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        projects = [os.path.join(directory, name) for name in ("first", "second", "third")]
        for p in projects:
            os.mkdir(p)
            make_project(p)
        home = os.path.join(directory, "home")
        os.mkdir(home)

        def settings(folder):
            with open(os.path.join(folder, "settings.json")) as f:
                return json.load(f)

        def recent(folder):
            return [os.path.basename(os.path.dirname(w)) for w in settings(folder)["history"]["recentWorkspaces"]]

        # two IDEs with the same settings; the first one closes last
        first = Server(program, "--mcp", projects[0], home=home)
        initialize(first)
        second = Server(program, "--mcp", projects[1], home=home)
        initialize(second)
        shared = os.path.join(home, ".dlangide")
        second.close()
        changed = settings(shared)  # as if a preference had been changed in the second one
        changed["editors"]["textEditor"]["tabSize"] = 7
        with open(os.path.join(shared, "settings.json"), "w") as f:
            json.dump(changed, f)
        first.close()
        assert sorted(recent(shared)) == ["first", "second"], recent(shared)
        assert settings(shared)["editors"]["textEditor"]["tabSize"] == 7

        # a settings folder of its own: a copy at first; the shared one isn't touched
        own = os.path.join(directory, "own settings")
        for _ in range(2):
            third = Server(program, "--mcp", "--settings-dir=" + own, "--log-file=" + os.path.join(own, "ide.log"), projects[2],
                           home=home)
            initialize(third)
            third.close()
            assert recent(own)[0] == "third" and sorted(recent(own)) == ["first", "second", "third"], recent(own)
            assert settings(own)["editors"]["textEditor"]["tabSize"] == 7
        assert sorted(recent(shared)) == ["first", "second"], recent(shared)


def test_same_workspace(program):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        make_project(directory)
        workspace = os.path.join(directory, "test.dlangidews")

        def open_ide():
            server = Server(program, "--mcp", directory)
            initialize(server)
            return server

        def select(server, **options):
            result = server.request("tools/call", {"name": "set_build_options", "arguments": options})["result"]
            assert not result["isError"], result

        def read(file):
            with open(file) as f:
                return json.load(f)

        def change(file, edit):
            """as another IDE does"""
            content = read(file)
            edit(content)
            with open(file, "w") as f:
                json.dump(content, f)

        first = open_ide()
        second = open_ide()
        result = first.request("tools/call", {"name": "list_compilers"})["result"]["structuredContent"]
        compiler = [c["name"] for c in result["compilers"] if c["found"] and c["name"] != "default"][0]
        select(first, configuration="two", buildType="release")
        select(second, compiler=compiler)
        file = [f for f in glob.glob(os.path.join(directory, "**", "*.settings"), recursive=True)
                if "configuration" in read(f).get("build", {})]
        assert len(file) == 1, file
        build = read(file[0])["build"]
        assert build["configuration"] == "two" and build["toolchain"] == compiler, build

        settings = workspace + ".wssettings"
        release = read(settings)["buildConfiguration"]
        change(settings, lambda s: s.update(watchExpressions=["x"], buildConfiguration=0))
        change(workspace, lambda s: s["projects"].update(mcplib="lib/dub.json"))
        # the user's change stays, as these IDEs are an agent's
        select(second, buildType="release")
        first.close()
        second.close()
        saved = read(settings)
        assert release and saved["buildConfiguration"] == 0 and saved["watchExpressions"] == ["x"], saved
        assert {"mcplib", "mcptest"} <= set(read(workspace)["projects"]), read(workspace)
        assert not glob.glob(os.path.join(directory, "**", "*.lock"), recursive=True)


def main():
    program = os.path.abspath(sys.argv[-1])
    if sys.argv[1] == "--console":  # `program` is the console version
        test_console(program)
        print("test_console ok")
        return
    for test in test_refused, test_allowed, test_handshake, test_modern, test_build, test_build_options, test_additional_parameters, \
            test_debug, test_debug_evaluate, test_check, test_lint, test_dependencies, test_imports, test_format, test_rename, test_rename_module, test_rename_open_files, test_symbols, test_call_tree, test_complete, test_run_tests, test_command_line, \
            test_shared_settings, test_same_workspace, test_http, test_http_settings, test_http_tools, test_http_debug:
        test(program)
        print(test.__name__, "ok", flush=True)
    if sys.platform == "linux":  # elsewhere the system can ask the user about the firewall
        test_http_network(program)
        print("test_http_network ok")


main()
