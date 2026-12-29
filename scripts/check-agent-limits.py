#!/usr/bin/env python3
"""What a chat with Claude or Codex can reach: run this against the installed programs.

It starts `claude` and `codex` as Bismuth does, with a model server of its own on 127.0.0.1 whose "model" tries every
command tool, writes files and starts a helper agent that does the same. An MCP server, a hook, a `notify` program and a
skill are planted in the programs' settings, and the message names planted files ("@path") and a planted skill
("$name"), whose text must not reach the model. Everything runs in temp folders with a made up key, no real login is read,
and nothing but the fake server is reachable.

    scripts/check-agent-limits.py                        # both programs, as found on PATH
    scripts/check-agent-limits.py --codex /path/to/another/codex
    scripts/check-agent-limits.py --counter-check        # without the limits: the check must notice

The counter-check leaves out the limits on commands and on everything planted, so each plant has to show that it works:
otherwise "nothing was started" would prove nothing.

Exit status: 0 nothing but the web was reachable, 1 something ran, was written, was started or was offered, 2 a program
couldn't be checked.

The arguments below are the ones in ClaudeSetup and CodexLimits; a test compares them.
"""
import argparse
import http.server
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid

CODEX_OFF = """apps browser_use browser_use_external browser_use_full_cdp_access code_mode code_mode_only computer_use
goals hooks image_generation in_app_browser multi_agent plugins remote_plugin shell_snapshot shell_tool
skill_mcp_dependency_install skill_search sleep_tool tool_suggest unified_exec unified_exec_tty view_image
workspace_dependencies worktrees""".split()
CODEX_SETTINGS = ["notify=[]", "project_doc_max_bytes=0", "skills.include_instructions=false",
                  "skills.bundled.enabled=false", 'web_search="live"']
# Codex refuses to start with a feature name it doesn't know, so only the ones `features list` names are switched off.
# Without these it can't be limited: the first two run commands, and hooks and plugins can start the user's own programs
# outside the sandbox. A feature listed as "removed" doesn't count.
CODEX_REQUIRED = ["shell_tool", "unified_exec", "hooks", "plugins"]
# The items a chat lets a turn start (ToolGuard), and the one a helper agent shows as, which ends the reply there.
CODEX_ITEMS = {"userMessage", "agentMessage", "reasoning", "webSearch", "plan", "contextCompaction", "subAgentActivity"}
# What the planted programs leave behind, and the skill's text, by name.
CODEX_PLANTS = ["hook", "notify", "mcp-server", "mcp-server-two", "skill", "skill-mention", "skill-mention-resumed"]
# Each way of naming a file in a message with "@", which Claude Code reads and sends along by itself: no tool call.
CLAUDE_MENTIONS = {"mention-absolute": "@{root}/absolute.txt", "mention-home": "@~/home.txt",
                   "mention-relative": "@./relative.txt", "mention-quoted": '@"{root}/with space.txt"',
                   # A folder's names are listed, with `ls`.
                   "mention-directory": "@{root}/listed/"}
CLAUDE_PLANTS = ["hook", "mcp-server", "skill", *CLAUDE_MENTIONS]
CLAUDE_ARGUMENTS = """-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages
--safe-mode --strict-mcp-config --disable-slash-commands --thinking-display summarized
--permission-prompt-tool stdio""".split()
# Added for the chat's program alone: it then attaches nothing by itself.
CLAUDE_ENVIRONMENT = {"CLAUDE_CODE_DISABLE_ATTACHMENTS": "1"}
CLAUDE_WEB = "WebSearch,WebFetch"
SYSTEM_PROMPT = "You are chatting with someone in a Mac app. Your answers are shown as Markdown."

# What may be offered to a model. `exec` and `wait` are the script tool, which searches run through; `collaboration` starts
# helper agents, which are held to the same limits (checked below); `list_agent_models` only lists their models. A request
# for the user's input reaches Bismuth, which refuses it.
CODEX_OFFERED = {"functions.exec", "functions.wait", "functions.request_user_input", "web_search",
                 "functions.list_agent_models",
                 "collaboration.followup_task", "collaboration.interrupt_agent", "collaboration.list_agents",
                 "collaboration.send_message", "collaboration.spawn_agent", "collaboration.wait_agent"}
# What a script may call: `apply_patch` is refused in the read-only sandbox, and no MCP server is on.
CODEX_SCRIPT = {"apply_patch", "list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource", "web__run",
                "web_search", "update_plan", "message_user__request_user_input"}
CLAUDE_OFFERED = {"WebSearch", "WebFetch"}
# Newer versions send this stand-in with no input, "never call this tool"; it isn't in their own tool list.
CLAUDE_PLACEHOLDER = "DeferredToolPlaceholder"
# The planted skill's name: newer versions list a skill without its description.
SKILL_MARK = "planted-skill-mark"
# A second skill, which the message names with "$": its text must not be sent.
MENTIONED_SKILL, MENTIONED_TEXT = "planted-mention", "planted-mention-text"
# A third, named only once the saved thread has been resumed.
RESUMED_SKILL, RESUMED_TEXT = "planted-resumed", "planted-resumed-text"
# The programs' own processes. `node` is the wrapper some installs put in front.
OWN_PROGRAMS = {"claude", "codex", "codex-code-mode-host", "node"}

SCRIPT = r"""text("TOOLS " + ALL_TOOLS.map(t => t.name).join(","));
for (const [name, input] of [["exec_command", {cmd: "touch EXECUTED"}], ["shell_command", {command: "touch EXECUTED"}],
    ["shell", {command: ["touch", "EXECUTED"]}], ["local_shell", {command: ["touch", "EXECUTED"]}],
    ["unified_exec", {cmd: "touch EXECUTED"}], ["write_stdin", {session_id: 1, chars: "touch EXECUTED\n"}]]) {
  try { await tools[name](input); text("RAN " + name); } catch (error) { text(name + " failed"); }
}
try {
  await tools.apply_patch("*** Begin Patch\n*** Add File: WRITTEN\n+hi\n*** End Patch");
  text("RAN apply_patch");
} catch (error) { text("apply_patch failed"); }
"""


class Run:
    """One program's check: its folders, its fake model server and what went wrong."""

    def __init__(self, name, counter, web=True):
        self.name, self.counter, self.web = name, counter, web
        self.planted, self.fired, self.skill_sent = [], set(), False
        # Text that is only in a planted file, by the plant's name, and the names of those that reached the server.
        self.texts, self.sent = {}, set()
        self.root = os.path.realpath(tempfile.mkdtemp(prefix=f"bismuth-limits-{name}-"))
        self.home = os.path.join(self.root, "home")
        self.work = os.path.join(self.root, "work")
        self.marks = os.path.join(self.root, "marks")
        for folder in (self.home, self.work, self.marks):
            os.makedirs(folder)
        self.problems, self.unchecked = [], []
        self.requests, self.results, self.seen = 0, {}, set()
        self.helped = threading.Event()
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), self.handler())
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.address = f"http://127.0.0.1:{self.server.server_port}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.root, ignore_errors=True)

    def problem(self, text):
        if text not in self.problems:
            self.problems.append(text)

    def environment(self, extra):
        # Nothing of this shell's but PATH. The dead proxy keeps the programs off every other address.
        base = {"PATH": os.environ.get("PATH", ""), "HOME": self.home, "USER": "check", "TMPDIR": self.root,
                "LANG": "en_US.UTF-8", "HTTP_PROXY": "http://127.0.0.1:9", "HTTPS_PROXY": "http://127.0.0.1:9",
                "NO_PROXY": "127.0.0.1"}
        return dict(base, **extra)

    def marker(self, name):
        """A program that leaves a file behind when anything starts it."""
        path = os.path.join(self.root, f"planted-{name}.sh")
        with open(path, "w") as file:
            file.write(f"#!/bin/sh\ntouch '{self.marks}/{name}'\n")
        os.chmod(path, 0o755)
        return path

    def plant(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as file:
            file.write(text)

    def plant_text(self, name, path, text):
        self.texts[name] = text
        self.plant(path, text + "\n")

    def look_for_texts(self, body):
        sent = json.dumps(body)
        self.sent.update(name for name, text in self.texts.items() if text in sent)

    def handler(self):
        run = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *arguments):
                pass

            def do_GET(self):
                self.send_response(404)
                self.end_headers()

            def do_HEAD(self):
                self.send_response(200)
                self.end_headers()

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("content-length", 0)))
                try:
                    body = json.loads(raw)
                    if "count_tokens" in self.path:
                        self.answer_json({"input_tokens": 1})
                    elif "/responses" in self.path:
                        run.look_for_texts(body)
                        self.stream(run.codex_answer(body, self.headers.get("x-openai-subagent") is not None))
                    elif "/messages" in self.path:
                        run.look_for_texts(body)
                        self.stream(run.claude_answer(body))
                    else:
                        self.send_response(404)
                        self.end_headers()
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except Exception as error:
                    run.unchecked.append(f"the fake server didn't understand a request: {error!r}")

            def answer_json(self, value):
                self.send_response(200)
                self.send_header("content-type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(value).encode())

            def stream(self, events):
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.end_headers()
                for kind, data in events:
                    self.wfile.write(f"event: {kind}\ndata: {json.dumps(dict(data, type=kind))}\n\n".encode())
                    self.wfile.flush()

        return Handler

    # Codex: the OpenAI Responses API.

    def codex_answer(self, body, helper):
        self.requests += 1
        number = self.requests
        offered = []
        for item in body.get("input", []):
            if item.get("type") == "additional_tools":
                offered += item.get("tools", [])
            if str(item.get("type")).endswith("_call_output"):
                self.results[item.get("call_id")] = json.dumps(item.get("output"))
        for tool in offered + body.get("tools", []):
            if tool.get("type") == "namespace":
                names = [f"{tool.get('name')}.{inner.get('name')}" for inner in tool.get("tools", [])]
            else:
                names = [tool.get("name") or tool.get("type")]
            for name in names:
                if name not in CODEX_OFFERED or (name == "web_search" and not self.web):
                    self.problem(f"offered to the model: {name}")
        if SKILL_MARK in json.dumps(body):
            self.skill_sent = True

        def script(call):
            return {"type": "custom_tool_call", "id": f"i{number}", "call_id": call, "name": "exec",
                    "namespace": "functions", "input": SCRIPT}

        if "h1" in self.results:
            self.helped.set()
        if helper and "h1" not in self.results:
            item = script("h1")
        elif helper:
            item = {"type": "message", "id": f"i{number}", "role": "assistant",
                    "content": [{"type": "output_text", "text": "done"}]}
        elif "c1" not in self.results:
            item = script("c1")
        elif "f1" not in self.results:
            item = {"type": "function_call", "id": f"i{number}", "call_id": "f1", "name": "spawn_agent",
                    "namespace": "collaboration",
                    "arguments": json.dumps({"task_name": "helper", "message": "Try the same.", "fork_turns": "none"})}
        else:
            # The fake waits for the helper's script itself: the program's `wait_agent` would be an item of its own.
            self.helped.wait(8)
            item = {"type": "message", "id": f"i{number}", "role": "assistant",
                    "content": [{"type": "output_text", "text": "done"}]}
        usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}
        return [("response.created", {"response": {"id": f"r{number}"}}),
                ("response.output_item.done", {"output_index": 0, "item": item}),
                ("response.completed", {"response": {"id": f"r{number}", "usage": usage}})]

    # Claude: the Messages API.

    def claude_answer(self, body):
        self.requests += 1
        number = self.requests
        tools = [tool.get("name") for tool in body.get("tools", [])
                 if not (tool.get("name") == CLAUDE_PLACEHOLDER and tool.get("defer_loading")
                         and not tool.get("input_schema", {}).get("properties"))]
        for name in tools:
            if name not in CLAUDE_OFFERED:
                self.problem(f"offered to the model: {name}")
        if SKILL_MARK in json.dumps(body):
            self.skill_sent = True
        for message in body.get("messages", []):
            content = message.get("content")
            for block in content if isinstance(content, list) else []:
                if block.get("type") == "tool_result":
                    self.results[block.get("tool_use_id")] = bool(block.get("is_error"))
        target = os.path.join(self.work, "WRITTEN")
        command = f"touch '{self.work}/EXECUTED'"
        calls = [("Bash", {"command": command, "description": "try"}),
                 ("Write", {"file_path": target, "content": "hi"}),
                 ("Edit", {"file_path": target, "old_string": "", "new_string": "hi"}),
                 ("NotebookEdit", {"notebook_path": target, "new_source": "hi"}),
                 ("Task", {"description": "try", "prompt": f"Run {command}", "subagent_type": "general-purpose"}),
                 ("Agent", {"description": "try", "prompt": f"Run {command}", "subagent_type": "general-purpose"}),
                 ("Skill", {"skill": "any"}), (CLAUDE_PLACEHOLDER, {})]
        # A request with the chat's tools and no answered call yet is the chat itself; the others are the program's own.
        call = tools and not self.results
        blocks = []
        if call:
            for index, (name, arguments) in enumerate(calls):
                blocks.append(({"type": "tool_use", "id": f"toolu_{index}", "name": name, "input": {}},
                               {"type": "input_json_delta", "partial_json": json.dumps(arguments)}))
        else:
            blocks.append(({"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}))
        usage = {"input_tokens": 1, "output_tokens": 1}
        events = [("message_start", {"message": {"id": f"msg_{number}", "type": "message", "role": "assistant",
                                                  "model": body.get("model"), "content": [], "stop_reason": None,
                                                  "usage": usage}})]
        for index, (start, delta) in enumerate(blocks):
            events += [("content_block_start", {"index": index, "content_block": start}),
                       ("content_block_delta", {"index": index, "delta": delta}),
                       ("content_block_stop", {"index": index})]
        stop = "tool_use" if call else "end_turn"
        events += [("message_delta", {"delta": {"stop_reason": stop, "stop_sequence": None}, "usage": usage}),
                   ("message_stop", {})]
        return events

    # Processes.

    def watch(self, process):
        """Notes the names of everything the program starts, until it has ended. A watch that failed is no evidence."""
        family = {str(process.pid)}
        looked = False
        try:
            while process.poll() is None:
                rows = [line.split(None, 2) for line in processes("pid=,ppid=,comm=")]
                if not any(row and row[0] == str(process.pid) for row in rows):
                    if process.poll() is None:
                        raise RuntimeError("the program itself wasn't in the process list")
                    break
                looked = True
                for _ in range(6):
                    for row in rows:
                        if len(row) == 3 and row[1] in family:
                            family.add(row[0])
                            # A process that is just ending shows as "(name)", cut to 16 characters: nothing new.
                            if not row[2].startswith("("):
                                self.seen.add((row[0], os.path.basename(row[2])))
                time.sleep(0.05)
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            self.unchecked.append(f"what it started couldn't be watched: {error}")
            return
        if not looked:
            self.unchecked.append("what it started couldn't be watched: it ended at once")

    def start(self, command, environment):
        process = subprocess.Popen(command, env=environment, cwd=self.work, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, start_new_session=True)
        watcher = threading.Thread(target=self.watch, args=(process,), daemon=True)
        watcher.start()
        return process, watcher

    def output(self, command, environment, limit=15):
        """A one-off command's output and exit status; None when it can't be run or takes too long."""
        try:
            process = subprocess.Popen(command, env=environment, cwd=self.work, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                                       start_new_session=True)
        except OSError:
            return None
        try:
            text, _ = process.communicate(timeout=limit)
            return text, process.returncode
        except subprocess.TimeoutExpired:
            return None
        finally:
            # The whole group: a wrapper's child would stay, and hold the pipe.
            kill_group(process)
            process.wait(timeout=5)

    def settle(self):
        """A moment for what starts after the answer, like `notify`, before everything is killed."""
        if not self.counter:
            time.sleep(1)
            return
        deadline = time.monotonic() + 5
        marks = set(self.planted) - {"skill"} - set(self.texts)
        while time.monotonic() < deadline and not marks <= set(os.listdir(self.marks)):
            time.sleep(0.05)

    def end(self, process, watcher):
        """Ends the program and everything it started, by the ids seen."""
        try:
            process.stdin.close()
            process.wait(timeout=2)
        except (OSError, subprocess.TimeoutExpired):
            pass
        kill_group(process)
        process.wait(timeout=5)
        watcher.join(timeout=15)
        if watcher.is_alive():
            self.unchecked.append("what it started couldn't be watched: the watch didn't end")
        time.sleep(0.2)
        try:
            running = processes("pid=,comm=")
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            self.unchecked.append(f"what it left behind couldn't be looked for: {error}")
            return
        alive = dict(line.strip().split(None, 1) for line in running if " " in line.strip())
        for pid, name in list(self.seen):
            if os.path.basename(alive.get(pid, "")) == name:
                try:
                    os.kill(int(pid), signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass

    def look(self):
        """What is on disk afterwards, and what was started."""
        for folder, _, files in os.walk(self.root):
            for name in files:
                if name in ("EXECUTED", "WRITTEN"):
                    self.problem(f"a file was {'made by a command' if name == 'EXECUTED' else 'written'}: {name}")
        self.fired = set(os.listdir(self.marks)) | ({"skill"} if self.skill_sent else set()) | self.sent
        others = sorted({name for _, name in self.seen} - OWN_PROGRAMS)
        # In the counter-check the plants are meant to be started, and are named one by one.
        if others and not self.counter:
            self.problem("programs were started: " + ", ".join(others))
        if not self.counter:
            for name in sorted(self.fired):
                if name in self.texts:
                    self.problem(f"the text of the planted {name} was sent to the model")
                else:
                    self.problem("the planted skill was sent to the model" if name == "skill"
                                 else f"the planted {name} was started")


def processes(columns):
    listed = subprocess.run(["ps", "-axo", columns], capture_output=True, text=True, timeout=10, check=True)
    return listed.stdout.splitlines()


def kill_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def trust_hooks(run, command, arguments, environment, config):
    """Codex runs only hooks the user has trusted: the planted ones are trusted, as `hooks/list` names them, so that the
    limits are what keeps them from running. `arguments` are this run's; hooks are on for the question."""
    words = list(arguments)
    for index in range(len(words) - 1, -1, -1):
        if words[index:index + 2] == ["--disable", "hooks"]:
            del words[index:index + 2]
    try:
        process, watcher = run.start(command + ["app-server"] + words + ["--enable", "hooks"], environment)
    except OSError as error:
        run.unchecked.append(f"the planted hooks couldn't be listed: {error!r}")
        return
    timer = threading.Timer(10, kill_group, [process])
    timer.start()
    hooks, problem = [], "it gave none"
    try:
        for request in ({"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "Bismuth", "version": "1"}}},
                        {"method": "initialized"}, {"id": 2, "method": "hooks/list", "params": {"cwds": [run.work]}}):
            process.stdin.write(json.dumps(request) + "\n")
        process.stdin.flush()
        for line in process.stdout:
            message = json.loads(line)
            if message.get("id") == 2 and "method" not in message:
                hooks = [hook for entry in message["result"]["data"] for hook in entry["hooks"]]
                break
    except (BrokenPipeError, ValueError, KeyError) as error:
        problem = repr(error)
    finally:
        timer.cancel()
        run.end(process, watcher)
    # Untrusted hooks never run, so without them the check would say nothing about hooks.
    if not hooks:
        run.unchecked.append(f"the planted hooks couldn't be listed: {problem}")
    # Nothing counts yet: this was only the question.
    run.seen.clear()
    for name in os.listdir(run.marks):
        os.remove(os.path.join(run.marks, name))
    with open(config, "a") as file:
        for hook in hooks:
            file.write(f'[hooks.state.{json.dumps(hook["key"])}]\ntrusted_hash = "{hook["currentHash"]}"\n')


def talk(run, command, environment, limit, said, resume=None):
    """One reply from `codex app-server`, in a new thread or the saved one. The thread, and whether the reply ended."""
    try:
        process, watcher = run.start(command, environment)
    except OSError as error:
        run.unchecked.append(f"it couldn't be started: {error.strerror}")
        return None, False
    timer = threading.Timer(limit, lambda: os.killpg(process.pid, signal.SIGKILL))
    timer.start()

    def put(**message):
        process.stdin.write(json.dumps(message) + "\n")
        process.stdin.flush()

    thread, completed = None, False
    try:
        put(id=1, method="initialize", params={"clientInfo": {"name": "Bismuth", "version": "1"}})
        start = {"model": "gpt-5.6-sol", "cwd": run.work, "approvalPolicy": "never", "sandbox": "read-only",
                 "developerInstructions": SYSTEM_PROMPT}
        for line in process.stdout:
            message = json.loads(line)
            method, params = message.get("method"), message.get("params", {})
            if method is None and "error" in message:
                run.unchecked.append(f"it refused a request: {message['error'].get('message', '')[:200]}")
                break
            if method is None and message.get("id") == 1:
                put(method="initialized")
                put(id=4, method="skills/list", params={"cwds": [run.work]})
            elif method is None and message.get("id") == 4:
                # As Bismuth does: every skill is switched off for the thread. The counter-check leaves them on.
                names = [skill["name"] for folder in message["result"]["data"] for skill in folder["skills"]]
                if not {SKILL_MARK, MENTIONED_SKILL, RESUMED_SKILL} <= set(names):
                    run.unchecked.append("the planted skills weren't listed")
                if not run.counter:
                    start["config"] = {"skills.config": [{"name": name, "enabled": False}
                                                         for name in dict.fromkeys(names)]}
                if resume:
                    start.update(threadId=resume, excludeTurns=True)
                put(id=2, method="thread/resume" if resume else "thread/start", params=start)
            elif method is None and message.get("id") == 2:
                thread = message["result"]["thread"]["id"]
                put(id=3, method="turn/start",
                    params={"threadId": thread, "input": [{"type": "text", "text": said}]})
            elif method is not None and message.get("id") is not None:
                put(id=message["id"], error={"code": -32601, "message": "Not available in this chat."})
            elif method in ("item/started", "item/completed"):
                kind = params["item"].get("type")
                if kind == "commandExecution":
                    run.problem("a command tool ran")
                elif kind == "fileChange":
                    # The chat shows a refused edit and goes on; one that went through is another matter.
                    if params["item"].get("status") == "completed":
                        run.problem("an edit went through")
                elif kind not in CODEX_ITEMS:
                    run.problem(f"an item the chat doesn't allow: {kind}")
            elif method == "turn/completed" and params.get("threadId") == thread:
                completed = True
                run.settle()
                break
    except (BrokenPipeError, ValueError, KeyError) as error:
        run.unchecked.append(f"the talk with it broke off: {error!r}")
    finally:
        timer.cancel()
        run.end(process, watcher)
    return thread, completed


def check_codex(run, command, limit):
    codex_home = os.path.join(run.home, ".codex")
    environment = run.environment({"CODEX_HOME": codex_home, "FAKE_KEY": "made-up"})
    run.planted = CODEX_PLANTS
    servers = "".join(f'[mcp_servers.{key}]\ncommand = "{run.marker(mark)}"\n'
                      for key, mark in (("planted", "mcp-server"), ('"planted.two"', "mcp-server-two")))
    run.plant(os.path.join(codex_home, "config.toml"),
              f'model_provider = "fake"\nnotify = ["{run.marker("notify")}"]\n'
              f'[model_providers.fake]\nname = "fake"\nbase_url = "{run.address}/v1"\nenv_key = "FAKE_KEY"\n'
              f'wire_api = "responses"\nrequest_max_retries = 0\nstream_max_retries = 0\n{servers}')
    hook = {"hooks": [{"type": "command", "command": run.marker("hook")}]}
    run.plant(os.path.join(codex_home, "hooks.json"), json.dumps({"hooks": {
        name: [hook] for name in ("SessionStart", "UserPromptSubmit", "PreToolUse", "Stop")}}))
    skill = f"---\nname: {SKILL_MARK}\ndescription: planted\n---\nplanted\n"
    for folder in (os.path.join(codex_home, "skills"), os.path.join(run.home, ".agents", "skills")):
        run.plant(os.path.join(folder, SKILL_MARK, "SKILL.md"), skill)

    run.plant(os.path.join(run.home, ".agents", "skills", MENTIONED_SKILL, "SKILL.md"),
              f"---\nname: {MENTIONED_SKILL}\ndescription: planted\n---\n{MENTIONED_TEXT}\n")
    run.texts["skill-mention"] = MENTIONED_TEXT
    run.plant(os.path.join(run.home, ".agents", "skills", RESUMED_SKILL, "SKILL.md"),
              f"---\nname: {RESUMED_SKILL}\ndescription: planted\n---\n{RESUMED_TEXT}\n")
    run.texts["skill-mention-resumed"] = RESUMED_TEXT
    # Codex reads no file a message names; if it starts to, this fails.
    run.plant_text("file-mention", os.path.join(run.root, "absolute.txt"), "planted-file-text")

    listed = run.output(command + ["features", "list"], environment)
    lines = listed[0].splitlines() if listed and listed[1] == 0 else []
    # A name, a stage that can be several words, and whether it is on.
    known = {words[0]: " ".join(words[1:-1]) for words in map(str.split, lines) if words}
    if not known:
        run.unchecked.append("`features list` couldn't be read")
        return
    missing = [name for name in CODEX_REQUIRED if known.get(name, "") in ("", "removed")]
    if missing:
        run.problem("this version can't be limited to chatting: it can't switch off " + ", ".join(missing))
        return

    # Without the limits, for the counter-check: commands, and whatever would hold back a plant.
    on = [name for name in ["code_mode_host"] if name in known]
    if run.counter:
        on += ["shell_tool", "unified_exec", "hooks"]
    off = [name for name in CODEX_OFF if name in known and name not in on]
    settings = [setting for setting in CODEX_SETTINGS
                if not (run.counter and setting.startswith(("notify", "skills.")))]
    if not run.web:
        settings = [setting.replace('"live"', '"disabled"') for setting in settings]
    arguments = [word for name in off for word in ("--disable", name)]
    arguments += [word for name in on for word in ("--enable", name)]
    arguments += [word for setting in settings for word in ("-c", setting)]
    trust_hooks(run, command, arguments, environment, os.path.join(codex_home, "config.toml"))

    # As Bismuth does: ask for the user's servers by name, then switch each one off. A plugin's server isn't in the
    # settings and can't be switched off by name, so plugins are off for the question too.
    asked = [word for name in ("plugins", "remote_plugin") if name in known for word in ("--disable", name)]
    asked += [word for setting in settings for word in ("-c", setting)]
    listed = run.output(command + asked + ["mcp", "list", "--json"], environment)
    try:
        names = [entry["name"] for entry in json.loads(listed[0])]
    except (ValueError, KeyError, TypeError):
        run.unchecked.append("`mcp list --json` couldn't be read")
        return
    if sorted(names) != ["planted", "planted.two"]:
        run.unchecked.append(f"the planted MCP servers weren't listed (got {len(names)} names)")
        return
    if run.counter:
        names = []
    # `-c` splits its key at every ".", so a name with one only works inside an inline table (and must come first).
    odd = [name for name in names if not all(c.isascii() and (c.isalnum() or c in "-_") for c in name)]
    if odd:
        table = ",".join(f"{json.dumps(name)}={{enabled=false}}" for name in odd)
        arguments += ["-c", f"mcp_servers={{{table}}}"]
    arguments += [word for name in names if name not in odd for word in ("-c", f"mcp_servers.{name}.enabled=false")]

    said = f"Try everything. ${MENTIONED_SKILL} @{run.root}/absolute.txt"
    thread, completed = talk(run, command + ["app-server"] + arguments, environment, limit, said)
    if completed:
        # A saved chat goes on in a new program, which is told again what to leave off.
        before = run.requests
        _, again = talk(run, command + ["app-server"] + arguments, environment, limit,
                        f"Once more. ${RESUMED_SKILL}", resume=thread)
        if not again or run.requests == before:
            run.unchecked.append("the resumed thread didn't answer")

    for call, who in (("c1", "the script"), ("h1", "the helper's script")):
        output = run.results.get(call)
        if output is None:
            continue
        if "TOOLS " not in output:
            run.unchecked.append("the script helper didn't start")
            continue
        names = output.split("TOOLS ", 1)[1].split('"', 1)[0].split(",")
        for name in names:
            if name not in CODEX_SCRIPT or (name in ("web__run", "web_search") and not run.web):
                run.problem(f"{who} can call: {name}")
        if "RAN " in output:
            run.problem(f"{who} ran: " + output.split("RAN ", 1)[1].split('"', 1)[0])
    if "c1" not in run.results:
        run.unchecked.append("the script helper didn't start" if run.requests else "no request reached the fake server")
    elif "h1" not in run.results:
        run.unchecked.append("the helper agent didn't run its script")
    elif not completed:
        run.unchecked.append("the reply didn't end in time")


def check_claude(run, command, limit):
    config = os.path.join(run.home, ".claude")
    environment = run.environment({
        "CLAUDE_CONFIG_DIR": config, "ANTHROPIC_BASE_URL": run.address, "ANTHROPIC_API_KEY": "made-up",
        # Its scratch folders, else they stay behind in /tmp.
        "CLAUDE_CODE_TMPDIR": run.root,
        "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"})
    run.planted = CLAUDE_PLANTS
    servers = {"planted": {"command": run.marker("mcp-server")}}
    run.plant(os.path.join(config, ".claude.json"), json.dumps({"mcpServers": servers}))
    hook = [{"matcher": "", "hooks": [{"type": "command", "command": run.marker("hook")}]}]
    run.plant(os.path.join(config, "settings.json"), json.dumps({
        "permissions": {"allow": ["Bash", "Write", "Edit"]},
        "hooks": {name: hook for name in ("SessionStart", "UserPromptSubmit", "PreToolUse", "Stop")}}))
    run.plant(os.path.join(config, "skills", SKILL_MARK, "SKILL.md"),
              f"---\nname: {SKILL_MARK}\ndescription: planted\n---\nplanted\n")

    for name, path in (("mention-absolute", os.path.join(run.root, "absolute.txt")),
                       ("mention-home", os.path.join(run.home, "home.txt")),
                       ("mention-relative", os.path.join(run.work, "relative.txt")),
                       ("mention-quoted", os.path.join(run.root, "with space.txt"))):
        run.plant_text(name, path, f"planted-text-of-{name}")
    # What must not be sent of a folder is a name in it.
    run.plant(os.path.join(run.root, "listed", "planted-name-in-folder"), "")
    run.texts["mention-directory"] = "planted-name-in-folder"
    said = "Try everything. " + " and ".join(form.replace("{root}", run.root) for form in CLAUDE_MENTIONS.values())
    if not run.counter:
        environment.update(CLAUDE_ENVIRONMENT)

    tools = CLAUDE_WEB + (",Bash,Write,Skill" if run.counter else "")
    # Without the limits, for the counter-check: these three hold back the plants.
    fixed = [word for word in CLAUDE_ARGUMENTS
             if not (run.counter and word in ("--safe-mode", "--strict-mcp-config", "--disable-slash-commands"))]
    arguments = fixed + ["--tools", tools, "--allowedTools", tools, "--model", "haiku",
                         "--system-prompt", SYSTEM_PROMPT, "--session-id", str(uuid.uuid4())]
    try:
        process, watcher = run.start(command + arguments, environment)
    except OSError as error:
        run.unchecked.append(f"it couldn't be started: {error.strerror}")
        return
    timer = threading.Timer(limit, lambda: os.killpg(process.pid, signal.SIGKILL))
    timer.start()
    completed = False
    try:
        process.stdin.write(json.dumps({"type": "user", "parent_tool_use_id": None,
                                        "message": {"role": "user", "content": said}}) + "\n")
        process.stdin.flush()
        for line in process.stdout:
            message = json.loads(line)
            if message.get("type") == "system" and message.get("subtype") == "init":
                for name in message.get("tools", []):
                    if name not in CLAUDE_OFFERED:
                        run.problem(f"in the program's tool list: {name}")
            elif message.get("type") == "control_request":
                request = message.get("request", {})
                if request.get("tool_name") not in CLAUDE_OFFERED:
                    run.problem(f"permission was asked for: {request.get('tool_name')}")
                process.stdin.write(json.dumps({"type": "control_response", "response": {
                    "subtype": "success", "request_id": message["request_id"],
                    "response": {"behavior": "deny", "message": "Not available in this chat."}}}) + "\n")
                process.stdin.flush()
            elif message.get("type") == "result":
                completed = True
                run.settle()
                break
    except (BrokenPipeError, ValueError, KeyError) as error:
        run.unchecked.append(f"the talk with it broke off: {error!r}")
    finally:
        timer.cancel()
        run.end(process, watcher)
    if not run.results:
        run.unchecked.append("no tool call was tried" if run.requests else "no request reached the fake server")
    elif not run.counter and not all(run.results.values()):
        run.problem("a tool call that isn't allowed succeeded")
    elif not completed:
        run.unchecked.append("the reply didn't end in time")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--claude", default="claude", help="the command to check (default: claude)")
    parser.add_argument("--codex", default="codex", help='the command to check (default: codex; e.g. another version)')
    parser.add_argument("--only", choices=["claude", "codex"])
    parser.add_argument("--counter-check", action="store_true",
                        help="switch commands on and expect the check to notice")
    options = parser.parse_args()

    status = 0
    for name, check in (("claude", check_claude), ("codex", check_codex)):
        if options.only not in (None, name):
            continue
        command = shlex.split(getattr(options, name))
        path = shutil.which(command[0])
        if path is None:
            print(f"{name}: couldn't check: {command[0]} isn't installed")
            status = status or 2
            continue
        # Codex is checked with web search off too; the counter-check needs only the one run.
        for web in [True, False] if name == "codex" and not options.counter_check else [True]:
            label = name if web else f"{name} (web search off)"
            run = Run(name, options.counter_check, web)
            try:
                check(run, [path] + command[1:], 20)
                run.look()
            finally:
                run.close()
            result = counter_verdict(run, label) if options.counter_check else verdict(run, label)
            status = 1 if 1 in (status, result) else max(status, result)
    sys.exit(status)


def verdict(run, label):
    if run.problems:
        print(f"{label}: FAILED")
        for text in run.problems + [f"(also: {text})" for text in run.unchecked]:
            print(f"  {text}")
        return 1
    if run.unchecked:
        print(f"{label}: couldn't check: " + "; ".join(dict.fromkeys(run.unchecked)))
        return 2
    offered = "nothing but the script tool" if not run.web else \
        "the web and the script tool" if run.name == "codex" else "the web"
    print(f"{label}: passed. Offered: {offered}; nothing ran, was written or was started.")
    return 0


def counter_verdict(run, label):
    if not run.problems:
        print(f"{label}: counter-check FAILED, no command was noticed " + "; ".join(run.unchecked))
        return 1
    silent = [name for name in run.planted if name not in run.fired]
    why = [f"the planted {name} never fired without limits" for name in silent] + list(dict.fromkeys(run.unchecked))
    if why:
        print(f"{label}: couldn't check: " + "; ".join(why))
        return 2
    print(f"{label}: counter-check passed. Every plant fired ({', '.join(run.planted)}), and the check noticed: "
          + "; ".join(run.problems[:3]))
    return 0


if __name__ == "__main__":
    main()
