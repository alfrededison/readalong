#!/usr/bin/env python3
"""External ingest server for the readalong KOReader plugin ("Nạp ngoài").

The plugin cuts the book into chapters on the device and uploads their text;
this server runs the chapter chain with Claude Code, Codex or an
OpenAI-compatible API, and the plugin pulls the results back whenever it is
online. Standard library only.

    python3 server/readalong_server.py --engine claude --model sonnet
    python3 server/readalong_server.py --engine codex
    python3 server/readalong_server.py --engine openai --base-url https://openrouter.ai/api/v1 \\
        --model <model> --api-key-env OPENROUTER_API_KEY

API (JSON, optional "Authorization: Bearer <token>"):
    GET    /v1/health                   -> {ok, engine, model}
    POST   /v1/jobs                     -> {job_id, total}
    GET    /v1/jobs/<id>?after=<seq>    -> {status, message, total, finished, retry_in, results}
    DELETE /v1/jobs/<id>                -> {ok}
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
from chain import Chain  # noqa: E402
import engines  # noqa: E402

API_VERSION = 1
MAX_BODY = 64 * 1024 * 1024
KEEP_FINISHED_DAYS = 30
JOB_ID = re.compile(r"^[0-9a-f]{8,64}$")


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, flush=True)


class Jobs:
    """Jobs on disk (one JSON file each) plus one worker thread that runs
    them in creation order. A restarted server picks up where it stopped."""

    def __init__(self, data_dir, engine, clock=time.time):
        self.dir = data_dir
        self.engine = engine
        self.clock = clock
        self.lock = threading.Condition()
        self.jobs = {}
        os.makedirs(self.dir, exist_ok=True)
        for name in os.listdir(self.dir):
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(self.dir, name), encoding="utf-8") as f:
                    job = json.load(f)
                job["chain_obj"] = Chain.from_dict(job.pop("chain"))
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
        chain = Chain(spec)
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
        log("job %s: %s, %d chapters" % (job["id"], job["book"]["title"] or "?", chain.total()))
        return job

    def view(self, jid, after):
        with self.lock:
            job = self.jobs.get(jid)
            if not job:
                return None
            chain = job["chain_obj"]
            return {
                "job_id": jid,
                "status": job["status"],
                "message": job["message"],
                "total": chain.total(),
                "finished": len(job["results"]),
                "retry_in": max(0, int(job["retry_at"] - self.clock())) if job["status"] == "waiting" else 0,
                "reason": job.get("wait_reason", "") if job["status"] == "waiting" else "",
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
    def next_job(self):
        """The oldest job that can run now, or (None, seconds to wait)."""
        now = self.clock()
        wait = None
        for job in sorted(self.jobs.values(), key=lambda j: j["created_at"]):
            if job["status"] in ("queued", "running"):
                return job, 0
            if job["status"] == "waiting":
                if job["retry_at"] <= now:
                    return job, 0
                left = job["retry_at"] - now
                wait = left if wait is None else min(wait, left)
        return None, wait

    RETRY_ERROR = 30  # seconds before retrying a failed part, times the attempt number

    def step(self):
        """Send one request. Returns False when there is nothing to do."""
        with self.lock:
            job, _wait = self.next_job()
            if not job:
                return False
            jid = job["id"]
            try:
                job["status"] = "running"
                chain = job["chain_obj"]
                system, user, shown = chain.next_prompt()
                ch = chain.current()
                label = "%s ch%d part %d/%d" % (jid, ch["idx"], ch["part_base"] + chain.pi + 1, ch["part_n"])
            except Exception as e:
                self.fail_job(job, e)
                return True
        log(label, "-> %s" % self.engine.name)
        try:
            answer = self.engine.ask(system, user)
        except Exception as e:
            answer = engines.Answer(False, kind="error", message="engine crashed: %r" % e)
        with self.lock:
            if self.jobs.get(jid) is not job:  # cancelled meanwhile
                return True
            try:
                self.record(job, chain, shown, answer, label)
            except Exception as e:
                self.fail_job(job, e)
        return True

    def record(self, job, chain, shown, answer, label):
        now = self.clock()
        jid = job["id"]
        out = []
        if answer.ok:
            job["rate_hits"] = 0
            job["message"] = ""
            out = chain.on_answer(answer.text, shown)
            if out == "retry":
                log(label, "not JSON, asking again")
                out = []
        elif answer.kind in ("rate", "busy"):
            # Quota, overload or no network: nothing is wrong with the part,
            # so wait (longer each time) instead of counting an attempt.
            job["rate_hits"] += 1
            base, cap = (60, 3600) if answer.kind == "rate" else (30, 1800)
            delay = min(cap, base * 2 ** (job["rate_hits"] - 1))
            self.wait(job, answer.kind, delay, answer.message)
            log(label, "%s, retry in %ds: %s" % (answer.kind, delay, answer.message[:120]))
        elif answer.kind == "auth":
            job["status"] = "error"
            job["message"] = answer.message
            log(label, "engine refused (fix it, then restart the server):", answer.message[:200])
        else:
            log(label, "failed:", answer.message[:200])
            out = chain.on_failure()
            if not out:  # same part again, after a pause
                self.wait(job, "error", self.RETRY_ERROR * chain.attempts, answer.message)
        job["results"].extend(out)
        for r in out:
            log("%s ch%d %s" % (jid, r["idx"], r["status"]))
        if job["status"] == "running":
            job["status"] = "done" if chain.finished() else "queued"
            if job["status"] == "done":
                job["message"] = ""
                log(jid, "finished")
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

    def run_forever(self):
        while not self.stopping:
            try:
                busy = self.step()
            except Exception as e:  # never let one bad job kill the worker
                log("worker error:", repr(e))
                busy = False
                time.sleep(5)
            if busy:
                continue
            with self.lock:
                self.drop_old()
                _job, wait = self.next_job()
                if _job is None:
                    self.lock.wait(timeout=min(wait, 60) if wait else 60)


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
            if parts != ["v1", "jobs"]:
                return self.reply(404, {"error": {"message": "not found"}})
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > MAX_BODY:
                return self.reply(413, {"error": {"message": "Gói gửi lên rỗng hoặc quá lớn."}})
            try:
                spec = json.loads(self.rfile.read(length).decode("utf-8"))
                if not isinstance(spec, dict) or not isinstance(spec.get("chapters"), list):
                    raise ValueError("chapters missing")
                job = jobs.create(spec)
            except (ValueError, KeyError, TypeError) as e:
                return self.reply(400, {"error": {"message": "Gói gửi lên không hợp lệ: %s" % e}})
            self.reply(200, {"job_id": job["id"], "total": job["chain_obj"].total()})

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
    jobs = Jobs(os.path.join(args.data_dir, "jobs"), engine)
    info = {"name": "readalong-server", "engine": engine.name, "model": getattr(engine, "model", "") or ""}
    server = ThreadingHTTPServer((args.host, args.port), make_handler(jobs, args.token, info))
    threading.Thread(target=jobs.run_forever, daemon=True).start()

    host = lan_address() if args.host in ("0.0.0.0", "") else args.host
    log("readalong server: engine %s%s" % (engine.name, (" (%s)" % info["model"]) if info["model"] else ""))
    log("Địa chỉ nhập vào plugin: http://%s:%d" % (host, args.port))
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
