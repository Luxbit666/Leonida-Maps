--!strict
-- Public transport calculations: stops, arrival times, and plans with up to one transfer.
-- Buses, trains and coaches share all the code; they only differ in KINDS and in the data.
--
-- Pure computation: no natives, no events. lmaps_transit_trip asks the plugin for vehicle positions and passes
-- the reply to Transit.update. All times are real seconds.

local Data = require("lmaps_transit_data")

export type Kind = {
    id: string,
    vehicle: string,
    stop_word: string,
    stop_title: string,
    label: string,
    dwell_s: number,
    feel: number,
    at_stop_m: number,
    at_stop_r: number,
    on_dist: number,
    off_dist: number,
    board_moved: number,
    ride_point: boolean,
    game_line: boolean,
}

-- Distances in metres. dwell_s = time at each stop on the way. feel = weight of waiting and riding when plans
-- are compared (below 1 = preferred). ride_point = the game can tell whether the player is on board.
-- game_line = the game draws its own line while riding, so the mod does not.
local KINDS: { [string]: Kind } = {
    bus = { id = "bus", vehicle = "bus", stop_word = "bus stop", stop_title = "Stop", label = "bus %s", dwell_s = 30, feel = 1,
        at_stop_m = 30, at_stop_r = 15, on_dist = 12, off_dist = 25, board_moved = 25, ride_point = true, game_line = false },
    rail = { id = "rail", vehicle = "train", stop_word = "station", stop_title = "Station", label = "the %s", dwell_s = 0, feel = 0.5,
        at_stop_m = 80, at_stop_r = 30, on_dist = 35, off_dist = 50, board_moved = 80, ride_point = true, game_line = false },
    coach = { id = "coach", vehicle = "coach", stop_word = "coach stop", stop_title = "Stop", label = "the %s", dwell_s = 0, feel = 1,
        at_stop_m = 30, at_stop_r = 15, on_dist = 15, off_dist = 30, board_moved = 30, ride_point = false, game_line = true },
}

local LATE_S: { [string]: number } = { ["Mule City Line"] = 60, ["Mule Airport Line"] = 60 }

export type Line = {
    key: string,
    kind: Kind,
    name: string,
    label: string,
    model: string,
    loop_s: number,
    late_s: number,
    speed: number,
    seg_len: { number },
    seg_x: { number },
    seg_y: { number },
    seg_z: { number },
    seg_stop: { number },
    arrive_only: { boolean },
    cum_s: { number },
}

export type Serve = { line: number, seg: number }

export type Stop = {
    x: number,
    y: number,
    z: number,
    name: string,
    walk_x: number,
    walk_y: number,
    walk_z: number,
    area: string,
    near: string,
    serves: { Serve },
}

export type Vehicle = { seg: number, x: number, y: number, z: number,
    still: boolean,
    left: number,
    near: boolean,
    real: boolean?,
    misses: number }

export type Arrival = {
    line: number,
    name: string,
    eta_s: number,
    at_stop: boolean,
}

local Transit = {}

local WALK_DETOUR = 1.3
Transit.WALK_DETOUR = WALK_DETOUR

local function dist(ax: number, ay: number, bx: number, by: number): number
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end
Transit.dist = dist

local function keep_first(list: { any }, max: number)
    while #list > max do
        table.remove(list)
    end
end

local lines: { Line } = {}
local key_to_line: { [string]: number } = {}
local keys: { string } = {}

for i, d in Data.lines do
    local kind = KINDS[d.kind]
    local l: Line = {
        key = d.key, kind = kind, name = d.name, label = string.format(kind.label, d.name), model = d.model,
        loop_s = d.loop_s, late_s = LATE_S[d.name] or 0,
        speed = 0,
        seg_len = {}, seg_x = {}, seg_y = {}, seg_z = {}, seg_stop = {}, arrive_only = {}, cum_s = {},
    }
    local n_stops, length = 0, 0.0
    for seg in string.gmatch(d.segs, "[^;]+") do
        local a, x, y, z, s = string.match(seg, "([^,]+),([^,]+),([^,]+),([^,]+),([^,]+)")
        local len = tonumber(a) or 0
        length += len
        table.insert(l.seg_len, len)
        table.insert(l.seg_x, tonumber(x) or 0)
        table.insert(l.seg_y, tonumber(y) or 0)
        table.insert(l.seg_z, tonumber(z) or 0)
        local stop = tonumber(s) or 0
        table.insert(l.seg_stop, stop)
        n_stops += if stop > 0 then 1 else 0
    end
    l.speed = length / (l.loop_s - n_stops * kind.dwell_s)
    local total, before = 0.0, l.seg_stop[#l.seg_stop]
    for k, len in l.seg_len do
        total += (if before > 0 then kind.dwell_s else 0) + len / l.speed
        l.cum_s[k] = total
        before = l.seg_stop[k]
        local n = k % #l.seg_len + 1
        l.arrive_only[k] = n ~= k and before > 0 and l.seg_stop[n] > 0
            and dist(l.seg_x[k], l.seg_y[k], l.seg_x[n], l.seg_y[n]) < kind.at_stop_m
    end
    lines[i] = l
    key_to_line[d.key] = i
    table.insert(keys, d.key)
end

local stops: { Stop } = {}
do
    local areas = string.split(Data.stop_area, "|")
    local nears = string.split(Data.stop_near, "|")
    local names = string.split(Data.stop_name, "|")
    local walks = string.split(Data.stop_walk, "|")
    local serves = string.split(Data.stop_lines, ";")
    local i = 0
    for st in string.gmatch(Data.stops, "[^;]+") do
        i += 1
        local x, y, z = string.match(st, "([^,]+),([^,]+),([^,]+)")
        local sv: { Serve } = {}
        for a, b in string.gmatch(serves[i] or "", "(%d+):(%d+)") do
            table.insert(sv, { line = (tonumber(a) or 0) + 1, seg = tonumber(b) or 0 })
        end
        local sx, sy, sz = tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0
        local wx, wy, wz = string.match(walks[i] or "", "([^,]+),([^,]+),([^,]+)")
        stops[i] = {
            x = sx, y = sy, z = sz, name = names[i] or "",
            walk_x = tonumber(wx) or sx, walk_y = tonumber(wy) or sy, walk_z = tonumber(wz) or sz,
            area = areas[i] or "", near = nears[i] or "", serves = sv,
        }
    end
end

Transit.KINDS = KINDS
Transit.lines = lines
Transit.stops = stops

type Spot = { kind: string, x: number, y: number, z: number }
local stop_spots: { [number]: Spot } = {}
do
    local ok, list = pcall(function(): any
        return require("lmaps_transit_spots")
    end)
    for i, s in string.split(if ok then list else "", ";") do
        local kind, x, y, z = string.match(s, "(%a+),([^,]+),([^,]+),([^,]+)")
        if kind ~= nil then
            stop_spots[i] = { kind = kind, x = tonumber(x) or 0, y = tonumber(y) or 0, z = tonumber(z) or 0 }
        end
    end
end
Transit.stop_spots = stop_spots

type Detour = { radius: number, cell: number, k: string }
local detours: { [string]: Detour } = {}
local detour_k: { number } = {}
do
    local ok, list = pcall(function(): any
        return require("lmaps_transit_detours")
    end)
    if ok then
        detours = list
        for n = 1, 94 do
            detour_k[n] = list.step ^ (n - 1)
        end
    end
end
-- Real distance / straight distance around each stop, from a precomputed table.
local function detour(which: string, stop: number, ox: number, oy: number, x: number, y: number, usual: number): number
    local t = detours[which]
    if t == nil then
        return usual
    end
    local col, row, n = (x - ox + t.radius) // t.cell, (y - oy + t.radius) // t.cell, 2 * t.radius // t.cell
    if col < 0 or row < 0 or col >= n or row >= n then
        return usual
    end
    return detour_k[string.byte(t.k, ((stop - 1) * n + row) * n + col + 1) - 32] or usual
end
function Transit.walk_m(stop: number, x: number, y: number): number
    local s = stops[stop]
    return math.sqrt((s.walk_x - x) ^ 2 + (s.walk_y - y) ^ 2) * detour("walk", stop, s.walk_x, s.walk_y, x, y, WALK_DETOUR)
end
Transit.ROUTES_ARG = table.concat(keys, ",")

local vehicles: { [number]: { Vehicle } } = {}
local received_at = -1.0
local STILL_V = 1.0

local listed: { [string]: boolean } = {
    ["684A6B97B6B0AC27"] = true,
    ["FC6D3606FCE5C4B4"] = true,
    ["0D9CA116D9C1B64A"] = true,
    ["36D5B35F2DB4DECF"] = true,
    ["8FDCF2BD589C7CA0"] = true,
    ["2B33B0680B745963"] = true,
}
local CHECK_ARG = ""
do
    local models, seen = {}, {}
    for _, l in lines do
        if not seen[l.model] then
            seen[l.model] = true
            table.insert(models, l.model)
        end
    end
    CHECK_ARG = table.concat(models, ",")
end
local CHECK_M = 80.0
local REST_GAP, MOVE_GAP = 3.0, 20.0
local CHECK_MISSES = 2
local CHECK_WAIT = 3.0
local CARRY = 5.0
local check_off = false
local asked_at: number? = nil

local function at_start(l: Line, v: Vehicle): boolean
    local i, p = v.seg + 1, (v.seg - 1) % #l.seg_len + 1
    local d = dist(v.x, v.y, l.seg_x[p], l.seg_y[p])
    return v.still and l.seg_stop[p] > 0 and d < l.kind.at_stop_m and d < dist(v.x, v.y, l.seg_x[i], l.seg_y[i])
end

local function to_seg_end(l: Line, v: Vehicle): number
    local i = v.seg + 1
    return if at_start(l, v) then l.seg_len[i] else math.min(dist(v.x, v.y, l.seg_x[i], l.seg_y[i]), l.seg_len[i])
end

-- Stores a reply from the plugin. now = the caller's clock in seconds.
function Transit.update(reply: any, now: number): (boolean, string?)
    if type(reply) ~= "table" then
        return false, "bad reply"
    end
    if not reply.ok then
        return false, tostring(reply.error)
    end
    if type(reply.routes) ~= "table" then
        return false, "no routes"
    end
    local moved = math.max(0.3, now - received_at) * STILL_V
    local carry = now - received_at <= CARRY
    for key, s in reply.routes do
        local li = key_to_line[key]
        if li ~= nil and type(s) == "string" then
            local list: { Vehicle } = {}
            local old = vehicles[li] or {}
            for veh in string.gmatch(s, "[^;]+") do
                local g, x, y, z = string.match(veh, "([^,]+),([^,]+),([^,]+),([^,]+)")
                if g ~= nil then
                    local vx, vy, was = tonumber(x) or 0, tonumber(y) or 0, old[#list + 1]
                    local v: Vehicle = { seg = tonumber(g) or 0, x = vx, y = vy, z = tonumber(z) or 0,
                        still = was == nil or math.abs(vx - was.x) + math.abs(vy - was.y) < moved, left = 0, near = false, real = nil, misses = 0 }
                    if was ~= nil and carry then
                        v.near, v.real, v.misses = was.near, was.real, was.misses
                    end
                    v.left = to_seg_end(lines[li], v)
                    table.insert(list, v)
                end
            end
            vehicles[li] = list
        end
    end
    received_at = now
    return true, nil
end

function Transit.check_request(x: number, y: number, now: number): string?
    local ok = not check_off and (asked_at == nil or now - asked_at <= CHECK_WAIT)
    local any = false
    for li, list in vehicles do
        for _, v in list do
            local near = dist(v.x, v.y, x, y) <= CHECK_M
            any = any or near
            v.near = near and ok and listed[lines[li].model] == true
            if not v.near then
                v.real, v.misses = nil, 0
            end
        end
    end
    if not any or check_off then
        asked_at = nil
        return nil
    end
    asked_at = asked_at or now
    return CHECK_ARG
end

function Transit.check(reply: any): ({ { line: number, veh: Vehicle, d: number } }, { string })
    local gone, new = {}, {}
    if not reply.ok or type(reply.vehicles) ~= "table" then
        check_off = reply.error == "game version not supported"
        return gone, new
    end
    asked_at = nil
    local cars: { [string]: { { number } } } = {}
    for model, s in reply.vehicles do
        cars[model] = {}
        for x, y in string.gmatch(s, "([^,;]+),([^,;]+),[^,;]+") do
            table.insert(cars[model], { tonumber(x) or 0, tonumber(y) or 0 })
        end
        if not listed[model] and #cars[model] > 0 then
            listed[model] = true
            table.insert(new, model)
        end
    end
    for li, list in vehicles do
        for _, v in list do
            if not v.near then
                continue
            end
            local d = math.huge
            local same: { { number } } = cars[lines[li].model] or {}
            for _, c in same do
                d = math.min(d, dist(v.x, v.y, c[1], c[2]))
            end
            if d > (if v.still then REST_GAP else MOVE_GAP) then
                v.misses += 1
                if v.misses >= CHECK_MISSES and v.real ~= false then
                    v.real = false
                    table.insert(gone, { line = li, veh = v, d = d })
                end
            elseif v.still then
                v.real, v.misses = true, 0
            elseif v.real ~= false then
                v.real, v.misses = nil, 0
            end
        end
    end
    return gone, new
end

function Transit.data_age(now: number): number
    if received_at < 0 then
        return -1
    end
    return now - received_at
end

function Transit.stops_near(x: number, y: number, radius: number, max: number?): { { stop: number, dist: number } }
    local out = {}
    for i, s in stops do
        local d = math.sqrt((s.x - x) ^ 2 + (s.y - y) ^ 2)
        if d <= radius then
            table.insert(out, { stop = i, dist = d })
        end
    end
    table.sort(out, function(a, b)
        return a.dist < b.dist
    end)
    keep_first(out, max or #out)
    return out
end

-- Seconds from the end of one segment to the end of another, including the stops in between.
function Transit.ride_s(li: number, from_seg: number, to_seg: number): number
    local l = lines[li]
    local d = l.cum_s[to_seg + 1] - l.cum_s[from_seg + 1]
    return if d < 0 then d + l.loop_s else d
end

function Transit.trip_s(li: number, from_seg: number, to_seg: number, left: number?): number
    local all, late = Transit.ride_s(li, from_seg, to_seg), lines[li].late_s
    if left == nil then
        return all + late
    end
    return left + late * (if all > 0 then math.min(1, left / all) else 0)
end

function Transit.stops_between(li: number, from_seg: number, to_seg: number): number
    local l = lines[li]
    local n = #l.seg_len
    local s, count = from_seg, 0
    for _ = 1, n do
        s = (s + 1) % n
        if l.seg_stop[s + 1] > 0 then
            count += 1
        end
        if s == to_seg then
            break
        end
    end
    return count
end

-- Is this vehicle standing at the stop at the end of seg? It has to be still: a train that turns around
-- at a terminus passes the platform first. The segment number may already have moved on while it still stands there.
function Transit.at_stop(li: number, v: Vehicle, seg: number): boolean
    local l = lines[li]
    local nxt = (seg + 1) % #l.seg_len
    if not v.still or (v.seg ~= seg and v.seg ~= nxt) or (v.seg == seg and at_start(l, v)) then
        return false
    end
    local d = dist(v.x, v.y, l.seg_x[seg + 1], l.seg_y[seg + 1])
    return d < l.kind.at_stop_m and (v.seg == seg or d < dist(v.x, v.y, l.seg_x[nxt + 1], l.seg_y[nxt + 1]))
end

local function vehicle_eta(li: number, v: Vehicle, seg: number, age: number): (number, boolean)
    local l = lines[li]
    if v.still and (v.seg == seg or v.seg == seg + 1 or v.seg == 0) and Transit.at_stop(li, v, seg) then
        return 0, v.real == true or not v.near
    end
    return math.max(0, v.left / l.speed + Transit.ride_s(li, v.seg, seg) - age), false
end

local STAND_S = 15.0
-- Walking time gets a 10% margin when deciding whether a vehicle can be caught.
local CATCH_MARGIN = 1.1
function Transit.can_catch(eta: number, walk_s: number): boolean
    return eta + STAND_S >= walk_s * CATCH_MARGIN
end

-- Seconds until the first vehicle that can be caught with walk_s seconds to walk, and whether it is
-- standing at the stop. If none can, the earliest one after another full loop.
function Transit.next_vehicle(li: number, seg: number, walk_s: number, now: number): (number?, boolean)
    local list = vehicles[li]
    if received_at < 0 or list == nil or #list == 0 then
        return nil, false
    end
    local age = math.max(0, now - received_at)
    local best, best_at, first = math.huge, false, math.huge
    for _, v in list do
        local eta, at = vehicle_eta(li, v, seg, age)
        first = math.min(first, eta)
        if eta < best and v.real ~= false and Transit.can_catch(eta, walk_s) then
            best, best_at = eta, at
        end
    end
    if best == math.huge then
        return first + lines[li].loop_s, false
    end
    return best, best_at
end

function Transit.vehicles_of(li: number): { Vehicle }
    return vehicles[li] or {}
end

function Transit.nearest_vehicle(li: number, x: number, y: number, z: number, max_dz: number): (number, Vehicle?)
    local best, near = math.huge, nil :: Vehicle?
    local list: { Vehicle } = vehicles[li] or {}
    for _, v in list do
        if math.abs(v.z - z) < max_dz then
            local d = dist(v.x, v.y, x, y)
            if d < best then
                best, near = d, v
            end
        end
    end
    return best, near
end

function Transit.arrivals(stop: number, now: number, per_line: number?): { Arrival }
    local out: { Arrival } = {}
    local s = stops[stop]
    if s == nil or received_at < 0 then
        return out
    end
    local age = math.max(0, now - received_at)
    local n = per_line or 2
    for _, sv in s.serves do
        local l = lines[sv.line]
        local list = vehicles[sv.line]
        if list ~= nil then
            local mine: { Arrival } = {}
            for _, v in list do
                if v.real == false then
                    continue
                end
                local eta, at = vehicle_eta(sv.line, v, sv.seg, age)
                table.insert(mine, { line = sv.line, name = l.name, eta_s = eta, at_stop = at })
            end
            table.sort(mine, function(a, b)
                return a.eta_s < b.eta_s
            end)
            for k = 1, math.min(n, #mine) do
                table.insert(out, mine[k])
            end
        end
    end
    table.sort(out, function(a, b)
        return a.eta_s < b.eta_s
    end)
    return out
end

export type Leg = {
    line: number,
    kind: Kind,
    name: string,
    label: string,
    board: number,
    alight: number,
    bseg: number,
    aseg: number,
    walk_m: number,
    lift_s: number,
    bike_s: number,
    wait_s: number,
    ride_s: number,
    fare: number,
}

export type Bike = {
    kind: string,
    at: { number },
    walk_m: number,
    speed: number,
    paid: boolean?,
    spot: boolean?,
}

export type Option = {
    legs: { Leg },
    aboard: boolean,
    board: number,
    walk1_m: number,
    bike: Bike?,
    walk2_m: number,
    bike2: Bike?,
    bike2_s: number,
    fare: number,
    total_s: number,
    score: number,
    live: boolean,
}

local MAX_WALK_M = 800 -- straight-line metres from the start or the destination to a stop
local NO_DATA_WAIT_S = 120
local MAX_RIDES = 2
-- Perceived cost. Every plan becomes one number, and the lowest is best. Only used for ordering; the times
-- shown are real.
--   walking           time x (walk + metres walked on the whole trip / walk_m)
--   riding a bike     time x (1 + ride x share^2), share = part of the trip done by bike
--   driving a car     the same with `drive`
--   transfer, dollar  seconds added for each transfer and each dollar of rent
local FEEL = {
    walk = 1,
    walk_m = 1000,
    wait = 1,
    ride = 6,
    drive = 12,
    transfer = 60,
    dollar = 9,
}
-- Chance that a rental spot really has a vehicle.
local SPOT_HAS: { [string]: number } = { scooter = 0.8, bike = 0.9 }
local function chance(b: Bike?): number
    return if b ~= nil and b.spot then SPOT_HAS[b.kind] or 1 else 1
end
local BIKE_DETOUR = 1.4
-- Seconds one dollar of fare is worth when picking the cheap plan.
local TICKET = 20
local PICK_KEEP = 0.85
local MAX_BIKE_M = 1500
local SPOT_WALK_M = 300
local BIKE_PARK_S = 20
Transit.BIKE_PARK_S = BIKE_PARK_S
local RENT: { [string]: number } = { bike = 5, scooter = 10, own = 0, personal = 0, car = 0 }
Transit.RENT = RENT
local function rent(b: Bike?): number
    return if b == nil or b.paid then 0 else RENT[b.kind]
end
local function walk_rates(walk_speed: number): (number, number)
    return FEEL.walk / walk_speed, 1 / (walk_speed * FEEL.walk_m)
end
local function feel_ride(b: Bike?, s: number, m: number, whole: number): number
    local k = if b ~= nil and b.kind == "car" then FEEL.drive else FEEL.ride
    return s * (1 + k * (m / math.max(whole, 1)) ^ 2)
end
local BOARD_FARE = 3 -- dollars per ride

type Near = { stop: number, m: number, lift_s: number }
local line_stops: { { { stop: number, seg: number } } } = {}
for i in lines do
    line_stops[i] = {}
end
local transfers: { { Near } } = {}
for i, a in stops do
    for _, sv in a.serves do
        table.insert(line_stops[sv.line], { stop = i, seg = sv.seg })
    end
    transfers[i] = { { stop = i, m = 0, lift_s = 0 } }
end
do
    local v = string.split(Data.transfer, ",")
    for k = 1, #v - 3, 4 do
        local i, j, m, lift = tonumber(v[k]) or 0, tonumber(v[k + 1]) or 0, tonumber(v[k + 2]) or 0, tonumber(v[k + 3]) or 0
        table.insert(transfers[i], { stop = j, m = m, lift_s = lift })
        table.insert(transfers[j], { stop = i, m = m, lift_s = lift })
    end
end

-- Waiting time for the second ride: half the average interval. Live positions are not used, because
-- predictions that far ahead are less accurate than this.
local function mean_wait_s(li: number): number
    local list = vehicles[li]
    if list == nil or #list == 0 then
        return NO_DATA_WAIT_S
    end
    return lines[li].loop_s / #list / 2
end

type Board = { stop: number, seg: number, walk_m: number, lift_s: number, bike_s: number, ride_m: number, ready: number, feel: number, walked: number, prev: any,
    since: number? }
type Ride = { t: number, feel: number, line: number, stop: number, seg: number, from: Board, board_in: number, ride_s: number, live: boolean }

-- One round = one more ride (the idea of RAPTOR). boards[line] = where that line can be boarded.
local function ride_round(boards: { [number]: { Board } }, only: { [number]: number }?, now: number): { Ride }
    local out: { Ride } = {}
    for li, list in boards do
        local l = lines[li]
        local per_s = l.kind.feel
        local at, live, feel = {}, {}, {}
        for k, b in list do
            if b.since ~= nil then
                at[k], live[k] = -b.since, true
            elseif b.prev == nil then
                local eta = Transit.next_vehicle(li, b.seg, b.ready, now)
                at[k], live[k] = eta or b.ready + NO_DATA_WAIT_S, eta ~= nil
            else
                at[k], live[k] = b.ready + mean_wait_s(li), false
            end
            feel[k] = b.feel + (at[k] - b.ready) * per_s * (if b.since ~= nil then 1 else FEEL.wait)
        end
        for _, ev in line_stops[li] do
            if only == nil or only[ev.stop] ~= nil then
                local best, bk, bride = math.huge, 0, 0.0
                for k, b in list do
                    if b.stop ~= ev.stop then
                        local d = l.cum_s[ev.seg + 1] - l.cum_s[b.seg + 1]
                        local ride = if d < 0 then d + l.loop_s else d
                        if feel[k] + ride * per_s < best then
                            best, bk, bride = feel[k] + ride * per_s, k, ride
                        end
                    end
                end
                if bk > 0 then
                    local before = list[bk].since or 0
                    local late = l.late_s
                    if late > 0 and before > 0 then
                        late *= math.clamp(1 - before / bride, 0, 1)
                    end
                    bride += late
                    table.insert(out, { t = at[bk] + bride, feel = best + late * per_s, line = li, stop = ev.stop, seg = ev.seg, from = list[bk],
                        board_in = at[bk] + before, ride_s = bride - before, live = live[bk] })
                end
            end
        end
    end
    return out
end

local function transfer_boards(rides: { Ride }, dest: { [number]: number }, walk_speed: number): { [number]: { Board } }
    local per_m, more_m = walk_rates(walk_speed)
    local first: { [number]: Ride }, second: { [number]: Ride } = {}, {}
    for _, r in rides do
        local a, b = first[r.stop], second[r.stop]
        if a == nil or r.feel < a.feel then
            if a ~= nil and a.line ~= r.line then
                second[r.stop] = a
            end
            first[r.stop] = r
        elseif a.line ~= r.line and (b == nil or r.feel < b.feel) then
            second[r.stop] = r
        end
    end
    local boards: { [number]: { Board } } = {}
    for li, evs in line_stops do
        local useful = false
        for _, ev in evs do
            useful = useful or dest[ev.stop] ~= nil
        end
        if useful then
            local list: { Board } = {}
            for _, ev in evs do
                local best, bn, br = math.huge, nil :: Near?, nil :: Ride?
                for _, n in transfers[ev.stop] do
                    local r: Ride? = first[n.stop]
                    if r ~= nil and r.line == li then
                        r = second[n.stop]
                    end
                    if r ~= nil then
                        local feel = r.feel + n.m * (per_m + more_m * (2 * r.from.walked + n.m)) + n.lift_s
                        if feel < best then
                            best, bn, br = feel, n, r
                        end
                    end
                end
                if bn ~= nil and br ~= nil then
                    table.insert(list, { stop = ev.stop, seg = ev.seg, walk_m = bn.m, lift_s = bn.lift_s, bike_s = 0, ride_m = 0,
                        ready = br.t + bn.m / walk_speed + bn.lift_s, feel = best + FEEL.transfer,
                        walked = br.from.walked + bn.m, prev = br })
                end
            end
            if #list > 0 then
                boards[li] = list
            end
        end
    end
    return boards
end

function Transit.bike_seconds(speed: number, x: number, y: number, tx: number, ty: number, to_stop: number?, from_stop: number?): number
    local k = BIKE_DETOUR
    if to_stop ~= nil then
        k = detour("ride_in", to_stop, tx, ty, x, y, k)
    elseif from_stop ~= nil then
        k = detour("ride_out", from_stop, x, y, tx, ty, k)
    end
    return math.sqrt((x - tx) ^ 2 + (y - ty) ^ 2) * k / speed + BIKE_PARK_S
end

local function trim_options(out: { Option }, max: number)
    for k, op in out do
        if #op.legs == 1 then
            if k > max then
                out[max] = op
            end
            break
        end
    end
    keep_first(out, max)
end

local function make_option(last: Ride, score: number, walk2: number, walk_speed: number, bike: Bike?, bike2: Bike?, bike2_s: number): Option
    local legs: { Leg } = {}
    local walk1 = 0.0
    local r: Ride? = last
    local head = last
    while r ~= nil do
        local l = lines[r.line]
        head = r
        local on = math.max(r.board_in, r.from.ready)
        local wait_s, ride_s = on - r.from.ready, r.ride_s - (on - r.board_in)
        table.insert(legs, 1, { line = r.line, kind = l.kind, name = l.name, label = l.label, board = r.from.stop,
            alight = r.stop, bseg = r.from.seg, aseg = r.seg, walk_m = r.from.walk_m, lift_s = r.from.lift_s, bike_s = r.from.bike_s,
            wait_s = wait_s, ride_s = ride_s, fare = if r.from.since ~= nil then 0 else BOARD_FARE })
        walk1 += r.from.walk_m
        r = r.from.prev
    end
    local total = last.t + walk2 / walk_speed + bike2_s
    return { legs = legs, board = legs[1].board, walk1_m = walk1, bike = bike, walk2_m = walk2, bike2 = bike2, bike2_s = bike2_s,
        aboard = head.from.since ~= nil, fare = #legs * BOARD_FARE - (if head.from.since ~= nil then BOARD_FARE else 0) + rent(bike)
            + rent(bike2), total_s = total, score = score, live = head.live }
end

-- Plans from (ox, oy) to (dx, dy), best first.
-- bike = ride it to the first stop. out_speed = after the last ride, take a rental the rest of the way.
-- aboard = the vehicle the player is already on. Call it at most once per frame: VISE limits the steps in one
-- callback, and one call uses a large part of them.
function Transit.plan(ox: number, oy: number, dx: number, dy: number, now: number, walk_speed: number, max: number?,
    bike: Bike?, out_speed: number?, aboard: { line: number, veh: Vehicle }?): { Option }
    local walk_only = dist(ox, oy, dx, dy) * WALK_DETOUR / walk_speed
    local dest: { [number]: number } = {}
    local dest_walk: { [number]: number } = {}
    local dest_rent: { [number]: number } = {}
    local dest_ride: { [number]: { s: number, m: number, p: number } } = {}
    local whole = dist(ox, oy, dx, dy)
    local has = chance(bike)
    local per_m, more_m = walk_rates(walk_speed)
    local function first_ride(s: number, m: number): number
        local one = feel_ride(bike, s, m, whole)
        return has * (if bike ~= nil and out_speed ~= nil then one + SPOT_HAS.scooter * (feel_ride(bike, s, m * 2, whole) - one) else one)
    end
    if out_speed == nil then
        for _, d in Transit.stops_near(dx, dy, MAX_WALK_M) do
            dest[d.stop] = Transit.walk_m(d.stop, dx, dy)
            dest_walk[d.stop], dest_rent[d.stop] = dest[d.stop], 0
        end
    else
        for _, d in Transit.stops_near(dx, dy, MAX_BIKE_M + SPOT_WALK_M) do
            local sp = stop_spots[d.stop]
            if sp ~= nil then
                local far = dist(sp.x, sp.y, dx, dy)
                if far <= MAX_BIKE_M then
                    dest[d.stop] = Transit.walk_m(d.stop, sp.x, sp.y)
                    local p = SPOT_HAS[sp.kind]
                    local walk_on = Transit.walk_m(d.stop, dx, dy)
                    dest_walk[d.stop], dest_rent[d.stop] = dest[d.stop] + (1 - p) * walk_on, p * RENT[sp.kind] * FEEL.dollar
                    dest_ride[d.stop] = { s = Transit.bike_seconds(out_speed, sp.x, sp.y, dx, dy, nil, d.stop), m = far, p = p }
                end
            end
        end
    end
    if next(dest) == nil then
        return {}
    end
    local boards: { [number]: { Board } } = {}
    local sx, sy = if bike ~= nil then bike.at[1] else ox, if bike ~= nil then bike.at[2] else oy
    local radius = MAX_WALK_M
    if aboard ~= nil then
        radius = -1
        local l, li, v = lines[aboard.line], aboard.line, aboard.veh
        local n, s = #l.seg_len, v.seg
        repeat
            s = (s - 1) % n
        until l.seg_stop[s + 1] > 0 or s == v.seg
        boards[li] = { { stop = l.seg_stop[s + 1], seg = s, walk_m = 0, lift_s = 0, bike_s = 0, ride_m = 0, ready = 0, feel = 0, walked = 0, prev = nil,
            since = math.max(0, Transit.ride_s(li, s, v.seg) - v.left / l.speed) } }
    elseif bike ~= nil then
        radius = MAX_BIKE_M
    end
    for _, o in Transit.stops_near(sx, sy, radius) do
        local st = stops[o.stop]
        local walk = if bike ~= nil then bike.walk_m else Transit.walk_m(o.stop, ox, oy)
        local bike_s = if bike ~= nil then Transit.bike_seconds(bike.speed, sx, sy, st.walk_x, st.walk_y, o.stop) else 0
        local walked = walk + (if has < 1 then (1 - has) * Transit.walk_m(o.stop, sx, sy) else 0)
        local feel = walked * (per_m + more_m * walked) + first_ride(bike_s, o.dist) + has * rent(bike) * FEEL.dollar
        for _, sv in st.serves do
            if lines[sv.line].arrive_only[sv.seg + 1] then
                continue
            end
            local list = boards[sv.line] or {}
            boards[sv.line] = list
            table.insert(list, { stop = o.stop, seg = sv.seg, walk_m = walk, lift_s = 0, bike_s = bike_s, ride_m = if bike ~= nil then o.dist else 0,
                ready = walk / walk_speed + bike_s, feel = feel, walked = walked, prev = nil })
        end
    end
    local function feel_all(r: Ride): number
        local w, last = dest_walk[r.stop], dest_ride[r.stop]
        local feel = r.feel + w * (per_m + more_m * (2 * r.from.walked + w)) + dest_rent[r.stop]
        if last ~= nil then
            local b = if r.from.prev ~= nil then r.from.prev.from else r.from
            local s1, m1, p = b.bike_s, b.ride_m, last.p
            feel += has * p * feel_ride(bike, s1 + last.s, m1 + last.m, whole) + has * (1 - p) * feel_ride(bike, s1, m1, whole)
                + (1 - has) * p * feel_ride(bike, last.s, last.m, whole) - first_ride(s1, m1)
        end
        return feel
    end
    local out: { Option } = {}
    local walk_all = if aboard ~= nil then math.huge else walk_only * (FEEL.walk + walk_only * walk_speed / FEEL.walk_m)
    local direct = walk_all
    for round = 1, MAX_RIDES do
        local final = round == MAX_RIDES
        local rides = ride_round(boards, if final then dest else nil, now)
        local best: { [number]: { r: Ride, feel: number } } = {}
        for _, r in rides do
            if dest[r.stop] ~= nil then
                local feel = feel_all(r)
                local key = r.line
                if r.from.prev ~= nil then
                    key += r.from.prev.line * 1000
                end
                local cur = best[key]
                if cur == nil or feel < cur.feel then
                    best[key] = { r = r, feel = feel }
                end
            end
        end
        for _, b in best do
            local r = b.r
            local walk2, bike2, bike2_s = dest[r.stop], nil :: Bike?, 0.0
            if out_speed ~= nil then
                local sp = stop_spots[r.stop]
                bike2 = { kind = sp.kind, at = { sp.x, sp.y, sp.z }, walk_m = walk2, speed = out_speed, spot = true }
                bike2_s = dest_ride[r.stop].s
            end
            local op = make_option(r, b.feel, walk2, walk_speed, bike, bike2, bike2_s)
            if round == 1 and op.score < walk_all then
                direct = math.min(direct, op.score)
                table.insert(out, op)
            elseif op.score < direct then
                table.insert(out, op)
            end
        end
        if not final then
            boards = transfer_boards(rides, dest, walk_speed)
        end
    end
    table.sort(out, function(a, b)
        return a.score < b.score
    end)
    trim_options(out, max or 3)
    return out
end

local function same_way(a: Option, b: Option): boolean
    local function kind(v: Bike?): string?
        return if v ~= nil then v.kind else nil
    end
    if #a.legs ~= #b.legs or kind(a.bike) ~= kind(b.bike) or kind(a.bike2) ~= kind(b.bike2) then
        return false
    end
    for k, leg in a.legs do
        if leg.line ~= b.legs[k].line then
            return false
        end
    end
    return true
end

local function pick_score(op: Option, before: Option?): number
    return op.score * (if before ~= nil and same_way(op, before) then PICK_KEEP else 1)
end

local function cheapest(lists: { { Option } }, before: Option?): Option?
    local best: Option?, best_s = nil, math.huge
    for _, ops in lists do
        for _, op in ops do
            local s = pick_score(op, before) + op.fare * TICKET
            if s < best_s and rent(op.bike) + rent(op.bike2) == 0 then
                best, best_s = op, s
            end
        end
    end
    return best
end

local function insert_option(ops: { Option }, op: Option)
    if table.find(ops, op) ~= nil then
        return
    end
    local at = 1
    while ops[at] ~= nil and ops[at].score <= op.score do
        at += 1
    end
    table.insert(ops, at, op)
end

type Picks = { cheap: Option?, easy: Option?, both: boolean }

-- Merges the plans that use a bike or a car into the walking ones. Returns the picks for the Picks page:
-- cheap (no rent), easy (less walking), both = cheap is also the easy one.
function Transit.add_bike(walk_opts: { Option }, bike_opts: { Option }, max: number, before: Picks?): Picks
    local on_foot = cheapest({ walk_opts }, nil)
    local cheap = cheapest({ walk_opts, bike_opts }, if before ~= nil then before.cheap else nil)
    local was_easy = if before == nil then nil elseif before.both then before.cheap else before.easy
    local easy: Option?, easy_s = nil, math.huge
    for _, op in bike_opts do
        local s = pick_score(op, was_easy)
        local than = if op == cheap then on_foot else cheap
        if s < easy_s and (than == nil or (s < than.score
            and op.walk1_m + op.walk2_m < than.walk1_m + than.walk2_m)) then
            easy, easy_s = op, s
        end
    end
    local both = easy ~= nil and easy == cheap
    if both then
        easy = nil
    end
    if cheap ~= nil then
        insert_option(walk_opts, cheap)
    end
    if easy ~= nil then
        insert_option(walk_opts, easy)
    end
    local extra = #walk_opts - max
    for k = #walk_opts, 1, -1 do
        local op = walk_opts[k]
        if extra > 0 and op ~= cheap and op ~= easy then
            table.remove(walk_opts, k)
            extra -= 1
        end
    end
    return { cheap = cheap, easy = easy, both = both }
end

return Transit
