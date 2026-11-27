"""Tests for the external ingest server (server/).

    python3 tests/test_server.py

The prompt parity test renders Prompts.chapter from the plugin (needs lupa,
like run_tests.py) and the server's chapter_messages with the same input.
"""
import json
import os
import stat
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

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


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.engine = engines.MockEngine()
        self.jobs = readalong_server.Jobs(self.dir, self.engine)
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), readalong_server.make_handler(
            self.jobs, "secret", {"name": "readalong-server", "engine": "mock", "model": ""}))
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.base = "http://127.0.0.1:%d" % self.httpd.server_address[1]

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()

    def http(self, method, path, body=None, token="secret"):
        req = urllib.request.Request(self.base + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
        if token:
            req.add_header("Authorization", "Bearer " + token)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())

    def test_job_lifecycle(self):
        self.assertEqual(self.http("GET", "/v1/health", token="wrong")[0], 401)
        code, info = self.http("GET", "/v1/health")
        self.assertEqual((code, info["name"], info["engine"]), (200, "readalong-server", "mock"))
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
        again = readalong_server.Jobs(self.dir, self.engine)
        self.assertEqual(again.view(jid, 0)["finished"], 2)
        self.assertTrue(self.http("DELETE", "/v1/jobs/%s" % jid)[1]["ok"])
        self.assertEqual(self.http("GET", "/v1/jobs/%s" % jid)[0], 404)
        self.assertEqual(os.listdir(self.dir), [])

    def test_bad_requests(self):
        self.assertEqual(self.http("POST", "/v1/jobs", {"nope": 1})[0], 400)
        self.assertEqual(self.http("POST", "/v1/jobs", {"chapters": [{"title": "no idx", "parts": ["x"]}]})[0], 400)
        self.assertEqual(self.http("GET", "/v1/jobs/../../etc")[0], 404)
        code, created = self.http("POST", "/v1/jobs", spec([]))
        self.assertEqual(self.http("GET", "/v1/jobs/%s" % created["job_id"])[1]["status"], "done")

    def test_rate_limit_waits_and_auth_stops(self):
        clock = [1000.0]
        jobs = readalong_server.Jobs(tempfile.mkdtemp(), self.engine, clock=lambda: clock[0])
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
        again = readalong_server.Jobs(jobs.dir, self.engine, clock=lambda: clock[0])
        self.assertEqual(again.view(job["id"], 0)["status"], "queued")
        self.assertTrue(again.step())
        self.assertEqual(again.view(job["id"], 0)["status"], "done")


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
        self.jobs = readalong_server.Jobs(tempfile.mkdtemp(), self.engine, clock=lambda: self.clock[0])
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
        with open(p, "w") as f:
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

    def test_missing_cli_stops_the_job(self):
        os.environ["PATH"] = self.bin
        a = engines.ClaudeEngine().ask("s", "u")
        self.assertEqual((a.ok, a.kind), (False, "auth"))
        self.assertIn("not found", a.message)


if __name__ == "__main__":
    unittest.main(verbosity=1)
