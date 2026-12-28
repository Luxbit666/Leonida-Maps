--!strict
--!optimize 2
-- Finds routes on the network of pavements that the game's pedestrians use. It covers the whole map, while the game's
-- own pathfinding only works near the player. Pure computation, no natives.
--
-- A search is a job that runs over several frames: Pave.start, Pave.step until it returns true, Pave.result.
--
-- The data is fixed-width base-90 text (see DIGIT), read in place from buffers: as Luau tables it would take
-- tens of megabytes. Bytes per field in brackets:
--   nodes   x(3) y(3) z(2) in 0.1 m, first entry in adj(3); one extra entry at the end
--   adj     chain number(3)
--   chains  node a(3) node b(3) type(1) metres(3) cost(3) first shape point(3) shape points(2)
--   shape   x(3) y(3) z(2)
--   grid    cell number(2) first entry in list(3), sorted, 200 m cells; one extra entry at the end
--   list    chain number(3)

local Pave = {}

type Pt = { number }
type Snap = { d: number, c: number, p: Pt, at: number, len: number, level: boolean }
type End = { x: number, y: number, z: number?, avoid: { Pt }, cells: { { number } }, cell: number, i: number, last: number,
    seen: { [number]: boolean }, hits: { Snap }, on_gaps: boolean }
export type Job = { [string]: any }

-- Steps per frame. VISE stops a callback after 120,000 loop iterations and function calls, all subsystems
-- together; this counts far fewer of them than VISE does: 5000 here is about 45,000 there.
Pave.BUDGET = 5000

local X0, Y0, Z0, CELL = -8300, -7350, -20, 200
-- Every pavement up to SNAP_EXTRA metres farther than the nearest one is a candidate for joining the network.
local SNAP_R = 120.0
local SNAP_EXTRA = 70.0
local SNAP_MAX = 40
local ON_R = 5.0
-- If there is a pavement on the same level nearby, only that level is used.
local LEVEL_DZ = 3.0
local LEVEL_R = 40.0
local OFF_K = 1.5
local Z_K = 3.0
local AVOID_R = 15.0
-- Chain types: 0 pavement, 1 roadway, 2 crossing, 3 gap not checked yet, 4 gap known to be walkable.
local GAP = 3
local GAP_OK = 4
local CROSSING = 2
local WALK_K, CAR_K = 1.5, 6.0
local GAP_R = 20.0

local DIGIT: { number } = table.create(128, 0)
do
    local v = 0
    for c = 35, 126 do
        if c ~= 92 and v < 90 then
            DIGIT[c] = v
            v += 1
        end
    end
end

local EMPTY = buffer.create(0)
local nodes, adj, chains, shape, grid, list = EMPTY, EMPTY, EMPTY, EMPTY, EMPTY, EMPTY
local cells_n = 0
local loaded = false
local text: { [string]: { string } } = {}
local parts, part = 1, 0
local steps = 0
type Known = { state: string, pts: { Pt }?, cost: number }
local known: { [number]: Known } = {}

local rd = buffer.readu8

local function r2(b: buffer, o: number): number
    return DIGIT[rd(b, o)] * 90 + DIGIT[rd(b, o + 1)]
end

local function r3(b: buffer, o: number): number
    return (DIGIT[rd(b, o)] * 90 + DIGIT[rd(b, o + 1)]) * 90 + DIGIT[rd(b, o + 2)]
end

local function xyz(b: buffer, o: number): (number, number, number)
    steps += 1
    return r3(b, o) / 10 + X0, r3(b, o + 3) / 10 + Y0, r2(b, o + 6) / 10 + Z0
end

local function dist3(a: Pt, b: Pt): number
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2)
end

local function chain_pts(c: number): { Pt }
    local k = known[c]
    if k ~= nil and k.pts ~= nil then
        return k.pts
    end
    local o = c * 18
    local first, n = r3(chains, o + 13), r2(chains, o + 16)
    local t: { Pt } = table.create(n + 2)
    table.insert(t, { xyz(nodes, r3(chains, o) * 11) })
    for i = first, first + n - 1 do
        table.insert(t, { xyz(shape, i * 8) })
    end
    table.insert(t, { xyz(nodes, r3(chains, o + 3) * 11) })
    return t
end

local function chain_cost(c: number): number
    local k = known[c]
    return if k ~= nil then k.cost else r3(chains, c * 18 + 10) / 10
end

function Pave.load_step(): boolean
    if loaded then
        return true
    end
    if part < parts then
        local m: any
        if part == 0 then
            m = require("lmaps_pavement_data_1")
            parts = m.parts
        else
            m = (require :: any)("lmaps_pavement_data_" .. part + 1)
        end
        for _, e in m do
            if type(e) == "table" then
                text[e[1]] = text[e[1]] or {}
                table.insert(text[e[1]], e[2])
            end
        end
        part += 1
        return false
    end
    local function join(name: string): buffer
        return buffer.fromstring(table.concat(text[name]))
    end
    nodes, adj, chains = join("nodes"), join("adj"), join("chains")
    shape, grid, list = join("shape"), join("grid"), join("list")
    cells_n = buffer.len(grid) // 5 - 1
    loaded, text = true, {}
    return true
end

function Pave.load(): boolean
    while not Pave.load_step() do
    end
    return true
end

local function end_new(p: Pt, avoid: { Pt }, on_gaps: boolean): End
    local x, y = p[1], p[2]
    local cells = {}
    for gx = (x - SNAP_R - X0) // CELL, (x + SNAP_R - X0) // CELL do
        for gy = (y - SNAP_R - Y0) // CELL, (y + SNAP_R - Y0) // CELL do
            local key, lo, hi = gx * 90 + gy, 0, cells_n
            while lo < hi do
                steps += 1
                local m = (lo + hi) // 2
                if r2(grid, m * 5) < key then
                    lo = m + 1
                else
                    hi = m
                end
            end
            if lo < cells_n and r2(grid, lo * 5) == key then
                table.insert(cells, { r3(grid, lo * 5 + 2), r3(grid, lo * 5 + 7) - 1 })
            end
        end
    end
    return { x = x, y = y, z = p[3], avoid = avoid, cells = cells, cell = 0, i = 0, last = -1, seen = {}, hits = {},
        on_gaps = on_gaps }
end

local function try_chain(e: End, c: number, reach: number)
    local x, y, z = e.x, e.y, e.z
    local q = chain_pts(c)
    local best, bp, bat, len = math.huge, q[1], 0.0, 0.0
    for k = 2, #q do
        steps += 1
        local a, b = q[k - 1], q[k]
        local dx, dy = b[1] - a[1], b[2] - a[2]
        local l2 = dx * dx + dy * dy
        local t = if l2 > 0 then math.clamp(((x - a[1]) * dx + (y - a[2]) * dy) / l2, 0, 1) else 0
        local px, py, pz = a[1] + dx * t, a[2] + dy * t, a[3] + (b[3] - a[3]) * t
        local dz = if z ~= nil then math.abs(pz - z) else 0
        local d = math.sqrt((px - x) ^ 2 + (py - y) ^ 2) + (if dz < LEVEL_DZ then 0 else dz * Z_K)
        local l = dist3(a, b)
        if d < best then
            best, bp, bat = d, { px, py, pz }, len + l * t
        end
        len += l
    end
    if best > reach then
        return
    end
    for _, a in e.avoid do
        if dist3(a, bp) < AVOID_R then
            return
        end
    end
    table.insert(e.hits, { d = best, c = c, p = bp, at = bat, len = math.max(len, 0.01),
        level = z == nil or math.abs(bp[3] - z) < LEVEL_DZ })
end

local function end_step(e: End, stop: number): boolean
    while steps < stop do
        if e.i > e.last then
            e.cell += 1
            local r = e.cells[e.cell]
            if r == nil then
                local h: { Snap } = {}
                local near = math.huge
                for _, s in e.hits do
                    if s.level then
                        table.insert(h, s)
                        near = math.min(near, s.d)
                    end
                end
                if near > LEVEL_R then
                    h = e.hits
                end
                e.hits = h
                table.sort(h, function(a, b)
                    return a.d < b.d
                end)
                local extra = if #h > 0 and h[1].d <= ON_R then ON_R else SNAP_EXTRA
                while #h > SNAP_MAX or (#h > 1 and h[#h].d > h[1].d + extra) do
                    table.remove(h)
                end
                if e.on_gaps then
                    local reach = if #h > 0 and h[1].d <= ON_R then ON_R else GAP_R
                    for c, k in known do
                        if k.pts ~= nil then
                            try_chain(e, c, reach)
                        end
                    end
                end
                return true
            end
            e.i, e.last = r[1], r[2]
        else
            steps += 1
            local c = r3(list, e.i * 3)
            e.i += 1
            if not e.seen[c] then
                e.seen[c] = true
                try_chain(e, c, SNAP_R)
            end
        end
    end
    return false
end

local function push(j: Job, node: number, g: number, from: any)
    if g >= (j.g[node] or math.huge) then
        return
    end
    j.g[node], j.from[node] = g, from
    local x, y, z = xyz(nodes, node * 11)
    local f = g + math.max(0, math.sqrt((x - j.ex) ^ 2 + (y - j.ey) ^ 2 + (z - j.ez) ^ 2) - j.slack)
    local hk, hv, i = j.hk, j.hv, j.n + 1
    j.n = i
    while i > 1 do
        steps += 1
        local p = i // 2
        if hk[p] <= f then
            break
        end
        hk[i], hv[i] = hk[p], hv[p]
        i = p
    end
    hk[i], hv[i] = f, node
end

local function pop(j: Job): number
    local hk, hv = j.hk, j.hv
    local top, k, v, n = hv[1], hk[j.n], hv[j.n], j.n - 1
    j.n = n
    local i = 1
    while true do
        steps += 1
        local c = i * 2
        if c > n then
            break
        end
        if c < n and hk[c + 1] < hk[c] then
            c += 1
        end
        if hk[c] >= k then
            break
        end
        hk[i], hv[i] = hk[c], hv[c]
        i = c
    end
    hk[i], hv[i] = k, v
    return top
end

local function search_begin(j: Job)
    local S: { Snap }, E: { Snap } = j.s.hits, j.e.hits
    local mid = E[1].p
    j.ex, j.ey, j.ez, j.slack = mid[1], mid[2], mid[3], 0
    for _, e in E do
        j.slack = math.max(j.slack, dist3(e.p, mid))
        local w = chain_cost(e.c) / e.len
        for side = 0, 1 do
            local node = r3(chains, e.c * 18 + side * 3)
            j.ends[node] = j.ends[node] or {}
            table.insert(j.ends[node], { cost = (if side == 0 then e.at else e.len - e.at) * w + e.d * OFF_K, e = e, side = side })
        end
        for _, s in S do
            if s.c == e.c then
                local g = math.abs(s.at - e.at) * w + (s.d + e.d) * OFF_K
                if g < j.best then
                    j.best, j.fin = g, { s = s, e = e }
                end
            end
        end
    end
    for _, s in S do
        local w = chain_cost(s.c) / s.len
        for side = 0, 1 do
            push(j, r3(chains, s.c * 18 + side * 3), (if side == 0 then s.at else s.len - s.at) * w + s.d * OFF_K,
                { s = s, side = side })
        end
    end
end

local function search_step(j: Job, stop: number): boolean
    while steps < stop do
        if j.n == 0 or j.hk[1] >= j.best then
            return true
        end
        local u = pop(j)
        if not j.done[u] then
            j.done[u] = true
            local g = j.g[u]
            for _, e in j.ends[u] or {} do
                if g + e.cost < j.best then
                    j.best, j.fin = g + e.cost, { node = u, e = e.e, side = e.side }
                end
            end
            for a = r3(nodes, u * 11 + 8), r3(nodes, u * 11 + 19) - 1 do
                steps += 1
                local c = r3(adj, a * 3)
                local o = c * 18
                local t = r3(chains, o)
                if t == u then
                    t = r3(chains, o + 3)
                end
                if not j.done[t] then
                    push(j, t, g + chain_cost(c), { u = u, c = c })
                end
            end
        end
    end
    return false
end

local function add_part(out: { Pt }, c: number, a: number, b: number)
    local q = chain_pts(c)
    local lo, hi = math.min(a, b), math.max(a, b)
    local part: { Pt } = {}
    local at = 0.0
    for k, p in q do
        steps += 1
        if k > 1 then
            local u = q[k - 1]
            local l = dist3(u, p)
            for _, m in { lo, hi } do
                if m > at and m < at + l then
                    local t = (m - at) / l
                    table.insert(part, { u[1] + (p[1] - u[1]) * t, u[2] + (p[2] - u[2]) * t, u[3] + (p[3] - u[3]) * t })
                end
            end
            at += l
        end
        if at >= lo and at <= hi then
            table.insert(part, p)
        end
    end
    for k = 1, #part do
        local p = part[if a <= b then k else #part + 1 - k]
        if #out == 0 or dist3(out[#out], p) > 0.3 then
            table.insert(out, p)
        end
    end
end

-- avoid = do not join the network near these points.
function Pave.start(from: Pt, to: Pt, avoid: { Pt }?): Job
    return { phase = "s", s = end_new(from, avoid or {}, true), e = end_new(to, {}, false), g = {}, from = {}, done = {}, ends = {},
        hk = {}, hv = {}, n = 0, best = math.huge }
end

function Pave.step(j: Job, budget: number): boolean
    steps = 0
    if j.phase == "s" then
        if not end_step(j.s, budget) then
            return false
        end
        j.phase = "e"
    end
    if j.phase == "e" then
        if not end_step(j.e, budget) then
            return false
        end
        j.phase = "done"
        if #j.s.hits == 0 then
            j.why = string.format("no pavement within %.0f m of the start", SNAP_R)
        elseif #j.e.hits == 0 then
            j.why = string.format("no pavement within %.0f m of the destination", SNAP_R)
        else
            j.phase = "search"
            search_begin(j)
        end
    end
    if j.phase == "search" then
        if not search_step(j, budget) then
            return false
        end
        j.phase = "done"
        if j.fin == nil then
            j.why = "the pavements at both ends are not connected"
        end
    end
    return true
end

function Pave.result(j: Job): ({ [string]: any }?, string?)
    local f = j.fin
    if f == nil then
        return nil, j.why
    end
    local e: Snap = f.e
    local parts: { { number } } = {}
    local s: Snap = f.s
    if s ~= nil then
        table.insert(parts, { s.c, s.at, e.at })
    else
        table.insert(parts, { e.c, if f.side == 0 then 0 else e.len, e.at })
        local fr = j.from[f.node]
        while fr.s == nil do
            local forward = r3(chains, fr.c * 18) == fr.u
            table.insert(parts, { fr.c, if forward then 0 else math.huge, if forward then math.huge else 0 })
            fr = j.from[fr.u]
        end
        s = fr.s
        table.insert(parts, { s.c, s.at, if fr.side == 0 then 0 else s.len })
    end
    local pts: { Pt } = {}
    local crossings, gap_len = 0, 0.0
    local gaps: { { [string]: any } } = {}
    for i = #parts, 1, -1 do
        local p = parts[i]
        add_part(pts, p[1], p[2], p[3])
        local kind = DIGIT[rd(chains, p[1] * 18 + 6)]
        if kind == CROSSING then
            crossings += 1
        elseif kind == GAP or kind == GAP_OK then
            local k = known[p[1]]
            local a, b = { xyz(nodes, r3(chains, p[1] * 18) * 11) }, { xyz(nodes, r3(chains, p[1] * 18 + 3) * 11) }
            local forward = p[3] >= p[2]
            table.insert(gaps, { c = p[1], a = if forward then a else b, b = if forward then b else a, forward = forward,
                d = dist3(a, b), state = if k ~= nil then k.state else nil })
            if kind == GAP and (k == nil or k.state == "guess") then
                gap_len += dist3(a, b)
            end
        end
    end
    local function off(x: number, y: number, p: Pt): number
        return math.sqrt((x - p[1]) ^ 2 + (y - p[2]) ^ 2)
    end
    return { pts = pts, crossings = crossings, gap_len = gap_len, gaps = gaps, enter_d = off(j.s.x, j.s.y, pts[1]),
        exit_d = off(j.e.x, j.e.y, pts[#pts]) }, nil
end

-- Remembers what was found out about a gap until the script reloads. Search again to use it.
function Pave.gap_set(gap: { [string]: any }, state: string, pts: { Pt }?)
    local q: { Pt }? = pts
    local len = 0.0
    if pts ~= nil then
        q = table.create(#pts)
        for i = 1, #pts do
            table.insert(q :: { Pt }, pts[if gap.forward then i else #pts + 1 - i])
            len += if i > 1 then dist3(pts[i - 1], pts[i]) else 0
        end
    end
    known[gap.c] = { state = state, pts = q, cost = if state == "none" then math.huge
        elseif state == "walk" then len * WALK_K
        elseif state == "car" then len * CAR_K
        else math.max(len, r3(chains, gap.c * 18 + 10) / 10) }
end

return Pave
