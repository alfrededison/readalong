"""Tests for the external ingest server (server/).

    python3 tests/test_server.py

The prompt parity test renders Prompts.chapter from the plugin (needs lupa,
like run_tests.py) and the server's chapter_messages with the same input.
"""
import json
import os
import socket
import stat
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "server"))
import chain  # noqa: E402
import engines  # noqa: E402
import readalong_server  # noqa: E402

readalong_server.log = lambda *a: None
PLUGIN = os.path.join(ROOT, "readalong.koplugin")


def lua_runtime():
    try:
        import lupa.luajit21 as lupa
    except ImportError:
        import locale
        locale.setlocale(locale.LC_ALL, "C")
        import lupa.lua51 as lupa
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    lua.execute('package.path = "%s/?.lua;" .. package.path' % PLUGIN)
    return lua


class PromptParity(unittest.TestCase):
    def test_same_prompt_as_the_plugin(self):
        lua = lua_runtime()
        prompts = lua.eval('require("readalong/prompts")')
        long_summary = "Tóm tắt dài có dấu tiếng Việt. " * 40
        cases = [
            dict(title="Một", text="Nội dung.", part_i=1, part_n=1, threads=[], previous=[], strict=None),
            dict(title="Hai", text="Đoạn giữa.\nDòng hai.", part_i=2, part_n=3,
                 threads=[(7, "Chiếc chìa khóa mở gì?"), (41, "Bí ẩn " * 80)],
                 previous=[("Một", long_summary), ("Phần 2", "Ngắn.")], strict=None),
            dict(title="", text="x", part_i=1, part_n=1, threads=[(1, "a")], previous=[], strict="json"),
        ]
        for c in cases:
            args = lua.table_from({
                "title": c["title"], "text": c["text"], "part_i": c["part_i"], "part_n": c["part_n"],
                "language": "tiếng Việt", "strict": c["strict"],
                "open_threads": lua.table_from([lua.table_from({"id": i, "setup_text": t})
                                                for i, t in c["threads"]]),
                "previous": lua.table_from([lua.table_from({"title": t, "summary": s})
                                            for t, s in c["previous"]]),
            })
            msgs = prompts.chapter(args)
            system, user = chain.chapter_messages(c["title"], c["text"], c["part_i"], c["part_n"],
                                                  c["threads"], c["previous"], "tiếng Việt", c["strict"])
            self.assertEqual(system, msgs[1].content)
            self.assertEqual(user, msgs[2].content)

    def test_truncate_matches_rautil(self):
        lua = lua_runtime()
        rautil = lua.eval('require("readalong/rautil")')
        s = "Tiếng Việt có dấu ở đây"
        for n in range(0, len(s.encode()) + 2):
            self.assertEqual(chain.truncate(s, n), rautil.truncate(s, n))


def spec(chapters, **kw):
    d = {"language": "tiếng Việt", "chapters": chapters}
    d.update(kw)
    return d


def answer(summary="S", setups=(), payoffs=(), entities=()):
    return json.dumps({"summary": summary, "entities": list(entities),
                       "setups": [{"text": t, "quote": q} for t, q in setups],
                       "payoffs": [{"thread_id": i, "text": t, "quote": "q"} for i, t in payoffs]},
                      ensure_ascii=False)


class ChainTests(unittest.TestCase):
    def test_thread_ids_and_payoffs(self):
        c = chain.Chain(spec(
            [{"idx": 2, "title": "Hai", "parts": ["p1", "p2"]}, {"idx": 3, "title": "Ba", "parts": ["p3"]}],
            open_threads=[{"id": 5, "text": "cũ"}],
            done=[{"idx": 1, "title": "Một", "summary": "Đã có."}]))
        _, user, shown = c.next_prompt()
        self.assertIn("thread_id 5: cũ", user)
        self.assertIn("- Một: Đã có.", user)
        self.assertIn("(đoạn 1/2 của chương)", user)
        # Resolves the device thread, ignores a made-up id, opens a setup.
        out = c.on_answer(answer(setups=[("mới", "q")], payoffs=[(5, "xong"), (99, "bịa")]), shown)
        self.assertEqual(out, [])
        _, user, shown = c.next_prompt()
        self.assertNotIn("thread_id 5:", user)
        self.assertIn("thread_id 6: mới", user)  # job threads are shown above client ids
        out = c.on_answer(answer(payoffs=[(6, "giải")]), shown)
        self.assertEqual(len(out), 1)
        r = out[0]
        self.assertEqual((r["idx"], r["status"], r["seq"]), (2, "done", 1))
        self.assertEqual(r["parts"][0]["payoffs"], [{"thread": ["client", 5], "text": "xong", "quote": "q"}])
        self.assertEqual(r["parts"][0]["setups"][0]["ref"], 1)
        self.assertEqual(r["parts"][1]["payoffs"][0]["thread"], ["job", 1])
        self.assertEqual(r["summary"], "S\n\nS")
        _, user, _ = c.next_prompt()
        self.assertIn("- Hai: S\n\nS", user)  # chapter 2 is now "previous" for 3
        self.assertIn("(chưa có)", user)

    def test_payoff_without_text_keeps_thread_open(self):
        c = chain.Chain(spec([{"idx": 1, "title": "A", "parts": ["p"]}], open_threads=[{"id": 3, "text": "t"}]))
        _, _, shown = c.next_prompt()
        r = c.on_answer(answer(payoffs=[(3, " ")]), shown)[0]
        self.assertEqual(r["parts"][0]["payoffs"], [])
        self.assertEqual(c.open[0]["key"], ["client", 3])

    def test_bad_json_retry_then_prose(self):
        c = chain.Chain(spec([{"idx": 1, "title": "A", "parts": ["p"]}]))
        _, _, shown = c.next_prompt()
        self.assertEqual(c.on_answer("không phải JSON", shown), "retry")
        _, user, shown = c.next_prompt()
        self.assertIn("QUAN TRỌNG", user)
        r = c.on_answer("vẫn văn xuôi", shown)[0]
        self.assertEqual(r["summary"], "vẫn văn xuôi")
        self.assertTrue(c.finished())

    def test_fenced_json_accepted(self):
        c = chain.Chain(spec([{"idx": 1, "title": "A", "parts": ["p"]}]))
        _, _, shown = c.next_prompt()
        r = c.on_answer("Đây:\n```json\n" + answer("Rào") + "\n```", shown)[0]
        self.assertEqual(r["summary"], "Rào")

    def test_failures_close_the_chapter_with_finished_parts(self):
        c = chain.Chain(spec([{"idx": 4, "title": "D", "parts": ["b", "c"], "part_base": 1, "part_n": 3,
                               "done_summaries": ["trước"]}]))
        _, user, shown = c.next_prompt()
        self.assertIn("(đoạn 2/3 của chương)", user)
        c.on_answer(answer("giữa"), shown)
        self.assertEqual(c.on_failure(), [])
        self.assertEqual(c.on_failure(), [])
        r = c.on_failure()[0]
        self.assertEqual(r["status"], "failed")
        self.assertEqual(r["summaries"], ["trước", "giữa"])
        self.assertEqual(len(r["parts"]), 1)
        self.assertTrue(c.finished())

    def test_limits_and_round_trip(self):
        c = chain.Chain(spec([{"idx": 1, "title": "A", "parts": ["p"]}, {"idx": 2, "title": "B", "parts": ["q"]}],
                             open_threads=[{"id": i, "text": "t%d" % i} for i in range(1, 46)]))
        _, user, shown = c.next_prompt()
        self.assertEqual(len(shown), chain.MAX_OPEN_THREADS)
        self.assertNotIn("thread_id 5:", user)  # the oldest are left out
        ents = [{"name": "n%d" % i, "note": "x"} for i in range(20)]
        r = c.on_answer(answer(setups=[("s%d" % i, "q") for i in range(9)], entities=ents), shown)[0]
        self.assertEqual(len(r["parts"][0]["setups"]), chain.MAX_SETUPS)
        self.assertEqual(len(r["parts"][0]["entities"]), chain.MAX_ENTITIES)
        c2 = chain.Chain.from_dict(json.loads(json.dumps(c.to_dict())))
        self.assertEqual(c2.next_prompt()[:2], c.next_prompt()[:2])


class ServerBase(unittest.TestCase):
    """A live server on a random port with the mock engine."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.engine = engines.MockEngine()
        self.jobs = readalong_server.Jobs(self.dir, readalong_server.Registry.single(self.engine))
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), readalong_server.make_handler(self.jobs, "secret"))
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.base = "http://127.0.0.1:%d" % self.httpd.server_address[1]

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()

    def http(self, method, path, body=None, token="secret", ctype="application/json"):
        req = urllib.request.Request(self.base + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
        if token:
            req.add_header("Authorization", "Bearer " + token)
        if body is not None and ctype:
            req.add_header("Content-Type", ctype)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())


class ServerTests(ServerBase):
    def test_job_lifecycle(self):
        self.assertEqual(self.http("GET", "/v1/health", token="wrong")[0], 401)
        code, info = self.http("GET", "/v1/health")
        self.assertEqual((code, info["name"], info["default"], info["api"]), (200, "readalong-server", "mock", 2))
        body = spec([{"idx": 1, "title": "A", "parts": ["Một dòng có đủ tám chữ để làm trích dẫn nhé."]},
                     {"idx": 2, "title": "B", "parts": ["x"]}], client_key="k1")
        code, created = self.http("POST", "/v1/jobs", body)
        self.assertEqual(code, 200)
        jid = created["job_id"]
        self.assertEqual(self.http("POST", "/v1/jobs", body)[1]["job_id"], jid, "same client_key, same job")
        self.assertEqual(self.http("GET", "/v1/jobs/%s" % jid)[1]["status"], "queued")
        self.assertTrue(self.jobs.step())
        view = self.http("GET", "/v1/jobs/%s?after=0" % jid)[1]
        self.assertEqual((view["finished"], len(view["results"])), (1, 1))
        self.assertTrue(self.jobs.step())
        self.assertFalse(self.jobs.step())
        view = self.http("GET", "/v1/jobs/%s?after=1" % jid)[1]
        self.assertEqual((view["status"], view["finished"], [r["seq"] for r in view["results"]]), ("done", 2, [2]))
        # Survives a restart.
        again = readalong_server.Jobs(self.dir, readalong_server.Registry.single(self.engine))
        self.assertEqual(again.view(jid, 0)["finished"], 2)
        self.assertTrue(self.http("DELETE", "/v1/jobs/%s" % jid)[1]["ok"])
        self.assertEqual(self.http("GET", "/v1/jobs/%s" % jid)[0], 404)
        self.assertEqual(os.listdir(self.dir), [])

    def test_bad_requests(self):
        self.assertEqual(self.http("POST", "/v1/jobs", {"nope": 1})[0], 400)
        self.assertEqual(self.http("POST", "/v1/jobs", {"chapters": [{"title": "no idx", "parts": ["x"]}]})[0], 400)
        self.assertEqual(self.http("GET", "/v1/jobs/../../etc")[0], 404)
        # A web page may send text/plain cross-origin without asking first.
        self.assertEqual(self.http("POST", "/v1/jobs", spec([]), ctype="text/plain")[0], 415)
        self.assertEqual(self.http("POST", "/v1/jobs", spec([]), ctype="application/json; charset=utf-8")[0], 200)
        code, created = self.http("POST", "/v1/jobs", spec([]))
        self.assertEqual(self.http("GET", "/v1/jobs/%s" % created["job_id"])[1]["status"], "done")
        code, out = self.http("POST", "/v1/jobs", spec([], model="nope:x"))
        self.assertEqual(code, 400)
        self.assertTrue(out["error"]["message"].startswith("Không dùng được model"), out)
        self.assertEqual(self.http("GET", "/v1/models"), (200, {"object": "list", "default": "mock", "data": []}))
        self.assertEqual(self.http("GET", "/v1/models", token="wrong")[0], 401)

    def test_rate_limit_waits_and_auth_stops(self):
        clock = [1000.0]
        jobs = readalong_server.Jobs(tempfile.mkdtemp(), readalong_server.Registry.single(self.engine), clock=lambda: clock[0])
        job = jobs.create(spec([{"idx": 1, "title": "A", "parts": ["p"]}]))
        self.engine.script = [engines.Answer(False, kind="rate", message="usage limit reached")]
        self.assertTrue(jobs.step())
        view = jobs.view(job["id"], 0)
        self.assertEqual((view["status"], view["retry_in"]), ("waiting", 60))
        self.assertFalse(jobs.step(), "nothing runs before retry_at")
        clock[0] += 61
        self.engine.script = [engines.Answer(False, kind="auth", message="not logged in")]
        self.assertTrue(jobs.step())
        self.assertEqual(jobs.view(job["id"], 0)["status"], "error")
        self.assertFalse(jobs.step())
        # A restart retries a job stuck on an engine error.
        again = readalong_server.Jobs(jobs.dir, readalong_server.Registry.single(self.engine), clock=lambda: clock[0])
        self.assertEqual(again.view(job["id"], 0)["status"], "queued")
        self.assertTrue(again.step())
        self.assertEqual(again.view(job["id"], 0)["status"], "done")


class ChatTests(ServerBase):
    """POST /v1/chat/completions: the server as the plugin's custom provider."""

    def setUp(self):
        super().setUp()
        self.hold = (readalong_server.CHAT_HOLD, readalong_server.CHAT_KEEPALIVE)

    def tearDown(self):
        readalong_server.CHAT_HOLD, readalong_server.CHAT_KEEPALIVE = self.hold
        super().tearDown()

    def raw_post(self, path, body):
        req = urllib.request.Request(self.base + path, method="POST", data=json.dumps(body).encode())
        req.add_header("Authorization", "Bearer secret")
        req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.headers, r.read()

    def test_answers_like_openai(self):
        self.engine.script = [engines.Answer(True, "Tóm tắt.")]
        code, out = self.http("POST", "/v1/chat/completions", {
            "model": "mock", "response_format": {"type": "json_object"},
            "messages": [{"role": "system", "content": "hệ"}, {"role": "user", "content": "hỏi"}]})
        self.assertEqual((code, out["model"]), (200, "mock"))
        self.assertEqual(out["choices"][0]["message"], {"role": "assistant", "content": "Tóm tắt."})
        self.assertEqual(self.engine.calls[-1], ("hệ", "hỏi"))
        # Base URL without /v1, content as parts, several turns.
        self.engine.script = [engines.Answer(True, "ok")]
        code, _ = self.http("POST", "/chat/completions", {"messages": [
            {"role": "user", "content": [{"type": "text", "text": "a"}, {"type": "text", "text": "b"}]},
            {"role": "assistant", "content": "c"}, {"role": "user", "content": "d"}]})
        self.assertEqual(code, 200)
        self.assertEqual(self.engine.calls[-1], ("", "[user]\nab\n\n[assistant]\nc\n\n[user]\nd"))

    def test_errors_map_to_what_the_plugin_expects(self):
        msgs = {"messages": [{"role": "user", "content": "x"}]}
        self.assertEqual(self.http("POST", "/v1/chat/completions", msgs, token="wrong")[0], 401)
        for kind, status in (("rate", 429), ("auth", 403), ("busy", 503), ("error", 502)):
            self.engine.script = [engines.Answer(False, kind=kind, message="boom")]
            code, out = self.http("POST", "/v1/chat/completions", msgs)
            self.assertEqual((code, out["error"]["message"]), (status, "mock: boom"))
        code, out = self.http("POST", "/v1/chat/completions", dict(msgs, model="nope"))
        self.assertEqual(code, 400)
        self.assertIn('engine "nope"', out["error"]["message"])
        for bad in ({}, {"messages": []}, {"messages": [{"role": "system", "content": "s"}]}, {"messages": ["x"]}):
            self.assertEqual(self.http("POST", "/v1/chat/completions", bad)[0], 400, bad)

    def test_slow_answer_keeps_the_line_alive(self):
        readalong_server.CHAT_HOLD, readalong_server.CHAT_KEEPALIVE = 0.05, 0.05
        self.engine.delay = 0.4
        self.engine.script = [engines.Answer(True, "chậm")]
        code, headers, raw = self.raw_post("/v1/chat/completions", {"messages": [{"role": "user", "content": "x"}]})
        self.assertEqual((code, headers["Transfer-Encoding"]), (200, "chunked"))
        self.assertTrue(raw.startswith(b" "), raw[:20])
        self.assertEqual(json.loads(raw)["choices"][0]["message"]["content"], "chậm")
        # The plugin's own parser takes the padded body.
        lua = lua_runtime()
        lua.execute('package.path = "%s/?.lua;" .. package.path' % os.path.dirname(os.path.abspath(__file__)))
        provider = lua.eval('require("readalong/provider")')
        res = provider.parse(json.dumps({"code": 200, "body": raw.decode("utf-8")}))
        self.assertEqual((res.ok, res.text), (True, "chậm"))
        # A late failure can only be told in the body.
        self.engine.script = [engines.Answer(False, kind="rate", message="usage limit")]
        code, _, raw = self.raw_post("/v1/chat/completions", {"messages": [{"role": "user", "content": "x"}]})
        self.assertEqual((code, json.loads(raw)["error"]["type"]), (200, "rate"))

    def test_waits_for_a_free_engine_slot(self):
        readalong_server.CHAT_HOLD = 5
        self.jobs.slots.acquire()  # a chapter request is running
        out = {}
        t = threading.Thread(target=lambda: out.update(r=self.http(
            "POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "x"}]})))
        t.start()
        time.sleep(0.2)
        self.assertEqual(self.engine.calls, [], "no second engine call while the slot is taken")
        self.engine.script = [engines.Answer(True, "xong")]
        self.jobs.slots.release()
        t.join(5)
        self.assertEqual(out["r"][1]["choices"][0]["message"]["content"], "xong")

    def test_reader_hanging_up_skips_the_call(self):
        readalong_server.CHAT_HOLD, readalong_server.CHAT_KEEPALIVE = 0.05, 0.02
        self.jobs.slots.acquire()
        body = json.dumps({"messages": [{"role": "user", "content": "x"}]}).encode()
        s = socket.create_connection(("127.0.0.1", self.httpd.server_address[1]))
        s.sendall(b"POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer secret\r\n"
                  b"Content-Type: application/json\r\nContent-Length: %d\r\n\r\n%s" % (len(body), body))
        self.assertTrue(s.recv(100).startswith(b"HTTP/1.1 200"))
        s.close()
        time.sleep(0.3)  # a few keepalive writes find the line closed
        self.jobs.slots.release()
        time.sleep(0.2)
        self.assertEqual(self.engine.calls, [])


class RegistryTests(unittest.TestCase):
    """Choosing an engine and model per request ("engine:model")."""

    def registry(self, default="claude:sonnet", **kw):
        made = []

        def factory(model):
            made.append(engines.MockEngine(model=model))
            return made[-1]
        cli = {"claude": (factory, lambda: ["opus", "sonnet"]), "codex": (factory, lambda: ["gpt-6-luna"]),
               "mock": (factory, None)}
        return readalong_server.Registry(default, cli=cli, **kw), made

    def test_resolve(self):
        r, _ = self.registry(providers={"openrouter": ("http://x", "k")})
        self.assertEqual(r.names(), ["claude", "codex", "openrouter"], "mock stays hidden")
        self.assertEqual(r.resolve(""), "claude:sonnet")
        self.assertEqual(r.resolve(None), "claude:sonnet")
        self.assertEqual(r.resolve(" codex "), "codex")
        self.assertEqual(r.resolve("claude:sonnet\n"), "claude:sonnet", "outer whitespace dropped, not passed on")
        self.assertIsNone(readalong_server.MODEL_NAME.fullmatch("sonnet\n"))
        self.assertEqual(r.resolve("openrouter:nvidia/x-1.5:free"), "openrouter:nvidia/x-1.5:free")
        for bad in ("nope", "nope:x", "claude:-x", "claude:--dangerously-skip-permissions", "claude:a b",
                    "claude:sonnet\nx", "claude:a\tb",
                    "openrouter", "openrouter:", "claude:" + "x" * 101):
            with self.assertRaises(ValueError, msg=bad):
                r.resolve(bad)
        with self.assertRaises(ValueError) as e:
            r.resolve("x:y")
        self.assertIn("claude, codex, openrouter", str(e.exception))
        with self.assertRaises(ValueError):
            self.registry(default="nope")

    def test_get_passes_the_model_and_caches(self):
        r, made = self.registry(providers={"or": ("http://127.0.0.1:1", "k")})
        opus = r.get("claude:opus")
        self.assertEqual(opus.model, "opus")
        self.assertIs(r.get("claude:opus"), opus)
        self.assertEqual(r.get("").model, "sonnet")
        self.assertEqual(len(made), 2)
        api = r.get("or:m")
        self.assertIsInstance(api, engines.OpenAIEngine)
        self.assertEqual((api.base_url, api.model, api.api_key), ("http://127.0.0.1:1", "m", "k"))

    def test_models_from_every_engine(self):
        class Models(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                ok = self.path == "/v1/models" and self.headers.get("Authorization") == "Bearer k"
                body = json.dumps({"data": [{"id": "a/b:free"}, {"id": "-bad"}, {"x": 1}]} if ok else {}).encode()
                self.send_response(200 if ok else 401)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), Models)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        clock = [0]
        r, _ = self.registry(clock=lambda: clock[0], providers={
            "api": ("http://127.0.0.1:%d/v1" % httpd.server_address[1], "k"),
            "down": ("http://127.0.0.1:1", "k")})
        self.assertEqual(r.models(), [("claude:opus", "claude"), ("claude:sonnet", "claude"),
                                      ("codex:gpt-6-luna", "codex"), ("api:a/b:free", "api")],
                         "bad ids dropped, an unreachable provider skipped")
        r.cli["codex"] = (r.cli["codex"][0], lambda: ["gpt-7"])
        self.assertIn(("codex:gpt-6-luna", "codex"), r.models(), "cached")
        clock[0] += readalong_server.MODELS_TTL + 1
        self.assertIn(("codex:gpt-7", "codex"), r.models(), "refreshed after the TTL")

    def test_failed_lookup_is_reused_briefly_and_shared(self):
        clock, calls = [0], []
        release = threading.Event()

        def slow():
            calls.append("ok")
            release.wait(5)
            return ["gpt-6-luna"]

        def broken():
            calls.append("broken")
            raise RuntimeError("codex not signed in")
        r, _ = self.registry(clock=lambda: clock[0])
        r.cli["claude"] = (r.cli["claude"][0], broken)
        r.cli["codex"] = (r.cli["codex"][0], slow)
        # Two requests at once: one lookup per engine, both get its answer.
        out = []
        threads = [threading.Thread(target=lambda: out.append(r.models())) for _ in range(2)]
        for t in threads:
            t.start()
        time.sleep(0.2)
        release.set()
        for t in threads:
            t.join(5)
        self.assertEqual(out, [[("codex:gpt-6-luna", "codex")]] * 2)
        self.assertEqual(sorted(calls), ["broken", "ok"])
        clock[0] += readalong_server.MODELS_FAIL_TTL - 1
        r.models()
        self.assertEqual(len(calls), 2, "a failure is not retried at once")
        clock[0] += 2
        r.models()
        self.assertEqual(sorted(calls), ["broken", "broken", "ok"], "retried after MODELS_FAIL_TTL; good lists kept")

    def test_jobs_run_their_own_model(self):
        r, made = self.registry(providers={"or": ("http://127.0.0.1:1", "k")})
        d = tempfile.mkdtemp()
        jobs = readalong_server.Jobs(d, r)
        one = spec([{"idx": 1, "title": "A", "parts": ["p"]}])
        job = jobs.create(dict(one, model="codex:gpt-6-luna"))
        self.assertEqual(job["model"], "codex:gpt-6-luna")
        self.assertTrue(jobs.step())
        self.assertEqual((made[-1].model, len(made[-1].calls)), ("gpt-6-luna", 1))
        self.assertEqual(jobs.create(one)["model"], "claude:sonnet", "no model: the default, pinned")
        with self.assertRaises(ValueError):
            jobs.create(dict(one, model="nope"))
        gone = jobs.create(dict(one, model="or:m"))
        # Restarted with another default and without that provider.
        r2, made2 = self.registry(default="claude:haiku")
        again = readalong_server.Jobs(d, r2)
        self.assertEqual(again.jobs[job["id"]]["model"], "codex:gpt-6-luna")
        while again.step():
            pass
        self.assertEqual([e.model for e in made2], ["sonnet"], "each job keeps its model")
        self.assertEqual(again.view(gone["id"], 0)["status"], "error")
        self.assertIn('"or"', again.jobs[gone["id"]]["message"])
        # A job saved before models existed runs the default.
        old = again.jobs[job["id"]]
        old.pop("model")
        old["status"] = "queued"
        old["chain_obj"] = chain.Chain(one)
        self.assertTrue(again.step())
        self.assertEqual(made2[-1].model, "haiku")

    def test_command_line(self):
        import argparse

        self.addCleanup(os.environ.pop, "RA_TEST_KEY", None)

        def build(*providers, default="claude", env=None):
            os.environ.update(env or {})
            return readalong_server.build_registry(argparse.Namespace(
                provider=list(providers), default=default, mock_delay=0))
        r = build("or=https://openrouter.ai/api/v1/,RA_TEST_KEY", default="or:x/y", env={"RA_TEST_KEY": "k"})
        self.assertEqual((r.default, r.providers["or"]), ("or:x/y", ("https://openrouter.ai/api/v1", "k")))
        for bad in (("or",), ("or=ftp://x,RA_TEST_KEY",), ("claude=https://x,RA_TEST_KEY",),
                    ("OR=https://x,RA_TEST_KEY",), ("or=https://x,RA_TEST_UNSET",),
                    ("or=https://x,RA_TEST_KEY", "or=https://y,RA_TEST_KEY")):
            with self.assertRaises(SystemExit, msg=bad):
                build(*bad)
        with self.assertRaises(SystemExit):
            build(default="or:x")


class TokenTests(unittest.TestCase):
    def args(self, host, token=""):
        import argparse
        return argparse.Namespace(host=host, token=token, data_dir=tempfile.mkdtemp())

    def test_network_server_always_has_a_token(self):
        a = self.args("0.0.0.0")
        tok = readalong_server.ensure_token(a)
        self.assertEqual(len(tok), 10)
        self.assertEqual(readalong_server.ensure_token(a), tok, "kept across restarts")
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(a.data_dir, "token")).st_mode), 0o600)
        self.assertEqual(readalong_server.ensure_token(self.args("0.0.0.0", "mine")), "mine")
        self.assertEqual(readalong_server.ensure_token(self.args("127.0.0.1")), "", "loopback may go without")


class RetryTests(unittest.TestCase):
    def setUp(self):
        self.clock = [1000.0]
        self.engine = engines.MockEngine()
        self.jobs = readalong_server.Jobs(tempfile.mkdtemp(), readalong_server.Registry.single(self.engine), clock=lambda: self.clock[0])
        self.job = self.jobs.create(spec([{"idx": 1, "title": "A", "parts": ["p"]},
                                          {"idx": 2, "title": "B", "parts": ["q"]}]))

    def view(self):
        return self.jobs.view(self.job["id"], 0)

    def test_overload_waits_without_counting_an_attempt(self):
        self.engine.script = [engines.Answer(False, kind="busy", message="503 overloaded")] * 5
        for expected in (30, 60, 120, 240, 480):
            self.assertTrue(self.jobs.step())
            v = self.view()
            self.assertEqual((v["status"], v["reason"], v["retry_in"]), ("waiting", "busy", expected))
            self.clock[0] += expected
        self.assertEqual(self.job["chain_obj"].attempts, 0)
        self.assertTrue(self.jobs.step())
        self.assertEqual(self.view()["finished"], 1, "the part goes through once the provider is back")

    def test_failed_part_pauses_before_retrying(self):
        self.engine.script = [engines.Answer(False, kind="error", message="bad")] * 3
        self.assertTrue(self.jobs.step())
        self.assertEqual((self.view()["reason"], self.view()["retry_in"]), ("error", 30))
        self.assertFalse(self.jobs.step(), "no retry before the pause ends")
        self.clock[0] += 30
        self.assertTrue(self.jobs.step())
        self.assertEqual(self.view()["retry_in"], 60)
        self.clock[0] += 60
        self.assertTrue(self.jobs.step())
        v = self.view()
        self.assertEqual((v["status"], v["results"][0]["status"]), ("queued", "failed"),
                         "third failure fails the chapter and moves on at once")
        self.assertTrue(self.jobs.step())
        self.assertEqual(self.view()["status"], "done")

    def test_engine_crash_counts_as_a_failed_attempt(self):
        def boom(system, user):
            raise OSError("pipe broke")
        self.engine.ask = boom
        self.assertTrue(self.jobs.step())
        v = self.view()
        self.assertEqual((v["status"], v["reason"]), ("waiting", "error"))
        self.assertIn("pipe broke", v["message"])

    def test_server_fault_stops_the_job_visibly(self):
        def full(job):
            raise OSError(28, "No space left on device")
        self.jobs.save = full
        self.assertTrue(self.jobs.step())
        v = self.view()
        self.assertEqual(v["status"], "error")
        self.assertIn("No space left", v["message"])
        self.assertFalse(self.jobs.step(), "not retried silently")

    def test_classify(self):
        self.assertEqual(engines.classify("API Error: 529 Overloaded"), "busy")
        self.assertEqual(engines.classify("timeout after 900s"), "busy")
        self.assertEqual(engines.classify("stream error: connection reset by peer"), "busy")
        self.assertEqual(engines.classify("You've hit your limit · resets 3pm"), "rate")
        self.assertEqual(engines.classify("Invalid API key · Please run /login"), "auth")
        self.assertEqual(engines.classify("something odd"), "error")

    def test_openai_unreachable_is_busy(self):
        import socket
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        a = engines.OpenAIEngine("http://127.0.0.1:%d/v1" % port, "m").ask("s", "u")
        self.assertEqual((a.ok, a.kind), (False, "busy"))


def drain(c, now=0):
    """Every task the chain can hand out right now."""
    out = []
    while True:
        t = c.next_task(now)
        if not t:
            return out
        out.append(t)


def find(tasks, pas, u):
    return next(t for t in tasks if t["pass"] == pas and t["unit"] == u)


def payoffs_answer(*pairs):
    return json.dumps({"payoffs": [{"thread_id": i, "text": t, "quote": "q"} for i, t in pairs]},
                      ensure_ascii=False)


class ParallelChainTests(unittest.TestCase):
    def book(self, **kw):
        return chain.ParallelChain(spec(
            [{"idx": 1, "title": "Một", "parts": ["p1a", "p1b"]},
             {"idx": 2, "title": "Hai", "parts": ["p2"]},
             {"idx": 3, "title": "Ba", "parts": ["p3"]}], **kw))

    def test_two_passes_deliver_in_order(self):
        c = self.book(open_threads=[{"id": 5, "text": "cũ"}],
                      done=[{"idx": 0, "title": "Mở đầu", "summary": "Đã có."}])
        tasks = drain(c)
        # Pass 1 of every part at once; pass 2 only where nothing earlier is pending.
        self.assertEqual(sorted((t["pass"], t["unit"]) for t in tasks),
                         [(1, 0), (1, 1), (1, 2), (1, 3), (2, 0)])
        p1 = find(tasks, 1, 0)
        self.assertIn("(chưa có)", p1["user"], "pass 1 has no thread list")
        self.assertIn("- Mở đầu: Đã có.", p1["user"], "device summaries are still context")
        self.assertIn("(đoạn 1/2 của chương)", p1["user"])
        self.assertIn("thread_id 5 (): cũ", find(tasks, 2, 0)["user"])
        # Answers come back in any order; refs follow the order they arrive in.
        self.assertEqual(c.answer(find(tasks, 1, 0), answer("S1a", setups=[("A", "q")])), [])
        self.assertEqual(c.answer(find(tasks, 1, 2), answer("S2", setups=[("C", "q")])), [])
        t = drain(c)
        self.assertEqual([(x["pass"], x["unit"]) for x in t], [(2, 1)], "pass 2 of part 2 unlocked")
        self.assertIn("thread_id 6 (Một): A", t[0]["user"])
        self.assertEqual(c.answer(find(tasks, 2, 0), payoffs_answer((5, "xong"), (99, "bịa"))), [])
        self.assertEqual(c.answer(find(tasks, 1, 1), answer("S1b", setups=[("B", "q")])), [])
        out = c.answer(t[0], payoffs_answer((6, "A được giải")))
        self.assertEqual(len(out), 1)
        r = out[0]
        self.assertEqual((r["seq"], r["idx"], r["status"], r["summary"]), (1, 1, "done", "S1a\n\nS1b"))
        self.assertEqual(r["parts"][0]["payoffs"], [{"thread": ["client", 5], "text": "xong", "quote": "q"}])
        self.assertEqual(r["parts"][1]["payoffs"][0]["thread"], ["job", 1])
        self.assertEqual([st["ref"] for st in r["parts"][0]["setups"]], [1])
        # Chapter 2 answers thread 5 again: the first payoff wins.
        t = drain(c)
        # Pass 1 is settled up to part 3, so both later pass-2 requests can go.
        self.assertEqual([(x["pass"], x["unit"]) for x in t], [(2, 2), (2, 3)])
        self.assertIn("thread_id 8 (Một): B", t[0]["user"])
        self.assertNotIn("(Hai): C", t[0]["user"], "no setup of the part itself")
        self.assertIn("thread_id 7 (Hai): C", t[1]["user"])
        self.assertEqual(c.answer(t[1], payoffs_answer((7, "C được giải"))), [], "chapter 3 waits for its pass 1")
        out = c.answer(t[0], payoffs_answer((5, "lại"), (8, "B được giải")))
        self.assertEqual([p["thread"] for p in out[0]["parts"][0]["payoffs"]], [["job", 3]])
        self.assertEqual(out[0]["idx"], 2)
        out = c.answer(find(tasks, 1, 3), answer("S3"))
        self.assertEqual((out[0]["idx"], out[0]["seq"]), (3, 3))
        self.assertEqual(out[0]["parts"][0]["payoffs"][0]["thread"], ["job", 2])
        self.assertTrue(c.finished())

    def test_no_setups_needs_no_second_pass(self):
        c = self.book()
        tasks = drain(c)
        self.assertEqual(len(tasks), 4)
        out = []
        for t in tasks:
            out += c.answer(t, answer("S"))
        self.assertEqual([r["idx"] for r in out], [1, 2, 3])
        self.assertTrue(c.finished())

    def test_failed_pass1_fails_its_chapter_and_drops_later_parts(self):
        c = chain.ParallelChain(spec([{"idx": 1, "title": "A", "parts": ["a", "b", "c"]},
                                      {"idx": 2, "title": "B", "parts": ["d"]}]))
        tasks = drain(c)
        c.answer(find(tasks, 1, 0), answer("Sa"))
        c.answer(find(tasks, 1, 2), answer("Sc", setups=[("bị bỏ", "q")]))
        c.answer(find(tasks, 1, 3), answer("Sd"))
        now = 0
        t = find(tasks, 1, 1)
        for attempt in range(chain.MAX_ATTEMPTS):
            out = c.fail(t, now)
            if attempt < chain.MAX_ATTEMPTS - 1:
                self.assertEqual(out, [])
                self.assertIsNone(c.next_task(now) if not drain(c, now) else None)
                now += 1000
                t = drain(c, now)[0]
                self.assertEqual((t["pass"], t["unit"]), (1, 1), "retried after the pause")
        # Chapter 1 failed with part 1 only; part 3 is dropped, its setup never offered.
        out += [r for t2 in drain(c, now) for r in c.answer(t2, payoffs_answer())]
        r = out[0]
        self.assertEqual((r["status"], len(r["parts"]), r["summaries"]), ("failed", 1, ["Sa"]))
        self.assertTrue(c.finished())
        self.assertEqual(out[1]["status"], "done")

    def test_failed_pass2_keeps_the_part(self):
        c = chain.ParallelChain(spec([{"idx": 1, "title": "A", "parts": ["a"]}],
                                     open_threads=[{"id": 1, "text": "x"}]))
        tasks = drain(c)
        c.answer(find(tasks, 1, 0), answer("S"))
        t, now, out = find(tasks, 2, 0), 0, []
        for _ in range(chain.MAX_ATTEMPTS):
            out = c.fail(t, now)
            now += 1000
            t = c.next_task(now) or t
        self.assertEqual((out[0]["status"], out[0]["parts"][0]["payoffs"]), ("done", []))

    def test_bad_json_retried_once_per_pass(self):
        c = chain.ParallelChain(spec([{"idx": 1, "title": "A", "parts": ["a"]}],
                                     open_threads=[{"id": 1, "text": "x"}]))
        tasks = drain(c)
        self.assertEqual(c.answer(find(tasks, 2, 0), "không phải JSON"), [])
        t = c.next_task(0)
        self.assertIn("QUAN TRỌNG", t["user"])
        c.answer(t, "vẫn không")
        out = c.answer(find(tasks, 1, 0), "văn xuôi")
        self.assertEqual(out, [])
        t = c.next_task(0)
        out = c.answer(t, "vẫn văn xuôi")
        self.assertEqual((out[0]["summary"], out[0]["parts"][0]["payoffs"]), ("vẫn văn xuôi", []))

    def test_round_trip_resends_requests_in_flight(self):
        c = self.book(open_threads=[{"id": 5, "text": "cũ"}])
        tasks = drain(c)
        c.answer(find(tasks, 1, 0), answer("S1a", setups=[("A", "q")]))
        c2 = chain.load_chain(json.loads(json.dumps(c.to_dict())))
        self.assertEqual(type(c2), chain.ParallelChain)
        again = drain(c2)
        self.assertEqual(sorted((t["pass"], t["unit"]) for t in again),
                         [(1, 1), (1, 2), (1, 3), (2, 0), (2, 1)])

    def test_jobs_run_requests_at_the_same_time(self):
        engine = engines.MockEngine(delay=0.2)
        active, peak = [0], [0]
        lock = threading.Lock()
        real = engine.ask

        def ask(system, user):
            with lock:
                active[0] += 1
                peak[0] = max(peak[0], active[0])
            try:
                return real(system, user)
            finally:
                with lock:
                    active[0] -= 1
        engine.ask = ask
        jobs = readalong_server.Jobs(tempfile.mkdtemp(), readalong_server.Registry.single(engine), parallel=4)
        line = "Một dòng có đủ tám chữ để làm trích dẫn nhé bạn ơi."
        job = jobs.create(spec([{"idx": i, "title": "C%d" % i, "parts": [line]} for i in range(1, 9)]))
        threading.Thread(target=jobs.run_forever, daemon=True).start()
        import time
        deadline = time.time() + 30
        while time.time() < deadline and jobs.view(job["id"], 0)["status"] != "done":
            time.sleep(0.05)
        jobs.stopping = True
        with jobs.lock:
            jobs.lock.notify_all()
        v = jobs.view(job["id"], 0)
        self.assertEqual((v["status"], v["finished"]), ("done", 8))
        self.assertEqual([r["seq"] for r in v["results"]], list(range(1, 9)))
        self.assertGreaterEqual(peak[0], 3, "requests overlapped")
        refs = [st["ref"] for r in v["results"] for p in r["parts"] for st in p["setups"]]
        self.assertEqual(len(refs), len(set(refs)), "setup refs unique")
        keys = [tuple(p["thread"]) for r in v["results"] for part in r["parts"] for p in part["payoffs"]]
        self.assertEqual(len(keys), len(set(keys)), "each thread answered once")
        self.assertGreater(len(keys), 0)

    def test_old_job_files_still_load(self):
        d = tempfile.mkdtemp()
        old = chain.Chain(spec([{"idx": 1, "title": "A", "parts": ["a"]}])).to_dict()
        for k in ("kind", "not_before"):
            old.pop(k)
        with open(os.path.join(d, "abcdef0123456789.json"), "w") as f:
            json.dump({"id": "abcdef0123456789", "client_key": "", "book": {"hash": "", "title": ""},
                       "status": "running", "message": "", "retry_at": 0, "rate_hits": 0,
                       "created_at": 1, "updated_at": 1, "results": [], "chain": old}, f)
        jobs = readalong_server.Jobs(d, readalong_server.Registry.single(engines.MockEngine()), parallel=4)
        self.assertEqual(type(jobs.jobs["abcdef0123456789"]["chain_obj"]), chain.Chain)
        self.assertTrue(jobs.step())
        self.assertEqual(jobs.view("abcdef0123456789", 0)["status"], "done")


class ParallelJobTests(unittest.TestCase):
    """Job runner behaviour with several requests out at once."""

    def setUp(self):
        self.clock = [1000.0]
        self.engine = engines.MockEngine()
        self.jobs = readalong_server.Jobs(tempfile.mkdtemp(), readalong_server.Registry.single(self.engine),
                                          clock=lambda: self.clock[0], parallel=4)

    def hand_out(self, n):
        out = []
        with self.jobs.lock:
            for _ in range(n):
                job, task = self.jobs.next_work()
                out.append((job, task, self.jobs.take(job, task)))
        return out

    def chapters(self, n):
        return spec([{"idx": i, "title": "C%d" % i, "parts": ["p%d" % i]} for i in range(1, n + 1)])

    def test_one_rate_limit_burst_is_one_pause(self):
        job = self.jobs.create(self.chapters(4))
        out = self.hand_out(4)
        self.engine.script = [engines.Answer(False, kind="rate", message="limit")] * 4
        for j, t, label in out:
            self.jobs.run(j, t, label)
        v = self.jobs.view(job["id"], 0)
        self.assertEqual((v["status"], v["retry_in"], job["rate_hits"]), ("waiting", 60, 1))
        self.clock[0] += 60
        self.assertEqual(len(self.hand_out(4)), 4, "all requests go again after the pause")

    def test_broken_job_does_not_block_the_others(self):
        bad = self.jobs.create(self.chapters(1))
        good = self.jobs.create(self.chapters(1))
        bad["chain_obj"].chapters[0]["parts"] = None  # unusable state
        self.assertTrue(self.jobs.step())
        self.assertEqual(self.jobs.view(bad["id"], 0)["status"], "error")
        self.assertIn("Lỗi máy chủ", self.jobs.view(bad["id"], 0)["message"])
        self.assertEqual(self.jobs.view(good["id"], 0)["status"], "done")

    def test_retry_pause_counts_while_other_requests_run(self):
        job = self.jobs.create(self.chapters(3))
        out = self.hand_out(3)
        self.engine.script = [engines.Answer(False, kind="error", message="bad")]
        self.jobs.run(*out[0])
        chain_ = job["chain_obj"]
        self.assertEqual(chain_.running(), 2)
        self.assertEqual(chain_.wait_hint(self.clock[0]), 30, "pause known with requests still out")
        self.assertEqual(self.jobs.next_work(), (None, 30))

    def test_auth_message_survives_late_answers(self):
        job = self.jobs.create(self.chapters(3))
        out = self.hand_out(3)
        self.engine.script = [engines.Answer(False, kind="auth", message="not logged in"),
                              engines.Answer(False, kind="error", message="late failure")]
        for j, t, label in out:
            self.jobs.run(j, t, label)  # auth, then a failure, then a success
        v = self.jobs.view(job["id"], 0)
        self.assertEqual((v["status"], v["message"]), ("error", "not logged in"))


class FakeCli(unittest.TestCase):
    """The claude/codex engines against stand-in executables on PATH."""

    def setUp(self):
        self.bin = tempfile.mkdtemp()
        self.path = os.environ["PATH"]
        os.environ["PATH"] = self.bin + os.pathsep + self.path

    def tearDown(self):
        os.environ["PATH"] = self.path

    def tool(self, name, script):
        p = os.path.join(self.bin, name)
        with open(p, "w", encoding="utf-8") as f:
            f.write("#!/usr/bin/env python3\nimport sys, json, os\n" + script)
        os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)

    def test_claude(self):
        self.tool("claude", 'args = sys.argv[1:]\n'
                  'assert args[args.index("--tools") + 1] == ""\n'
                  'assert not os.listdir(".")\n'
                  'prompt = sys.stdin.read()\n'
                  'print(json.dumps({"is_error": False, "result": "echo:" + prompt + ":" + args[args.index("--model") + 1]}))\n')
        a = engines.ClaudeEngine("sonnet").ask("sys", "người dùng")
        self.assertTrue(a.ok)
        self.assertEqual(a.text, "echo:người dùng:sonnet")
        self.tool("claude", 'print(json.dumps({"is_error": True, "result": "Claude AI usage limit reached|1800000000"}))\n'
                  'sys.exit(1)\n')
        a = engines.ClaudeEngine().ask("s", "u")
        self.assertEqual((a.ok, a.kind), (False, "rate"))
        self.tool("claude", 'sys.stderr.write("Invalid API key · Please run /login\\n"); sys.exit(1)\n')
        self.assertEqual(engines.ClaudeEngine().ask("s", "u").kind, "auth")

    def test_claude_token_from_the_environment(self):
        # No /login on the machine: a `claude setup-token` token exported before
        # starting the server reaches Claude Code with the rest of the environment.
        os.environ["CLAUDE_CODE_OAUTH_TOKEN"] = "tok"
        self.addCleanup(os.environ.pop, "CLAUDE_CODE_OAUTH_TOKEN", None)
        self.tool("claude", 'assert os.environ.get("CLAUDE_CODE_OAUTH_TOKEN") == "tok"\n'
                  'assert "--setting-sources" in sys.argv\n'
                  'print(json.dumps({"is_error": False, "result": "ok"}))\n')
        a = engines.ClaudeEngine("sonnet").ask("s", "u")
        self.assertTrue(a.ok, a)

    def test_codex(self):
        self.tool("codex", 'args = sys.argv[1:]\n'
                  'assert "--ignore-user-config" in args and args[-1] == "-"\n'
                  'out = args[args.index("-o") + 1]\n'
                  'open(out, "w").write("đáp:" + sys.stdin.read())\n')
        a = engines.CodexEngine().ask("hệ", "hỏi")
        self.assertTrue(a.ok)
        self.assertEqual(a.text, "đáp:hệ\n\nhỏi")
        self.tool("codex", 'print("ERROR: You\'ve hit your usage limit. Try again later."); sys.exit(1)\n')
        self.assertEqual(engines.CodexEngine().ask("s", "u").kind, "rate")
        self.tool("codex", 'print("ERROR: The \'x\' model is not supported when using Codex with a ChatGPT account."); sys.exit(1)\n')
        self.assertEqual(engines.CodexEngine("x").ask("s", "u").kind, "auth")

    def test_model_lists(self):
        self.tool("claude", "")
        self.assertEqual(engines.ClaudeEngine.list_models(), ["fable", "opus", "sonnet", "haiku"])
        self.tool("codex", 'assert sys.argv[1:] == ["debug", "models"] and not os.listdir(".")\n'
                  'print(json.dumps({"models": [\n'
                  '  {"slug": "gpt-reserve", "visibility": "hide", "priority": 0},\n'
                  '  {"slug": "gpt-5.6-luna", "visibility": "list", "priority": 9},\n'
                  '  {"slug": "gpt-6-luna", "visibility": "list", "priority": 1}]}))\n')
        self.assertEqual(engines.CodexEngine.list_models(), ["gpt-6-luna", "gpt-5.6-luna"])
        os.environ["PATH"] = tempfile.mkdtemp()
        self.assertEqual((engines.ClaudeEngine.list_models(), engines.CodexEngine.list_models()), ([], []))

    def test_missing_cli_stops_the_job(self):
        os.environ["PATH"] = self.bin
        a = engines.ClaudeEngine().ask("s", "u")
        self.assertEqual((a.ok, a.kind), (False, "auth"))
        self.assertIn("not found", a.message)


if __name__ == "__main__":
    unittest.main(verbosity=1)
