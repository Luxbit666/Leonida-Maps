--!strict
-- Shared calculations: game clock, distances, formatting, learned travel speeds, recommendations.
-- Pure computation: no natives, no vise.
--
-- Units: durations are real seconds, distances are metres. Game minutes are only used for display.

local Calc = {}

-- m/s, used until the player's own pace has been learned.
local WALK_DEFAULT = 3.7

-- Real milliseconds per game minute for each hour of the day, from midnight. The clock runs faster at night.
-- Measured in the game.
local CLOCK_MS = {
    2002, 2078, 2604, 3323, 5012, 7110, 7602, 7017, 6719, 6050, 5894, 5347,
    5029, 5082, 5503, 5887, 6322, 6918, 7156, 7156, 6770, 4060, 2608, 2027,
}
local SLOT = 10
local SLOT_MS: { number } = {}
for i = 0, 1440 / SLOT - 1 do
    local h = ((i + 0.5) * SLOT - 30) / 60
    local a = math.floor(h)
    local x, y = CLOCK_MS[a % 24 + 1], CLOCK_MS[(a + 1) % 24 + 1]
    SLOT_MS[i + 1] = x + (y - x) * (h - a)
end
-- The speed of the game clock is measured too, to see how far it is from the table right now.
local RATE_SAMPLE = 5.0
local RATE_WINDOW = 30.0
local RATE_MIN_SPAN = 30.0
local RATE_JUMP = 60

-- A target that moves less than this is still the same one: the same waypoint can read about 1 m differently.
Calc.TARGET_MOVED = 5.0
Calc.SPOT_SEEN = 120.0
Calc.SHARE_NAMES = { bike = "Lombike", scooter = "scooter", personal = "bike", car = "car" } :: { [string]: string }

local host_log: (string) -> () = function(_) end

function Calc.fill(s: string, ...: any): string
    if select("#", ...) == 0 then
        return s
    end
    local args = { ... }
    return (string.gsub(s, "{(%d)}", function(i)
        return tostring(args[tonumber(i) :: number])
    end))
end
local text: (string, ...any) -> string = Calc.fill
local now_min = 0
local ms_per_min = 6000.0
local clock_k = 1.0
local rate_samples: { { number } } = {}
local rate_game_total = 0
local rate_last_g: number? = nil
local rate_last_real = 0.0
local rate_span = 0.0

function Calc.init(host: { [string]: any })
    if host.log ~= nil then
        host_log = host.log
    end
    if host.text ~= nil then
        text = host.text
    end
end

-- Wraps vise.native.call: after one error that native is never called again, calling it raises an error.
-- The main script wraps it once, so all modules share one list of failed natives.
function Calc.gate(call: (...any) -> ...any, log: (string) -> (), tag: string?): (string, string, ...any) -> ...any
    local dead: { [string]: boolean } = {}
    local prefix = if tag ~= nil then tag .. ": " else ""
    local function finish(name: string, ok: boolean, ...: any): ...any
        if ok then
            return ...
        end
        dead[name] = true
        local why = string.sub(tostring((...)), 1, 120)
        log(prefix .. "native failed, never called again: " .. name .. " " .. why)
        error(why, 0)
    end
    return function(name: string, sig: string, ...: any): ...any
        if dead[name] then
            error("native stopped after an earlier error: " .. name, 0)
        end
        return finish(name, pcall(call, name, sig, ...))
    end
end

local function no_error(ok: boolean, ...: any): (boolean, ...any)
    if ok then
        return true, ...
    end
    return false
end

-- The same, but returns (succeeded, values...) instead of raising an error.
function Calc.guard(call: (...any) -> ...any, log: (string) -> (), tag: string): (string, string, ...any) -> (boolean, ...any)
    local gated = Calc.gate(call, log, tag)
    return function(name: string, sig: string, ...: any): (boolean, ...any)
        return no_error(pcall(gated, name, sig, ...))
    end
end

local function table_ms(from: number, mins: number): number
    local t, stop, ms = from, from + mins, 0.0
    while t < stop do
        local slot = t // SLOT
        local e = math.min(stop, (slot + 1) * SLOT)
        ms += (e - t) * SLOT_MS[slot % #SLOT_MS + 1]
        t = e
    end
    return ms
end

local function table_min(from: number, ms: number): number
    local t, slot = from, from // SLOT
    for _ = 1, #SLOT_MS do
        local rate = SLOT_MS[slot % #SLOT_MS + 1]
        local whole = ((slot + 1) * SLOT - t) * rate
        if ms <= whole then
            return t - from + ms / rate
        end
        ms -= whole
        slot += 1
        t = slot * SLOT
    end
    return t - from + ms / SLOT_MS[slot % #SLOT_MS + 1]
end

function Calc.clock_update(now: number, h: number, m: number, sec: number)
    now_min = h * 60 + m
    local g = h * 3600 + m * 60 + sec
    local last = rate_last_g
    if last ~= nil then
        local d = (g - last) % 86400
        if d > RATE_JUMP or now - rate_last_real > 2.0 then
            if #rate_samples > 0 then
                host_log(string.format("game clock jumped %d game s in %.1f s: clock speed measured again",
                    d, now - rate_last_real))
            end
            rate_samples, clock_k = {}, 1
        else
            rate_game_total += d
        end
    end
    rate_last_g, rate_last_real = g, now

    local n = #rate_samples
    if n == 0 or now - rate_samples[n][1] >= RATE_SAMPLE then
        table.insert(rate_samples, { now, rate_game_total })
        while #rate_samples > 2 and now - rate_samples[2][1] >= RATE_WINDOW do
            table.remove(rate_samples, 1)
        end
    end
    local first = rate_samples[1]
    local span, dg = now - first[1], rate_game_total - first[2]
    if span >= RATE_MIN_SPAN and dg > 0 then
        ms_per_min = math.clamp(span * 1000 / (dg / 60), 1000, 12000)
        rate_span = span
        local mins = dg / 60
        clock_k = ms_per_min * mins / table_ms((g / 60 - mins) % 1440, mins)
    end
end

function Calc.now_min(): number
    return now_min
end

function Calc.ms_per_game_minute(): number
    return ms_per_min
end

function Calc.rate_span(): number
    return rate_span
end

-- Real seconds to game minutes, for durations. after = real seconds until this part starts.
-- The game clock runs faster at night, so it follows the table hour by hour.
function Calc.gmin(s: number, after: number?): number
    local ms = 1000 / clock_k
    if after ~= nil and after > 0 then
        return table_min(now_min, (after + s) * ms) - table_min(now_min, after * ms)
    end
    return table_min(now_min, s * ms)
end

-- Game clock time in s real seconds, as minute of the day (may exceed one day).
function Calc.arrive_min(s: number): number
    return now_min + Calc.gmin(s)
end

function Calc.walk_seconds(left: number, lift_s: number): number
    return left / Calc.walk_speed() + lift_s
end

function Calc.walk_minutes(left: number, lift_s: number, after: number?): number
    return Calc.gmin(Calc.walk_seconds(left, lift_s), after)
end

function Calc.cap(s: string): string
    local a, b = string.byte(s, 1, 2)
    if a == nil or a < 0x80 then
        return string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
    elseif (a == 0xC3 and b >= 0xA0 and b <= 0xBE) or (a == 0xD0 and b >= 0xB0) then
        return string.char(a, b - 32) .. string.sub(s, 3)
    elseif a == 0xD1 and b <= 0x8F then
        return string.char(0xD0, b + 32) .. string.sub(s, 3)
    end
    return s
end

function Calc.fmt_dist(m: number): string
    if m < 995 then
        return text("{1} m", math.max(10, math.round(m / 10) * 10))
    end
    local km = string.format("%.1f", m / 1000)
    return text("{1} km", km, (string.gsub(km, "%.", ",")))
end

function Calc.fmt_game_time(min: number): string
    local m = math.max(1, math.round(min))
    if m < 60 then
        return text("{1} min", m)
    elseif m < 24 * 60 then
        local h, r = m // 60, m % 60
        return if r == 0 then text("{1}h", h) else text("{1}h {2}m", h, r)
    end
    local d, h = m // (24 * 60), (m % (24 * 60)) // 60
    return if h == 0 then text("{1}d", d) else text("{1}d {2}h", d, h)
end

function Calc.fmt_clock(total: number): string
    local t = math.round(total)
    local day = t // (24 * 60)
    local h, m = (t // 60) % 24, t % 60
    local s = text(if h < 12 then "{1} AM" else "{1} PM", string.format("%d:%02d", if h % 12 == 0 then 12 else h % 12, m),
        string.format("%d:%02d", h, m))
    if day == 1 then
        s ..= text(" +1 day")
    elseif day > 1 then
        s ..= text(" +{1} days", day)
    end
    return s
end

function Calc.dist2(a: { number }, b: { number }): number
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2)
end

-- Projects a point on a segment: returns the squared distance and the position on it (0 to 1).
function Calc.project(px: number, py: number, ax: number, ay: number, bx: number, by: number): (number, number)
    local dx, dy = bx - ax, by - ay
    local l2 = dx * dx + dy * dy
    local t = if l2 > 0 then math.clamp(((px - ax) * dx + (py - ay) * dy) / l2, 0, 1) else 0
    local ex, ey = ax + dx * t - px, ay + dy * t - py
    return ex * ex + ey * ey, t
end

-- Progress along a line. Only looks near the last position, so that a line crossing itself does not
-- make it jump ahead. first = first point still there: the game removes the ones already passed.
export type LineTrack = { pts: { { number } }, rem: { number }, k: number, first: number, left: number, off: number }
local LINE_WINDOW = 20
function Calc.line_new(pts: { { number } }): LineTrack
    local rem = table.create(#pts, 0)
    for i = #pts - 1, 1, -1 do
        rem[i] = rem[i + 1] + Calc.dist2(pts[i], pts[i + 1])
    end
    return { pts = pts, rem = rem, k = 1, first = 1, left = rem[1], off = 0 }
end

function Calc.line_measure(l: LineTrack, px: number, py: number)
    local pts, rem = l.pts, l.rem
    local best, best_i, best_t = math.huge, l.k, 0.0
    for i = math.max(math.min(l.first, #pts - 1), l.k - 3), math.min(#pts - 1, math.max(l.k, l.first) + LINE_WINDOW) do
        local a, b = pts[i], pts[i + 1]
        local d, t = Calc.project(px, py, a[1], a[2], b[1], b[2])
        if d < best then
            best, best_i, best_t = d, i, t
        end
    end
    l.k, l.off = best_i, math.sqrt(best)
    l.left = rem[best_i + 1] + (rem[best_i] - rem[best_i + 1]) * (1 - best_t)
end

-- Removes short spurs: points where the line goes out and straight back.
function Calc.drop_spurs(pts: { { number } }, max: number): { { number } }
    local out: { { number } } = {}
    local n, i = #pts, 1
    while i <= n do
        local a = out[#out]
        if a ~= nil and i + 1 < n and Calc.dist2(a, pts[i + 1]) < 0.5 and Calc.dist2(a, pts[i]) <= max then
            i += 2
        else
            table.insert(out, pts[i])
            i += 1
        end
    end
    return out
end

local ROUND_COS = 0.94

-- Replaces sharp corners with short Bezier curves. Returns the new points and, for each old point,
-- its new index.
function Calc.round_corners(pts: { { number } }, opts: { cut: number, off: number, max: number, last: number?,
    keep: { [number]: boolean }? }): ({ { number } }, { number })
    local last, keep = opts.last or #pts, opts.keep or {}
    local out: { { number } } = {}
    local index: { number } = {}
    local room = opts.max - #pts
    for i, p in pts do
        local cut = 0.0
        local a, b = pts[i - 1], pts[i + 1]
        local da, db = 0.0, 0.0
        if i > 1 and i < last and not keep[i] and room >= 3 then
            da, db = Calc.dist2(a, p), Calc.dist2(b, p)
            if da > 0.5 and db > 0.5 then
                local cos = ((p[1] - a[1]) * (b[1] - p[1]) + (p[2] - a[2]) * (b[2] - p[2])) / (da * db)
                if cos < ROUND_COS then
                    local half = math.sqrt(math.max(0, (1 - cos) / 2))
                    cut = math.min(opts.cut, da * 0.45, db * 0.45, 1.8 * opts.off / half)
                end
            end
        end
        if cut >= 0.5 then
            local s, e = {}, {}
            for c = 1, 3 do
                s[c] = p[c] + (a[c] - p[c]) * cut / da
                e[c] = p[c] + (b[c] - p[c]) * cut / db
            end
            for k = 0, 3 do
                local t = k / 3
                local q = {}
                for c = 1, 3 do
                    q[c] = (1 - t) * (1 - t) * s[c] + 2 * t * (1 - t) * p[c] + t * t * e[c]
                end
                table.insert(out, q)
            end
            room -= 3
        else
            table.insert(out, p)
        end
        index[i] = #out
    end
    return out, index
end

-- Travel time = reference time x k, where k is learned for each vehicle class.
-- There are two references: l1 = length / DRIVE_V_REF, l2 = length / speed limit, summed over the route.
-- The one that fits this player more steadily is used. k = actual time / reference time, with old data
-- fading out by distance driven. With little data, a class leans on its group, and the group on the default.
local DRIVE_V_REF = 20.0
Calc.DRIVE_V_REF = DRIVE_V_REF
type Group = { l1: number, l2: number, half_m: number?, prior: number? }
local DRIVE_DEFAULT: { [string]: Group } = {
    car = { l1 = DRIVE_V_REF / 18.7, l2 = 1.01 },
    moto = { l1 = DRIVE_V_REF / 23.2, l2 = 0.87 },
    bike = { l1 = DRIVE_V_REF / 9.3, l2 = 1.8 },
    walk = { l1 = DRIVE_V_REF / WALK_DEFAULT, l2 = 1, half_m = 5000, prior = 600 / DRIVE_V_REF },
}
local DRIVE_HALF_M = 30000.0
local DRIVE_PRIOR_REF = 120.0
local DRIVE_PICK_M = 5000.0
local DRIVE_LIVE_PRIOR = 60.0
local DRIVE_VERSION = 1

local CLASS_MOTO, CLASS_CYCLE = 8, 13
local NOT_ROAD = { [14] = true, [15] = true, [16] = true, [21] = true }

type Acc = { t: number, r: number, q: number, m: number }
type DriveState = { v: number, last_car: number?, acc: { [string]: { l1: Acc, l2: Acc } } }

local drive: DriveState = { v = DRIVE_VERSION, last_car = nil, acc = {} }
local drive_changed = false

function Calc.drive_road_class(class: number): boolean
    return not NOT_ROAD[class]
end

-- m/s. The game puts some scooters in the motorcycle class and some dirt bikes in the bicycle class,
-- so two-wheelers are sorted by top speed.
local TWO_WHEEL_SPLIT = 25.0
function Calc.drive_class(class: number, top_speed: number?): number
    if (class ~= CLASS_MOTO and class ~= CLASS_CYCLE) or top_speed == nil or top_speed <= 0 then
        return class
    end
    return if top_speed < TWO_WHEEL_SPLIT then CLASS_CYCLE else CLASS_MOTO
end

function Calc.drive_group(class: number?): string
    if class == CLASS_MOTO then
        return "moto"
    elseif class == CLASS_CYCLE then
        return "bike"
    end
    return "car"
end

local function acc_pair(key: string): { l1: Acc, l2: Acc }
    local a = drive.acc[key]
    if a == nil then
        a = { l1 = { t = 0, r = 0, q = 0, m = 0 }, l2 = { t = 0, r = 0, q = 0, m = 0 } }
        drive.acc[key] = a
    end
    return a
end

local function shrunk(a: Acc?, prior: number, weight: number?): number
    if a == nil then
        return prior
    end
    local w = weight or DRIVE_PRIOR_REF
    return (a.t + prior * w) / (a.r + w)
end

function Calc.drive_k(class: number?, kind: string, group: string?): number
    local g = group or Calc.drive_group(class)
    local ga = drive.acc["g:" .. g]
    local kg = shrunk(if ga ~= nil then (ga :: any)[kind] else nil, (DRIVE_DEFAULT[g] :: any)[kind],
        DRIVE_DEFAULT[g].prior)
    if class == nil then
        return kg
    end
    local ca = drive.acc["c:" .. tostring(class)]
    return shrunk(if ca ~= nil then (ca :: any)[kind] else nil, kg)
end

local function acc_add(a: Acc, meters: number, ref: number, seconds: number, k_now: number, half_m: number?)
    local decay = 0.5 ^ (meters / (half_m or DRIVE_HALF_M))
    local dev = (seconds / ref) / k_now - 1
    a.t = a.t * decay + seconds
    a.r = a.r * decay + ref
    a.q = a.q * decay + meters * dev * dev
    a.m = a.m * decay + meters
end

-- Adds one sample. ref2 = nil: no speed limits were found.
function Calc.drive_learn(class: number, meters: number, ref1: number, ref2: number?, seconds: number)
    if not Calc.drive_road_class(class) or meters <= 0 or ref1 <= 0 or seconds <= 0 then
        return
    end
    local g = Calc.drive_group(class)
    local targets: { { any } } = { { "c:" .. tostring(class), class }, { "g:" .. g, nil } }
    for _, tg in targets do
        local a = acc_pair(tg[1])
        local c: number? = tg[2]
        acc_add(a.l1, meters, ref1, seconds, Calc.drive_k(c, "l1", g))
        if ref2 ~= nil and ref2 > 0 then
            acc_add(a.l2, meters, ref2, seconds, Calc.drive_k(c, "l2", g))
        end
    end
    if g ~= "bike" then
        drive.last_car = class
    end
    drive_changed = true
end

local function spread(class: number?, kind: string, group: string): (number?, number)
    local key = if class ~= nil then "c:" .. tostring(class) else "g:" .. group
    local a = drive.acc[key]
    local x: Acc? = if a ~= nil then (a :: any)[kind] else nil
    if x == nil or x.m <= 0 then
        return nil, 0
    end
    return x.q / x.m, x.m
end

function Calc.drive_kind(class: number?, group: string?): string
    local g = group or Calc.drive_group(class)
    local function pick(c: number?): string?
        local s1, m1 = spread(c, "l1", g)
        local s2, m2 = spread(c, "l2", g)
        if s1 ~= nil and s2 ~= nil and m1 >= DRIVE_PICK_M and m2 >= DRIVE_PICK_M then
            return if s1 < s2 then "l1" else "l2"
        end
        return nil
    end
    return (if class ~= nil then pick(class) else nil) or pick(nil) or "l2"
end

function Calc.drive_seconds(class: number?, ref1: number, ref2: number?, group: string?): (number, string)
    local kind = if ref2 ~= nil then Calc.drive_kind(class, group) else "l1"
    local ref = if kind == "l2" then ref2 :: number else ref1
    return ref * Calc.drive_k(class, kind, group), kind
end

-- Blends the learned k with this trip's own data: the longer the trip, the more its own data counts.
local function live_k(k: number, t: number, r: number, weight: number): number
    return (t + k * weight) / (r + weight)
end

function Calc.drive_live(class: number?, kind: string, ref_left: number, trip_s: number, trip_ref: number): number
    return ref_left * live_k(Calc.drive_k(class, kind), trip_s, trip_ref, DRIVE_LIVE_PRIOR)
end

local WALK_LIVE_PRIOR = 300 / DRIVE_V_REF
local walk_t, walk_r = 0.0, 0.0

function Calc.walk_learn(meters: number, seconds: number)
    if meters <= 0 or seconds <= 0 then
        return
    end
    acc_add(acc_pair("g:walk").l1, meters, meters / DRIVE_V_REF, seconds, Calc.drive_k(nil, "l1", "walk"),
        DRIVE_DEFAULT.walk.half_m)
    drive_changed = true
end

function Calc.walk_live(meters: number, seconds: number)
    walk_t += seconds
    walk_r += meters / DRIVE_V_REF
end

function Calc.walk_live_reset()
    walk_t, walk_r = 0, 0
end

function Calc.walk_speed(): number
    return DRIVE_V_REF / live_k(Calc.drive_k(nil, "l1", "walk"), walk_t, walk_r, WALK_LIVE_PRIOR)
end

type Motion = { gap: number, max_speed: number, stop_speed: number, park_after: number, t: number?, x: number, y: number,
    stopped: number }

function Calc.motion_new(opts: { gap: number, max_speed: number, stop_speed: number, park_after: number }): Motion
    return { gap = opts.gap, max_speed = opts.max_speed, stop_speed = opts.stop_speed, park_after = opts.park_after,
        t = nil, x = 0, y = 0, stopped = 0 }
end

-- Returns metres, seconds and an event since the last call. Short stops (red lights) count; long stops,
-- pauses and teleports do not.
function Calc.motion_step(m: Motion, now: number, x: number, y: number): (number, number, string?)
    local last = m.t
    if last == nil then
        m.t, m.x, m.y, m.stopped = now, x, y, 0
        return 0, 0, nil
    end
    local dt = now - last
    if dt <= 0 then
        return 0, 0, nil
    end
    local d = math.sqrt((x - m.x) ^ 2 + (y - m.y) ^ 2)
    m.t, m.x, m.y = now, x, y
    if dt > m.gap or d > m.max_speed * dt then
        m.stopped = 0
        return 0, 0, if dt > m.gap then "gap" else "jump"
    elseif d < m.stop_speed * dt then
        local before = m.stopped
        m.stopped += dt
        return 0, 0, if before <= m.park_after and m.stopped > m.park_after then "parked" else nil
    end
    local wait = if m.stopped <= m.park_after then m.stopped else 0
    m.stopped = 0
    return d, dt + wait, nil
end

function Calc.drive_last_car(): number?
    return drive.last_car
end

function Calc.drive_state(): DriveState?
    if not drive_changed then
        return nil
    end
    return drive
end

function Calc.drive_saved()
    drive_changed = false
end

function Calc.drive_load(saved: any): boolean
    if type(saved) ~= "table" or saved.v ~= DRIVE_VERSION or type(saved.acc) ~= "table" then
        return false
    end
    local acc: { [string]: { l1: Acc, l2: Acc } } = {}
    for key, pair in saved.acc do
        if type(key) == "string" and type(pair) == "table" then
            local good = true
            for _, kind in { "l1", "l2" } do
                local x = pair[kind]
                if type(x) ~= "table" or type(x.t) ~= "number" or type(x.r) ~= "number"
                    or type(x.q) ~= "number" or type(x.m) ~= "number" then
                    good = false
                end
            end
            if good then
                acc[key] = pair
            end
        end
    end
    drive = { v = DRIVE_VERSION, last_car = if type(saved.last_car) == "number" then saved.last_car else nil, acc = acc }
    drive_changed = false
    return true
end

-- Both reference times of a route. The part without speed limit data gets the average of the rest.
function Calc.drive_refs(len: number, lim_len: number, lim_s: number): (number, number?)
    local ref1 = len / DRIVE_V_REF
    if lim_len <= 0 or lim_s <= 0 then
        return ref1, nil
    end
    return ref1, lim_s + math.max(0, len - lim_len) * lim_s / lim_len
end

Calc.MODE = { CHEAP = 1, EASY = 2, DRIVE = 3, BIKE = 4, WALK = 5 }
local MODE = Calc.MODE

local RECOMMEND_WALK_M = 200.0
-- Perceived cost in seconds, the lowest wins. Transit brings its own score; walk, walk_m and dollar must
-- match FEEL in lmaps_transit. Riding or driving all the way costs more the farther it is, up to `most`
-- times: the mod prefers public transport on longer trips.
local FEEL = {
    walk = 1,
    walk_m = 1000,
    dollar = 9,
    bike_m = 400,
    drive = 4,
    drive_m = 100,
    most = 8,
    get_car = 120,
}
local RECOMMEND_RENT = 10
-- The current first choice gets this discount, so that two similar options do not keep swapping.
local RECOMMEND_KEEP = 0.85
local RECOMMEND_DETOUR = 1.3

type RecommendIn = {
    dist: number, cheap: any, easy: any, walk_s: number?, car_s: number?, bike_s: number?, fetch_m: number?, on: number?,
}

-- Orders the ways to travel. prev = the last result's `top`; pass nil for a new destination.
function Calc.recommend(q: RecommendIn, prev: number?): { top: number, order: { number }, fastest: number? }
    local fetch_s, bike_all_s = 0.0, nil :: number?
    if q.bike_s ~= nil and q.fetch_m ~= nil then
        fetch_s = Calc.walk_seconds(q.fetch_m * RECOMMEND_DETOUR, 0)
        bike_all_s = fetch_s + q.bike_s
    end

    local top = MODE.WALK
    if q.on ~= nil then
        top = q.on
    elseif q.dist > (if prev == MODE.WALK then RECOMMEND_WALK_M / RECOMMEND_KEEP else RECOMMEND_WALK_M) then
        local feel: { [number]: number? } = {
            [MODE.CHEAP] = if q.cheap ~= nil then q.cheap.score else nil,
            [MODE.EASY] = if q.easy ~= nil then q.easy.score else nil,
            [MODE.DRIVE] = if q.car_s ~= nil then FEEL.get_car + q.car_s * math.min(FEEL.most, FEEL.drive + q.dist / FEEL.drive_m) else nil,
        }
        if bike_all_s ~= nil then
            feel[MODE.BIKE] = fetch_s * (FEEL.walk + (q.fetch_m :: number) * RECOMMEND_DETOUR / FEEL.walk_m) + (if q.fetch_m :: number > 0 then RECOMMEND_RENT * FEEL.dollar else 0)
                + (q.bike_s :: number) * math.min(FEEL.most, 1 + (q.dist / FEEL.bike_m) ^ 2)
        end
        local least = math.huge
        for row = MODE.CHEAP, MODE.BIKE do
            local f = feel[row]
            if f ~= nil then
                f *= if row == prev then RECOMMEND_KEEP else 1
                if f < least then
                    top, least = row, f
                end
            end
        end
    end

    local secs: { [number]: number? } = {
        [MODE.CHEAP] = if q.cheap ~= nil then q.cheap.total_s else nil,
        [MODE.EASY] = if q.easy ~= nil then q.easy.total_s else nil,
        [MODE.DRIVE] = q.car_s,
        [MODE.BIKE] = bike_all_s or q.bike_s,
        [MODE.WALK] = q.walk_s,
    }
    local order, unknown = { top }, {}
    local fastest: number? = nil
    for row = MODE.CHEAP, MODE.WALK do
        local s = secs[row]
        if s ~= nil and (fastest == nil or s < (secs[fastest] :: number)) then
            fastest = row
        end
        if row ~= top and (row ~= MODE.EASY or q.easy ~= nil) then
            table.insert(if s ~= nil then order else unknown, row)
        end
    end
    table.move(unknown, 1, #unknown, #order + 1, order)
    return { top = top, order = order, fastest = fastest }
end

return Calc
