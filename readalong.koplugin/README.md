# Đọc cùng AI (readalong.koplugin) 0.1

Plugin KOReader: bạn vẫn tự đọc, AI đọc cùng và nhắc lại đúng lúc. Dùng API key của chính bạn (BYOK), không có server trung gian.

## Tính năng

- **Nhắc lại khi quay lại đọc.** Nghỉ quá 8 giờ: nhắc phần đã đọc của chương hiện tại. Nghỉ quá 72 giờ: thêm các chương trước, nhân vật hoặc khái niệm đang xuất hiện, câu hỏi còn bỏ ngỏ. Hai ngưỡng chỉnh được.
- **Cài cắm và giải đáp.** Khi nạp từng chương, AI ghi lại chỗ tác giả để ngỏ và chỗ giải đáp. Đọc tới trang có lời giải đáp, plugin báo và cho xem lại chi tiết đã cài cắm, kèm nút nhảy về.
- **Chống spoil theo từng sách.** Mặc định tắt: chỉ phần đã đọc (cộng một chương kế tiếp) được gửi đi, và mọi dữ liệu được lọc theo vị trí đọc trước khi tới model. Bật lên: nạp cả cuốn, chỗ "hồi sau sẽ rõ" có thể xem lời giải ngay.
- **Nạp nền, có giới hạn tốc độ.** Mặc định 6 request mỗi phút, tự lùi khi gặp lỗi 429, tạm dừng khi mất mạng, dừng hẳn khi key sai.

## Cài đặt

1. Chép cả thư mục `readalong.koplugin` vào `koreader/plugins/` (trên Android/Boox thường là `/sdcard/koreader/plugins/`).
2. Khởi động lại KOReader, mở một cuốn EPUB.
3. Menu trên cùng → tab công cụ → **Đọc cùng AI** → **Cài đặt**:
   - **Chọn nhà cung cấp** (Gemini, OpenRouter, Claude, OpenAI, DeepSeek, Ollama, hoặc tùy chỉnh).
   - **Địa chỉ, model, API key**: dán key, sửa tên model nếu cần.
   - **Thử kết nối**.
4. Quay lại menu, tích **Dùng cho sách này**. Từ cuốn sau, plugin sẽ tự hỏi khi mở sách mới.

Mọi nhà cung cấp đều được gọi qua chuẩn OpenAI-compatible (`/chat/completions`). Tên model mặc định trong các preset có thể đã cũ; hãy kiểm tra trang của nhà cung cấp.

## Tình trạng kiểm thử

Bản này **chưa được chạy trên KOReader thật**. Đã làm:

- Đối chiếu từng API được dùng với mã nguồn KOReader (commit ngày 21/11/2026) và lua-ljsqlite3.
- Kiểm tra cú pháp mọi file bằng LuaJIT.
- 255 phép kiểm trong `tests/` chạy logic thật của plugin với KOReader giả lập: cắt chương, định vị đoạn trích, hàng đợi nạp, lùi khi lỗi, lọc chống spoil, tạo bản nhắc lại, dựng menu.

Chưa kiểm chứng được, cần thử trên máy:

- Gọi HTTPS thật và tiến trình con trên Android/Boox. Nếu màn hình đơ hoặc plugin lỗi khi gọi AI, tắt **Gọi mạng trong tiến trình con** trong Cài đặt.
- Giao diện thật: hộp thoại, bàn phím, thông báo trên màn e-ink.
- Lấy text tới hết trang cuối của sách (dùng thủ thuật nhảy tới trang cuối rồi quay lại).
- Chất lượng prompt với từng model.

Khi lỗi, xem `crash.log` trong thư mục koreader và tìm dòng có `ReadAlong`.

## Giới hạn của bản 0.1

- Chỉ sách dàn trang lại được (EPUB, FB2, MOBI…). PDF và DjVu chưa hỗ trợ.
- Vị trí cài cắm và giải đáp chính xác tới mức trang, không tới từng dòng.
- Chỉ có handler OpenAI-compatible. Chưa có handler API gốc của Anthropic và Gemini.
- Chưa có note từ highlight.
- API key lưu dạng văn bản thường trong `settings/readalong.lua`.

## Cấu trúc

| File | Vai trò |
| --- | --- |
| `main.lua` | Sự kiện mở sách, lật trang, ngủ, đóng; vị trí đọc; menu và hộp thoại |
| `readalong/settings.lua` | Preset nhà cung cấp, giá trị mặc định |
| `readalong/provider.lua` | Dựng request, gọi HTTP, phân loại lỗi |
| `readalong/async.lua` | Chạy lời gọi mạng trong tiến trình con |
| `readalong/extractor.lua` | Mục lục → chương, lấy text, định vị đoạn trích |
| `readalong/store.lua` | SQLite (`settings/readalong.sqlite3`) |
| `readalong/ingest.lua` | Hàng đợi nạp chương |
| `readalong/prompts.lua` | Prompt |
| `readalong/resume.lua` | Dựng bản nhắc lại |
| `readalong/threads.lua` | Logic cài cắm–giải đáp |

## Chạy test

```
pip install lupa
python3 tests/run_tests.py
```

Giấy phép: AGPL-3.0, cùng giấy phép với KOReader.
