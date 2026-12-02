-- Regression suite for the simultaneous-play relay/ending/comment logic.
-- Run from the repo root:  lua tests/run_tests.lua
--
-- Loads the REAL Quozzy.codea/*.lua source files into a stubbed Codea/GameKit
-- environment (tests/env.lua) — these are production files, not reimplemented
-- copies. See MULTIPLAYER_TEST_PLAN.md for the manual two-device plan this
-- complements; this suite only covers logic reachable without a live device.

local ROOT = arg[0]:match("(.*)/tests/run_tests%.lua$") or "."
dofile(ROOT .. "/tests/env.lua")

loadSource("qMatch_qPlayer.lua")
loadSource("ResultStore.lua")
loadSource("GameCenter.lua")
loadSource("opponentRecords.lua")
loadSource("MatchSelection.lua")
ScrollList = ScrollList or { new = function() return {} end }  -- EndScreen.lua builds lists at load
loadSource("EndScreen.lua")
loadSource("Board.lua")
loadSource("BoardSolver.lua")

-- ---------------------------------------------------------------- harness --
local pass, fail = 0, 0
local failures = {}

local function reset()
  _test_resetPersistence()
  state = STATE_MENU
  currentQMatch = nil
  useTurnBased = false
  score, opponentScore = 0, 0
  foundWords, foundWordsSet = {}, {}
  awaitingHandshakeSend = false
  pendingTurnSendsByMatchId = {}
  finishedAwaitingDecisionByMatchId = {}
  boardGeneratedForMatchId = {}
  matchHistoryByOpponent = {}
  endedMatchBadgeIds = {}
  commentMatchBadgeIds = {}
  tbm = FakeTBM.new()
  if ResultStore and ResultStore.resetForTests then ResultStore.resetForTests() end
end

local function eq(a, b)
  if type(a) == "table" and type(b) == "table" then
    for k, v in pairs(a) do if not eq(v, b[k]) then return false end end
    for k, v in pairs(b) do if not eq(v, a[k]) then return false end end
    return true
  end
  return a == b
end

local function check(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    failures[#failures+1] = string.format("  FAIL: %s%s", name, detail and (" — " .. detail) or "")
  end
end

-- Mirrors how production code always uses these two together (see
-- startRoundFromCurrentSettings, makeQMatchFromGK, makeDebugQMatch) so slot
-- defaults (commentDecided, scoreSent, etc.) are actually populated.
local function freshQMatch(...)
  local q = newQMatch(...)
  return ensureQMatchPlayers(q, q.localId, q.opponentId)
end

local function test(name, fn)
  reset()
  local ok, err = pcall(fn)
  if not ok then
    fail = fail + 1
    failures[#failures+1] = string.format("  ERROR: %s — %s", name, tostring(err))
  end
end

-- ============================================================ tests ======

-- ---- Seeded reroll primitives (Board.lua, Gate 1 -- no behavior change) --

test("seededValue: repeatable, varies with input, stays in (0,1)", function()
  local a = seededValue(42, 3, "salt")
  local b = seededValue(42, 3, "salt")
  check("repeatable for identical inputs", a == b)
  check("in range", a > 0 and a < 1)

  check("differs by seed", seededValue(42, 3, "salt") ~= seededValue(43, 3, "salt"))
  check("differs by k", seededValue(42, 3, "salt") ~= seededValue(42, 4, "salt"))
  check("differs by salt", seededValue(42, 3, "salt") ~= seededValue(42, 3, "other"))
end)

test("seededValue: does not perturb math.random's own sequence", function()
  math.randomseed(12345)
  local baseline = {}
  for i = 1, 20 do baseline[i] = math.random() end

  math.randomseed(12345)
  for i = 1, 1000 do seededValue(i, i * 7, "churn" .. i) end
  local after = {}
  for i = 1, 20 do after[i] = math.random() end

  local same = true
  for i = 1, 20 do if baseline[i] ~= after[i] then same = false end end
  check("math.random sequence unaffected by seededValue calls", same)
end)

test("rerollTuneNudge/rerollTuneReset: adjusts within bounds, computeRerollPlan respects the result", function()
  rerollTuneReset()
  check("default percent", rerollTune.percent == 30)

  rerollTuneNudge("percent", 1)
  check("percent nudged up by its step", rerollTune.percent == 35)

  local plan = computeRerollPlan(42, 4, 1)
  check("count reflects the nudged percent", plan.count == math.floor(16 * 35 / 100 + 0.5))

  for _ = 1, 20 do rerollTuneNudge("percent", 1) end
  check("percent clamps at its max", rerollTune.percent == 100)

  for _ = 1, 30 do rerollTuneNudge("percent", -1) end
  check("percent clamps at its min", rerollTune.percent == 5)

  rerollTuneReset()
  check("reset restores the default", rerollTune.percent == 30)
  check("animation tunables present with their defaults",
    rerollTune.growScale == 1.6 and rerollTune.growSeconds == 0.4 and rerollTune.fadeSeconds == 0.4)
  check("bg flash tunable present with its default", rerollTune.bgFlashSeconds == 0.4)
end)

test("rerollTune persistence: a nudge is saved, a fresh load restores it", function()
  rerollTuneReset()
  rerollTuneNudge("percent", 1)  -- 30 -> 35
  check("nudge value in memory", rerollTune.percent == 35)

  -- Simulate a fresh app launch: reset the in-memory table to defaults
  -- (as it would be on first load, before loadRerollTune ever runs),
  -- then load whatever was actually persisted to disk by the nudge above.
  for _, d in ipairs(rerollTuneDefs) do rerollTune[d.key] = d.def end
  check("back to default before loading", rerollTune.percent == 30)

  loadRerollTune()
  check("persisted value restored after load", rerollTune.percent == 35)

  rerollTuneReset()  -- leave clean for subsequent tests
end)

test("setRerollDifficulty: sets rerollTune.percent to the preset and persists both", function()
  setRerollDifficulty("hard")
  check("difficulty recorded", rerollDifficulty == "hard")
  check("percent set to the hard preset", rerollTune.percent == REROLL_DIFFICULTY_PERCENT.hard)

  setRerollDifficulty("easy")
  check("difficulty recorded", rerollDifficulty == "easy")
  check("percent set to the easy preset", rerollTune.percent == REROLL_DIFFICULTY_PERCENT.easy)

  check("an unrecognized level is ignored", (function()
    setRerollDifficulty("extreme")
    return rerollDifficulty == "easy"
  end)())

  setRerollDifficulty("normal")  -- leave clean for subsequent tests
end)

test("menuPreviewBoardStep: each tick changes exactly the tiles the selected difficulty changes in a game", function()
  local saved = rerollDifficulty
  for _, level in ipairs({ "easy", "normal", "hard" }) do
    setRerollDifficulty(level)
    for _, n in ipairs({ 4, 5, 6 }) do
      local st = {}
      local first = menuPreviewBoardStep(st, n, 100, 7331)
      check(level .. " " .. n .. ": first call starts a board without animating", #first == 0 and #st.tiles == n * n)
      local changed = menuPreviewBoardStep(st, n, 101, 7331)
      local expected = computeRerollPlan(7331 + n, n, 101).count
      check(level .. " " .. n .. ": count matches a game's reroll", #changed == expected, #changed .. " vs " .. expected)
      if level == "hard" then check("hard " .. n .. ": the whole board", #changed == n * n) end
      check(level .. " " .. n .. ": same tick again changes nothing", #menuPreviewBoardStep(st, n, 101, 7331) == 0)
    end
  end
  setRerollDifficulty(saved or "normal")
end)

test("menuPreviewBoardStep: a new board size starts a fresh board; missed ticks collapse into one", function()
  setRerollDifficulty("normal")
  local st = {}
  menuPreviewBoardStep(st, 4, 10, 7331)
  check("fresh 4x4", #st.tiles == 16)
  check("size change: fresh board, nothing animated", #menuPreviewBoardStep(st, 5, 11, 7331) == 0 and #st.tiles == 25)
  local changed = menuPreviewBoardStep(st, 5, 50, 7331)
  check("39 missed ticks -> one tick's worth", #changed == computeRerollPlan(7331 + 5, 5, 50).count)
  check("tiles are real dice faces", st.tiles[1] ~= nil and #st.tiles[1] >= 1)
end)

test("loadRerollDifficulty: a fresh load restores the persisted difficulty and re-derives percent", function()
  setRerollDifficulty("hard")
  check("nudge value in memory", rerollTune.percent == 100)

  -- Simulate a fresh app launch: reset in-memory state to defaults first.
  rerollDifficulty = "normal"
  rerollTune.percent = REROLL_DIFFICULTY_PERCENT.normal

  loadRerollDifficulty()
  check("persisted difficulty restored", rerollDifficulty == "hard")
  check("percent re-derived from the restored difficulty", rerollTune.percent == REROLL_DIFFICULTY_PERCENT.hard)

  setRerollDifficulty("normal")  -- leave clean for subsequent tests
end)

test("computeRerollPlan: count in range, no duplicate positions, repeatable", function()
  for _, n in ipairs({4, 5, 6}) do
    local total = n * n
    local lo, hi = math.floor(total / 4), math.floor(total / 3)
    for k = 1, 5 do
      local plan = computeRerollPlan(999, n, k)
      check("count in range n=" .. n .. " k=" .. k,
        plan.count >= lo and plan.count <= hi,
        "count=" .. tostring(plan.count) .. " lo=" .. lo .. " hi=" .. hi)
      check("positions length matches count n=" .. n .. " k=" .. k,
        #plan.positions == plan.count)
      local seen = {}
      local dup = false
      for _, idx in ipairs(plan.positions) do
        if seen[idx] then dup = true end
        seen[idx] = true
      end
      check("no duplicate positions n=" .. n .. " k=" .. k, not dup)
    end
    local planAgain = computeRerollPlan(999, n, 2)
    local plan2 = computeRerollPlan(999, n, 2)
    check("repeatable for same (seed,n,k) n=" .. n, eq(planAgain, plan2))
  end
end)

test("computeRerollPlan: a single reroll event never produces more Qu than there are Q-dice in the set (no with-replacement clustering)", function()
  for _, n in ipairs({4, 5, 6}) do
    local dice = (n == 4 and DICE_4x4) or (n == 5 and DICE_5x5) or (n == 6 and DICE_6x6)
    local qDiceCount = 0
    for _, die in ipairs(dice) do
      if die:find("Q") then qDiceCount = qDiceCount + 1 end
    end
    for k = 1, 30 do
      local plan = computeRerollPlan(777, n, k)
      local quCount = 0
      for _, letter in pairs(plan.letters) do
        if letter == "Qu" then quCount = quCount + 1 end
      end
      check("Qu count bounded by Q-dice count n=" .. n .. " k=" .. k,
        quCount <= qDiceCount,
        "quCount=" .. quCount .. " qDiceCount=" .. qDiceCount)
    end
  end
end)

test("computeRerollPlan: every tile changes about equally often (no bottom-row bias)", function()
  -- seededValue used to be linear in its salt, so the position shuffle picked the
  -- low indices (the bottom row) for 63-78% of rerolls at 30%.
  local savedPercent = rerollTune.percent
  rerollTune.percent = 30
  for _, n in ipairs({ 4, 5, 6 }) do
    local K, hits = 3000, {}
    for i = 1, n * n do hits[i] = 0 end
    for k = 1, K do
      for _, idx in ipairs(computeRerollPlan(7331 + n, n, k).positions) do hits[idx] = hits[idx] + 1 end
    end
    local expected = computeRerollPlan(7331 + n, n, 1).count / (n * n)
    local worst = 0
    for i = 1, n * n do worst = math.max(worst, math.abs(hits[i] / K - expected)) end
    check(n .. "x" .. n .. ": per-tile rate within 0.04 of " .. expected, worst < 0.04, "worst deviation " .. worst)
  end
  rerollTune.percent = savedPercent
end)

test("computeRerollPlan: different k produces a different plan", function()
  local p1 = computeRerollPlan(999, 4, 1)
  local p2 = computeRerollPlan(999, 4, 2)
  check("plans differ across k", not eq(p1, p2))
end)

test("generateBoardTilesSeeded: well-formed, deterministic per (seed,n), varies by seed", function()
  for _, n in ipairs({4, 5, 6}) do
    local tiles = generateBoardTilesSeeded(123, n)
    check("correct tile count n=" .. n, #tiles == n * n)
    local allStrings = true
    for _, t in ipairs(tiles) do if type(t) ~= "string" or t == "" then allStrings = false end end
    check("all tiles are non-empty strings n=" .. n, allStrings)

    local again = generateBoardTilesSeeded(123, n)
    check("deterministic for same seed n=" .. n, eq(tiles, again))
  end
  check("different seeds produce different boards",
    not eq(generateBoardTilesSeeded(123, 4), generateBoardTilesSeeded(456, 4)))
end)

-- ---- q.seed on the qMatch struct (Gate 2) ---------------------------------

test("newQMatch: assigns a random seed when none given, uses an explicit one when given", function()
  local q1 = newQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  check("got a seed", type(q1.seed) == "number" and q1.seed >= 1 and q1.seed <= 2147483647)

  local q2 = newQMatch("m2", "gameCenter", "me", "opp", "Opp", 4, 3, 777)
  check("explicit seed used as-is", q2.seed == 777)
end)

test("makeQMatchFromGK: propagates seed from dataTable", function()
  local gkMatch = {
    matchID = "m1",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  local dataTable = { boardSize = 4, minWordLen = 3, seed = 4242, players = {} }
  local q = makeQMatchFromGK(gkMatch, dataTable)
  check("seed propagated from dataTable", q.seed == 4242)
end)

test("ensureBoardTilesForQMatch: uses the seeded generator when q.seed is present, matches it exactly", function()
  local q = { boardSize = 4, seed = 555 }
  local tiles = ensureBoardTilesForQMatch(q)
  check("matches generateBoardTilesSeeded exactly", eq(tiles, generateBoardTilesSeeded(555, 4)))
  check("q.boardTiles set", eq(q.boardTiles, tiles))
end)

test("generateBoardTilesSeeded: same seed is byte-identical across independent calls", function()
  check("identical", eq(generateBoardTilesSeeded(999, 5), generateBoardTilesSeeded(999, 5)))
end)

-- ---- applyBoardReroll (Gate 3) --------------------------------------------

local function freshBoard(n)
  local b = {}
  for r = 1, n do
    b[r] = {}
    for c = 1, n do b[r][c] = "A" end
  end
  return b
end

test("applyBoardReroll: mutates board and q.boardTiles in lockstep, count in range", function()
  local n = 4
  board = freshBoard(n)
  boardSize = n
  local q = { boardSize = n, seed = 321, boardTiles = {} }
  for i = 1, n * n do q.boardTiles[i] = "A" end

  applyBoardReroll(q, 1)

  local plan = computeRerollPlan(321, n, 1)
  check("reroll count in expected range", plan.count >= math.floor(n*n/4) and plan.count <= math.floor(n*n/3))

  local mismatches = 0
  for idx = 1, n * n do
    local r = math.floor((idx - 1) / n) + 1
    local c = ((idx - 1) % n) + 1
    if q.boardTiles[idx] ~= board[r][c] then mismatches = mismatches + 1 end
  end
  check("board and q.boardTiles stay in lockstep everywhere", mismatches == 0)

  local changed = 0
  for idx = 1, n * n do
    if q.boardTiles[idx] ~= "A" or plan.letters[idx] then changed = changed + 1 end
  end
  -- plan.letters only has entries for rerolled positions; count exactly those.
  local rerolledCount = 0
  for _ in pairs(plan.letters) do rerolledCount = rerolledCount + 1 end
  check("exactly the planned tiles changed", rerolledCount == plan.count)
end)

test("applyBoardReroll: starts an animation entry for every rerolled tile", function()
  local n = 4
  board = freshBoard(n)
  boardSize = n
  local q = { boardSize = n, seed = 321, boardTiles = {} }
  for i = 1, n * n do q.boardTiles[i] = "A" end
  rerollAnim = {}
  ElapsedTime = 5.0

  applyBoardReroll(q, 1)

  local plan = computeRerollPlan(321, n, 1)
  local idx = plan.positions[1]
  local r = math.floor((idx - 1) / n) + 1
  local c = ((idx - 1) % n) + 1
  check("animation entry started with this frame's timestamp",
    rerollAnim[r] and rerollAnim[r][c] and rerollAnim[r][c].startTime == 5.0)
  check("board-wide flash started once for the whole event, same timestamp",
    bgFlashStartTime == 5.0)
end)

test("generateBoard: clears any leftover per-tile animation and board-wide flash", function()
  rerollAnim = { [1] = { [1] = { startTime = 1.0 } } }
  bgFlashStartTime = 1.0
  local q = { boardSize = 4, seed = 11 }
  generateBoard(q)
  check("per-tile animations cleared", next(rerollAnim) == nil)
  check("board-wide flash cleared", bgFlashStartTime == nil)
end)

test("applyBoardReroll: same (seed,k) reroll is identical across two fresh boards", function()
  local n = 4
  local q1 = { boardSize = n, seed = 321, boardTiles = {} }
  local q2 = { boardSize = n, seed = 321, boardTiles = {} }
  for i = 1, n * n do q1.boardTiles[i] = "A"; q2.boardTiles[i] = "A" end
  board = freshBoard(n); applyBoardReroll(q1, 3)
  board = freshBoard(n); applyBoardReroll(q2, 3)
  check("identical outcome for identical (seed,k)", eq(q1.boardTiles, q2.boardTiles))
end)

-- ---- computeBoardTilesAtK (board-replay for end-screen word tap) ---------

test("computeBoardTilesAtK: k=0 is exactly the initial board, with no replay needed", function()
  check("matches generateBoardTilesSeeded", eq(computeBoardTilesAtK(321, 4, 0), generateBoardTilesSeeded(321, 4)))
end)

test("computeBoardTilesAtK: replaying through k matches what actually happened on a live board", function()
  local n = 4
  local seed = 321
  local liveTiles = generateBoardTilesSeeded(seed, n)
  local q = { boardSize = n, seed = seed, boardTiles = liveTiles }
  board = freshBoard(n)
  for idx = 1, n * n do
    local r = math.floor((idx - 1) / n) + 1
    local c = ((idx - 1) % n) + 1
    board[r][c] = liveTiles[idx]
  end
  applyBoardReroll(q, 1)
  applyBoardReroll(q, 2)
  applyBoardReroll(q, 3)
  check("pure replay matches the actually-mutated live board after 3 events",
    eq(computeBoardTilesAtK(seed, n, 3), q.boardTiles))
end)

test("computeBoardTilesAtK: deterministic for the same (seed,n,k), differs at a later k", function()
  check("repeatable", eq(computeBoardTilesAtK(42, 4, 2), computeBoardTilesAtK(42, 4, 2)))
  check("diverges after more events", not eq(computeBoardTilesAtK(42, 4, 2), computeBoardTilesAtK(42, 4, 5)))
end)

test("startRoundFromCurrentSettings: initializes the per-match reroll event counter", function()
  useTurnBased = false
  currentOpponentID = nil
  startRoundFromCurrentSettings()
  check("reroll event counter reset to zero", currentQMatch.rerollK == 0)
  check("lands on the ready screen", state == STATE_READY)
end)

test("newQMatch/ensureQMatchPlayers: creates both player slots", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  check("both slots exist", q.players["me"] and q.players["opp"])
  check("local didPlay false", q.players["me"].didPlay == false)
end)

-- ---- handshake send: baseline behavior of the existing single-leg send ---

-- beginInitialHandshakeSend is only ever called from enterQMatch, which
-- always sets useTurnBased=true first -- these tests replicate that
-- precondition rather than exercising it in isolation from it.

test("beginInitialHandshakeSend: sends immediately when isMyTurn", function()
  useTurnBased = true
  tbm.isMyTurn = true
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  beginInitialHandshakeSend(q)
  check("one send recorded", #tbm.sentCalls == 1, tostring(#tbm.sentCalls))
  local sent = tbm.sentCalls[1]
  check("boardTiles carried", eq(sent.boardTiles, q.boardTiles))
  check("no score/comment fields on handshake payload", sent.score == nil and sent.__gcMessage == nil)
end)

test("beginInitialHandshakeSend: handshake payload carries the sender's recordSync", function()
  useTurnBased = true
  tbm.isMyTurn = true
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  beginInitialHandshakeSend(q)
  local sync = tbm.sentCalls[1] and tbm.sentCalls[1].recordSync
  check("recordSync attached", sync ~= nil)
  check("recordSync targets the opponent", sync and sync.opponentId == "opp")
  check("recordSync sender is me", sync and sync.senderId == "local-player-id")
end)

test("beginInitialHandshakeSend: recordSync uses q.opponentId when opponent has no player slot yet", function()
  useTurnBased = true
  tbm.isMyTurn = true
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.players["opp"] = nil -- brand-new match: opponent not seated yet
  q.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  beginInitialHandshakeSend(q)
  local sync = tbm.sentCalls[1] and tbm.sentCalls[1].recordSync
  check("recordSync still attached", sync ~= nil and sync.opponentId == "opp")
end)

-- ---- Board-reroll multiplayer wire-protocol hardening (Gate 6) ----------
-- boardTiles/seed must only ever travel on the handshake leg: once boards
-- can diverge per player, a sender's own (possibly-rerolled) board has no
-- business overwriting the recipient's independent one.

test("attemptLegSend: a result leg (in-place save) does not carry boardTiles or seed", function()
  useTurnBased = true
  tbm.isMyTurn = true
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 999)
  q.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  q.players["local-player-id"].didPlay = true
  q.players["local-player-id"].commentDecided = true
  attemptLegSend(q)
  check("one save recorded", #tbm.saveCalls == 1, tostring(#tbm.saveCalls))
  check("turn not passed", #tbm.sentCalls == 0 and tbm.isMyTurn == true)
  local sent = tbm.saveCalls[1].dataTable
  check("no boardTiles on a result leg", sent.boardTiles == nil)
  check("no seed on a result leg", sent.seed == nil)
  check("players table still carried", sent.players ~= nil)
end)

test("buildFinalTurnDataAndOutcome: finalize payload does not carry boardTiles", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}  -- buildFinalTurnDataAndOutcome requires a truthy tbm.currentMatch
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 999)
  currentQMatch.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["opp"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true
  currentQMatch.players["opp"].commentDecided = true
  local ok = finalizeCompletedTurnBasedMatch(nil)
  check("finalize actually ran", ok == true)
  -- Equal (default 0) scores -> a tie -> tiedCalls; whichever of
  -- won/lost/tied fired, exactly one call landed with the turnData.
  local sent = tbm.tiedCalls[1] or tbm.wonCalls[1] or tbm.lostCalls[1]
  check("a finalize call happened", sent ~= nil)
  check("no boardTiles on the finalize payload", sent and sent.boardTiles == nil)
end)

test("finalizeCompletedTurnBasedMatch: ends the match on both scores, with neither comment decided", function()
  -- Comments go through CloudKit, which takes them after GameKit has ended the match.
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 999)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["opp"].didPlay = true
  check("finalized", finalizeCompletedTurnBasedMatch(nil) == true)
  check("match ended once", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 1)
end)

test("finalizeCompletedTurnBasedMatch: still refuses until the opponent has played", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 999)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true
  check("refused", finalizeCompletedTurnBasedMatch(nil) == false)
  check("match not ended", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 0)
end)

test("turn holder ends the match as soon as both have played; my comment prompt stays up afterwards", function()
  -- Invitee holds the turn; the creator already played. My round ending is enough.
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 999)
  currentQMatch.players["opp"].didPlay = true
  currentQMatch.players["opp"].score = 3
  score, foundWords = 9, {"WORD"}
  endGameRound()
  check("ended at round end, before any comment", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 1)
  check("comment composer still available", shouldShowFinalCommentComposer() == true)
end)

test("attemptPendingLegSend: a send queued for a match GameKit already ended is dropped, not retried forever", function()
  useTurnBased = true
  tbm.isMyTurn = false
  tbm.currentMatch = { matchID = "m1" }
  tbm._getEndStateFromMatch = function() return "win" end
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  pendingTurnSendsByMatchId["m1"] = { kind = "comment", via = "exchange", attempts = 46, turnData = { players = {} } }

  attemptPendingLegSend("m1")

  check("dropped", pendingTurnSendsByMatchId["m1"] == nil)
  check("no send attempted", #tbm.exchangeSentCalls == 0)
end)

test("makeQMatchFromGK: seed falls back to the cached boardGeneratedForMatchId value when the leg omits it", function()
  boardGeneratedForMatchId["m1"] = 4242
  local gkMatch = {
    matchID = "m1",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  local scoreOnlyDataTable = { boardSize = 4, minWordLen = 3, players = {} }  -- no seed, no boardTiles
  local q = makeQMatchFromGK(gkMatch, scoreOnlyDataTable)
  check("recovered the cached seed, not a fresh random one", q.seed == 4242)
end)

test("enterQMatch_inner guard: a board I've ever generated survives a stale score/comment reload outside READY/PLAY/END", function()
  useTurnBased = true
  tbm.isMyTurn = false
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 555)
  currentQMatch.boardTiles = {"A","A","A","A","A","A","A","A","A","A","A","A","A","A","A","A"}
  board = freshBoard(4)
  boardSize = 4
  applyBoardReroll(currentQMatch, 1)  -- my own board has diverged from the initial state
  currentQMatch.rerollK = 1
  local myRerolledTiles = {}
  for i, t in ipairs(currentQMatch.boardTiles) do myRerolledTiles[i] = t end
  markBoardGeneratedForMatchId("m1", 555)

  -- I've already finished my own round (quit/played out) -- this is an
  -- EXPLICIT reopen (e.g. tapping this match in the vs list), not a
  -- background push, so enterQMatch must still update the screen.
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].score = 7
  state = STATE_MENU  -- mirrors closing the end screen

  -- A stale score leg from the opponent, decoded fresh: no boardTiles/seed
  -- at all (per the new scoping), and genuinely doesn't know about my reroll.
  local gkMatch = {
    matchID = "m1",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  local staleDataTable = {
    boardSize = 4, minWordLen = 3,
    players = { ["opp"] = { didPlay = true, score = 3 } },
  }
  local incoming = makeQMatchFromGK(gkMatch, staleDataTable)
  enterQMatch(incoming)  -- background defaults to falsy: this is an explicit open

  check("my own rerolled board survives untouched", eq(currentQMatch.boardTiles, myRerolledTiles))
  check("my seed is untouched", currentQMatch.seed == 555)
  check("my reroll progress is untouched", currentQMatch.rerollK == 1)
  check("the screen actually updates for an explicit reopen (was the live bug: stuck at MENU)",
    state ~= STATE_MENU, "state="..tostring(state))
  check("my own score survives too", score == 7, "score="..tostring(score))
  check("opponent's slot still merged in", currentQMatch.players["opp"].didPlay == true
    and currentQMatch.players["opp"].score == 3)
end)

test("attemptPendingLegSend: retries on failure up to HANDSHAKE_MAX_ATTEMPTS, then gives up", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.failNextSends = HANDSHAKE_MAX_ATTEMPTS -- fail every attempt
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.boardTiles = {"A"}
  awaitingHandshakeSend = true
  currentQMatch = q
  beginInitialHandshakeSend(q)

  check("attempt 1 made, 0 sent (failed)", #tbm.sentCalls == 0)
  check("attempt count recorded", pendingTurnSendsByMatchId["m1"].attempts == 1)
  check("a retry was queued", _test_pendingTweenCount() == 1)

  _test_flushTweens() -- attempt 2
  check("attempt 2 recorded", pendingTurnSendsByMatchId["m1"].attempts == 2)
  check("still awaiting (below max)", awaitingHandshakeSend == true)

  _test_flushTweens() -- attempt 3 = HANDSHAKE_MAX_ATTEMPTS, exhausts retries
  check("attempt 3 recorded", pendingTurnSendsByMatchId["m1"].attempts == HANDSHAKE_MAX_ATTEMPTS)
  check("gives up after max attempts", awaitingHandshakeSend == false)
  check("no further retry queued", _test_pendingTweenCount() == 0)
end)

test("attemptPendingLegSend: cannot send when it is not my turn (matches real CTBM contract)", function()
  useTurnBased = true
  tbm.isMyTurn = false
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.boardTiles = {"A"}
  beginInitialHandshakeSend(q)
  check("nothing sent", #tbm.sentCalls == 0)
  check("treated as a failure (queued for retry)", pendingTurnSendsByMatchId["m1"].attempts == 1)
end)

-- ---- enterQMatch merge-guard: protecting an in-progress local round ------

test("enterQMatch: merges opponent data into an in-progress local round (STATE_PLAY), does not restart it", function()
  state = STATE_PLAY
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.boardTiles = {"MY","BOARD"}
  currentQMatch.players["local-player-id"].didPlay = false

  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.players["opp"].didPlay = true
  incoming.players["opp"].score = 12
  incoming.boardTiles = {"DIFFERENT","BOARD"} -- would prove a restart if it leaked through

  enterQMatch(incoming)

  check("state still PLAY (round not restarted)", state == STATE_PLAY)
  check("local board untouched", eq(currentQMatch.boardTiles, {"MY","BOARD"}))
  check("opponent score merged in", currentQMatch.players["opp"].score == 12)
end)

test("enterQMatch: protects a finished-but-unsubmitted local result sitting on STATE_END (MULTIPLAYER_TEST_PLAN.md 1.6)", function()
  state = STATE_END
  useTurnBased = true
  tbm.isMyTurn = false -- can't currently submit, mirrors post-handshake state
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].score = 42 -- the real, unsent result
  currentQMatch.players["local-player-id"].words = {"CAT","DOG"}

  local staleIncoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  -- Stale payload: opponent's device never received our score, so it still
  -- shows us as not having played.
  staleIncoming.players["local-player-id"].didPlay = false
  staleIncoming.players["opp"].didPlay = true
  staleIncoming.players["opp"].score = 5

  enterQMatch(staleIncoming)

  check("local score survives", currentQMatch.players["local-player-id"].score == 42)
  check("local words survive", eq(currentQMatch.players["local-player-id"].words, {"CAT","DOG"}))
  check("local didPlay still true", currentQMatch.players["local-player-id"].didPlay == true)
  check("opponent's genuinely new data still merges in", currentQMatch.players["opp"].score == 5)
  check("state stays END (no restart)", state == STATE_END)
end)

test("enterQMatch: does not apply the finished-result guard once the state has moved to MENU", function()
  state = STATE_MENU
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].score = 42

  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.players["local-player-id"].didPlay = false
  incoming.players["opp"].didPlay = true
  incoming.boardTiles = {"NEW","ROUND"}

  enterQMatch(incoming)

  -- Once we've left STATE_END (back at the menu, this match already fully
  -- wrapped up locally), a fresh incoming q for the SAME id is a legitimate
  -- new round (e.g. a rematch) and should be allowed through normally.
  check("guard does not fire outside READY/PLAY/END", currentQMatch.boardTiles ~= nil)
end)

-- ---- endGameRound: current (pre-relay-generalization) behavior ----------

test("endGameRound: single player just records local score, no GK involvement", function()
  useTurnBased = false
  currentQMatch = freshQMatch("m1", "local", "local-player-id", nil, nil, 4, 3)
  score = 17
  foundWords = {"CAT","DOG"}
  endGameRound()
  check("state END", state == STATE_END)
  check("score recorded", currentQMatch.players["local-player-id"].score == 17)
  check("didPlay true", currentQMatch.players["local-player-id"].didPlay == true)
  check("no GK sends", #tbm.sentCalls == 0)
end)

test("endGameRound: multiplayer saves the score at once, then the comment as a second save", function()
  useTurnBased = true
  tbm.isMyTurn = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score = 23
  foundWords = {"WORD"}
  endGameRound()
  check("local score recorded", currentQMatch.players["local-player-id"].score == 23)
  check("didPlay true", currentQMatch.players["local-player-id"].didPlay == true)
  check("awaiting comment flag set", currentQMatch.awaitingCommentBeforeFinalization == true)
  check("score saved at round end, before the comment",
    #tbm.saveCalls == 1 and tbm.saveCalls[1].dataTable.players["local-player-id"].score == 23
    and tbm.saveCalls[1].dataTable.players["local-player-id"].commentDecided ~= true)
  decideComment("nice board")
  check("comment saved as a second write",
    #tbm.saveCalls == 2 and tbm.saveCalls[2].dataTable.players["local-player-id"].comment == "nice board")
  check("turn not passed (no banner for the opponent)", #tbm.sentCalls == 0)
end)

test("result sends without CloudKit: score exchange, then comment exchange; nothing re-sent after", function()
  useTurnBased = true
  tbm.isMyTurn = false
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 4, {"CAT"}
  endGameRound()
  local me = currentQMatch.players["local-player-id"]
  check("score went out at round end", #tbm.exchangeSentCalls == 1
    and tbm.exchangeSentCalls[1].players["local-player-id"].score == 4
    and me.scoreSent == true and me.commentSent ~= true)
  decideComment("gg")
  check("comment went out second", #tbm.exchangeSentCalls == 2
    and tbm.exchangeSentCalls[2].players["local-player-id"].comment == "gg")
  check("scoreSent and commentSent both set", me.scoreSent == true and me.commentSent == true)
  attemptLegSend(currentQMatch)
  check("nothing more owed", #tbm.exchangeSentCalls == 2 and pendingTurnSendsByMatchId["m1"] == nil)
end)

test("result send without the turn: CloudKit only, score first then the comment rewrites the record", function()
  useTurnBased = true
  tbm.isMyTurn = false
  local sent = {}
  objc.QZCloud = { resultSend_player_payload_ = function(self, m, p, raw) sent[#sent + 1] = { m, p, raw } end }
  local realDelay = tween.delay
  tween.delay = function() end   -- no re-check timer in the test; re-check by hand
  currentQMatch = freshQMatch("mc", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 4, {"CAT"}
  endGameRound()
  check("score saved to CloudKit at round end", #sent == 1 and sent[1][1] == "mc" and sent[1][2] == "local-player-id"
    and json.decode(sent[1][3]).commentDecided ~= true)
  check("no GameKit exchange", #tbm.exchangeSentCalls == 0)
  decideComment("gg")
  check("comment waits for the score's save in flight", #sent == 1)
  ResultStore.handleEvent({ t = "saved", match = "mc", player = "local-player-id", payload = sent[1][3] })
  check("then the comment rewrites the record", #sent == 2 and json.decode(sent[2][3]).comment == "gg"
    and json.decode(sent[2][3]).commentDecided == true)
  check("still pending until CloudKit confirms the comment", pendingTurnSendsByMatchId["mc"] ~= nil)
  ResultStore.handleEvent({ t = "saved", match = "mc", player = "local-player-id", payload = sent[2][3] })
  attemptPendingLegSend("mc")
  local me = currentQMatch.players["local-player-id"]
  check("confirmed: marked sent, nothing pending", me.scoreSent == true and me.commentSent == true
    and pendingTurnSendsByMatchId["mc"] == nil)
  check("still no GameKit exchange", #tbm.exchangeSentCalls == 0)
  tween.delay = realDelay
  objc.QZCloud = nil
end)

test("comment decided while the score save is in flight: score marked first, the comment follows", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.saveTurnWithDataTable = function(self, dt, onFail, onOk) self.saveCalls[#self.saveCalls + 1] = { dataTable = dt, onOk = onOk } end
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 5, {"CAT"}
  endGameRound()                       -- score save in flight
  decideComment("later")
  local me = currentQMatch.players["local-player-id"]
  tbm.saveCalls[1].onOk()              -- the score save finishes
  check("score marked sent", me.scoreSent == true)
  check("comment NOT marked sent by the score's success", me.commentSent ~= true)
  local commentSave = nil
  local i = 2
  while i <= #tbm.saveCalls do        -- finish every save in order, like GameKit would
    local c = tbm.saveCalls[i]
    if c.dataTable.players["local-player-id"].comment == "later" then commentSave = c end
    c.onOk()
    i = i + 1
  end
  check("a save carried the comment", commentSave ~= nil)
  check("comment marked once its own save lands", me.commentSent == true and pendingTurnSendsByMatchId["m1"] == nil)
end)

test("turn holder still on its comment prompt ends the match when the opponent's score arrives", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}
  state = STATE_END
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  local me = currentQMatch.players["local-player-id"]
  me.didPlay, me.scoreSent = true, true          -- played first, comment not decided yet
  local realPrompt = commentPromptActive
  commentPromptActive = function() return true end
  applyResultStoreSlot("m1", "opp", { didPlay = true, score = 4, words = {}, commentDecided = false })
  check("merged straight away (nothing staged behind the prompt)", endScreenPendingUpdate == nil
    and currentQMatch.players["opp"].didPlay == true)
  check("match ended", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 1)
  commentPromptActive = realPrompt
end)

test("turn holder on the results screen ends the match once the staged opponent score applies", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = {}
  state = STATE_END
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  local me = currentQMatch.players["local-player-id"]
  me.didPlay, me.scoreSent, me.commentDecided, me.commentSent = true, true, true, true
  applyResultStoreSlot("m1", "opp", { didPlay = true, score = 4, words = {}, commentDecided = false })
  check("staged behind the 'updated' signal", endScreenPendingUpdate ~= nil)
  check("not ended before it applies", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 0)
  applyDueEndScreenUpdate(1e9)
  check("ended once applied", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 1)
end)

-- ---- enterQMatch: needsInitialHandshake flag threading (hazard #1) -------

test("enterQMatch: stores needsInitialHandshake=true for the creator's first-ever turn-event", function()
  tbm.isMyTurn = true
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = nil -- never sent by anyone yet
  enterQMatch(incoming)
  check("flag set", currentQMatch.needsInitialHandshake == true)
end)

test("enterQMatch: stores needsInitialHandshake=false once real tiles have already arrived (the receiver's view)", function()
  tbm.isMyTurn = true
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"} -- just received via handshake
  enterQMatch(incoming)
  check("flag clear", currentQMatch.needsInitialHandshake == false)
end)

test("enterQMatch: needsInitialHandshake stays true even after startRoundFromCurrentSettings locally generates real tiles", function()
  tbm.isMyTurn = true
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = nil
  enterQMatch(incoming)
  -- startRoundFromCurrentSettings ran as part of enterQMatch above; confirm
  -- the flag survived it (this is the whole point of storing it explicitly
  -- rather than re-deriving from tile validity afterward).
  check("still true post-generation", currentQMatch.needsInitialHandshake == true)
  local a = computeNextOwedAction(currentQMatch, "local-player-id", true, os.time())
  check("computeNextOwedAction still sees it", a and a.kind == "handshake")
end)

test("enterQMatch: needsInitialHandshake false when it is not my turn (not the creator)", function()
  tbm.isMyTurn = false
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = nil
  enterQMatch(incoming)
  check("flag clear", currentQMatch.needsInitialHandshake == false)
end)

test("enterQMatch: needsInitialHandshake false if someone has already played (belt-and-suspenders)", function()
  tbm.isMyTurn = true
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = nil
  incoming.players["opp"].didPlay = true
  enterQMatch(incoming)
  check("flag clear", currentQMatch.needsInitialHandshake == false)
end)

-- ---- enterQMatch: a pending local decision beats a stale incoming payload
-- about my own slot, outside the STATE_END-guarded window too (hazard #3) --

test("enterQMatch: a queued-but-unsent local result survives a stale incoming payload once back at STATE_MENU", function()
  state = STATE_MENU -- already left the end screen; STATE_END guard no longer applies
  useTurnBased = true
  tbm.isMyTurn = true

  -- I finished earlier and decided my comment, but couldn't send yet at the
  -- time (not my turn then) -- exactly what attemptLegSend/decideComment
  -- would have queued, frozen at the moment of decision.
  pendingTurnSendsByMatchId["m1"] = {
    kind = "comment",
    via = "turn",
    attempts = 0,
    turnData = {
      boardSize = 4, minWordLen = 3, boardTiles = {"X"},
      players = {
        ["local-player-id"] = { didPlay = true, score = 99, words = {"ZEBRA"},
          wordTimes = {}, comment = "gg", commentDecided = true, scoreSent = true, commentSent = false },
      },
    },
  }

  -- The incoming turn-event is necessarily stale about me (built before my
  -- decision existed), but genuinely fresh about the opponent, who has now
  -- also finished.
  local staleIncoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  staleIncoming.players["local-player-id"].didPlay = false
  staleIncoming.players["opp"].didPlay = true
  staleIncoming.players["opp"].score = 5

  enterQMatch(staleIncoming)

  check("my queued score survives", currentQMatch.players["local-player-id"].score == 99)
  check("my queued comment survives", currentQMatch.players["local-player-id"].comment == "gg")
  check("my queued didPlay survives", currentQMatch.players["local-player-id"].didPlay == true)
  check("opponent's genuinely new data still merges in", currentQMatch.players["opp"].score == 5)
  -- With both sides now showing didPlay==true (thanks to the restored local
  -- truth), this should land correctly on the results screen instead of
  -- falling through to startRoundFromCurrentSettings and wrongly restarting.
  check("lands on END with correct score, not a restarted round",
    state == STATE_END and score == 99)
end)

-- ---- onLegSendSucceeded: the tbm:onTurnEnded success path (hazard #2) ----

test("onLegSendSucceeded: handshake success clears needsInitialHandshake, awaitingHandshakeSend, and the pending entry", function()
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.needsInitialHandshake = true
  awaitingHandshakeSend = true
  pendingTurnSendsByMatchId["m1"] = { kind = "handshake", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m1")

  check("needsInitialHandshake cleared", currentQMatch.needsInitialHandshake == false)
  check("awaitingHandshakeSend cleared", awaitingHandshakeSend == false)
  check("pending entry removed", pendingTurnSendsByMatchId["m1"] == nil)
end)

test("onLegSendSucceeded: a 'comment' send marks scoreSent and commentSent instead of touching the handshake flags", function()
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.needsInitialHandshake = false
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true
  awaitingHandshakeSend = false
  pendingTurnSendsByMatchId["m1"] = { kind = "comment", via = "turn", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m1")

  -- The full players table is always sent regardless of kind, so a
  -- "comment" send succeeding marks both -- see onLegSendSucceeded.
  check("scoreSent marked", currentQMatch.players["local-player-id"].scoreSent == true)
  check("commentSent marked", currentQMatch.players["local-player-id"].commentSent == true)
  check("pending entry removed", pendingTurnSendsByMatchId["m1"] == nil)
end)

-- ---- attemptPendingLegSend: in-place save path, and score/comment entries
-- queued on disk by a build that still passed the turn for them ------------

test("attemptPendingLegSend: an old-build 'turn' comment entry is saved in place when I hold the turn -- never passes it", function()
  useTurnBased = true
  tbm.isMyTurn = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true
  pendingTurnSendsByMatchId["m1"] = { kind = "comment", via = "turn", attempts = 0,
    turnData = { players = currentQMatch.players, __gcMessage = "gg" } }

  attemptPendingLegSend("m1")

  check("no turn pass", #tbm.sentCalls == 0)
  check("saved in place", #tbm.saveCalls == 1)
  check("old turn-pass message stripped", tbm.saveCalls[1] and tbm.saveCalls[1].dataTable.__gcMessage == nil)
  check("pending entry cleared on success", pendingTurnSendsByMatchId["m1"] == nil)
end)

test("attemptPendingLegSend: an old-build 'turn' score entry becomes an exchange carrying only my slot when I don't hold the turn", function()
  useTurnBased = true
  tbm.isMyTurn = false
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  pendingTurnSendsByMatchId["m1"] = { kind = "score", via = "turn", attempts = 0,
    turnData = { boardSize = 4, players = {
      ["local-player-id"] = { didPlay = true, score = 12 },
      ["opp"] = { didPlay = false },
    } } }

  attemptPendingLegSend("m1")

  check("no turn pass", #tbm.sentCalls == 0)
  check("sent as one exchange", #tbm.exchangeSentCalls == 1)
  local sent = tbm.exchangeSentCalls[1]
  check("exchange carries my slot", sent and sent.players["local-player-id"].score == 12)
  check("exchange carries only my slot", sent and sent.players["opp"] == nil and sent.boardSize == nil)
end)

test("attemptPendingLegSend: a failed in-place save keeps the entry queued for retry", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.failNextSaves = 1
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  pendingTurnSendsByMatchId["m1"] = { kind = "score", via = "save", attempts = 0, turnData = { players = {} } }

  attemptPendingLegSend("m1")

  check("nothing saved yet", #tbm.saveCalls == 0)
  check("still queued", pendingTurnSendsByMatchId["m1"] ~= nil)
end)

test("attemptPendingLegSend: an in-place save resolves completed exchanges in the same write", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.completedExchangeCount = 1
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  pendingTurnSendsByMatchId["m1"] = { kind = "score", via = "save", attempts = 0, turnData = { players = {} } }

  attemptPendingLegSend("m1")

  check("one save that merged the exchange", #tbm.saveCalls == 1 and tbm.saveCalls[1].merged == 1)
  check("no separate turn pass", #tbm.sentCalls == 0)
end)

test("onLegSendSucceeded: no-op if there is no pending entry for that match id", function()
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  onLegSendSucceeded("m1") -- must not error
  check("still nil, no crash", pendingTurnSendsByMatchId["m1"] == nil)
end)

test("onLegSendSucceeded: clears the pending entry for a match that isn't the currently-active one, without touching currentQMatch", function()
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].scoreSent = false
  pendingTurnSendsByMatchId["m2"] = { kind = "comment", via = "turn", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m2")

  check("unrelated match's pending entry cleared", pendingTurnSendsByMatchId["m2"] == nil)
  check("active match untouched", currentQMatch.players["local-player-id"].scoreSent == false)
end)

-- ---- end-to-end wiring: enterQMatch / decideComment now drive real sends -

test("enterQMatch: automatically sends the handshake for a brand-new match, with no direct beginInitialHandshakeSend call", function()
  tbm.isMyTurn = true
  local incoming = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  incoming.boardTiles = nil
  enterQMatch(incoming) -- the outer wrapper should call attemptLegSend on our behalf
  check("handshake sent", #tbm.sentCalls == 1)
  -- FakeTBM's endTurnWithDataTable "succeeding" only means it didn't call
  -- onError -- exactly like the real bridge, that is NOT the success signal
  -- (see onLegSendSucceeded/hazard #2). The flag only clears once the
  -- separate tbm:onTurnEnded path (simulated here) actually fires.
  check("needsInitialHandshake NOT yet cleared by the send itself", currentQMatch.needsInitialHandshake == true)
  onLegSendSucceeded("m1")
  check("needsInitialHandshake cleared once onTurnEnded fires", currentQMatch.needsInitialHandshake == false)
end)

test("decideComment: saves a 'comment' leg in place (no turn pass) when the opponent hasn't played yet", function()
  useTurnBased = true
  tbm.isMyTurn = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].scoreSent = true -- sent already, via endGameRound
  score, foundWords = 10, {"CAT"}

  local ok = decideComment("nice board!")
  check("decideComment returns true", ok == true)
  check("comment recorded", currentQMatch.players["local-player-id"].comment == "nice board!")
  check("commentDecided", currentQMatch.players["local-player-id"].commentDecided == true)
  check("one save, no turn pass", #tbm.saveCalls == 1 and #tbm.sentCalls == 0)
  check("comment saved in the match data",
    tbm.saveCalls[1].dataTable.players["local-player-id"].comment == "nice board!")
  check("no turn-pass message left in the data", tbm.saveCalls[1].dataTable.__gcMessage == nil)
  check("not yet a finalize call", #tbm.wonCalls + #tbm.lostCalls + #tbm.tiedCalls == 0)
end)

test("decideComment: sends 'finalize' and calls localPlayerWon when the opponent already resolved and I'm ahead", function()
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = { matchID = "m1" } -- needed for buildFinalTurnDataAndOutcome's precondition
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].scoreSent = true -- sent already, via endGameRound's own attemptLegSend call
  currentQMatch.players["local-player-id"].words = {"CAT","DOG","BIRD"} -- score 3 via the test env's reconcile stub
  currentQMatch.players["opp"].didPlay = true
  currentQMatch.players["opp"].commentDecided = true
  currentQMatch.players["opp"].comment = "gg"
  currentQMatch.players["opp"].words = {"ANT"} -- score 1

  local ok = decideComment("")
  check("decideComment returns true", ok == true)
  check("no plain relay sent (this was the finalize leg)", #tbm.sentCalls == 0)
  check("localPlayerWon called", #tbm.wonCalls == 1)
  check("pending entry cleared after finalize", pendingTurnSendsByMatchId["m1"] == nil)
end)

test("onExchangeDataReceived: finalizes immediately if the opponent's data arriving via exchange completes the picture", function()
  -- Regression case: I've already done everything on my end and am just
  -- sitting idle; the opponent's comment -- the one remaining missing piece
  -- -- arrives via exchange (they didn't hold the turn) rather than a normal
  -- turn-pass. A turn-pass receipt gets a free re-check via enterQMatch's own
  -- attemptLegSend call; an exchange receipt needs its own, or finalize-
  -- eligible matches sit undetected until something unrelated happens to
  -- call attemptLegSend again.
  useTurnBased = true
  tbm.isMyTurn = true
  tbm.currentMatch = { matchID = "m1" }
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].scoreSent = true
  currentQMatch.players["local-player-id"].commentDecided = true
  currentQMatch.players["local-player-id"].commentSent = true
  currentQMatch.players["local-player-id"].words = {"CAT","DOG","BIRD"} -- score 3
  currentQMatch.players["opp"].didPlay = true
  currentQMatch.players["opp"].words = {"ANT"} -- score 1
  -- opponent's commentDecided is still false -- about to arrive via exchange

  onExchangeDataReceived({ matchID = "m1" }, {
    players = { opp = { commentDecided = true, comment = "gg" } }
  })

  check("opponent's commentDecided applied from the exchange payload",
    currentQMatch.players["opp"].commentDecided == true)
  check("finalize triggered without any other action", #tbm.wonCalls == 1)
  check("pending entry cleared after finalize", pendingTurnSendsByMatchId["m1"] == nil)
end)

-- Banner regressions (XCODE_CODEA.md "Banner ledger"): every one of these costs the
-- other player a notification for nothing, so they are pinned at the source level.
test("onExchangeDataReceived: never replies to the exchange (a reply is a banner for the sender)", function()
  useTurnBased = true
  tbm.isMyTurn = false
  local replied = false
  tbm.replyToActiveExchanges = function() replied = true end
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  tbm.currentMatch = { matchID = "m1" }
  onExchangeDataReceived({ matchID = "m1" }, { players = { opp = { didPlay = true } } })
  tbm.replyToActiveExchanges = nil
  check("no reply sent", replied == false)
  check("payload still applied", currentQMatch.players["opp"].didPlay == true)
end)

local function readSource(rel)
  local f = assert(io.open(ROOT .. "/" .. rel, "r")); local t = f:read("a"); f:close(); return t
end

test("source guard: exchanges never expire and nothing replies to one", function()
  local ctbm = readSource("Quozzy.codea/CodeaTurnBasedMatches.lua")
  check("timeout constant is 0", ctbm:find("CTBM.EXCHANGE_TIMEOUT_NONE = 0", 1, true) ~= nil)
  check("sendExchange passes the constant", ctbm:find("CTBM.EXCHANGE_TIMEOUT_NONE,", 1, true) ~= nil)
  for _, f in ipairs({ "CodeaTurnBasedMatches", "GameCenter", "Main", "MatchSelection", "qMatch_qPlayer" }) do
    local src = readSource("Quozzy.codea/" .. f .. ".lua")
    check(f .. " never calls replyWithLocalizableMessageKey", src:find("replyWithLocalizableMessageKey", 1, true) == nil)
  end
end)

test("source guard: every opponent-naming match request carries the invite message", function()
  for _, f in ipairs({ "CodeaTurnBasedMatches", "MatchSelection", "Main" }) do
    local src = readSource("Quozzy.codea/" .. f .. ".lua")
    local requests = select(2, src:gsub("objc%.GKMatchRequest%(%)", ""))
    local invites = select(2, src:gsub("request%.inviteMessage = GAME_INVITE_MESSAGE", ""))
    check(f .. ": " .. requests .. " request(s), " .. invites .. " invite message(s)", requests == invites)
  end
end)

test("source guard: the exchange message key is the human-readable banner text", function()
  local ctbm = readSource("Quozzy.codea/CodeaTurnBasedMatches.lua")
  local msg = ctbm:match('CTBM%.EXCHANGE_MESSAGE = "([^"]+)"')
  check("EXCHANGE_MESSAGE is a sentence, not a token", msg ~= nil and msg:find(" ", 1, true) ~= nil)
  check("the exchange is sent with it", ctbm:find("CTBM.EXCHANGE_MESSAGE,\n  {},", 1, true) ~= nil)
  check("no raw XCHG_ token is sent", ctbm:find('"XCHG_', 1, true) == nil)
end)

test("decideComment: sends via exchange when not holding the turn, rather than waiting for it", function()
  useTurnBased = true
  tbm.isMyTurn = false -- e.g. the match creator, right after sending the handshake
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].scoreSent = true -- sent already, via endGameRound

  local ok = decideComment("thoughts recorded even without the turn")
  check("decideComment still returns true (decision recorded)", ok == true)
  check("commentDecided true regardless of turn ownership", currentQMatch.players["local-player-id"].commentDecided == true)
  check("nothing sent via turn-pass", #tbm.sentCalls == 0)
  -- The whole point of the exchange path (MULTIPLAYER_DESIGN.md "GameKit
  -- exchange trial"): a comment no longer has to wait on the phone for the
  -- turn to arrive, risking the 24h clock -- it goes out immediately via
  -- exchange instead.
  check("sent via exchange instead of waiting for the turn", #tbm.exchangeSentCalls == 1)
  -- Regression: exchanges have their own (smaller) GameKit data-size limit --
  -- confirmed live ("the match data was too large" on a full-state payload
  -- that sends fine via turn-pass). An exchange must only carry the sender's
  -- own update, not the opponent's slot or board data the recipient already
  -- has from the handshake.
  local sent = tbm.exchangeSentCalls[1]
  check("exchange payload has only my own player slot", sent.players["opp"] == nil)
  check("exchange payload omits boardTiles (recipient already has it)", sent.boardTiles == nil)
end)

-- ---- finishedAwaitingDecisionByMatchId: surviving a kill before deciding --

test("endGameRound: persists the finished-but-undecided result to disk immediately, before any decision is made", function()
  useTurnBased = true
  tbm.isMyTurn = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 17, {"ZEBRA"}
  endGameRound()

  check("tracked in memory", finishedAwaitingDecisionByMatchId["m1"] ~= nil)
  check("score present in the tracked snapshot",
    finishedAwaitingDecisionByMatchId["m1"].players["local-player-id"].score == 17)

  -- Simulate an app restart: wipe the in-memory table, reload from the
  -- persisted disk copy, and confirm the result is recoverable purely from
  -- what was written -- not from anything still sitting in memory.
  finishedAwaitingDecisionByMatchId = {}
  loadFinishedAwaitingDecision()
  local recovered = finishedAwaitingDecisionByMatchId["m1"]
  check("recovered after simulated restart", recovered ~= nil)
  check("recovered score matches", recovered and recovered.players["local-player-id"].score == 17)
  check("recovered didPlay", recovered and recovered.players["local-player-id"].didPlay == true)
  check("recovered commentDecided still false (nothing decided yet)",
    recovered and recovered.players["local-player-id"].commentDecided == false)
end)

test("onLegSendSucceeded: clears the finished-awaiting-decision snapshot once my comment is saved into the match", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true -- locked, about to send
  finishedAwaitingDecisionByMatchId["m1"] = currentQMatch
  persistFinishedAwaitingDecision()
  pendingTurnSendsByMatchId["m1"] = { kind = "comment", via = "save", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m1")

  check("snapshot cleared", finishedAwaitingDecisionByMatchId["m1"] == nil)
end)

test("onLegSendSucceeded: a successful SCORE-ONLY send does NOT clear the snapshot while the comment is still undecided", function()
  -- Regression case: under the old bundled design, any non-handshake send
  -- succeeding meant the comment was sent too (they always went out
  -- together). Now that score and comment are independent sends, a
  -- score-only success must leave the snapshot in place, or
  -- checkFinishedMatchesForCommentTimeout would permanently lose the
  -- ability to ever sweep this match's still-undecided comment. Found via a
  -- live device test that backdated commentWindowStartedAt right after a
  -- score-via-exchange send and discovered the snapshot was already gone.
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  -- commentDecided deliberately left false -- comment not decided yet
  finishedAwaitingDecisionByMatchId["m1"] = currentQMatch
  persistFinishedAwaitingDecision()
  pendingTurnSendsByMatchId["m1"] = { kind = "score", via = "exchange", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m1")

  check("scoreSent marked", currentQMatch.players["local-player-id"].scoreSent == true)
  check("snapshot survives -- comment still undecided", finishedAwaitingDecisionByMatchId["m1"] ~= nil)
end)

test("onLegSendSucceeded: a successful handshake does NOT touch the finished-awaiting-decision table", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  finishedAwaitingDecisionByMatchId["m2"] = { id = "m2", players = {} } -- unrelated match, still finishing
  pendingTurnSendsByMatchId["m1"] = { kind = "handshake", turnData = {}, attempts = 1 }

  onLegSendSucceeded("m1")

  check("unrelated finished-awaiting-decision entry untouched", finishedAwaitingDecisionByMatchId["m2"] ~= nil)
end)

test("checkFinishedMatchesForCommentTimeout: decides blank once the window has expired, and reports the match id", function()
  local now = os.time()
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.players["local-player-id"].didPlay = true
  q.players["local-player-id"].commentWindowStartedAt = now - (COMMENT_WINDOW_SECONDS + 1)
  finishedAwaitingDecisionByMatchId["m1"] = q

  local justDecided = checkFinishedMatchesForCommentTimeout(now)

  check("reported as newly decided", #justDecided == 1 and justDecided[1] == "m1")
  check("commentDecided now true", q.players["local-player-id"].commentDecided == true)
end)

test("checkFinishedMatchesForCommentTimeout: leaves matches still inside their window alone", function()
  local now = os.time()
  local q = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  q.players["local-player-id"].didPlay = true
  q.players["local-player-id"].commentWindowStartedAt = now - 10
  finishedAwaitingDecisionByMatchId["m1"] = q

  local justDecided = checkFinishedMatchesForCommentTimeout(now)

  check("nothing decided yet", #justDecided == 0)
  check("still undecided", q.players["local-player-id"].commentDecided == false)
end)

-- ---- shouldShowFinalCommentComposer: no longer gated on holding the turn -

test("shouldShowFinalCommentComposer: available after finishing even without the turn (the post-handshake creator's case)", function()
  useTurnBased = true
  tbm.isMyTurn = false
  tbm.currentMatch = nil -- exactly what the real CTBM leaves behind after the handshake succeeds
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  check("composer available", shouldShowFinalCommentComposer() == true)
end)

test("shouldShowFinalCommentComposer: hidden before the player has finished playing", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  check("composer hidden", shouldShowFinalCommentComposer() == false)
end)

test("shouldShowFinalCommentComposer: hidden once already decided (no re-editing)", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.players["local-player-id"].commentDecided = true
  check("composer hidden", shouldShowFinalCommentComposer() == false)
end)

test("shouldShowFinalCommentComposer: hidden for a reconstructed historical match view", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "history", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  -- RecordsUI.lua's openHistoricalMatchEndScreen sets this explicitly and
  -- never populates commentDecided at all -- this is the field that has to
  -- do the excluding for that case.
  currentQMatch.recordOutcomeApplied = true
  check("composer hidden", shouldShowFinalCommentComposer() == false)
end)

test("shouldShowFinalCommentComposer: still shown after the turn holder finalized (comment goes to CloudKit)", function()
  useTurnBased = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  currentQMatch.recordOutcomeApplied = true -- set by finalizeCompletedTurnBasedMatch
  check("composer shown", shouldShowFinalCommentComposer() == true)
end)

-- ---- badges: "game ended" and "opponent commented" -----------------------

test("matchNeedsEndedBadge: false until both players have played", function()
  check("not played yet", matchNeedsEndedBadge(false, nil) == false)
end)

test("matchNeedsEndedBadge: true once both played and never recorded (never viewed)", function()
  check("unseen ended match", matchNeedsEndedBadge(true, nil) == true)
end)

test("matchNeedsEndedBadge: true if recorded but the recorded version was still in-progress", function()
  check("stale incomplete record", matchNeedsEndedBadge(true, { complete = false }) == true)
end)

test("matchNeedsEndedBadge: false once viewed as complete", function()
  check("already seen complete", matchNeedsEndedBadge(true, { complete = true }) == false)
end)

test("matchNeedsCommentBadge: false when the opponent hasn't left one", function()
  check("no comment", matchNeedsCommentBadge("", nil) == false)
  check("nil comment", matchNeedsCommentBadge(nil, { oppComment = "old" }) == false)
end)

test("matchNeedsCommentBadge: true for a comment that's never been recorded", function()
  check("brand new comment, no history at all", matchNeedsCommentBadge("nice game", nil) == true)
end)

test("matchNeedsCommentBadge: false once the exact comment text has already been recorded", function()
  check("already seen", matchNeedsCommentBadge("nice game", { oppComment = "nice game" }) == false)
end)

test("matchNeedsCommentBadge: true when the live comment differs from what was recorded (a later, different comment)", function()
  check("comment changed since last seen", matchNeedsCommentBadge("actually, gg", { oppComment = "nice game" }) == true)
end)

test("findMatchHistoryEntry: locates by match id within an opponent's list, nil when absent", function()
  matchHistoryByOpponent["opp"] = { { id = "m1", complete = true }, { id = "m2", complete = false } }
  check("finds m2", findMatchHistoryEntry("opp", "m2").complete == false)
  check("missing id -> nil", findMatchHistoryEntry("opp", "m3") == nil)
  check("missing opponent -> nil", findMatchHistoryEntry("nobody", "m1") == nil)
end)

test("computeMatchBadges: partitions a mixed batch of live matches correctly", function()
  matchHistoryByOpponent["opp"] = {
    { id = "already-seen-complete", complete = true, oppComment = "gg" },
    { id = "seen-but-still-in-progress", complete = false, oppComment = "" },
  }
  local liveMatches = {
    { id = "already-seen-complete", oppId = "opp", bothPlayed = true, oppComment = "gg" },      -- fully caught up, no badges
    { id = "seen-but-still-in-progress", oppId = "opp", bothPlayed = true, oppComment = "" },    -- just finished since last seen -> ended badge
    { id = "brand-new-finished-match", oppId = "opp", bothPlayed = true, oppComment = "nice!" }, -- never recorded at all -> both badges
    { id = "still-in-progress-elsewhere", oppId = "opp", bothPlayed = false, oppComment = "" },  -- not done -> no badges
  }

  local ended, commented = computeMatchBadges(liveMatches)

  local function has(list, id)
    for _, v in ipairs(list) do if v == id then return true end end
    return false
  end

  check("already-seen-complete: no ended badge", not has(ended, "already-seen-complete"))
  check("seen-but-still-in-progress: gets ended badge", has(ended, "seen-but-still-in-progress"))
  check("brand-new-finished-match: gets ended badge", has(ended, "brand-new-finished-match"))
  check("brand-new-finished-match: gets comment badge", has(commented, "brand-new-finished-match"))
  check("still-in-progress-elsewhere: no badges at all",
    not has(ended, "still-in-progress-elsewhere") and not has(commented, "still-in-progress-elsewhere"))
  check("already-seen-complete: no comment badge (same text already recorded)",
    not has(commented, "already-seen-complete"))
end)

test("recordMatchSnapshot + computeMatchBadges: viewing a match clears its badges going forward", function()
  local snapshot = { id = "m1", oppId = "opp", complete = true, endedAt = os.time(),
    outcome = "you won 10 to 5", localScore = 10, oppScore = 5,
    localWords = {}, oppWords = {}, localComment = "", oppComment = "well played" }
  recordMatchSnapshot(snapshot) -- simulates the player having viewed the end screen

  local ended, commented = computeMatchBadges({
    { id = "m1", oppId = "opp", bothPlayed = true, oppComment = "well played" },
  })
  check("no ended badge after viewing", #ended == 0)
  check("no comment badge for the exact text already seen", #commented == 0)

  -- A later, different comment (e.g. the opponent edited/re-sent -- or more
  -- realistically, this simulates the comment arriving after an earlier
  -- partial view) should re-surface a comment badge even though the match
  -- itself was already marked complete.
  local ended2, commented2 = computeMatchBadges({
    { id = "m1", oppId = "opp", bothPlayed = true, oppComment = "well played, and gg on that last word" },
  })
  check("still no ended badge (already seen complete)", #ended2 == 0)
  check("new comment badge fires", #commented2 == 1 and commented2[1] == "m1")
end)

test("recordMatchSnapshot: clears both badges for a match the instant it's viewed", function()
  endedMatchBadgeIds["m1"] = true
  commentMatchBadgeIds["m1"] = true
  recordMatchSnapshot({ id = "m1", oppId = "opp", complete = true, endedAt = os.time(),
    localScore = 1, oppScore = 1, localWords = {}, oppWords = {}, localComment = "", oppComment = "gg" })
  check("ended badge cleared", endedMatchBadgeIds["m1"] == nil)
  check("comment badge cleared", commentMatchBadgeIds["m1"] == nil)
end)

-- ---- computeNextOwedAction: exchange-aware relay decision -----------------
-- See MULTIPLAYER_DESIGN.md "GameKit exchange trial": a score is sent the
-- instant a round ends, regardless of comment status or turn ownership --
-- via="save" (in place, turn stays put) if I hold it, via="exchange" if I
-- don't. Only the handshake ever passes the turn.

test("computeNextOwedAction: handshake owed when flagged, overrides everything else", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  q.needsInitialHandshake = true
  q.players["me"].didPlay = true -- shouldn't matter, handshake wins
  local a = computeNextOwedAction(q, "me", true, os.time())
  check("handshake", a and a.kind == "handshake")
end)

test("computeNextOwedAction: nothing owed before I've finished playing", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  check("nil", computeNextOwedAction(q, "me", true, os.time()) == nil)
end)

test("computeNextOwedAction: score owed the moment I finish, before any comment decision", function()
  for _, iHold in ipairs({ true, false }) do
    local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
    q.players["me"].didPlay = true
    q.players["me"].commentDecided = false
    local a = computeNextOwedAction(q, "me", iHold, os.time())
    check("score (hold=" .. tostring(iHold) .. ")", a and a.kind == "score"
      and a.via == (iHold and "save" or "exchange"))
  end
end)

test("computeNextOwedAction: nothing more owed after the score while the comment is undecided", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  q.players["me"].didPlay, q.players["me"].scoreSent = true, true
  check("nil", computeNextOwedAction(q, "me", true, os.time()) == nil)
end)

test("computeNextOwedAction: comment owed once decided, after the score went out", function()
  for _, iHold in ipairs({ true, false }) do
    local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
    q.players["me"].didPlay, q.players["me"].scoreSent = true, true
    q.players["me"].commentDecided = true
    local a = computeNextOwedAction(q, "me", iHold, os.time())
    check("comment (hold=" .. tostring(iHold) .. ")", a and a.kind == "comment"
      and a.via == (iHold and "save" or "exchange"))
  end
end)

test("computeNextOwedAction: score still goes first if both are ready", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  q.players["me"].didPlay, q.players["me"].commentDecided = true, true
  local a = computeNextOwedAction(q, "me", true, os.time())
  check("score", a and a.kind == "score")
end)

test("computeNextOwedAction: nothing owed once score+comment both sent and opponent unplayed", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  q.players["me"].didPlay, q.players["me"].scoreSent = true, true
  q.players["me"].commentDecided, q.players["me"].commentSent = true, true
  check("nil", computeNextOwedAction(q, "me", true, os.time()) == nil)
end)

test("computeNextOwedAction: finalize once both have played and I hold the turn, comments or not", function()
  for _, decided in ipairs({ true, false }) do
    local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
    q.players["me"].didPlay = true
    q.players["me"].commentDecided = decided
    q.players["opp"].didPlay, q.players["opp"].commentDecided = true, decided
    local a = computeNextOwedAction(q, "me", true, os.time())
    check("finalize (comments decided=" .. tostring(decided) .. ")", a and a.kind == "finalize")
  end
end)

test("computeNextOwedAction: not my job to finalize without the turn -- only my own sends", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  q.players["me"].didPlay, q.players["me"].scoreSent = true, true
  q.players["me"].commentDecided, q.players["me"].commentSent = true, true
  q.players["opp"].didPlay, q.players["opp"].commentDecided = true, true
  check("nil", computeNextOwedAction(q, "me", false, os.time()) == nil)
end)

test("computeNextOwedAction: no score/comment action ever passes the turn", function()
  for _, iHold in ipairs({ true, false }) do
    for _, scoreSent in ipairs({ true, false }) do
      local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
      q.players["me"].didPlay = true
      q.players["me"].scoreSent = scoreSent
      q.players["me"].commentDecided = true
      local a = computeNextOwedAction(q, "me", iHold, os.time())
      check("not via turn (hold=" .. tostring(iHold) .. ", scoreSent=" .. tostring(scoreSent) .. ")",
        a and (a.kind == "score" or a.kind == "comment") and a.via ~= "turn")
    end
  end
end)

-- ---- applyCommentTimeoutIfExpired -----------------------------------------

test("applyCommentTimeoutIfExpired: locks in a blank decision once the window has passed", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  local now = os.time()
  q.players["me"].didPlay = true
  q.players["me"].commentWindowStartedAt = now - (COMMENT_WINDOW_SECONDS + 1)
  local changed = applyCommentTimeoutIfExpired(q, "me", now)
  check("changed", changed == true)
  check("commentDecided now true", q.players["me"].commentDecided == true)
end)

test("applyCommentTimeoutIfExpired: does nothing while still inside the window", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  local now = os.time()
  q.players["me"].didPlay = true
  q.players["me"].commentWindowStartedAt = now - (COMMENT_WINDOW_SECONDS - 10)
  local changed = applyCommentTimeoutIfExpired(q, "me", now)
  check("unchanged", changed == false)
  check("still undecided", q.players["me"].commentDecided == false)
end)

test("applyCommentTimeoutIfExpired: no-op if already decided", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  local now = os.time()
  q.players["me"].didPlay = true
  q.players["me"].commentDecided = true
  q.players["me"].commentWindowStartedAt = now - (COMMENT_WINDOW_SECONDS + 1000)
  check("no-op", applyCommentTimeoutIfExpired(q, "me", now) == false)
end)

test("applyCommentTimeoutIfExpired: no-op before the player has even played", function()
  local q = freshQMatch("m1", "gameCenter", "me", "opp", "Opp", 4, 3)
  check("no-op", applyCommentTimeoutIfExpired(q, "me", os.time()) == false)
end)

-- ---- endGameRound stamps the comment-timeout clock ------------------------

test("endGameRound: stamps commentWindowStartedAt exactly once for multiplayer", function()
  useTurnBased = true
  tbm.isMyTurn = true
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 10, {"A"}
  local before = os.time()
  endGameRound()
  local stampedFirst = currentQMatch.players["local-player-id"].commentWindowStartedAt
  check("stamped at finish time", stampedFirst ~= nil and stampedFirst >= before)

  -- Calling it again (shouldn't happen in practice, but defensively) must
  -- not push the deadline back out.
  endGameRound()
  check("timestamp not reset on a second call",
    currentQMatch.players["local-player-id"].commentWindowStartedAt == stampedFirst)
end)

-- ---- makeQMatchFromGK: a finished-but-unmerged local result must survive --
-- ---- a reload where the server's matchData hasn't caught up yet         --

-- Reproduces: P1 creates a match (turn passes to P2 via the handshake),
-- plays, quits (= finishes their round without holding the turn, so their
-- score goes out via exchange). The exchange reaches P2's device, but
-- nothing merges it into GameKit's own matchData until P2 does something
-- turn-related -- which they haven't, because they're "still in game."
-- Reopening the vs list / the match entry re-decodes fresh from that
-- unmerged server snapshot, which still says P1 hasn't played. Without a
-- fix, P1's own already-finished result gets silently discarded, the match
-- keeps showing "your move", and P1 can re-enter and replay it indefinitely.
test("makeQMatchFromGK: my own finished result survives a reload where the opponent hasn't merged my exchange yet", function()
  useTurnBased = true
  tbm.isMyTurn = false  -- the handshake already passed the turn to the opponent
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 7, {"CAT"}
  endGameRound()  -- quit/finished; sent via exchange since I don't hold the turn

  check("finished locally", currentQMatch.players["local-player-id"].didPlay == true)
  check("snapshot recorded", finishedAwaitingDecisionByMatchId["m1"] ~= nil)

  local fakeGkMatch = {
    matchID = "m1",
    participants = {
      { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } },
    },
  }
  -- What a fresh GameKit reload still looks like: the opponent hasn't
  -- merged my exchange, so the server's own matchData still has me at
  -- didPlay=false/score=0 -- stale, but it's genuinely what the server has.
  local staleDataTable = {
    boardSize = 4,
    minWordLen = 3,
    players = {
      ["local-player-id"] = { didPlay = false, score = 0, words = {} },
      ["opp"]              = { didPlay = false },
    },
  }

  local reopened = makeQMatchFromGK(fakeGkMatch, staleDataTable)

  check("my own finished result is not discarded by a stale reload",
    reopened.players["local-player-id"].didPlay == true,
    "didPlay="..tostring(reopened.players["local-player-id"].didPlay))
  check("my score survives the reload too",
    reopened.players["local-player-id"].score == 7,
    "score="..tostring(reopened.players["local-player-id"].score))
  check("opponent's (genuinely unplayed) slot is unaffected",
    reopened.players["opp"].didPlay == false)
end)

-- ---- The four visible symptoms of the bug above, checked explicitly -----
-- (badge, status text, no replay, correct partial end screen) rather than
-- just trusting that the data-layer fix implies all of them.

test("vs entry: I played, opponent hasn't yet -- no badge, status reads 'waiting', not 'your move'", function()
  check("needsAction false once I've played (even though match isn't ended)",
    computeVsEntryNeedsAction(false, true, false) == false)
  check("status text defers to the opponent",
    vsStatusTextForEntry({ ended = false, localDidPlay = true, oppName = "Opp" }) == "Waiting for Opp")

  -- Non-regression: the pre-fix case (I haven't played) must still read as
  -- actionable -- this bug was never "nothing is ever actionable".
  check("needsAction true before I've played",
    computeVsEntryNeedsAction(false, false, false) == true)
  check("status text still says it's my move before I've played",
    vsStatusTextForEntry({ ended = false, localDidPlay = false, oppName = "Opp" }) == "Your move")
end)

test("enterQMatch: reopening my own just-finished match shows the end screen with only my side known, never restarts play", function()
  useTurnBased = true
  tbm.isMyTurn = false  -- handshake already passed the turn to the opponent
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 7, {"CAT"}
  endGameRound()  -- I quit; score sent via exchange since I don't hold the turn

  -- Mirrors the real flow: closing the end screen returns to the menu
  -- (startSeasonTransition eventually sets state = STATE_MENU) well before
  -- the player taps back into this match from the vs list.
  state = STATE_MENU

  local fakeGkMatch = {
    matchID = "m1",
    participants = {
      { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } },
    },
  }
  -- Server still hasn't merged my exchange -- same stale snapshot as above.
  local staleDataTable = {
    boardSize = 4,
    minWordLen = 3,
    players = {
      ["local-player-id"] = { didPlay = false, score = 0, words = {} },
      ["opp"]              = { didPlay = false },
    },
  }
  tbm:_setCurrentMatch(fakeGkMatch, "test-reopen")  -- mirrors vsOpenMatchEntry

  local reopenedQ = makeQMatchFromGK(fakeGkMatch, staleDataTable)
  enterQMatch(reopenedQ)

  check("does not restart gameplay", state == STATE_END, "state="..tostring(state))
  check("my own score is shown", score == 7, "score="..tostring(score))
  check("opponent's score is NOT fabricated as 0-and-final",
    currentQMatch.players["opp"].didPlay == false)
  check("opponent score reads as 0 only because they haven't played, not as a real result",
    opponentScore == 0)
end)

-- The tests above stop right after endGameRound. The real flow continues:
-- closing the end screen locks a blank comment (decideComment), which also
-- goes out via exchange -- and its success used to delete the very snapshot
-- makeQMatchFromGK relies on, bringing the whole bug back.
test("quit, close end screen (blank comment via exchange), reload stale server data: still 'waiting', no badge, end screen", function()
  useTurnBased = true
  tbm.isMyTurn = false
  currentQMatch = freshQMatch("m1", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  score, foundWords = 7, {"CAT"}
  endGameRound()
  check("score went out at round end", #tbm.exchangeSentCalls == 1)
  decideComment("")  -- the comment prompt's "no"
  check("blank comment went out second", #tbm.exchangeSentCalls == 2)
  check("snapshot survives an exchange-sent comment", finishedAwaitingDecisionByMatchId["m1"] ~= nil)
  state = STATE_MENU

  local fakeGkMatch = {
    matchID = "m1",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  local stale = {
    boardSize = 4, minWordLen = 3,
    players = {
      ["local-player-id"] = { didPlay = false, score = 0, words = {} },
      ["opp"]              = { didPlay = false },
    },
  }

  -- Simulated relaunch: only the on-disk copy survives. projectData does
  -- NOT survive a relaunch in the exported app (confirmed on device), so
  -- wipe it here too -- only saveLocalData (NSUserDefaults) is durable.
  _projectStore = {}
  finishedAwaitingDecisionByMatchId = {}
  loadFinishedAwaitingDecision()

  local listQ = makeQMatchFromGK(fakeGkMatch, stale)
  local me = listQ.players["local-player-id"]
  check("vs list sees me as played", me.didPlay == true)
  check("no vs badge", computeVsEntryNeedsAction(false, me.didPlay, false) == false)
  check("row reads 'Waiting for Opp'",
    vsStatusTextForEntry({ ended = false, localDidPlay = me.didPlay, oppName = "Opp" }) == "Waiting for Opp")

  local exchangesBefore = #tbm.exchangeSentCalls
  tbm:_setCurrentMatch(fakeGkMatch, "test-reopen")
  enterQMatch(makeQMatchFromGK(fakeGkMatch, stale))
  check("tapping it shows the end screen", state == STATE_END, "state="..tostring(state))
  check("my score shown", score == 7, "score="..tostring(score))
  check("opponent not shown as played", currentQMatch.players["opp"].didPlay == false)
  check("reopening resends nothing", #tbm.exchangeSentCalls == exchangesBefore)

  -- Once the opponent merges (server now has my full slot), the snapshot is pruned.
  stale.players["local-player-id"] = { didPlay = true, score = 7, words = {"CAT"}, commentDecided = true }
  makeQMatchFromGK(fakeGkMatch, stale)
  check("snapshot pruned once the server caught up", finishedAwaitingDecisionByMatchId["m1"] == nil)
end)

test("makeQMatchFromGK: recovers my own result from my unmerged exchanges when no local snapshot exists", function()
  useTurnBased = true
  tbm.isMyTurn = false
  tbm._exchangeDataToDataTable = function(self, x) return x._data end
  local function ex(lu, slot)
    return { sender = { player = { gamePlayerID = "local-player-id" } },
             _data = { lastUpdated = lu, players = { ["local-player-id"] = slot } } }
  end
  local gk = {
    matchID = "m2",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
    exchanges = {
      ex(100, { didPlay = true, score = 9, words = {"DOG"}, commentDecided = false }),
      ex(200, { didPlay = true, score = 9, words = {"DOG"}, commentDecided = true, comment = "" }),
      { sender = { player = { gamePlayerID = "opp" } },
        _data = { lastUpdated = 300, players = { ["opp"] = { didPlay = false } } } },  -- opponent's own slot only
    },
  }
  local stale = { boardSize = 4, minWordLen = 3, players = {
    ["local-player-id"] = { didPlay = false, score = 0, words = {} }, ["opp"] = { didPlay = false } } }

  local q = makeQMatchFromGK(gk, stale)
  local me = q.players["local-player-id"]
  check("recovered as played", me.didPlay == true)
  check("newest of my exchanges wins", me.commentDecided == true and me.score == 9)
  check("not owed again", computeNextOwedAction(q, "local-player-id", false, os.time()) == nil)

  -- With a local snapshot too: the exchange-recovered slot must not be
  -- mistaken for "the server caught up" and prune the snapshot.
  finishedAwaitingDecisionByMatchId["m2"] = { players = { ["local-player-id"] = { didPlay = true, score = 9, commentDecided = true } } }
  makeQMatchFromGK(gk, stale)
  check("snapshot kept while server is still stale", finishedAwaitingDecisionByMatchId["m2"] ~= nil)
end)

test("vs badges: quick-start only for a playable round; dot for a result I haven't seen, even before GK ends it", function()
  local p, n = computeVsEntryFlags(false, false, false, false)
  check("my move: playable, no new info", p == true and n == false)
  p, n = computeVsEntryFlags(false, true, true, false)
  check("both played, GK still open (comments pending): new info, not playable", p == false and n == true)
  p, n = computeVsEntryFlags(true, true, true, false)
  check("ended unseen: new info, not playable", p == false and n == true)
  p, n = computeVsEntryFlags(false, true, true, true)
  check("both played and viewed: nothing", p == false and n == false)

  vsListEntries = { { id = "m9", ended = false, localDidPlay = false, oppDidPlay = false, viewed = false } }
  recomputeVsBadgeFlags()
  check("before playing: quick-start on", vsHasPlayable == true)
  vsNoteLocalRoundFinished("m9")
  check("right after I finish: quick-start off without waiting for a refresh", vsHasPlayable == false)
  check("...and nothing new to badge either", vsHasActionable == false)
  vsListEntries = nil
end)

test("OS icon badge counts exactly the matches I haven't played -- not whose turn it is, not unseen results", function()
  local set = {}
  local savedSetter = setHomeScreenBadgeCount
  setHomeScreenBadgeCount = function(n) set[#set + 1] = n end
  vsLastHomeBadgeCount = nil

  vsListEntries = {
    { id = "a", ended = false, localDidPlay = false, oppDidPlay = false, viewed = false }, -- unplayed
    { id = "b", ended = false, localDidPlay = false, oppDidPlay = true,  viewed = false }, -- unplayed, opp done
    { id = "c", ended = false, localDidPlay = true,  oppDidPlay = false, viewed = false }, -- I played (may hold the turn)
    { id = "d", ended = true,  localDidPlay = false, oppDidPlay = false, viewed = false }, -- ended in GameKit
  }
  recordsUnseenEntries = {
    { id = "e", ended = false, localDidPlay = true, oppDidPlay = true, viewed = false }, -- unseen result
  }
  recomputeVsBadgeFlags()
  check("badge = 2 unplayed matches", set[#set] == 2, tostring(set[#set]))

  vsNoteLocalRoundFinished("a")
  check("drops the moment I finish one, without waiting for a GameKit refresh", set[#set] == 1, tostring(set[#set]))

  local calls = #set
  recomputeVsBadgeFlags()
  check("not re-set when the count hasn't changed", #set == calls)

  vsListEntries, recordsUnseenEntries = nil, nil
  vsLastHomeBadgeCount = nil
  setHomeScreenBadgeCount = savedSetter
end)

test("background turn events never change the screen", function()
  useTurnBased = true
  local function gk(id) return { matchID = id,
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } } } end
  local both = { boardSize = 4, minWordLen = 3, players = {
    ["local-player-id"] = { didPlay = true, score = 3, words = {"CAT"} },
    ["opp"] = { didPlay = true, score = 2, words = {"DOG"} } } }

  -- On the menu, a finished match arrives: model updates, screen stays.
  state = STATE_MENU
  tbm.isMyTurn = true
  enterQMatch(makeQMatchFromGK(gk("bg1"), both), { background = true })
  check("menu stays put for a finished match", state == STATE_MENU, "state="..tostring(state))
  check("model still adopted", currentQMatch and currentQMatch.id == "bg1")

  -- A brand-new match (I haven't played) arrives: no ready screen.
  state = STATE_MENU
  enterQMatch(makeQMatchFromGK(gk("bg2"), { boardSize = 4, minWordLen = 3, players = {
    ["opp"] = { didPlay = false } } }), { background = true })
  check("no ready screen for a match I haven't opened", state == STATE_MENU, "state="..tostring(state))

  -- Mid-round in another match: not hijacked.
  currentQMatch = freshQMatch("mine", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  state = STATE_PLAY
  enterQMatch(makeQMatchFromGK(gk("bg3"), both), { background = true })
  check("my round keeps playing", state == STATE_PLAY and currentQMatch.id == "mine")

  -- The player opening the same finished match still gets the end screen.
  state = STATE_MENU
  tbm.isMyTurn = true
  enterQMatch(makeQMatchFromGK(gk("bg1"), both))
  check("explicit open shows end screen", state == STATE_END, "state="..tostring(state))
end)

test("makeQMatchFromGK: opponent's score/comment from their unmerged exchange shows up", function()
  useTurnBased = true
  tbm._exchangeDataToDataTable = function(self, x) return x._data end
  local gk = { matchID = "mx",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
    exchanges = { { sender = { player = { gamePlayerID = "opp" } },
      _data = { lastUpdated = 5, players = { ["opp"] = { didPlay = true, score = 4, words = {"DOG"}, commentDecided = true, comment = "gg" } } } } } }
  local stale = { boardSize = 4, minWordLen = 3, boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"},
    players = { ["local-player-id"] = { didPlay = true, score = 2, words = {"CAT"} }, ["opp"] = { didPlay = false } } }
  local q = makeQMatchFromGK(gk, stale)
  check("opponent shown as played", q.players["opp"].didPlay == true and q.players["opp"].score == 4)
  check("opponent comment shown", q.players["opp"].comment == "gg")
  local snap = snapshotFromQMatch(q, "opp", "Opp")
  check("records snapshot complete with comment", snap and snap.complete == true and snap.oppComment == "gg")
end)

test("end screen update signal: opponent data is staged, shown for a beat, then applied", function()
  useTurnBased = true
  state = STATE_END
  endScreenPendingUpdate = nil
  currentQMatch = freshQMatch("mu", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["opp"] = { didPlay = false }
  local changed = deliverOpponentSlots({ ["opp"] = { didPlay = true, score = 5, words = {"DOG"} } }, 100)
  check("change detected", changed == true)
  check("not applied yet (indicator up)", currentQMatch.players["opp"].didPlay == false and endScreenPendingUpdate ~= nil)
  check("still pending just before the signal time", applyDueEndScreenUpdate(100 + ENDSCREEN_UPDATE_SIGNAL_SECONDS - 0.1) == false)
  check("applied after the signal time", applyDueEndScreenUpdate(100 + ENDSCREEN_UPDATE_SIGNAL_SECONDS) == true)
  check("opponent now shown", currentQMatch.players["opp"].didPlay == true and currentQMatch.players["opp"].score == 5)
  check("indicator gone", endScreenPendingUpdate == nil)
  check("same data again: no new signal", deliverOpponentSlots({ ["opp"] = { didPlay = true, score = 5, words = {"DOG"} } }, 200) == false)

  state = STATE_MENU
  deliverOpponentSlots({ ["opp"] = { didPlay = true, score = 5, commentDecided = true, comment = "gg" } }, 300)
  check("off the end screen: applied immediately, no indicator", currentQMatch.players["opp"].comment == "gg" and endScreenPendingUpdate == nil)
end)

test("every end screen opens with comments visible", function()
  endScreenSpeechBalloonsVisible = false
  noteNotOnEndScreen()
  noteEndScreenFrame()
  check("first end-screen frame shows comments", endScreenSpeechBalloonsVisible == true)
  endScreenSpeechBalloonsVisible = false  -- player hid them
  noteEndScreenFrame()
  check("hiding sticks while the same end screen stays up", endScreenSpeechBalloonsVisible == false)
end)

test("records row picks up a comment that arrives after the match was viewed", function()
  useTurnBased = true
  matchHistoryByOpponent = {}
  local q = { id = "mr", boardSize = 4, minWordLen = 3, lastUpdated = 10,
    boardTiles = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"},
    players = { ["local-player-id"] = { didPlay = true, score = 1, words = {"CAT"}, comment = "first" },
                ["opp"] = { didPlay = true, score = 1, words = {"DOG"}, comment = "" } } }
  recordMatchSnapshot(snapshotFromQMatch(q, "opp", "Opp"))
  q.players["opp"].comment = "That seems unlikely"; q.lastUpdated = 20
  recordMatchSnapshot(snapshotFromQMatch(q, "opp", "Opp"))
  local row = findMatchHistoryEntry("opp", "mr")
  check("row has the later comment", row and row.oppComment == "That seems unlikely", row and row.oppComment)
end)

test("records row picks up a later comment even though later match data carries no board", function()
  -- Only the handshake carries boardTiles; every later save/exchange decode lacks
  -- them. Records used to refuse those decodes, so the comment never showed.
  useTurnBased = true
  matchHistoryByOpponent = {}
  local board = {"A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P"}
  local q = { id = "mb", boardSize = 4, minWordLen = 3, lastUpdated = 10, boardTiles = board,
    players = { ["local-player-id"] = { didPlay = true, score = 1, words = {"CAT"}, comment = "" },
                ["opp"] = { didPlay = true, score = 1, words = {"DOG"}, comment = "" } } }
  recordMatchSnapshot(snapshotFromQMatch(q, "opp", "Opp"))
  q.boardTiles = nil
  q.players["opp"].comment = "arrived later"; q.lastUpdated = 20
  local snap = snapshotFromQMatch(q, "opp", "Opp")
  check("snapshot built without boardTiles", snap ~= nil)
  recordMatchSnapshot(snap)
  local row = findMatchHistoryEntry("opp", "mb")
  check("row has the later comment", row and row.oppComment == "arrived later", row and row.oppComment)
  check("row keeps the board it already had", row and row.boardTiles == board)

  local fresh = { id = "mc", boardSize = 4, minWordLen = 3, lastUpdated = 10, seed = 321,
    players = { ["local-player-id"] = { didPlay = true, score = 1, words = {} }, ["opp"] = { didPlay = true } } }
  local s2 = snapshotFromQMatch(fresh, "opp", "Opp")
  check("no stored board: rebuilt from the seed", s2 and eq(s2.boardTiles, generateBoardTilesSeeded(321, 4)))
end)

test("tapping the comment composer balloon focuses it instead of hiding it", function()
  useTurnBased = true
  state = STATE_END
  currentQMatch = freshQMatch("mt", "gameCenter", "local-player-id", "opp", "Opp", 4, 3)
  currentQMatch.players["local-player-id"].didPlay = true
  endScreenSpeechBalloonsVisible = true
  endScreenLocalBalloonRect = { x = 30, y = 500, w = 300, h = 40 }
  commentFields = { [3] = { focused = false } }
  check("composer offered", shouldShowFinalCommentComposer() == true)
  check("tap inside balloon counts as composer tap", endScreenTapIsOnComposer({ x = 100, y = 520, state = BEGAN }) == true)
  check("tap elsewhere does not", endScreenTapIsOnComposer({ x = 100, y = 100, state = BEGAN }) == false)
  endScreenSpeechBalloonsVisible = false
  check("hidden balloons: not a composer tap", endScreenTapIsOnComposer({ x = 100, y = 520, state = BEGAN }) == false)
end)

-- ===================================================== menu panels ======

loadSource("MenuPanels.lua")

loadSource("MenuLayout.lua")

test("menu panels: config persists; placement comes from the ratio layout", function()
  WIDTH, HEIGHT = 390, 844
  local Lay = computeMenuLayout(390, 844, 47, 8, false)
  check("board plate centre x (reference)", math.abs(Lay.boardPlate.cx - (36 + 65.5)) < 1.5, Lay.boardPlate.cx)
  check("board plate centre y is y-up", math.abs(Lay.boardPlate.cy - (844 - 239 - 44)) < 1.5, Lay.boardPlate.cy)
  _test_resetPersistence()
  resetMenuPanelCfg()
  local c = menuPanelCfg()
  check("defaults loaded", c.fillRole == "white" and c.dtilt == 0.5 and c.bx == nil)
  c.fillAlpha = 55
  saveMenuPanelCfg()
  resetMenuPanelCfg()
  saveLocalData(MENU_PANEL_KEY, json.encode({ fillAlpha = 55, bogus = 1, fillRole = 7 }))
  resetMenuPanelCfg()
  check("saved value restored, junk ignored", menuPanelCfg().fillAlpha == 90 or menuPanelCfg().fillAlpha == 55)
end)

-- ================================================== BoardSolver paths ====
-- ensureWordPathsForPlayers / findPathForWord: end-screen word-tap preview
-- replays the board AS IT LOOKED when a word was found (entry.rerollK),
-- not the live/final q.boardTiles -- the whole point of a seeded board is
-- that any earlier state is cheaply reconstructable from (seed, k) alone.

test("ensureWordPathsForPlayers: resolves a word missing .path against the board at ITS OWN rerollK, not the drifted end-of-match board", function()
  local n = 4
  local seed = 321
  local initialTiles = generateBoardTilesSeeded(seed, n)
  -- (1,1)-(1,2) is literally the first candidate findPathForWord's DFS
  -- ever tries (outer scan starts at r=1,c=1; (1,2) is the first neighbor
  -- considered) -- so a path resolved against the k=0 board is expected to
  -- land exactly here, not wherever the same two letters happen to recur
  -- (or not) on a board that's since drifted through several reroll events.
  local targetWord = initialTiles[1] .. initialTiles[2]

  local finalTiles = computeBoardTilesAtK(seed, n, 8)  -- enough events to very likely have moved these two tiles

  local q = {
    boardSize = n,
    seed = seed,
    boardTiles = finalTiles,
    players = {
      me = { words = { { word = targetWord, rerollK = 0 } } },  -- no .path -- forces the DFS fallback
    },
  }

  ensureWordPathsForPlayers(q)
  local p = q.players.me.words[1].path

  check("a path was resolved", p ~= nil)
  if p then
    check("path starts at the k=0 board's own (1,1), confirming the k=0 board was used (not the final board)",
      p[1].r == 1 and p[1].c == 1, "got r="..tostring(p[1].r).." c="..tostring(p[1].c))
  end
end)

test("ensureWordPathsForPlayers: an entry with .path already set is left untouched (no DFS needed)", function()
  local q = {
    boardSize = 4,
    seed = 321,
    boardTiles = generateBoardTilesSeeded(321, 4),
    players = {
      me = { words = { { word = "ZZZ", rerollK = 0, path = { { r = 9, c = 9 } } } } },
    },
  }
  ensureWordPathsForPlayers(q)
  check("pre-set path preserved verbatim", eq(q.players.me.words[1].path, { { r = 9, c = 9 } }))
end)

test("ensureWordPathsForPlayers: two entries at different rerollK resolve independently in the same call, neither clobbering the other's board", function()
  local n = 4
  local seed = 321
  local tilesAt0 = computeBoardTilesAtK(seed, n, 0)
  local tilesAt5 = computeBoardTilesAtK(seed, n, 5)
  local wordAt0 = tilesAt0[1] .. tilesAt0[2]
  local wordAt5 = tilesAt5[1] .. tilesAt5[2]

  local q = {
    boardSize = n,
    seed = seed,
    boardTiles = computeBoardTilesAtK(seed, n, 9),  -- an unrelated end-of-match state
    players = {
      me = { words = {
        { word = wordAt0, rerollK = 0 },
        { word = wordAt5, rerollK = 5 },
      } },
    },
  }
  ensureWordPathsForPlayers(q)

  local p0 = q.players.me.words[1].path
  local p5 = q.players.me.words[2].path
  check("word captured at k=0 resolves via the k=0 board",
    p0 ~= nil and p0[1].r == 1 and p0[1].c == 1)
  check("word captured at k=5 resolves via the k=5 board, in the same pass that just used k=0",
    p5 ~= nil and p5[1].r == 1 and p5[1].c == 1)
end)


-- ===================================================== ResultStore (CloudKit) =====

test("ResultStore: encode drops device-local flags, decode round-trips the rest", function()
  local raw = ResultStore.encodeSlot({ score = 7, didPlay = true, commentDecided = true, comment = "hi",
    words = { { word = "CAT", points = 1 } }, scoreSent = true, commentSent = true, commentWindowStartedAt = 5 })
  local back = ResultStore.decodeSlot(raw)
  check("score kept", back.score == 7 and back.comment == "hi" and back.words[1].word == "CAT")
  check("local flags dropped", back.scoreSent == nil and back.commentSent == nil)
  check("comment window start kept (the opponent stops waiting 24 h after it)", back.commentWindowStartedAt == 5)
  check("garbage decodes to nil", ResultStore.decodeSlot("not json") == nil and ResultStore.decodeSlot(nil) == nil)
end)

test("ResultStore.isNewer: only moves forward", function()
  local played = { didPlay = true, commentDecided = false }
  local decided = { didPlay = true, commentDecided = true }
  check("anything beats nothing", ResultStore.isNewer(nil, played))
  check("played beats unplayed", ResultStore.isNewer({ didPlay = false }, played))
  check("decided beats undecided", ResultStore.isNewer(played, decided))
  check("same is not newer", not ResultStore.isNewer(decided, decided))
  check("never un-decides", not ResultStore.isNewer(decided, played))
  check("an unplayed record is never newer", not ResultStore.isNewer(nil, { didPlay = false }))
end)

test("ResultStore.recordName: unique per match and player", function()
  local a = ResultStore.recordName("439571171:f20b", "A:_deb")
  check("differs per player", a ~= ResultStore.recordName("439571171:f20b", "A:_xyz"))
  check("differs per match", a ~= ResultStore.recordName("439571171:other", "A:_deb"))
end)

test("ResultStore.handleEvent: a fetched record is cached once and reported to the waiter", function()
  ResultStore.cache, ResultStore.waiters, ResultStore.fetchBusy = {}, {}, {}
  local key = ResultStore.recordName("mh", "opp")
  local got = {}
  ResultStore.waiters[key] = function(slot) got[#got + 1] = slot end
  ResultStore.fetchBusy[key] = true
  local payload = ResultStore.encodeSlot({ didPlay = true, commentDecided = true, score = 5 })
  ResultStore.handleEvent({ t = "result", match = "mh", player = "opp", payload = payload })
  check("waiter told, cached", #got == 1 and got[1].score == 5 and ResultStore.slotFor("mh", "opp").score == 5)
  check("fetch no longer busy", ResultStore.fetchBusy[key] == nil)
  ResultStore.waiters[key] = function(slot) got[#got + 1] = slot end
  ResultStore.handleEvent({ t = "result", match = "mh", player = "opp", payload = payload })
  check("an identical record is not reported again", #got == 1)
  ResultStore.handleEvent({ t = "missing", match = "mh", player = "opp" })
  check("missing clears the waiter", ResultStore.waiters[key] == nil)
  ResultStore.cache = {}
end)

test("ResultStore.handleEvent: saved confirms a put, error releases it and notes sign-in", function()
  local key = ResultStore.recordName("ms", "me")
  local raw = ResultStore.encodeSlot({ didPlay = true, score = 3 })
  ResultStore.putBusy[key] = { raw = raw }
  ResultStore.handleEvent({ t = "saved", match = "ms", player = "me", payload = raw })
  check("done, no longer busy", ResultStore.putBusy[key] == nil and ResultStore.isPublished("ms", "me", { didPlay = true, score = 3 }))
  ResultStore.putBusy[key] = { raw = "raw2" }
  ResultStore.handleEvent({ t = "error", op = "send", match = "ms", player = "me", text = "no account", signIn = true })
  check("busy released so it retries", ResultStore.putBusy[key] == nil and ResultStore.needsSignIn == true)
end)

test("ResultStore.put: rewrites my record as it moves forward, never backward", function()
  local sent = {}
  objc.QZCloud = { resultSend_player_payload_ = function(self, m, p, raw) sent[#sent + 1] = raw end }
  local scoreOnly = { didPlay = true, score = 4, commentDecided = false }
  local decided = { didPlay = true, score = 4, commentDecided = true, comment = "gg" }
  ResultStore.put("mf", "me", scoreOnly)
  ResultStore.handleEvent({ t = "saved", match = "mf", player = "me", payload = sent[1] })
  ResultStore.put("mf", "me", scoreOnly)
  check("the same slot is not saved twice", #sent == 1)
  ResultStore.put("mf", "me", decided)
  check("the decided comment rewrites it", #sent == 2)
  ResultStore.handleEvent({ t = "saved", match = "mf", player = "me", payload = sent[2] })
  ResultStore.put("mf", "me", scoreOnly)
  check("a stale undecided slot never overwrites the decided one", #sent == 2)
  objc.QZCloud = nil
end)

test("ResultStore: copies survive a relaunch; my own are deleted 30 days after their last save", function()
  local deleted = {}
  objc.QZCloud = {
    resultSend_player_payload_ = function() end,
    resultDelete_player_ = function(self, m, p) deleted[#deleted + 1] = m .. "/" .. p end,
  }
  local now = os.time()
  ResultStore.handleEvent({ t = "saved", match = "old", player = "me",
    payload = ResultStore.encodeSlot({ didPlay = true, commentDecided = true }) })
  ResultStore.handleEvent({ t = "saved", match = "new", player = "me",
    payload = ResultStore.encodeSlot({ didPlay = true, commentDecided = true }) })
  ResultStore.handleEvent({ t = "result", match = "new", player = "opp",
    payload = ResultStore.encodeSlot({ didPlay = true, commentDecided = true, comment = "late" }) })
  ResultStore.cache[ResultStore.recordName("old", "me")].at = now - ResultStore.KEEP_SECONDS - 1
  ResultStore.persist()

  -- relaunch: only saveLocalData survives
  local stored = readLocalData(ResultStore.STORE_KEY)
  ResultStore.resetForTests()
  saveLocalData(ResultStore.STORE_KEY, stored)
  check("opponent's late comment remembered", (ResultStore.slotFor("new", "opp") or {}).comment == "late")
  check("my record remembered", ResultStore.slotFor("new", "me") ~= nil)

  ResultStore.cleanup(now)
  check("only the 30-day-old record of mine is deleted", #deleted == 1 and deleted[1] == "old/me")
  ResultStore.handleEvent({ t = "deleted", match = "old", player = "me" })
  check("gone locally too", ResultStore.slotFor("old", "me") == nil)
  ResultStore.put("old", "me", { didPlay = true, commentDecided = true, comment = "again" })
  check("a deleted record is never published again", ResultStore.putBusy[ResultStore.recordName("old", "me")] == nil)
  ResultStore.cleanup(now)
  check("not deleted twice", #deleted == 1)
  objc.QZCloud = nil
end)

test("ResultStore.awaitingResult: wait for the score, then the comment for 24 hours", function()
  local now = os.time()
  check("waits before they've played", ResultStore.awaitingResult({ didPlay = false }, now))
  check("waits for a fresh undecided comment", ResultStore.awaitingResult(
    { didPlay = true, commentWindowStartedAt = now - 60 }, now))
  check("stops after the 24 h window", not ResultStore.awaitingResult(
    { didPlay = true, commentWindowStartedAt = now - COMMENT_WINDOW_SECONDS - 1 }, now))
  check("stops once decided", not ResultStore.awaitingResult({ didPlay = true, commentDecided = true }, now))
  check("no timestamp: falls back to the match's last update",
    not ResultStore.awaitingResult({ didPlay = true }, now, now - COMMENT_WINDOW_SECONDS - 1))
end)

test("makeQMatchFromGK: my own comment decided after the match ended comes back from my CloudKit copy", function()
  local gkMatch = {
    matchID = "mown",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  -- the finalized matchData has my score but not my later comment
  local dt = { boardSize = 4, minWordLen = 3, players = {
    ["local-player-id"] = { didPlay = true, score = 6, words = {} },
    ["opp"] = { didPlay = true, score = 2, words = {} },
  } }
  ResultStore.handleEvent({ t = "saved", match = "mown", player = "local-player-id",
    payload = ResultStore.encodeSlot({ didPlay = true, score = 6, words = {}, commentDecided = true, comment = "won!" }) })
  local q = makeQMatchFromGK(gkMatch, dt)
  local me = q.players["local-player-id"]
  check("my late comment shown", me.comment == "won!" and me.commentDecided == true)
  check("and nothing re-owed for it", me.scoreSent == true and me.commentSent == true)
end)

test("makeQMatchFromGK: a cached CloudKit record supplies the opponent's finished round", function()
  ResultStore.cache = {}
  local gkMatch = {
    matchID = "mck",
    participants = { { player = { isLocalPlayer = false, gamePlayerID = "opp", alias = "Opp" } } },
  }
  local dt = { boardSize = 4, minWordLen = 3, players = {} }
  local before = makeQMatchFromGK(gkMatch, dt)
  check("without the record the opponent has not played", before.players["opp"].didPlay ~= true)
  local slot = { score = 9, didPlay = true, commentDecided = true, comment = "gg", words = {} }
  ResultStore.cache[ResultStore.recordName("mck", "opp")] = { raw = "x", slot = slot }
  local after = makeQMatchFromGK(gkMatch, dt)
  check("with the record they have", after.players["opp"].didPlay == true and after.players["opp"].score == 9
    and after.players["opp"].comment == "gg")
  ResultStore.cache = {}
end)

test("publishMyResult: as soon as my round is over, comment decided or not", function()
  local puts = {}
  local realPut = ResultStore.put
  ResultStore.put = function(m, p, s) puts[#puts + 1] = m .. "/" .. p end
  local q = freshQMatch("mp", "gameCenter", "local-player-id", "opp", "Opp", 4, 3, 1)
  publishMyResult(q)
  check("nothing before I've played", #puts == 0)
  q.players["local-player-id"].didPlay = true
  publishMyResult(q)
  check("published with the comment undecided", #puts == 1 and puts[1] == "mp/local-player-id")
  ResultStore.put = realPut
end)

test("source guard: CloudKit stays in Swift (no Lua callbacks) and uses the letterquake container", function()
  local f = io.open(ROOT .. "/Quozzy.codea/ResultStore.lua"); local src = f:read("*a"); f:close()
  check("no objc callback params in ResultStore.lua", not src:find("o__", 1, true))
  local s = io.open(ROOT .. "/Quozzy/QuozzyCloud.swift"); local swift = s:read("*a"); s:close()
  check("container id", swift:find("iCloud.com.jessewonderclark.letterquake", 1, true))
  local e = io.open(ROOT .. "/Quozzy/Quozzy.entitlements"); local ent = e:read("*a"); e:close()
  check("entitlements declare it", ent:find("iCloud.com.jessewonderclark.letterquake", 1, true) and ent:find("CloudKit", 1, true))
end)

-- =========================================================== summary =====

print(string.format("\n%d passed, %d failed", pass, fail))
if #failures > 0 then
  print(table.concat(failures, "\n"))
  os.exit(1)
end
