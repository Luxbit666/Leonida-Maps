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

-- slot = GPS slot, 0 to 3 only: a higher number makes the game read outside its table and crash.
-- colour = colour hash, 0 = the game's default.
function Line.draw(slot: number, colour: number, pts: { { number } })
    local chunks: { string } = {}
    local cur: { string } = {}
    local size = 0
    for _, p in pts do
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
