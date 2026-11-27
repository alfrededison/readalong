"""Runs the plugin's test suites under Lua with KOReader stubbed.

    python3 tests/run_tests.py                 # unit and integration suite
    python3 tests/run_tests.py --book X.pdf    # whole plugin on a real PDF (needs pymupdf)

With --book, set READALONG_BASE_URL, READALONG_MODEL and READALONG_API_KEY to
send the requests to a real OpenAI-compatible provider instead of a mock
(READALONG_RPM, default 6, paces them).
"""
import argparse, json, os, sqlite3, sys, tempfile, urllib.error, urllib.request
try:
    import lupa.luajit21 as lupa
except ImportError:
    # Some lupa wheels (macOS arm64) ship without LuaJIT; Lua 5.1 has the same semantics.
    # PUC Lua's %s and %a follow the C locale (LuaJIT's do not), so pin it to "C"
    # or bytes like 0xA0 inside UTF-8 letters count as spaces.
    import locale
    locale.setlocale(locale.LC_ALL, "C")
    import lupa.lua51 as lupa

PLUGIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "readalong.koplugin")
lua = lupa.LuaRuntime(unpack_returned_tuples=True)
G = lua.globals()

# --- SQLite shim backing "lua-ljsqlite3/init" --------------------------------
conns = {}
dbfile = tempfile.mktemp(suffix=".sqlite3")
def py_open(path):
    c = sqlite3.connect(dbfile, isolation_level=None)
    h = id(c); conns[h] = c; return h
def py_exec(h, sql):
    if sql.strip().rstrip(";").count(";") > 0:
        conns[h].executescript(sql)
    else:
        conns[h].execute(sql)
def py_query(h, sql, args, n):
    vals = []
    for i in range(1, int(n) + 1):
        v = args[i]
        if v is None: raise ValueError("nil bound at %d in %s" % (i, sql))
        if isinstance(v, float) and v.is_integer() and abs(v) < 2**53: v = int(v)
        if isinstance(v, bool): v = int(v)
        vals.append(v)
    cur = conns[h].execute(sql, vals)
    rows = cur.fetchall() if cur.description else []
    return lua.table_from([lua.table_from(list(r)) for r in rows])
def py_close(h):
    conns.pop(h).close()
G.py_sql = lua.table_from({"open": py_open, "exec": py_exec, "query": py_query, "close": py_close})
G.PLUGIN = PLUGIN
G.TESTDIR = os.path.dirname(os.path.abspath(__file__))

ap = argparse.ArgumentParser()
ap.add_argument("--book", help="PDF to run the plugin on")
args = ap.parse_args()
suite = "tests.lua"

if args.book:
    import pymupdf

    pdf = pymupdf.open(args.book)
    def page_boxes(p):
        # Same shape as KOReader's MuPDF getPageText(): lines of {word, x0..y1}.
        lines, key, cur = [], None, None
        for x0, y0, x1, y1, word, block, line, _ in pdf[int(p) - 1].get_text("words", sort=False):
            if (block, line) != key:
                key, cur = (block, line), []
                lines.append(cur)
            cur.append(lua.table_from({"word": word, "x0": x0, "y0": y0, "x1": x1, "y1": y1}))
        return lua.table_from([lua.table_from(l) for l in lines])
    toc = [{"depth": d, "title": t, "page": pg} for d, t, pg in pdf.get_toc()]
    G.py_pdf = lua.table_from({
        "path": args.book,
        "page_count": pdf.page_count,
        "toc": lua.table_from([lua.table_from(e) for e in toc]),
        "page_boxes": page_boxes,
    })

    live = {k: os.environ.get("READALONG_" + k.upper(), "") for k in ("base_url", "model", "api_key")}
    if live["base_url"] and live["model"]:
        import time
        min_gap = 60 / float(os.environ.get("READALONG_RPM", "6"))
        last_call = [0.0]
        def http_post(url, headers, body):
            # The suite runs on a virtual clock, so real pacing happens here.
            time.sleep(max(0.0, last_call[0] + min_gap - time.time()))
            last_call[0] = time.time()
            req = urllib.request.Request(url, data=body.encode("utf-8"), method="POST")
            for k, v in headers.items():
                if k.lower() != "content-length":
                    req.add_header(k, v)
            try:
                with urllib.request.urlopen(req, timeout=180) as r:
                    return json.dumps({"code": r.status, "body": r.read().decode("utf-8")})
            except urllib.error.HTTPError as e:
                return json.dumps({"code": e.code, "body": e.read().decode("utf-8", "replace"),
                                   "retry_after": e.headers.get("retry-after")})
            except Exception as e:
                return json.dumps({"network_error": str(e)})
        G.py_live = lua.table_from({**live, "post": http_post})
    suite = "pdf_book.lua"

if not args.book:
    # A real ingest server (mock engine) for the external ingest tests. Its
    # worker is stepped from Lua so the run stays deterministic.
    import threading
    from http.server import ThreadingHTTPServer
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "server"))
    import engines, readalong_server
    readalong_server.log = lambda *a: None
    mock = engines.MockEngine()
    server_clock = [1000.0]
    jobs = readalong_server.Jobs(tempfile.mkdtemp(), mock, clock=lambda: server_clock[0])
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), readalong_server.make_handler(
        jobs, "tok", {"name": "readalong-server", "engine": "mock", "model": "m"}))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()

    def remote_http(method, url, headers_json, body):
        req = urllib.request.Request(url, method=method,
                                     data=body.encode("utf-8") if body is not None else None)
        for k, v in json.loads(headers_json).items():
            if k.lower() != "content-length":
                req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.dumps({"code": r.status, "body": r.read().decode("utf-8")})
        except urllib.error.HTTPError as e:
            return json.dumps({"code": e.code, "body": e.read().decode("utf-8", "replace")})
        except Exception as e:
            return json.dumps({"network_error": str(e)})

    def remote_fail(kind, n):
        for _ in range(int(n)):
            mock.script.append(engines.Answer(False, kind=kind, message="[mock] %s" % kind))

    # The same, in two-pass mode.
    jobs2 = readalong_server.Jobs(tempfile.mkdtemp(), mock, clock=lambda: server_clock[0], parallel=3)
    httpd2 = ThreadingHTTPServer(("127.0.0.1", 0), readalong_server.make_handler(
        jobs2, "tok", {"name": "readalong-server", "engine": "mock", "model": "m"}))
    threading.Thread(target=httpd2.serve_forever, daemon=True).start()
    G.py_remote2 = lua.table_from({
        "base": "http://127.0.0.1:%d" % httpd2.server_address[1],
        "step": lambda: jobs2.step(),
    })

    G.py_remote = lua.table_from({
        "base": "http://127.0.0.1:%d" % httpd.server_address[1],
        "http": remote_http,
        "step": lambda: jobs.step(),
        "fail": remote_fail,
        "prompt": lambda i: mock.calls[int(i) - 1][1] if 0 < int(i) <= len(mock.calls) else None,
        "calls": lambda: len(mock.calls),
        "drop": lambda jid: jobs.delete(jid),
        "jobs": lambda: len(jobs.jobs),
        "advance": lambda sec: server_clock.__setitem__(0, server_clock[0] + float(sec)),
    })

ok = lua.execute(open(os.path.join(G.TESTDIR, suite), encoding="utf-8").read())
sys.exit(0 if ok else 1)
