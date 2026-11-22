"""Writes the promo's index.html and scene files. The output is plain HTML that Studio can edit;
this script only saves retyping the shared styles while the film is being built."""
import json, math, os, re, subprocess, sys

OUT = sys.argv[1]
MUSIC_SRC = ".media/audio/bgm/bgm_004.wav"  # playful, curious pizzicato; steady level, sits under the voice
MUSIC_FROM = 0.0
VO_LEAD, VO_TAIL = 0.3, 0.45  # silence before and after each narration line inside its scene

# The voice is the clock: a scene lasts as long as its narration line needs, never less than
# its picture needs. Replace assets/audio/vo/<scene>.wav with a better take and rebuild.
MIN = {"s1-forget": 4.4, "s2-skim": 6.0, "s3-reveal": 3.6, "s4a-recall": 9.0, "s4b-ahead": 8.6,
       "s4c-push": 4.6, "s5-claim": 4.8, "s6-soon": 3.2, "s7-end": 5.0}


VOICE_DIR = "assets/voice"  # <scene>.wav per line, script.json (the lines), words.json (word times)
EXTRA_TAIL = {"s3-reveal": 1.15}  # the name needs to stand after the line that ends on it


def vo_seconds(sid):
    p = os.path.join(OUT, VOICE_DIR, sid + ".wav")
    if not os.path.exists(p):
        return 0.0
    return float(subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", p]))


VO = {sid: vo_seconds(sid) for sid in MIN}
DUR = {sid: max(MIN[sid], math.ceil((VO_LEAD + VO[sid] + VO_TAIL + EXTRA_TAIL.get(sid, 0)) * 10) / 10) for sid in MIN}
SCENES = [(sid, DUR[sid]) for sid in MIN]
TOTAL = round(sum(d for _, d in SCENES), 2)


def f(x):
    return f"{x:.2f}".rstrip("0").rstrip(".")


def _load(name):
    p = os.path.join(OUT, VOICE_DIR, name)
    return json.load(open(p)) if os.path.exists(p) else {}


SCRIPT, WORDS = _load("script.json"), _load("words.json")
# Where the transcript's word count differs from the script's (a number read as one token),
# the phrase times are read off words.json by hand. Redo these when that line is re-voiced.
AT_BY_HAND = {("s2-skim", "thì nhanh thật"): 1.9, ("s2-skim", "cả cuốn sách"): 3.5,
              ("s2-skim", "hai trăm"): 4.5, ("s2-skim", "đọng lại"): 5.9}


def at(sid, phrase, default):
    """Scene-local second at which the narration starts saying `phrase`."""
    if (sid, phrase) in AT_BY_HAND and sid in WORDS:
        return round(VO_LEAD + AT_BY_HAND[(sid, phrase)], 2)
    norm = lambda t: re.sub(r"[^\w\s]", "", t.lower()).split()
    script, target, words = norm(SCRIPT.get(sid, "")), norm(phrase), WORDS.get(sid)
    if not script or not words:
        return default
    idx = next((i for i in range(len(script)) if script[i:i + len(target)] == target), None)
    if idx is None:
        return default
    t = words[idx]["start"] if len(words) == len(script) else VO[sid] * idx / len(script)
    return round(VO_LEAD + t, 2)


SUB = {}  # "@NAME@" in a scene's markup or script becomes this number

FONT = """@font-face {
      font-family: "Noto Sans";
      src: url("assets/fonts/NotoSans.ttf");
      font-weight: 100 900;
      font-stretch: 62.5% 100%;
    }"""

COMMON = FONT + """
    #root { position: absolute; inset: 0; font-family: "Noto Sans", sans-serif; color: var(--ink, #0b0b0b); }
    .layer { position: absolute; inset: 0; }
    .hero { position: absolute; left: 130px; font-weight: 800; letter-spacing: -0.02em; line-height: 1.14; white-space: nowrap; }
    .quiet { position: absolute; left: 134px; font-weight: 500; font-size: 44px; line-height: 1.25; color: var(--quiet, #5f5f5b); white-space: nowrap; }
    .flash { position: absolute; inset: 0; background: #0b0b0b; opacity: 0; }
    .dev { position: absolute; left: 914px; top: 54px; width: 932px; height: 1300px; background: var(--bezel, #1c1c1c); border-radius: 34px; box-shadow: 0 30px 60px rgba(0, 0, 0, 0.18); }
    .scr { position: absolute; left: 26px; top: 26px; width: 880px; height: 1248px; background: #f7f7f5; overflow: hidden; }
    .shot { position: absolute; left: 0; top: 0; width: 880px; height: 1189px; }
    .ptr { position: absolute; left: 130px; width: 776px; height: 52px; display: flex; align-items: center; justify-content: flex-end; }
    .ptr-label { font-weight: 600; font-size: 36px; white-space: nowrap; margin-right: 18px; }
    .ptr-line { width: 150px; height: 4px; background: var(--ink, #0b0b0b); transform-origin: 0 50%; }
    .ptr-dot { width: 16px; height: 16px; background: var(--ink, #0b0b0b); }"""

JS_HELPERS = """
      const tl = gsap.timeline({ paused: true });
      // E-ink motion: things refresh in steps and never slide.
      const inkIn = (sel, t, d = 0.2) => tl.fromTo(sel, { opacity: 0 }, { opacity: 1, duration: d, ease: "steps(3)" }, t);
      const inkOut = (sel, t, d = 0.12) => tl.fromTo(sel, { opacity: 1 }, { opacity: 0, duration: d, ease: "steps(2)", immediateRender: false }, t);
      // Full refresh of an e-ink surface: black for two frames, white for one, then the new content.
      const refresh = (sel, t) => {
        tl.set(sel, { opacity: 1, backgroundColor: "#0b0b0b" }, t);
        tl.set(sel, { backgroundColor: "#f7f7f5" }, t + 0.067);
        tl.set(sel, { opacity: 0 }, t + 0.1);
      };"""


def scene(sid, style, body, script):
    for k, v in SUB.items():
        body, script = body.replace(f"@{k}@", f(v)), script.replace(f"@{k}@", f(v))
    html = f"""<template>
  <style>
    {COMMON}
{style}
  </style>
  <div id="root" data-composition-id="{sid}" data-width="1920" data-height="1080">
{body}
  </div>
  <script>
    (() => {{{JS_HELPERS}
{script}
      window.__timelines["{sid}"] = tl;
    }})();
  </script>
</template>
"""
    with open(os.path.join(OUT, "compositions", sid + ".html"), "w") as out:
        out.write(html)


# --- S1: read a bit and forget -------------------------------------------------------------
D = DUR["s1-forget"]
Q = at("s1-forget", "quên", 3.5)
M = at("s1-forget", "bận mấy hôm", 1.5)
SUB.update(S1Q=Q, S1QD=D - Q, S1QU=Q + 0.35, S1M=M, S1MD=D - M, S1G=max(0.8, Q - 2.1))
scene("s1-forget", """
    .s1-big { font-size: 132px; }
    #s1-l1 { top: 300px; }
    #s1-l2 { top: 452px; }
    #s1-word { position: relative; display: inline-block; }
    #s1-under { position: absolute; left: 0; right: 0; bottom: -6px; height: 16px; background: var(--accent, #ffb000); transform-origin: 0 50%; }
    #s1-quiet { top: 690px; }
    #s1-device { position: absolute; left: 1090px; top: 54px; width: 712px; height: 972px; background: var(--bezel, #1c1c1c); border-radius: 30px; box-shadow: 0 30px 60px rgba(0, 0, 0, 0.18); }
    #s1-screen { position: absolute; left: 26px; top: 26px; width: 660px; height: 892px; background: #f7f7f5; overflow: hidden; }
    #s1-page { position: absolute; left: 0; top: 0; width: 660px; height: 892px; object-fit: cover; object-position: top; }""", f"""
    <div id="s1-stage" class="layer">
      <div id="s1-device" class="clip" data-start="0" data-duration="{f(D)}" data-track-index="1">
        <div id="s1-screen"><img id="s1-page" src="assets/img/screen-page60.png" alt="" /></div>
      </div>
      <div id="s1-t1" class="clip" data-start="0" data-duration="{f(D)}" data-track-index="2">
        <div id="s1-l1" class="hero s1-big">Đọc một đoạn</div>
      </div>
      <div id="s1-t2" class="clip" data-start="@S1Q@" data-duration="@S1QD@" data-track-index="3">
        <div id="s1-l2" class="hero s1-big">là <span id="s1-word">quên.<i id="s1-under"></i></span></div>
      </div>
      <div id="s1-t3" class="clip" data-start="@S1M@" data-duration="@S1MD@" data-track-index="4">
        <div id="s1-quiet" class="quiet">Mở lại, chẳng nhớ đọc tới đâu</div>
      </div>
    </div>""", """
      inkIn("#s1-l2", @S1Q@);
      tl.fromTo("#s1-under", { scaleX: 0 }, { scaleX: 1, duration: 0.3, ease: "expo.out" }, @S1QU@);
      // The page leaves memory the way e-ink ghosts: in steps.
      tl.fromTo("#s1-page", { opacity: 1 }, { opacity: 0.07, duration: 1.8, ease: "steps(5)" }, @S1G@);
      inkIn("#s1-quiet", @S1M@);
      // Out: whip left into the streak of pages.
      tl.fromTo("#s1-stage", { x: 0, filter: "blur(0px)" }, { x: -2100, filter: "blur(18px)", duration: 0.36, ease: "power3.in", immediateRender: false }, %s);""" % f(D - 0.36))

# --- S2: summary tools only skim: the whole book rides past, a few lines stay -----------------
D = DUR["s2-skim"]
pages = [5, 12, 20, 34, 42, 52, 66, 88, 30, 74]
imgs = "\n".join(
    f'        <img id="s2-p{i}" class="s2-pg" src="assets/img/page{p}.png" alt="" />' for i, p in enumerate(pages))
streak = "\n".join(
    f'      tl.fromTo("#s2-p{i}", {{ x: 0 }}, {{ x: -3000, duration: 0.44, ease: "none" }}, @S2P{i}@);'
    for i in range(len(pages)))
T_HERO = at("s2-skim", "thì nhanh thật", 0.9)
T_GRID = at("s2-skim", "cả cuốn sách", round(D * 0.37, 2))
T_COUNT = at("s2-skim", "hai trăm", T_GRID + 0.1)
T_GHOST = round(at("s2-skim", "đọng lại", D * 0.68) - 0.15, 2)
T_CARD = round(T_GHOST + 0.35, 2)
SUB.update({f"S2P{i}": i * (T_GRID - 0.7) / len(pages) for i in range(len(pages))})
scene("s2-skim", """
    .s2-pg { position: absolute; left: 1990px; top: 70px; width: 480px; height: 680px; object-fit: cover; object-position: top; background: #fff; filter: blur(9px); }
    #s2-grid { position: absolute; left: 120px; top: 60px; width: 1680px; height: 702px; opacity: 0; }
    #s2-card { position: absolute; left: 780px; top: 296px; width: 360px; height: 230px; background: #fff; border: 5px solid var(--ink, #0b0b0b); opacity: 0; }
    .s2-bar { position: absolute; left: 36px; height: 24px; background: var(--ink, #0b0b0b); }
    #s2-b1 { top: 44px; width: 278px; } #s2-b2 { top: 100px; width: 278px; } #s2-b3 { top: 156px; width: 160px; }
    #s2-hero { top: 806px; font-size: 112px; }
    .s2-side { position: absolute; left: 1290px; top: 842px; font-weight: 700; font-size: 50px; white-space: nowrap; }""", f"""
    <div id="s2-stage" class="layer">
      <div id="s2-pages" class="layer" data-layout-allow-overflow data-layout-ignore>
{imgs}
      </div>
      <img id="s2-grid" src="assets/img/all-pages.png" alt="" data-layout-ignore />
      <div id="s2-card" data-layout-ignore><i id="s2-b1" class="s2-bar"></i><i id="s2-b2" class="s2-bar"></i><i id="s2-b3" class="s2-bar"></i></div>
      <div id="s2-t1" class="clip" data-start="{f(T_HERO)}" data-duration="{f(D - T_HERO)}" data-track-index="1">
        <div id="s2-hero" class="hero">Cưỡi ngựa xem hoa.</div>
      </div>
      <div id="s2-t2" class="clip" data-start="{f(T_COUNT)}" data-duration="{f(T_CARD - T_COUNT)}" data-track-index="2">
        <div id="s2-count" class="s2-side">Cả cuốn: 269 trang</div>
      </div>
      <div id="s2-t3" class="clip" data-start="{f(T_CARD)}" data-duration="{f(D - T_CARD)}" data-track-index="3">
        <div id="s2-left" class="s2-side">Đọng lại: vài dòng</div>
      </div>
    </div>
    <div id="s2-flash" class="flash"></div>""", f"""
      // Riding past the flowers: the book's real pages go by too fast to read.
{streak}
      inkIn("#s2-hero", {T_HERO});
      // Everything that went by: all 269 pages of the book.
      tl.fromTo("#s2-grid", {{ opacity: 0 }}, {{ opacity: 1, duration: 0.24, ease: "steps(3)" }}, {T_GRID});
      inkIn("#s2-count", {T_COUNT});
      // What stays after a summary: the pages fade to ghosts, three lines remain.
      tl.fromTo("#s2-grid", {{ opacity: 1 }}, {{ opacity: 0.1, duration: 0.5, ease: "steps(4)", immediateRender: false }}, {T_GHOST});
      tl.fromTo("#s2-card", {{ opacity: 0 }}, {{ opacity: 1, duration: 0.2, ease: "steps(3)" }}, {T_CARD});
      inkIn("#s2-left", {T_CARD});
      refresh("#s2-flash", {D - 0.1:.2f});""")

# --- S3: the two halves, then the name ------------------------------------------------------
D = DUR["s3-reveal"]
T_A1 = at("s3-reveal", "tự đọc", round(D * 0.34, 2))
T_A2 = at("s3-reveal", "và có một", round(D * 0.52, 2))
T_NAME = round(at("s3-reveal", "đọc cùng", D * 0.6) + 0.5, 2)
letters = "".join(
    (f'<span class="s3-ch">{c}</span>' if c != " " else '<span class="s3-ch">&nbsp;</span>') for c in "Đọc cùng AI")
scene("s3-reveal", """
    #s3-white { position: absolute; inset: 0; background: #f7f7f5; }
    #s3-pre { top: 262px; font-size: 48px; }
    #s3-halves { top: 336px; font-size: 152px; }
    #s3-a1, #s3-a2 { display: inline-block; opacity: 0; }
    #s3-name { top: 336px; font-size: 152px; }
    .s3-ch { display: inline-block; opacity: 0; }
    #s3-device { position: absolute; left: 1150px; top: 54px; width: 712px; height: 972px; background: var(--bezel, #1c1c1c); border-radius: 30px; box-shadow: 0 30px 60px rgba(0, 0, 0, 0.18); }
    #s3-screen { position: absolute; left: 26px; top: 26px; width: 660px; height: 892px; background: #f7f7f5; overflow: hidden; }
    #s3-menu { position: absolute; left: 0; top: 0; width: 660px; height: 892px; object-fit: cover; object-position: top; }
    #s3-flood { position: absolute; left: 1150px; top: 54px; width: 712px; height: 972px; background: var(--bezel, #1c1c1c); border-radius: 30px; opacity: 0; }""", f"""
    <div id="s3-stage" class="layer">
      <div id="s3-device" class="clip" data-start="0" data-duration="{f(D)}" data-track-index="1">
        <div id="s3-screen"><img id="s3-menu" src="assets/img/screen-menu.png" alt="" /><div id="s3-sflash" class="flash"></div></div>
      </div>
      <div id="s3-t1" class="clip" data-start="0.1" data-duration="{f(D - 0.1)}" data-track-index="2">
        <div id="s3-pre" class="quiet">Kết hợp cả hai</div>
      </div>
      <div id="s3-t2" class="clip" data-start="{f(T_A1)}" data-duration="{f(T_NAME - T_A1)}" data-track-index="3">
        <div id="s3-halves" class="hero"><span id="s3-a1">Tự đọc</span><span id="s3-a2">&nbsp;+ AI</span></div>
      </div>
      <div id="s3-t3" class="clip" data-start="{f(T_NAME)}" data-duration="{f(D - T_NAME)}" data-track-index="4">
        <div id="s3-name" class="hero">{letters}</div>
      </div>
    </div>
    <div id="s3-flood" data-layout-allow-overflow data-layout-ignore></div>
    <div id="s3-white" data-layout-ignore></div>""", f"""
      tl.set("#s3-white", {{ opacity: 0 }}, 0.07);
      inkIn("#s3-pre", 0.12);
      refresh("#s3-sflash", 0.6);
      tl.fromTo("#s3-menu", {{ opacity: 0 }}, {{ opacity: 1, duration: 0.01 }}, 0.65);
      inkIn("#s3-a1", {T_A1});
      inkIn("#s3-a2", {T_A2});
      tl.fromTo(".s3-ch", {{ opacity: 0 }}, {{ opacity: 1, duration: 0.14, ease: "steps(2)", stagger: 0.05 }}, {T_NAME});
      // Out: the device's dark body floods the frame; the next scene opens out of it.
      tl.set("#s3-flood", {{ opacity: 1 }}, {D - 0.44:.2f});
      tl.fromTo("#s3-flood", {{ scale: 1 }}, {{ scale: 4.4, duration: 0.42, ease: "power3.in", immediateRender: false }}, {D - 0.44:.2f});""")

# --- S4a: reopen the book, the brief appears -------------------------------------------------
D = DUR["s4a-recall"]
H2 = at("s4a-recall", "AI tóm tắt", 2.9)
V2 = round(at("s4a-recall", "nhắc lại", 3.6) + 1.4, 2)  # the recording scrolls about 0.2-1.4 s into the second clip
SUB.update(S4AH2=H2, S4AH1D=H2 - 0.5, S4AH2D=D - H2, S4AV1D=V2 - 0.4, S4AV2=V2, S4AV2D=D - V2,
           S4AP1=at("s4a-recall", "tóm tắt", 2.9) + 0.1, S4AP2=at("s4a-recall", "nhắc lại", 3.6),
           S4APO=V2 + 0.15, S4AP3=V2 + 1.5)
scene("s4a-recall", """
    #s4a-iris { position: absolute; left: 914px; top: 54px; width: 932px; height: 1300px; background: var(--bezel, #1c1c1c); border-radius: 34px; }
    #s4a-off { position: absolute; inset: 0; background: #0b0b0b; }
    .s4-hero { top: 320px; font-size: 84px; }
    #s4a-p1 { top: 192px; } #s4a-p2 { top: 656px; } #s4a-p3 { top: 786px; }""", f"""
    <div id="s4a-stage" class="layer">
      <div id="s4a-dev" class="dev" data-layout-allow-overflow>
        <div class="scr">
          <video id="s4a-v1" class="clip shot" data-start="0.4" data-duration="@S4AV1D@" data-media-start="17.2" data-track-index="1" muted playsinline src="assets/footage/seg4.mp4"></video>
          <video id="s4a-v2" class="clip shot" data-start="@S4AV2@" data-duration="@S4AV2D@" data-media-start="29.6" data-track-index="2" muted playsinline src="assets/footage/seg4.mp4"></video>
          <div id="s4a-off"></div>
          <div id="s4a-flash" class="flash"></div>
        </div>
      </div>
      <div id="s4a-t1" class="clip" data-start="0.5" data-duration="@S4AH1D@" data-track-index="3">
        <div id="s4a-h1" class="hero s4-hero">Mở lại sách<br />đang đọc dở</div>
      </div>
      <div id="s4a-t2" class="clip" data-start="@S4AH2@" data-duration="@S4AH2D@" data-track-index="4">
        <div id="s4a-h2" class="hero s4-hero">AI nhắc lại<br />chương đang đọc</div>
      </div>
      <div id="s4a-p1" class="ptr"><span class="ptr-label">tóm tắt các chương trước</span><i class="ptr-line"></i><i class="ptr-dot"></i></div>
      <div id="s4a-p2" class="ptr"><span class="ptr-label">phần đang đọc dở</span><i class="ptr-line"></i><i class="ptr-dot"></i></div>
      <div id="s4a-p3" class="ptr"><span class="ptr-label">điều cần nhớ</span><i class="ptr-line"></i><i class="ptr-dot"></i></div>
    </div>
    <div id="s4a-iris" data-layout-allow-overflow data-layout-ignore></div>""", """
      // In: the dark flood from the last scene shrinks back into the device.
      tl.fromTo("#s4a-iris", { scale: 3.2 }, { scale: 1, duration: 0.42, ease: "expo.out" }, 0);
      tl.set("#s4a-iris", { opacity: 0 }, 0.42);
      refresh("#s4a-flash", 0.4);
      tl.set("#s4a-off", { opacity: 0 }, 0.45);
      inkIn("#s4a-h1", 0.5);
      inkIn("#s4a-h2", @S4AH2@);
      const pointer = (id, t, out) => {
        tl.fromTo(id + " .ptr-label", { opacity: 0 }, { opacity: 1, duration: 0.2, ease: "steps(3)" }, t);
        tl.fromTo(id + " .ptr-line", { scaleX: 0 }, { scaleX: 1, duration: 0.3, ease: "expo.out" }, t + 0.1);
        tl.fromTo(id + " .ptr-dot", { opacity: 0 }, { opacity: 1, duration: 0.01 }, t + 0.36);
        if (out) tl.fromTo(id, { opacity: 1 }, { opacity: 0, duration: 0.12, ease: "steps(2)", immediateRender: false }, out);
      };
      pointer("#s4a-p1", @S4AP1@, @S4APO@);
      pointer("#s4a-p2", @S4AP2@, @S4APO@);
      pointer("#s4a-p3", @S4AP3@, null);""")

# --- S4b: "more on this later" answered now (rebuilt from the plugin's real dialog and stored text)
D = DUR["s4b-ahead"]
TOAST = at("s4b-ahead", "mới nói", 2.0)
H2 = at("s4b-ahead", "nếu bạn cho phép", 2.9)
VIEW = round(at("s4b-ahead", "AI giải thích", 4.2) - 0.2, 2)
NOTE = at("s4b-ahead", "khỏi phải", 4.9)
S4B_TOAST = TOAST
SUB.update(S4BT=TOAST, S4BH2=H2, S4BH1D=H2 - 0.2, S4BQD=VIEW - 1.3, S4BH2D=VIEW + 0.15 - H2, S4BF=VIEW - 0.05,
           S4BV=VIEW, S4BH3=VIEW + 0.15, S4BH3D=D - VIEW - 0.15, S4BN=NOTE, S4BND=D - NOTE,
           S4BP=VIEW + 0.6, S4BPL=VIEW + 0.7, S4BPD=VIEW + 0.96)
scene("s4b-ahead", """
    .s4-hero { top: 320px; font-size: 84px; }
    #s4b-pagewrap { position: absolute; left: -133px; top: -44px; width: 1180px; height: 1670px; }
    #s4b-page { position: absolute; left: 0; top: 0; width: 1180px; height: 1670px; }
    .s4b-hl { position: absolute; height: 32px; background: var(--accent, #ffb000); mix-blend-mode: multiply; transform-origin: 0 50%; }
    #s4b-hl1 { left: 681px; top: 333px; width: 324px; }
    #s4b-hl2 { left: 142px; top: 362px; width: 217px; }
    #s4b-quote { top: 560px; width: 740px; white-space: normal; font-size: 40px; }
    #s4b-src { top: 690px; font-size: 32px; }
    #s4b-toastrow { position: absolute; left: 0; top: 22px; width: 880px; display: flex; justify-content: center; opacity: 0; }
    #s4b-toast { background: #fff; border: 3px solid #0b0b0b; padding: 10px 12px; font-size: 30px; line-height: 1.3; white-space: nowrap; color: #0b0b0b; }
    #s4b-viewer { position: absolute; left: 20px; top: 20px; width: 840px; height: 1168px; background: #fff; border: 3px solid #0b0b0b; border-radius: 14px; opacity: 0; color: #0b0b0b; }
    #s4b-vbar { height: 70px; border-bottom: 3px solid #0b0b0b; display: flex; align-items: center; padding: 0 22px; font-weight: 700; font-size: 33px; }
    #s4b-burger { width: 30px; height: 22px; margin-right: 22px; border-top: 3px solid #0b0b0b; border-bottom: 3px solid #0b0b0b; position: relative; }
    #s4b-burger::after { content: ""; position: absolute; left: 0; right: 0; top: 6.5px; height: 3px; background: #0b0b0b; }
    #s4b-x { margin-left: auto; width: 30px; height: 30px; position: relative; }
    #s4b-x::before, #s4b-x::after { content: ""; position: absolute; left: -4px; top: 13px; width: 38px; height: 3px; background: #0b0b0b; }
    #s4b-x::before { rotate: 45deg; } #s4b-x::after { rotate: -45deg; }
    #s4b-vbody { padding: 26px 22px; font-size: 28px; line-height: 39px; }
    #s4b-vbody p { margin: 0 0 39px; }
    #s4b-h3 { top: 290px; }
    #s4b-note { top: 540px; }
    #s4b-p1 { top: 428px; }""", f"""
    <div id="s4b-stage" class="layer">
      <div id="s4b-dev" class="dev" data-layout-allow-overflow>
        <div class="scr">
          <div id="s4b-pagewrap">
            <img id="s4b-page" src="assets/img/page30.png" alt="" />
            <i id="s4b-hl1" class="s4b-hl"></i><i id="s4b-hl2" class="s4b-hl"></i>
          </div>
          <div id="s4b-toastrow"><div id="s4b-toast">Chỗ để ngỏ ở trang này đã có lời giải: Đọc cùng AI</div></div>
          <div id="s4b-viewer">
            <div id="s4b-vbar"><i id="s4b-burger"></i>Cài cắm và giải đáp<i id="s4b-x"></i></div>
            <div id="s4b-vbody">
              <p>ĐƯỢC CÀI CẮM (CHAPTER 1: SCALE FROM ZERO TO MILLIONS OF USERS)<br />Tác giả đề cập đến kỹ thuật Hash đồng nhất (Consistent hashing) sẽ được thảo luận chi tiết ở Chương 5 để giải quyết vấn đề resharding dữ liệu.</p>
              <p id="s4b-payoff">ĐƯỢC GIẢI ĐÁP (CHAPTER 5: DESIGN CONSISTENT HASHING)<br />Chương này đi sâu giải thích chi tiết khái niệm, nguyên lý hoạt động của Hash đồng nhất (Consistent hashing) và cách kỹ thuật này khắc phục hiện tượng phân phối lại dữ liệu tràn lan.</p>
            </div>
          </div>
          <div id="s4b-flash" class="flash"></div>
        </div>
      </div>
      <div id="s4b-t1" class="clip" data-start="0.2" data-duration="@S4BH1D@" data-track-index="1">
        <div id="s4b-h1" class="hero s4-hero">Sách hẹn<br />“hồi sau sẽ rõ”?</div>
      </div>
      <div id="s4b-t2" class="clip" data-start="1.3" data-duration="@S4BQD@" data-track-index="2">
        <div id="s4b-quote" class="quiet">“Consistent hashing, which will be discussed in Chapter 5…”</div>
        <div id="s4b-src" class="quiet">trang 30</div>
      </div>
      <div id="s4b-t3" class="clip" data-start="@S4BH2@" data-duration="@S4BH2D@" data-track-index="3">
        <div id="s4b-h2" class="hero s4-hero">Muốn biết luôn?</div>
      </div>
      <div id="s4b-t4" class="clip" data-start="@S4BH3@" data-duration="@S4BH3D@" data-track-index="4">
        <div id="s4b-h3" class="hero s4-hero">AI giải thích luôn</div>
      </div>
      <div id="s4b-t5" class="clip" data-start="@S4BN@" data-duration="@S4BND@" data-track-index="5">
        <div id="s4b-note" class="quiet">Khỏi phải lật trang,<br />khi bạn cho phép nói trước</div>
      </div>
      <div id="s4b-p1" class="ptr"><span class="ptr-label">lời giải ở chương 5</span><i class="ptr-line"></i><i class="ptr-dot"></i></div>
    </div>""", """
      refresh("#s4b-flash", 0);
      inkIn("#s4b-h1", 0.2);
      // The book's own sentence, marked.
      tl.fromTo("#s4b-hl1", { scaleX: 0 }, { scaleX: 1, duration: 0.25, ease: "power2.out" }, 0.85);
      tl.fromTo("#s4b-hl2", { scaleX: 0 }, { scaleX: 1, duration: 0.2, ease: "power2.out" }, 1.1);
      inkIn("#s4b-quote", 1.3);
      inkIn("#s4b-src", 1.45);
      tl.fromTo("#s4b-toastrow", { opacity: 0 }, { opacity: 1, duration: 0.14, ease: "steps(2)" }, @S4BT@);
      inkIn("#s4b-h2", @S4BH2@);
      refresh("#s4b-flash", @S4BF@);
      tl.set("#s4b-toastrow", { opacity: 0 }, @S4BV@);
      tl.set(".s4b-hl", { opacity: 0 }, @S4BV@);
      tl.fromTo("#s4b-viewer", { opacity: 0 }, { opacity: 1, duration: 0.01 }, @S4BV@);
      inkIn("#s4b-h3", @S4BH3@);
      inkIn("#s4b-note", @S4BN@);
      tl.fromTo("#s4b-p1 .ptr-label", { opacity: 0 }, { opacity: 1, duration: 0.2, ease: "steps(3)" }, @S4BP@);
      tl.fromTo("#s4b-p1 .ptr-line", { scaleX: 0 }, { scaleX: 1, duration: 0.3, ease: "expo.out" }, @S4BPL@);
      tl.fromTo("#s4b-p1 .ptr-dot", { opacity: 0 }, { opacity: 1, duration: 0.01 }, @S4BPD@);""")

# --- S4c: no asking, the plugin tells you ------------------------------------------------------
D = DUR["s4c-push"]
H2 = at("s4c-push", "đọc tới đúng trang", 1.95)
SUB.update(S4CH2=H2, S4CH1D=H2 - 0.2, S4CH2D=D - H2)
scene("s4c-push", """
    .s4-hero { top: 320px; font-size: 84px; }""", f"""
    <div id="s4c-stage" class="layer">
      <div id="s4c-dev" class="dev" data-layout-allow-overflow>
        <div class="scr">
          <video id="s4c-v1" class="clip shot" data-start="0" data-duration="{f(D)}" data-media-start="39.4" data-track-index="1" muted playsinline src="assets/footage/seg3.mp4"></video>
          <div id="s4c-flash" class="flash"></div>
        </div>
      </div>
      <div id="s4c-t1" class="clip" data-start="0.2" data-duration="@S4CH1D@" data-track-index="2">
        <div id="s4c-h1" class="hero s4-hero">Không cần<br />hỏi đáp</div>
      </div>
      <div id="s4c-t2" class="clip" data-start="@S4CH2@" data-duration="@S4CH2D@" data-track-index="3">
        <div id="s4c-h2" class="hero s4-hero">Tới đúng trang,<br />AI tự nhắc</div>
      </div>
    </div>""", """
      refresh("#s4c-flash", 0);
      inkIn("#s4c-h1", 0.2);
      inkIn("#s4c-h2", @S4CH2@);
      // Out: the device leaves to the right, the words stay behind for a beat and clear.
      tl.fromTo("#s4c-dev", { x: 0, filter: "blur(0px)" }, { x: 1300, filter: "blur(16px)", duration: 0.36, ease: "power3.in", immediateRender: false }, %s);
      inkOut("#s4c-h2", %s);""" % (f(D - 0.4), f(D - 0.14)))

# --- S5: the claim --------------------------------------------------------------------------------
D = DUR["s5-claim"]
L1, L2, L3 = at("s5-claim", "nhớ lâu", 1.0), at("s5-claim", "đọc nhanh", 2.1), at("s5-claim", "mà không", 3.2)
SUB.update(S5L1=L1, S5L1D=D - L1, S5L2=L2, S5L2D=D - L2, S5L3=L3, S5L3D=D - L3,
           S5G1=L2 - 0.05, S5G2=L3 - 0.05, S5B1=L3 + 0.8, S5B2=L3 + 0.9)
scene("s5-claim", """
    .s5-l { font-size: 170px; }
    #s5-l1 { top: 190px; } #s5-l2 { top: 400px; } #s5-l3 { top: 610px; }""", f"""
    <div id="s5-t1" class="clip" data-start="@S5L1@" data-duration="@S5L1D@" data-track-index="1">
      <div id="s5-l1" class="hero s5-l">Nhớ nhiều hơn</div>
    </div>
    <div id="s5-t2" class="clip" data-start="@S5L2@" data-duration="@S5L2D@" data-track-index="2">
      <div id="s5-l2" class="hero s5-l">Đọc nhanh hơn</div>
    </div>
    <div id="s5-t3" class="clip" data-start="@S5L3@" data-duration="@S5L3D@" data-track-index="3">
      <div id="s5-l3" class="hero s5-l">Mà đầy đủ hơn</div>
    </div>""", """
      // Each line prints in ink; the one before it drops back to a ghost, then all three hold.
      const ghost = (sel, t) => tl.fromTo(sel, { opacity: 1 }, { opacity: 0.2, duration: 0.16, ease: "steps(2)", immediateRender: false }, t);
      const back = (sel, t) => tl.fromTo(sel, { opacity: 0.2 }, { opacity: 1, duration: 0.2, ease: "steps(3)", immediateRender: false }, t);
      inkIn("#s5-l1", @S5L1@);
      ghost("#s5-l1", @S5G1@);
      inkIn("#s5-l2", @S5L2@);
      ghost("#s5-l2", @S5G2@);
      inkIn("#s5-l3", @S5L3@);
      back("#s5-l1", @S5B1@);
      back("#s5-l2", @S5B2@);
      inkOut("#s5-l1", %(o)s); inkOut("#s5-l2", %(o)s); inkOut("#s5-l3", %(o)s);""" % {"o": f(D - 0.14)})

# --- S6: coming next ---------------------------------------------------------------------------------
D = DUR["s6-soon"]
L1, L2 = at("s6-soon", "ghi chú", 1.0), at("s6-soon", "bản đọc", 1.9)
SUB.update(S6L1=L1, S6L1D=D - L1, S6L2=L2, S6L2D=D - L2)
scene("s6-soon", """
    #s6-pre { top: 250px; font-size: 48px; }
    .s6-l { font-size: 132px; }
    #s6-l1 { top: 340px; } #s6-l2 { top: 510px; }""", f"""
    <div id="s6-t1" class="clip" data-start="0.1" data-duration="{f(D - 0.1)}" data-track-index="1">
      <div id="s6-pre" class="quiet">Sắp có</div>
    </div>
    <div id="s6-t2" class="clip" data-start="@S6L1@" data-duration="@S6L1D@" data-track-index="2">
      <div id="s6-l1" class="hero s6-l">Ghi chú chỗ hay</div>
    </div>
    <div id="s6-t3" class="clip" data-start="@S6L2@" data-duration="@S6L2D@" data-track-index="3">
      <div id="s6-l2" class="hero s6-l">Đọc ngay trên web</div>
    </div>
    <div id="s6-flash" class="flash"></div>""", """
      inkIn("#s6-pre", 0.1);
      inkIn("#s6-l1", @S6L1@);
      inkIn("#s6-l2", @S6L2@);
      refresh("#s6-flash", %s);""" % f(D - 0.1))

# --- S7: end card ----------------------------------------------------------------------------------------
end_letters = "".join(
    (f'<span class="s7-ch">{c}</span>' if c != " " else '<span class="s7-ch">&nbsp;</span>') for c in "Đọc cùng AI")
D = DUR["s7-end"]
P = at("s7-end", "bạn vẫn", 1.45)
SUB.update(S7P=P, S7PD=D - P, S7C=P + 0.5, S7CD=D - P - 0.5)
scene("s7-end", """
    #s7-white { position: absolute; inset: 0; background: #f7f7f5; }
    .s7-row { position: absolute; left: 0; width: 1920px; display: flex; justify-content: center; white-space: nowrap; }
    #s7-name { top: 318px; font-weight: 800; font-size: 150px; letter-spacing: -0.02em; line-height: 1.14; }
    #s7-mark { position: relative; display: inline-block; }
    .s7-ch { display: inline-block; opacity: 0; }
    #s7-under { position: absolute; left: 0; right: 0; bottom: -10px; height: 18px; background: var(--accent, #ffb000); transform-origin: 0 50%; }
    #s7-platform { top: 574px; font-weight: 500; font-size: 46px; color: var(--quiet, #5f5f5b); }
    #s7-cta { top: 672px; font-weight: 700; font-size: 52px; }""", f"""
    <div id="s7-t1" class="clip" data-start="0.1" data-duration="{f(D - 0.1)}" data-track-index="1">
      <div id="s7-name" class="s7-row"><span id="s7-mark">{end_letters}<i id="s7-under"></i></span></div>
    </div>
    <div id="s7-t2" class="clip" data-start="@S7P@" data-duration="@S7PD@" data-track-index="2">
      <div id="s7-platform" class="s7-row">Plugin cho KOReader · EPUB và PDF</div>
    </div>
    <div id="s7-t3" class="clip" data-start="@S7C@" data-duration="@S7CD@" data-track-index="3">
      <div id="s7-cta" class="s7-row">Dùng API key của chính bạn</div>
    </div>
    <div id="s7-white" data-layout-ignore></div>""", """
      tl.set("#s7-white", { opacity: 0 }, 0.07);
      tl.fromTo(".s7-ch", { opacity: 0 }, { opacity: 1, duration: 0.14, ease: "steps(2)", stagger: 0.06 }, 0.2);
      tl.fromTo("#s7-under", { scaleX: 0 }, { scaleX: 1, duration: 0.35, ease: "expo.out" }, 1.0);
      inkIn("#s7-platform", @S7P@);
      inkIn("#s7-cta", @S7C@);""")

# --- index.html ----------------------------------------------------------------------------------------------
hosts, START, t = [], {}, 0.0
for i, (sid, d) in enumerate(SCENES):
    START[sid] = t
    hosts.append(
        f'      <div id="{sid}" data-composition-id="{sid}" data-composition-src="compositions/{sid}.html"\n'
        f'           data-start="{f(t)}" data-duration="{f(d)}" data-track-index="{i + 1}" data-track-kind="graphics"\n'
        f'           data-width="1920" data-height="1080"></div>')
    t = round(t + d, 2)
hosts = "\n".join(hosts)

audio = [f'      <audio id="bgm" class="clip" data-start="0" data-duration="{f(TOTAL)}" data-track-index="20" data-volume="0.16"\n'
         f'             data-fade-in="0.3" data-fade-out="2.2" src="assets/audio/bgm.mp3"></audio>']
for sid, _ in SCENES:
    if VO[sid] > 0:
        audio.append(
            f'      <audio id="vo-{sid}" class="clip" data-start="{f(START[sid] + VO_LEAD)}" data-duration="{f(VO[sid])}" '
            f'data-track-index="23" data-volume="0.8" src="{VOICE_DIR}/{sid}.wav"></audio>')
# Effects: each peak lands one frame after its picture (peaks: whoosh-a 0.32 s, whoosh-b 0.52 s, pop 0.34 s).
fx = [("sfx-whip-out", START["s2-skim"] + 0.033 - 0.32, 1.28, 0.24, "whoosh-a.mp3", 21),
      ("sfx-toast-ahead", START["s4b-ahead"] + S4B_TOAST + 0.033 - 0.34, 1.3, 0.36, "pop.mp3", 22),
      ("sfx-toast-real", START["s4c-push"] + 1.2 + 0.033 - 0.34, 1.3, 0.36, "pop.mp3", 22),
      ("sfx-device-out", START["s5-claim"] - 0.04 + 0.033 - 0.52, 1.4, 0.24, "whoosh-b.mp3", 21)]
for fid, st, dur, vol, src, track in fx:
    audio.append(f'      <audio id="{fid}" class="clip" data-start="{f(st)}" data-duration="{f(dur)}" data-track-index="{track}" '
                 f'data-volume="{vol}" src="assets/audio/{src}"></audio>')
audio = "\n".join(audio)
# The catalog download lives in .media (not kept in git); without it the existing cut is kept.
if os.path.exists(os.path.join(OUT, MUSIC_SRC)):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", str(MUSIC_FROM), "-t", str(TOTAL + 0.6), "-i",
                    os.path.join(OUT, MUSIC_SRC), "-c:a", "libmp3lame", "-b:a", "192k",
                    os.path.join(OUT, "assets/audio/bgm.mp3")], check=True)

index = f"""<!doctype html>
<html
  lang="vi"
  data-composition-variables='[
    {{"id":"ground","type":"color","label":"Nền (e-ink)","default":"#E9E9E5"}},
    {{"id":"ink","type":"color","label":"Mực","default":"#0B0B0B"}},
    {{"id":"accent","type":"color","label":"Màu nhấn","default":"#FFB000"}},
    {{"id":"quiet","type":"color","label":"Chữ phụ","default":"#5F5F5B"}},
    {{"id":"bezel","type":"color","label":"Viền máy","default":"#1C1C1C"}}
  ]'
>
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=1920, height=1080" />
    <script src="https://cdn.jsdelivr.net/npm/gsap@3.15.0/dist/gsap.min.js"></script>
    <style>
      {FONT}
      :root {{
        --ground: #e9e9e5;
        --ink: #0b0b0b;
        --accent: #ffb000;
        --quiet: #5f5f5b;
        --bezel: #1c1c1c;
      }}
      * {{
        margin: 0;
        padding: 0;
        box-sizing: border-box;
      }}
      html,
      body {{
        margin: 0;
        width: 1920px;
        height: 1080px;
        overflow: hidden;
        background: var(--ground);
        font-family: "Noto Sans", sans-serif;
      }}
      #root {{
        position: relative;
        width: 1920px;
        height: 1080px;
        overflow: hidden;
      }}
      #ground {{
        position: absolute;
        inset: 0;
        background: var(--ground);
      }}
    </style>
  </head>
  <body>
    <div id="root" data-composition-id="main" data-start="0" data-duration="{TOTAL:g}" data-width="1920" data-height="1080">
      <div id="ground"></div>
{hosts}
{audio}
    </div>
    <script>
      window.__timelines = window.__timelines || {{}};
      window.__timelines["main"] = gsap.timeline({{ paused: true }});
    </script>
  </body>
</html>
"""
with open(os.path.join(OUT, "index.html"), "w") as out:
    out.write(index)
print("total", TOTAL, "s")
