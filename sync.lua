local SQ3 = require("lua-ljsqlite3/init")
local DataStorage = require("datastorage")
local logger = require("logger")
local NetworkMgr = require("ui/network/manager")

local Sync = {}

function Sync:new(settings, api, queue, sidecar_reader)
    local o = {}
    setmetatable(o, { __index = self })
    o.settings = settings
    o.api = api
    o.queue = queue
    o.sidecar_reader = sidecar_reader
    return o
end

function Sync:_getDbPath()
    return DataStorage:getSettingsDir() .. "/statistics.sqlite3"
end

function Sync:_getDeviceInfo()
    local Device = require("device")
    local device_name = Device.model or "unknown"
    if device_name == "unknown" or device_name == "" then
        device_name = (Device:info() or "unknown"):match("^([^\n]+)") or "unknown"
    end
    local device_id = self.settings:get("device_id")
    if not device_id or device_id == "" then
        device_id = ("%s-%08x"):format(device_name:gsub("%s+", ""), math.random(0, 0xFFFFFFFF))
        self.settings:set("device_id", device_id)
        self.settings:flush()
    end
    return device_name, device_id
end

--- The pages read after a time that weren't sent yet, or every page from 0. With an md5, that book's only.
function Sync:_queryNewPageStats(since_timestamp, md5)
    local db_path = self:_getDbPath()

    local ok_open, conn = pcall(SQ3.open, db_path, "rw")
    if not ok_open or not conn then
        logger.warn("BookStreak: Cannot open statistics.sqlite3")
        return nil
    end

    local ok_query, rows = pcall(function()
        local results = {}
        local stmt = conn:prepare([[
            SELECT psd.id_book, psd.page, psd.start_time, psd.duration, psd.total_pages,
                   b.title, b.authors, b.pages, b.series, b.md5,
                   b.notes, b.highlights, b.language
            FROM page_stat_data psd
            JOIN book b ON b.id = psd.id_book
            WHERE psd.start_time > ?]] .. (md5 and " AND b.md5 = ?" or "") .. [[ ORDER BY psd.id_book, psd.start_time
        ]])
        if md5 then stmt:bind(since_timestamp, md5) else stmt:bind(since_timestamp) end
        for row in stmt:rows() do
            local page_stat = {
                id_book = tonumber(row[1]),
                page = tonumber(row[2]),
                start_time = tonumber(row[3]),
                duration = tonumber(row[4]),
                total_pages = tonumber(row[5]),
                title = tostring(row[6] or ""),
                authors = tostring(row[7] or ""),
                pages = tonumber(row[8]),
                series = row[9] and tostring(row[9]) or nil,
                md5 = row[10] and tostring(row[10]) or nil,
                notes = tonumber(row[11]) or 0,
                highlights = tonumber(row[12]) or 0,
                language = row[13] and tostring(row[13]) or nil,
            }
            if since_timestamp == 0 or not self.settings:isPageSent(page_stat) then
                table.insert(results, page_stat)
            end
        end
        return results
    end)

    conn:close()

    if not ok_query then
        logger.warn("BookStreak: Query failed:", rows)
        return nil
    end

    return rows
end

--- The rows by book, the books in order, and the titles KOReader has no file ID for.
function Sync:_groupByBook(rows)
    local books = {}
    local book_order = {}
    local without_id = {}

    for _, row in ipairs(rows) do
        local md5 = row.md5
        if not md5 or md5 == "" then
            without_id[row.title or "Unknown"] = true
            goto continue
        end

        if not books[md5] then
            books[md5] = {
                md5 = md5,
                title = row.title or "Unknown",
                authors = row.authors or "Unknown",
                pages = row.pages,
                series = row.series,
                page_stats = {},
                notes = row.notes or 0,
                highlights = row.highlights or 0,
                language = row.language,
            }
            table.insert(book_order, md5)
        end

        if (not books[md5].pages or books[md5].pages == 0)
            and row.total_pages and row.total_pages > 0 then
            books[md5].pages = row.total_pages
        end

        -- A page is numbered by the layout it was read in, so it is rescaled to the
        -- book's current page count. It stays fractional: rounding would merge
        -- screens, and the server counts distinct pages.
        local page = row.page
        local pages = books[md5].pages
        if page and pages and pages > 0 and row.total_pages and row.total_pages > 0
            and row.total_pages ~= pages then
            page = math.min(pages, page * pages / row.total_pages)
        end

        table.insert(books[md5].page_stats, {
            page = page,
            start_time = row.start_time,
            duration = row.duration,
        })
        ::continue::
    end

    return books, book_order, without_id
end

function Sync:_groupByDate(page_stats)
    local dates = {}
    local date_order = {}

    for _, ps in ipairs(page_stats) do
        local date_str = os.date("%Y-%m-%d", tonumber(ps.start_time))
        if not dates[date_str] then
            dates[date_str] = {}
            table.insert(date_order, date_str)
        end
        table.insert(dates[date_str], {
            page = ps.page,
            start_time = ps.start_time,
            duration = ps.duration,
        })
    end

    local sessions = {}
    for _, date_str in ipairs(date_order) do
        table.insert(sessions, {
            date = date_str,
            pages = dates[date_str],
        })
    end

    return sessions
end

function Sync:_buildHistoryMap()
    local DocSettings = require("docsettings")
    local lfs = require("libs/libkoreader-lfs")
    local map = {}

    -- Source 1: history.lua (primary — covers actively read books)
    local history_path = DataStorage:getDataDir() .. "/history.lua"
    local ok_load, history = pcall(dofile, history_path)
    if ok_load and type(history) == "table" then
        for _, entry in ipairs(history) do
            local file_path = entry.file
            if file_path then
                local ok, doc_sidecar = pcall(DocSettings.open, DocSettings, file_path)
                if ok and doc_sidecar then
                    local doc_md5 = doc_sidecar:readSetting("partial_md5_checksum")
                    if doc_md5 then
                        map[doc_md5] = file_path
                    end
                end
            end
        end
    end
    local history_count = 0
    for _ in pairs(map) do history_count = history_count + 1 end

    -- Source 2: legacy history directory (catches books removed from history.lua)
    local history_dir = DataStorage:getHistoryDir()
    if history_dir and lfs.attributes(history_dir, "mode") == "directory" then
        for f in lfs.dir(history_dir) do
            if f:sub(-4) == ".lua" and f:sub(-8) ~= ".old.lua" then
                local file_path = DocSettings:getFileFromHistory(f)
                if file_path and lfs.attributes(file_path, "mode") == "file" then
                    local ok, doc_sidecar = pcall(DocSettings.open, DocSettings, file_path)
                    if ok and doc_sidecar then
                        local doc_md5 = doc_sidecar:readSetting("partial_md5_checksum")
                        if doc_md5 and not map[doc_md5] then
                            map[doc_md5] = file_path
                        end
                    end
                end
            end
        end
    end

    -- Source 3: hash-based sdr storage (catches books with no history entry)
    local ok_hash, hash_dir = pcall(function() return DataStorage:getDocSettingsHashDir() end)
    if ok_hash and hash_dir and lfs.attributes(hash_dir, "mode") == "directory" then
        for subdir in lfs.dir(hash_dir) do
            if subdir ~= "." and subdir ~= ".." then
                local subdir_path = hash_dir .. "/" .. subdir
                if lfs.attributes(subdir_path, "mode") == "directory" then
                    for sdr_entry in lfs.dir(subdir_path) do
                        if sdr_entry:sub(-4) == ".sdr" then
                            local md5_hash = sdr_entry:sub(1, -5)
                            if not map[md5_hash] then
                                local sdr_path = subdir_path .. "/" .. sdr_entry
                                -- Read metadata files inside sdr to find doc_path
                                for meta_file in lfs.dir(sdr_path) do
                                    if meta_file:match("^metadata%.") and meta_file:sub(-4) == ".lua"
                                        and not meta_file:match("%.old$") then
                                        local meta_path = sdr_path .. "/" .. meta_file
                                        local ok_meta, meta = pcall(dofile, meta_path)
                                        if ok_meta and type(meta) == "table" and meta.doc_path then
                                            if lfs.attributes(meta.doc_path, "mode") == "file" then
                                                map[md5_hash] = meta.doc_path
                                            end
                                        end
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local total_count = 0
    for _ in pairs(map) do total_count = total_count + 1 end
    logger.info("BookStreak: _buildHistoryMap — entries: history=" .. history_count
        .. " total=" .. total_count)
    return map
end

function Sync:_buildPayload(books, book_order, since_timestamp, md5_to_path)
    local device_name, device_id = self:_getDeviceInfo()
    local sync_annotations = self.settings:get("sync_annotations")
    md5_to_path = md5_to_path or self:_buildHistoryMap()

    logger.info("BookStreak: _buildPayload — sync_annotations =", sync_annotations and true or false)

    local book_entries = {}
    local total_annotations_sent = 0
    local annotations_skipped_books = {}

    for _, md5 in ipairs(book_order) do
        local b = books[md5]
        local sessions = self:_groupByDate(b.page_stats)
        local file_path = md5_to_path[md5]

        logger.info("BookStreak: _buildPayload — md5 =", md5, "file_path =", file_path or "nil")

        local annotations, annotations_until = {}, nil
        if sync_annotations and file_path then
            local after = since_timestamp > 0 and self.settings:getAnnotationsSentUntil(md5) or nil
            annotations, annotations_until = self.sidecar_reader:getAnnotations(file_path, after)
            logger.info("BookStreak: _buildPayload — annotations returned:", #annotations, "for", md5)
        elseif sync_annotations and not file_path then
            local known_count = (b.highlights or 0) + (b.notes or 0)
            if known_count > 0 then
                logger.warn("BookStreak: _buildPayload — cannot sync annotations for",
                    b.title, "— file not in reading history.",
                    "Known highlights:", b.highlights, "notes:", b.notes)
                table.insert(annotations_skipped_books, b.title)
            end
        end

        total_annotations_sent = total_annotations_sent + #annotations

        local isbn = self:_getIsbnForBook(md5, file_path)

        table.insert(book_entries, {
            md5 = b.md5,
            title = b.title,
            authors = b.authors,
            pages = b.pages,
            pages_rescaled = true,
            series = b.series,
            language = b.language,
            isbn = isbn,
            sessions = sessions,
            annotations = annotations,
            annotations_until = annotations_until,
        })
    end

    return {
        device = device_name,
        device_id = device_id,
        books = book_entries,
        last_sync_time = since_timestamp,
        annotations_sent = total_annotations_sent,
        annotations_skipped_books = annotations_skipped_books,
    }
end

function Sync:_extractIsbnFromProps(doc_props)
    if type(doc_props) ~= "table" then return nil end

    -- KOReader stores identifiers as a table: {isbn = "978...", uuid = "..."}
    if doc_props.identifiers and type(doc_props.identifiers) == "table" then
        local isbn_val = doc_props.identifiers.isbn or doc_props.identifiers.ISBN
        if isbn_val and tostring(isbn_val) ~= "" then
            return tostring(isbn_val):gsub("-", "")
        end
    end

    -- CREngine returns identifiers as a newline-separated string
    -- e.g. "isbn:9781250875068\namazon:B09QT1HQKP\ngoodreads:60452368"
    if doc_props.identifiers and type(doc_props.identifiers) == "string" then
        local isbn = doc_props.identifiers:lower():match("isbn:(%d[%dxx-]+)")
        if isbn then return isbn:gsub("-", "") end
    end

    -- Fall back to direct isbn field
    if doc_props.isbn and doc_props.isbn ~= "" then
        return tostring(doc_props.isbn):gsub("-", "")
    end

    return nil
end

function Sync:_getIsbnForBook(md5, file_path)
    if not file_path then return nil end

    local DocSettings = require("docsettings")
    local ok, doc_sidecar = pcall(DocSettings.open, DocSettings, file_path)
    if not ok or not doc_sidecar then return nil end

    local doc_props = doc_sidecar:readSetting("doc_props")
    return self:_extractIsbnFromProps(doc_props)
end

function Sync:syncAll(full, on_progress)
    if not self.settings:isConfigured() then
        return { ok = false, error = "Not configured" }
    end

    local since = full and 0 or self.settings:getPagesSentUntil()
    logger.info("BookStreak: syncAll since_timestamp =", since, "full =", full or false)

    local rows = self:_queryNewPageStats(since)

    if not rows then
        logger.warn("BookStreak: syncAll — query returned nil (DB error)")
        return { ok = false, error = "Failed to read statistics database" }
    end

    logger.info("BookStreak: syncAll — found", #rows, "new page stat rows")

    if #rows == 0 then
        if NetworkMgr:isOnline() then
            self.queue:flush()
        end
        return { ok = true, books_synced = 0, sessions_created = 0, annotations_created = 0 }
    end

    local books, book_order, without_id = self:_groupByBook(rows)
    local total_books = #book_order

    logger.info("BookStreak: syncAll —", total_books, "books to sync")

    local md5_to_path = self:_buildHistoryMap()

    local function chunk_from(offset)
        local chunk_order = {}
        for i = offset, math.min(offset + self.queue.MAX_BOOKS - 1, total_books) do
            table.insert(chunk_order, book_order[i])
        end
        return self:_buildPayload(books, chunk_order, since, md5_to_path)
    end

    if not NetworkMgr:isOnline() then
        for offset = 1, total_books, self.queue.MAX_BOOKS do self.queue:enqueue(chunk_from(offset)) end
        return { ok = true, queued = true, books_synced = 0, sessions_created = 0, annotations_created = 0 }
    end

    local total_synced = 0
    local total_unlinked = 0
    local total_skipped_removed = 0
    local total_sessions = 0
    local total_annotations = 0
    local total_annotations_sent = 0
    local total_errored = 0
    local all_errored_books = {}
    local all_skipped_books = {}
    local left_out = {}
    for title in pairs(without_id) do table.insert(left_out, { title = title, reason = "it has no file ID" }) end
    local last_server_time = nil
    local failure = nil
    local no_answer = false
    local unsent = {}

    for offset = 1, total_books, self.queue.MAX_BOOKS do
        local payload = chunk_from(offset)
        total_annotations_sent = total_annotations_sent + (payload.annotations_sent or 0)
        for _, title in ipairs(payload.annotations_skipped_books or {}) do
            table.insert(all_skipped_books, title)
        end

        logger.info("BookStreak: syncAll — sending chunk",
            offset, "-", offset + #payload.books - 1, "of", total_books)

        if on_progress then
            on_progress(offset - 1, total_books)
        end

        -- Wi-Fi lost or the server silent: the rest is queued without waiting for each push to time out.
        local pushes = not no_answer and NetworkMgr:isOnline() and self.queue:send(payload, full and 120 or 30)
            or { { books = payload.books, rest = payload, no_answer = true } }

        for _, push in ipairs(pushes) do
            local result = push.result
            if push.rest then table.insert(unsent, push.rest) end
            no_answer = no_answer or push.no_answer
            for _, book in ipairs(result and result.left_out or {}) do table.insert(left_out, book) end

            if not result then
                logger.warn("BookStreak: syncAll — HTTP request failed (no response)")
                failure = failure or "Could not reach server. Check your internet connection."
            elseif result.status ~= "ok" then
                local details = table.concat(result.error_details or {}, "; ")
                logger.warn("BookStreak: syncAll — server returned status:", result.status or "nil", details)
                failure = failure or (details ~= "" and details or "Server error")
            else
                last_server_time = result.server_time or os.time()
                self.settings:recordAnnotationsSent(push.books, result.books_failed, last_server_time)

                total_synced = total_synced + (result.books_synced or 0)
                total_unlinked = total_unlinked + (result.books_unlinked or 0)
                total_skipped_removed = total_skipped_removed + (result.books_skipped_removed or 0)
                total_sessions = total_sessions + (result.sessions_created or 0)
                total_annotations = total_annotations + (result.annotations_created or 0)

                if result.books_errored and result.books_errored > 0 then
                    total_errored = total_errored + result.books_errored
                    logger.warn("BookStreak: syncAll —", result.books_errored, "books errored in this chunk")
                    for _, detail in ipairs(result.error_details or {}) do
                        logger.warn("BookStreak: error_detail:", detail)
                        local book_name = detail:match("^(.-):")
                        if book_name and book_name ~= "" then
                            table.insert(all_errored_books, book_name)
                        end
                    end
                end
            end
        end
    end

    -- Before this sync's own leftovers are queued, so they wait for a later flush.
    if last_server_time and not no_answer then self.queue:flush() end
    local all_saved = true
    for _, payload in ipairs(unsent) do all_saved = self.queue:enqueue(payload) and all_saved end
    if not all_saved then failure = "Could not save what is left to send. Check the free space on your device." end
    -- With nothing stored, or leftovers not saved, the next sync sends it all again.
    if last_server_time and all_saved then
        self.settings:recordSync(last_server_time, rows, {}, total_synced, total_sessions)
    end

    logger.info("BookStreak: syncAll — complete: books_synced =",
        total_synced, "sessions_created =", total_sessions,
        "annotations_created =", total_annotations,
        "annotations_sent =", total_annotations_sent)

    return {
        ok = failure == nil,
        queued = failure ~= nil,
        error = failure,
        books_synced = total_synced,
        books_unlinked = total_unlinked,
        books_skipped_removed = total_skipped_removed,
        sessions_created = total_sessions,
        annotations_created = total_annotations,
        annotations_sent = total_annotations_sent,
        annotations_skipped_books = all_skipped_books,
        books_errored = total_errored,
        errored_books = all_errored_books,
        left_out = left_out,
    }
end

function Sync:syncBook(book_path)
    if not self.settings:isConfigured() then return { ok = false } end

    local since = self.settings:getPagesSentUntil()
    logger.info("BookStreak: syncBook path =", book_path, "since =", since)

    local DocSettings = require("docsettings")
    local ok_open, doc_settings = pcall(DocSettings.open, DocSettings, book_path)
    if not ok_open or not doc_settings then
        logger.warn("BookStreak: syncBook — failed to open DocSettings for", book_path)
        return { ok = false }
    end

    local md5 = doc_settings:readSetting("partial_md5_checksum")
    if not md5 then
        logger.warn("BookStreak: syncBook — no partial_md5_checksum for", book_path)
        return { ok = false }
    end
    logger.info("BookStreak: syncBook md5 =", md5)

    local only_annotations = false
    local function book_rows_since(timestamp)
        local rows = self:_queryNewPageStats(timestamp, only_annotations and md5 or nil)
        if not rows then return nil end
        local book_rows, other_rows = {}, {}
        for _, row in ipairs(rows) do
            if row.md5 == md5 then
                table.insert(book_rows, row)
            elseif row.md5 and row.md5 ~= "" then
                table.insert(other_rows, row)
            end
        end
        return book_rows, other_rows
    end

    local book_rows, other_rows = book_rows_since(since)
    if book_rows and #book_rows == 0 and self.settings:get("sync_annotations")
        and #self.sidecar_reader:getAnnotations(book_path, self.settings:getAnnotationsSentUntil(md5)) > 0 then
        -- Only a highlight or note is new: older rows give the book's title and pages, not reading to send.
        only_annotations = true
        book_rows = book_rows_since(0)
    end
    if not book_rows then
        logger.warn("BookStreak: syncBook — query returned nil")
        return { ok = false }
    end

    logger.info("BookStreak: syncBook — rows matching md5:", #book_rows)

    if #book_rows == 0 then
        logger.info("BookStreak: syncBook — no new data for this book")
        return { ok = true, books_synced = 0 }
    end

    local books, book_order = self:_groupByBook(book_rows)
    if only_annotations then books[md5].page_stats = {} end
    local md5_to_path = { [md5] = book_path }
    local payload = self:_buildPayload(books, book_order, since, md5_to_path)

    for _, b in ipairs(payload.books) do
        local session_count = 0
        local page_count = 0
        local sessions = type(b.sessions) == "table" and b.sessions or {}
        for _, s in ipairs(sessions) do
            session_count = session_count + 1
            local pages = type(s.pages) == "table" and s.pages or {}
            page_count = page_count + #pages
        end
        local ann_count = type(b.annotations) == "table" and #b.annotations or 0
        logger.info("BookStreak: syncBook payload — book:", b.title,
            "sessions:", session_count, "page_entries:", page_count,
            "annotations:", ann_count)
    end

    if not NetworkMgr:isOnline() then
        self.queue:enqueue(payload)
        return { ok = true, queued = true }
    end

    local annotations_sent = payload.annotations_sent or 0
    local push = self.queue:send(payload)[1]
    local result = push.result
    -- Every sync that records what it sent also tries the queue, so older batches use up their tries.
    if result and result.status == "ok" then self.queue:flush() end
    if push.rest then self.queue:enqueue(push.rest) end
    if result and result.status == "ok" then
        logger.info("BookStreak: syncBook — server: books_synced =",
            result.books_synced, "sessions_created =", result.sessions_created,
            "annotations_created =", result.annotations_created,
            "annotations_sent =", annotations_sent)
        local server_time = result.server_time or os.time()
        self.settings:recordAnnotationsSent(payload.books, result.books_failed, server_time)
        self.settings:recordSync(
            server_time,
            only_annotations and {} or book_rows,
            other_rows,
            result.books_synced or 0,
            result.sessions_created or 0
        )
        return {
            ok = true,
            books_synced = result.books_synced or 0,
            annotations_created = result.annotations_created or 0,
            annotations_sent = annotations_sent,
            annotations_skipped_books = payload.annotations_skipped_books or {},
        }
    else
        logger.warn("BookStreak: syncBook — post failed")
        return { ok = false, queued = true }
    end
end

return Sync
