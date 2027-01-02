local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local DEFAULT_SERVER = "https://awttxrscondikadvmgua.supabase.co/functions/v1/koreader-sync"

local Settings = {}

function Settings.normalizeSyncUrl(url)
    if not url or url == "" then return DEFAULT_SERVER end
    url = url:gsub("/$", "")
    if url:match("/functions/v1/kosync$") then
        return url:gsub("/kosync$", "/koreader-sync")
    end
    if not url:match("/koreader%-sync$") then
        return url .. "/koreader-sync"
    end
    return url
end

function Settings:new()
    local o = {}
    setmetatable(o, { __index = self })
    o._settings = LuaSettings:open(
        DataStorage:getSettingsDir() .. "/bookstreak.lua"
    )
    return o
end

function Settings:get(key)
    local defaults = {
        server_url = DEFAULT_SERVER,
        sync_on_close = true,
        sync_annotations = true,
        last_sync_time = 0,
        last_sync_books = 0,
        last_sync_sessions = 0,
        last_sync_failed_time = 0,
        last_sync_error = "",
        last_update_check = 0,
        skipped_version = "",
    }
    local val = self._settings:readSetting(key)
    if val ~= nil then return val end
    return defaults[key]
end

function Settings:set(key, value)
    self._settings:saveSetting(key, value)
end

function Settings:flush()
    self._settings:flush()
end

function Settings:isConfigured()
    local u = self:get("username")
    local p = self:get("password")
    return u ~= nil and u ~= "" and p ~= nil and p ~= ""
end

function Settings:getServerUrl()
    return Settings.normalizeSyncUrl(self:get("server_url"))
end

function Settings:getUsername()
    return self:get("username") or ""
end

function Settings:getPassword()
    return self:get("password") or ""
end

function Settings:getLastSyncTime()
    return self:get("last_sync_time") or 0
end

--- Where the next sync starts: the newest page sent that isn't later than the server's time then.
-- KOReader writes a page once it is left, so counting from the time of the sync would lose
-- the page open then.
function Settings:getPagesSentUntil()
    return self:get("pages_sent_until") or self:getLastSyncTime()
end

-- What KOReader keeps unique about a page read. Its rowid won't do: a VACUUM renumbers it.
local function page_key(row)
    return tostring(row.md5) .. "/" .. row.page .. "/" .. row.start_time
end

--- Whether a page newer than the mark was sent: a fast clock stamps pages in the future.
function Settings:isPageSent(row)
    return (self:get("pages_sent_ahead") or {})[page_key(row)] ~= nil
end

--- The newest highlight or note of a book the server has, or nil to send them all.
function Settings:getAnnotationsSentUntil(md5)
    return (self:get("annotations_sent_until") or {})[md5]
end

--- The books of a push the server answered "ok", and the md5s it failed to store. A stamp
-- from a fast clock counts as the server's time, so later notes aren't taken for sent.
function Settings:recordAnnotationsSent(books, books_failed, server_time)
    local marks = self:get("annotations_sent_until") or {}
    local failed = {}
    for _, md5 in ipairs(books_failed or {}) do failed[md5] = true end
    for _, book in ipairs(books) do
        if book.annotations_until and not failed[book.md5] then
            marks[book.md5] = math.min(book.annotations_until, server_time)
        end
    end
    self:set("annotations_sent_until", marks)
    self:flush()
end

--- `sent_rows` are the pages stored or queued by this sync, `waiting_rows` the ones it left.
function Settings:recordSync(server_time, sent_rows, waiting_rows, books, sessions)
    local mark = math.min(self:getPagesSentUntil(), server_time)
    local clock_ahead = #sent_rows > 0
    local function pass(start_time)
        if start_time <= server_time then mark = math.max(mark, start_time) end
    end
    for _, row in ipairs(sent_rows) do
        pass(row.start_time)
        if row.start_time <= server_time then clock_ahead = false end
    end
    -- Once the clock is right again, a page sent with a fast stamp may lie past the page open now.
    if clock_ahead then
        for _, start_time in pairs(self:get("pages_sent_ahead") or {}) do pass(start_time) end
    end
    for _, row in ipairs(waiting_rows) do mark = math.min(mark, row.start_time - 1) end

    local ahead = {}
    for key, start_time in pairs(self:get("pages_sent_ahead") or {}) do
        if start_time > mark then ahead[key] = start_time end
    end
    for _, row in ipairs(sent_rows) do
        if row.start_time > mark then ahead[page_key(row)] = row.start_time end
    end
    self:set("pages_sent_until", mark)
    self:set("pages_sent_ahead", ahead)
    self:set("last_sync_time", server_time)
    self:set("last_sync_books", books)
    self:set("last_sync_sessions", sessions)
    self:set("last_sync_failed_time", 0)
    self:set("last_sync_error", "")
    self:flush()
end

function Settings:recordSyncFailure(error_msg)
    self:set("last_sync_failed_time", os.time())
    self:set("last_sync_error", error_msg or "unknown error")
    self:flush()
end

function Settings:getLastSyncFailedTime()
    return self:get("last_sync_failed_time") or 0
end

return Settings
