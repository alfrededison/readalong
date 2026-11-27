#!/usr/bin/env python3
"""External ingest server for the readalong KOReader plugin ("Nạp ngoài").

The plugin cuts the book into chapters on the device and uploads their text;
this server runs the chapter chain with Claude Code, Codex or an
OpenAI-compatible API, and the plugin pulls the results back whenever it is
online. Standard library only.

    python3 server/readalong_server.py --engine claude --model sonnet
    python3 server/readalong_server.py --engine codex
    python3 server/readalong_server.py --engine claude --parallel 4   # two passes, 4 at once
    python3 server/readalong_server.py --engine openai --base-url https://openrouter.ai/api/v1 \\
        --model <model> --api-key-env OPENROUTER_API_KEY

API (JSON, optional "Authorization: Bearer <token>"):
    GET    /v1/health                   -> {ok, engine, model}
    POST   /v1/jobs                     -> {job_id, total}
    GET    /v1/jobs/<id>?after=<seq>    -> {status, message, total, finished, retry_in, results}
    DELETE /v1/jobs/<id>                -> {ok}
    POST   /v1/chat/completions         -> OpenAI-style answer from the server's engine, so the
                                           plugin's custom provider can use it for everything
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

API_VERSION = 1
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


class Jobs:
    """Jobs on disk (one JSON file each) plus worker threads that send their
    requests, oldest job first. A restarted server picks up where it stopped.

    With parallel > 1 new jobs use the two-pass ParallelChain and up to that
    many requests are out at once (also across books); with 1 they use the
    sequential Chain, one request at a time."""

    def __init__(self, data_dir, engine, clock=time.time, parallel=1):
        self.dir = data_dir
        self.engine = engine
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
        log("job %s: %s, %d chapters%s" % (job["id"], job["book"]["title"] or "?", chain.total(),
                                          ", two passes" if chain.kind == "parallel" else ""))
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
        log(label, "-> %s" % self.engine.name)
        try:
            with self.slots:
                answer = self.engine.ask(task["system"], task["user"])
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


def chat_error(engine_name, answer):
    return {"error": {"message": "%s: %s" % (engine_name, answer.message or answer.kind),
                      "type": answer.kind}}


def make_handler(jobs, token, info):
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
                return self.reply(200, dict(info, ok=True, api=API_VERSION))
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
                if chat:
                    system, user = chat_prompt(body)
                else:
                    if not isinstance(body, dict) or not isinstance(body.get("chapters"), list):
                        raise ValueError("chapters missing")
                    job = jobs.create(body)
            except (ValueError, KeyError, TypeError) as e:
                return self.reply(400, {"error": {"message": "Gói gửi lên không hợp lệ: %s" % e}})
            if chat:
                return self.chat(system, user)
            self.reply(200, {"job_id": job["id"], "total": job["chain_obj"].total()})

        def chat(self, system, user):
            engine = jobs.engine
            model = info.get("model") or engine.name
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

            log("chat -> %s (%d chars)" % (engine.name, len(system) + len(user)))
            threading.Thread(target=call, daemon=True).start()
            if done.wait(CHAT_HOLD):
                answer = box["answer"]
                if answer.ok:
                    return self.reply(200, chat_completion(answer.text, model))
                log("chat failed (%s): %s" % (answer.kind, answer.message[:200]))
                return self.reply(CHAT_STATUS.get(answer.kind, 502), chat_error(engine.name, answer))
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
                    obj = chat_error(engine.name, answer)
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


def build_engine(args):
    if args.engine == "claude":
        return engines.ClaudeEngine(args.model, args.engine_arg)
    if args.engine == "codex":
        return engines.CodexEngine(args.model, args.engine_arg)
    if args.engine == "openai":
        if not args.base_url or not args.model:
            sys.exit("--engine openai needs --base-url and --model")
        key = os.environ.get(args.api_key_env, "") if args.api_key_env else ""
        return engines.OpenAIEngine(args.base_url, args.model, key)
    return engines.MockEngine(delay=args.mock_delay)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Ingest server for the readalong KOReader plugin.")
    ap.add_argument("--engine", choices=["claude", "codex", "openai", "mock"], default="claude")
    ap.add_argument("--model", default="", help="model name passed to the engine (default: the CLI's own)")
    ap.add_argument("--engine-arg", action="append", default=[],
                    help="extra argument for the claude/codex command line (repeatable)")
    ap.add_argument("--base-url", default="", help="openai engine: API base URL")
    ap.add_argument("--api-key-env", default="", help="openai engine: environment variable holding the key")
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

    args.token = ensure_token(args)
    engine = build_engine(args)
    jobs = Jobs(os.path.join(args.data_dir, "jobs"), engine, parallel=args.parallel)
    info = {"name": "readalong-server", "engine": engine.name, "model": getattr(engine, "model", "") or ""}
    server = ThreadingHTTPServer((args.host, args.port), make_handler(jobs, args.token, info))
    threading.Thread(target=jobs.run_forever, daemon=True).start()

    host = lan_address() if args.host in ("0.0.0.0", "") else args.host
    log("readalong server: engine %s%s, %s" % (
        engine.name, (" (%s)" % info["model"]) if info["model"] else "",
        "two passes, %d requests at once" % jobs.parallel if jobs.parallel > 1 else "one request at a time"))
    log("Địa chỉ nhập vào plugin: http://%s:%d" % (host, args.port))
    log("Hoặc dùng làm nhà cung cấp tùy chỉnh: địa chỉ http://%s:%d/v1, API key là mã truy cập"
        % (host, args.port))
    if args.token:
        log("Mã truy cập nhập vào plugin: %s" % args.token)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        jobs.stopping = True
        server.server_close()


if __name__ == "__main__":
    main()
