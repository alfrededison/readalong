# SPEC: "Vẫn đọc. Có AI đọc cùng."

Storyline: taken from the owner's own chat about the idea (2026-11-22), which replaces the three in `STORYLINES.md`. Read a bit and forget → summary tools only skim → combine both: you still read, the AI assists.

```text
GOAL:    A reader who forgets what they read thinks "this lets me keep reading the whole book
         and still remember it", and knows it is a KOReader plugin that uses their own API key.
OUTPUT:  HyperFrames, 1920 x 1080, 30 fps
TIME:    46 s x 30 = 1380 frames. No music source on this machine (heygen CLI missing): silent.
LOOK:    Medium: an e-ink reader. Ground #E9E9E5 flat, no texture, no gradient. Ink #0B0B0B.
         Ghost #C4C4BF (text before it "refreshes" in, and e-ink residue). Quiet text #5F5F5B.
         Accent #FFB000, three uses only: under "quên" (S1), on the book's real sentence (S4b),
         under the wordmark (S7).
         Display: Noto Sans 800 (KOReader's own UI face), 84-190 px, tracking -2%.
         Quiet lines: Noto Sans 500, 40-46 px. Nothing under 28 px.
         Device: graphite bezel #1C1C1C 26 px, radius 30 px, shadow 0 30px 60px at 18%.
         Screen content is the real recording, the real PDF page, or the plugin's real dialog
         rebuilt with its real labels and the text Gemini stored (S4b only).
OBJECTS: The e-reader (bezel + screen showing real KOReader). Book pages (real pages of the PDF).
         The plugin's toast and "Cài cắm và giải đáp" viewer (white box, 3 px ink border).
MOTION:  The medium moves in steps, not curves: text refreshes ghost -> ink with steps(3) in
         0.2 s and never translates; a screen change is an e-ink full refresh (black 2 frames,
         white 1 frame). Camera/whip moves: 0.35-0.45 s, power3.in out / expo.out in.
         Stagger: words 0.07 s, letters 0.05 s. Exits 0.15 s.
SHOTS:
  S1 forget   0.0- 4.0  device shows real page 60; "Đọc một đoạn / là quên." The page ghosts
                         away in 4 steps like memory. Quiet: "Mở lại sách, không nhớ mình đọc tới đâu".
                         Out: whip left.
  S2 skim     4.0- 9.0  "Dùng công cụ tóm tắt thay mình đọc?" Real pages streak past (the horse
                         ride). "Cưỡi ngựa xem hoa." The pages collapse to three short bars:
                         "Chỉ nắm được đại ý". Out: e-ink full refresh.
  S3 reveal   9.0-12.6  "Kết hợp cả hai" then the name "Đọc cùng AI" letter by letter, then
                         "Bạn vẫn đọc. AI hỗ trợ." Out: ink floods the frame (the screen is off).
  S4 proof   12.6-33.2  One stage that rebuilds: device right (screen 880 px wide, text 28 px),
                         words left.
     a recall  +0.0- 8.0 real recording: book reopens, the brief appears by itself.
                         "Mở lại sách đang đọc dở" -> "AI nhắc lại chương đang đọc", with two
                         drawn pointers to the brief's real headings.
     b ahead   +8.0-16.0 real page 30; the book's real sentence "…will be discussed in Chapter 5"
                         is highlighted. "Sách hẹn “hồi sau sẽ rõ”?" The plugin's toast and
                         viewer (rebuilt, real stored text) answer it. "AI giải thích luôn",
                         "khỏi phải lật trang", "khi bạn cho phép nói trước".
     c push   +16.0-20.6 real recording: page 42, the toast appears by itself.
                         "Không cần hỏi đáp" -> "Tới đúng trang, AI tự nhắc". Out: device whips right.
  S5 claim   33.2-38.0  "Nhớ nhiều hơn" / "Đọc nhanh hơn" / "Mà đầy đủ hơn": each lands in ink,
                         the earlier ones drop to ghost; at the end all three are ink.
  S6 soon    38.0-41.0  "Sắp có": "Ghi chú chỗ hay" and "Đọc ngay trên web".
  S7 end     41.0-46.0  e-ink refresh; "Đọc cùng AI" typed in, accent underline wipes in;
                         "Plugin cho KOReader · EPUB và PDF"; "Dùng API key của chính bạn". Hold 2.5 s.
BANNED:  dark void with small floating UI; glow, particles; gradients; cream paper + serif;
         fade-and-slide-up entrances; titles drifting after landing; three cards in a row;
         a title over a dimmed screenshot; docked logo; invented dashboards; naming a competitor;
         claims with numbers the source does not measure ("20%").
QA:      0.0 device + first line visible (thumbnail); 2.8 page ghosted, "quên" underlined;
         6.0 pages streaking, hero readable; 10.8 name fully in; 14.5 brief visible with pointers;
         22.5 sentence highlighted; 26 viewer with both headings; 31 toast on page 42;
         37.6 three lines in ink; 39.5 soon; 44 end card complete.
```
