-- Aleph modification, 2026-11-28: Audiobookshelf listening time in the stats.
--[[--
Settings > Profile > Audiobookshelf listening: the time listened to
audiobooks in Audiobookshelf counts in the time stats as if it were read
(Today, This week, the streak, the Reading calendar, Daily goal, Reading
rhythm, Hours read, Time read...). Pages stay the pages turned on this
device: listening has none.

Asked the way the weather is (aleph_weather.lua):
  * It never turns Wi-Fi on. It asks only when Home is drawn with Wi-Fi
    already connected, at most every half hour (after a failure, not again
    for 15 minutes), or on Update now.
  * The asking is done in a background process (aleph_job.lua), so Home
    never waits for the network. What is kept is the seconds listened each
    day, in settings/aleph_listening.lua, so it is there after a restart.

One request, GET <address>/api/me/listening-stats, with the user's own API
key (Audiobookshelf: Settings > API Keys). Only its "days" (seconds listened
each day, by the server's calendar) is kept.

A day with less than a minute of listening is left out: BookBridge's reading
checkpoints log a second of listening for each reading sync, which would
make a day read on another device count as a day of listening.

aleph_stats_reader.lua adds these days to its time answers (Listening.addDaily,
.addTotal, .addMonths), so every widget that counts time counts listening
without knowing of it.

Settings: aleph.abs_listening (true: on), aleph.abs_url, aleph.abs_key.
]]

local UIManager = require("ui/uimanager")

local Listening = {}

Listening.MAX_AGE = 1800    -- an answer older than this is asked again
Listening.RETRY = 900       -- after a failure, not before this
Listening.TIMEOUT = 60      -- the background ask is stopped after this
Listening.MIN_DAY = 60      -- a day with less listening than this is left out

local cache            -- the last answer (read from its file once; false: none)
local busy = false     -- a background ask is running
local last_try = 0
local last_error, last_code = nil, nil   -- the last ask's failure, if it failed
local merged = {}      -- addDaily's answers, by `since`

-- ------------------------------------------------------------ settings
function Listening.config()
    local s
    pcall(function() s = require("aleph_prefs").get() end)
    s = type(s) == "table" and s or {}
    return {
        on = s.abs_listening == true,
        url = type(s.abs_url) == "string" and s.abs_url or "",
        key = type(s.abs_key) == "string" and s.abs_key or "",
    }
end

local function ready(c)
    return c.on and c.url ~= "" and c.key ~= ""
end

-- An address as typed, as asked: https:// when no scheme is given, without
-- a slash or /api at the end.
function Listening.normalizeURL(url)
    url = tostring(url or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return "" end
    if not url:match("^%a[%w+.-]*://") then url = "https://" .. url end
    url = url:gsub("/+$", "")
    url = url:gsub("/api$", "")
    return url
end

local function cacheFile()
    return require("datastorage"):getSettingsDir() .. "/aleph_listening.lua"
end

local function readCache()
    if cache == nil then
        local ok, data = pcall(function() return require("aleph_file").read(cacheFile()) end)
        cache = ok and type(data) == "table" and type(data.days) == "table" and data or false
    end
    return cache or nil
end

-- The answer for the server set now (one from another address is not used).
local function currentAnswer(c)
    local a = readCache()
    if not a or a.url ~= c.url or c.url == "" then return nil end
    return a
end

-- What changes when the listening changes: the days and their seconds.
local function daysSig(days)
    local n, sum, last = 0, 0, ""
    for day, s in pairs(days) do
        n, sum = n + 1, sum + s
        if day > last then last = day end
    end
    return n .. ":" .. sum .. ":" .. last
end

-- ------------------------------------------------------------ asking
-- The part of Audiobookshelf's answer that is kept, or nil.
function Listening.parse(body, url, now)
    local ok, data = pcall(function() return require("json").decode(body) end)
    if not ok or type(data) ~= "table" or type(data.days) ~= "table" then return nil end
    local days = {}
    for day, secs in pairs(data.days) do
        local n = tonumber(secs)
        if type(day) == "string" and day:match("^%d%d%d%d%-%d%d%-%d%d$") and n and n > 0 then
            days[day] = math.floor(n + 0.5)
        end
    end
    return { url = url, at = now or os.time(), days = days, sig = daysSig(days) }
end

-- In the background process: one GET, its body and status.
local function get(url, key)
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local body = {}
    socketutil:set_timeout(15, 45)
    local ok, code = pcall(function()
        local http = url:match("^https:") and require("ssl.https") or require("socket.http")
        local _r, status = http.request{
            url = url, method = "GET", sink = ltn12.sink.table(body),
            headers = {
                ["Authorization"] = "Bearer " .. key,
                ["Accept"] = "application/json",
                ["User-Agent"] = "Aleph-KOReader (e-reader home screen; listening time)",
            },
        }
        return status
    end)
    socketutil:reset_timeout()
    if not ok then return nil, nil end
    return table.concat(body), tonumber(code)
end

-- Why an ask failed, from its status: "auth" (key refused), "http" (another
-- status), "answer" (not Audiobookshelf's answer) or "network".
function Listening.failure(code)
    if code == 401 or code == 403 then return "auth" end
    if code == 200 then return "answer" end
    if code then return "http" end
    return "network"
end

local function online()
    local ok, on = pcall(function() return require("ui/network/manager"):isConnected() end)
    return ok and on and true or false
end
Listening.online = online

-- Home's numbers again, when Home is what is shown.
local function refreshHome(host)
    if host and not host.closed and host.mode == "home" and host.refreshData then
        pcall(host.refreshData, host)
    end
end

-- Asks Audiobookshelf in the background. Home (`host`) is drawn again when
-- the listening changed; done(ok) is called when the ask is over. False when
-- nothing was started.
function Listening.fetch(host, force, done)
    local c = Listening.config()
    if busy or not ready(c) then return false end
    if not force and os.time() - last_try < Listening.RETRY then return false end
    if not online() then return false end
    local Job = require("aleph_job")
    if not Job.available() then return false end
    local File = require("aleph_file")
    local out = cacheFile() .. ".new"
    os.remove(out)
    local url, key, base = c.url .. "/api/me/listening-stats", c.key, c.url
    -- Counted as a try even when it does not start (memory low): not again
    -- at every draw of Home.
    last_try = os.time()
    local pid = Job.start(function()
        local body, code = get(url, key)
        local answer = body and code == 200 and Listening.parse(body, base, os.time()) or nil
        File.write(out, answer or { error = Listening.failure(code), code = code })
    end, { optional = true, name = "listening" })
    if not pid then return false end
    busy = true
    Job.watch(pid, { every = 0.5, timeout = Listening.TIMEOUT, on_done = function()
        busy = false
        local got = File.read(out)
        os.remove(out)
        local changed = false
        if type(got) == "table" and type(got.days) == "table" then
            local old = readCache()
            changed = not old or old.url ~= got.url or old.sig ~= got.sig
            cache, last_error, last_code = got, nil, nil
            merged = {}
            pcall(File.write, cacheFile(), got)
        else
            last_error = type(got) == "table" and got.error or "network"
            last_code = type(got) == "table" and got.code or nil
        end
        if changed then refreshHome(host) end
        if done then pcall(done, last_error == nil) end
    end })
    return true
end

-- Called as Home is drawn: an ask started, after the draw, when the answer
-- is old.
function Listening.maybeFetch(host)
    local c = Listening.config()
    if busy or not ready(c) then return end
    local a = currentAnswer(c)
    local now = os.time()
    if a and now - (tonumber(a.at) or 0) < Listening.MAX_AGE then return end
    if now - last_try < Listening.RETRY then return end
    UIManager:nextTick(function() Listening.fetch(host) end)
end

-- The address, the key or the switch changed: ask again at once.
function Listening.changed()
    last_try, last_error, last_code = 0, nil, nil
    merged = {}
end

-- --------------------------------------------------------- the numbers
-- Seconds listened each day, the days with a minute or more only; nil when
-- listening is off or nothing was fetched from this address yet.
local function days()
    local c = Listening.config()
    if not c.on then return nil end
    local a = currentAnswer(c)
    return a and a.days or nil, a
end

local function dateOf(t) return os.date("%Y-%m-%d", t) end

-- `daily` (seconds read each day, as StatsReader.getDailySeconds) with the
-- listening since `since` added. The same table again while neither changed.
function Listening.addDaily(daily, since)
    local d, a = days()
    if not d then return daily end
    since = tonumber(since) or 0
    local m = merged[since]
    if m and m.src == daily and m.sig == a.sig then return m.out end
    local out = {}
    for day, s in pairs(daily or {}) do out[day] = s end
    local from = since > 0 and dateOf(since) or ""
    for day, s in pairs(d) do
        if s >= Listening.MIN_DAY and day >= from then out[day] = (out[day] or 0) + s end
    end
    local count = 0
    for _k in pairs(merged) do count = count + 1 end
    if count >= 4 then merged = {} end
    merged[since] = { src = daily, sig = a.sig, out = out }
    return out
end

-- `t` (StatsReader.getTotalTime) with the listening added: in all, since
-- `year_start`, and since when.
function Listening.addTotal(t, year_start)
    local d = days()
    if not d then return t end
    local from = dateOf(year_start or 0)
    local secs, year_secs, first = 0, 0, nil
    for day, s in pairs(d) do
        if s >= Listening.MIN_DAY then
            secs = secs + s
            if day >= from then year_secs = year_secs + s end
            if not first or day < first then first = day end
        end
    end
    if secs == 0 then return t end
    local out = { seconds = 0, year_seconds = 0, books = 0 }
    for k, v in pairs(t or {}) do out[k] = v end
    out.seconds = out.seconds + secs
    out.year_seconds = out.year_seconds + year_secs
    out.listened_seconds = secs
    local y, mo, dd = first:match("^(%d+)-(%d+)-(%d+)$")
    local first_t = os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(dd), hour = 12 }
    if not out.first or first_t < out.first then out.first = first_t end
    return out
end

-- `s` (StatsReader.getMonthStats) with the listening of each month from
-- `year_start` to `year_end` added to its seconds; its pages as they were.
function Listening.addMonths(s, year_start, year_end)
    local d = days()
    if not d then return s end
    local from, to = dateOf(year_start), dateOf(year_end)
    local out = { seconds = {}, pages = {} }
    for m = 1, 12 do
        out.seconds[m] = s and s.seconds and s.seconds[m] or 0
        out.pages[m] = s and s.pages and s.pages[m] or 0
    end
    for day, secs in pairs(d) do
        if secs >= Listening.MIN_DAY and day >= from and day < to then
            local m = tonumber(day:sub(6, 7))
            if m and out.seconds[m] then out.seconds[m] = out.seconds[m] + secs end
        end
    end
    return out
end

-- ------------------------------------------------------ for Settings
-- When it was last fetched, the seconds counted in all, and why the last ask
-- failed, if it did.
function Listening.status()
    local c = Listening.config()
    local a = currentAnswer(c)
    local total = 0
    if a then
        for _d, s in pairs(a.days) do if s >= Listening.MIN_DAY then total = total + s end end
    end
    return { at = a and a.at or nil, seconds = total, error = last_error, code = last_code, busy = busy }
end

-- What changes the numbers, for Home's layout memory.
function Listening.stamp()
    local c = Listening.config()
    if not c.on then return "-" end
    local a = currentAnswer(c)
    return a and a.sig or "0"
end

-- For tests.
function Listening._reset() cache, busy, last_try, last_error, last_code, merged = nil, false, 0, nil, nil, {} end
function Listening._setCache(a) cache = a; merged = {} end

return Listening
