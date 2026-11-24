--[[ Prompt builders. Each returns an OpenAI-style messages array. ]]
local RaUtil = require("readalong/rautil")

local Prompts = {}

local function system(language)
    return "Bạn là trợ lý đọc sách. Bạn chỉ dựa vào văn bản được cung cấp, "
        .. "không dùng hiểu biết bên ngoài về cuốn sách hay tác giả kể cả khi bạn nhận ra nó, "
        .. "không bịa chi tiết. Luôn trả lời bằng " .. language .. "."
end

-- The book may be in another language than the answer: its own names and
-- terms may be kept, but marked as quotes rather than mixed in.
local function languageRule(language)
    return "- Viết bằng " .. language .. ". Tên riêng giữ đúng cách viết trong sách. "
        .. "Thuật ngữ hay từ ngữ đặc thù của sách nếu giữ nguyên bản gốc thì đặt trong ngoặc kép, "
        .. "có thể kèm giải nghĩa ngắn, ví dụ “Sinfonietta” (bản giao hưởng nhỏ). "
        .. "Tên riêng viết bằng hệ chữ khác với " .. language .. " cũng đặt trong ngoặc kép. "
        .. "Ngoài các trích dẫn đó, không chèn chữ hay ký tự của ngôn ngữ khác."
end

--[[ Chapter ingest. args:
title, text, part_i, part_n, open_threads = {{id, setup_text}},
previous = {{title, summary}}, language,
strict = nil | "json" | "script" (retry after bad JSON / stray characters),
stray = {run} (the stray character runs, for strict = "script") ]]
function Prompts.chapter(args)
    local out = {}
    out[#out + 1] = "Dưới đây là một phần của cuốn sách. Hãy đọc kỹ rồi trả về MỘT đối tượng JSON, "
        .. "không kèm chữ nào khác, theo đúng cấu trúc:"
    out[#out + 1] = [[{
  "summary": "tóm tắt 120-220 từ",
  "entities": [{"name": "tên", "kind": "character | concept | place | other", "note": "một câu: phần này cho biết thêm điều gì về nó"}],
  "setups": [{"text": "một câu mô tả điều tác giả cài cắm, hứa sẽ nói sau, hoặc câu hỏi bỏ ngỏ", "quote": "trích nguyên văn 5-12 từ ngay tại chỗ đó"}],
  "payoffs": [{"thread_id": 0, "text": "một hai câu: điều đó được giải đáp thế nào ở đây", "quote": "trích nguyên văn 5-12 từ ngay tại chỗ đó"}]
}]]
    out[#out + 1] = "Quy tắc:\n"
        .. "- summary: kể lại các diễn biến hoặc luận điểm chính theo thứ tự, nói rõ ai làm gì, "
        .. "vì sao và dẫn đến đâu. Ưu tiên điều người đọc cần nhớ để hiểu phần sau; "
        .. "bỏ chi tiết trang trí (đồ vật, cảnh vật, thông số) trừ khi văn bản nhấn mạnh chúng.\n"
        .. "- entities: chỉ nhân vật, nơi chốn, tổ chức hay khái niệm có vai trò thật sự trong phần này, "
        .. "thường 3-8 mục, tối đa 12; không thêm cho đủ số lượng, bỏ đồ vật hay địa điểm chỉ thoáng qua. "
        .. "Dùng đúng một cách gọi tên cho mỗi mục.\n"
        .. "- setups: tối đa 5 mục, chỉ những câu hỏi, bí ẩn hay điều được hứa hẹn mà CHƯA được giải đáp "
        .. "ngay trong phần này; việc đã diễn ra trọn vẹn trong phần này thì không tính. "
        .. "Không có thì trả mảng rỗng.\n"
        .. "- payoffs: chỉ dùng thread_id có trong danh sách \"Các điểm còn để ngỏ\" bên dưới, "
        .. "và chỉ khi phần này thật sự giải đáp nó; không có thì trả mảng rỗng.\n"
        .. "- quote phải chép đúng từng chữ từ văn bản.\n"
        .. languageRule(args.language)
    if args.strict == "script" then
        local shown = {}
        for i, s in ipairs(args.stray or {}) do shown[i] = "“" .. s .. "”" end
        out[#out + 1] = "QUAN TRỌNG: lần trước câu trả lời chèn chữ của ngôn ngữ khác không có trong sách"
            .. (#shown > 0 and (" (" .. table.concat(shown, ", ") .. ")") or "")
            .. ". Viết lại hoàn toàn bằng " .. args.language
            .. ", chỉ giữ nguyên tên riêng và thuật ngữ đúng như trong sách."
    elseif args.strict then
        out[#out + 1] = "QUAN TRỌNG: lần trước câu trả lời không phải JSON hợp lệ. "
            .. "Chỉ trả về JSON, bắt đầu bằng { và kết thúc bằng }."
    end
    if args.previous and #args.previous > 0 then
        local lines = { "Bối cảnh, tóm tắt các chương ngay trước:" }
        for _, p in ipairs(args.previous) do
            lines[#lines + 1] = "- " .. p.title .. ": " .. RaUtil.truncate(p.summary, 500)
        end
        out[#out + 1] = table.concat(lines, "\n")
    end
    if args.open_threads and #args.open_threads > 0 then
        local lines = { "Các điểm còn để ngỏ từ những phần trước:" }
        for _, t in ipairs(args.open_threads) do
            lines[#lines + 1] = string.format("- thread_id %d: %s", t.id, RaUtil.truncate(t.setup_text, 200))
        end
        out[#out + 1] = table.concat(lines, "\n")
    else
        out[#out + 1] = "Các điểm còn để ngỏ từ những phần trước: (chưa có)"
    end
    local heading = "Chương: " .. (args.title or "")
    if (args.part_n or 1) > 1 then
        heading = heading .. string.format(" (đoạn %d/%d của chương)", args.part_i, args.part_n)
    end
    out[#out + 1] = heading .. "\n<<<\n" .. args.text .. "\n>>>"
    return {
        { role = "system", content = system(args.language) },
        { role = "user", content = table.concat(out, "\n\n") },
    }
end

--[[ Resume brief. args:
mode = "short" | "long", book_title, chapter_title, read_text (current chapter
up to the reading position), previous = {{title, summary}}, entities =
{{name, note}}, open_threads = {text}, ahead (spoiler mode only: summary of
the whole current chapter), gap_text, missing (chapters not ingested yet) ]]
function Prompts.resume(args)
    local out = {}
    out[#out + 1] = string.format(
        "Người đọc quay lại cuốn \"%s\" sau %s. Hãy viết bản nhắc lại để họ đọc tiếp ngay được.",
        args.book_title or "", args.gap_text or "một thời gian")
    local rules = {
        "Yêu cầu:",
        "- Viết văn bản thường, không dùng markdown, không dùng ký hiệu # hay *.",
        languageRule(args.language),
    }
    if args.mode == "long" then
        rules[#rules + 1] = "- Tối đa 350 từ, chia ba phần có tiêu đề viết hoa: "
            .. "TRƯỚC ĐÓ (các chương trước, gọn), CHƯƠNG ĐANG ĐỌC (phần đã đọc, kỹ hơn), "
            .. "CẦN NHỚ (nhân vật hoặc khái niệm đang xuất hiện và câu hỏi còn bỏ ngỏ)."
    else
        rules[#rules + 1] = "- Tối đa 180 từ, chỉ nhắc lại phần đã đọc của chương đang đọc, "
            .. "kết bằng một câu cho biết người đọc đang dừng ở đâu."
    end
    if args.ahead and args.ahead ~= "" then
        rules[#rules + 1] = "- Người đọc cho phép nói trước nội dung: thêm một dòng cuối bắt đầu bằng "
            .. "\"SẮP TỚI:\" cho biết phần còn lại của chương đi đến đâu."
    else
        rules[#rules + 1] = "- TUYỆT ĐỐI không nhắc hay gợi ý bất cứ điều gì xảy ra sau chỗ người đọc đang dừng."
    end
    out[#out + 1] = table.concat(rules, "\n")

    if args.mode == "long" and args.previous and #args.previous > 0 then
        local lines = { "Tóm tắt các chương trước:" }
        for _, p in ipairs(args.previous) do
            lines[#lines + 1] = "- " .. p.title .. ": " .. p.summary
        end
        out[#out + 1] = table.concat(lines, "\n")
    end
    if args.mode == "long" and args.entities and #args.entities > 0 then
        local lines = { "Nhân vật và khái niệm đã xuất hiện gần đây:" }
        for _, e in ipairs(args.entities) do
            lines[#lines + 1] = "- " .. e.name .. ": " .. e.note
        end
        out[#out + 1] = table.concat(lines, "\n")
    end
    if args.mode == "long" and args.open_threads and #args.open_threads > 0 then
        local lines = { "Các điểm tác giả còn để ngỏ:" }
        for _, t in ipairs(args.open_threads) do
            lines[#lines + 1] = "- " .. t
        end
        out[#out + 1] = table.concat(lines, "\n")
    end
    if args.ahead and args.ahead ~= "" then
        out[#out + 1] = "Tóm tắt cả chương đang đọc (gồm phần chưa đọc, chỉ dùng cho dòng SẮP TỚI):\n" .. args.ahead
    end
    out[#out + 1] = "Chương đang đọc: " .. (args.chapter_title or "")
        .. "\nPhần người đọc đã đọc của chương này:\n<<<\n" .. (args.read_text or "") .. "\n>>>"
    return {
        { role = "system", content = system(args.language) },
        { role = "user", content = table.concat(out, "\n\n") },
    }
end

function Prompts.ping()
    return { { role = "user", content = "Trả lời đúng một từ: OK" } }
end

return Prompts
