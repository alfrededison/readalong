import os, sqlite3, sys, tempfile
import lupa.luajit21 as lupa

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

ok = lua.execute(open(os.path.join(G.TESTDIR, "tests.lua"), encoding="utf-8").read())
sys.exit(0 if ok else 1)
