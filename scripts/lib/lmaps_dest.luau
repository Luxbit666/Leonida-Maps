--!strict
-- The destination: the waypoint on the map, and picking one on the map from inside the app.

local Dest = {}

-- Control hashes are joaat("INPUT_<NAME>"); this one opens the map.
local INPUT_MAP = 0xE31C6A41
local PRESS_FRAMES = 4
local PICK_MIN = 0.5

local call: any = nil
local log: (string) -> () = function(_) end
local now: () -> number = function() return 0 end

local has_waypoint = false
local wp_xyz: { number } = { 0, 0, 0 }

-- While the player picks a point the app stays open underneath the map and ignores buttons.
-- The game does not tell scripts whether the map is open.
local picking = false
local saw_planning = false
local new_waypoint = false
local press_left = 0
local moved = 0.0
local dist2: any = nil
local map_opened_at: number? = nil

function Dest.init(host: any)
    call, log, now, dist2, moved = host.call, host.log, host.now, host.dist2, host.moved
end

function Dest.read(): boolean
    if call("MAP::IS_WAYPOINT_ACTIVE", "->b") ~= true then
        has_waypoint = false
        return false
    end
    local x, y, z = call("MAP::_GET_WAYPOINT_COORDS", "->v3")
    if not has_waypoint or dist2({ x, y }, wp_xyz) > moved then
        new_waypoint = true
    end
    has_waypoint, wp_xyz = true, { x, y, z }
    return true
end

function Dest.active(): boolean
    return has_waypoint
end

function Dest.xyz(): { number }
    return wp_xyz
end

function Dest.clear()
    call("MAP::SET_WAYPOINT_OFF", "->")
    has_waypoint = false
end

function Dest.pick()
    picking, press_left = true, PRESS_FRAMES
    saw_planning, new_waypoint = false, false
    log("choosing on the map, the app stays open under it")
end

function Dest.picking(): boolean
    return picking
end

function Dest.cancel_pick()
    picking = false
end

-- Decides when picking is over: when the new route is ready.
-- Scripts cannot read buttons while the map is open, so the first Back press seen here may already be meant
-- for the app. If no new route comes, one Back press ends picking.
function Dest.pick_step(back: boolean, route_state: string)
    local age = if map_opened_at ~= nil then now() - map_opened_at else math.huge
    if back then
        picking = false
        log(string.format("back pressed %.1f s after opening the map, app input on again", age))
        return
    end
    local state = if has_waypoint then route_state else "planning"
    if state == "planning" then
        saw_planning = true
    end
    if press_left > 0 or age <= PICK_MIN then
        return
    end
    if state ~= "planning" and (saw_planning or new_waypoint) then
        picking = false
        log(string.format("route info shown (%s) %.1f s after opening the map, app input on again", state, age))
    end
end

-- Holds the map button for a few frames through SET_CONTROL_VALUE_NEXT_FRAME.
local function press_tick()
    local ok = call("PAD::SET_CONTROL_VALUE_NEXT_FRAME", "i32,u32,f32->b", 0, INPUT_MAP, 1.0)
    if press_left == PRESS_FRAMES then
        map_opened_at = now()
        log("opening the map: " .. tostring(ok))
    end
    press_left -= 1
end

function Dest.frame()
    if press_left == 0 then
        return
    end
    local ok, e = pcall(press_tick :: any)
    if not ok then
        log("map press error: " .. tostring(e))
        press_left = 0
    end
end

return Dest
