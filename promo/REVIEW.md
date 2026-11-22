# REVIEW: "Vẫn đọc. Có AI đọc cùng." (58.9 s, 1920×1080, 30 fps)

Status: approved by the owner in the preview and rendered to `renders/doc-cung-ai-promo.mp4` (ignored by git). Rendered mix measured at -14.7 LUFS integrated, peak -1.7 dBFS, no clipping, after lowering every track by 2 dB from a first render at -12.8 LUFS.

Round 3: the owner asked for a more conversational opening. Line 1 is now "Bạn có bao giờ đọc được vài chương, bận mấy hôm, rồi mở lại thì quên gần hết?", voiced with `gemini-3.8-flash-lite-tts` because the main voice model's free daily quota (10 requests) was used up; the other eight lines use `gemini-3.8-flash-tts`.

## Round 2 (owner feedback: music too gloomy, add narration, the "cưỡi ngựa xem hoa" beat did not land)

- **Music** replaced with a playful, curious pizzicato track (catalog id 23ce444f, "upbeat and informative"), level steady so it sits under the voice at volume 0.2. Chosen from its description and loudness profile, not by ear.
- **Narration** added, one line per scene (`audio_request.json`, `assets/voice/`). Voice: Google Gemini TTS (`gemini-3.8-flash-tts`, voice "Laomedeia", directed as cheerful but knowledgeable), on the owner's key from `.env`. The free tier allows 3 voice requests a minute, so the nine lines were made in batches. A first pass used macOS's "Linh" as a placeholder; it is gone.
- **The voice is the clock.** Each scene lasts its line plus 0.75 s, and on-screen words land on the spoken word using the word times in `assets/voice/words.json` ("là quên." on "quên", "Tự đọc" on "tự đọc", the three claim lines on their phrases). Those times come from a transcription pass, not from the voice engine, and the transcript misheard several words ("gột", "trương", "quếp"), so word times are approximate. For S2 the transcript's word count differs from the script's and four phrase times are entered by hand in `tools/build_promo.py` (`AT_BY_HAND`).
- **S2 rebuilt**: the book's pages rush past large and blurred, then all 269 real pages stand as a wall ("Cả cuốn: 269 trang"), fade to ghosts, and one card with three lines stays ("Đọng lại: vài dòng").
- S3 now builds "Tự đọc" + "AI" into the name on the spoken words; the tagline moved to the narration at the end card.
- `python3 tools/build_promo.py .` regenerates `index.html` and `compositions/` from the narration files. **It overwrites edits made to those files in the preview.** The music source lives in `.media/` (ignored by git); without it the script keeps the existing `assets/audio/bgm.mp3`.

## Creative calls

- Storyline comes from the owner's chat about the idea (forget what you read → summary tools only skim → combine both). It replaces the three storylines in `STORYLINES.md`, none of which was built.
- Look is the e-ink medium: flat #E9E9E5 ground, ink, Noto Sans (KOReader's UI face), text that refreshes in steps, full-refresh flashes as cuts. Accent #FFB000 appears three times: under "quên", on the book's sentence, under the end wordmark.
- Copy uses the chat's own words: "Đọc một đoạn là quên", "Cưỡi ngựa xem hoa", "Nhớ nhiều hơn / Đọc nhanh hơn / Mà đầy đủ hơn", "Bạn vẫn đọc. AI hỗ trợ."
- No competitor is named and the chat's "20%" figure is not used (not measured).

## What is real and what is rebuilt

- Real recordings (Boox Poke 5 emulator, KOReader, Gemini 3.6 Flash): page 60, the plugin menu, the brief appearing on reopen, its scroll to "CẦN NHỚ", page 42 with the toast.
- Real PDF pages rendered from the book: the streak in S2, page 30 in S4b. The highlighted sentence is the book's own.
- **Rebuilt, per the owner's instruction (feature exists, no recording of it):** S4b's toast and "Cài cắm và giải đáp" dialog. Labels are the plugin's real strings; the two paragraphs are the text Gemini stored for that thread.
- **Promised, not built:** S6 "Ghi chú chỗ hay" and "Đọc ngay trên web".
- The wait for the brief is cut: about 12 s in the recording, about 1 s on screen.

## Measured / only looked at / unchecked

- Measured: `check` passes with no errors. Music loudness profile over time (steady, about -20 dB RMS throughout). Peak time of each sound effect, placed one frame after its picture.
- Looked at: beat, seam and phone-width sheets.
- Unchecked: nobody has heard the music, the narration or the mix. The film has not been watched at full speed. Whether the narration pronounces every word correctly is unverified: the transcript differs from the script in a few words, which may be the transcriber or the voice.

## Kept warnings

- `line_unread` on S4b's dialog text and toast: they are evidence of the UI, not lines to read in full; the words on the left carry the beat.
- `timeline_track_too_dense`, `nested_media_start_basis_ambiguous`: structure notes, no effect on the picture.

## Weakest shot

S3's first 2.9 s: a quiet line and the device menu while the narration says "gộp cả hai lại", before "Tự đọc" lands.

## Open risks for publishing

- The book on screen is a commercial title (System Design Interview). For a public promo, swap in a public-domain book.
- Phone width: the quiet lines and pointer labels are small on a phone.
