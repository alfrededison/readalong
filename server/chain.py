"""Chapter ingest chain, the server-side twin of readalong/ingest.lua.

Chapters are processed in order, one part at a time, because each prompt
carries the summaries of the chapters before it and the setups still open.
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


# The chain ------------------------------------------------------------------------

class Chain:
    """State of one book's ingest. Serialisable with to_dict()/from_dict().

    Threads opened before the job keep the plugin's ids ("client"); setups the
    job finds get a job-scoped ref ("job"). The model only sees numbers, so job
    threads are shown with ids above every client id.
    """

    def __init__(self, spec):
        self.language = spec.get("language") or "tiếng Việt"
        self.chapters = []
        for ch in spec["chapters"]:
            parts = [p for p in ch.get("parts", []) if isinstance(p, str)]
            if not parts:
                continue
            self.chapters.append({
                "idx": int(ch["idx"]),
                "title": str(ch.get("title") or ""),
                "parts": parts,
                "part_base": int(ch.get("part_base") or 0),
                "part_n": int(ch.get("part_n") or len(parts)),
                "done_summaries": [s for s in ch.get("done_summaries", []) if isinstance(s, str)],
            })
        self.chapters.sort(key=lambda c: c["idx"])
        # Summaries of chapters already done on the device, for "previous".
        self.done = {}
        for d in spec.get("done", []):
            if isinstance(d, dict) and isinstance(d.get("summary"), str) and d["summary"] != "":
                self.done[int(d["idx"])] = (str(d.get("title") or ""), d["summary"])
        self.open = []  # [{"key": ["client"|"job", id], "text": str}] in reading order
        client_max = 0
        for t in spec.get("open_threads", []):
            tid = int(t["id"])
            client_max = max(client_max, tid)
            self.open.append({"key": ["client", tid], "text": str(t.get("text") or "")})
        self.job_base = client_max
        self.next_ref = 1
        self.ci = 0
        self.pi = 0
        self.summaries = []
        self.parts_out = []
        self.attempts = 0
        self.strict = None
        self.seq = 0

    # Serialisation -------------------------------------------------------------
    FIELDS = ("language", "chapters", "done", "open", "job_base", "next_ref", "ci", "pi",
              "summaries", "parts_out", "attempts", "strict", "seq")

    def to_dict(self):
        d = {k: getattr(self, k) for k in self.FIELDS}
        d["done"] = [[k, v[0], v[1]] for k, v in self.done.items()]
        return d

    @classmethod
    def from_dict(cls, d):
        self = cls.__new__(cls)
        for k in cls.FIELDS:
            setattr(self, k, d[k])
        self.done = {int(k): (t, s) for k, t, s in d["done"]}
        return self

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
