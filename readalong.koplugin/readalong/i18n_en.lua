--[[ English catalog: Vietnamese source string -> English. Keep one entry
per msgid; tests/tests.lua checks every _("…") in the plugin has one. ]]
return {
    ["Đọc cùng AI"] =
        "ReadAlong AI",
    ["Trợ lý đọc sách: tóm tắt khi quay lại, nhắc lại chi tiết cài cắm, giải thích chỗ \"hồi sau sẽ rõ\". Dùng API key của chính bạn (BYOK)."] =
        "Reading companion: recaps when you come back, reminds you of earlier setups, explains \"more on this later\" passages. Uses your own API key (BYOK).",
    ["Không đọc được danh sách chương của sách này."] =
        "Cannot read the chapter list of this book.",
    ["Đọc cùng AI cho cuốn sách này?\n\nAI sẽ nhắc lại nội dung khi bạn quay lại đọc. Văn bản sách được gửi tới nhà cung cấp AI bạn đã chọn."] =
        "Use ReadAlong AI for this book?\n\nThe AI recaps the story when you come back to reading. The book's text is sent to the AI provider you chose.",
    ["Bật, không tiết lộ phần chưa đọc"] =
        "On, no spoilers",
    ["Bật, cho phép nói trước nội dung"] =
        "On, spoilers allowed",
    ["Không dùng cho sách này"] =
        "Not for this book",
    ["Chế độ nói trước nội dung cần nạp cả cuốn: %d chương, khoảng %d nghìn token đầu vào (ước tính thô)."] =
        "Spoiler mode processes the whole book: %d chapters, about %d thousand input tokens (rough estimate).",
    ["Chi phí đầu vào ước tính: %.2f USD."] =
        "Estimated input cost: %.2f USD.",
    ["Với %d request mỗi phút, việc nạp chạy nền trong lúc bạn đọc."] =
        "At %d requests per minute, processing runs in the background while you read.",
    ["Chương %d"] =
        "Chapter %d",
    ["Trang này có lời giải đáp: xem Đọc cùng AI"] =
        "This page has a payoff: see ReadAlong AI",
    ["Chỗ để ngỏ ở trang này đã có lời giải: Đọc cùng AI"] =
        "Open thread here is resolved: ReadAlong AI",
    ["Đã nhận xong dữ liệu nạp ngoài."] =
        "Server processing results all received.",
    ["Máy chủ nạp ngoài không còn việc nạp của sách này. Các chương chưa nhận được sẽ nạp tiếp qua nhà cung cấp API."] =
        "The processing server no longer has this book's job. Chapters not received yet will be processed through the API provider.",
    ["ĐƯỢC CÀI CẮM"] =
        "SET UP",
    ["ĐƯỢC GIẢI ĐÁP"] =
        "PAID OFF",
    ["Chưa được giải đáp ở phần bạn đã đọc."] =
        "Not resolved in the part you have read.",
    ["Tới chỗ cài cắm"] =
        "Go to setup",
    ["Tới chỗ giải đáp"] =
        "Go to payoff",
    ["Cài cắm và giải đáp"] =
        "Setup and payoff",
    ["Trang này không có chi tiết cài cắm hay giải đáp nào được ghi nhận."] =
        "No setup or payoff was noted on this page.",
    ["Trên trang này"] =
        "On this page",
    ["Chưa ghi nhận câu hỏi nào còn bỏ ngỏ ở phần bạn đã đọc."] =
        "No open questions noted in the part you have read.",
    ["Còn bỏ ngỏ"] =
        "Still open",
    ["Chưa có chi tiết nào được giải đáp ở phần bạn đã đọc."] =
        "Nothing has been resolved in the part you have read yet.",
    ["Đã được giải đáp"] =
        "Resolved",
    ["Hãy bật Đọc cùng AI cho sách này và thiết lập nhà cung cấp trước."] =
        "Turn on ReadAlong AI for this book and set up a provider first.",
    ["Chưa có mạng nên bỏ qua bản nhắc lại."] =
        "No network, so the recap was skipped.",
    ["Cần kết nối mạng để tạo bản nhắc lại."] =
        "A network connection is needed to write a recap.",
    ["Chưa đọc đủ để có gì nhắc lại."] =
        "Not enough read yet for a recap.",
    ["Đang chuẩn bị bản nhắc lại…\n(chạm để bỏ qua)"] =
        "Preparing the recap…\n(tap to skip)",
    ["Không tạo được bản nhắc lại."] =
        "Could not write the recap.",
    ["(Còn %d chương trước chưa nạp xong nên phần nhắc lại có thể thiếu.)"] =
        "(%d earlier chapters are not processed yet, so the recap may be incomplete.)",
    ["Trước khi đọc tiếp"] =
        "Before you read on",
    ["Lỗi mạng."] =
        "Network error.",
    ["API key bị từ chối hoặc hết hạn mức."] =
        "API key rejected or quota exhausted.",
    ["Nhà cung cấp đang giới hạn tốc độ, thử lại sau."] =
        "The provider is rate limiting, try again later.",
    ["Máy chủ của nhà cung cấp đang lỗi, thử lại sau."] =
        "The provider's server is failing, try again later.",
    ["Yêu cầu bị từ chối (kiểm tra tên model và địa chỉ)."] =
        "Request rejected (check the model name and address).",
    ["Phản hồi không đọc được."] =
        "Unreadable response.",
    ["Lỗi không rõ."] =
        "Unknown error.",
    ["Chưa có bản nhắc lại nào cho sách này."] =
        "No recap for this book yet.",
    ["Cần nhập đủ địa chỉ, model và API key trước."] =
        "Enter the address, model and API key first.",
    ["Đang thử kết nối…"] =
        "Testing the connection…",
    ["Kết nối tốt. Model trả lời: "] =
        "Connection works. The model replied: ",
    ["Kết nối thất bại."] =
        "Connection failed.",
    ["Nhà cung cấp AI"] =
        "AI provider",
    ["Địa chỉ API (OpenAI-compatible)"] =
        "API address (OpenAI-compatible)",
    ["Model"] =
        "Model",
    ["tên model"] =
        "model name",
    ["API key (mọi key đã nhập đều lưu dạng văn bản thường trên máy)"] =
        "API key (every key entered is stored as plain text on the device)",
    ["Hủy"] =
        "Cancel",
    ["Lưu"] =
        "Save",
    ["Xóa"] =
        "Delete",
    ["Xóa nhà cung cấp \"%s\" cùng địa chỉ, model và key của nó?"] =
        "Delete the provider \"%s\" with its address, model and key?",
    ["Sửa nhà cung cấp tùy chỉnh"] =
        "Edit custom provider",
    ["Thêm nhà cung cấp tùy chỉnh"] =
        "Add custom provider",
    ["Tên hiện trong menu"] =
        "Name shown in the menu",
    ["Máy chủ nhà"] =
        "Home server",
    ["tên model (chọn từ danh sách được sau khi lưu)"] =
        "model name (can be picked from a list after saving)",
    ["API key (để trống nếu không cần)"] =
        "API key (leave empty if not needed)",
    ["Thêm nhà cung cấp tùy chỉnh…"] =
        "Add custom provider…",
    ["Một API OpenAI-compatible bất kỳ, ví dụ máy chủ nạp ngoài (địa chỉ …/v1, key là mã truy cập). Giữ tay trên một nhà cung cấp tùy chỉnh để sửa hoặc xóa."] =
        "Any OpenAI-compatible API, for example the processing server (address …/v1, key is its access token). Long-press a custom provider to edit or delete it.",
    ["Theo ngôn ngữ của KOReader"] =
        "Follow KOReader's language",
    ["Cần kết nối mạng để lấy danh sách model."] =
        "A network connection is needed to fetch the model list.",
    ["Đang lấy danh sách model…"] =
        "Fetching the model list…",
    ["Không lấy được danh sách model."] =
        "Could not fetch the model list.",
    ["%d model. Lọc theo tên (để trống: xem tất cả)"] =
        "%d models. Filter by name (empty: show all)",
    ["Lọc"] =
        "Filter",
    ["Không có model nào khớp."] =
        "No model matches.",
    ["đang dùng"] =
        "in use",
    ["Mặc định của máy chủ (%s)"] =
        "Server default (%s)",
    ["Nhập tay…"] =
        "Enter manually…",
    ["Cần nhập địa chỉ API trước."] =
        "Enter the API address first.",
    ["Model của nhà cung cấp"] =
        "Provider models",
    ["Model nạp ngoài"] =
        "Server processing model",
    ["Model nạp ngoài (engine:model, ví dụ claude:sonnet)"] =
        "Server processing model (engine:model, e.g. claude:sonnet)",
    ["Chưa có lượt gọi AI nào."] =
        "No AI calls yet.",
    ["%s: %d lượt gọi, %d token vào, %d token ra"] =
        "%s: %d calls, %d tokens in, %d tokens out",
    [", khoảng %.2f USD"] =
        ", about %.2f USD",
    ["Nhập giá token trong Cài đặt để xem chi phí ước tính."] =
        "Enter token prices in Settings to see estimated costs.",
    ["Thống kê sử dụng"] =
        "Usage statistics",
    ["Tiếp tục nạp"] =
        "Resume processing",
    ["Tạm dừng nạp"] =
        "Pause processing",
    ["Nạp lại các chương bị lỗi"] =
        "Retry failed chapters",
    ["Nhận kết quả nạp ngoài ngay"] =
        "Fetch server results now",
    ["Hủy nạp ngoài"] =
        "Cancel server processing",
    ["Ngừng nhận kết quả từ máy chủ nạp ngoài? Các chương chưa nhận sẽ nạp tiếp qua nhà cung cấp API."] =
        "Stop receiving results from the processing server? Chapters not received yet will be processed through the API provider.",
    ["Ngừng"] =
        "Stop",
    ["Nạp ngoài (máy chủ riêng)…"] =
        "Process on your own server…",
    ["Xóa dữ liệu AI của sách này"] =
        "Delete this book's AI data",
    ["Xóa tóm tắt, nhân vật và các chi tiết cài cắm đã lưu cho sách này?"] =
        "Delete the summaries, characters and setups saved for this book?",
    ["Không còn chương nào chờ nạp."] =
        "No chapters left to process.",
    ["Cần kết nối mạng để gửi tới máy chủ nạp ngoài."] =
        "A network connection is needed to send to the processing server.",
    ["Đang kiểm tra máy chủ nạp ngoài…"] =
        "Checking the processing server…",
    ["Không dùng được máy chủ nạp ngoài."] =
        "Cannot use the processing server.",
    ["Kiểm tra máy chủ đang chạy và địa chỉ trong Cài đặt → Máy chủ nạp ngoài."] =
        "Check that the server is running and its address in Settings → Processing server.",
    ["Gửi %d chương chưa nạp tới máy chủ %s? Máy chủ nạp bằng %s. Plugin nhận kết quả khi sách đang mở và có mạng; đóng sách thì lần mở sau nhận tiếp."] =
        "Send %d unprocessed chapters to the server %s? The server processes them with %s. The plugin receives results while the book is open and online; close the book and it continues next time.",
    ["Cả phần chưa đọc cũng được gửi đi. Plugin vẫn chỉ cho bạn xem những gì đã đọc tới."] =
        "The unread part is sent too. The plugin still only shows you what you have read.",
    ["Gửi"] =
        "Send",
    ["Đang chuẩn bị và gửi các chương…\n(có thể mất một lúc với sách dài)"] =
        "Preparing and sending the chapters…\n(may take a while for a long book)",
    ["Gửi tới máy chủ nạp ngoài thất bại."] =
        "Sending to the processing server failed.",
    ["Không còn chương nào cần gửi."] =
        "No chapters left to send.",
    ["Đã gửi %d chương. Kết quả về dần trong lúc bạn đọc; xem tiến độ ở Trạng thái nạp sách."] =
        "Sent %d chapters. Results arrive while you read; see progress in Processing status.",
    ["Chưa có kết quả mới."] =
        "No new results yet.",
    ["Đang nhận %d chương từ máy chủ."] =
        "Receiving %d chapters from the server.",
    ["Máy chủ nạp ngoài"] =
        "Processing server",
    ["Địa chỉ máy chủ (in ra khi máy chủ khởi động)"] =
        "Server address (printed when the server starts)",
    ["Mã truy cập (--token của máy chủ, để trống nếu không đặt)"] =
        "Access token (the server's --token, empty if not set)",
    ["Thử"] =
        "Test",
    ["Kết nối tốt. Máy chủ nạp bằng "] =
        "Connection works. The server processes with ",
    ["Không kết nối được."] =
        "Cannot connect.",
    ["Chọn nhà cung cấp: "] =
        "Provider: ",
    ["Địa chỉ, model, API key"] =
        "Address, model, API key",
    ["Chọn model từ danh sách"] =
        "Pick a model from the list",
    ["Thử kết nối"] =
        "Test connection",
    ["Số request mỗi phút: %s"] =
        "Requests per minute: %s",
    ["Số request tối đa mỗi phút"] =
        "Maximum requests per minute",
    ["Nhắc lại ngắn sau: %s giờ nghỉ"] =
        "Short recap after: %s hours away",
    ["Số giờ nghỉ để nhắc lại chương đang đọc"] =
        "Hours away before recapping the current chapter",
    ["Nhắc lại đầy đủ sau: %s giờ nghỉ"] =
        "Full recap after: %s hours away",
    ["Số giờ nghỉ để nhắc lại cả các chương trước"] =
        "Hours away before also recapping earlier chapters",
    ["Ngôn ngữ giao diện (Language): %s"] =
        "Language: %s",
    ["theo KOReader (%s)"] =
        "follow KOReader (%s)",
    ["Ngôn ngữ trả lời: "] =
        "Answer language: ",
    ["AI trả lời bằng ngôn ngữ nào?"] =
        "Which language should the AI answer in?",
    ["Chưa đặt thì AI trả lời theo ngôn ngữ giao diện."] =
        "Until set, the AI answers in the interface language.",
    ["Giá token vào/ra: %s / %s USD mỗi triệu"] =
        "Token price in/out: %s / %s USD per million",
    ["Giá token đầu vào (USD mỗi triệu token)"] =
        "Input token price (USD per million tokens)",
    ["Giá token đầu ra (USD mỗi triệu token)"] =
        "Output token price (USD per million tokens)",
    ["Chạm để sửa giá đầu vào, giữ để sửa giá đầu ra."] =
        "Tap to edit the input price, long-press to edit the output price.",
    ["Máy chủ riêng (server/readalong_server.py) nạp sách bằng Claude Code, Codex hoặc API. Dùng nút Nạp ngoài trong Trạng thái nạp sách."] =
        "Your own server (server/readalong_server.py) processes books with Claude Code, Codex or an API. Use the server button in Processing status.",
    ["Model nạp ngoài: "] =
        "Server processing model: ",
    ["mặc định của máy chủ"] =
        "server default",
    ["Tự nhắc lại khi quay lại đọc"] =
        "Recap automatically when you come back",
    ["Báo khi trang có cài cắm hoặc giải đáp"] =
        "Notify when a page has a setup or payoff",
    ["Hỏi khi mở sách mới"] =
        "Ask when opening a new book",
    ["Yêu cầu model trả JSON (response_format)"] =
        "Ask the model for JSON (response_format)",
    ["Gọi mạng trong tiến trình con (không đơ màn hình)"] =
        "Network calls in a subprocess (no frozen screen)",
    ["Sách này không có lớp chữ (bản scan hoặc ảnh) nên AI không đọc được"] =
        "This book has no text layer (scan or images), so the AI cannot read it",
    ["Chưa hỗ trợ định dạng này"] =
        "This format is not supported yet",
    ["Không mở được cơ sở dữ liệu của plugin"] =
        "Cannot open the plugin's database",
    ["Nhắc lại đến chỗ đang đọc"] =
        "Recap up to where I am",
    ["Xem lại bản nhắc lại gần nhất"] =
        "Show the last recap",
    ["Dùng cho sách này"] =
        "Use for this book",
    ["Hãy thiết lập nhà cung cấp AI trong Cài đặt trước."] =
        "Set up an AI provider in Settings first.",
    ["Cho phép nói trước nội dung chưa đọc"] =
        "Allow spoilers about the unread part",
    ["Trạng thái nạp sách"] =
        "Processing status",
    ["Cài đặt"] =
        "Settings",
    ["Phần %d"] =
        "Part %d",
    ["API key bị từ chối hoặc hết hạn mức. Kiểm tra lại trong Cài đặt nhà cung cấp."] =
        "API key rejected or quota exhausted. Check the provider settings.",
    ["Đã nạp %d/%d chương"] =
        "Processed %d/%d chapters",
    [", %d lỗi"] =
        ", %d failed",
    [", %d đang nạp ngoài"] =
        ", %d on the server",
    [", chương “%s”: xong %d/%d phần"] =
        ", chapter “%s”: %d/%d parts done",
    ["đang nạp…"] =
        "processing…",
    ["đang chờ lượt gửi kế tiếp"] =
        "waiting for the next send slot",
    ["chưa có mạng"] =
        "no network",
    ["bị giới hạn tốc độ, sẽ thử lại sau"] =
        "rate limited, will retry later",
    ["máy chủ nhà cung cấp đang quá tải, sẽ thử lại sau"] =
        "the provider's server is overloaded, will retry later",
    ["API key bị từ chối"] =
        "API key rejected",
    [" (đang tạm dừng)"] =
        " (paused)",
    [". Có thể đổi sang model khác trong Cài đặt nhà cung cấp"] =
        ". You can switch to another model in the provider settings",
    [", thử lại sau "] =
        ", retrying in ",
    ["%d ngày %d giờ"] =
        "%d days %d hours",
    ["%d giờ %d phút"] =
        "%d hours %d minutes",
    ["%d phút"] =
        "%d minutes",
    ["Nhà cung cấp không trả danh sách model."] =
        "The provider returned no model list.",
    ["Không nhận được phản hồi."] =
        "No response received.",
    ["Phản hồi không có nội dung."] =
        "The response has no content.",
    ["Phản hồi không phải JSON: địa chỉ này có đúng là máy chủ nạp ngoài không?"] =
        "The response is not JSON: is this address really the processing server?",
    ["Không kết nối được máy chủ nạp ngoài."] =
        "Cannot connect to the processing server.",
    ["Máy chủ từ chối mã truy cập (token)."] =
        "The server rejected the access token.",
    ["Máy chủ không có việc nạp này."] =
        "The server does not have this job.",
    ["Máy chủ nạp ngoài báo lỗi."] =
        "The processing server reported an error.",
    ["Máy chủ nạp ngoài là bản cũ, chưa cho chọn model. Hãy cập nhật server/readalong_server.py rồi chạy lại."] =
        "The processing server is an old version without model choice. Update server/readalong_server.py and run it again.",
    ["Chưa nhập địa chỉ máy chủ."] =
        "No server address entered.",
    ["Địa chỉ này trả lời nhưng không phải máy chủ nạp ngoài của plugin."] =
        "This address answers, but it is not the plugin's processing server.",
    [" (mặc định của máy chủ)"] =
        " (server default)",
    ["Sách này đang có một việc nạp ngoài."] =
        "This book already has a server job.",
    ["Máy chủ không trả mã việc nạp."] =
        "The server returned no job id.",
    ["Đang nhận kết quả, đợi một chút."] =
        "Receiving results, wait a moment.",
    ["Việc nạp ngoài đã kết thúc."] =
        "The server job has ended.",
    ["Chưa có mạng."] =
        "No network.",
    ["Nạp ngoài: đang chuẩn bị chương %d/%d"] =
        "Server processing: preparing chapter %d/%d",
    ["Nạp ngoài: đang gửi lên máy chủ…"] =
        "Server processing: uploading…",
    ["Nạp ngoài: máy chủ xong %d/%d chương"] =
        "Server processing: %d/%d chapters done",
    ["máy chủ hết hạn mức, sẽ tự thử lại"] =
        "the server is out of quota, it will retry",
    ["nhà cung cấp quá tải hoặc mất mạng, máy chủ sẽ tự thử lại"] =
        "provider overloaded or offline, the server will retry",
    ["một phần bị lỗi, máy chủ sẽ thử lại"] =
        "a part failed, the server will retry",
    ["đang chờ lượt"] =
        "queued",
    ["đang nạp"] =
        "processing",
    ["máy chủ đang chờ để thử lại"] =
        "the server is waiting to retry",
    ["máy chủ gặp lỗi, cần xem lại máy chủ"] =
        "the server hit an error, check the server",
    [" (chưa có mạng)"] =
        " (no network)",
    [" (không liên lạc được máy chủ)"] =
        " (cannot reach the server)",
    [" (đang nhận kết quả)"] =
        " (receiving results)",
    ["Tùy chỉnh"] =
        "Custom",
    ["Ollama (máy trong nhà)"] =
        "Ollama (local machine)",
    ["Gói miễn phí: Google có thể dùng nội dung gửi lên để cải thiện sản phẩm."] =
        "Free tier: Google may use what you send to improve its products.",
    ["Sửa địa chỉ IP thành máy đang chạy Ollama. Nhớ tăng num_ctx trên máy đó."] =
        "Change the IP address to the machine running Ollama. Remember to raise num_ctx there.",
}
