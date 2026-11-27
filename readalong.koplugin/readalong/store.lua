--[[
SQLite storage, one database for all books, keyed by the book's partial MD5.

Positions are stored as a single number: chapter index + fraction inside the
chapter (2.25 = a quarter into chapter 2). That makes the anti-spoiler rule a
plain comparison (pos <= current_pos) and survives font-size changes.
]]
local DataStorage = require("datastorage")
local Device = require("device")
local SQ3 = require("lua-ljsqlite3/init")
local JsonUtil = require("readalong/jsonutil")
local RaUtil = require("readalong/rautil")

local Store = {}

Store.path = DataStorage:getSettingsDir() .. "/readalong.sqlite3"

local SCHEMA_VERSION = 3
local SCHEMA = [[
    CREATE TABLE IF NOT EXISTS books (
        hash            TEXT PRIMARY KEY,
        title           TEXT NOT NULL DEFAULT '',
        enabled         INTEGER NOT NULL DEFAULT 0,
        spoil           INTEGER NOT NULL DEFAULT 0,
        last_pos        REAL NOT NULL DEFAULT 0,
        last_closed_at  INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS chapters (
        book      TEXT NOT NULL,
        idx       INTEGER NOT NULL,
        title     TEXT NOT NULL DEFAULT '',
        start_xp  TEXT NOT NULL,
        end_xp    TEXT NOT NULL DEFAULT '',
        status    TEXT NOT NULL DEFAULT 'pending',
        summary   TEXT NOT NULL DEFAULT '',
        attempts  INTEGER NOT NULL DEFAULT 0,
        partial   TEXT NOT NULL DEFAULT '',
        PRIMARY KEY (book, idx)
    );
    CREATE TABLE IF NOT EXISTS entities (
        book           TEXT NOT NULL,
        name           TEXT NOT NULL,
        kind           TEXT NOT NULL DEFAULT '',
        first_chapter  INTEGER NOT NULL,
        last_chapter   INTEGER NOT NULL,
        notes          TEXT NOT NULL DEFAULT '[]',
        PRIMARY KEY (book, name)
    );
    CREATE TABLE IF NOT EXISTS threads (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        book         TEXT NOT NULL,
        setup_pos    REAL NOT NULL,
        setup_text   TEXT NOT NULL,
        payoff_pos   REAL NOT NULL DEFAULT -1,
        payoff_text  TEXT NOT NULL DEFAULT '',
        status       TEXT NOT NULL DEFAULT 'open'
    );
    CREATE INDEX IF NOT EXISTS threads_book ON threads(book);
    CREATE TABLE IF NOT EXISTS briefs (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        book        TEXT NOT NULL,
        pos         REAL NOT NULL,
        created_at  INTEGER NOT NULL,
        text        TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS usage (
        day         TEXT NOT NULL,
        model       TEXT NOT NULL,
        requests    INTEGER NOT NULL DEFAULT 0,
        tokens_in   INTEGER NOT NULL DEFAULT 0,
        tokens_out  INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, model)
    );
    CREATE TABLE IF NOT EXISTS remote_jobs (
        book        TEXT PRIMARY KEY,
        state       TEXT NOT NULL
    );
]]

local function open()
    return SQ3.open(Store.path)
end

-- Run a statement with bound values. No value may be nil (ljsqlite3 binds
-- positionally), so callers pass '' or -1 instead of NULL.
local function run(conn, sql, ...)
    local stmt = conn:prepare(sql)
    if select("#", ...) > 0 then stmt:bind(...) end
    stmt:step()
    stmt:close()
end

local function rows(conn, sql, ...)
    local stmt = conn:prepare(sql)
    if select("#", ...) > 0 then stmt:bind(...) end
    local out = {}
    while true do
        local row = stmt:step()
        if not row then break end
        out[#out + 1] = row
    end
    stmt:close()
    return out
end

function Store.init()
    local conn = open()
    if Device:canUseWAL() then
        conn:exec("PRAGMA journal_mode=WAL;")
    else
        conn:exec("PRAGMA journal_mode=TRUNCATE;")
    end
    conn:exec(SCHEMA)
    -- v1 databases lack chapters.partial; CREATE IF NOT EXISTS won't add it.
    local has_partial = false
    for _, col in ipairs(rows(conn, "PRAGMA table_info(chapters)")) do
        if col[2] == "partial" then has_partial = true end
    end
    if not has_partial then
        conn:exec("ALTER TABLE chapters ADD COLUMN partial TEXT NOT NULL DEFAULT '';")
    end
    conn:exec(string.format("PRAGMA user_version=%d;", SCHEMA_VERSION))
    conn:close()
end

-- Books -------------------------------------------------------------------

function Store.getBook(hash)
    local conn = open()
    local r = rows(conn, [[SELECT hash, title, enabled, spoil, last_pos, last_closed_at
                           FROM books WHERE hash = ?]], hash)[1]
    conn:close()
    if not r then return nil end
    return {
        hash = r[1], title = r[2],
        enabled = tonumber(r[3]) == 1, spoil = tonumber(r[4]) == 1,
        last_pos = tonumber(r[5]) or 0, last_closed_at = tonumber(r[6]) or 0,
    }
end

function Store.createBook(hash, title, enabled, spoil)
    local conn = open()
    run(conn, [[INSERT OR REPLACE INTO books (hash, title, enabled, spoil, last_pos, last_closed_at)
                VALUES (?, ?, ?, ?, 0, ?)]],
        hash, title or "", enabled and 1 or 0, spoil and 1 or 0, os.time())
    conn:close()
end

function Store.setBookFlags(hash, enabled, spoil)
    local conn = open()
    run(conn, "UPDATE books SET enabled = ?, spoil = ? WHERE hash = ?",
        enabled and 1 or 0, spoil and 1 or 0, hash)
    conn:close()
end

function Store.saveProgress(hash, pos, closed_at)
    local conn = open()
    run(conn, "UPDATE books SET last_pos = ?, last_closed_at = ? WHERE hash = ?",
        pos, closed_at, hash)
    conn:close()
end

function Store.deleteBookData(hash)
    local conn = open()
    for _, tbl in ipairs{ "chapters", "entities", "threads", "briefs", "remote_jobs" } do
        run(conn, "DELETE FROM " .. tbl .. " WHERE book = ?", hash)
    end
    run(conn, "DELETE FROM books WHERE hash = ?", hash)
    conn:close()
end

-- Chapters ----------------------------------------------------------------

function Store.replaceChapters(hash, chapters)
    local conn = open()
    conn:exec("BEGIN;")
    run(conn, "DELETE FROM chapters WHERE book = ?", hash)
    local stmt = conn:prepare([[INSERT INTO chapters (book, idx, title, start_xp, end_xp)
                                VALUES (?, ?, ?, ?, ?)]])
    for _, ch in ipairs(chapters) do
        stmt:bind(hash, ch.idx, ch.title or "", ch.start_xp, ch.end_xp or "")
        stmt:step()
        stmt:clearbind():reset()
    end
    stmt:close()
    conn:exec("COMMIT;")
    conn:close()
end

function Store.getChapters(hash)
    local conn = open()
    local rs = rows(conn, [[SELECT idx, title, start_xp, end_xp, status, summary, attempts
                            FROM chapters WHERE book = ? ORDER BY idx]], hash)
    conn:close()
    local out = {}
    for _, r in ipairs(rs) do
        out[#out + 1] = {
            idx = tonumber(r[1]), title = r[2], start_xp = r[3], end_xp = r[4],
            status = r[5], summary = r[6] or "", attempts = tonumber(r[7]) or 0,
        }
    end
    return out
end

function Store.saveChapterResult(hash, idx, status, summary)
    local conn = open()
    -- Keep part progress unless the chapter is done: a failed chapter retried
    -- later should resume, not re-send (and re-apply) its finished parts.
    run(conn, [[UPDATE chapters SET status = ?, summary = ?,
                partial = CASE WHEN ? = 'done' THEN '' ELSE partial END
                WHERE book = ? AND idx = ?]], status, summary or "", status, hash, idx)
    conn:close()
end

--[[ Progress of a chapter sent in several parts, so a restart resumes after
the last finished part instead of paying for it again. state is a table
{ done, parts, bytes, max_bytes, summaries }, or nil to clear it. ]]
function Store.savePartial(hash, idx, state)
    local conn = open()
    run(conn, "UPDATE chapters SET partial = ? WHERE book = ? AND idx = ?",
        state and JsonUtil.encode(state) or "", hash, idx)
    conn:close()
end

function Store.getPartial(hash, idx)
    local conn = open()
    local r = rows(conn, "SELECT partial FROM chapters WHERE book = ? AND idx = ?", hash, idx)[1]
    conn:close()
    local state = r and r[1] ~= "" and JsonUtil.decode(r[1])
    if type(state) ~= "table" then return nil end
    return state
end

function Store.bumpAttempts(hash, idx)
    local conn = open()
    run(conn, "UPDATE chapters SET attempts = attempts + 1 WHERE book = ? AND idx = ?", hash, idx)
    local r = rows(conn, "SELECT attempts FROM chapters WHERE book = ? AND idx = ?", hash, idx)[1]
    conn:close()
    return r and tonumber(r[1]) or 0
end

-- Hand a chapter to the external ingest, unless it is no longer waiting.
function Store.markRemote(hash, idx)
    local conn = open()
    run(conn, "UPDATE chapters SET status = 'remote' WHERE book = ? AND idx = ? AND status = 'pending'",
        hash, idx)
    conn:close()
end

function Store.setChapterStatus(hash, idx, status)
    local conn = open()
    run(conn, "UPDATE chapters SET status = ? WHERE book = ? AND idx = ?", status, hash, idx)
    conn:close()
end

-- Chapters handed to an external ingest server go back to the local queue.
function Store.releaseRemote(hash)
    local conn = open()
    run(conn, "UPDATE chapters SET status = 'pending' WHERE book = ? AND status = 'remote'", hash)
    conn:close()
end

function Store.resetFailed(hash)
    local conn = open()
    run(conn, [[UPDATE chapters SET status = 'pending', attempts = 0
                WHERE book = ? AND status = 'failed']], hash)
    conn:close()
end

function Store.chapterCounts(hash)
    local conn = open()
    local rs = rows(conn, "SELECT status, count(*) FROM chapters WHERE book = ? GROUP BY status", hash)
    conn:close()
    local counts = { pending = 0, done = 0, failed = 0, remote = 0, total = 0 }
    for _, r in ipairs(rs) do
        local n = tonumber(r[2]) or 0
        counts[r[1]] = n
        counts.total = counts.total + n
    end
    return counts
end

-- Entities ----------------------------------------------------------------

function Store.addEntityNote(hash, name, kind, idx, note)
    local conn = open()
    local r = rows(conn, "SELECT notes FROM entities WHERE book = ? AND name = ?", hash, name)[1]
    local notes = r and JsonUtil.decode(r[1]) or {}
    notes[#notes + 1] = { ch = idx, note = note }
    local encoded = JsonUtil.encode(notes) or "[]"
    if r then
        run(conn, "UPDATE entities SET notes = ?, last_chapter = ? WHERE book = ? AND name = ?",
            encoded, idx, hash, name)
    else
        run(conn, [[INSERT INTO entities (book, name, kind, first_chapter, last_chapter, notes)
                    VALUES (?, ?, ?, ?, ?, ?)]], hash, name, kind or "", idx, idx, encoded)
    end
    conn:close()
end

-- Entities that appeared up to max_idx, most recently seen first. Notes from
-- chapters after max_idx are dropped here, so callers can never leak them.
-- Names stored with and without quotes (older data) are one entity.
function Store.getEntities(hash, max_idx, limit)
    local conn = open()
    local rs = rows(conn, [[SELECT name, kind, first_chapter, last_chapter, notes FROM entities
                            WHERE book = ? AND first_chapter <= ?
                            ORDER BY last_chapter DESC]], hash, max_idx)
    conn:close()
    local out, by_name = {}, {}
    for _, r in ipairs(rs) do
        local notes = {}
        for _, n in ipairs(JsonUtil.decode(r[5]) or {}) do
            if type(n) == "table" and (tonumber(n.ch) or 0) <= max_idx then
                notes[#notes + 1] = n
            end
        end
        if #notes > 0 then
            local name = RaUtil.stripQuotes(r[1])
            local e = by_name[name]
            if not e then
                e = { name = name, kind = r[2], notes = {} }
                by_name[name] = e
                out[#out + 1] = e
            end
            for _, n in ipairs(notes) do e.notes[#e.notes + 1] = n end
        end
    end
    for _, e in ipairs(out) do
        -- Stable order by chapter, so the merged notes read in book order.
        for i, n in ipairs(e.notes) do n._i = i end
        table.sort(e.notes, function(a, b)
            local ca, cb = tonumber(a.ch) or 0, tonumber(b.ch) or 0
            if ca ~= cb then return ca < cb end
            return a._i < b._i
        end)
        for _, n in ipairs(e.notes) do n._i = nil end
        e.last_seen = tonumber(e.notes[#e.notes].ch) or 0
    end
    table.sort(out, function(a, b) return a.last_seen > b.last_seen end)
    if limit then
        for i = #out, limit + 1, -1 do out[i] = nil end
    end
    return out
end

-- Threads (setup -> payoff) -------------------------------------------------

function Store.addThread(hash, setup_pos, setup_text)
    local conn = open()
    run(conn, "INSERT INTO threads (book, setup_pos, setup_text) VALUES (?, ?, ?)",
        hash, setup_pos, setup_text)
    local id = tonumber(conn:rowexec("SELECT last_insert_rowid();"))
    conn:close()
    return id
end

function Store.resolveThread(hash, id, payoff_pos, payoff_text)
    local conn = open()
    run(conn, [[UPDATE threads SET payoff_pos = ?, payoff_text = ?, status = 'resolved'
                WHERE id = ? AND book = ? AND status = 'open']],
        payoff_pos, payoff_text or "", id, hash)
    conn:close()
end

function Store.getThreads(hash)
    local conn = open()
    local rs = rows(conn, [[SELECT id, setup_pos, setup_text, payoff_pos, payoff_text, status
                            FROM threads WHERE book = ? ORDER BY setup_pos]], hash)
    conn:close()
    local out = {}
    for _, r in ipairs(rs) do
        out[#out + 1] = {
            id = tonumber(r[1]), setup_pos = tonumber(r[2]), setup_text = r[3],
            payoff_pos = tonumber(r[4]), payoff_text = r[5] or "", status = r[6],
        }
    end
    return out
end

-- Briefs --------------------------------------------------------------------

function Store.saveBrief(hash, pos, text)
    local conn = open()
    run(conn, "INSERT INTO briefs (book, pos, created_at, text) VALUES (?, ?, ?, ?)",
        hash, pos, os.time(), text)
    conn:close()
end

function Store.getLastBrief(hash)
    local conn = open()
    local r = rows(conn, [[SELECT pos, created_at, text FROM briefs WHERE book = ?
                           ORDER BY id DESC LIMIT 1]], hash)[1]
    conn:close()
    if not r then return nil end
    return { pos = tonumber(r[1]), created_at = tonumber(r[2]), text = r[3] }
end

-- External ingest job ------------------------------------------------------

--[[ The book's job on an external ingest server ("Nạp ngoài"), as a table:
{ url, job_id, applied (last result seq stored), refs (server setup ref ->
local thread id), max_bytes, status, message, total, finished }. ]]
function Store.getRemoteJob(hash)
    local conn = open()
    local r = rows(conn, "SELECT state FROM remote_jobs WHERE book = ?", hash)[1]
    conn:close()
    local state = r and JsonUtil.decode(r[1])
    if type(state) ~= "table" then return nil end
    return state
end

function Store.saveRemoteJob(hash, state)
    local conn = open()
    run(conn, "INSERT OR REPLACE INTO remote_jobs (book, state) VALUES (?, ?)",
        hash, JsonUtil.encode(state) or "{}")
    conn:close()
end

function Store.deleteRemoteJob(hash)
    local conn = open()
    run(conn, "DELETE FROM remote_jobs WHERE book = ?", hash)
    conn:close()
end

-- Usage ---------------------------------------------------------------------

function Store.addUsage(model, tokens_in, tokens_out)
    local conn = open()
    local day = os.date("%Y-%m-%d")
    run(conn, "INSERT OR IGNORE INTO usage (day, model) VALUES (?, ?)", day, model)
    run(conn, [[UPDATE usage SET requests = requests + 1, tokens_in = tokens_in + ?,
                tokens_out = tokens_out + ? WHERE day = ? AND model = ?]],
        tokens_in or 0, tokens_out or 0, day, model)
    conn:close()
end

function Store.usageByMonth()
    local conn = open()
    local rs = rows(conn, [[SELECT substr(day, 1, 7), sum(requests), sum(tokens_in), sum(tokens_out)
                            FROM usage GROUP BY substr(day, 1, 7) ORDER BY 1 DESC LIMIT 6]])
    conn:close()
    local out = {}
    for _, r in ipairs(rs) do
        out[#out + 1] = { month = r[1], requests = tonumber(r[2]) or 0,
                          tokens_in = tonumber(r[3]) or 0, tokens_out = tonumber(r[4]) or 0 }
    end
    return out
end

return Store
