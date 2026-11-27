#!/usr/bin/env python3
"""External ingest server for the readalong KOReader plugin ("Nạp ngoài").

The plugin cuts the book into chapters on the device and uploads their text;
this server runs the chapter chain with Claude Code, Codex or an
OpenAI-compatible API, and the plugin pulls the results back whenever it is
online. Standard library only.

Each request picks its engine and model as "engine" or "engine:model":
claude:sonnet, codex:gpt-6-luna, or <provider>:<model> for an API declared
with --provider. Requests without one use --default.

    python3 server/readalong_server.py --default claude:sonnet
    python3 server/readalong_server.py --parallel 4   # two passes, 4 requests at once
    python3 server/readalong_server.py --default claude:sonnet \\
        --provider openrouter=https://openrouter.ai/api/v1,OPENROUTER_API_KEY

API (JSON, optional "Authorization: Bearer <token>"):
    GET    /v1/health                   -> {ok, api, default, engines}
    GET    /v1/models                   -> OpenAI-style model list ("engine:model" ids)
    POST   /v1/jobs                     -> {job_id, total}  (optional "model")
    GET    /v1/jobs/<id>?after=<seq>    -> {status, message, total, finished, retry_in, results}
    DELETE /v1/jobs/<id>                -> {ok}
    POST   /v1/chat/completions         -> OpenAI-style answer, so the plugin's custom
                                           provider can use the server for everything
"""
import argparse
import hmac
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from chain import Chain, ParallelChain, load_chain  # noqa: E402
import engines  # noqa: E402

API_VERSION = 2
MAX_BODY = 64 * 1024 * 1024
KEEP_FINISHED_DAYS = 30
JOB_ID = re.compile(r"^[0-9a-f]{8,64}$")
# KOReader gives up on a socket after 60 s without a byte, and a chapter often
# takes longer through a CLI. A chat answer not ready after CHAT_HOLD seconds
# gets a 200 and a space every CHAT_KEEPALIVE seconds until it is.
CHAT_HOLD = 20
CHAT_KEEPALIVE = 15
# Engine failure kind -> HTTP status the plugin reacts to the same way.
CHAT_STATUS = {"rate": 429, "auth": 403, "busy": 503, "error": 502}


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, flush=True)


# A model name goes on a CLI command line: it must not look like a flag
# (matched with fullmatch, so no trailing newline slips through either).
MODEL_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/:-]{0,99}")
PROVIDER_NAME = re.compile(r"[a-z0-9_-]{1,32}")
MODELS_TTL = 600       # seconds a model list is reused
MODELS_FAIL_TTL = 60   # ... and a failed lookup, so a dead engine is not retried on every request


def cli_engines(mock_delay=0.0):
    """name -> (factory(model), lister or None) for the engines that need no setup."""
    return {
        "claude": (engines.ClaudeEngine, engines.ClaudeEngine.list_models),
        "codex": (engines.CodexEngine, engines.CodexEngine.list_models),
        "mock": (lambda model: engines.MockEngine(delay=mock_delay, model=model), None),
    }


class Registry:
    """Engines by choice, "engine" or "engine:model" (split at the first ":";
    OpenRouter models hold "/" and ":"). claude, codex and mock run without
    setup; each provider is an OpenAI-compatible API declared with --provider
    and needs a model. An empty choice means the default."""

    HIDDEN = ("mock",)

    def __init__(self, default="claude", providers=None, cli=None, clock=time.time):
        self.providers = dict(providers or {})  # name -> (base_url, api_key)
        self.cli = cli_engines() if cli is None else dict(cli)
        self.clock = clock
        self.lock = threading.Lock()
        self.cache = {}
        self.listed = {}   # engine name -> (time, [model ids], ttl)
        self.listing = {}  # engine name -> lock held while its list is fetched
        self.default = ""
        self.default = self.resolve(default)

    @classmethod
    def single(cls, engine):
        """Every request runs this one engine (tests)."""
        return cls(default=engine.name, cli={engine.name: (lambda model: engine, None)})

    def names(self):
        return [n for n in self.cli if n not in self.HIDDEN] + sorted(self.providers)

    def resolve(self, spec):
        """The normalised choice, or ValueError with a message for the reader."""
        spec = str(spec or "").strip()
        if not spec:
            if not self.default:
                raise ValueError("chưa chọn engine")
            return self.default
        name, _, model = spec.partition(":")
        if name not in self.cli and name not in self.providers:
            raise ValueError("máy chủ không có engine \"%s\" (có: %s)" % (name, ", ".join(self.names())))
        if model and not MODEL_NAME.fullmatch(model):
            raise ValueError("tên model không hợp lệ: \"%s\"" % model)
        if name in self.providers and not model:
            raise ValueError("%s cần tên model, ví dụ %s:<model>" % (name, name))
        return name + (":" + model if model else "")

    def get(self, spec):
        spec = self.resolve(spec)
        with self.lock:
            engine = self.cache.get(spec)
            if engine is None:
                name, _, model = spec.partition(":")
                if name in self.providers:
                    url, key = self.providers[name]
                    engine = engines.OpenAIEngine(url, model, key)
                else:
                    engine = self.cli[name][0](model)
                self.cache[spec] = engine  # keeps what an engine learnt (json_mode)
        return engine

    def models(self):
        """[(id, engine name)] for every engine that can list its models.
        Engines are asked at once, so the slowest one sets the wait."""
        names = self.names()
        found = {}

        def fetch(name):
            found[name] = self.list_models(name)
        threads = [threading.Thread(target=fetch, args=(n,), daemon=True) for n in names]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        return [(name + ":" + m, name) for name in names for m in found.get(name, [])]

    def list_models(self, name):
        with self.lock:
            busy = self.listing.setdefault(name, threading.Lock())
        with busy:  # a second request waits for the lookup in progress and reuses it
            now = self.clock()
            with self.lock:
                hit = self.listed.get(name)
            if hit and now - hit[0] < hit[2]:
                return hit[1]
            try:
                if name in self.providers:
                    url, key = self.providers[name]
                    ids = engines.OpenAIEngine(url, "", key).list_models()
                else:
                    lister = self.cli[name][1]
                    ids = lister() if lister else []
                ids, ttl = [m for m in ids if MODEL_NAME.fullmatch(m)], MODELS_TTL
            except Exception as e:  # one engine down must not hide the others
                log("cannot list %s models: %r" % (name, e))
                ids, ttl = [], MODELS_FAIL_TTL
            with self.lock:
                self.listed[name] = (now, ids, ttl)
            return ids


class Jobs:
    """Jobs on disk (one JSON file each) plus worker threads that send their
    requests, oldest job first. A restarted server picks up where it stopped.

    With parallel > 1 new jobs use the two-pass ParallelChain and up to that
    many requests are out at once (also across books); with 1 they use the
    sequential Chain, one request at a time."""

    def __init__(self, data_dir, registry, clock=time.time, parallel=1):
        self.dir = data_dir
        self.registry = registry
        self.clock = clock
        self.parallel = max(1, int(parallel))
        # Engine calls at once, shared by job workers and chat requests.
        self.slots = threading.BoundedSemaphore(self.parallel)
        self.lock = threading.Condition()
        self.jobs = {}
        os.makedirs(self.dir, exist_ok=True)
        for name in os.listdir(self.dir):
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(self.dir, name), encoding="utf-8") as f:
                    job = json.load(f)
                job["chain_obj"] = load_chain(job.pop("chain"))
            except Exception as e:
                log("skipping unreadable job file", name, e)
                continue
            if job["status"] in ("running", "error"):
                job["status"] = "queued"  # restarted: try again
            self.jobs[job["id"]] = job
        self.stopping = False

    # Persistence -------------------------------------------------------------
    def save(self, job):
        data = {k: v for k, v in job.items() if k != "chain_obj"}
        data["chain"] = job["chain_obj"].to_dict()
        path = os.path.join(self.dir, job["id"] + ".json")
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
        os.replace(tmp, path)

    def drop_old(self):
        cutoff = self.clock() - KEEP_FINISHED_DAYS * 86400
        for jid, job in list(self.jobs.items()):
            if job["status"] == "done" and job["updated_at"] < cutoff:
                self.delete(jid)

    # API -----------------------------------------------------------------------
    def create(self, spec):
        model = self.registry.resolve(spec.get("model"))
        chain = ParallelChain(spec) if self.parallel > 1 else Chain(spec)
        book = spec.get("book") or {}
        key = str(spec.get("client_key") or "")
        with self.lock:
            # A retried upload (lost response) must not start a second job.
            for job in self.jobs.values():
                if key and job.get("client_key") == key:
                    return job
            now = self.clock()
            job = {
                "id": secrets.token_hex(8),
                "client_key": key,
                "model": model,
                "book": {"hash": str(book.get("hash") or ""), "title": str(book.get("title") or "")},
                "status": "queued" if chain.total() > 0 else "done",
                "message": "",
                "retry_at": 0,
                "rate_hits": 0,
                "created_at": now,
                "updated_at": now,
                "results": [],
                "chain_obj": chain,
            }
            self.jobs[job["id"]] = job
            self.save(job)
            self.lock.notify_all()
        log("job %s: %s, %d chapters with %s%s" % (job["id"], job["book"]["title"] or "?", chain.total(),
                                                  model, ", two passes" if chain.kind == "parallel" else ""))
        return job

    def view(self, jid, after):
        with self.lock:
            job = self.jobs.get(jid)
            if not job:
                return None
            chain = job["chain_obj"]
            now = self.clock()
            status, reason, retry_in = job["status"], "", 0
            if status == "waiting":
                reason = job.get("wait_reason", "")
                retry_in = max(0, int(job["retry_at"] - now))
            elif status in ("queued", "running") and chain.running() == 0 and chain.wait_hint(now) > 0:
                # Only a pause after failed requests holds it back.
                status, reason, retry_in = "waiting", "error", int(chain.wait_hint(now))
            return {
                "job_id": jid,
                "status": status,
                "message": job["message"],
                "total": chain.total(),
                "finished": len(job["results"]),
                "retry_in": retry_in,
                "reason": reason,
                "results": [r for r in job["results"] if r["seq"] > after],
            }

    def delete(self, jid):
        with self.lock:
            job = self.jobs.pop(jid, None)
            if not job:
                return False
            job["status"] = "cancelled"
            try:
                os.remove(os.path.join(self.dir, jid + ".json"))
            except FileNotFoundError:
                pass
        return True

    # Worker ------------------------------------------------------------------------
    def next_work(self):
        """(job, task) for the oldest job with a request to send now, or
        (None, seconds until one may be ready, or None)."""
        now = self.clock()
        wait = None
        for job in sorted(self.jobs.values(), key=lambda j: j["created_at"]):
            if job["status"] in ("done", "error"):
                continue
            if job["status"] == "waiting" and job["retry_at"] > now:
                left = job["retry_at"] - now
            else:
                try:
                    task = job["chain_obj"].next_task(now)
                except Exception as e:
                    # Broken job state: stop this job, let the others run.
                    self.fail_job(job, e)
                    continue
                if task:
                    return job, task
                left = job["chain_obj"].wait_hint(now)
            if left > 0:
                wait = left if wait is None else min(wait, left)
        return None, wait

    def take(self, job, task):
        """Mark a handed-out task as running (lock held). Returns its label."""
        job["status"] = "running"
        return "%s %s" % (job["id"], task["label"])

    def run(self, job, task, label):
        """Send one request and record the answer (lock not held)."""
        chain = job["chain_obj"]
        # Jobs from before engine choice have no model: the default runs them.
        model = job.get("model") or ""
        log(label, "-> %s" % (model or self.registry.default))
        try:
            engine = self.registry.get(model)
        except ValueError as e:  # e.g. its provider is gone after a restart
            answer = engines.Answer(False, kind="auth", message=str(e))
        else:
            try:
                with self.slots:
                    answer = engine.ask(task["system"], task["user"])
            except Exception as e:
                answer = engines.Answer(False, kind="error", message="engine crashed: %r" % e)
        with self.lock:
            if self.jobs.get(job["id"]) is not job:  # cancelled meanwhile
                return
            try:
                self.record(job, chain, task, answer, label)
            except Exception as e:
                self.fail_job(job, e)
            self.lock.notify_all()  # an answer can unlock work for idle workers

    def step(self):
        """Send one request. Returns False when there is nothing to send now."""
        with self.lock:
            job, task = self.next_work()
            if not job:
                return False
            label = self.take(job, task)
        self.run(job, task, label)
        return True

    def record(self, job, chain, task, answer, label):
        now = self.clock()
        jid = job["id"]
        out = []
        stopped = job["status"] in ("waiting", "error")
        if answer.ok:
            job["rate_hits"] = 0
            if not stopped:  # keep the reason a pause or a stop is showing
                job["message"] = ""
            out = chain.answer(task, answer.text)
        elif answer.kind in ("rate", "busy"):
            # Quota, overload or no network: nothing is wrong with the request,
            # so wait (longer each time) instead of counting an attempt.
            chain.release(task)
            if job["status"] == "waiting" and job["retry_at"] > now:
                # Another request of the same burst already started this pause.
                log(label, "%s, already waiting" % answer.kind)
            elif job["status"] != "error":
                job["rate_hits"] += 1
                base, cap = (60, 3600) if answer.kind == "rate" else (30, 1800)
                delay = min(cap, base * 2 ** (job["rate_hits"] - 1))
                self.wait(job, answer.kind, delay, answer.message)
                log(label, "%s, retry in %ds: %s" % (answer.kind, delay, answer.message[:120]))
        elif answer.kind == "auth":
            chain.release(task)
            job["status"] = "error"
            job["message"] = answer.message
            log(label, "engine refused (fix it, then restart the server):", answer.message[:200])
        else:
            log(label, "failed:", answer.message[:200])
            if not stopped:
                job["message"] = answer.message
            out = chain.fail(task, now)
        job["results"].extend(out)
        for r in out:
            log("%s ch%d %s" % (jid, r["idx"], r["status"]))
        if job["status"] not in ("waiting", "error"):
            if chain.finished():
                job["status"] = "done"
                job["message"] = ""
                log(jid, "finished")
            else:
                job["status"] = "running" if chain.running() else "queued"
        job["updated_at"] = now
        self.save(job)

    def wait(self, job, reason, delay, message):
        job["status"] = "waiting"
        job["wait_reason"] = reason
        job["retry_at"] = self.clock() + delay
        job["message"] = message

    def fail_job(self, job, exc):
        """A problem on the server itself (disk full, unreadable state): stop
        the job and say why, instead of retrying it silently forever."""
        job["status"] = "error"
        job["message"] = "Lỗi máy chủ: %s" % exc
        log(job["id"], "server error, job stopped (fix it, then restart the server):", repr(exc))
        try:
            self.save(job)
        except Exception:
            pass

    def work(self):
        while not self.stopping:
            try:
                with self.lock:
                    job, task = self.next_work()
                    while job is None and not self.stopping:
                        self.drop_old()
                        self.lock.wait(timeout=min(task, 60) if task else 60)
                        job, task = self.next_work()
                    if job is None:
                        return
                    label = self.take(job, task)
                self.run(job, task, label)
            except Exception as e:  # never let one bad job kill a worker
                log("worker error:", repr(e))
                time.sleep(5)

    def run_forever(self):
        for _ in range(self.parallel - 1):
            threading.Thread(target=self.work, daemon=True).start()
        self.work()


def message_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(p.get("text", "") for p in content
                       if isinstance(p, dict) and isinstance(p.get("text"), str))
    return ""


def chat_prompt(body):
    """(system, user) for an engine from an OpenAI chat request. System
    messages become the system prompt; a lone user message is the prompt as
    is, a longer conversation is written out turn by turn."""
    messages = body.get("messages") if isinstance(body, dict) else None
    if not isinstance(messages, list) or not messages:
        raise ValueError("messages missing")
    system, turns = [], []
    for m in messages:
        if not isinstance(m, dict):
            raise ValueError("bad message")
        role, text = str(m.get("role") or "user"), message_text(m.get("content"))
        if role in ("system", "developer"):
            system.append(text)
        else:
            turns.append((role, text))
    if not turns or not any(t.strip() for _, t in turns):
        raise ValueError("no user message")
    if len(turns) == 1:
        user = turns[0][1]
    else:
        user = "\n\n".join("[%s]\n%s" % (role, text) for role, text in turns)
    return "\n\n".join(system), user


def chat_completion(text, model):
    return {
        "id": "chatcmpl-" + secrets.token_hex(12),
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": text},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
    }


def chat_error(model, answer):
    return {"error": {"message": "%s: %s" % (model, answer.message or answer.kind),
                      "type": answer.kind}}


def make_handler(jobs, token):
    registry = jobs.registry

    class Handler(BaseHTTPRequestHandler):
        server_version = "readalong-server/%d" % API_VERSION

        def log_message(self, fmt, *args):
            pass

        def reply(self, code, obj):
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def authorized(self):
            if not token:
                return True
            got = self.headers.get("Authorization", "")
            if hmac.compare_digest(got.encode(), ("Bearer " + token).encode()):
                return True
            self.reply(401, {"error": {"message": "Sai mã truy cập (token) của máy chủ."}})
            return False

        def route(self):
            u = urlparse(self.path)
            parts = [p for p in u.path.split("/") if p]
            return parts, parse_qs(u.query)

        def do_GET(self):
            if not self.authorized():
                return
            parts, query = self.route()
            if parts == ["v1", "health"]:
                return self.reply(200, {"name": "readalong-server", "ok": True, "api": API_VERSION,
                                        "default": registry.default, "engines": registry.names()})
            if parts == ["v1", "models"]:
                return self.reply(200, {
                    "object": "list", "default": registry.default,
                    "data": [{"id": mid, "object": "model", "owned_by": name}
                             for mid, name in registry.models()]})
            if len(parts) == 3 and parts[:2] == ["v1", "jobs"] and JOB_ID.match(parts[2]):
                try:
                    after = int((query.get("after") or ["0"])[0])
                except ValueError:
                    after = 0
                view = jobs.view(parts[2], after)
                if view is None:
                    return self.reply(404, {"error": {"message": "Máy chủ không còn việc nạp này."}})
                return self.reply(200, view)
            self.reply(404, {"error": {"message": "not found"}})

        def do_POST(self):
            if not self.authorized():
                return
            parts, _ = self.route()
            # Also without /v1, for a base URL entered as just the address.
            chat = parts in (["v1", "chat", "completions"], ["chat", "completions"])
            if parts != ["v1", "jobs"] and not chat:
                return self.reply(404, {"error": {"message": "not found"}})
            # A web page can POST text/plain to a token-less loopback server
            # without asking first, but not JSON.
            ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if ctype != "application/json":
                return self.reply(415, {"error": {"message": "Content-Type phải là application/json."}})
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > MAX_BODY:
                return self.reply(413, {"error": {"message": "Gói gửi lên rỗng hoặc quá lớn."}})
            try:
                body = json.loads(self.rfile.read(length).decode("utf-8"))
            except ValueError as e:
                return self.reply(400, {"error": {"message": "Gói gửi lên không hợp lệ: %s" % e}})
            try:
                model = registry.resolve(body.get("model") if isinstance(body, dict) else None)
            except ValueError as e:
                return self.reply(400, {"error": {"message": "Không dùng được model: %s." % e}})
            try:
                if chat:
                    system, user = chat_prompt(body)
                else:
                    if not isinstance(body, dict) or not isinstance(body.get("chapters"), list):
                        raise ValueError("chapters missing")
                    job = jobs.create(body)
            except (ValueError, KeyError, TypeError) as e:
                return self.reply(400, {"error": {"message": "Gói gửi lên không hợp lệ: %s" % e}})
            if chat:
                return self.chat(system, user, model)
            self.reply(200, {"job_id": job["id"], "total": job["chain_obj"].total()})

        def chat(self, system, user, model):
            engine = registry.get(model)
            box = {}
            done = threading.Event()
            gone = threading.Event()  # the reader hung up: skip the call if not started

            def call():
                try:
                    with jobs.slots:  # waits behind running chapters, like any job request
                        if gone.is_set():
                            box["answer"] = engines.Answer(False, kind="busy", message="reader hung up")
                        else:
                            box["answer"] = engine.ask(system, user)
                except Exception as e:
                    box["answer"] = engines.Answer(False, kind="error", message="engine crashed: %r" % e)
                done.set()

            log("chat -> %s (%d chars)" % (model, len(system) + len(user)))
            threading.Thread(target=call, daemon=True).start()
            if done.wait(CHAT_HOLD):
                answer = box["answer"]
                if answer.ok:
                    return self.reply(200, chat_completion(answer.text, model))
                log("chat failed (%s): %s" % (answer.kind, answer.message[:200]))
                return self.reply(CHAT_STATUS.get(answer.kind, 502), chat_error(model, answer))
            # Slow answer: commit to a 200 now and keep the line busy. JSON may
            # start with whitespace, so the spaces do not spoil the body. A late
            # failure can only be told in the body; the plugin reads its
            # error.type as the status it would have had.
            self.protocol_version = "HTTP/1.1"  # chunked needs it
            self.close_connection = True
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                while not done.wait(CHAT_KEEPALIVE):
                    self.wfile.write(b"1\r\n \r\n")
                    self.wfile.flush()
                answer = box["answer"]
                if answer.ok:
                    obj = chat_completion(answer.text, model)
                else:
                    log("chat failed (%s): %s" % (answer.kind, answer.message[:200]))
                    obj = chat_error(model, answer)
                data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.wfile.write(b"%x\r\n%s\r\n0\r\n\r\n" % (len(data), data))
                self.wfile.flush()
            except OSError:  # broken pipe, reset, or EPROTOTYPE on macOS
                gone.set()
                log("chat: the reader hung up before the answer was ready")

        def do_DELETE(self):
            if not self.authorized():
                return
            parts, _ = self.route()
            if len(parts) == 3 and parts[:2] == ["v1", "jobs"] and JOB_ID.match(parts[2]):
                return self.reply(200, {"ok": jobs.delete(parts[2])})
            self.reply(404, {"error": {"message": "not found"}})

    return Handler


def lan_address():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # no packet is sent
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def is_loopback(host):
    return host in ("127.0.0.1", "::1", "localhost")


def ensure_token(args):
    """A server reachable from the network always needs a token: without one,
    anyone on the Wi-Fi could spend the owner's plan, and a crafted "book"
    could ask the agent CLI to read local files back. Unless --token is given,
    a random one is kept in the data dir so it survives restarts."""
    if args.token or is_loopback(args.host):
        return args.token
    path = os.path.join(args.data_dir, "token")
    try:
        with open(path, encoding="utf-8") as f:
            token = f.read().strip()
    except FileNotFoundError:
        token = ""
    if not token:
        # Lowercase letters and digits: easy to type on an e-reader keyboard.
        alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
        token = "".join(secrets.choice(alphabet) for _ in range(10))
        os.makedirs(args.data_dir, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(token + "\n")
    return token


def parse_provider(text):
    """NAME=URL,ENV_VAR -> (name, url, env var)."""
    m = re.match(r"^([^=]+)=(https?://[^,\s]+),([A-Za-z_][A-Za-z0-9_]*)$", text.strip())
    if not m:
        raise ValueError("--provider %r: expected NAME=URL,ENV_VAR" % text)
    name, url, env = m.groups()
    if not PROVIDER_NAME.fullmatch(name) or name in cli_engines():
        raise ValueError("--provider %r: the name must be lowercase letters, digits, - or _ "
                         "and not claude, codex or mock" % text)
    return name, url.rstrip("/"), env


def build_registry(args):
    providers = {}
    try:
        for text in args.provider:
            name, url, env = parse_provider(text)
            if name in providers:
                raise ValueError("--provider %s given twice" % name)
            key = os.environ.get(env, "")
            if not key:
                raise ValueError("--provider %s: environment variable %s is empty" % (name, env))
            providers[name] = (url, key)
    except ValueError as e:
        sys.exit(str(e))
    try:
        return Registry(args.default, providers, cli=cli_engines(args.mock_delay))
    except ValueError as e:
        sys.exit("--default %s: %s" % (args.default, e))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Ingest server for the readalong KOReader plugin.")
    ap.add_argument("--default", default="claude",
                    help='engine for requests that name none: "engine" or "engine:model", '
                         "e.g. claude:sonnet, codex:gpt-6-luna, openrouter:<model> (default: claude)")
    ap.add_argument("--provider", action="append", default=[], metavar="NAME=URL,ENV_VAR",
                    help="an OpenAI-compatible API the plugin can pick as NAME:<model>, with its key "
                         "in ENV_VAR (repeatable)")
    ap.add_argument("--parallel", type=int, default=1,
                    help="requests at once; above 1, new jobs use two passes (more tokens, much faster)")
    ap.add_argument("--host", default="0.0.0.0", help="address to listen on (default: all, for the e-reader)")
    ap.add_argument("--port", type=int, default=8787)
    ap.add_argument("--token", default=os.environ.get("READALONG_TOKEN", ""),
                    help="access token the plugin must send (or env READALONG_TOKEN); "
                         "if unset, a random one is generated and kept in the data dir")
    ap.add_argument("--data-dir", default=os.path.expanduser("~/.readalong-server"))
    ap.add_argument("--mock-delay", type=float, default=1.0, help=argparse.SUPPRESS)
    args = ap.parse_args(argv)

    registry = build_registry(args)
    args.token = ensure_token(args)
    jobs = Jobs(os.path.join(args.data_dir, "jobs"), registry, parallel=args.parallel)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(jobs, args.token))
    threading.Thread(target=jobs.run_forever, daemon=True).start()

    host = lan_address() if args.host in ("0.0.0.0", "") else args.host
    log("readalong server: engines %s, default %s, %s" % (
        ", ".join(registry.names()), registry.default,
        "two passes, %d requests at once" % jobs.parallel if jobs.parallel > 1 else "one request at a time"))
    log("Địa chỉ nhập vào plugin: http://%s:%d" % (host, args.port))
    log("Hoặc dùng làm nhà cung cấp tùy chỉnh: địa chỉ http://%s:%d/v1, API key là mã truy cập"
        % (host, args.port))
    if args.token:
        log("Mã truy cập nhập vào plugin: %s" % args.token)
    log("Chọn model trong plugin dạng engine:model, ví dụ claude:sonnet (Cài đặt → Chọn model từ danh sách)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        jobs.stopping = True
        server.server_close()


if __name__ == "__main__":
    main()
