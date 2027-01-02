-- Mock KOReader modules so dofile works outside KOReader
for _, mod in ipairs({
    "lua-ljsqlite3/init", "datastorage", "logger",
    "ui/network/manager", "docsettings", "device", "gettext",
}) do
    package.preload[mod] = function()
        if mod == "gettext" then
            return setmetatable({ ngettext = function(one, many, n) return n == 1 and one or many end },
                { __call = function(_, s) return s end })
        end
        if mod == "logger" then return { info = function() end, warn = function() end } end
        return {}
    end
end

local Sync = dofile("plugins/bookstreak.koplugin/sync.lua")

-- Create a minimal Sync instance (only _groupByBook needs no deps)
local sync = Sync:new({}, {}, {}, {})

-- ============================================================
-- Test: _groupByBook must use book.pages, not psd.total_pages
-- ============================================================
-- Scenario: EPUB with 700 physical pages, user changed font size mid-read
-- causing psd.total_pages to drop to 330. Without the fix, the plugin
-- sends pages=330, server computes 321/330=97% → false "Finished".

local reflow_rows = {
    -- Early reading: reflow config had 700 pages
    { md5 = "abc123", title = "Big Book", authors = "Author", pages = 700, series = nil,
      page = 50,  start_time = 1000, duration = 60, total_pages = 700 },
    { md5 = "abc123", title = "Big Book", authors = "Author", pages = 700, series = nil,
      page = 100, start_time = 2000, duration = 60, total_pages = 700 },
    -- User changed font size → reflow to 330 total pages
    { md5 = "abc123", title = "Big Book", authors = "Author", pages = 700, series = nil,
      page = 200, start_time = 3000, duration = 60, total_pages = 330 },
    { md5 = "abc123", title = "Big Book", authors = "Author", pages = 700, series = nil,
      page = 321, start_time = 4000, duration = 60, total_pages = 330 },
}

local books, order = sync:_groupByBook(reflow_rows)
assert(books["abc123"].pages == 700,
    "FAIL: pages should be 700 (book.pages), got " .. tostring(books["abc123"].pages) ..
    " — psd.total_pages must not override book.pages")

print("PASS: reflow does not override book.pages")

-- ============================================================
-- Test: each page counts against the page count of the moment it was read
-- ============================================================
-- KOReader numbers a page by the layout of the moment it was read and keeps that
-- layout's total beside it; its own page_stat view rescales page * pages / total_pages.

local function sent_pages(rows)
    local grouped = sync:_groupByBook(rows)
    local pages = {}
    for _, ps in ipairs(grouped[rows[1].md5].page_stats) do table.insert(pages, string.format("%.0f", ps.page)) end
    return table.concat(pages, ",")
end

local rescale_cases = {
    { name = "page 321 read in a 330-page layout is sent as page 681 of 700",
      rows = reflow_rows, want = "50,100,424,681" },
    { name = "page 600 read in a 700-page layout is sent as page 283 of 330",
      rows = {
          { md5 = "big2small", title = "B", authors = "A", pages = 330, page = 600, start_time = 1000, duration = 60, total_pages = 700 },
          { md5 = "big2small", title = "B", authors = "A", pages = 330, page = 300, start_time = 2000, duration = 60, total_pages = 330 },
      },
      want = "283,300" },
}

for _, c in ipairs(rescale_cases) do
    local got = sent_pages(c.rows)
    assert(got == c.want, "FAIL: " .. c.name .. ": want pages " .. c.want .. ", got " .. got)
    print("PASS: " .. c.name)
end

-- ============================================================
-- Test: a session's page count is the screens read, whatever the layout
-- ============================================================

local hundred_rows = {}
for page = 601, 700 do
    table.insert(hundred_rows, { md5 = "hundred", title = "B", authors = "A", pages = 330, page = page,
        start_time = page * 60, duration = 60, total_pages = 700 })
end

local seen, screens = {}, 0
for _, ps in ipairs(sync:_groupByBook(hundred_rows)["hundred"].page_stats) do
    if not seen[ps.page] then
        seen[ps.page] = true
        screens = screens + 1
    end
end
assert(screens == 100, "FAIL: 100 pages read in a 700-page layout should count 100, got " .. screens)
print("PASS: 100 pages read in a 700-page layout count 100 on a 330-page book")

-- ============================================================
-- Test: when book.pages is nil/0, fall back to psd.total_pages
-- ============================================================
-- Some KOReader installs store 0 in book.pages for certain formats.

local fallback_rows = {
    { md5 = "def456", title = "No Pages Book", authors = "Author", pages = 0, series = nil,
      page = 10, start_time = 1000, duration = 60, total_pages = 250 },
    { md5 = "def456", title = "No Pages Book", authors = "Author", pages = 0, series = nil,
      page = 20, start_time = 2000, duration = 60, total_pages = 250 },
}

local books2, order2 = sync:_groupByBook(fallback_rows)
assert(books2["def456"].pages == 250,
    "FAIL: when book.pages=0, should fall back to psd.total_pages 250, got " ..
    tostring(books2["def456"].pages))

print("PASS: fallback to psd.total_pages when book.pages is 0")

-- ============================================================
-- Test: when book.pages is nil, fall back to psd.total_pages
-- ============================================================

local nil_pages_rows = {
    { md5 = "ghi789", title = "Nil Pages Book", authors = "Author", pages = nil, series = nil,
      page = 5, start_time = 1000, duration = 60, total_pages = 180 },
}

local books3, order3 = sync:_groupByBook(nil_pages_rows)
assert(books3["ghi789"].pages == 180,
    "FAIL: when book.pages=nil, should fall back to psd.total_pages 180, got " ..
    tostring(books3["ghi789"].pages))

print("PASS: fallback to psd.total_pages when book.pages is nil")

-- ============================================================
-- Test: normal case — book.pages valid, no reflow mismatch
-- ============================================================

local normal_rows = {
    { md5 = "jkl012", title = "Normal Book", authors = "Author", pages = 300, series = nil,
      page = 150, start_time = 1000, duration = 60, total_pages = 300 },
}

local books4, order4 = sync:_groupByBook(normal_rows)
assert(books4["jkl012"].pages == 300,
    "FAIL: normal case should keep book.pages=300, got " .. tostring(books4["jkl012"].pages))

print("PASS: normal case preserves book.pages")

-- ============================================================
-- Test: KOReader reading and notes are sent until stored
-- ============================================================
-- The real sync, queue, settings and sidecar reader, on a device made of temp files:
-- a statistics database, one highlighted book, and a server that answers as koreader-sync does.

local tmp = os.tmpname()
os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "/book.sdr'")
local BOOK_PATH = tmp .. "/book.epub"

local function write_file(path, content)
    local file = assert(io.open(path, "w"))
    file:write(content)
    file:close()
end

--- A table as Lua source: what the queue file and the sidecar hold.
local function to_source(value)
    if type(value) ~= "table" then return string.format("%q", value) end
    local parts = {}
    for k, v in pairs(value) do table.insert(parts, "[" .. to_source(k) .. "]=" .. to_source(v)) end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function at(datetime)
    local y, m, d, h = datetime:match("(%d+)-(%d+)-(%d+) (%d+)")
    return os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = tonumber(h) })
end

package.preload["rapidjson"] = function()
    return { encode = to_source, decode = function(text) return load("return " .. text)() end }
end
package.preload["ffi/util"] = function()
    return {
        fsyncOpenedFile = function(file) file:flush() end,
        template = function(text, ...)
            local values = { ... }
            return (text:gsub("%%(%d)", function(i) return tostring(values[tonumber(i)]) end))
        end,
    }
end
package.preload["luasettings"] = function()
    return { open = function()
        local values = {}
        return {
            readSetting = function(_, key) return values[key] end,
            saveSetting = function(_, key, value) values[key] = value end,
            flush = function() end,
        }
    end }
end
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function(path, what)
        local file = not what and io.open(path, "r")
        return file and file:close() and {} or nil
    end }
end
local DataStorage = require("datastorage")
DataStorage.getSettingsDir = function() return tmp end
DataStorage.getDataDir = function() return tmp end
DataStorage.getHistoryDir = function() return tmp .. "/history" end
local online = true
require("ui/network/manager").isOnline = function() return online end
require("device").model = "Kobo_nova"
local DocSettings = require("docsettings")
DocSettings.open = function() return { readSetting = function(_, key) return key == "partial_md5_checksum" and "book-1" or nil end } end
DocSettings.getSidecarDir = function() return tmp .. "/book.sdr" end

--- What KOReader has saved of the book's highlights and notes.
local function save_annotations(...)
    write_file(tmp .. "/book.sdr/metadata.epub.lua", "return " .. to_source({ annotations = { ... } }))
end

--- page_stat_data joined to book, in the column order sync.lua reads.
local page_stats = {}
local function read_page(md5, page, datetime)
    table.insert(page_stats, { md5, page, at(datetime), 60, 300, "Title " .. md5, "Author", 300, nil, md5, 0, 0 })
end
require("lua-ljsqlite3/init").open = function()
    return {
        close = function() end,
        prepare = function()
            local since
            return {
                bind = function(_, value) since = value end,
                rows = function()
                    local i = 0
                    return function()
                        repeat i = i + 1 until not page_stats[i] or page_stats[i][3] > since
                        return page_stats[i]
                    end
                end,
            }
        end,
    }
end

local Queue = dofile("plugins/bookstreak.koplugin/queue.lua")
local SidecarReader = dofile("plugins/bookstreak.koplugin/sidecar_reader.lua")
local Settings = dofile("plugins/bookstreak.koplugin/settings.lua")

--- One device: `start` opens KOReader on what is on disk, `sent` lists what each request held
-- and `pages` every page sent.
local function device(last_sync, server)
    os.remove(tmp .. "/bookstreak_queue.json")
    os.remove(tmp .. "/bookstreak_queue.json.old")
    page_stats = {}
    save_annotations()
    local settings, sent, pages = Settings:new(), {}, {}
    for key, value in pairs({ username = "u", password = "p", device_id = "d", last_sync_time = at(last_sync) }) do
        settings:set(key, value)
    end
    local api = { post = function(_, payload)
        local books = {}
        for _, b in ipairs(payload.books) do
            local notes = {}
            for _, a in ipairs(b.annotations) do table.insert(notes, a.note) end
            for _, day in ipairs(b.sessions) do
                for _, ps in ipairs(day.pages) do table.insert(pages, ps.page) end
            end
            table.insert(books, b.md5 .. (#notes > 0 and " with " .. table.concat(notes, ",") or ""))
        end
        table.insert(sent, table.concat(books, " and "))
        return server(payload)
    end }
    return {
        start = function()
            local queue = Queue:new(api)
            return Sync:new(settings, api, queue, SidecarReader:new()), queue, settings
        end,
        sent = sent,
        pages = pages,
    }
end

local function stores_all(payload)
    return { status = "ok", books_synced = #payload.books, server_time = at("2026-12-26 12") }
end

--- How many of 120 books are stored when the second batch got no answer, `between` that sync and the next.
local function stored_of_120(between)
    local posts, stored = 0, {}
    local d = device("2026-12-25 12", function(payload)
        posts = posts + 1
        if posts == 2 then return nil, "timeout" end
        for _, book in ipairs(payload.books) do stored[book.md5] = true end
        return stores_all(payload)
    end)
    for i = 1, 120 do read_page("book-" .. i, i, "2026-12-26 10") end
    d.start():syncAll()
    between()
    read_page("book-1", 2, "2026-12-26 11")
    d.start():syncBook(BOOK_PATH)
    local count = 0
    for _ in pairs(stored) do count = count + 1 end
    return { count }
end

local sent_cases = {
    {
        name = "one book of a batch failed: only that one is sent again",
        run = function()
            local d = device("2026-12-25 12", function(payload)
                return { status = #payload.books > 1 and "ok" or "error", books_synced = #payload.books - 1,
                    books_errored = 1, books_failed = { "book-2" }, error_details = { "Title book-2: failed" }, server_time = at("2026-12-26 12") }
            end)
            read_page("book-1", 10, "2026-12-26 10")
            read_page("book-2", 20, "2026-12-26 11")
            d.start():syncAll()
            for _ = 1, 8 do
                local _, queue = d.start()
                queue:flush()
            end
            return d.sent
        end,
        want = "book-1 and book-2 | book-2 | book-2 | book-2 | book-2",
    },
    {
        name = "a note written later",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            local old = { datetime = "2026-12-20 10:05:00", drawer = "lighten", text = "another quote", note = "an old note", pageno = 10 }
            read_page("book-1", 10, "2026-12-20 10")
            save_annotations({ datetime = "2026-12-20 10:00:00", drawer = "lighten", text = "a quote", pageno = 10 }, old)
            d.start():syncBook(BOOK_PATH)
            save_annotations({ datetime = "2026-12-20 10:00:00", datetime_updated = "2026-12-26 10:00:00", drawer = "lighten", text = "a quote", note = "my note", pageno = 10 }, old)
            d.start():syncBook(BOOK_PATH)
            d.start():syncBook(BOOK_PATH)
            return d.sent
        end,
        want = "book-1 with an old note | book-1 with my note",
    },
    {
        name = "a note KOReader saved to the book's file only after its page was sent",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            read_page("book-1", 10, "2026-12-26 10")
            d.start():syncBook(BOOK_PATH)
            save_annotations({ datetime = "2026-12-26 10:00:30", drawer = "lighten", text = "a quote", note = "my note", pageno = 10 })
            d.start():syncBook(BOOK_PATH)
            d.start():syncBook(BOOK_PATH)
            return d.sent
        end,
        want = "book-1 | book-1 with my note",
    },
    {
        name = "the page open during a sync goes with the next one",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            read_page("book-1", 10, "2026-12-26 10")
            d.start():syncBook(BOOK_PATH)
            read_page("book-1", 11, "2026-12-26 11")
            d.start():syncBook(BOOK_PATH)
            d.start():syncBook(BOOK_PATH)
            return d.pages
        end,
        want = "10 | 11",
    },
    {
        name = "51 books first synced without Wi-Fi all arrive once online",
        run = function()
            local stored = {}
            local d = device("2026-12-25 12", function(payload)
                if #payload.books > 50 then return nil, 400 end
                for _, book in ipairs(payload.books) do table.insert(stored, book.md5) end
                return stores_all(payload)
            end)
            for i = 1, 51 do read_page("book-" .. i, i, "2026-12-26 10") end
            online = false
            d.start():syncAll()
            online = true
            local _, queue = d.start()
            queue:flush()
            return { #stored }
        end,
        want = "51",
    },
    {
        name = "the clock ran two hours ahead and was corrected: each page goes once",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            read_page("book-1", 10, "2026-12-26 14")
            d.start():syncBook(BOOK_PATH)
            read_page("book-1", 11, "2026-12-26 13")
            d.start():syncBook(BOOK_PATH)
            d.start():syncBook(BOOK_PATH)
            return d.pages
        end,
        want = "10 | 11",
    },
    {
        name = "the page open during the sync after a clock correction goes with the next one",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            read_page("book-1", 10, "2026-12-26 14")
            d.start():syncBook(BOOK_PATH)
            read_page("book-1", 11, "2026-12-26 11")
            d.start():syncBook(BOOK_PATH)
            return d.pages
        end,
        want = "10 | 11",
    },
    {
        name = "the second batch of 120 books got no answer: every book arrives",
        run = function() return stored_of_120(function() end) end,
        want = "120",
    },
    {
        name = "the power went while the books still to send were being saved: every book arrives",
        run = function()
            return stored_of_120(function()
                local path = tmp .. "/bookstreak_queue.json"
                local file = assert(io.open(path, "r"))
                local content = file:read("*a")
                file:close()
                write_file(path, content:sub(1, #content // 2))
            end)
        end,
        want = "120",
    },
    {
        name = "pages waiting in the queue on a device whose clock runs fast all arrive",
        run = function()
            local posts, stored = 0, {}
            local d = device("2026-12-25 12", function(payload)
                posts = posts + 1
                if posts == 2 then return nil, "timeout" end
                for _, book in ipairs(payload.books) do
                    for _, day in ipairs(book.md5 == "book-1" and book.sessions or {}) do
                        for _, ps in ipairs(day.pages) do table.insert(stored, ps.page) end
                    end
                end
                return stores_all(payload)
            end)
            for i = 51, 1, -1 do read_page("book-" .. i, i, "2026-12-26 14") end
            d.start():syncAll()
            read_page("book-1", 2, "2026-12-26 15")
            online = false
            d.start():syncBook(BOOK_PATH)
            online = true
            local _, queue = d.start()
            queue:flush()
            return stored
        end,
        want = "1 | 2",
    },
    {
        name = "60 books queued by the released plugin all arrive",
        run = function()
            local stored = {}
            local d = device("2026-12-25 12", function(payload)
                if #payload.books > 50 then return nil, 400 end
                for _, book in ipairs(payload.books) do table.insert(stored, book.md5) end
                return stores_all(payload)
            end)
            local books = {}
            for i = 1, 60 do table.insert(books, { md5 = "book-" .. i, sessions = {}, annotations = {} }) end
            write_file(tmp .. "/bookstreak_queue.json", to_source({ { books = books, last_sync_time = 0 } }))
            local _, queue = d.start()
            queue:flush()
            return { #stored }
        end,
        want = "60",
    },
    {
        name = "a note edited offline after a font size change arrives as last written",
        run = function()
            local d = device("2026-12-25 12", stores_all)
            local function write_note(note, datetime)
                save_annotations({ datetime = "2026-12-26 10:00:00", datetime_updated = datetime, drawer = "lighten", text = "a quote", note = note, pageno = 10 })
                d.start():syncBook(BOOK_PATH)
            end
            online = false
            read_page("book-1", 10, "2026-12-26 10")
            write_note("first words", "2026-12-26 10:01:00")
            page_stats[1][8] = 600
            write_note("last words", "2026-12-26 11:00:00")
            online = true
            local _, queue = d.start()
            queue:flush()
            return d.sent
        end,
        want = "book-1 with last words",
    },
    {
        name = "books too big for one push go in smaller ones",
        run = function()
            local d = device("2026-12-25 12", function(payload)
                if #payload.books > 1 then return nil, 413 end
                return stores_all(payload)
            end)
            for i = 1, 3 do read_page("book-" .. i, i, "2026-12-26 10") end
            d.start():syncAll()
            return d.sent
        end,
        want = "book-1 and book-2 and book-3 | book-1 | book-2 and book-3 | book-2 | book-3",
    },
}

for _, c in ipairs(sent_cases) do
    local got = table.concat(c.run(), " | ")
    assert(got == c.want, "FAIL: " .. c.name .. ": want " .. c.want .. ", got " .. got)
    print("PASS: " .. c.name)
end
-- ============================================================
-- Test: after "Sync now" the reader sees which books weren't saved, and why
-- ============================================================
-- The plugin's own menu action, on a screen that keeps the last message shown.

local shown
package.preload["ui/uimanager"] = function()
    return {
        show = function(_, widget) shown = widget.text end,
        close = function() end,
        forceRePaint = function() end,
        nextTick = function(_, task) task() end,
    }
end
local function widget() return { new = function(_, fields) return fields end, extend = function(_, fields) return fields end } end
for _, mod in ipairs({ "ui/widget/container/widgetcontainer", "ui/widget/infomessage", "ui/widget/inputdialog" }) do
    package.preload[mod] = widget
end
package.preload["apps/reader/readerui"] = function() return {} end
for mod, loaded in pairs({ settings = Settings, queue = Queue, sidecar_reader = SidecarReader, sync = Sync, api = {}, updater = {} }) do
    package.preload[mod] = function() return loaded end
end
local Plugin = dofile("plugins/bookstreak.koplugin/main.lua")

local shown_cases = {
    {
        name = "one book saved, one not",
        answer = { books_synced = 1, sessions_created = 1, left_out = { { title = "Dune", reason = "a reading day has a wrong date" } } },
        want = "1 books synced, 1 sessions\n\nNot saved in full:\nDune (a reading day has a wrong date)",
    },
    {
        name = "no book saved, and nothing is left to send",
        answer = { books_synced = 0, sessions_created = 0, left_out = { { title = "A book by Frank Herbert", reason = "it has no title" } } },
        want = "Not saved in full:\nA book by Frank Herbert (it has no title)",
    },
    {
        name = "no book saved, and one is sent again later",
        answer = { status = "error", books_synced = 0, sessions_created = 0, books_failed = { "book-1" }, error_details = { "Emma: timeout" },
            left_out = { { title = "A book by Frank Herbert", reason = "it has no title" } } },
        want = "Sync failed: Emma: timeout\n\nYour data has been queued. Tap 'Sync now' to retry.\n\nNot saved in full:\nA book by Frank Herbert (it has no title)",
    },
    {
        name = "no book saved: KOReader has no file ID for it",
        md5 = "",
        want = "Not saved in full:\nTitle  (it has no file ID)",
    },
}
for _, c in ipairs(shown_cases) do
    local d = device("2026-12-25 12", function()
        local answer = { status = "ok", books_unlinked = 0, annotations_created = 0, server_time = at("2026-12-26 12") }
        for key, value in pairs(c.answer or {}) do answer[key] = value end
        return answer
    end)
    read_page(c.md5 or "book-1", 10, "2026-12-26 10")
    local sync_now, _, settings = d.start()
    setmetatable({ _settings = settings, _sync = sync_now }, { __index = Plugin }):_doSyncAll()
    assert(shown == c.want, "FAIL: " .. c.name .. ": want " .. c.want .. ", got " .. tostring(shown))
    print("PASS: " .. c.name)
end
os.execute("rm -rf '" .. tmp .. "'")

print("\nAll sync tests passed!")
