"""Minimal OpenAI-compatible mock for driving the plugin inside a real KOReader.

    python3 tests/mock_llm.py [PORT] [LOG.jsonl] [DELAY_SECONDS]

Point the plugin's custom provider at http://<host>:PORT/v1 (from an Android
emulator the host is 10.0.2.2). Chapter requests get JSON with a setup quoting
a line ~60% into the part and a payoff for the first open thread; other
requests get plain text. Every request is logged as one JSON line.
"""
import json, re, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
LOG = sys.argv[2] if len(sys.argv) > 2 else "mock_llm.jsonl"
DELAY = float(sys.argv[3]) if len(sys.argv) > 3 else 1.5
count = 0


def reply_for(user):
    global count
    m = re.search(r"Chương: (.*?)(?: \(đoạn.*)?\n<<<\n(.*)\n>>>", user, re.S)
    if m:
        title, part = m.group(1), m.group(2)
        lines = [l for l in part.split("\n") if len(l.split()) >= 8]
        out = {"summary": f"[mock] {title}: {len(part.split())} từ trong đoạn này.",
               "entities": [{"name": "Hệ thống", "kind": "concept", "note": f"Xuất hiện trong {title}."}],
               "setups": [], "payoffs": []}
        if lines:
            quote = " ".join(lines[int(len(lines) * 0.6)].split()[:10])
            out["setups"].append({"text": f"[mock] Điểm để ngỏ số {count} trong {title}", "quote": quote})
        tid = re.search(r"thread_id (\d+):", user)
        if tid:
            out["payoffs"].append({"thread_id": int(tid.group(1)),
                                   "text": f"[mock] Được giải đáp trong {title}.", "quote": "không có"})
        return json.dumps(out, ensure_ascii=False), {"kind": "chapter", "title": title, "bytes": len(part),
                                                     "quote": out["setups"][0]["quote"] if out["setups"] else None}
    if "CẦN NHỚ" in user or "CHƯƠNG ĐANG ĐỌC" in user:
        text = ("TRƯỚC ĐÓ\n[mock] Bản nhắc lại thử từ server giả.\n\n"
                "CHƯƠNG ĐANG ĐỌC\n[mock] Phần đã đọc dài %d byte.\n\nCẦN NHỚ\n[mock] Các điểm còn để ngỏ." % len(user))
        return text, {"kind": "brief", "bytes": len(user)}
    return "pong", {"kind": "other", "bytes": len(user)}


class H(BaseHTTPRequestHandler):
    def do_POST(self):
        global count
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        count += 1
        user = body["messages"][-1]["content"]
        time.sleep(DELAY)
        content, info = reply_for(user)
        info.update(n=count, t=time.time(), path=self.path, json_mode="response_format" in body)
        with open(LOG, "a") as f:
            f.write(json.dumps(info, ensure_ascii=False) + "\n")
        data = json.dumps({"choices": [{"message": {"role": "assistant", "content": content}}],
                           "usage": {"prompt_tokens": len(user) // 4, "completion_tokens": 150}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
