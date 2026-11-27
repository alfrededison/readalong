"""Model back ends for the ingest server.

Each engine answers one (system, user) prompt and returns an Answer. kind
tells the job runner what to do on failure: "rate" (quota) and "busy"
(overload, network, timeout) wait and retry later, "auth" stops the job until
the server is fixed, "error" counts as a failed attempt for the part.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import urllib.error
import urllib.request


class Answer:
    def __init__(self, ok, text="", kind="", message=""):
        self.ok, self.text, self.kind, self.message = ok, text, kind, message

    def __repr__(self):
        return "Answer(%r, kind=%r, message=%r)" % (self.ok, self.kind, self.message[:80])


def classify(message):
    m = message.lower()
    if re.search(r"usage limit|rate.?limit|hit your limit|limit reached|quota|too many requests|\b429\b", m):
        return "rate"
    if re.search(r"not logged in|log ?in|authenticat|unauthori[sz]ed|invalid api key|\b401\b|\b403\b"
                 r"|not supported when using", m):
        return "auth"
    if re.search(r"overload|\b5\d\d\b|timed? ?out|timeout|temporar|unavailable|connection|network"
                 r"|econn|getaddrinfo|name resolution|reset by peer|high demand", m):
        return "busy"
    return "error"


class CliEngine:
    """Runs a CLI in an empty scratch directory, so it sees no project files,
    CLAUDE.md or AGENTS.md, and its tools have nothing to work on."""
    timeout = 900

    def __init__(self, model="", extra_args=()):
        self.model = model
        self.extra_args = list(extra_args)

    def run_cli(self, cmd, stdin_text):
        workdir = tempfile.mkdtemp(prefix="readalong-")
        try:
            try:
                proc = subprocess.run(cmd(workdir), input=stdin_text.encode("utf-8"), cwd=workdir,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      timeout=self.timeout)
            except subprocess.TimeoutExpired:
                return None, "", "timeout after %ds" % self.timeout, workdir
            except FileNotFoundError as e:
                return None, "", "command not found: %s" % e.filename, workdir
            return (proc.returncode, proc.stdout.decode("utf-8", "replace"),
                    proc.stderr.decode("utf-8", "replace"), workdir)
        except Exception:
            shutil.rmtree(workdir, ignore_errors=True)
            raise


class ClaudeEngine(CliEngine):
    """Claude Code in print mode, signed in with the user's Claude plan."""
    name = "claude"
    # Claude Code has no command that lists models; these aliases follow the
    # latest model of each family.
    ALIASES = ["fable", "opus", "sonnet", "haiku"]

    @staticmethod
    def list_models():
        return list(ClaudeEngine.ALIASES) if shutil.which("claude") else []

    def ask(self, system, user):
        def cmd(_workdir):
            c = ["claude", "-p", "--output-format", "json", "--system-prompt", system,
                 "--tools", "", "--no-session-persistence", "--setting-sources", "",
                 "--strict-mcp-config", "--disable-slash-commands"]
            if self.model:
                c += ["--model", self.model]
            return c + self.extra_args
        code, out, err, workdir = self.run_cli(cmd, user)
        shutil.rmtree(workdir, ignore_errors=True)
        if code is None:
            return Answer(False, kind=classify(err) if "not found" not in err else "auth", message=err)
        try:
            data = json.loads(out)
        except ValueError:
            data = None
        if isinstance(data, dict):
            text = data.get("result") if isinstance(data.get("result"), str) else ""
            if not data.get("is_error") and code == 0 and text:
                return Answer(True, text)
            msg = text or str(data.get("subtype") or "") or err
            return Answer(False, kind=classify(msg), message=msg.strip()[:500])
        msg = (err or out).strip()[:500] or "claude exited with code %s" % code
        return Answer(False, kind=classify(msg), message=msg)


class CodexEngine(CliEngine):
    """Codex CLI (codex exec), signed in with the user's ChatGPT account.
    The user's config.toml is skipped: its model or MCP servers may not suit
    a ChatGPT sign-in."""
    name = "codex"

    @staticmethod
    def list_models():
        """Slugs the account's model picker shows, best first, from the
        catalog `codex debug models` prints."""
        if not shutil.which("codex"):
            return []
        workdir = tempfile.mkdtemp(prefix="readalong-")
        try:
            proc = subprocess.run(["codex", "debug", "models"], cwd=workdir, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
            data = json.loads(proc.stdout.decode("utf-8", "replace"))
        finally:
            shutil.rmtree(workdir, ignore_errors=True)
        models = data.get("models") if isinstance(data, dict) else data
        listed = [m for m in models or [] if isinstance(m, dict) and m.get("visibility") == "list"
                  and isinstance(m.get("slug"), str)]
        listed.sort(key=lambda m: m.get("priority") if isinstance(m.get("priority"), (int, float)) else 1e9)
        return [m["slug"] for m in listed]

    def ask(self, system, user):
        def cmd(workdir):
            c = ["codex", "exec", "--ignore-user-config", "--skip-git-repo-check", "--ephemeral",
                 "--sandbox", "read-only", "--color", "never", "-C", workdir,
                 "-o", os.path.join(workdir, "answer.txt")]
            if self.model:
                c += ["-m", self.model]
            return c + self.extra_args + ["-"]
        code, out, err, workdir = self.run_cli(cmd, system + "\n\n" + user)
        try:
            if code is None:
                return Answer(False, kind=classify(err) if "not found" not in err else "auth", message=err)
            answer_path = os.path.join(workdir, "answer.txt")
            text = ""
            if os.path.exists(answer_path):
                with open(answer_path, encoding="utf-8", errors="replace") as f:
                    text = f.read()
            if code == 0 and text.strip():
                return Answer(True, text)
            errors = [l for l in (out + "\n" + err).splitlines() if "ERROR" in l or "error" in l.lower()]
            msg = (errors[-1] if errors else (err or out).strip()[-500:]) or "codex exited with code %s" % code
            return Answer(False, kind=classify(msg), message=msg.strip()[:500])
        finally:
            shutil.rmtree(workdir, ignore_errors=True)


class OpenAIEngine:
    """Any OpenAI-compatible /chat/completions endpoint with an API key."""
    name = "openai"
    timeout = 300

    def __init__(self, base_url, model, api_key="", json_mode=True):
        self.base_url = base_url.rstrip("/")
        self.model = model
        self.api_key = api_key
        self.json_mode = json_mode

    def list_models(self):
        """Model ids from GET <base>/models. Raises on any failure."""
        req = urllib.request.Request(self.base_url + "/models")
        if self.api_key:
            req.add_header("Authorization", "Bearer " + self.api_key)
        with urllib.request.urlopen(req, timeout=20) as r:
            data = json.loads(r.read().decode("utf-8"))
        items = data.get("data") if isinstance(data, dict) else None
        if not isinstance(items, list):
            raise ValueError("no model list in the answer")
        return [m["id"] for m in items if isinstance(m, dict) and isinstance(m.get("id"), str)]

    def ask(self, system, user):
        payload = {"model": self.model,
                   "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
        if self.json_mode:
            payload["response_format"] = {"type": "json_object"}
        req = urllib.request.Request(self.base_url + "/chat/completions", method="POST",
                                     data=json.dumps(payload).encode("utf-8"))
        req.add_header("Content-Type", "application/json")
        if self.api_key:
            req.add_header("Authorization", "Bearer " + self.api_key)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                data = json.loads(r.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", "replace")[:500]
            if e.code == 429:
                kind = "rate"
            elif e.code in (401, 402, 403):
                kind = "auth"
            elif e.code == 408 or e.code >= 500:
                kind = "busy"
            else:
                kind = "error"
            if e.code == 400 and self.json_mode and "response_format" in body:
                self.json_mode = False
            return Answer(False, kind=kind, message="HTTP %d: %s" % (e.code, body))
        except (urllib.error.URLError, socket.timeout, TimeoutError, ConnectionError) as e:
            return Answer(False, kind="busy", message=str(e)[:500])
        except Exception as e:  # bad JSON and the like
            return Answer(False, kind="error", message=str(e)[:500])
        try:
            content = data["choices"][0]["message"]["content"]
        except (KeyError, IndexError, TypeError):
            content = None
        if isinstance(content, list):
            content = "".join(p.get("text", "") for p in content if isinstance(p, dict))
        if not content:
            return Answer(False, kind="error", message="empty answer")
        return Answer(True, content)


class MockEngine:
    """Deterministic answers for tests and on-device trials: a setup quoting a
    line ~60% into the part and a payoff for the first open thread."""
    name = "mock"

    def __init__(self, delay=0.0, model=""):
        self.delay = delay
        self.model = model
        self.calls = []
        self.script = []  # optional queued Answers, consumed before the default

    def ask(self, system, user):
        import time
        self.calls.append((system, user))
        if self.delay:
            time.sleep(self.delay)
        if self.script:
            return self.script.pop(0)
        m = re.search(r"Chương: (.*?)(?: \(đoạn.*)?\n<<<\n(.*)\n>>>", user, re.S)
        title, part = (m.group(1), m.group(2)) if m else ("?", "")
        lines = [l for l in part.split("\n") if len(l.split()) >= 8]
        out = {"summary": "[mock] %s: %d từ trong đoạn này." % (title, len(part.split())),
               "entities": [{"name": "Hệ thống", "kind": "concept", "note": "Xuất hiện trong %s." % title}],
               "setups": [], "payoffs": []}
        if lines:
            quote = " ".join(lines[int(len(lines) * 0.6)].split()[:10])
            out["setups"].append({"text": "[mock] Điểm để ngỏ trong %s" % title, "quote": quote})
        tid = re.search(r"thread_id (\d+)[ :]", user)
        if tid:
            out["payoffs"].append({"thread_id": int(tid.group(1)),
                                   "text": "[mock] Được giải đáp trong %s." % title, "quote": "không có"})
        return Answer(True, json.dumps(out, ensure_ascii=False))
