--!strict
-- Geometry shared by the walking modules. Points are {x, y, z} in metres.

local Geo = {}

type Pt = { number }

Geo.LEVEL_DZ = 3.0
Geo.PED_Z = 1.0

local dist2: (Pt, Pt) -> number = require("lmaps_calc").dist2
Geo.dist2 = dist2

function Geo.dist3(a: Pt, b: Pt): number
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2)
end

local function lerp(a: Pt, b: Pt, f: number): Pt
    return { a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f, a[3] + (b[3] - a[3]) * f }
end
Geo.lerp = lerp

-- Within r metres and on the same level.
function Geo.together(a: Pt, b: Pt, r: number): boolean
    return dist2(a, b) <= r and math.abs(a[3] - b[3]) < Geo.LEVEL_DZ
end

function Geo.feet(p: Pt): Pt
    return { p[1], p[2], p[3] - Geo.PED_Z }
end

function Geo.poly_len(pts: { Pt }, upto: number): number
    local len = 0.0
    for i = 2, upto do
        len += dist2(pts[i], pts[i - 1])
    end
    return len
end

function Geo.push_point(pts: { Pt }, p: Pt, min: number)
    if dist2(pts[#pts], p) > min then
        table.insert(pts, p)
    end
end

function Geo.append_points(pts: { Pt }, seg: { Pt }, upto: number)
    for i = 1, upto do
        if i > 1 or dist2(seg[i], pts[#pts]) > 0.5 then
            table.insert(pts, seg[i])
        end
    end
end

-- Shortens the end by `cut` metres, but not past point number `keep`.
function Geo.trim_tail(pts: { Pt }, keep: number, cut: number)
    local left = cut
    while #pts > keep + 1 do
        local a, b = pts[#pts - 1], pts[#pts]
        local d = dist2(a, b)
        if d > left then
            pts[#pts] = lerp(a, b, (d - left) / d)
            return
        end
        left -= d
        table.remove(pts)
    end
end

function Geo.thin_points(pts: { Pt }, keep: number, most: number): ({ Pt }, number, number)
    if #pts <= most then
        return pts, keep, #pts
    end
    local mark, at = keep, keep
    if keep > most - 2 then
        keep, at = most // 2, 0
    end
    local out = table.move(pts, 1, keep, 1, {})
    local step = math.ceil((#pts - keep) / (most - keep - 1))
    for i = keep + step, #pts - 1, step do
        table.insert(out, pts[i])
        if at == 0 and i >= mark then
            at = #out
        end
    end
    table.insert(out, pts[#pts])
    return out, if at == 0 then #out else at, keep
end

-- The point `span` metres along the line from point i, in direction dir (-1 or 1), not past `stop`.
function Geo.along(pts: { Pt }, i: number, dir: number, stop: number, span: number): (Pt, number, number)
    local got = 0.0
    while i ~= stop do
        local a, b = pts[i], pts[i + dir]
        local d = dist2(a, b)
        if got + d > span then
            return lerp(a, b, (span - got) / d), i, span
        end
        got += d
        i += dir
    end
    return pts[i], i, got
end

return Geo
