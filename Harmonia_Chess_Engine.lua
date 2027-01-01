local G = _G.__ROBERTS_ENGINE or _G.__BUNNYS_GAMBIT or {}
_G.__ROBERTS_ENGINE = G
_G.__BUNNYS_GAMBIT = G

-- v3 changes position hashing and search semantics; discard incompatible TT/history.
if G.EngineBuild ~= "4.2" then
    G.TT = nil
    G.Slice = nil
    G.History = {}
    G.CaptureHistory = {}
    G.EngineBuild = "4.2"
end

local bit = bit32
local band, bor, bxor, rshift, lshift = bit.band, bit.bor, bit.bxor, bit.rshift, bit.lshift
local floor, abs, mmin, mmax, mlog = math.floor, math.abs, math.min, math.max, math.log
local clock = os.clock
local yield = (task and task.wait) or function() end

-- Cooperative scheduler defaults. Searches yield in short bursts so the
-- Roblox client can continue processing input, rendering, and game updates.
G.Slice = G.Slice or 0.012
G.YieldEvery = G.YieldEvery or 32
G.TimeMultiplier = G.TimeMultiplier or 1.5

local INF, MATE, MAX_PLY = 1000000000, 100000, 120
local WHITE, BLACK = 1, -1
local PAWN, KNIGHT, BISHOP, ROOK, QUEEN, KING = 1, 2, 3, 4, 5, 6

local VAL      = {100, 320, 330, 500, 900, 20000}
local PHASE_W  = {0, 1, 1, 2, 4, 0}

local KNIGHT_D = {33, 31, 18, 14, -14, -18, -31, -33}
local BISHOP_D = {15, 17, -15, -17}
local ROOK_D   = {1, -1, 16, -16}
local KING_D   = {1, -1, 16, -16, 15, 17, -15, -17}
local PROMOS   = {QUEEN, ROOK, BISHOP, KNIGHT}

local FLAG_CAPTURE, FLAG_EP, FLAG_CASTLE, FLAG_DOUBLE = 1, 2, 4, 8

local START_FEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"

local ON = {}
for i = 0, 255 do
    local s = i - 64
    ON[i] = (s >= 0 and s < 128 and band(s, 8) == 0)
end

-- En-passant only changes the legal move set when the side to move has
-- a pawn that can capture the target square. This keeps repetition/TT keys
-- faithful to the actual position rather than an uncapturable FEN target.
local function epCapturable(B, ep, side)
    if ep == nil or ep < 0 then return false end
    local from = ep - side * 16
    local a, b = from - 1, from + 1
    return (ON[a + 64] and B[a] == side * PAWN)
        or (ON[b + 64] and B[b] == side * PAWN)
end

local CASTLE_CLEAR = {}
for i = 0, 127 do CASTLE_CLEAR[i] = 15 end
CASTLE_CLEAR[0] = 13; CASTLE_CLEAR[7] = 14; CASTLE_CLEAR[4] = 12
CASTLE_CLEAR[112] = 7; CASTLE_CLEAR[119] = 11; CASTLE_CLEAR[116] = 3

local function encMove(from, to, promo, flags)
    return from + to * 128 + promo * 16384 + flags * 131072
end
local function mvFrom(m)  return band(m, 127) end
local function mvTo(m)    return band(rshift(m, 7), 127) end
local function mvPromo(m) return band(rshift(m, 14), 7) end
local function mvFlags(m) return band(rshift(m, 17), 15) end

local function squareName(s)
    return string.char(97 + band(s, 15)) .. tostring(rshift(s, 4) + 1)
end

local PROMO_LETTER = {[KNIGHT] = "n", [BISHOP] = "b", [ROOK] = "r", [QUEEN] = "q"}
local function moveAlgebraic(m)
    return squareName(mvFrom(m)) .. squareName(mvTo(m)) .. (PROMO_LETTER[mvPromo(m)] or "")
end

G.Seed = G.Seed or 0x42B00117
G.Z1, G.Z2 = G.Z1 or {}, G.Z2 or {}
G.ZCastle1, G.ZCastle2 = G.ZCastle1 or {}, G.ZCastle2 or {}
G.ZEp1, G.ZEp2 = G.ZEp1 or {}, G.ZEp2 or {}
G.SearchId = G.SearchId or 0
G.History = G.History or {}
G.CaptureHistory = G.CaptureHistory or {}

local function rand32()
    local x = G.Seed
    x = bxor(x, lshift(x, 13))
    x = bxor(x, rshift(x, 17))
    x = bxor(x, lshift(x, 5))
    G.Seed = x
    return x
end

if not G.ZInitialized then
    for p = 1, 12 do
        G.Z1[p], G.Z2[p] = {}, {}
        for s = 0, 127 do
            G.Z1[p][s + 1] = rand32()
            G.Z2[p][s + 1] = rand32()
        end
    end
    for i = 0, 15 do G.ZCastle1[i + 1] = rand32(); G.ZCastle2[i + 1] = rand32() end
    for i = 0, 7 do G.ZEp1[i + 1] = rand32(); G.ZEp2[i + 1] = rand32() end
    G.ZSide1 = rand32()
    G.ZSide2 = rand32()
    G.ZInitialized = true
end

if not G.ZHalfInitialized then
    G.ZHalf1, G.ZHalf2 = {}, {}
    for i = 0, 100 do
        G.ZHalf1[i + 1] = rand32()
        G.ZHalf2[i + 1] = rand32()
    end
    G.ZHalfInitialized = true
end

local ZH1, ZH2 = G.ZHalf1, G.ZHalf2
local function ttKeys(E)
    local hf = E.half or 0
    if hf < 80 then return E.h1, E.h2 end
    local i = mmin(100, hf) + 1
    return bxor(E.h1, ZH1[i]), bxor(E.h2, ZH2[i])
end

local ZP1, ZP2 = {}, {}
for p = -6, 6 do
    if p ~= 0 then
        local i = p > 0 and p or 6 - p
        ZP1[p + 7] = G.Z1[i]
        ZP2[p + 7] = G.Z2[i]
    end
end
local ZE1, ZE2, ZC1, ZC2 = G.ZEp1, G.ZEp2, G.ZCastle1, G.ZCastle2
local ZS1, ZS2 = G.ZSide1, G.ZSide2

local MAT_MG = {100, 325, 335, 500, 980, 0}
local MAT_EG = {115, 305, 325, 540, 960, 0}

local PST_MG = {

    { 0, 0, 0, 0, 0, 0, 0, 0,
      60, 60, 65, 70, 70, 65, 60, 60,
      18, 18, 28, 38, 38, 28, 18, 18,
      8, 8, 16, 32, 32, 16, 8, 8,
      2, 2, 8, 26, 26, 8, 2, 2,
      5, -5, -8, 4, 4, -8, -5, 5,
      5, 10, 8, -22, -22, 8, 10, 5,
      0, 0, 0, 0, 0, 0, 0, 0 },

    { -50, -38, -28, -28, -28, -28, -38, -50,
      -38, -18, 2, 8, 8, 2, -18, -38,
      -24, 6, 18, 24, 24, 18, 6, -24,
      -22, 10, 26, 32, 32, 26, 10, -22,
      -22, 8, 26, 32, 32, 26, 8, -22,
      -24, 10, 20, 24, 24, 20, 10, -24,
      -38, -16, 2, 10, 10, 2, -16, -38,
      -50, -38, -26, -26, -26, -26, -38, -50 },

    { -20, -10, -10, -10, -10, -10, -10, -20,
      -10, 4, 0, 0, 0, 0, 4, -10,
      -10, 2, 10, 14, 14, 10, 2, -10,
      -8, 8, 10, 16, 16, 10, 8, -8,
      -8, 4, 14, 16, 16, 14, 4, -8,
      -10, 14, 12, 12, 12, 12, 14, -10,
      -10, 8, 2, 4, 4, 2, 8, -10,
      -20, -10, -14, -10, -10, -14, -10, -20 },

    { 0, 0, 0, 2, 2, 0, 0, 0,
      8, 14, 14, 14, 14, 14, 14, 8,
      -4, 0, 2, 4, 4, 2, 0, -4,
      -4, 0, 2, 4, 4, 2, 0, -4,
      -4, 0, 2, 4, 4, 2, 0, -4,
      -4, 0, 2, 4, 4, 2, 0, -4,
      -4, 0, 2, 4, 4, 2, 0, -4,
      0, 0, 4, 8, 8, 4, 0, 0 },

    { -16, -8, -8, -4, -4, -8, -8, -16,
      -8, 2, 2, 2, 2, 0, 0, -8,
      -8, 2, 8, 8, 8, 8, 2, -8,
      -4, 2, 8, 10, 10, 8, 0, -4,
      0, 2, 8, 10, 10, 8, 2, -4,
      -8, 10, 8, 8, 8, 8, 0, -8,
      -8, 0, 10, 4, 4, 0, 0, -8,
      -16, -8, -8, -2, -2, -10, -8, -16 },

    { -30, -40, -40, -50, -50, -40, -40, -30,
      -30, -40, -40, -50, -50, -40, -40, -30,
      -30, -40, -40, -50, -50, -40, -40, -30,
      -30, -40, -40, -50, -50, -40, -40, -30,
      -20, -30, -30, -40, -40, -30, -30, -20,
      -10, -20, -20, -20, -20, -20, -20, -10,
      22, 24, 2, 0, 0, 2, 26, 24,
      22, 34, 14, 0, 0, 10, 34, 22 },
}

local PST_EG = {}
for t = 1, 5 do PST_EG[t] = PST_MG[t] end
PST_EG[KING] = {
    -50, -40, -30, -20, -20, -30, -40, -50,
    -30, -20, -10, 0, 0, -10, -20, -30,
    -30, -10, 20, 30, 30, 20, -10, -30,
    -30, -10, 30, 40, 40, 30, -10, -30,
    -30, -10, 30, 40, 40, 30, -10, -30,
    -30, -10, 20, 30, 30, 20, -10, -30,
    -30, -30, 0, 0, 0, 0, -30, -30,
    -50, -30, -30, -30, -30, -30, -30, -50 }
do
    local adv = {0, 0, 10, 24, 42, 68, 105, 0}
    local t = {}
    for i = 1, 64 do
        local row = floor((i - 1) / 8)
        t[i] = adv[8 - row]
    end
    PST_EG[PAWN] = t
end

local MGT, EGT = {}, {}
for i = 1, 13 do MGT[i], EGT[i] = {}, {} end
for t = 1, 6 do
    for s = 0, 127 do
        if band(s, 8) == 0 then
            local r, f = rshift(s, 4), band(s, 15)
            local iw = (7 - r) * 8 + f + 1
            local ib = r * 8 + f + 1
            MGT[t + 7][s] = MAT_MG[t] + PST_MG[t][iw]
            EGT[t + 7][s] = MAT_EG[t] + PST_EG[t][iw]
            MGT[7 - t][s] = -(MAT_MG[t] + PST_MG[t][ib])
            EGT[7 - t][s] = -(MAT_EG[t] + PST_EG[t][ib])
        end
    end
end

local function isAttacked(E, s, by)
    local B = E.board
    if by == WHITE then
        local a = s - 15
        if ON[a + 64] and B[a] == PAWN then return true end
        a = s - 17
        if ON[a + 64] and B[a] == PAWN then return true end
    else
        local a = s + 15
        if ON[a + 64] and B[a] == -PAWN then return true end
        a = s + 17
        if ON[a + 64] and B[a] == -PAWN then return true end
    end
    local kn = by * KNIGHT
    for i = 1, 8 do
        local t = s + KNIGHT_D[i]
        if ON[t + 64] and B[t] == kn then return true end
    end
    local bi, qu, ro, ki = by * BISHOP, by * QUEEN, by * ROOK, by * KING
    for i = 1, 4 do
        local d = BISHOP_D[i]
        local t = s + d
        while ON[t + 64] do
            local p = B[t]
            if p ~= 0 then
                if p == bi or p == qu then return true end
                break
            end
            t = t + d
        end
    end
    for i = 1, 4 do
        local d = ROOK_D[i]
        local t = s + d
        while ON[t + 64] do
            local p = B[t]
            if p ~= 0 then
                if p == ro or p == qu then return true end
                break
            end
            t = t + d
        end
    end
    for i = 1, 8 do
        local t = s + KING_D[i]
        if ON[t + 64] and B[t] == ki then return true end
    end
    return false
end

local function inCheck(E, side)
    local k = side == WHITE and E.kingW or E.kingB
    return isAttacked(E, k, -side)
end

local function nearestAttacker(B, s, by)
    local best, bestValue = -1, INF
    local function consider(from)
        local p = B[from]
        if p ~= 0 and p * by > 0 then
            local v = VAL[abs(p)]
            if v < bestValue then best, bestValue = from, v end
        end
    end

    if by == WHITE then
        local a = s - 15
        if ON[a + 64] and B[a] == PAWN then consider(a) end
        a = s - 17
        if ON[a + 64] and B[a] == PAWN then consider(a) end
    else
        local a = s + 15
        if ON[a + 64] and B[a] == -PAWN then consider(a) end
        a = s + 17
        if ON[a + 64] and B[a] == -PAWN then consider(a) end
    end

    local kn = by * KNIGHT
    for i = 1, 8 do
        local t = s + KNIGHT_D[i]
        if ON[t + 64] and B[t] == kn then consider(t) end
    end

    for i = 1, 4 do
        local d = BISHOP_D[i]
        local t = s + d
        while ON[t + 64] do
            local p = B[t]
            if p ~= 0 then
                if p == by * BISHOP or p == by * QUEEN then consider(t) end
                break
            end
            t = t + d
        end
    end

    for i = 1, 4 do
        local d = ROOK_D[i]
        local t = s + d
        while ON[t + 64] do
            local p = B[t]
            if p ~= 0 then
                if p == by * ROOK or p == by * QUEEN then consider(t) end
                break
            end
            t = t + d
        end
    end

    local king = by * KING
    for i = 1, 8 do
        local t = s + KING_D[i]
        if ON[t + 64] and B[t] == king then consider(t) end
    end
    return best
end

local function generate(E, capsOnly)
    local B = E.board
    local moves, n = {}, 0
    local side = E.side
    local enemy = -side
    local ep = E.ep
    local step = side * 16
    local startRank = side == WHITE and 1 or 6
    local promoRank = side == WHITE and 7 or 0

    for r = 0, 7 do
        local base = r * 16
        for f = 0, 7 do
            local s = base + f
            local p = B[s]
            if p * side > 0 then
                local t = p > 0 and p or -p
                if t == PAWN then
                    local one = s + step
                    if B[one] == 0 then
                        if rshift(one, 4) == promoRank then
                            for i = 1, 4 do n = n + 1; moves[n] = encMove(s, one, PROMOS[i], 0) end
                        elseif not capsOnly then
                            n = n + 1; moves[n] = encMove(s, one, 0, 0)
                            if r == startRank then
                                local two = one + step
                                if B[two] == 0 then n = n + 1; moves[n] = encMove(s, two, 0, FLAG_DOUBLE) end
                            end
                        end
                    end
                    for k = -1, 1, 2 do
                        local c = one + k
                        if ON[c + 64] then
                            local q = B[c]
                            if q * side < 0 then
                                if rshift(c, 4) == promoRank then
                                    for i = 1, 4 do n = n + 1; moves[n] = encMove(s, c, PROMOS[i], FLAG_CAPTURE) end
                                else
                                    n = n + 1; moves[n] = encMove(s, c, 0, FLAG_CAPTURE)
                                end
                            elseif q == 0 and c == ep then
                                n = n + 1; moves[n] = encMove(s, c, 0, FLAG_CAPTURE + FLAG_EP)
                            end
                        end
                    end
                elseif t == KNIGHT then
                    for i = 1, 8 do
                        local to = s + KNIGHT_D[i]
                        if ON[to + 64] then
                            local q = B[to]
                            if q == 0 then
                                if not capsOnly then n = n + 1; moves[n] = encMove(s, to, 0, 0) end
                            elseif q * side < 0 then
                                n = n + 1; moves[n] = encMove(s, to, 0, FLAG_CAPTURE)
                            end
                        end
                    end
                elseif t == KING then
                    for i = 1, 8 do
                        local to = s + KING_D[i]
                        if ON[to + 64] then
                            local q = B[to]
                            if q == 0 then
                                if not capsOnly then n = n + 1; moves[n] = encMove(s, to, 0, 0) end
                            elseif q * side < 0 then
                                n = n + 1; moves[n] = encMove(s, to, 0, FLAG_CAPTURE)
                            end
                        end
                    end
                    local cr = E.castle
                    if not capsOnly and cr ~= 0 then
                        if side == WHITE and s == 4 then
                            if band(cr, 1) ~= 0 and B[5] == 0 and B[6] == 0 and B[7] == ROOK
                                and not isAttacked(E, 4, enemy) and not isAttacked(E, 5, enemy) and not isAttacked(E, 6, enemy) then
                                n = n + 1; moves[n] = encMove(4, 6, 0, FLAG_CASTLE)
                            end
                            if band(cr, 2) ~= 0 and B[3] == 0 and B[2] == 0 and B[1] == 0 and B[0] == ROOK
                                and not isAttacked(E, 4, enemy) and not isAttacked(E, 3, enemy) and not isAttacked(E, 2, enemy) then
                                n = n + 1; moves[n] = encMove(4, 2, 0, FLAG_CASTLE)
                            end
                        elseif side == BLACK and s == 116 then
                            if band(cr, 4) ~= 0 and B[117] == 0 and B[118] == 0 and B[119] == -ROOK
                                and not isAttacked(E, 116, enemy) and not isAttacked(E, 117, enemy) and not isAttacked(E, 118, enemy) then
                                n = n + 1; moves[n] = encMove(116, 118, 0, FLAG_CASTLE)
                            end
                            if band(cr, 8) ~= 0 and B[115] == 0 and B[114] == 0 and B[113] == 0 and B[112] == -ROOK
                                and not isAttacked(E, 116, enemy) and not isAttacked(E, 115, enemy) and not isAttacked(E, 114, enemy) then
                                n = n + 1; moves[n] = encMove(116, 114, 0, FLAG_CASTLE)
                            end
                        end
                    end
                else
                    local deltas = (t == BISHOP) and BISHOP_D or (t == ROOK) and ROOK_D or KING_D
                    local stop = (t == QUEEN) and 8 or 4
                    for i = 1, stop do
                        local d = deltas[i]
                        local to = s + d
                        while ON[to + 64] do
                            local q = B[to]
                            if q == 0 then
                                if not capsOnly then n = n + 1; moves[n] = encMove(s, to, 0, 0) end
                            else
                                if q * side < 0 then n = n + 1; moves[n] = encMove(s, to, 0, FLAG_CAPTURE) end
                                break
                            end
                            to = to + d
                        end
                    end
                end
            end
        end
    end
    return moves
end

local function restore(E, S)
    local B = E.board
    local rf = S.rookFrom
    if rf then
        B[rf] = B[S.rookTo]
        B[S.rookTo] = 0
    end
    B[S.to] = 0
    B[S.capSq] = S.captured
    B[S.from] = S.piece
    E.castle = S.castle
    E.ep = S.ep
    E.half = S.half
    E.h1 = S.h1
    E.h2 = S.h2
    E.mg = S.mg
    E.eg = S.eg
    E.phase = S.phase
    E.npmW = S.npmW
    E.npmB = S.npmB
    E.kingW = S.kingW
    E.kingB = S.kingB
    E.side = S.side
end

local function makeMove(E, m, ply)
    local B = E.board
    local from = band(m, 127)
    local to = band(rshift(m, 7), 127)
    local promo = band(rshift(m, 14), 7)
    local flags = band(rshift(m, 17), 15)
    local piece = B[from]
    if piece == 0 then return false end
    local mover = E.side
    local capSq = to
    if band(flags, FLAG_EP) ~= 0 then capSq = to - mover * 16 end
    local captured = B[capSq]
    if captured == -mover * KING then return false end

    local S = E.stack[ply]
    if not S then S = {}; E.stack[ply] = S end
    S.from, S.to, S.piece, S.captured, S.capSq = from, to, piece, captured, capSq
    S.castle, S.ep, S.half, S.h1, S.h2 = E.castle, E.ep, E.half, E.h1, E.h2
    S.mg, S.eg, S.phase, S.npmW, S.npmB = E.mg, E.eg, E.phase, E.npmW, E.npmB
    S.kingW, S.kingB, S.side = E.kingW, E.kingB, E.side
    S.rookFrom, S.rookTo = nil, nil

    local h1, h2 = E.h1, E.h2
    local ep = E.ep
    if ep >= 0 and epCapturable(B, ep, mover) then
        local fi = band(ep, 15) + 1
        h1 = bxor(h1, ZE1[fi]); h2 = bxor(h2, ZE2[fi])
    end
    local c = E.castle
    h1 = bxor(h1, ZC1[c + 1]); h2 = bxor(h2, ZC2[c + 1])

    local mg, eg = E.mg, E.eg
    local pi = piece + 7
    h1 = bxor(h1, ZP1[pi][from + 1]); h2 = bxor(h2, ZP2[pi][from + 1])
    mg = mg - MGT[pi][from]; eg = eg - EGT[pi][from]

    if captured ~= 0 then
        local ci = captured + 7
        h1 = bxor(h1, ZP1[ci][capSq + 1]); h2 = bxor(h2, ZP2[ci][capSq + 1])
        mg = mg - MGT[ci][capSq]; eg = eg - EGT[ci][capSq]
        local ac = captured > 0 and captured or -captured
        E.phase = E.phase - PHASE_W[ac]
        if ac ~= PAWN then
            if captured > 0 then E.npmW = E.npmW - VAL[ac] else E.npmB = E.npmB - VAL[ac] end
        end
        B[capSq] = 0
    end
    B[from] = 0

    local placed = piece
    if promo ~= 0 then
        placed = mover * promo
        E.phase = E.phase + PHASE_W[promo]
        if mover == WHITE then E.npmW = E.npmW + VAL[promo] else E.npmB = E.npmB + VAL[promo] end
    end
    B[to] = placed
    local pli = placed + 7
    h1 = bxor(h1, ZP1[pli][to + 1]); h2 = bxor(h2, ZP2[pli][to + 1])
    mg = mg + MGT[pli][to]; eg = eg + EGT[pli][to]

    if piece == KING then E.kingW = to elseif piece == -KING then E.kingB = to end

    if band(flags, FLAG_CASTLE) ~= 0 then
        local rf, rt
        if to == 6 then rf, rt = 7, 5
        elseif to == 2 then rf, rt = 0, 3
        elseif to == 118 then rf, rt = 119, 117
        else rf, rt = 112, 115 end
        local rook = B[rf]
        B[rf] = 0
        B[rt] = rook
        S.rookFrom, S.rookTo = rf, rt
        local ri = rook + 7
        h1 = bxor(h1, ZP1[ri][rf + 1]); h1 = bxor(h1, ZP1[ri][rt + 1])
        h2 = bxor(h2, ZP2[ri][rf + 1]); h2 = bxor(h2, ZP2[ri][rt + 1])
        mg = mg - MGT[ri][rf] + MGT[ri][rt]
        eg = eg - EGT[ri][rf] + EGT[ri][rt]
    end

    c = band(c, CASTLE_CLEAR[from], CASTLE_CLEAR[to])
    E.castle = c
    h1 = bxor(h1, ZC1[c + 1]); h2 = bxor(h2, ZC2[c + 1])

    if band(flags, FLAG_DOUBLE) ~= 0 then
        ep = rshift(from + to, 1)
    else
        ep = -1
    end
    E.ep = ep
    if ep >= 0 and epCapturable(B, ep, -mover) then
        local fi = band(ep, 15) + 1
        h1 = bxor(h1, ZE1[fi]); h2 = bxor(h2, ZE2[fi])
    end
    h1 = bxor(h1, ZS1); h2 = bxor(h2, ZS2)

    if piece == PAWN or piece == -PAWN or captured ~= 0 then E.half = 0 else E.half = E.half + 1 end
    E.mg, E.eg = mg, eg
    E.h1, E.h2 = h1, h2
    E.side = -mover

    local ks = (mover == WHITE) and E.kingW or E.kingB
    if isAttacked(E, ks, -mover) then
        restore(E, S)
        return false
    end
    local n = E.repN + 1
    E.repN = n
    E.rep1[n], E.rep2[n] = h1, h2
    return true
end

local function unmakeMove(E, m, ply)
    restore(E, E.stack[ply])
    E.repN = E.repN - 1
end

local seeGain, seeSq, seeOld = {}, {}, {}
local function see(E, m)
    local B = E.board
    local from, to = band(m, 127), band(rshift(m, 7), 127)
    local flags, promo = band(rshift(m, 17), 15), band(rshift(m, 14), 7)
    local moving = B[from]
    if moving == 0 then return 0 end

    local side = moving > 0 and WHITE or BLACK
    local capSq = band(flags, FLAG_EP) ~= 0 and (to - side * 16) or to
    local captured = B[capSq]
    local gain0 = captured ~= 0 and VAL[abs(captured)] or 0
    if promo ~= 0 then gain0 = gain0 + VAL[promo] - VAL[PAWN] end
    if gain0 == 0 and promo == 0 then return 0 end

    local oldFrom, oldTo, oldCap = B[from], B[to], B[capSq]
    local placed = promo ~= 0 and side * promo or moving
    B[from] = 0
    if capSq ~= to then B[capSq] = 0 end
    B[to] = placed

    seeGain[1] = gain0
    local depth, occupantValue, changed = 0, VAL[abs(placed)], 0
    side = -side
    while depth < 30 do
        local attacker = nearestAttacker(B, to, side)
        if attacker < 0 then break end
        depth = depth + 1
        seeGain[depth + 1] = occupantValue - seeGain[depth]
        if mmax(-seeGain[depth], seeGain[depth + 1]) < 0 then
            depth = depth - 1
            break
        end
        local p = B[attacker]
        local promoted = abs(p) == PAWN and rshift(to, 4) == (side == WHITE and 7 or 0)
        changed = changed + 1
        seeSq[changed], seeOld[changed] = attacker, p
        B[attacker] = 0
        B[to] = promoted and side * QUEEN or p
        if promoted then
            seeGain[depth + 1] = seeGain[depth + 1] + VAL[QUEEN] - VAL[PAWN]
        end
        occupantValue = promoted and VAL[QUEEN] or VAL[abs(p)]
        side = -side
    end

    while depth > 0 do
        seeGain[depth] = -mmax(-seeGain[depth], seeGain[depth + 1])
        depth = depth - 1
    end

    for i = changed, 1, -1 do B[seeSq[i]] = seeOld[i] end
    B[from], B[to] = oldFrom, oldTo
    if capSq ~= to then B[capSq] = oldCap end
    return seeGain[1]
end

local FORK_UNIT  = {0, 10, 34, 38, 55, 78, 0}
local PIN_UNIT   = {0, 0, 24, 26, 34, 46, 0}
local HANG_FRAC  = 0.34
local CHECK_MULT = 46

local function pieceIsLoose(E, sq, pieceSide)
    local B = E.board
    local atk = nearestAttacker(B, sq, -pieceSide)
    if atk < 0 then return false end
    local def = nearestAttacker(B, sq, pieceSide)
    local attackerVal = VAL[abs(B[atk])]
    local pieceVal = VAL[abs(B[sq])]
    if def < 0 then return true end
    return attackerVal < pieceVal
end

local IDENTITY = {
    Att = 1.28,
    Safe = 1.08,
    Mob = 1.08,
    Pwn = 1.05,
    Tac = 1.25,
    Contempt = 18,
    Center = 9,
    LMR = 1.0,
    Hang = 0,
}
G.Identity = IDENTITY

local PASS_MG = {0, 6, 12, 22, 38, 64, 108, 0}
local PASS_EG = {0, 10, 20, 42, 74, 126, 198, 0}
local THREAT  = {0, 26, 26, 46, 64, 0}
local ATK_MULT   = {0, 0, 50, 75, 88, 94, 97, 99, 100}
local FLIGHT_MULT = {170, 142, 120, 106, 100, 100, 100, 100, 100}
local TEMPO = 12
local LAZY  = 700

local fileW, fileB, maxRB, minRW = {}, {}, {}, {}
local LW = {{}, {}, {}, {}, {}, {}}
local LB = {{}, {}, {}, {}, {}, {}}
local CW = {0, 0, 0, 0, 0, 0}
local CB = {0, 0, 0, 0, 0, 0}
local pAtkW, pAtkB, zoneW, zoneB = {}, {}, {}, {}
local evalStamp = 0

local function kdist(a, b)
    local dr = abs(rshift(a, 4) - rshift(b, 4))
    local df = abs(band(a, 15) - band(b, 15))
    return dr > df and dr or df
end

local function kingFlightSquares(E, kingSq, kingSide)
    local B = E.board
    local enemy = -kingSide
    local n = 0
    for i = 1, 8 do
        local t = kingSq + KING_D[i]
        if ON[t + 64] then
            local q = B[t]
            if q * kingSide <= 0 and not isAttacked(E, t, enemy) then n = n + 1 end
        end
    end
    return n
end

local function hangingTerm(E)
    local score = 0
    for t = 2, 5 do
        for i = 1, CW[t] do
            local s = LW[t][i]
            if pieceIsLoose(E, s, WHITE) then score = score - floor(VAL[t] * HANG_FRAC) end
        end
        for i = 1, CB[t] do
            local s = LB[t][i]
            if pieceIsLoose(E, s, BLACK) then score = score + floor(VAL[t] * HANG_FRAC) end
        end
    end
    return score
end

local function evalSide(E, B, side, L, C, ownFile, enExt, pAtkEn, zoneEn, stamp, ownK, enK, st)
    local mg, eg, aw, an = 0, 0, 0, 0
    local mob, pw, safe, tac = st.Mob, st.Pwn, st.Safe, st.Tac
    local pawn = side * PAWN
    local fwd = side * 16
    local enemyKingFile = band(enK, 15)

    for i = 1, C[1] do
        local s = L[1][i]
        local f, r = band(s, 15), rshift(s, 4)
        local fi = f + 2
        local rr = (side == WHITE) and r or 7 - r
        if ownFile[fi - 1] == 0 and ownFile[fi + 1] == 0 then
            mg = mg - 10 * pw; eg = eg - 16 * pw
        end
        local passed
        if side == WHITE then
            passed = enExt[fi - 1] <= r and enExt[fi] <= r and enExt[fi + 1] <= r
        else
            passed = enExt[fi - 1] >= r and enExt[fi] >= r and enExt[fi + 1] >= r
        end
        if passed then
            local bm, be = PASS_MG[rr + 1], PASS_EG[rr + 1]
            local stop = s + fwd
            if (B[stop] or 0) ~= 0 then bm = bm * 0.5; be = be * 0.5 end
            if rr >= 2 then
                be = be + (kdist(enK, stop) * 4 - kdist(ownK, stop) * 2) * rr * 0.5
            end
            mg = mg + bm * pw; eg = eg + be * pw
        end
        if B[s - fwd - 1] == pawn or B[s - fwd + 1] == pawn or B[s - 1] == pawn or B[s + 1] == pawn then
            mg = mg + (3 + rr * 2) * pw
            eg = eg + (5 + rr * 3) * pw
        end

        if rr >= 3 and abs(f - enemyKingFile) <= 1 then
            mg = mg + (rr - 2) * 9 * tac
        end
        for k = -1, 1, 2 do
            local t = s + fwd + k
            if ON[t + 64] then
                local q = B[t]
                if q * side < 0 then
                    local a = q > 0 and q or -q
                    if a > 1 and a < 6 then mg = mg + THREAT[a]; eg = eg + THREAT[a] end
                end
            end
        end
    end
    for fi = 2, 9 do
        local c = ownFile[fi]
        if c > 1 then
            mg = mg - (c - 1) * 10 * pw
            eg = eg - (c - 1) * 22 * pw
        end
    end

    for i = 1, C[2] do
        local s = L[2][i]
        local cnt, hit = 0, false
        local forkHits, forkVal = 0, 0
        for k = 1, 8 do
            local t = s + KNIGHT_D[k]
            if ON[t + 64] then
                local q = B[t]
                if q * side <= 0 and pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                if zoneEn[t] == stamp then hit = true end
                if q * side < 0 then
                    forkHits = forkHits + 1
                    forkVal = forkVal + FORK_UNIT[abs(q)]
                end
            end
        end
        mg = mg + (cnt - 4) * 4 * mob
        eg = eg + (cnt - 4) * 4 * mob
        if hit then aw = aw + 20; an = an + 1 end
        if forkHits >= 2 then
            mg = mg + forkVal * tac; eg = eg + forkVal * 0.6 * tac
        end
        local rr = (side == WHITE) and rshift(s, 4) or 7 - rshift(s, 4)
        local supported = B[s - fwd - 1] == pawn or B[s - fwd + 1] == pawn
        local enemyPawn = -side * PAWN
        local challenged = B[s + side * 16 - 1] == enemyPawn or B[s + side * 16 + 1] == enemyPawn
        if rr >= 4 and supported and not challenged then
            mg = mg + 20 * tac
            eg = eg + 12 * tac
            local f = band(s, 15)
            if f >= 2 and f <= 5 then mg = mg + 8 * tac end
        elseif rr >= 3 and supported then
            mg = mg + 8 * tac
        end
    end

    for i = 1, C[3] do
        local s = L[3][i]
        local cnt, hit = 0, false
        local forkHits, forkVal = 0, 0
        for k = 1, 4 do
            local d = BISHOP_D[k]
            local t = s + d
            while ON[t + 64] do
                local q = B[t]
                if zoneEn[t] == stamp then hit = true end
                if q == 0 then
                    if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                else
                    if q * side < 0 then
                        if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                        forkHits = forkHits + 1
                        forkVal = forkVal + FORK_UNIT[abs(q)]
                        local blockerVal = VAL[abs(q)]
                        local t2 = t + d
                        while ON[t2 + 64] do
                            local q2 = B[t2]
                            if q2 ~= 0 then
                                if q2 * side < 0 then
                                    if abs(q2) == KING then
                                        mg = mg + PIN_UNIT[BISHOP] * 1.6 * tac; eg = eg + PIN_UNIT[BISHOP] * 1.2 * tac
                                    elseif VAL[abs(q2)] > blockerVal then
                                        mg = mg + PIN_UNIT[BISHOP] * tac; eg = eg + PIN_UNIT[BISHOP] * 0.8 * tac
                                    end
                                end
                                break
                            end
                            t2 = t2 + d
                        end
                    end
                    break
                end
                t = t + d
            end
        end
        mg = mg + (cnt - 5) * 5 * mob
        eg = eg + (cnt - 5) * 5 * mob
        if hit then aw = aw + 20; an = an + 1 end
        if forkHits >= 2 then
            mg = mg + forkVal * tac; eg = eg + forkVal * 0.6 * tac
        end
    end
    if C[3] >= 2 then mg = mg + 32; eg = eg + 52 end

    for i = 1, C[4] do
        local s = L[4][i]
        local f, r = band(s, 15), rshift(s, 4)
        local cnt, hit = 0, false
        local forkHits, forkVal = 0, 0
        for k = 1, 4 do
            local d = ROOK_D[k]
            local t = s + d
            while ON[t + 64] do
                local q = B[t]
                if zoneEn[t] == stamp then hit = true end
                if q == 0 then
                    if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                else
                    if q * side < 0 then
                        if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                        forkHits = forkHits + 1
                        forkVal = forkVal + FORK_UNIT[abs(q)]
                        local blockerVal = VAL[abs(q)]
                        local t2 = t + d
                        while ON[t2 + 64] do
                            local q2 = B[t2]
                            if q2 ~= 0 then
                                if q2 * side < 0 then
                                    if abs(q2) == KING then
                                        mg = mg + PIN_UNIT[ROOK] * 1.6 * tac; eg = eg + PIN_UNIT[ROOK] * 1.2 * tac
                                    elseif VAL[abs(q2)] > blockerVal then
                                        mg = mg + PIN_UNIT[ROOK] * tac; eg = eg + PIN_UNIT[ROOK] * 0.8 * tac
                                    end
                                end
                                break
                            end
                            t2 = t2 + d
                        end
                    end
                    break
                end
                t = t + d
            end
        end
        mg = mg + (cnt - 5) * 2 * mob
        eg = eg + (cnt - 5) * 4 * mob
        if hit then aw = aw + 40; an = an + 1 end
        if forkHits >= 2 then
            mg = mg + forkVal * tac; eg = eg + forkVal * 0.6 * tac
        end
        if ownFile[f + 2] == 0 then
            if enExt == maxRB then
                if maxRB[f + 2] < 0 then mg = mg + 24; eg = eg + 14 else mg = mg + 11; eg = eg + 8 end
            else
                if minRW[f + 2] > 7 then mg = mg + 24; eg = eg + 14 else mg = mg + 11; eg = eg + 8 end
            end
        end
        local rr = (side == WHITE) and r or 7 - r
        if rr == 6 then mg = mg + 10; eg = eg + 22 end

        local connected = false
        for k = 1, 4 do
            local d = ROOK_D[k]
            local t = s + d
            while ON[t + 64] do
                local q = B[t]
                if q ~= 0 then
                    if q == side * ROOK then connected = true end
                    break
                end
                t = t + d
            end
            if connected then break end
        end
        if connected then mg = mg + 12; eg = eg + 18 end
    end

    for i = 1, C[5] do
        local s = L[5][i]
        local cnt, hit = 0, false
        local forkHits, forkVal = 0, 0
        for k = 1, 8 do
            local d = KING_D[k]
            local t = s + d
            while ON[t + 64] do
                local q = B[t]
                if zoneEn[t] == stamp then hit = true end
                if q == 0 then
                    if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                else
                    if q * side < 0 then
                        if pAtkEn[t] ~= stamp then cnt = cnt + 1 end
                        forkHits = forkHits + 1
                        forkVal = forkVal + FORK_UNIT[abs(q)]
                        local blockerVal = VAL[abs(q)]
                        local t2 = t + d
                        while ON[t2 + 64] do
                            local q2 = B[t2]
                            if q2 ~= 0 then
                                if q2 * side < 0 then
                                    if abs(q2) == KING then
                                        mg = mg + PIN_UNIT[QUEEN] * 1.6 * tac; eg = eg + PIN_UNIT[QUEEN] * 1.2 * tac
                                    elseif VAL[abs(q2)] > blockerVal then
                                        mg = mg + PIN_UNIT[QUEEN] * tac; eg = eg + PIN_UNIT[QUEEN] * 0.8 * tac
                                    end
                                end
                                break
                            end
                            t2 = t2 + d
                        end
                    end
                    break
                end
                t = t + d
            end
        end
        mg = mg + (cnt - 10) * 1 * mob
        eg = eg + (cnt - 10) * 2 * mob
        if hit then aw = aw + 80; an = an + 1 end
        if forkHits >= 2 then
            mg = mg + forkVal * tac * 0.8; eg = eg + forkVal * 0.5 * tac
        end
    end

    local kf = band(ownK, 15)
    local sh = 0
    for df = -1, 1 do
        local f = kf + df
        if f >= 0 and f <= 7 then
            local sq1 = ownK + fwd + df
            if B[sq1] == pawn then
                sh = sh + 10
            elseif B[sq1 + fwd] == pawn then
                sh = sh + 5
            else
                sh = sh - 12
                if ownFile[f + 2] == 0 then sh = sh - 10 end
            end
        end
    end
    mg = mg + sh * safe
    return mg, eg, aw, an
end

local function dangerOf(aw, an, enemyQueens, att, flight)
    local fm = FLIGHT_MULT[mmin(flight, 8) + 1] / 100
    if an < 2 then
        if an == 1 and flight <= 1 then
            return aw * 0.55 * att * fm
        end
        return 0
    end
    local d = aw * ATK_MULT[mmin(an, 8) + 1] / 100
    if enemyQueens == 0 then d = d * 0.55 end
    return d * att * fm
end

local function developmentTerm(E)
    if E.phase < 12 then return 0 end
    local B = E.board
    local w, b = 0, 0

    if B[1] == KNIGHT then w = w - 10 end
    if B[6] == KNIGHT then w = w - 10 end
    if B[2] == BISHOP then w = w - 9 end
    if B[5] == BISHOP then w = w - 9 end
    if B[113] == -KNIGHT then b = b - 10 end
    if B[118] == -KNIGHT then b = b - 10 end
    if B[114] == -BISHOP then b = b - 9 end
    if B[117] == -BISHOP then b = b - 9 end

    if E.kingW == 2 or E.kingW == 6 then w = w + 14 end
    if E.kingB == 114 or E.kingB == 118 then b = b + 14 end
    return w - b
end

local function evaluate(E)
    local B = E.board
    evalStamp = evalStamp + 1
    local stamp = evalStamp
    for i = 1, 10 do
        fileW[i], fileB[i] = 0, 0
        maxRB[i], minRW[i] = -1, 8
    end
    for t = 1, 6 do CW[t] = 0; CB[t] = 0 end

    for r = 0, 7 do
        local base = r * 16
        for f = 0, 7 do
            local s = base + f
            local p = B[s]
            if p > 0 then
                local n = CW[p] + 1
                CW[p] = n
                LW[p][n] = s
                if p == PAWN then
                    local fi = f + 2
                    fileW[fi] = fileW[fi] + 1
                    if r < minRW[fi] then minRW[fi] = r end
                    pAtkW[s + 15] = stamp; pAtkW[s + 17] = stamp
                end
            elseif p < 0 then
                local t = -p
                local n = CB[t] + 1
                CB[t] = n
                LB[t][n] = s
                if t == PAWN then
                    local fi = f + 2
                    fileB[fi] = fileB[fi] + 1
                    if r > maxRB[fi] then maxRB[fi] = r end
                    pAtkB[s - 15] = stamp; pAtkB[s - 17] = stamp
                end
            end
        end
    end

    local npmW, npmB = E.npmW, E.npmB

    local wk, bk = E.kingW, E.kingB
    zoneW[wk] = stamp
    zoneB[bk] = stamp
    for i = 1, 8 do
        zoneW[wk + KING_D[i]] = stamp
        zoneB[bk + KING_D[i]] = stamp
    end
    for d = -1, 1 do
        zoneW[wk + 32 + d] = stamp
        zoneB[bk - 32 + d] = stamp
    end

    local st = IDENTITY
    local wmg, weg, waw, wan = evalSide(E, B, WHITE, LW, CW, fileW, maxRB, pAtkB, zoneB, stamp, wk, bk, st)
    local bmg, beg, baw, ban = evalSide(E, B, BLACK, LB, CB, fileB, minRW, pAtkW, zoneW, stamp, bk, wk, st)

    local development = developmentTerm(E)
    local mg = E.mg + wmg - bmg + development
    local eg = E.eg + weg - beg + floor(development * 0.35)

    local wkFlight = ban > 0 and kingFlightSquares(E, wk, WHITE) or 8
    local bkFlight = wan > 0 and kingFlightSquares(E, bk, BLACK) or 8

    local att = st.Att
    local dW = dangerOf(baw, ban, CB[5], att, wkFlight)
    local dB = dangerOf(waw, wan, CW[5], att, bkFlight)
    mg = mg - dW + dB
    eg = eg - dW * 0.25 + dB * 0.25
    mg = mg + (dB - dW) * 0.10

    if IDENTITY.Hang ~= 0 then mg = mg + hangingTerm(E) * IDENTITY.Hang end

    local ph = E.phase
    if ph > 24 then ph = 24 end
    local score = floor((mg * ph + eg * (24 - ph)) / 24)
    score = score + E.side * TEMPO

    if npmW - npmB >= 450 and npmB == 0 and CB[1] == 0 then
        local f, r = band(bk, 15), rshift(bk, 4)
        local cd = mmax(3 - f, f - 4) + mmax(3 - r, r - 4)
        score = score + cd * 10 + (14 - kdist(wk, bk)) * 4
    elseif npmB - npmW >= 450 and npmW == 0 and CW[1] == 0 then
        local f, r = band(wk, 15), rshift(wk, 4)
        local cd = mmax(3 - f, f - 4) + mmax(3 - r, r - 4)
        score = score - (cd * 10 + (14 - kdist(wk, bk)) * 4)
    elseif score > 0 and CW[1] == 0 and npmW - npmB <= 350 then
        score = floor(score / 2)
    elseif score < 0 and CB[1] == 0 and npmB - npmW <= 350 then
        score = -floor(-score / 2)
    end
    return E.side * score
end

local function staticEval(E, alpha, beta)
    local ph = E.phase
    if ph > 24 then ph = 24 end
    local quick = E.side * floor((E.mg * ph + E.eg * (24 - ph)) / 24)
    if quick + LAZY <= alpha or quick - LAZY >= beta then return quick end
    return evaluate(E)
end

local function newTT(bits)
    local size = bit.lshift(1, bits)
    return {
        k1 = table.create(size, -1), k2 = table.create(size, -1),
        mv = table.create(size, 0), dp = table.create(size, 0),
        bd = table.create(size, 0), sc = table.create(size, 0),
        gn = table.create(size, 0),
        mask = size - 1, bits = bits,
    }
end
G.HashBits = mmax(14, mmin(19, floor(tonumber(G.HashBits) or 18)))
G.TT = (G.TT and G.TT.k1 and G.TT.bits == G.HashBits) and G.TT or newTT(G.HashBits)

local function ttStore(E, depth, score, bound, move, ply)
    local tt = E.tt
    local key1, key2 = ttKeys(E)
    local idx = band(key1, tt.mask) + 1
    local same = tt.k1[idx] == key1 and tt.k2[idx] == key2
    local old = tt.dp[idx]
    local replace
    if same then
        replace = depth >= old - 2 or bound == 0
    else
        replace = tt.gn[idx] ~= G.SearchId or depth >= old
    end
    if replace then
        if score > MATE - 1000 then score = score + ply
        elseif score < -MATE + 1000 then score = score - ply end
        if move == 0 and same then move = tt.mv[idx] end
        tt.k1[idx], tt.k2[idx] = key1, key2
        tt.mv[idx], tt.dp[idx], tt.bd[idx], tt.sc[idx], tt.gn[idx] = move, depth, bound, score, G.SearchId
    elseif same and move ~= 0 and tt.mv[idx] == 0 then
        tt.mv[idx] = move
    end
end

local LMRT = {}
for d = 1, 64 do
    LMRT[d] = {}
    for i = 1, 64 do
        LMRT[d][i] = floor(0.7 + mlog(d) * mlog(i) / 2.65)
    end
end

local function touch(E)
    if E.abort then return false end

    local n = E.nodes + 1
    E.nodes = n
    if n >= E.nodeLimit then
        E.abort = true
        return false
    end

    local every = E.yieldEvery or 32
    if n % every == 0 then
        -- Cancellation and deadline checks happen at every small batch, not
        -- only after hundreds of nodes. This lets stale searches stop quickly.
        if E.cancel then
            local ok, shouldCancel = pcall(E.cancel)
            if not ok or shouldCancel then
                E.abort = true
                E.cancelled = true
                return false
            end
        end

        local now = clock()
        if now >= E.deadline then
            E.abort = true
            return false
        end

        if E.sliceProvider then
            local ok, dynamicSlice = pcall(E.sliceProvider)
            if ok and type(dynamicSlice) == "number" then
                E.slice = math.clamp(dynamicSlice, 0.001, 0.012)
            end
        end

        local elapsed = now - E.lastYield
        if elapsed > (E.peakSlice or 0) then
            E.peakSlice = elapsed
        end

        if elapsed >= E.slice then
            E.yieldCount = (E.yieldCount or 0) + 1
            yield()
            E.lastYield = clock()
        end
    end

    return true
end

local function drawScore(E, ply)
    local c = IDENTITY.Contempt
    if ply % 2 == 0 then return -c end
    return c
end

local function isRepetition(E)
    local n = E.repN
    local lim = E.half
    if lim > n - 1 then lim = n - 1 end
    local stop = n - lim
    local h1, h2 = E.h1, E.h2
    local r1, r2 = E.rep1, E.rep2
    local i, matches = n - 2, 0
    local rootN = E.rootN or n
    while i >= stop and i >= 1 do
        if r1[i] == h1 and r2[i] == h2 then
            if i > rootN then return true end
            matches = matches + 1
            if matches >= 2 then return true end
        end
        i = i - 2
    end
    return false
end

local function updateHistory(history, k, bonus)
    local h = history[k] or 0
    history[k] = h + bonus - floor(h * abs(bonus) / 16384)
end

local function addHist(E, k, b)
    updateHistory(E.history, k, b)
end

local function addCaptureHist(E, k, b)
    updateHistory(E.captureHistory, k, b)
end

local function pick(moves, scores, i, n)
    local best, bs = i, scores[i]
    for j = i + 1, n do
        if scores[j] > bs then best = j; bs = scores[j] end
    end
    if best ~= i then
        moves[i], moves[best] = moves[best], moves[i]
        scores[i], scores[best] = scores[best], scores[i]
    end
end

local function moveScore(E, m, ply, ttMove)
    if m == ttMove and m ~= 0 then return 9000000 end
    local B = E.board
    local from, to = band(m, 127), band(rshift(m, 7), 127)
    local flags, promo = band(rshift(m, 17), 15), band(rshift(m, 14), 7)
    local piece = B[from]
    local pt = abs(piece)

    if promo ~= 0 then
        local bonus = promo == QUEEN and 1950000 or 1850000
        if band(flags, FLAG_CAPTURE) ~= 0 then
            local victim = band(flags, FLAG_EP) ~= 0 and PAWN or abs(B[to])
            return bonus + VAL[victim] * 10
        end
        return bonus
    end

    if band(flags, FLAG_CAPTURE) ~= 0 then
        local victim = band(flags, FLAG_EP) ~= 0 and PAWN or abs(B[to])
        local exchange = see(E, m)
        local captureKey = (piece + 7) * 128 + to
        local captureBonus = E.captureHistory[captureKey] or 0
        if exchange >= 0 then
            return 2000000 + VAL[victim] * 10 - pt + captureBonus
        end
        return -1000000 + exchange + captureBonus
    end

    local k = E.killers[ply]
    if k then
        if m == k[1] then return 900000 end
        if m == k[2] then return 800000 end
    end
    if ply > 0 then
        local prev = E.stack[ply - 1]
        if prev and prev.piece ~= 0 and E.counter[(prev.piece + 7) * 128 + prev.to] == m then
            return 700000
        end
    end

    local score = E.history[(piece + 7) * 128 + to] or 0
    local file = band(to, 15)
    if file >= 2 and file <= 5 then score = score + IDENTITY.Center end
    local enemyK = E.side == WHITE and E.kingB or E.kingW
    local distance = kdist(to, enemyK)
    if distance <= 3 then score = score + (4 - distance) * 4 end
    return score
end

local insufficientMaterial

local function hasLegalMove(E, ply)
    local moves = generate(E, false)
    for i = 1, #moves do
        local m = moves[i]
        if makeMove(E, m, ply) then
            unmakeMove(E, m, ply)
            return true
        end
    end
    return false
end

local function qsearch(E, alpha, beta, ply, qd)
    if not touch(E) then return 0 end
    E.qnodes = E.qnodes + 1

    local checked = inCheck(E, E.side)
    if insufficientMaterial and insufficientMaterial(E) then return 0 end
    if ply > 0 and (E.half >= 100 or isRepetition(E)) then
        if not hasLegalMove(E, ply) then
            return checked and (-MATE + ply) or 0
        end
        return drawScore(E, ply)
    end

    if ply >= MAX_PLY - 1 then
        if not hasLegalMove(E, ply) then
            return checked and (-MATE + ply) or 0
        end
        return evaluate(E)
    end

    local stand, best
    if checked then
        best = -INF
    else
        stand = staticEval(E, alpha, beta)
        if stand >= beta then return stand end
        if stand > alpha then alpha = stand end
        if qd >= E.maxQDepth then return stand end
        best = stand
    end

    -- Search quiet checking moves briefly, then use captures/promotions only.
    local includeChecks = not checked and qd <= 1 and stand + 200 >= alpha
    local moves = generate(E, not checked and not includeChecks)
    local n = #moves
    local scores = {}
    local B = E.board

    for i = 1, n do
        local m = moves[i]
        local flags = band(rshift(m, 17), 15)
        local promo = band(rshift(m, 14), 7)
        local sc = 0
        if band(flags, FLAG_CAPTURE) ~= 0 then
            local to = band(rshift(m, 7), 127)
            local victim = (band(flags, FLAG_EP) ~= 0) and PAWN or abs(B[to])
            local attacker = abs(B[band(m, 127)])
            sc = 1000000 + VAL[victim] * 10 - attacker
        elseif promo ~= 0 then
            sc = 900000 + VAL[promo]
        end
        scores[i] = sc
    end

    local legal = 0
    for i = 1, n do
        pick(moves, scores, i, n)
        local m = moves[i]
        local from, to = band(m, 127), band(rshift(m, 7), 127)
        local flags, promo = band(rshift(m, 17), 15), band(rshift(m, 14), 7)
        local isCapture = band(flags, FLAG_CAPTURE) ~= 0
        local pruneCapture = false

        if not checked and isCapture and promo == 0 then
            local victim = (band(flags, FLAG_EP) ~= 0) and PAWN or abs(B[to])
            if stand + VAL[victim] + 340 < alpha then pruneCapture = true end
            if see(E, m) < -120 then pruneCapture = true end
        end

        if makeMove(E, m, ply) then
            local givesCheck = inCheck(E, E.side)
            local include = checked or promo ~= 0
                or (isCapture and (not pruneCapture or givesCheck))
                or (includeChecks and givesCheck)

            if include then
                legal = legal + 1
                local score = -qsearch(E, -beta, -alpha, ply + 1, qd + 1)
                unmakeMove(E, m, ply)
                if E.abort then return 0 end

                if score > best then best = score end
                if score > alpha then
                    alpha = score
                    if alpha >= beta then return score end
                end
            else
                unmakeMove(E, m, ply)
            end
        end
    end

    if checked and legal == 0 then return -MATE + ply end
    return best
end

insufficientMaterial = function(E)
    -- Major-piece positions cannot be dead material; avoid scanning the board
    -- on the vast majority of search nodes.
    if E.phase > 2 then return false end
    local bishops, knights, minors = 0, 0, 0
    local bishopColor = nil
    for r = 0, 7 do
        for f = 0, 7 do
            local p = E.board[r * 16 + f]
            if p ~= 0 then
                local t = abs(p)
                if t == PAWN or t == ROOK or t == QUEEN then return false end
                if t == BISHOP then
                    bishops = bishops + 1
                    minors = minors + 1
                    local color = (r + f) % 2
                    if bishopColor == nil then bishopColor = color
                    elseif bishopColor ~= color then bishopColor = -1 end
                elseif t == KNIGHT then
                    knights = knights + 1
                    minors = minors + 1
                end
            end
        end
    end
    if minors <= 1 then return true end
    return knights == 0 and bishops > 0 and bishopColor ~= -1
end

local function negamax(E, depth, alpha, beta, ply, allowNull)
    if not touch(E) then return 0 end
    local isPV = beta - alpha > 1
    local checked = inCheck(E, E.side)

    if ply > 0 then
        if insufficientMaterial(E) then return 0 end
        if E.half >= 100 or isRepetition(E) then
            if not hasLegalMove(E, ply) then
                return checked and (-MATE + ply) or 0
            end
            return drawScore(E, ply)
        end
        local a2 = mmax(alpha, -MATE + ply)
        local b2 = mmin(beta, MATE - ply - 1)
        if a2 >= b2 then return a2 end
        alpha, beta = a2, b2
    end
    if ply >= MAX_PLY - 1 then
        if not hasLegalMove(E, ply) then
            return checked and (-MATE + ply) or 0
        end
        return evaluate(E)
    end
    if depth <= 0 then return qsearch(E, alpha, beta, ply, 0) end
    if checked then depth = depth + 1 end

    local alpha0 = alpha
    local nearRoot = ply <= 2
    local exTab = E.excl
    if not exTab then exTab = {}; E.excl = exTab end
    local ex = exTab[ply] or 0

    local tt = E.tt
    local key1, key2 = ttKeys(E)
    local idx = band(key1, tt.mask) + 1
    local ttMove, ttScore, ttDepth, ttBound = 0, 0, -1, 0
    if tt.k1[idx] == key1 and tt.k2[idx] == key2 then
        E.ttHits = (E.ttHits or 0) + 1
        ttMove, ttDepth, ttBound, ttScore = tt.mv[idx], tt.dp[idx], tt.bd[idx], tt.sc[idx]
        if ttScore > MATE - 1000 then ttScore = ttScore - ply
        elseif ttScore < -MATE + 1000 then ttScore = ttScore + ply end
        if not isPV and ex == 0 and ttDepth >= depth then
            if ttBound == 0 or (ttBound == 2 and ttScore >= beta) or (ttBound == 1 and ttScore <= alpha) then
                E.ttCutoffs = (E.ttCutoffs or 0) + 1
                return ttScore
            end
        end
    end

    local static = -INF
    if not checked then static = staticEval(E, alpha, beta) end
    E.evalStack[ply] = static
    local improving = false
    if not checked and ply >= 2 then
        local e2 = E.evalStack[ply - 2]
        improving = e2 ~= nil and e2 > -INF and static > e2
    end

    local side = E.side
    if not isPV and not checked and abs(beta) < MATE - 1000 then
        if depth <= 6 and static - 105 * depth + (improving and 0 or 20) >= beta then
            return static
        end
        if depth <= 2 and static + 250 * depth <= alpha then
            local q = qsearch(E, alpha, beta, ply, 0)
            if E.abort then return 0 end
            if q <= alpha then return q end
        end
        local npm = (side == WHITE) and E.npmW or E.npmB
        if allowNull and depth >= 3 and static >= beta and npm >= 900 then
            local R = 3 + floor(depth / 4) + mmin(2, floor((static - beta) / 200))
            local oldEp, oh1, oh2, ohalf = E.ep, E.h1, E.h2, E.half
            local sN = E.stack[ply]
            if not sN then sN = {}; E.stack[ply] = sN end
            sN.piece, sN.to = 0, 0
            if oldEp >= 0 and epCapturable(E.board, oldEp, side) then
                local fi = band(oldEp, 15) + 1
                E.h1 = bxor(E.h1, ZE1[fi]); E.h2 = bxor(E.h2, ZE2[fi])
            end
            E.ep = -1
            E.h1 = bxor(E.h1, ZS1); E.h2 = bxor(E.h2, ZS2)
            E.side = -side
            E.half = 0
            local score = -negamax(E, depth - 1 - R, -beta, -beta + 1, ply + 1, false)
            E.side = side
            E.ep = oldEp
            E.h1, E.h2, E.half = oh1, oh2, ohalf
            if E.abort then return 0 end
            if score >= beta then
                if score > MATE - 1000 then score = beta end
                if depth < 9 then return score end
                local v = negamax(E, depth - R, beta - 1, beta, ply, false)
                if E.abort then return 0 end
                if v >= beta then return score end
            end
        end
    end

    if isPV and ttMove == 0 and depth >= 5 then
        negamax(E, depth - 2, alpha, beta, ply, false)
        if E.abort then return 0 end
        if tt.k1[idx] == key1 and tt.k2[idx] == key2 then ttMove = tt.mv[idx] end
    end

    if not isPV and not checked and ex == 0 and ttMove == 0 and depth >= 7 then depth = depth - 1 end

    local moves = generate(E, false)
    local n = #moves
    local scores = {}
    for i = 1, n do scores[i] = moveScore(E, moves[i], ply, ttMove) end

    -- Forcing line: in check with exactly one legal reply -> look one ply deeper.
    if checked and ply < 36 then
        local cnt = 0
        for ci = 1, n do
            if makeMove(E, moves[ci], ply) then
                unmakeMove(E, moves[ci], ply)
                cnt = cnt + 1
                if cnt > 1 then break end
            end
        end
        if cnt == 1 then depth = depth + 1 end
    end

    local best, bestMove, legal = -INF, 0, 0
    local quiets, nq = {}, 0
    local B = E.board
    local recaptureSquare = -1
    if ply > 0 then
        local previousState = E.stack[ply - 1]
        if previousState and previousState.captured ~= 0 then
            recaptureSquare = previousState.to
        end
    end
    local lmpBase = nearRoot and 34 or 8
    local enemyK = (side == WHITE) and E.kingB or E.kingW

    for i = 1, n do
        pick(moves, scores, i, n)
        local m, sc = moves[i], scores[i]
        local flags, promo = band(rshift(m, 17), 15), band(rshift(m, 14), 7)
        local isCap = band(flags, FLAG_CAPTURE) ~= 0
        local quiet = (not isCap) and promo == 0

        local prune = false
        if m == ex then prune = true end
        if not isPV and not checked and best > -MATE + 1000 then
            if quiet then
                if depth <= 3 and nq >= lmpBase + depth * depth and kdist(band(rshift(m, 7), 127), enemyK) > 2 then prune = true end
            elseif isCap and sc < -500000 and depth <= 5 and (sc + 1000000) < -90 * depth and kdist(band(rshift(m, 7), 127), enemyK) > 2 then
                prune = true
            end
        end

        -- Singular extension: if every other move is clearly worse than the TT move,
        -- that move is "forced" and gets searched one ply deeper.
        local singExt = 0
        if not prune and m == ttMove and ex == 0 and ply > 0 and depth >= 8
            and ply < 2 * (E.iterDepth or 8) and ttDepth >= depth - 3
            and (ttBound == 0 or ttBound == 2)
            and ttScore > -MATE + 1000 and ttScore < MATE - 1000 then
            local sBeta = ttScore - 2 * depth
            exTab[ply] = m
            local v = negamax(E, floor((depth - 1) / 2), sBeta - 1, sBeta, ply, false)
            exTab[ply] = 0
            if E.abort then return 0 end
            if v < sBeta then singExt = 1 end
        end

        if not prune and makeMove(E, m, ply) then
            legal = legal + 1
            local skip = false
            if quiet and not isPV and not checked and not nearRoot and depth <= 4 and legal > 1
                and best > -MATE + 1000 and static + 115 + 125 * depth <= alpha and legal > 3 then
                if not inCheck(E, E.side) then skip = true end
            end
            if skip then
                unmakeMove(E, m, ply)
            else
                local extension = 0
                if promo ~= 0 then extension = 1 end
                if singExt > 0 and extension == 0 then extension = 1 end
                local newDepth = depth - 1 + extension
                local score
                if legal == 1 then
                    score = -negamax(E, newDepth, -beta, -alpha, ply + 1, true)
                else
                    local r = 0
                    if depth >= 3 and not checked then
                        if quiet and legal > 3 then
                            r = LMRT[mmin(depth, 64)][mmin(legal, 64)]
                            r = floor(r * IDENTITY.LMR + 0.5)
                            if isPV then r = r - 1 end
                            if not improving then r = r + 1 end
                            if kdist(band(rshift(m, 7), 127), enemyK) <= 2 then r = r - 1 end
                            if sc >= 700000 then r = r - 1
                            elseif sc > -20000 and sc < 20000 then r = r - floor(sc / 5000) end
                        elseif isCap and sc < -500000 and depth >= 5 and legal > 5 then
                            r = 1
                        end
                        if r < 0 then r = 0 end
                        if r > newDepth - 1 then r = mmax(0, newDepth - 1) end
                    end
                    score = -negamax(E, newDepth - r, -alpha - 1, -alpha, ply + 1, true)
                    if score > alpha and r > 0 then
                        score = -negamax(E, newDepth, -alpha - 1, -alpha, ply + 1, true)
                    end
                    if score > alpha and score < beta then
                        score = -negamax(E, newDepth, -beta, -alpha, ply + 1, true)
                    end
                end
                unmakeMove(E, m, ply)
                if E.abort then return 0 end

                if score > best then
                    best = score
                    bestMove = m
                    if score > alpha then
                        alpha = score
                        if alpha >= beta then
                            if isCap then
                                local captureKey = (B[band(m, 127)] + 7) * 128 + band(rshift(m, 7), 127)
                                addCaptureHist(E, captureKey, mmin(1800, depth * depth * 28))
                            end
                            if quiet then
                                local k = E.killers[ply]
                                if not k then k = {0, 0}; E.killers[ply] = k end
                                if k[1] ~= m then k[2] = k[1]; k[1] = m end
                                local bonus = mmin(2000, depth * depth * 32)
                                local pk = (B[band(m, 127)] + 7) * 128 + band(rshift(m, 7), 127)
                                addHist(E, pk, bonus)
                                for q = 1, nq do
                                    local qm = quiets[q]
                                    addHist(E, (B[band(qm, 127)] + 7) * 128 + band(rshift(qm, 7), 127), -bonus)
                                end
                                if ply > 0 then
                                    local prev = E.stack[ply - 1]
                                    if prev and prev.piece ~= 0 then
                                        E.counter[(prev.piece + 7) * 128 + prev.to] = m
                                    end
                                end
                            end
                            break
                        end
                    end
                end
                if quiet then nq = nq + 1; quiets[nq] = m end
            end
        end
    end

    if legal == 0 then
        if ex ~= 0 then return alpha end
        if checked then return -MATE + ply end
        return 0
    end

    local bound = (best >= beta) and 2 or ((best > alpha0) and 0 or 1)
    if ex == 0 then ttStore(E, depth, best, bound, bestMove, ply) end
    return best
end

local function rootSacBonus(E, m, capSee)
    -- Called after makeMove: E.side is the opponent, the mover stands on `to`.
    if band(rshift(m, 14), 7) ~= 0 then return 0 end
    local to = band(rshift(m, 7), 127)
    local pt = abs(E.board[to])
    if pt == 0 or pt == PAWN or pt == KING then return 0 end
    local lost = 0
    if capSee then
        if capSee < -150 then lost = -capSee end
    elseif VAL[pt] >= 320 and pieceIsLoose(E, to, -E.side) then
        lost = VAL[pt]
    end
    if lost == 0 then return 0 end
    return mmin(35, 10 + floor(lost / 40))
end

local function rootSearch(E, depth, alpha, beta)
    local list = E.root
    local best, bestMove = -INF, 0
    for i = 1, #list do
        local ent = list[i]
        local m = ent.m
        local capSee = nil
        if depth >= 6 and band(rshift(m, 17), FLAG_CAPTURE) ~= 0 then capSee = see(E, m) end
        if makeMove(E, m, 0) then
            local sacB = 0
            if depth >= 6 then sacB = rootSacBonus(E, m, capSee) end
            local a0, b0 = alpha - sacB, beta - sacB
            local newDepth = depth - 1
            local score
            if i == 1 then
                score = -negamax(E, newDepth, -b0, -a0, 1, true)
            else
                score = -negamax(E, newDepth, -a0 - 1, -a0, 1, true)
                if score > a0 and score < b0 then
                    score = -negamax(E, newDepth, -b0, -a0, 1, true)
                end
            end
            unmakeMove(E, m, 0)
            if E.abort then return bestMove, best, false end
            if sacB > 0 and score >= -5 and score < MATE - 1000 then score = score + sacB end
            ent.score = score
            if score > best then best = score; bestMove = m end
            if score > alpha then alpha = score end
            if alpha >= beta then break end
        end
    end
    return bestMove, best, true
end

local FENP = {P = 1, N = 2, B = 3, R = 4, Q = 5, K = 6, p = -1, n = -2, b = -3, r = -4, q = -5, k = -6}

local function parseFEN(fen)
    local fields = {}
    if type(fen) ~= "string" then return nil end
    for part in string.gmatch(fen, "%S+") do fields[#fields + 1] = part end

    local valid = #fields >= 2
    local placement = fields[1] or ""
    local sideText = fields[2] or "w"
    local side = sideText == "b" and BLACK or WHITE
    if sideText ~= "w" and sideText ~= "b" then valid = false end
    local castleText = fields[3] or "-"
    local epText = fields[4] or "-"
    local half = tonumber(fields[5] or "0") or 0
    if half < 0 then valid = false; half = 0 end

    local B = {}
    for i = 0, 127 do B[i] = 0 end
    local kingW, kingB = -1, -1
    local kingCountW, kingCountB = 0, 0
    local mg, eg, phase, npmW, npmB = 0, 0, 0, 0, 0
    local rank, rowCount = 7, 0

    for row in string.gmatch(placement, "[^/]+") do
        rowCount = rowCount + 1
        local file = 0
        for ch in string.gmatch(row, ".") do
            local num = tonumber(ch)
            if num then
                if num < 1 or num > 8 then valid = false end
                file = file + num
            else
                local piece = FENP[ch]
                if not piece or file >= 8 or rank < 0 then
                    valid = false
                else
                    local sq = rank * 16 + file
                    B[sq] = piece
                    mg = mg + MGT[piece + 7][sq]
                    eg = eg + EGT[piece + 7][sq]
                    local pt = abs(piece)
                    phase = phase + PHASE_W[pt]
                    if pt ~= PAWN and pt ~= KING then
                        if piece > 0 then npmW = npmW + VAL[pt] else npmB = npmB + VAL[pt] end
                    end
                    if piece == KING then kingW = sq; kingCountW = kingCountW + 1 end
                    if piece == -KING then kingB = sq; kingCountB = kingCountB + 1 end
                    file = file + 1
                end
            end
        end
        if file ~= 8 then valid = false end
        rank = rank - 1
    end
    if rowCount ~= 8 or rank ~= -1 or kingCountW ~= 1 or kingCountB ~= 1 then valid = false end

    local castle = 0
    if castleText ~= "-" then
        for ch in string.gmatch(castleText, ".") do
            if ch == "K" then castle = bor(castle, 1)
            elseif ch == "Q" then castle = bor(castle, 2)
            elseif ch == "k" then castle = bor(castle, 4)
            elseif ch == "q" then castle = bor(castle, 8)
            else valid = false end
        end
    end

    local ep = -1
    if epText ~= "-" then
        if #epText == 2 then
            local f = string.byte(epText, 1) - 97
            local r = tonumber(epText:sub(2, 2))
            if f >= 0 and f < 8 and r and r >= 1 and r <= 8 then
                ep = (r - 1) * 16 + f
                local expectedRank = side == BLACK and 2 or 5
                if r - 1 ~= expectedRank or B[ep] ~= 0 then valid = false end
            else
                valid = false
            end
        else
            valid = false
        end
    end

    local E = {
        board = B, side = side, castle = castle, ep = ep, half = half,
        mg = mg, eg = eg, phase = phase, npmW = npmW, npmB = npmB,
        kingW = kingW, kingB = kingB, h1 = 0, h2 = 0, valid = valid,
        stack = {}, tt = G.TT, killers = {}, history = {}, captureHistory = G.CaptureHistory, counter = {}, evalStack = {},
        nodes = 0, qnodes = 0, abort = false, maxQDepth = 9, deadline = math.huge,
        nodeLimit = 50000000, lastYield = clock(), slice = 0.03, cancel = nil,
        root = {}, ttHits = 0, ttCutoffs = 0,
    }

    local h1, h2 = 0, 0
    for i = 0, 127 do
        local piece = B[i]
        if piece ~= 0 and ZP1[piece + 7] then
            h1 = bxor(h1, ZP1[piece + 7][i + 1])
            h2 = bxor(h2, ZP2[piece + 7][i + 1])
        end
    end
    h1 = bxor(h1, ZC1[castle + 1]); h2 = bxor(h2, ZC2[castle + 1])
    if ep >= 0 and epCapturable(B, ep, side) then
        local fi = band(ep, 15) + 1
        h1 = bxor(h1, ZE1[fi]); h2 = bxor(h2, ZE2[fi])
    end
    if side == BLACK then h1 = bxor(h1, ZS1); h2 = bxor(h2, ZS2) end
    E.h1, E.h2 = h1, h2
    E.rep1, E.rep2, E.repN = {h1}, {h2}, 1
    return E
end

local FEN_CHAR = {
    [1] = "P", [2] = "N", [3] = "B", [4] = "R", [5] = "Q", [6] = "K",
    [-1] = "p", [-2] = "n", [-3] = "b", [-4] = "r", [-5] = "q", [-6] = "k",
}

local function positionToFEN(E, fullmove)
    local ranks = {}
    for rank = 7, 0, -1 do
        local row, empty = {}, 0
        for file = 0, 7 do
            local piece = E.board[rank * 16 + file]
            if piece == 0 then
                empty = empty + 1
            else
                if empty > 0 then
                    row[#row + 1] = tostring(empty)
                    empty = 0
                end
                row[#row + 1] = FEN_CHAR[piece]
            end
        end
        if empty > 0 then row[#row + 1] = tostring(empty) end
        ranks[#ranks + 1] = table.concat(row)
    end

    local castle = ""
    if band(E.castle, 1) ~= 0 then castle = castle .. "K" end
    if band(E.castle, 2) ~= 0 then castle = castle .. "Q" end
    if band(E.castle, 4) ~= 0 then castle = castle .. "k" end
    if band(E.castle, 8) ~= 0 then castle = castle .. "q" end

    return table.concat({
        table.concat(ranks, "/"),
        E.side == WHITE and "w" or "b",
        castle ~= "" and castle or "-",
        E.ep >= 0 and squareName(E.ep) or "-",
        tostring(E.half or 0),
        tostring(fullmove or 1),
    }, " ")
end

local BOOK_LINES = {

    "e2e4 e7e5 f2f4 e5f4 g1f3 g7g5 h2h4 g5g4 f3e5 d7d6 e5g4",
    "e2e4 e7e5 f2f4 e5f4 f1c4 d8h4 e1f1 b7b5 c4b5 g8f6",

    "e2e4 e7e5 g1f3 b8c6 f1c4 f8c5 b2b4 c5b4 c2c3 b4a5 d2d4 g8f6",

    "e2e4 e7e5 g1f3 b8c6 d2d4 e5d4 f1c4 f8c5 c2c3 d4c3",

    "e2e4 c7c5 d2d4 c5d4 c2c3 d4c3 b1c3 b8c6 g1f3 d7d6",

    "e2e4 c7c5 g1f3 d7d6 d2d4 c5d4 f3d4 g8f6 b1c3 a7a6 c1g5 e7e6 f2f4",

    "d2d4 d7d5 e2e4 d5e4 b1c3 g8f6 f2f3 e4f3 g1f3",

    "d2d4 d7d5 c2c4 e7e6 b1c3 g8f6 c1g5 f8e7 e2e3 e8g8 g1f3 h7h6 g5h4",

    "d2d4 g8f6 c2c4 g7g6 b1c3 f8g7 e2e4 d7d6 f2f3 e8g8 c1e3 e7e5 d4d5 f6h5",

    "e2e4 e7e5 b1c3 g8f6 f2f4 d7d5 f4e5 f6e4",

    "e2e4 e7e5 g1f3 b8c6 f1c4 g8f6 f3g5 d7d5 e4d5 f6d5 g5f7",
}

local function buildBook()
    local book = {}
    for _, line in ipairs(BOOK_LINES) do
        local pos = parseFEN(START_FEN)
        local ply = 0
        for token in string.gmatch(line, "%S+") do
            local moves = generate(pos, false)
            local found
            for j = 1, #moves do
                if moveAlgebraic(moves[j]) == token then found = moves[j]; break end
            end
            if not found then break end
            local key = tostring(pos.h1) .. ":" .. tostring(pos.h2)
            local entry = book[key]
            if not entry then entry = {}; book[key] = entry end
            entry[token] = (entry[token] or 0) + 1
            if not makeMove(pos, found, ply) then break end
            ply = ply + 1
        end
    end
    return book
end

local Engine = {
    Name = "Robert Fischer",
    Version = "4.2",
    Motto = "Calculate deeper. Defend accurately. Convert the advantage.",
    Style = "Fischer-inspired",
    TargetDepth = 48,
}

function Engine:SetStyle(_style)
    self.Style = "Fischer-inspired"
    return self.Style
end

function Engine:Configure(options)
    if type(options) ~= "table" then return end
    if options.SliceTime then G.Slice = math.clamp(tonumber(options.SliceTime) or 0.004, 0.001, 0.012) end
    if options.TimeMultiplier then G.TimeMultiplier = math.clamp(tonumber(options.TimeMultiplier) or 1.5, 1, 4) end
    if options.YieldEvery then G.YieldEvery = math.clamp(floor(tonumber(options.YieldEvery) or 32), 8, 256) end
    if options.NodeLimit then G.NodeLimit = math.max(100000, floor(tonumber(options.NodeLimit) or 80000000)) end
    if options.MaxQDepth then G.MaxQDepth = math.clamp(floor(tonumber(options.MaxQDepth) or 11), 4, 16) end
    if options.TargetDepth then G.TargetDepth = math.clamp(floor(tonumber(options.TargetDepth) or 48), 1, MAX_PLY - 8) end
    if options.UseBook ~= nil then G.UseBook = options.UseBook and true or false end
    if options.HashBits then
        local b = math.clamp(floor(tonumber(options.HashBits) or 18), 14, 19)
        G.HashBits = b
        G.TT = newTT(b)
    end

    if options.Identity and type(options.Identity) == "table" then
        for k, v in pairs(options.Identity) do
            if IDENTITY[k] ~= nil and type(v) == "number" then IDENTITY[k] = v end
        end
    end
end

function Engine:GetStats() return G.LastStats or {} end

function Engine:SelfTest()
    local tests = {
        {"Start position", START_FEN, 3, 8902},
        {"En-passant and rook ending", "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1", 3, 2812},
        {"Promotion and castling tactics", "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1", 3, 9467},
        {"Promotion and pin tactics", "rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ - 1 8", 3, 62379},
        {"Complex middlegame tactics", "r4rk1/1pp1qppp/p1np1n2/2b1p1B1/2B1P1b1/P1NP1N2/1PP1QPPP/R4RK1 w - - 0 10", 3, 89890},
    }
    local results, passed = {}, 0
    for i = 1, #tests do
        local t = tests[i]
        local actual = self:Perft(t[2], t[3])
        local ok = actual == t[4]
        if ok then passed = passed + 1 end
        results[i] = {Name = t[1], Expected = t[4], Actual = actual, Passed = ok}
    end
    return {Passed = passed, Total = #tests, Results = results}
end

function Engine:ClearCache()
    G.HashBits = mmax(14, mmin(19, floor(tonumber(G.HashBits) or 18)))
    G.TT = newTT(G.HashBits)
    G.History = {}
    G.CaptureHistory = {}
end

function Engine:Perft(fen, depth)
    local E = parseFEN(fen or START_FEN)
    if not E or not E.valid then return nil end
    local function perft(d, ply)
        if d == 0 then return 1 end
        local moves = generate(E, false)
        local total = 0
        for i = 1, #moves do
            if makeMove(E, moves[i], ply) then
                total = total + perft(d - 1, ply + 1)
                unmakeMove(E, moves[i], ply)
            end
        end
        return total
    end
    return perft(depth or 3, 0)
end

function Engine:GetPV(fen, maxPly)
    local E = parseFEN(fen)
    if not E or not E.valid then return "" end
    maxPly = math.clamp(floor(tonumber(maxPly) or 30), 1, MAX_PLY - 8)
    local out = {}
    local seen = {}
    local tt = G.TT
    for i = 1, maxPly do
        local key1, key2 = ttKeys(E)
        local idx = band(key1, tt.mask) + 1
        if tt.k1[idx] ~= key1 or tt.k2[idx] ~= key2 or tt.mv[idx] == 0 then break end
        local m = tt.mv[idx]
        local key = tostring(E.h1) .. ":" .. tostring(m)
        if seen[key] then break end
        seen[key] = true
        local ok = false
        local list = generate(E, false)
        for j = 1, #list do
            if list[j] == m then ok = makeMove(E, m, i); break end
        end
        if not ok then break end
        out[#out + 1] = moveAlgebraic(m)
    end
    return table.concat(out, " ")
end

function Engine:GetBestMoveFromFEN(fen, thinkTime, options)
    if type(fen) ~= "string" or fen == "" then return nil end
    options = type(options) == "table" and options or {}
    local baseThinkTime = math.clamp(tonumber(thinkTime) or 1.25, 0.1, 30)
    local timeMultiplier = math.clamp(tonumber(options.TimeMultiplier) or G.TimeMultiplier or 1.5, 1, 4)
    local requested = math.clamp(baseThinkTime * timeMultiplier, 0.1, 30)

    G.SearchId = G.SearchId + 1
    local E = parseFEN(fen)
    if not E or not E.valid then return nil, nil, nil end
    local start = clock()
    E.deadline = start + requested
    E.nodeLimit = mmax(10000, floor(tonumber(options.NodeLimit) or G.NodeLimit or 80000000))
    E.maxQDepth = math.clamp(floor(tonumber(options.MaxQDepth) or G.MaxQDepth or 11), 4, 16)
    E.slice = math.clamp(tonumber(options.SliceTime) or G.Slice or 0.004, 0.001, 0.012)
    E.yieldEvery = math.clamp(floor(tonumber(options.YieldEvery) or G.YieldEvery or 32), 8, 256)
    E.sliceProvider = type(options.SliceTimeProvider) == "function" and options.SliceTimeProvider or nil
    E.cancel = type(options.Cancel) == "function" and options.Cancel or nil
    E.cancelled = false
    E.yieldCount = 0
    E.peakSlice = 0
    E.tt = G.TT
    E.lastYield = start

    for k, v in pairs(G.History) do G.History[k] = floor(v / 2) end
    for k, v in pairs(G.CaptureHistory) do G.CaptureHistory[k] = floor(v / 2) end
    E.history = G.History
    E.captureHistory = G.CaptureHistory

    if type(options.History) == "table" and #options.History > 0 then
        local r1, r2 = {}, {}
        for _, hf in ipairs(options.History) do
            if type(hf) == "string" then
                local P = parseFEN(hf)
                if P and P.valid then
                    r1[#r1 + 1], r2[#r2 + 1] = P.h1, P.h2
                end
            end
        end
        r1[#r1 + 1], r2[#r2 + 1] = E.h1, E.h2
        E.rep1, E.rep2, E.repN = r1, r2, #r1
    end

    E.rootN = E.repN

    local pseudo = generate(E, false)
    local rscores = {}
    for i = 1, #pseudo do rscores[i] = moveScore(E, pseudo[i], 0, 0) end
    for i = 1, #pseudo do pick(pseudo, rscores, i, #pseudo) end
    local list = {}
    for i = 1, #pseudo do
        if makeMove(E, pseudo[i], 0) then
            unmakeMove(E, pseudo[i], 0)
            list[#list + 1] = {m = pseudo[i], score = 0}
        end
    end
    E.root = list

    local rootChecked = inCheck(E, E.side)
    if #list == 0 then
        return nil, rootChecked and -MATE or 0, nil
    end

    local function finish(move, score, depth, pv, reaction)
        local elapsed = clock() - start
        G.LastStats = {
            Name = self.Name, Version = self.Version, Style = self.Style,
            Depth = depth, FullMoves = floor(depth / 2), TargetDepth = E.targetDepth or depth,
            Nodes = E.nodes, QNodes = E.qnodes,
            TTHits = E.ttHits or 0, TTCutoffs = E.ttCutoffs or 0,
            Time = elapsed, BaseThinkTime = baseThinkTime, TimeMultiplier = timeMultiplier,
            TimeBudget = requested, NPS = floor(E.nodes / mmax(elapsed, 1e-3)), Score = score,
            YieldCount = E.yieldCount or 0,
            PeakSliceMs = floor((E.peakSlice or 0) * 1000 + 0.5),
            Cancelled = E.cancelled == true,
            Move = move and moveAlgebraic(move) or nil, PV = pv or "",
        }
        return moveAlgebraic(move), score, reaction
    end

    local useBook = options.UseBook
    if useBook == nil then useBook = G.UseBook == true end
    if useBook and #list > 1 and E.half < 50 then
        G.Book = G.Book or buildBook()
        local entry = G.Book[tostring(E.h1) .. ":" .. tostring(E.h2)]
        if entry then
            local total, choices = 0, {}
            for tok, w in pairs(entry) do
                for i = 1, #list do
                    if moveAlgebraic(list[i].m) == tok then
                        choices[#choices + 1] = {m = list[i].m, w = w}
                        total = total + w
                        break
                    end
                end
            end
            if total > 0 then
                local roll = math.random() * total
                for i = 1, #choices do
                    roll = roll - choices[i].w
                    if roll <= 0 or i == #choices then
                        return finish(choices[i].m, 0, 0, moveAlgebraic(choices[i].m),
                            {notify = false, tag = "BOOK", message = "Sharp opening theory -- on with the hunt.", icon = "book-open"})
                    end
                end
            end
        end
    end

    if #list == 1 then
        local s = evaluate(E)
        return finish(list[1].m, s, 0, moveAlgebraic(list[1].m), nil)
    end

    local bestMove = list[1].m
    local bestScore = insufficientMaterial(E) and 0 or evaluate(E)
    local previousScore, completedDepth = bestScore, 0
    -- Reuse a legal root TT move as the first candidate when it exists.
    do
        local k1, k2 = ttKeys(E)
        local ti = band(k1, E.tt.mask) + 1
        if E.tt.k1[ti] == k1 and E.tt.k2[ti] == k2 and E.tt.mv[ti] ~= 0 then
            for i = 1, #list do
                if list[i].m == E.tt.mv[ti] then
                    list[1], list[i] = list[i], list[1]
                    bestMove = list[1].m
                    break
                end
            end
        end
    end
    local maxDepth = math.clamp(floor(tonumber(options.TargetDepth or options.MaxDepth or G.TargetDepth or self.TargetDepth) or 48), 1, MAX_PLY - 8)
    E.targetDepth = maxDepth
    local softLimit = start + requested * 0.97
    local depth = 1

    while depth <= maxDepth do
        if depth > 1 and clock() >= softLimit then break end
        E.abort = false
        E.iterDepth = depth
        local alpha, beta = -INF, INF
        local delta = 30
        if depth >= 5 and abs(previousScore) < MATE - 1000 then
            alpha, beta = previousScore - delta, previousScore + delta
        end
        local m, score, complete
        local done = false
        while true do
            m, score, complete = rootSearch(E, depth, alpha, beta)
            if not complete then break end
            if score <= alpha and alpha > -INF then
                if delta >= 300 or abs(score) > MATE - 1000 then alpha = -INF else alpha = score - delta end
                delta = delta * 2
            elseif score >= beta and beta < INF then
                if delta >= 300 or abs(score) > MATE - 1000 then beta = INF else beta = score + delta end
                delta = delta * 2
            else
                done = true
                break
            end
        end

        if done then
            bestMove, bestScore = m, score
            previousScore = score
            completedDepth = depth
            for i = 2, #list do
                local j = i
                while j > 1 and list[j].score > list[j - 1].score do
                    list[j], list[j - 1] = list[j - 1], list[j]
                    j = j - 1
                end
            end
            ttStore(E, depth, score, 0, m, 0)
            if score > MATE - 1000 and (MATE - score) <= depth then break end
        else
            -- Time ran out mid-iteration: a move that already beat the window with a
            -- full search is better information than the previous depth's choice.
            if complete == false and m ~= nil and m ~= 0 and m ~= bestMove
                and score ~= nil and score > alpha and score > -MATE + 1000 then
                bestMove, bestScore = m, score
            end
            break
        end
        depth = depth + 1
        yield()
        E.yieldCount = (E.yieldCount or 0) + 1
        E.lastYield = clock()
    end

    local pv = self:GetPV(fen, mmin(30, mmax(1, completedDepth)))
    local reaction
    if bestScore >= MATE - 2000 then
        reaction = {notify = true, tag = "MATE", message = "The king hunt ends here.", icon = "swords"}
    elseif bestScore <= -MATE + 2000 then
        reaction = {notify = true, tag = "DANGER", message = "The position holds a forced tactical blow against us.", icon = "triangle-alert"}
    elseif E.nodes > 50000 and completedDepth >= 6 then
        reaction = {notify = false, tag = "DEEP", message = "Deep calculation complete.", icon = "scan-search"}
    end
    return finish(bestMove, bestScore, completedDepth, pv, reaction)
end

function Engine:GetPremoveFromFEN(fen, thinkTime, options)
    if type(fen) ~= "string" or fen == "" then return nil end

    local fields = {}
    for part in string.gmatch(fen, "%S+") do fields[#fields + 1] = part end
    if fields[2] ~= "w" and fields[2] ~= "b" then return nil end

    options = type(options) == "table" and options or {}
    local requested = math.clamp(tonumber(thinkTime) or 0.9, 0.2, 4)
    local searchOptions = {}
    for key, value in pairs(options) do searchOptions[key] = value end
    searchOptions.UseBook = false
    local premoveDepth = math.clamp(floor(tonumber(options.TargetDepth or options.MaxDepth) or 16), 1, 30)
    searchOptions.TargetDepth = premoveDepth
    searchOptions.MaxDepth = premoveDepth
    searchOptions.NodeLimit = floor(tonumber(options.NodeLimit) or 3000000)

    local start = clock()
    local opponentMove = self:GetBestMoveFromFEN(
        fen,
        math.max(0.1, requested * 0.42),
        searchOptions
    )
    if type(opponentMove) ~= "string" or not opponentMove:match("^[a-h][1-8][a-h][1-8][qrbn]?$") then
        return nil
    end

    if type(searchOptions.Cancel) == "function" and searchOptions.Cancel() then
        return nil
    end

    local position = parseFEN(fen)
    if not position or not position.valid then return nil end
    local matchingMove
    local legal = generate(position, false)
    for i = 1, #legal do
        if moveAlgebraic(legal[i]) == opponentMove and makeMove(position, legal[i], 0) then
            matchingMove = legal[i]
            break
        end
    end
    if not matchingMove then return nil end

    local fullmove = tonumber(fields[6]) or 1
    if position.side == WHITE then fullmove = fullmove + 1 end
    local replyFen = positionToFEN(position, fullmove)

    if type(searchOptions.Cancel) == "function" and searchOptions.Cancel() then
        return nil
    end

    local remaining = requested - (clock() - start)
    local responseTime = math.clamp(remaining, 0.1, math.max(0.1, requested * 0.65))
    local premove, score, reaction = self:GetBestMoveFromFEN(
        replyFen,
        responseTime,
        searchOptions
    )
    if type(premove) ~= "string" or not premove:match("^[a-h][1-8][a-h][1-8][qrbn]?$") then
        return nil
    end

    if type(searchOptions.Cancel) == "function" and searchOptions.Cancel() then
        return nil
    end

    return {
        OpponentMove = opponentMove,
        Move = premove,
        Score = score,
        Reaction = reaction,
        SourceFEN = fen,
        ReplyFEN = replyFen,
        Elapsed = clock() - start,
        PV = G.LastStats and G.LastStats.PV or "",
    }
end

function Engine:Analyze(fen, thinkTime, options)
    local move, score, reaction = self:GetBestMoveFromFEN(fen, thinkTime, options)
    return {Move = move, Score = score, Reaction = reaction, Stats = G.LastStats}
end

-- HARMONIA CHESS BRIDGE --------------------------------------------------------
-- Public position helpers used by the separate Harmonia chess game module.
-- These wrappers deliberately use this engine's own move generator and state
-- transitions, so the board and bot share the exact same chess rules.

function Engine:GetLegalMovesFromFEN(fen)
    local E = parseFEN(fen)
    if not E or not E.valid then return nil, "Invalid FEN position" end
    local pseudo = generate(E, false)
    local legal = {}
    for i = 1, #pseudo do
        local move = pseudo[i]
        if makeMove(E, move, 0) then
            legal[#legal + 1] = moveAlgebraic(move)
            unmakeMove(E, move, 0)
        end
    end
    table.sort(legal)
    return legal
end

function Engine:ApplyMoveToFEN(fen, uci)
    if type(uci) ~= "string" or not uci:lower():match("^[a-h][1-8][a-h][1-8][qrbn]?$") then
        return nil, "Move must be UCI notation"
    end
    uci = uci:lower()
    local E = parseFEN(fen)
    if not E or not E.valid then return nil, "Invalid FEN position" end
    local fields = {}
    for part in string.gmatch(fen, "%S+") do fields[#fields + 1] = part end
    local fullmove = math.max(1, tonumber(fields[6]) or 1)
    local pseudo = generate(E, false)
    for i = 1, #pseudo do
        local move = pseudo[i]
        if moveAlgebraic(move) == uci and makeMove(E, move, 0) then
            if E.side == WHITE then fullmove = fullmove + 1 end
            return positionToFEN(E, fullmove)
        end
    end
    return nil, "Illegal move: " .. uci
end

function Engine:GetPositionInfoFromFEN(fen)
    local E = parseFEN(fen)
    if not E or not E.valid then return nil, "Invalid FEN position" end

    local board = {}
    for rank = 1, 8 do
        board[rank] = {}
        for file = 1, 8 do
            local piece = E.board[(rank - 1) * 16 + (file - 1)]
            board[rank][file] = piece == 0 and "" or FEN_CHAR[piece]
        end
    end

    local pseudo = generate(E, false)
    local legal = {}
    for i = 1, #pseudo do
        local move = pseudo[i]
        if makeMove(E, move, 0) then
            legal[#legal + 1] = moveAlgebraic(move)
            unmakeMove(E, move, 0)
        end
    end
    table.sort(legal)

    local fields = {}
    for part in string.gmatch(fen, "%S+") do fields[#fields + 1] = part end
    local checked = inCheck(E, E.side)
    local noMoves = #legal == 0
    return {
        Board = board,
        Turn = E.side == WHITE and "w" or "b",
        LegalMoves = legal,
        InCheck = checked,
        Checkmate = noMoves and checked,
        Stalemate = noMoves and not checked,
        InsufficientMaterial = insufficientMaterial(E),
        HalfmoveClock = E.half or 0,
        FullmoveNumber = math.max(1, tonumber(fields[6]) or 1),
        Castling = fields[3] or "-",
        EnPassant = fields[4] or "-",
        Hash = string.format("%08x:%08x", E.h1, E.h2),
        FEN = positionToFEN(E, math.max(1, tonumber(fields[6]) or 1)),
    }
end

Engine.SupportsHarmoniaChessBridge = true

Engine:SetStyle("Fischer-inspired")
_G.__ROBERTS_ENGINE_API = Engine
_G.__BUNNYS_GAMBIT_API = Engine

return Engine
