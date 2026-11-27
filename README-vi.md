# Đọc cùng AI (readalong.koplugin) 0.1

[English](README.md)

Plugin KOReader: bạn vẫn tự đọc, AI đọc cùng và nhắc lại đúng lúc. Dùng API key của chính bạn (BYOK), không có server trung gian.

## Tính năng

- **Nhắc lại khi quay lại đọc.** Nghỉ quá 8 giờ: nhắc phần đã đọc của chương hiện tại. Nghỉ quá 72 giờ: thêm các chương trước, nhân vật hoặc khái niệm đang xuất hiện, câu hỏi còn bỏ ngỏ. Hai ngưỡng chỉnh được.
- **Cài cắm và giải đáp.** Khi nạp từng chương, AI ghi lại chỗ tác giả để ngỏ và chỗ giải đáp. Đọc tới trang có lời giải đáp, plugin báo và cho xem lại chi tiết đã cài cắm, kèm nút nhảy về.
- **Chống spoil theo từng sách.** Mặc định tắt: chỉ phần đã đọc (cộng một chương kế tiếp) được gửi đi, và mọi dữ liệu được lọc theo vị trí đọc trước khi tới model. Bật lên: nạp cả cuốn, chỗ "hồi sau sẽ rõ" có thể xem lời giải ngay.
- **Nạp nền, có giới hạn tốc độ.** Mặc định 6 request mỗi phút, tự lùi khi gặp lỗi 429, tạm dừng khi mất mạng, dừng hẳn khi key sai.
- **Nạp ngoài.** Gửi các chương chưa nạp tới máy chủ riêng chạy trên máy tính. Máy chủ nạp bằng Claude Code (gói Claude Pro/Max), Codex (tài khoản ChatGPT) hoặc một API bất kỳ. Plugin tự kéo kết quả về mỗi khi có mạng.
- **Giao diện tiếng Việt và tiếng Anh.** Theo ngôn ngữ của KOReader (KOReader tiếng Việt thì tiếng Việt, còn lại tiếng Anh), hoặc chọn trong **Cài đặt → Ngôn ngữ giao diện**. AI trả lời theo ngôn ngữ giao diện cho tới khi bạn đặt **Ngôn ngữ trả lời**.

## Cài đặt

1. Chép cả thư mục `readalong.koplugin` vào `koreader/plugins/` (trên Android/Boox thường là `/sdcard/koreader/plugins/`).
2. Khởi động lại KOReader, mở một cuốn EPUB hoặc PDF.
3. Menu trên cùng → tab đầu tiên → **Đọc cùng AI** (mục trên cùng) → **Cài đặt**:
   - **Chọn nhà cung cấp** (Gemini, OpenRouter, Claude, OpenAI, DeepSeek, Ollama, hoặc nhà cung cấp tùy chỉnh của bạn). Menu hiện tên nhà cung cấp đang dùng.
   - **Địa chỉ, model, API key**: dán key, sửa tên model nếu cần. Hoặc **Chọn model từ danh sách**: plugin lấy danh sách model của nhà cung cấp (danh sách dài như của OpenRouter thì hỏi chuỗi lọc trước).
   - **Thử kết nối**.
4. Quay lại menu, tích **Dùng cho sách này**. Từ cuốn sau, plugin sẽ tự hỏi khi mở sách mới.

Plugin nhớ key, địa chỉ và model riêng cho từng nhà cung cấp: đổi qua lại là cấu hình tương ứng tự điền vào.

Nhà cung cấp tùy chỉnh (API OpenAI-compatible bất kỳ: máy chủ nạp ngoài, Ollama thứ hai, gateway…): **Chọn nhà cung cấp** → **Thêm nhà cung cấp tùy chỉnh…**, nhập tên, địa chỉ, model, key. Thêm được nhiều cái; giữ tay trên một cái để sửa hoặc xóa.

### Cài bằng script, nạp sẵn key

Chép `.env.example` thành `.env`, điền key của những nhà cung cấp bạn dùng, rồi:

```
python3 install.py                                   # máy Android/Boox qua adb
python3 install.py --serial 6C1E1848                 # khi cắm nhiều máy
python3 install.py --dest /Volumes/KOBOeReader/.adds/koreader   # máy đọc cắm dạng ổ đĩa
```

Script chép plugin kèm file `keys.env` chỉ chứa các key trên. Lần khởi động KOReader kế tiếp, plugin lưu key cho từng nhà cung cấp rồi xóa `keys.env`. Không dùng script thì tự chép `keys.env` (cùng định dạng với `.env.example`) vào thư mục `readalong.koplugin` trên máy đọc cũng được.

Cho tới lần mở KOReader kế tiếp, `keys.env` nằm trong bộ nhớ máy đọc dạng văn bản thường, app nào có quyền đọc bộ nhớ cũng đọc được: mở KOReader ngay sau khi cài.

## Nạp ngoài bằng máy chủ riêng

Dùng khi muốn nạp cả cuốn bằng gói Claude hoặc ChatGPT bạn đã trả tiền, thay vì tốn hạn mức API. Nhắc lại và các tính năng khác vẫn dùng nhà cung cấp API trong Cài đặt.

1. Trên máy tính (Python 3, không cần cài thêm thư viện):

   ```
   python3 server/readalong_server.py --default claude:sonnet
   python3 server/readalong_server.py --default claude:sonnet \
       --provider openrouter=https://openrouter.ai/api/v1,OPENROUTER_API_KEY
   ```

   Một máy chủ chạy được nhiều engine; plugin chọn engine và model cho từng việc theo dạng `engine:model`:
   - `claude:<model>`: Claude Code đã đăng nhập (gói Claude). Danh sách gồm `fable`, `opus`, `sonnet`, `haiku`; nhập tay được tên model đầy đủ.
     Trên máy không `/login` được (máy chủ, máy không có trình duyệt): tạo token bằng `claude setup-token` rồi đặt vào biến môi trường trước khi chạy máy chủ, `export CLAUDE_CODE_OAUTH_TOKEN=…`. Máy chủ không đọc `~/.claude/settings.json`. Nếu token đang nằm trong mục `env` của file đó, lệnh sau đưa mọi biến trong mục này thành biến môi trường của shell hiện tại (chạy trước lệnh khởi động máy chủ, trong cùng shell):

     ```
     eval "$(python3 -c 'import json,os,shlex; e=json.load(open(os.path.expanduser("~/.claude/settings.json"))).get("env",{}); print("\n".join("export %s=%s" % (k, shlex.quote(str(v))) for k, v in e.items()))')"
     ```
   - `codex:<model>`: Codex CLI đã đăng nhập (tài khoản ChatGPT). Danh sách lấy từ `codex debug models`; chỉ ghi `codex` thì dùng model mặc định của tài khoản. Máy chủ bỏ qua `~/.codex/config.toml`.
   - `<tên>:<model>`: một API OpenAI-compatible bất kỳ (OpenRouter, Gemini, DeepSeek…), khai báo bằng `--provider TÊN=ĐỊA_CHỈ,BIẾN_MÔI_TRƯỜNG_CHỨA_KEY` (lặp lại được). Key nằm trên máy tính, plugin không cần biết. Danh sách lấy từ `GET /models` của nhà cung cấp.
   - `--default`: lựa chọn khi plugin không chọn (mặc định `claude`).
   - `--parallel N` (mặc định 1): gửi tối đa N request cùng lúc, kể cả của nhiều sách. Với N lớn hơn 1, sách gửi tới sau đó được nạp theo hai lượt:
     - lượt 1 đọc từng phần độc lập (tóm tắt, nhân vật, chỗ cài cắm);
     - lượt 2 đọc lại từng phần kèm mọi chỗ cài cắm phía trước để tìm lời giải; một chỗ được giải ở nhiều nơi thì giữ nơi sớm nhất.

     Nhanh hơn nhiều với sách dài, nhưng text sách được gửi hai lần nên tốn khoảng gấp đôi token đầu vào. Tóm tắt cũng không có tóm tắt chương trước làm bối cảnh, nên có thể kém liền mạch hơn một chút. Việc nạp đang dở vẫn chạy tiếp theo cách cũ.

   Khi khởi động, máy chủ in địa chỉ và mã truy cập để nhập vào plugin, ví dụ `http://192.168.1.5:8787`. Không truyền `--token` thì máy chủ tự tạo một mã ngẫu nhiên và giữ nguyên qua các lần chạy (trong `~/.readalong-server/token`). Việc nạp được lưu trong `~/.readalong-server`, nên tắt máy chủ rồi chạy lại thì nó làm tiếp.
2. Trong plugin: **Cài đặt** → **Máy chủ nạp ngoài**, nhập địa chỉ và mã, bấm **Thử**. Rồi **Model nạp ngoài** để chọn từ danh sách của máy chủ (hoặc giữ mặc định của máy chủ, hoặc nhập tay).
3. Mở sách → **Trạng thái nạp sách** → **Nạp ngoài (máy chủ riêng)…** → **Gửi**.

Plugin tự cắt chương và lấy text như khi nạp qua API, rồi gửi cả phần chưa đọc lên máy chủ. Dữ liệu nhận về vẫn được lọc theo vị trí đọc như bình thường. Kết quả về dần mỗi lần plugin hỏi máy chủ, khoảng một phút một lần khi sách đang mở. Đóng sách hay tắt máy đọc giữa chừng cũng được, mở sách lại là plugin hỏi tiếp.

- Chương nào lỗi trên máy chủ sẽ có trạng thái "lỗi"; **Nạp lại các chương bị lỗi** sẽ nạp tiếp qua API từ phần còn dang dở.
- Claude Code hoặc Codex báo hết hạn mức: máy chủ tự chờ rồi thử lại, plugin hiện thông báo trong Trạng thái nạp sách.
- **Hủy nạp ngoài** trả các chương chưa nhận về hàng đợi API.

### Dùng máy chủ riêng làm nhà cung cấp tùy chỉnh

Muốn nhắc lại và mọi tính năng khác cũng chạy bằng Claude Code hoặc Codex: **Cài đặt** → **Chọn nhà cung cấp** → **Thêm nhà cung cấp tùy chỉnh…**, địa chỉ `http://<địa chỉ máy chủ>:8787/v1`, API key là mã truy cập của máy chủ. Rồi **Chọn model từ danh sách**: danh sách hiện các lựa chọn `engine:model` của máy chủ, ví dụ `claude:sonnet`, `codex:gpt-6-luna`.

- Mỗi lần gọi phải khởi động CLI, nên chậm hơn gọi API (vài giây cho một câu ngắn, lâu hơn nhiều cho một chương). Câu trả lời chưa xong sau 20 giây thì máy chủ gửi dần khoảng trắng để KOReader không ngắt kết nối.
- Request này dùng chung giới hạn `--parallel` với việc nạp ngoài: với mặc định 1, nhắc lại phải chờ chương đang nạp xong.
- Nên bật **Gọi mạng trong tiến trình con**, nếu không màn hình đơ trong lúc chờ.
- Máy tính phải bật và cùng mạng thì máy đọc mới dùng được.

Gói Claude và ChatGPT chỉ dành cho bạn dùng: đừng mở máy chủ ra internet hay cho người khác dùng chung, và giữ kín mã truy cập. Máy chủ và plugin nói chuyện bằng HTTP thường, không mã hóa, nên chỉ dùng trong mạng nhà. Codex ở chế độ chỉ đọc vẫn đọc được file trên máy chạy máy chủ, nên chỉ gửi sách bạn tin tưởng khi dùng `codex`.

Mọi nhà cung cấp đều được gọi qua chuẩn OpenAI-compatible (`/chat/completions`). Tên model mặc định trong các preset có thể đã cũ; hãy kiểm tra trang của nhà cung cấp.

## Tình trạng kiểm thử

Đã chạy trên KOReader thật (v2026.07.1, máy ảo Android cấu hình Boox Poke 5) với một cuốn PDF 269 trang và nhà cung cấp giả lập (`tests/mock_llm.py`): hỏi khi mở sách mới, thử kết nối, nạp nền qua tiến trình con, báo trang có giải đáp, nhảy tới chỗ cài cắm, nhắc lại thủ công và tự nhắc lại khi mở lại sách. Ngoài ra:

- Đối chiếu từng API được dùng với mã nguồn KOReader (commit ngày 21/11/2026) và lua-ljsqlite3.
- Kiểm tra cú pháp mọi file bằng LuaJIT.
- 1066 phép kiểm trong `tests/` chạy logic thật của plugin với KOReader giả lập: cắt chương, định vị đoạn trích, hàng đợi nạp, lùi khi lỗi, lọc chống spoil, tạo bản nhắc lại, dựng menu, sách PDF, bảng dịch tiếng Anh (đủ mọi chuỗi giao diện, cùng ký hiệu định dạng).
- Chạy cả plugin trên một PDF thật (269 trang, mục lục 19 mục): text lấy bằng PyMuPDF theo đúng cấu trúc dữ liệu MuPDF của KOReader trả về, model được giả lập.

Chưa kiểm chứng được, cần thử trên máy:

- Gọi HTTPS tới nhà cung cấp thật (mới thử HTTP tới server giả). Nếu màn hình đơ hoặc plugin lỗi khi gọi AI, tắt **Gọi mạng trong tiến trình con** trong Cài đặt.
- Màn e-ink thật và nhập liệu bằng bàn phím ảo của KOReader.
- Sách EPUB trên KOReader thật (mới chạy PDF).
- Lấy text tới hết trang cuối của sách EPUB (dùng thủ thuật nhảy tới trang cuối rồi quay lại).
- Tốc độ lấy text PDF trên máy e-ink (mỗi chương đọc vài chục trang một lần, ngay trên luồng giao diện).
- Chất lượng prompt với từng model.

Khi lỗi, xem `crash.log` trong thư mục koreader (trên Android: `adb logcat`) và tìm dòng có `ReadAlong` hoặc `readalong.koplugin`.

## Giới hạn của bản 0.1

- PDF và DjVu cần có lớp chữ. Bản scan, ảnh, truyện tranh không dùng được (menu sẽ báo).
- PDF: chương lấy từ mục lục của file; không có mục lục thì cắt mỗi 20 trang. Header, footer và chú thích hình vẫn nằm lẫn trong text gửi đi.
- Vị trí cài cắm và giải đáp chính xác tới mức trang, không tới từng dòng.
- Chỉ có handler OpenAI-compatible. Chưa có handler API gốc của Anthropic và Gemini.
- Chưa có note từ highlight.
- API key (của mọi nhà cung cấp đã nhập) lưu dạng văn bản thường trong `settings/readalong.lua`.

## Cấu trúc

| File | Vai trò |
| --- | --- |
| `main.lua` | Sự kiện mở sách, lật trang, ngủ, đóng; vị trí đọc; menu và hộp thoại |
| `readalong/settings.lua` | Preset nhà cung cấp, giá trị mặc định |
| `readalong/i18n.lua` | Ngôn ngữ giao diện; `i18n_en.lua` là bảng dịch tiếng Anh (chuỗi gốc tiếng Việt → tiếng Anh) |
| `readalong/provider.lua` | Dựng request, gọi HTTP, phân loại lỗi |
| `readalong/async.lua` | Chạy lời gọi mạng trong tiến trình con |
| `readalong/extractor.lua` | Mục lục → chương, lấy text, định vị đoạn trích |
| `readalong/store.lua` | SQLite (`settings/readalong.sqlite3`) |
| `readalong/ingest.lua` | Hàng đợi nạp chương |
| `readalong/prompts.lua` | Prompt |
| `readalong/resume.lua` | Dựng bản nhắc lại |
| `readalong/threads.lua` | Logic cài cắm–giải đáp |
| `readalong/remote.lua` | Nạp ngoài: gửi chương lên máy chủ, nhận kết quả |
| `server/readalong_server.py` | Máy chủ nạp ngoài (HTTP, hàng đợi, lưu đĩa), `/v1/chat/completions` |
| `server/chain.py` | Chuỗi nạp chương phía máy chủ (tuần tự, hoặc hai lượt song song), prompt giống `prompts.lua` |
| `server/engines.py` | Claude Code, Codex, API OpenAI-compatible |

### Dịch giao diện

Chuỗi giao diện viết bằng tiếng Việt trong code, bọc trong `_()` của `readalong/i18n.lua`. Thêm hay sửa một chuỗi thì thêm bản tiếng Anh vào `readalong/i18n_en.lua`; `tests/run_tests.py` báo lỗi khi có chuỗi chưa dịch, mục dịch không còn dùng, hoặc ký hiệu định dạng (`%d`, `%s`…) hai bên khác nhau.

## Chạy test

```
pip install lupa
python3 tests/run_tests.py
python3 tests/test_server.py
```

`test_server.py` kiểm tra máy chủ nạp ngoài, gồm việc so prompt phía máy chủ với `prompts.lua` từng ký tự. Sửa prompt chương ở một bên thì phải sửa cả bên kia.

Chạy cả plugin trên một file PDF (cần `pip install pymupdf`):

```
python3 tests/run_tests.py --book sach.pdf
```

Mặc định model được giả lập. Muốn gửi request thật, đặt thêm `READALONG_BASE_URL`, `READALONG_MODEL`, `READALONG_API_KEY` (và `READALONG_RPM`, mặc định 6).

Giấy phép: AGPL-3.0, cùng giấy phép với KOReader.
