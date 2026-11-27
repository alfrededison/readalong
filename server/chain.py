"""Chapter ingest chains for the server.

Chain is the twin of readalong/ingest.lua: chapters in order, one part at a
time, because each prompt carries the summaries of the chapters before it and
the setups still open. ParallelChain trades that context for speed: a first
pass reads every part on its own, a second pass looks for payoffs of the
setups the first pass found earlier in the book, and requests of either pass
can run at the same time.

Both hand out work as tasks (next_task, then answer / fail / release) and
produce the same chapter results, so the plugin cannot tell them apart.
Everything here is pure (no I/O) so it can be tested without an engine.

The prompt text must stay identical to Prompts.chapter in
readalong.koplugin/readalong/prompts.lua: tests/test_server.py renders both
and compares them.
"""
import json
import re

MAX_OPEN_THREADS = 40
MAX_ENTITIES = 12
MAX_SETUPS = 5
MAX_ATTEMPTS = 3
RETRY_ERROR = 30         # seconds before retrying a failed request, times the attempt number
MAX_CANDIDATES = 150     # setups listed in a second-pass prompt (the most recent)

ELLIPSIS = "…"


def truncate(s, n, ellipsis=ELLIPSIS):
    """RaUtil.truncate: at most n UTF-8 bytes, never inside a character."""
    if not isinstance(s, str):
        return ""
    b = s.encode("utf-8")
    if len(b) <= n:
        return s
    cut = n
    while cut > 0 and cut < len(b) and 0x80 <= b[cut] <= 0xBF:
        cut -= 1
    return b[:cut].decode("utf-8") + ellipsis


def trim(s):
    return s.strip() if isinstance(s, str) else ""


# Prompts (keep in sync with prompts.lua) -------------------------------------

def system_prompt(language):
    return ("Bạn là trợ lý đọc sách. Bạn chỉ dựa vào văn bản được cung cấp, "
            "không dùng hiểu biết bên ngoài về cuốn sách hay tác giả kể cả khi bạn nhận ra nó, "
            "không bịa chi tiết. Luôn trả lời bằng " + language + ".")


def language_rule(language):
    return ("- Viết bằng " + language + ". Tên riêng giữ đúng cách viết trong sách. "
            "Thuật ngữ hay từ ngữ đặc thù của sách nếu giữ nguyên bản gốc thì đặt trong ngoặc kép, "
            "có thể kèm giải nghĩa ngắn, ví dụ “Sinfonietta” (bản giao hưởng nhỏ). "
            "Tên riêng viết bằng hệ chữ khác với " + language + " cũng đặt trong ngoặc kép. "
            "Ngoài các trích dẫn đó, không chèn chữ hay ký tự của ngôn ngữ khác.")


SCHEMA = """{
  "summary": "tóm tắt 120-220 từ",
  "entities": [{"name": "tên", "kind": "character | concept | place | other", "note": "một câu: phần này cho biết thêm điều gì về nó"}],
  "setups": [{"text": "một câu mô tả điều tác giả cài cắm, hứa sẽ nói sau, hoặc câu hỏi bỏ ngỏ", "quote": "trích nguyên văn 5-12 từ ngay tại chỗ đó"}],
  "payoffs": [{"thread_id": 0, "text": "một hai câu: điều đó được giải đáp thế nào ở đây", "quote": "trích nguyên văn 5-12 từ ngay tại chỗ đó"}]
}"""


def chapter_messages(title, text, part_i, part_n, open_threads, previous, language, strict=None):
    """Prompts.chapter. open_threads: [(prompt_id, setup_text)], previous:
    [(title, summary)], strict: None or "json". Returns (system, user)."""
    out = [
        "Dưới đây là một phần của cuốn sách. Hãy đọc kỹ rồi trả về MỘT đối tượng JSON, "
        "không kèm chữ nào khác, theo đúng cấu trúc:",
        SCHEMA,
        "Quy tắc:\n"
        "- summary: kể lại các diễn biến hoặc luận điểm chính theo thứ tự, nói rõ ai làm gì, "
        "vì sao và dẫn đến đâu. Ưu tiên điều người đọc cần nhớ để hiểu phần sau; "
        "bỏ chi tiết trang trí (đồ vật, cảnh vật, thông số) trừ khi văn bản nhấn mạnh chúng.\n"
        "- entities: chỉ nhân vật, nơi chốn, tổ chức hay khái niệm có vai trò thật sự trong phần này, "
        "thường 3-8 mục, tối đa 12; không thêm cho đủ số lượng, bỏ đồ vật hay địa điểm chỉ thoáng qua. "
        "Dùng đúng một cách gọi tên cho mỗi mục.\n"
        "- setups: tối đa 5 mục, chỉ những câu hỏi, bí ẩn hay điều được hứa hẹn mà CHƯA được giải đáp "
        "ngay trong phần này; việc đã diễn ra trọn vẹn trong phần này thì không tính. "
        "Không có thì trả mảng rỗng.\n"
        "- payoffs: chỉ dùng thread_id có trong danh sách \"Các điểm còn để ngỏ\" bên dưới, "
        "và chỉ khi phần này thật sự giải đáp nó; không có thì trả mảng rỗng.\n"
        "- quote phải chép đúng từng chữ từ văn bản.\n"
        + language_rule(language),
    ]
    if strict:
        out.append("QUAN TRỌNG: lần trước câu trả lời không phải JSON hợp lệ. "
                   "Chỉ trả về JSON, bắt đầu bằng { và kết thúc bằng }.")
    if previous:
        lines = ["Bối cảnh, tóm tắt các chương ngay trước:"]
        for p_title, p_summary in previous:
            lines.append("- " + p_title + ": " + truncate(p_summary, 500))
        out.append("\n".join(lines))
    if open_threads:
        lines = ["Các điểm còn để ngỏ từ những phần trước:"]
        for tid, t_text in open_threads:
            lines.append("- thread_id %d: %s" % (tid, truncate(t_text, 200)))
        out.append("\n".join(lines))
    else:
        out.append("Các điểm còn để ngỏ từ những phần trước: (chưa có)")
    heading = "Chương: " + (title or "")
    if (part_n or 1) > 1:
        heading += " (đoạn %d/%d của chương)" % (part_i, part_n)
    out.append(heading + "\n<<<\n" + text + "\n>>>")
    return system_prompt(language), "\n\n".join(out)


def payoff_messages(title, text, part_i, part_n, candidates, language, strict=None):
    """Second pass of ParallelChain (server only, no twin in the plugin).
    candidates: [(prompt_id, chapter_title, setup_text)] from earlier parts."""
    lines = ["Các điểm tác giả đã cài cắm hoặc để ngỏ ở những phần TRƯỚC:"]
    for tid, ch_title, t_text in candidates:
        lines.append("- thread_id %d (%s): %s" % (tid, ch_title, truncate(t_text, 200)))
    out = [
        "Dưới đây là một phần của cuốn sách và danh sách các điểm tác giả đã cài cắm hoặc để ngỏ "
        "ở những phần trước nó. Hãy tìm những điểm mà phần này thật sự giải đáp, rồi trả về MỘT "
        "đối tượng JSON, không kèm chữ nào khác, theo đúng cấu trúc:",
        '{\n  "payoffs": [{"thread_id": 0, "text": "một hai câu: điều đó được giải đáp thế nào ở đây", '
        '"quote": "trích nguyên văn 5-12 từ ngay tại chỗ đó"}]\n}',
        "Quy tắc:\n"
        "- chỉ dùng thread_id có trong danh sách bên dưới, và chỉ khi phần này đưa ra lời giải "
        "hay câu trả lời, không tính việc chỉ nhắc lại câu hỏi; không có thì trả mảng rỗng.\n"
        "- quote phải chép đúng từng chữ từ văn bản.\n"
        + language_rule(language),
    ]
    if strict:
        out.append("QUAN TRỌNG: lần trước câu trả lời không phải JSON hợp lệ. "
                   "Chỉ trả về JSON, bắt đầu bằng { và kết thúc bằng }.")
    out.append("\n".join(lines))
    heading = "Chương: " + (title or "")
    if (part_n or 1) > 1:
        heading += " (đoạn %d/%d của chương)" % (part_i, part_n)
    out.append(heading + "\n<<<\n" + text + "\n>>>")
    return system_prompt(language), "\n\n".join(out)


# Model output -------------------------------------------------------------------

def extract_json(text):
    """JsonUtil.extract: raw text, then a ``` fenced block, then the outermost {...}."""
    if not isinstance(text, str):
        return None

    def decode(s):
        try:
            v = json.loads(s)
        except (ValueError, RecursionError):
            return None
        return v if isinstance(v, (dict, list)) else None

    res = decode(text)
    if res is not None:
        return res
    m = re.search(r"```\w*\s*(.*?)```", text, re.S)
    if m:
        res = decode(m.group(1))
        if res is not None:
            return res
    first, last = text.find("{"), text.rfind("}")
    if first != -1 and last > first:
        return decode(text[first:last + 1])
    return None


def usable(data):
    return isinstance(data, dict) and isinstance(data.get("summary"), str)


def clean_entities(data):
    out = []
    ents = data.get("entities")
    if isinstance(ents, list):
        for i, e in enumerate(ents):
            if i >= MAX_ENTITIES:
                break
            if (isinstance(e, dict) and isinstance(e.get("name"), str) and trim(e["name"]) != ""
                    and isinstance(e.get("note"), str)):
                out.append({"name": e["name"], "note": e["note"],
                            "kind": e["kind"] if isinstance(e.get("kind"), str) else ""})
    return out


def clean_setups(data):
    """The setups the plugin will store (same caps as Ingest.storePart)."""
    out = []
    sets = data.get("setups")
    if isinstance(sets, list):
        for i, s in enumerate(sets):
            if i >= MAX_SETUPS:
                break
            if isinstance(s, dict) and isinstance(s.get("text"), str) and trim(s["text"]) != "":
                out.append({"text": s["text"],
                            "quote": s.get("quote") if isinstance(s.get("quote"), str) else ""})
    return out


def parse_spec(spec):
    """The upload, validated: (language, chapters, done, client open threads)."""
    language = spec.get("language") or "tiếng Việt"
    chapters = []
    for ch in spec["chapters"]:
        parts = [p for p in ch.get("parts", []) if isinstance(p, str)]
        if not parts:
            continue
        chapters.append({
            "idx": int(ch["idx"]),
            "title": str(ch.get("title") or ""),
            "parts": parts,
            "part_base": int(ch.get("part_base") or 0),
            "part_n": int(ch.get("part_n") or len(parts)),
            "done_summaries": [s for s in ch.get("done_summaries", []) if isinstance(s, str)],
        })
    chapters.sort(key=lambda c: c["idx"])
    # Summaries of chapters already done on the device, for "previous".
    done = {}
    for d in spec.get("done", []):
        if isinstance(d, dict) and isinstance(d.get("summary"), str) and d["summary"] != "":
            done[int(d["idx"])] = (str(d.get("title") or ""), d["summary"])
    open_threads = []  # [{"key": ["client"|"job", id], "text": str}] in reading order
    for t in spec.get("open_threads", []):
        open_threads.append({"key": ["client", int(t["id"])], "text": str(t.get("text") or "")})
    return language, chapters, done, open_threads


def load_chain(d):
    """Rebuild a chain saved with to_dict(). Files from before ParallelChain
    have no "kind" and are sequential."""
    if d.get("kind") == "parallel":
        return ParallelChain.from_dict(d)
    return Chain.from_dict(d)


# The chain ------------------------------------------------------------------------

class Chain:
    """State of one book's ingest. Serialisable with to_dict()/from_dict().

    Threads opened before the job keep the plugin's ids ("client"); setups the
    job finds get a job-scoped ref ("job"). The model only sees numbers, so job
    threads are shown with ids above every client id.
    """

    kind = "seq"

    def __init__(self, spec):
        self.language, self.chapters, self.done, self.open = parse_spec(spec)
        self.job_base = max([t["key"][1] for t in self.open] or [0])
        self.next_ref = 1
        self.ci = 0
        self.pi = 0
        self.summaries = []
        self.parts_out = []
        self.attempts = 0
        self.strict = None
        self.seq = 0
        self.not_before = 0
        self.busy = False  # a request is out (not saved: lost requests are sent again)

    # Serialisation -------------------------------------------------------------
    FIELDS = ("language", "chapters", "done", "open", "job_base", "next_ref", "ci", "pi",
              "summaries", "parts_out", "attempts", "strict", "seq", "not_before")

    def to_dict(self):
        d = {k: getattr(self, k) for k in self.FIELDS}
        d["done"] = [[k, v[0], v[1]] for k, v in self.done.items()]
        d["kind"] = self.kind
        return d

    @classmethod
    def from_dict(cls, d):
        self = cls.__new__(cls)
        for k in cls.FIELDS:
            setattr(self, k, d.get(k, 0 if k == "not_before" else None))
        self.done = {int(k): (t, s) for k, t, s in d["done"]}
        self.busy = False
        return self

    # Tasks (the interface the job runner uses) -------------------------------------
    def next_task(self, now):
        if self.busy or self.finished() or now < self.not_before:
            return None
        system, user, shown = self.next_prompt()
        ch = self.current()
        self.busy = True
        return {"system": system, "user": user, "shown": shown,
                "label": "ch%d part %d/%d" % (ch["idx"], ch["part_base"] + self.pi + 1, ch["part_n"])}

    def answer(self, task, text):
        """Returns the chapter results that became final."""
        self.busy = False
        out = self.on_answer(text, task["shown"])
        return [] if out == "retry" else out

    def fail(self, task, now):
        self.busy = False
        out = self.on_failure()
        if not out:  # same part again, after a pause
            self.not_before = now + RETRY_ERROR * self.attempts
        return out

    def release(self, task):
        """The request did not count (quota, overload, cancelled): hand it out again."""
        self.busy = False

    def running(self):
        return 1 if self.busy else 0

    def wait_hint(self, now):
        """Seconds until a task can be handed out, when only a pause holds it."""
        if self.busy or self.finished():
            return 0
        return max(0, self.not_before - now)

    # Progress ------------------------------------------------------------------
    def finished(self):
        return self.ci >= len(self.chapters)

    def total(self):
        return len(self.chapters)

    def current(self):
        return self.chapters[self.ci]

    def prompt_id(self, key):
        return key[1] if key[0] == "client" else self.job_base + key[1]

    def previous(self, idx):
        prev = [(i, t, s) for i, (t, s) in self.done.items() if i < idx]
        prev.sort()
        return [(t, s) for _, t, s in prev[-3:]]

    def next_prompt(self):
        """(system, user, open_threads_shown) for the next request."""
        ch = self.current()
        shown = self.open[-MAX_OPEN_THREADS:]
        threads = [(self.prompt_id(t["key"]), t["text"]) for t in shown]
        system, user = chapter_messages(
            ch["title"], ch["parts"][self.pi], ch["part_base"] + self.pi + 1, ch["part_n"],
            threads, self.previous(ch["idx"]), self.language, self.strict)
        return system, user, shown

    def on_answer(self, text, shown):
        """Feed the model's answer for next_prompt(). Returns "retry" when the
        same part must be asked again (with a stricter prompt), else the list
        of chapter results that became final (possibly empty)."""
        data = extract_json(text)
        if not usable(data):
            if not self.strict:
                self.strict = "json"
                return "retry"
            data = {"summary": truncate(trim(text), 3000)}
        self.strict = None
        self.parts_out.append(self.apply(data, shown))
        self.summaries.append(trim(data["summary"]))
        self.attempts = 0
        return self.advance()

    def on_failure(self):
        """A request failed for a reason other than quota or auth. Returns the
        chapter results that became final (the chapter fails after
        MAX_ATTEMPTS), or [] to try the part again."""
        self.attempts += 1
        if self.attempts < MAX_ATTEMPTS:
            return []
        return [self.close_chapter("failed")]

    def advance(self):
        ch = self.current()
        self.pi += 1
        if self.pi < len(ch["parts"]):
            return []
        return [self.close_chapter("done")]

    def close_chapter(self, status):
        ch = self.current()
        summaries = ch["done_summaries"] + self.summaries
        summary = "\n\n".join(summaries)
        self.seq += 1
        result = {
            "seq": self.seq,
            "idx": ch["idx"],
            "status": status,
            "summary": summary,
            "summaries": summaries,
            "part_base": ch["part_base"],
            "part_n": ch["part_n"],
            "parts": self.parts_out,
        }
        if status == "done" and summary != "":
            self.done[ch["idx"]] = (ch["title"], summary)
        self.ci += 1
        self.pi = 0
        self.summaries = []
        self.parts_out = []
        self.attempts = 0
        self.strict = None
        return result

    def apply(self, data, shown):
        """Validate one part's answer like Ingest:applyPart, update the open
        threads, and return what the plugin needs to store it."""
        out = {"summary": trim(data["summary"]), "entities": [], "setups": [], "payoffs": []}
        ents = data.get("entities")
        if isinstance(ents, list):
            for i, e in enumerate(ents):
                if i >= MAX_ENTITIES:
                    break
                if (isinstance(e, dict) and isinstance(e.get("name"), str) and trim(e["name"]) != ""
                        and isinstance(e.get("note"), str)):
                    out["entities"].append({
                        "name": e["name"], "note": e["note"],
                        "kind": e["kind"] if isinstance(e.get("kind"), str) else "",
                    })
        # Payoffs first, so a setup from this same part cannot be closed by a
        # made-up id. Only threads shown in the prompt can be resolved.
        known = {self.prompt_id(t["key"]): t for t in shown}
        pays = data.get("payoffs")
        if isinstance(pays, list):
            for p in pays:
                if not isinstance(p, dict):
                    continue
                try:
                    tid = int(p.get("thread_id"))
                except (TypeError, ValueError):
                    continue
                t = known.get(tid)
                if t and isinstance(p.get("text"), str) and trim(p["text"]) != "":
                    del known[tid]
                    out["payoffs"].append({"thread": list(t["key"]), "text": p["text"],
                                           "quote": p.get("quote") if isinstance(p.get("quote"), str) else ""})
                    self.open = [o for o in self.open if o["key"] != t["key"]]
        sets = data.get("setups")
        if isinstance(sets, list):
            for i, s in enumerate(sets):
                if i >= MAX_SETUPS:
                    break
                if isinstance(s, dict) and isinstance(s.get("text"), str) and trim(s["text"]) != "":
                    ref = self.next_ref
                    self.next_ref += 1
                    out["setups"].append({"ref": ref, "text": s["text"],
                                          "quote": s.get("quote") if isinstance(s.get("quote"), str) else ""})
                    self.open.append({"key": ["job", ref], "text": truncate(trim(s["text"]), 400)})
        return out


class ParallelChain:
    """Two passes over the parts of every chapter, each request independent.

    Pass 1 of a part asks for its summary, entities and setups, with the
    summaries of chapters done on the device as the only context. Pass 2 of a
    part lists every setup found before it (by pass 1, plus the threads open on
    the device) and asks which of them this part answers; it can start once
    pass 1 has finished for every earlier part. A chapter's result goes out
    once both passes are done for it and for every chapter before it. A thread
    answered in several places keeps its first payoff.

    A part whose pass 1 keeps failing fails its chapter: the parts before it
    are delivered, the ones after it are dropped. A pass 2 that keeps failing
    only costs that part its payoffs.
    """
    kind = "parallel"
    FIELDS = ("language", "chapters", "done", "open", "job_base", "next_ref", "units",
              "ci", "seq", "resolved")

    def __init__(self, spec):
        self.language, self.chapters, self.done, self.open = parse_spec(spec)
        self.job_base = max([t["key"][1] for t in self.open] or [0])
        self.next_ref = 1
        self.units = []
        for ci, ch in enumerate(self.chapters):
            for pi in range(len(ch["parts"])):
                self.units.append({"ci": ci, "pi": pi, "p1": None, "p1_failed": False, "p2": None,
                                   "attempts": [0, 0], "strict": [None, None], "not_before": [0, 0]})
        self.ci = 0          # next chapter to deliver
        self.seq = 0
        self.resolved = []   # thread keys already answered by a delivered chapter
        self.in_flight = set()

    def to_dict(self):
        d = {k: getattr(self, k) for k in self.FIELDS}
        d["done"] = [[k, v[0], v[1]] for k, v in self.done.items()]
        d["kind"] = self.kind
        return d

    @classmethod
    def from_dict(cls, d):
        self = cls.__new__(cls)
        for k in cls.FIELDS:
            setattr(self, k, d[k])
        self.done = {int(k): (t, s) for k, t, s in d["done"]}
        self.in_flight = set()
        return self

    # Progress ------------------------------------------------------------------
    def finished(self):
        return self.ci >= len(self.chapters)

    def total(self):
        return len(self.chapters)

    def running(self):
        return len(self.in_flight)

    def prompt_id(self, key):
        return key[1] if key[0] == "client" else self.job_base + key[1]

    def previous(self, idx):
        prev = sorted((i, t, s) for i, (t, s) in self.done.items() if i < idx)
        return [(t, s) for _, t, s in prev[-3:]]

    def dropped(self, u):
        """A part after a part of the same chapter whose pass 1 failed."""
        unit = self.units[u]
        k = u - 1
        while k >= 0 and self.units[k]["ci"] == unit["ci"]:
            if self.units[k]["p1_failed"]:
                return True
            k -= 1
        return False

    def p1_settled(self, u):
        unit = self.units[u]
        return unit["p1"] is not None or unit["p1_failed"] or self.dropped(u)

    def candidates(self, u):
        """Threads a payoff in part u may close: the device's open threads, then
        setups of earlier parts that will be delivered, in reading order."""
        out = [(t["key"], "", t["text"]) for t in self.open]
        for k in range(u):
            unit = self.units[k]
            if unit["p1"] is None or self.dropped(k):
                continue
            title = self.chapters[unit["ci"]]["title"]
            for st in unit["p1"]["setups"]:
                out.append((["job", st["ref"]], title, truncate(trim(st["text"]), 400)))
        return out[-MAX_CANDIDATES:]

    # Tasks ---------------------------------------------------------------------
    def pass2_ready(self):
        """Parts whose pass 2 can start: pass 1 settled for every part before."""
        out = []
        for u, unit in enumerate(self.units):
            if unit["p2"] is None and not self.dropped(u) and not unit["p1_failed"]:
                out.append(u)
            if not self.p1_settled(u):
                break
        return out

    def settle(self):
        """Parts with nothing before them to answer need no pass-2 request."""
        for u in self.pass2_ready():
            if (2, u) not in self.in_flight and not self.candidates(u):
                self.units[u]["p2"] = []

    def next_task(self, now):
        self.settle()
        # Pass 2 first: it is what lets chapters be delivered.
        for u in self.pass2_ready():
            unit = self.units[u]
            if unit["p2"] is None and (2, u) not in self.in_flight and now >= unit["not_before"][1]:
                return self.task(2, u, self.candidates(u))
        for u, unit in enumerate(self.units):
            if unit["p1"] is None and not unit["p1_failed"] and (1, u) not in self.in_flight \
                    and now >= unit["not_before"][0] and not self.dropped(u):
                return self.task(1, u, None)
        return None

    def task(self, pas, u, cands):
        unit = self.units[u]
        ch = self.chapters[unit["ci"]]
        part_i = ch["part_base"] + unit["pi"] + 1
        text = ch["parts"][unit["pi"]]
        strict = unit["strict"][pas - 1]
        if pas == 1:
            system, user = chapter_messages(ch["title"], text, part_i, ch["part_n"], [],
                                            self.previous(ch["idx"]), self.language, strict)
        else:
            system, user = payoff_messages(ch["title"], text, part_i, ch["part_n"],
                                           [(self.prompt_id(k), t, x) for k, t, x in cands],
                                           self.language, strict)
        self.in_flight.add((pas, u))
        return {"pass": pas, "unit": u, "system": system, "user": user,
                "candidates": [k for k, _, _ in cands] if cands else [],
                "label": "ch%d part %d/%d pass %d" % (ch["idx"], part_i, ch["part_n"], pas)}

    def answer(self, task, text):
        pas, u = task["pass"], task["unit"]
        self.in_flight.discard((pas, u))
        unit = self.units[u]
        data = extract_json(text)
        if pas == 1:
            if not usable(data):
                if not unit["strict"][0]:
                    unit["strict"][0] = "json"
                    return []
                data = {"summary": truncate(trim(text), 3000)}
            setups = clean_setups(data)
            for st in setups:
                st["ref"] = self.next_ref
                self.next_ref += 1
            unit["p1"] = {"summary": trim(data["summary"]), "entities": clean_entities(data),
                          "setups": setups}
        else:
            if not isinstance(data, dict) or not isinstance(data.get("payoffs"), list):
                if not unit["strict"][1]:
                    unit["strict"][1] = "json"
                    return []
                data = {"payoffs": []}
            by_id = {self.prompt_id(k): k for k in task["candidates"]}
            pays, seen = [], set()
            for p in data["payoffs"]:
                if not isinstance(p, dict):
                    continue
                try:
                    tid = int(p.get("thread_id"))
                except (TypeError, ValueError):
                    continue
                key = by_id.get(tid)
                if key and tid not in seen and isinstance(p.get("text"), str) and trim(p["text"]) != "":
                    seen.add(tid)
                    pays.append({"thread": list(key), "text": p["text"],
                                 "quote": p.get("quote") if isinstance(p.get("quote"), str) else ""})
            unit["p2"] = pays
        unit["attempts"][pas - 1] = 0
        return self.deliver()

    def fail(self, task, now):
        pas, u = task["pass"], task["unit"]
        self.in_flight.discard((pas, u))
        unit = self.units[u]
        unit["attempts"][pas - 1] += 1
        if unit["attempts"][pas - 1] < MAX_ATTEMPTS:
            unit["not_before"][pas - 1] = now + RETRY_ERROR * unit["attempts"][pas - 1]
            return []
        if pas == 1:
            unit["p1_failed"] = True
        else:
            unit["p2"] = []  # give up on this part's payoffs, keep the rest
        return self.deliver()

    def release(self, task):
        self.in_flight.discard((task["pass"], task["unit"]))

    def wait_hint(self, now):
        """Seconds until the next paused request may go, counting only requests
        still to send (other requests may be out meanwhile)."""
        if self.finished():
            return 0
        waits = []
        for u in self.pass2_ready():
            unit = self.units[u]
            if unit["p2"] is None and (2, u) not in self.in_flight:
                waits.append(unit["not_before"][1] - now)
        for u, unit in enumerate(self.units):
            if unit["p1"] is None and not unit["p1_failed"] and not self.dropped(u) \
                    and (1, u) not in self.in_flight:
                waits.append(unit["not_before"][0] - now)
        if any(w <= 0 for w in waits):
            return 0  # something can go now
        return min(waits) if waits else 0

    # Delivery --------------------------------------------------------------------
    def deliver(self):
        """Results of the chapters, in order, whose parts are all settled."""
        self.settle()
        out = []
        while not self.finished():
            units = [k for k, unit in enumerate(self.units) if unit["ci"] == self.ci]
            parts, status = [], "done"
            for k in units:
                unit = self.units[k]
                if self.dropped(k):
                    break
                if unit["p1_failed"]:
                    status = "failed"
                    break
                if unit["p1"] is None or unit["p2"] is None:
                    return out
                parts.append(k)
            out.append(self.close_chapter(status, parts))
        return out

    def close_chapter(self, status, unit_ids):
        ch = self.chapters[self.ci]
        resolved = {tuple(k) for k in self.resolved}
        parts = []
        for k in unit_ids:
            unit = self.units[k]
            pays = []
            for p in unit["p2"]:
                key = tuple(p["thread"])
                if key not in resolved:
                    resolved.add(key)
                    pays.append(p)
            parts.append({"summary": unit["p1"]["summary"], "entities": unit["p1"]["entities"],
                          "setups": unit["p1"]["setups"], "payoffs": pays})
        self.resolved = [list(k) for k in resolved]
        summaries = ch["done_summaries"] + [p["summary"] for p in parts]
        summary = "\n\n".join(summaries)
        self.seq += 1
        # self.done is not extended: pass 1 of a later part would then get a
        # far earlier chapter as "the chapter just before".
        self.ci += 1
        return {"seq": self.seq, "idx": ch["idx"], "status": status, "summary": summary,
                "summaries": summaries, "part_base": ch["part_base"], "part_n": ch["part_n"],
                "parts": parts}
