--!strict
-- Finds elevators between floors. Pure computation, no natives.
-- All heights are floor heights; the player's own z is about 1 m above the floor.

local Data = require("lmaps_elevator_data")

export type Door = {
    x: number,
    y: number,
    z: number,
    heading: number,
    floor: number,
    name: string,
    index: number,
    elevator: Elevator,
}

export type Elevator = {
    key: string,
    id: number,
    doors: { Door },
}

export type Plan = {
    elevator: Elevator,
    enter: Door,
    exit: Door,
    up: boolean,
    walk_in: number,
    walk_out: number,
    trip_s: number,
}

export type Near = { elevator: Elevator, door: Door, dist: number }

local Elevator = {}

Elevator.LEVEL_DZ = 2.0
-- How far the door's floor may be from the start or the destination: there can be steps on the way.
Elevator.WALK_DZ = 6.0
local MIN_RISE = 3.0
-- Trip time = FIXED_S + height / RIDE_SPEED, fitted to 7 measured trips, with the car already waiting.
local FIXED_S = 22.0
local RIDE_SPEED = 6.1

local list: { Elevator } = {}
local by_id: { [number]: Elevator } = {}

for _, row in Data :: { string } do
    local key = string.match(row, "^(%x+);") or ""
    local e: Elevator = { key = key, id = tonumber(key, 16) or 0, doors = {} }
    for x, y, z, h, fl, idx, name in string.gmatch(row, ";([^,;]+),([^,;]+),([^,;]+),([^,;]+),([^,;]+),([^,;]+),([^,;]*)") do
        table.insert(e.doors, {
            x = tonumber(x) or 0,
            y = tonumber(y) or 0,
            z = tonumber(z) or 0,
            heading = tonumber(h) or 0,
            floor = tonumber(fl) or 0,
            name = name or "",
            index = tonumber(idx) or 0,
            elevator = e,
        })
    end
    table.insert(list, e)
    if by_id[e.id] == nil then
        by_id[e.id] = e
    end
end

Elevator.list = list

local function hdist(ax: number, ay: number, bx: number, by: number): number
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end

function Elevator.get(id: number | string): Elevator?
    local n = if type(id) == "string" then tonumber(id, 16) else id
    return if n ~= nil then by_id[n] else nil
end

-- Doors near a point, nearest first, one per elevator. With z, only that floor.
function Elevator.near(x: number, y: number, z: number?, radius: number, max: number?): { Near }
    local out: { Near } = {}
    for _, e in list do
        local best: Door?, bd = nil, radius
        for _, d in e.doors do
            if z == nil or math.abs(d.z - z) < Elevator.LEVEL_DZ then
                local dist = hdist(d.x, d.y, x, y)
                if dist <= bd then
                    best, bd = d, dist
                end
            end
        end
        if best ~= nil then
            table.insert(out, { elevator = e, door = best, dist = bd })
        end
    end
    table.sort(out, function(a, b)
        return a.dist < b.dist
    end)
    if max ~= nil then
        for i = #out, max + 1, -1 do
            out[i] = nil
        end
    end
    return out
end

function Elevator.facing(d: Door): (number, number)
    local r = math.rad(d.heading)
    return -math.sin(r), math.cos(r)
end

function Elevator.trip_seconds(dz: number): number
    return FIXED_S + math.abs(dz) / RIDE_SPEED
end

local function door_at(e: Elevator, p: { number }): Door?
    local found: Door?, bz, bh = nil, math.huge, math.huge
    for _, d in e.doors do
        local dz = math.abs(d.z - p[3])
        if dz < Elevator.WALK_DZ then
            local h = hdist(d.x, d.y, p[1], p[2])
            if dz < bz - 0.5 or (math.abs(dz - bz) <= 0.5 and h < bh) then
                found, bz, bh = d, dz, h
            end
        end
    end
    return found
end

-- The elevator with the shortest straight-line walk to and from it. The caller checks that its door can be reached.
function Elevator.pick(from: { number }, to: { number }): (Plan?, string?)
    local rise = to[3] - from[3]
    if math.abs(rise) < MIN_RISE then
        return nil, "start and end are on the same level"
    end
    local best: Plan? = nil
    for _, e in list do
        local enter = door_at(e, from)
        local exit = if enter ~= nil then door_at(e, to) else nil
        if enter ~= nil and exit ~= nil and math.abs(exit.z - enter.z) >= MIN_RISE then
            local walk_in = hdist(from[1], from[2], enter.x, enter.y)
            local walk_out = hdist(exit.x, exit.y, to[1], to[2])
            if best == nil or walk_in + walk_out < best.walk_in + best.walk_out then
                best = { elevator = e, enter = enter, exit = exit, up = rise > 0, walk_in = walk_in, walk_out = walk_out,
                    trip_s = Elevator.trip_seconds(exit.z - enter.z) }
            end
        end
    end
    if best == nil then
        return nil, string.format("no elevator between z %.1f and z %.1f", from[3], to[3])
    end
    return best, nil
end

local SAME_STOP = 1.5
-- Which stop a door is, counted from the bottom, and the name on the panel (nil if unknown or not unique).
function Elevator.stop_of(e: Elevator, door: Door): { stop: number, stops: number, name: string? }
    local stops, stop, last_z = 0, 0, -math.huge
    for _, d in e.doors do
        if d.z - last_z > SAME_STOP then
            stops += 1
            last_z = d.z
        end
        if d == door then
            stop = stops
        end
    end
    local unique = door.name ~= ""
    for _, d in e.doors do
        if d.name == door.name and math.abs(d.z - door.z) > SAME_STOP then
            unique = false
        end
    end
    return { stop = stop, stops = stops, name = if unique then door.name else nil }
end

return Elevator
