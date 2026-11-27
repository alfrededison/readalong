# ReadAlong AI (readalong.koplugin) 0.1

[Tiếng Việt](README-vi.md)

A KOReader plugin: you do the reading, the AI reads along and reminds you of things at the right moment. It uses your own API key (BYOK), with no middleman server.

## Features

- **Recap when you come back.** Away for more than 8 hours: a recap of what you have read of the current chapter. More than 72 hours: earlier chapters too, plus the characters or concepts in play and the questions still open. Both thresholds can be changed.
- **Setups and payoffs.** While processing each chapter, the AI notes where the author leaves something open and where it gets resolved. When you reach a page with a payoff, the plugin tells you and shows the earlier setup, with a button to jump back to it.
- **Spoiler protection per book.** Off by default: only what you have read (plus one chapter ahead) is sent, and all stored data is filtered by your reading position before it reaches the model. Turn spoilers on and the whole book is processed, so a "more on this later" passage can show its answer right away.
- **Background processing with rate limits.** 6 requests per minute by default, backing off on 429 errors, pausing while offline, stopping for good on a rejected key.
- **Server processing.** Send the unprocessed chapters to your own server running on a computer. The server processes them with Claude Code (Claude Pro/Max plan), Codex (ChatGPT account) or any API. The plugin pulls the results back whenever it is online.
- **English and Vietnamese interface.** Follows KOReader's language (Vietnamese if KOReader is in Vietnamese, English otherwise), or pick one in **Settings → Language**. The AI answers in the interface language until you set **Answer language**.

## Installation

1. Copy the whole `readalong.koplugin` folder into `koreader/plugins/` (on Android/Boox usually `/sdcard/koreader/plugins/`).
2. Restart KOReader and open an EPUB or PDF.
3. Top menu → first tab → **ReadAlong AI** (top entry) → **Settings**:
   - **Provider** (Gemini, OpenRouter, Claude, OpenAI, DeepSeek, Ollama, or a custom provider of yours). The menu shows the provider in use.
   - **Address, model, API key**: paste the key, change the model name if needed. Or **Pick a model from the list**: the plugin fetches the provider's model list (for long lists such as OpenRouter's, it asks for a filter first).
   - **Test connection**.
4. Back in the menu, tick **Use for this book**. From the next book on, the plugin asks when you open a new book.

The plugin remembers the key, address and model of each provider: switch back and forth and the matching settings fill themselves in.

Custom providers (any OpenAI-compatible API: the processing server, a second Ollama, a gateway…): **Provider** → **Add custom provider…**, then enter a name, address, model and key. You can add several; long-press one to edit or delete it.

### Install with the script, keys included

Copy `.env.example` to `.env`, fill in the keys of the providers you use, then:

```
python3 install.py                                   # Android/Boox device over adb
python3 install.py --serial 6C1E1848                 # when several devices are plugged in
python3 install.py --dest /Volumes/KOBOeReader/.adds/koreader   # e-reader mounted as a drive
```

The script copies the plugin together with a `keys.env` file holding only those keys. On the next KOReader start, the plugin stores the key of each provider and deletes `keys.env`. Without the script, you can also copy `keys.env` (same format as `.env.example`) into the `readalong.koplugin` folder on the e-reader yourself.

Until KOReader next starts, `keys.env` sits in the e-reader's storage as plain text, readable by any app with storage access: open KOReader right after installing.

## Processing on your own server

Use this to process whole books with the Claude or ChatGPT plan you already pay for, instead of spending API quota. Recaps and the other features still use the API provider from Settings.

1. On a computer (Python 3, no extra libraries needed):

   ```
   python3 server/readalong_server.py --default claude:sonnet
   python3 server/readalong_server.py --default claude:sonnet \
       --provider openrouter=https://openrouter.ai/api/v1,OPENROUTER_API_KEY
   ```

   One server can run several engines; the plugin picks the engine and model for each job as `engine:model`:
   - `claude:<model>`: a signed-in Claude Code (Claude plan). The list has `fable`, `opus`, `sonnet`, `haiku`; a full model name can be typed in.
     On a machine where `/login` is not possible (a server, no browser): create a token with `claude setup-token` and put it in the environment before starting the server, `export CLAUDE_CODE_OAUTH_TOKEN=…`. The server does not read `~/.claude/settings.json`. If the token is in that file's `env` section, this command turns every variable of that section into an environment variable of the current shell (run it before starting the server, in the same shell):

     ```
     eval "$(python3 -c 'import json,os,shlex; e=json.load(open(os.path.expanduser("~/.claude/settings.json"))).get("env",{}); print("\n".join("export %s=%s" % (k, shlex.quote(str(v))) for k, v in e.items()))')"
     ```
   - `codex:<model>`: a signed-in Codex CLI (ChatGPT account). The list comes from `codex debug models`; plain `codex` uses the account's default model. The server ignores `~/.codex/config.toml`.
   - `<name>:<model>`: any OpenAI-compatible API (OpenRouter, Gemini, DeepSeek…), declared with `--provider NAME=ADDRESS,ENV_VAR_HOLDING_THE_KEY` (repeatable). The key stays on the computer; the plugin never sees it. The list comes from the provider's `GET /models`.
   - `--default`: what runs when the plugin does not choose (default `claude`).
   - `--parallel N` (default 1): send up to N requests at once, across books too. With N above 1, books sent after that are processed in two passes:
     - pass 1 reads each part on its own (summary, characters, setups);
     - pass 2 reads each part again with every earlier setup to find the payoffs; a setup resolved in several places keeps the earliest.

     Much faster for long books, but the book's text is sent twice, so it costs about twice the input tokens. Summaries also lack the previous chapter's summary as context, so they may read a little less smoothly. A job already under way carries on the old way.

   On start, the server prints the address and access token to enter in the plugin, for example `http://192.168.1.5:8787`. Without `--token`, the server creates a random token and keeps it across runs (in `~/.readalong-server/token`). Jobs are saved in `~/.readalong-server`, so a stopped server picks up where it left off when started again.
2. In the plugin: **Settings** → **Processing server**, enter the address and token, tap **Test**. Then **Server processing model** to pick from the server's list (or keep the server's default, or type one in).
3. Open a book → **Processing status** → **Process on your own server…** → **Send**.

The plugin splits chapters and extracts text as it does for API processing, then sends the whole unprocessed part to the server. The data that comes back is still filtered by reading position as usual. Results arrive each time the plugin asks the server, about once a minute while the book is open. Closing the book or turning off the e-reader midway is fine; the plugin asks again when the book is reopened.

- A chapter that fails on the server is marked as failed; **Retry failed chapters** continues it through the API from where it stopped.
- When Claude Code or Codex reports its quota is used up, the server waits and retries; the plugin shows a note in Processing status.
- **Cancel server processing** puts the chapters not yet received back in the API queue.

### Using the server as a custom provider

To run recaps and every other feature with Claude Code or Codex as well: **Settings** → **Provider** → **Add custom provider…**, address `http://<server address>:8787/v1`, the server's access token as API key. Then **Pick a model from the list**: it shows the server's `engine:model` choices, for example `claude:sonnet`, `codex:gpt-6-luna`.

- Every call starts a CLI, so it is slower than an API (a few seconds for a short answer, much longer for a chapter). When an answer is not ready after 20 seconds, the server trickles whitespace so KOReader does not drop the connection.
- These requests share the `--parallel` limit with server processing: with the default of 1, a recap waits for the chapter being processed.
- Turn on **Network calls in a subprocess**, or the screen freezes while waiting.
- The computer must be on and on the same network for the e-reader to use it.

Claude and ChatGPT plans are for your own use: do not expose the server to the internet or share it, and keep the access token private. The server and plugin talk plain, unencrypted HTTP, so use it only on your home network. Codex in read-only mode can still read files on the machine running the server, so only send books you trust when using `codex`.

Every provider is called through the OpenAI-compatible standard (`/chat/completions`). The default model names in the presets may be out of date; check the provider's page.

## Test status

Run on real KOReader (v2026.07.1, Android emulator configured as a Boox Poke 5) with a 269-page PDF and a mock provider (`tests/mock_llm.py`): asking on a new book, testing the connection, background processing in a subprocess, payoff page notices, jumping to setups, manual recaps and automatic recaps when reopening a book. Also:

- Every API used was checked against the KOReader source (commit of 21 Nov 2026) and lua-ljsqlite3.
- Every file was syntax-checked with LuaJIT.
- 1066 checks in `tests/` run the plugin's real logic against a stubbed KOReader: chapter splitting, quote location, the processing queue, back-off on errors, spoiler filtering, recap building, menus, PDF books, and the English catalog (every interface string translated, same format directives).
- The whole plugin was run on a real PDF (269 pages, 19 TOC entries): text extracted with PyMuPDF in the exact data structure KOReader's MuPDF returns, with a mocked model.

Not yet verified, needs trying on a device:

- HTTPS calls to real providers (only HTTP to a mock server so far). If the screen freezes or the plugin fails when calling the AI, turn off **Network calls in a subprocess** in Settings.
- A real e-ink screen and typing with KOReader's on-screen keyboard.
- EPUB books on real KOReader (only PDF so far).
- Extracting text through the last page of an EPUB (it jumps to the last page and back).
- PDF text extraction speed on an e-ink device (each chapter reads a few dozen pages at once, on the UI thread).
- Prompt quality with each model.

On errors, look in `crash.log` in the koreader folder (on Android: `adb logcat`) for lines with `ReadAlong` or `readalong.koplugin`.

## Limitations of 0.1

- PDF and DjVu need a text layer. Scans, images and comics do not work (the menu says so).
- PDF: chapters come from the file's table of contents; without one, the book is cut every 20 pages. Headers, footers and figure captions stay mixed into the text that is sent.
- Setup and payoff positions are accurate to the page, not the line.
- Only an OpenAI-compatible handler. No native Anthropic or Gemini API handler yet.
- No notes from highlights yet.
- The prompts sent to the model are written in Vietnamese and ask for answers in the answer language; models handle this fine, but the prompts themselves are not translated.
- API keys (of every provider entered) are stored as plain text in `settings/readalong.lua`.

## Layout

| File | Role |
| --- | --- |
| `main.lua` | Book open, page turn, suspend and close events; reading position; menus and dialogs |
| `readalong/settings.lua` | Provider presets, defaults |
| `readalong/i18n.lua` | Interface language; `i18n_en.lua` is the English catalog (Vietnamese source strings → English) |
| `readalong/provider.lua` | Builds requests, makes HTTP calls, classifies errors |
| `readalong/async.lua` | Runs network calls in a subprocess |
| `readalong/extractor.lua` | Table of contents → chapters, text extraction, quote location |
| `readalong/store.lua` | SQLite (`settings/readalong.sqlite3`) |
| `readalong/ingest.lua` | Chapter processing queue |
| `readalong/prompts.lua` | Prompts |
| `readalong/resume.lua` | Builds recaps |
| `readalong/threads.lua` | Setup–payoff logic |
| `readalong/remote.lua` | Server processing: sends chapters to the server, receives results |
| `server/readalong_server.py` | Processing server (HTTP, queue, disk storage), `/v1/chat/completions` |
| `server/chain.py` | Server-side chapter chain (sequential, or two parallel passes), same prompts as `prompts.lua` |
| `server/engines.py` | Claude Code, Codex, OpenAI-compatible APIs |

### Translating the interface

Interface strings are written in Vietnamese in the code, wrapped in `_()` from `readalong/i18n.lua`. Adding or changing one means adding its English text to `readalong/i18n_en.lua`; `tests/run_tests.py` fails on a string with no translation, an unused catalog entry, or format directives (`%d`, `%s`…) that differ between the two.

## Running the tests

```
pip install lupa
python3 tests/run_tests.py
python3 tests/test_server.py
```

`test_server.py` checks the processing server, including comparing the server-side prompts with `prompts.lua` character by character. Change a chapter prompt on one side and you must change the other too.

Run the whole plugin on a PDF file (needs `pip install pymupdf`):

```
python3 tests/run_tests.py --book book.pdf
```

The model is mocked by default. To send real requests, also set `READALONG_BASE_URL`, `READALONG_MODEL`, `READALONG_API_KEY` (and `READALONG_RPM`, default 6).

License: AGPL-3.0, the same license as KOReader.
