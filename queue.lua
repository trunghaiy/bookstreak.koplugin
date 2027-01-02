local DataStorage = require("datastorage")
local rapidjson = require("rapidjson")
local logger = require("logger")
local ffiUtil = require("ffi/util")

-- How often the server may fail to store a book before it is dropped. "Sync now" sends everything again.
local MAX_TRIES = 5

local Queue = {
    -- The most the server takes in one push.
    MAX_BOOKS = 50,
}

function Queue:new(api)
    local o = {}
    setmetatable(o, { __index = self })
    o.api = api
    o.queue_path = DataStorage:getSettingsDir() .. "/bookstreak_queue.json"
    return o
end

--- The queue, or its copy when the file is missing or damaged.
function Queue:_load()
    for _, path in ipairs({ self.queue_path, self.queue_path .. ".old" }) do
        local file = io.open(path, "r")
        if file then
            local content = file:read("*all")
            file:close()
            local ok, data = pcall(rapidjson.decode, content)
            if ok and type(data) == "table" then return data end
            logger.warn("BookStreak: Damaged queue file", path)
        end
    end
    return {}
end

--- Writes a file whole or leaves it as it was.
local function replace_file(path, content)
    local new_path = path .. ".new"
    local file, err = io.open(new_path, "w")
    local ok = file ~= nil
    if file then
        ok, err = file:write(content)
        if ok then ffiUtil.fsyncOpenedFile(file) end
        local closed, close_err = file:close()
        if ok and not closed then ok, err = false, close_err end
    end
    if ok then ok, err = os.rename(new_path, path) end
    if ok then return true end
    logger.warn("BookStreak: Failed to write queue file", path, err)
    os.remove(new_path)
    return false
end

--- Returns whether the queue is on disk.
function Queue:_save(items)
    local content = rapidjson.encode(items)
    local saved = replace_file(self.queue_path .. ".old", content) and replace_file(self.queue_path, content)
    -- Without this a power cut can still undo the renames.
    if ffiUtil.fsyncDirectory then ffiUtil.fsyncDirectory(self.queue_path) end
    return saved
end

--- The pages, highlights and notes a book sends. A page is known by its start time, because its
-- number changes with the layout; a highlight or note by its creation time, as on the server.
local function contents(book)
    local keys = {}
    for _, day in ipairs(book.sessions) do
        for _, ps in ipairs(day.pages) do keys[ps.start_time] = true end
    end
    for _, annotation in ipairs(book.annotations) do keys[annotation.created_at] = true end
    return keys
end

--- A queued copy of a book is replaced once the payload holds all of it. Returns whether
-- the queue was saved.
function Queue:enqueue(payload)
    local newer = {}
    for _, book in ipairs(payload.books) do newer[book.md5] = contents(book) end
    local function is_replaced(book)
        if not newer[book.md5] then return false end
        for key in pairs(contents(book)) do
            if not newer[book.md5][key] then return false end
        end
        return true
    end

    local items = {}
    for _, item in ipairs(self:_load()) do
        local kept = {}
        for _, book in ipairs(item.books) do
            if not is_replaced(book) then table.insert(kept, book) end
        end
        item.books = kept
        if #item.books > 0 then table.insert(items, item) end
    end
    table.insert(items, payload)
    local saved = self:_save(items)
    logger.info("BookStreak: Queued payload, queue size:", #items, "saved:", saved)
    return saved
end

--- What the server didn't store of a sent payload, or nil when nothing is left to send.
-- A push the server refuses for what it holds (400, 413) is a try. No answer or a wrong
-- password isn't: the same push can still arrive.
local function unstored(payload, result, code)
    if not result and code ~= 400 and code ~= 413 then return payload end
    if result and result.status == "ok" and not result.books_failed then return nil end

    local tries = (payload.tries or 0) + 1
    if tries >= MAX_TRIES then
        logger.warn("BookStreak: Dropped a payload the server failed to store", tries, "times")
        return nil
    end

    local rest = {}
    for key, value in pairs(payload) do rest[key] = value end
    rest.tries = tries
    if result and result.books_failed then
        local failed = {}
        for _, md5 in ipairs(result.books_failed) do failed[md5] = true end
        rest.books = {}
        for _, book in ipairs(payload.books) do
            if failed[book.md5] then table.insert(rest.books, book) end
        end
    end
    return rest
end

--- Sends a payload, in halves when it is too big for the server. Returns one entry per push:
-- `books`, the server's `result` (nil without one), `rest`, what to send again, and
-- `no_answer` when the server gave none, not even a refusal. Nothing is sent after that.
function Queue:send(payload, timeout)
    local count = #payload.books
    local result, code = nil, 413
    if count <= self.MAX_BOOKS then result, code = self.api:post(payload, timeout) end
    if code ~= 413 or count == 1 then
        return { {
            books = payload.books,
            result = result,
            rest = unstored(payload, result, code),
            no_answer = not result and (type(code) ~= "number" or code == 0),
        } }
    end

    local pushes = {}
    local half = math.floor(count / 2)
    for _, range in ipairs({ { 1, half }, { half + 1, count } }) do
        local part = {}
        for key, value in pairs(payload) do part[key] = value end
        part.books = {}
        for i = range[1], range[2] do table.insert(part.books, payload.books[i]) end
        local last = pushes[#pushes]
        local sent = last and last.no_answer and { { books = part.books, rest = part, no_answer = true } }
            or self:send(part, timeout)
        for _, push in ipairs(sent) do table.insert(pushes, push) end
    end
    return pushes
end

--- Sends what is queued, up to the first push the server doesn't answer.
function Queue:flush()
    local items = self:_load()
    if #items == 0 then return 0 end

    local remaining = {}
    local sent = 0
    local no_answer = false

    for _, payload in ipairs(items) do
        local pushes = no_answer and { { rest = payload, no_answer = true } } or self:send(payload)
        for _, push in ipairs(pushes) do
            no_answer = push.no_answer
            if push.result and push.result.status == "ok" then
                sent = sent + 1
            end
            if push.rest then table.insert(remaining, push.rest) end
        end
    end

    self:_save(remaining)
    if sent > 0 then
        logger.info("BookStreak: Flushed", sent, "queued payloads,", #remaining, "remaining")
    end
    return sent
end

function Queue:size()
    local items = self:_load()
    return #items
end

function Queue:clear()
    self:_save({})
end

return Queue
