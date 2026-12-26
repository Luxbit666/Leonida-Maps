--!strict
-- Driver for the drawing part of the lmaps_gps.asi plugin: packs points and sends them over the event bus.
-- Without the plugin nobody listens and no line is drawn.

local Line = {}

local DRAW_EVENT = "lmaps.gps.start"
local WIDE_EVENT = "lmaps.nav.wide"
local ROUTE_FLAGS = 1
-- An event may hold at most 512 values, and 4 KB per string. One number per coordinate would
-- stop at about 169 points, so the points are sent as a few comma-separated strings.
local EVENT_STRING_MAX = 4000

local emit: (string, any) -> any = function(_: string, _: any): any
    return nil
end

function Line.init(host: { [string]: any })
    emit = host.emit
end

local LEAN = 1.5

local function flat(a: { number }, b: { number }): number
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2)
end

-- The game draws a flat ribbon, which has no width where two points share the same x and y (an elevator).
-- Such a part is leaned by LEAN metres. Only the drawing changes; the caller's points stay the same.
local function lean(pts: { { number } }): { { number } }
    local out = pts
    for i = 2, #pts do
        local a, b = out[i - 1], out[i]
        if flat(a, b) < LEAN and math.abs(a[3] - b[3]) > LEAN then
            if out == pts then
                out = table.clone(pts)
            end
            local last = i == #pts
            local m, fixed, near = if last then i - 1 else i, if last then b else a, if last then out[i - 2] else out[i + 1]
            local dx, dy = 1.0, 0.0
            local d = if near ~= nil then flat(near, fixed) else 0
            if d > 0.01 then
                local k = if d > 2 * LEAN then 1 / d else -1 / d
                dx, dy = (near[1] - fixed[1]) * k, (near[2] - fixed[2]) * k
            end
            out[m] = { fixed[1] + dx * LEAN, fixed[2] + dy * LEAN, out[m][3] }
        end
    end
    return out
end

-- slot = GPS slot, 0 to 3 only: a higher number makes the game read outside its table and crash.
-- colour = colour hash, 0 = the game's default.
function Line.draw(slot: number, colour: number, pts: { { number } })
    local chunks: { string } = {}
    local cur: { string } = {}
    local size = 0
    for _, p in lean(pts) do
        for c = 1, 3 do
            local s = tostring(math.round(p[c] * 8) / 8)
            if size + #s + 1 > EVENT_STRING_MAX then
                table.insert(chunks, table.concat(cur, ","))
                cur, size = {}, 0
            end
            table.insert(cur, s)
            size += #s + 1
        end
    end
    table.insert(chunks, table.concat(cur, ","))
    emit(DRAW_EVENT, { slot = slot, colour = colour, flags = ROUTE_FLAGS, points = chunks })
end

-- Asks the plugin to raise this path request's limit from 16 to 32 points.
function Line.wide_path(id: number)
    emit(WIDE_EVENT, { id = id })
end

return Line
