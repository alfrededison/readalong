--[[ Pure logic for setup -> payoff threads. No UI here so it can be tested. ]]
local Threads = {}

--[[ Which threads deserve a hint on the page covering [from_pos, to_pos)?

Spoilers off: only payoffs on this page ("remember when…"). The setup is by
definition earlier, so nothing unread is revealed.
Spoilers on: additionally, setups on this page whose answer is already known. ]]
function Threads.onPage(threads, from_pos, to_pos, spoil)
    local hits = {}
    for _, t in ipairs(threads) do
        if t.status == "resolved" then
            if t.payoff_pos >= from_pos and t.payoff_pos < to_pos then
                hits[#hits + 1] = { thread = t, kind = "recall" }
            elseif spoil and t.setup_pos >= from_pos and t.setup_pos < to_pos then
                hits[#hits + 1] = { thread = t, kind = "explain" }
            end
        end
    end
    return hits
end

-- Setups the reader has passed that are not answered yet at their position.
function Threads.openAt(threads, pos)
    local out = {}
    for _, t in ipairs(threads) do
        if t.setup_pos <= pos and (t.status == "open" or t.payoff_pos > pos) then
            out[#out + 1] = t
        end
    end
    return out
end

-- Threads already answered at or before pos, most recent answer first.
function Threads.resolvedBefore(threads, pos)
    local out = {}
    for _, t in ipairs(threads) do
        if t.status == "resolved" and t.payoff_pos <= pos then
            out[#out + 1] = t
        end
    end
    table.sort(out, function(a, b) return a.payoff_pos > b.payoff_pos end)
    return out
end

return Threads
