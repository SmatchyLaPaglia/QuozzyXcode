-- Every *ByMatchId table below persists via saveLocalData (NSUserDefaults),
-- NOT saveProjectData: in the Xcode-exported app, projectData writes only
-- last until the process exits, and readProjectData then returns whatever
-- shipped in the app bundle (confirmed on device 2026-10-09; see
-- XCODE_CODEA.md). Every "survives a kill" guarantee here depends on this.
PENDING_TURN_SENDS_KEY = PENDING_TURN_SENDS_KEY or "Q_PendingTurnSends"
pendingTurnSendsByMatchId = pendingTurnSendsByMatchId or {}

function persistPendingTurnSends()
    local ok, s = pcall(json.encode, pendingTurnSendsByMatchId)
    if ok and s then saveLocalData(PENDING_TURN_SENDS_KEY, s) end
end

function loadPendingTurnSends()
    local s = readLocalData(PENDING_TURN_SENDS_KEY)
    if not s or s=="" then pendingTurnSendsByMatchId = {}; return end
    local ok, t = pcall(json.decode, s)
    pendingTurnSendsByMatchId = (ok and type(t)=="table") and t or {}
end

-- The seed I generated my own board with, for a given match id. Every
-- leg except the handshake deliberately omits boardTiles/seed now (see
-- attemptLegSend, GameCenter.lua -- a sender's own, possibly-already-
-- rerolled board has no business overwriting the recipient's
-- independent one). This table lets a fresh decode (makeQMatchFromGK)
-- recover the TRUE seed even when the incoming leg doesn't carry one
-- and currentQMatch isn't already this match (so enterQMatch_inner's
-- merge-guard doesn't apply either) -- without it, that fresh decode
-- would otherwise invent a brand-new random seed and diverge from the
-- opponent's board entirely, not just lose reroll progress. Stamped
-- once, in Board.lua's generateBoard(), the one true "I just generated
-- my own board" choke point.
BOARD_GENERATED_KEY = BOARD_GENERATED_KEY or "Q_BoardGeneratedForMatchId"
boardGeneratedForMatchId = boardGeneratedForMatchId or {}

function persistBoardGeneratedForMatchId()
    local ok, s = pcall(json.encode, boardGeneratedForMatchId)
    if ok and s then saveLocalData(BOARD_GENERATED_KEY, s) end
end

function loadBoardGeneratedForMatchId()
    local s = readLocalData(BOARD_GENERATED_KEY)
    if not s or s=="" then boardGeneratedForMatchId = {}; return end
    local ok, t = pcall(json.decode, s)
    boardGeneratedForMatchId = (ok and type(t)=="table") and t or {}
end

function markBoardGeneratedForMatchId(matchId, seed)
    if not matchId or boardGeneratedForMatchId[matchId] == seed then return end
    boardGeneratedForMatchId[matchId] = seed
    persistBoardGeneratedForMatchId()
end

-- A match I've locally finished playing but haven't yet decided a comment
-- for (see COMMENT_WINDOW_SECONDS / computeNextOwedAction). Written to disk the
-- instant a round finishes (endGameRound), not just once a decision is
-- eventually made -- otherwise a kill between finishing and deciding loses
-- the whole result, not just the send. Kept in sync by decideComment while a
-- decision is pending, and removed once onLegSendSucceeded confirms the
-- resulting send actually went through.
FINISHED_AWAITING_DECISION_KEY = FINISHED_AWAITING_DECISION_KEY or "Q_FinishedAwaitingDecision"
finishedAwaitingDecisionByMatchId = finishedAwaitingDecisionByMatchId or {}

function persistFinishedAwaitingDecision()
    local ok, s = pcall(json.encode, finishedAwaitingDecisionByMatchId)
    if ok and s then saveLocalData(FINISHED_AWAITING_DECISION_KEY, s) end
end

function loadFinishedAwaitingDecision()
    local s = readLocalData(FINISHED_AWAITING_DECISION_KEY)
    if not s or s=="" then finishedAwaitingDecisionByMatchId = {}; return end
    local ok, t = pcall(json.decode, s)
    finishedAwaitingDecisionByMatchId = (ok and type(t)=="table") and t or {}
end

-- Sweeps every locally-known finished-but-undecided match and applies the
-- comment timeout where it has expired. Pure aside from the persistence
-- calls -- no tbm/objc access -- so the caller (Main.lua, on foreground/
-- launch) is responsible for then attempting to actually send anything this
-- unblocks, the same way it already does for pendingTurnSendsByMatchId.
-- Returns a list of match ids that just became decided.
function checkFinishedMatchesForCommentTimeout(now)
  now = now or os.time()
  local justDecided = {}
  local dirty = false
  for matchId, q in pairs(finishedAwaitingDecisionByMatchId) do
    local myId = localPID()
    if applyCommentTimeoutIfExpired(q, myId, now) then
      dirty = true
      justDecided[#justDecided+1] = matchId
    end
  end
  if dirty then persistFinishedAwaitingDecision() end
  return justDecided
end


function newQMatch(id, source, localId, opponentId, opponentName, bSize, minLen, seed)
  local q = {
    id = id,
    source = source,
    localId = localId,
    opponentId = opponentId,
    opponentName = opponentName,
    boardSize = bSize,
    minWordLen = minLen,
    outcome = "pending",
    lastUpdated = os.time(),
    -- Drives the board-reroll-on-word-found feature (board.lua's
    -- computeRerollPlan/generateBoardTilesSeeded): the one true source for
    -- this match's entire board history, initial tiles through every
    -- reroll. Bounded to 31 bits so it round-trips through json.encode and
    -- GameKit's data blob without float-precision risk. Picked here (the
    -- one place a match is first created) rather than lazily, so it never
    -- needs to be invented later for a match that should already have one.
    seed = seed or math.random(1, 2147483647),
    players = {}
  }
  
  q.players[localId] = { score=0, words={}, wordTimes={}, didPlay=false, comment="", commentSentAt=nil }
  
  if opponentId then
    q.players[opponentId] = { score=0, words={}, wordTimes={}, didPlay=false, comment="", commentSentAt=nil }
  end
  
  return q
end

_lastDidPlaySig = _lastDidPlaySig or {}

function dbgDidPlay(tag, q)
    local myId = localPID()
    local otherId = nil
    
    if q and q.players then
        for pid,_ in pairs(q.players) do
            if pid ~= myId then otherId = pid break end
        end
    end
    
    local me   = q and q.players and q.players[myId] or nil
    local them = q and q.players and otherId and q.players[otherId] or nil
    
    local sig = table.concat({
        tostring(q and q.id),
        tostring(myId),
        tostring(otherId),
        tostring(me and me.didPlay),
        tostring(them and them.didPlay),
        tostring(me and me.score),
        tostring(them and them.score),
        tostring(me and me.words and #me.words or -1),
        tostring(them and them.words and #them.words or -1),
        tostring(state),
    }, "|")
    
    if _lastDidPlaySig[tag] == sig then return end
    _lastDidPlaySig[tag] = sig
    
    print("DIDPLAY:",
    tag,
    "match", q and q.id or "nil",
    "myId", myId,
    "otherId", otherId,
    "me.didPlay", me and me.didPlay,
    "them.didPlay", them and them.didPlay,
    "me.score", me and me.score,
    "them.score", them and them.score,
    "me.words#", me and me.words and #me.words or -1,
    "them.words#", them and them.words and #them.words or -1
    )
end

function ensureQMatchPlayers(q, localId, opponentId)
  if not q then return nil end
  
  q.players = q.players or {}
  
  function ensureSlot(pid)
    if not pid then return nil end
    local p = q.players[pid]
    if not p then p = {}; q.players[pid] = p end
    p.words     = p.words     or {}
    p.wordTimes = p.wordTimes or {}
    p.score     = p.score     or 0
    p.comment   = p.comment   or ""
    p.commentSentAt = p.commentSentAt or nil
    if p.didPlay == nil then p.didPlay = false end
    -- commentDecided: true once THIS player has locked in their comment
    -- decision (blank or not) — screen closed, backgrounded, or timed out.
    -- Distinct from `comment == ""`, which is ambiguous between "declined"
    -- and "hasn't looked yet". commentWindowStartedAt is stamped the moment
    -- didPlay becomes true, and is what a timeout check measures against.
    if p.commentDecided == nil then p.commentDecided = false end
    p.commentWindowStartedAt = p.commentWindowStartedAt or nil
    -- scoreSent/commentSent: local bookkeeping only (has THIS device already
    -- transmitted its own score / its own locked comment for this match) --
    -- independent flags because a score never waits on a comment decision
    -- before going out (see MULTIPLAYER_DESIGN.md "GameKit exchange trial").
    if p.scoreSent == nil then p.scoreSent = false end
    if p.commentSent == nil then p.commentSent = false end
    return p
  end
  
  ensureSlot(localId)
  ensureSlot(opponentId)

  return q
end

-- How long a player has, after finishing their round, to decide on a
-- comment (typed or explicitly blank) before their own device treats the
-- decision as timed-out-blank. Self-enforced only: whichever device is
-- sitting on the undecided comment is the one that resolves it, on its own
-- next foreground/launch — never the other player's device on their behalf.
COMMENT_WINDOW_SECONDS = COMMENT_WINDOW_SECONDS or 24 * 60 * 60

-- Pure decision function for the exchange-aware relay (see MULTIPLAYER_DESIGN.md,
-- "GameKit exchange trial" -- turnTimeout doesn't work, but exchanges do, so scores
-- and comments go out the instant they're ready rather than waiting for the turn).
-- No tbm/objc access here -- the caller supplies iHoldTurn (from tbm.isMyTurn) and
-- picks the actual send mechanism. Returns one of:
--   { kind = "handshake" }                        -- board has never gone out.
--   { kind = "score",   via = "save"|"exchange" }  -- my round is over and its score hasn't
--                                                      gone out yet (sent at once, never
--                                                      waiting on the comment).
--   { kind = "comment", via = "save"|"exchange" }  -- my comment is decided (blank counts)
--                                                      and hasn't gone out yet.
-- "exchange" means "not holding the turn": attemptPendingLegSend sends those to CloudKit
-- (ResultStore.lua), with a real GameKit exchange only where CloudKit is unavailable.
-- The handshake is the only send that passes the turn: passing it makes Apple
-- show the recipient a "your turn" banner, and banners are reserved for a newly
-- received, unplayed match. Score/comment never pass it -- the turn holder
-- writes them into the match in place ("save"), everyone else sends an exchange.
--   { kind = "finalize" }                          -- both players have played and I
--                                                      hold the turn -- close it. Comments
--                                                      don't hold the match open: they go
--                                                      through CloudKit, before or after.
--   nil                                             -- nothing owed right now.
-- Unlike computeNextOwedAction, "finalize" is only ever returned when iHoldTurn is
-- true (GameKit only lets the turn holder end a match) -- if both sides are
-- resolved but I don't hold the turn, there's nothing left for ME to do; whoever
-- does hold it will see the same finalize condition next time they check.
function computeNextOwedAction(q, myId, iHoldTurn, now)
  if not (q and q.players) then return nil end
  myId = myId or localPID()
  local me = q.players[myId]
  if not me then return nil end

  if q.needsInitialHandshake then
    return { kind = "handshake" }
  end

  -- Checked first: once both players have played and I hold the turn, end the
  -- match right away -- the finalize payload carries my whole slot anyway, and
  -- any comment still to come travels through CloudKit, which takes it after
  -- GameKit has ended the match.
  if iHoldTurn and me.didPlay then
    local opp = nil
    for pid, pdata in pairs(q.players) do
      if pid ~= myId then opp = pdata end
    end
    if opp and opp.didPlay then
      return { kind = "finalize" }
    end
  end

  local via = iHoldTurn and "save" or "exchange"
  -- My score goes out the moment my round ends; the comment prompt doesn't hold it back.
  if me.didPlay and not me.scoreSent then
    return { kind = "score", via = via }
  end
  -- Then my comment, once decided (blank counts), as a second send.
  if me.didPlay and me.commentDecided and not me.commentSent then
    return { kind = "comment", via = via }
  end

  return nil
end

-- Pure timeout check: if I finished this match's round and never decided on
-- a comment within COMMENT_WINDOW_SECONDS, lock it in as blank now. Meant to
-- run against every locally-known open match on app foreground/launch,
-- before computeNextOwedAction is consulted — mutates `me` in place and returns
-- true if it changed anything.
function applyCommentTimeoutIfExpired(q, myId, now, windowSeconds)
  if not (q and q.players) then return false end
  myId = myId or localPID()
  local me = q.players[myId]
  if not me then return false end
  now = now or os.time()
  windowSeconds = windowSeconds or COMMENT_WINDOW_SECONDS

  if me.didPlay and not me.commentDecided
     and me.commentWindowStartedAt
     and (now - me.commentWindowStartedAt) >= windowSeconds then
    me.commentDecided = true
    -- me.comment stays whatever draft (if any) was already there — an
    -- untouched draft field defaults to "" from ensureQMatchPlayers.
    return true
  end
  return false
end

-- was localPlayerId()
function localPID()
    local lp = objc.GKLocalPlayer and objc.GKLocalPlayer.localPlayer
    return (lp and (lp.gamePlayerID or lp.playerID)) or "local"
end

function startRoundFromCurrentSettings()
    defineAvatars()
    local pid, matchId, gk, src, q, otherId, otherName
    pid, matchId = localPID(), (currentQMatch and currentQMatch.id)
    
    if not matchId then
        if tbm and tbm.currentMatch then
          matchId = tbm.currentMatch.matchID
        else
          matchId = "local-"..os.time()
        end
    end
    
  src = (tbm and tbm.currentMatch) and "CTBM" or "local"
    
    otherId   = currentOpponentID
    otherName = opponentAlias
    
  if useTurnBased and currentQMatch and currentQMatch.id and currentQMatch.players then
    currentQMatch = ensureQMatchPlayers(currentQMatch, pid, otherId)
  else
    q = newQMatch(matchId, src, pid, otherId, otherName, boardSize, MIN_WORD_LEN)
    q.timeLimit, q.status = timeOptions[timeOptionIndex], "inProgress"
    currentQMatch = ensureQMatchPlayers(q, pid, otherId)
  end
    print("ROUND tiles sig (start):", currentQMatch and currentQMatch.boardTiles and table.concat(currentQMatch.boardTiles, "") or "nil")

    score, foundWords, foundWordsSet = 0, {}, {}
    lastWord, lastWordValid = "", false
    timeRemaining = timeOptions[timeOptionIndex]
    currentQMatch.rerollK = 0

    if resetWordListScroll then resetWordListScroll() end
    confetti, confettiActive = {}, false
    
    generateBoard(currentQMatch)
    state = STATE_READY
end

function makeDebugQMatch()
    local idx, opp, matchId, myId, q, qp, avatar, fakeWords, slot
    if not FAKE_OPPONENTS or #FAKE_OPPONENTS==0 then return nil end
    
    idx, opp = math.random(1,#FAKE_OPPONENTS), FAKE_OPPONENTS[math.random(1,#FAKE_OPPONENTS)]
    matchId = string.format("debug-%s-%d-%d", opp.id, os.time(), math.random(1000,9999))
    myId = localPID()
    
    q = newQMatch(matchId, "debug", myId, opp.id, opp.name, boardSize, MIN_WORD_LEN)
    q.status, q.isMyTurn, q.lastUpdated, q.rawMatchData = "theirTurn", true, os.time(), nil
    q.config = { boardSize=boardSize, minWordLen=MIN_WORD_LEN, timeLimit=nil, variant=nil }
    q.boardTiles = q.boardTiles or generateBoardTiles(boardSize, DICE_4x4, DICE_5x5, DICE_6x6)
    
    fakeWords = {"ALPHA","BRAVO","CHARLIE","DELTA","ECHO","FOXTROT","GOLF","HOTEL","INDIA","JULIET","ALPHA","BRAVO","CHARLIE","DELTA","ECHO","FOXTROT","GOLF","HOTEL","INDIA","JULIET"}
    
    slot = q.players[opp.id]
    slot.words = fakeWords
    slot.wordTimes = slot.wordTimes or {}
    slot.didPlay = true
    
    q = ensureQMatchPlayers(q, myId, opp.id)
    
    qp = getOrCreateQPlayer(opp.id, opp.name)
    if qp and ensureAvatarForOpponent then
        avatar = ensureAvatarForOpponent(opp.id, opp.name)
        if avatar then qp.avatar, qp.avatarStatus = avatar, "ready" end
    end
    
    do
        local them = q and q.players and q.players[opp.id]
    end
        dbgDidPlay("makeDebugQMatch return", q)
    
    return q
end

function firstNonLocalParticipant(gkMatch)
    local p,pl
    if not (gkMatch and gkMatch.participants) then return nil end
    for i=1,#gkMatch.participants do
        p = gkMatch.participants[i]; pl = p and p.player
        if pl and not pl.isLocalPlayer then return pl end
    end
end

local function firstNonLocalParticipantSlot(gkMatch)
    if not (gkMatch and gkMatch.participants) then return nil end
    for i = 1, #gkMatch.participants do
        local p = gkMatch.participants[i]
        local pl = p and p.player
        if pl then
            if not pl.isLocalPlayer then return p end
        else
            -- No player object yet; this is still a non-local slot candidate.
            return p
        end
    end
end

local function nonLocalSlotState(gkMatch)
  local p = firstNonLocalParticipantSlot(gkMatch)
  if not p then return nil end
  
  if p.player then
    return "assigned"
  end
  
  local enum = objc and objc.enum and objc.enum.GKTurnBasedParticipantStatus
  local s = p.status
  if enum and s then
    if enum.matching and s == enum.matching then return "matching" end
    if enum.invited and s == enum.invited then return "invited" end
    if enum.declined and s == enum.declined then return "declined" end
    if enum.done and s == enum.done then return "done" end
  end
  
  return "unresolved"
end

-- Applies an incoming players-patch (the shape both a turn-pass's dataTable.players
-- and a GameKit exchange's payload.players carry) onto an already-constructed
-- qMatch's players table. Shared so data arriving via either channel is applied
-- identically (see MULTIPLAYER_DESIGN.md "GameKit exchange trial"). Includes
-- commentDecided, which the original inline version of this logic (formerly
-- duplicated in makeQMatchFromGK) omitted -- harmless for the old bundled-send
-- design (receiving the opponent's "result" leg at all already implied they'd
-- decided), but computeNextOwedAction's "finalize" check reads opp.commentDecided
-- directly, so it must actually be relayed now.
function applyIncomingPlayersPatch(q, patchPlayers)
  if not (q and q.players and type(patchPlayers) == "table") then return end
  for pid, patch in pairs(patchPlayers) do
    if type(pid) == "string" and type(patch) == "table" then
      q.players[pid] = q.players[pid] or {}
      local slot = q.players[pid]
      if patch.score ~= nil then slot.score = patch.score end
      if patch.words ~= nil then slot.words = patch.words end
      if patch.wordTimes ~= nil then slot.wordTimes = patch.wordTimes end
      if patch.didPlay ~= nil then slot.didPlay = patch.didPlay end
      if patch.comment ~= nil then slot.comment = patch.comment end
      if patch.commentSentAt ~= nil then slot.commentSentAt = patch.commentSentAt end
      if patch.commentDecided ~= nil then slot.commentDecided = patch.commentDecided end
    end
  end
end

-- The newest copy of my own player slot among the exchanges I sent on this
-- match that the turn holder hasn't merged into matchData yet (merged ones
-- disappear from gkMatch.exchanges). nil if none.
function latestOwnExchangeSlot(gkMatch, localId)
  return latestExchangeSlot(gkMatch, localId)
end

-- The newest player slot `senderId` sent about themselves in an exchange still on
-- this match (not yet merged into matchData). Works for my own exchanges and for
-- the opponent's ones I received.
function latestExchangeSlot(gkMatch, senderId)
  local localId = senderId
  local best, bestTs = nil, -1
  pcall(function()
    local ex = gkMatch.exchanges
    if not (ex and tbm and tbm._exchangeDataToDataTable) then return end
    -- Never read x.sender: on some matches (seen with old/cleared ones) its
    -- player's gamePlayerID comes back as an uninitialized NSString, and LuaKit
    -- converting it throws an Objective-C exception -- which pcall can't catch.
    -- In the simulator that aborted the app; on device it silently killed the
    -- render thread (the "frozen end screen"). The payload itself identifies the
    -- sender: an exchange carries only its sender's own player slot.
    for i = 1, #ex do
      local x = ex[i]
      local d = x and tbm:_exchangeDataToDataTable(x)
      local players = d and type(d.players) == "table" and d.players
      local slot = players and players[localId]
      local onlySender = true
      if players then for pid in pairs(players) do if pid ~= localId then onlySender = false end end end
      local ts = tonumber(d and d.lastUpdated) or 0
      if type(slot) == "table" and onlySender and ts >= bestTs then best, bestTs = slot, ts end
    end
  end)
  return best
end

function makeQMatchFromGK(gkMatch, dataTable)
  if dataTable and type(dataTable) ~= "table" then
    print("GC WARN: dataTable is not a table, type=", type(dataTable))
    return nil
  end
  if not gkMatch then
    print("GC WARN: makeQMatchFromGK called with nil match")
    return nil
  end
  
  local localId = localPID()
  local pl = firstNonLocalParticipant(gkMatch)
  
  local matchId =
  gkMatch.matchID or gkMatch.matchId or gkMatch.matchIdentifier or gkMatch.id
  if not matchId then
    print("GC WARN: GK match has no id")
    return nil
  end
  
  local opponentId =
  (pl and (pl.gamePlayerID or pl.playerID)) or nil
  local opponentPlayerID =
  (pl and pl.playerID) or nil
  local opponentName =
  (pl and (pl.alias or pl.displayName)) or nil
  devLog("COMMENT_DBG makeQMatchFromGK: matchId=", matchId, "localId=", localId, "pl=", tostring(pl~=nil), "opponentId=", tostring(opponentId), "opponentPlayerID=", tostring(opponentPlayerID), "hasDataTablePlayers=", tostring(dataTable and type(dataTable.players)=="table"))
  
  local requestedBoardSize =
    (tbm and tbm.pendingRequestedBoardSize) or boardSize
  local requestedMinWordLen =
    (tbm and tbm.pendingRequestedMinWordLen) or MIN_WORD_LEN

  -- shell qMatch
  local q = newQMatch(
  matchId,
  "gameCenter",
  localId,
  opponentId,
  opponentName,
  (dataTable and dataTable.boardSize) or requestedBoardSize,
  (dataTable and dataTable.minWordLen) or requestedMinWordLen,
  -- Only the handshake leg carries seed now (see attemptLegSend); every
  -- later leg falls back to the seed I cached when I generated my own
  -- board for this match, so a fresh decode never invents a new random
  -- one and diverges from the opponent's board.
  (dataTable and dataTable.seed) or boardGeneratedForMatchId[matchId]
  )
  
  q.opponentPlayerID = opponentPlayerID
  q.boardTiles   = dataTable and dataTable.boardTiles or q.boardTiles
  if dataTable and type(dataTable.commentPhase) == "table" then
    q.commentPhase = dataTable.commentPhase
  end
  do
    local inferred = inferBoardSizeFromTiles and inferBoardSizeFromTiles(q.boardTiles) or nil
    if inferred and areBoardTilesValidForSize and areBoardTilesValidForSize(q.boardTiles, inferred) then
      q.boardSize = inferred
    end
  end
  q.lastUpdated  = (dataTable and dataTable.lastUpdated) or os.time()
  q.remoteSlotState = nonLocalSlotState(gkMatch)
  
  -- apply players patch (THIS is the important part)
  if dataTable and type(dataTable.players) == "table" then
    applyIncomingPlayersPatch(q, dataTable.players)
  end
  
  ensureQMatchPlayers(q, localId, opponentId)

  -- My own result for this match can be more current locally than what the
  -- server has recorded: a score/comment sent via exchange only reaches the
  -- opponent's device immediately -- it isn't folded into GameKit's own
  -- matchData until THEY merge it, on their next turn-pass or finalize.
  -- Until then, a fresh reload (vs list refresh, reopening the match) still
  -- decodes the pre-finish server snapshot for my own slot.
  -- finishedAwaitingDecisionByMatchId holds exactly my own most recent
  -- locally-known result for this match (set by endGameRound, kept current
  -- by decideComment, cleared only once my own comment has actually sent) --
  -- prefer it over whatever this decode says about me specifically; nobody
  -- but me can correctly report my own result anyway.
  -- Second source for the same thing, one that needs no local storage at
  -- all: my own sent-but-unmerged exchanges are still on the GK match
  -- (the sender can read them in gkMatch.exchanges, each carrying my whole
  -- player slot -- confirmed on device). Recovers my result even if the
  -- local snapshot was lost.
  -- What GameKit's own matchData says about me, before either overlay
  -- below replaces it -- the snapshot prune must judge the server, not a
  -- slot recovered from my own exchanges.
  local serverMe = q.players[localId]
  do
    local mine = latestOwnExchangeSlot(gkMatch, localId)
    if mine and mine.didPlay == true and not (serverMe and serverMe.didPlay == true
        and (serverMe.commentDecided == true or mine.commentDecided ~= true)) then
      -- It got here by being sent, so don't owe it again.
      mine.scoreSent = true
      mine.commentSent = mine.commentDecided == true
      q.players[localId] = mine
    end
  end

  -- Same for the opponent: their score/comment sent by exchange while I wasn't
  -- looking at this match is on the GK match even though matchData doesn't have
  -- it yet (it only lands there when the turn holder merges). Without this, a
  -- match the opponent finished long ago opened showing only my side.
  if opponentId then
    local theirs = latestExchangeSlot(gkMatch, opponentId)
    local serverOpp = q.players[opponentId]
    if theirs and theirs.didPlay == true and not (serverOpp and serverOpp.didPlay == true
        and (serverOpp.commentDecided == true or theirs.commentDecided ~= true)) then
      q.players[opponentId] = theirs
    end
  end

  -- Third source, the reliable one: the opponent's own CloudKit result record, cached by
  -- ResultStore (fetched on every refresh; see ResultStore.lua). It's also the only source
  -- of a comment made after GameKit ended the match.
  if opponentId and ResultStore then
    local ck = ResultStore.slotFor(matchId, opponentId)
    if ck and ResultStore.isNewer(q.players[opponentId], ck) then
      q.players[opponentId] = ck
    end
  end

  -- Same for my own side: my last confirmed CloudKit save (e.g. a comment decided after the
  -- turn holder ended the match, which matchData will never hold). It's out, so nothing is owed.
  local ckMe = ResultStore and ResultStore.slotFor(matchId, localId) or nil
  if ckMe and ResultStore.isNewer(q.players[localId], ckMe) then
    local copy = {}
    for k, v in pairs(ckMe) do copy[k] = v end
    copy.scoreSent = true
    copy.commentSent = copy.commentDecided == true
    q.players[localId] = copy
  end

  local finished = finishedAwaitingDecisionByMatchId[matchId]
  if finished and finished.players and finished.players[localId] then
    local fin = finished.players[localId]
    if (serverMe and serverMe.didPlay == true and serverMe.commentDecided == true)
       or (ckMe and ckMe.commentDecided == true and fin.commentDecided == true) then
      -- The server has caught up on everything I know about my own side
      -- (the opponent merged my exchanges, or a turn-pass carried them, or
      -- CloudKit holds my decided comment -- the overlay above covers it), so
      -- the snapshot has nothing left to protect -- onLegSendSucceeded
      -- deliberately leaves exchange-sent ones here for exactly this.
      finishedAwaitingDecisionByMatchId[matchId] = nil
      persistFinishedAwaitingDecision()
    else
      q.players[localId] = finished.players[localId]
    end
  end

  do
    local keys = {}; for k in pairs(q.players) do keys[#keys+1] = k end
    devLog("COMMENT_DBG makeQMatchFromGK final players slots:", table.concat(keys, " | "))
  end
  dbgDidPlay("makeQMatchFromGK", q)
  return q
end

-- GCDebug.lua
FAKE_OPPONENTS = FAKE_OPPONENTS or {
    { id = "fake-op-amy",   name = "Amy Bot"      },
    { id = "fake-op-bob",   name = "Bobulous"     },
    { id = "fake-op-chi",   name = "Chi Master"   },
    { id = "fake-op-dee",   name = "Dee Wordly"   },
    { id = "fake-op-eli",   name = "Eli Gamer"    },
}

function ensureQPlayerForQMatch(q)
    if not q then return nil end
    
    local id   = q.opponentId
    or q.opponentID
    or q.opponentKey  -- if you later add one
    
    local name = q.opponentName
    or q.opponentAlias
    or "Opponent"
    
    return getOrCreateQPlayer(id or name, name)
end

function getOrCreateQPlayer(id, name)
    if not id and not name then
        return nil
    end
    
    local key = id or name          -- fallback to name if no stable id
    local qp  = qPlayersById[key]
    
    if not qp then
        qp = {
            id              = key,
            name            = name or "Opponent",
            avatar          = nil,          -- UIImage (from GameKit)
            avatarStatus    = "pending",    -- "pending" | "loading" | "ready" | "failed"
            lastAvatarFetch = 0,            -- os.time() when last fetched
        }
        qPlayersById[key] = qp
        table.insert(qPlayersList, qp)
    else
        -- keep display name fresh
        if name and name ~= "" then
            qp.name = name
        end
    end
    
    return qp
end

function openDebugCommentPhasePreview()
    local q = makeDebugQMatch()
    if not q then
        print("GCDBG: could not create debug qMatch for comment preview")
        return
    end

    local myId = localPID()
    local oppId = nil
    for pid, _ in pairs(q.players or {}) do
        if pid ~= myId then
            oppId = pid
            break
        end
    end
    if not oppId then
        print("GCDBG: comment preview missing opponent slot")
        return
    end

    q.players[myId] = q.players[myId] or {}
    q.players[oppId] = q.players[oppId] or {}

    -- A's perspective: I played first, opponent hasn't played yet
    q.players[myId].didPlay        = true
    q.players[myId].score          = q.players[myId].score or 17
    q.players[myId].words          = q.players[myId].words or {"ALPHA", "BETA", "GAMMA"}
    q.players[myId].comment        = ""
    q.players[myId].commentSentAt  = nil

    q.players[oppId].didPlay       = false
    q.players[oppId].score         = 0
    q.players[oppId].words         = {}
    q.players[oppId].comment       = ""
    q.players[oppId].commentSentAt = nil

    q.pendingFinalOutcome = "win"
    q.awaitingCommentBeforeFinalization = true
    q.lastUpdated = os.time()

    currentQMatch = ensureQMatchPlayers(q, myId, oppId)
    if tbm then
        tbm.currentMatch = {
            matchID = q.id,
            participants = {}
        }
        tbm.isMyTurn = true
    end

    if enterQMatch then
        enterQMatch(currentQMatch)
    else
        useTurnBased = true
        currentMatchID = q.id
        currentOpponentID = oppId
        opponentAlias = q.otherName or q.opponentName or "Opponent"
        score = tonumber(q.players[myId].score) or 0
        opponentScore = tonumber(q.players[oppId].score) or 0
        foundWords = q.players[myId].words or {}
        foundWordsSet = {}
        for _, w in ipairs(foundWords) do
            if type(w) == "string" then
                foundWordsSet[w] = true
            end
        end
        state = STATE_END
    end

    endScreenSpeechBalloonsVisible = true
    endScreenCommentDraft = ""

    print("GCDBG: opened comment phase preview for match", q.id, "vs", opponentAlias)
end

function openDebugBothBalloonsPreview()
    local q = makeDebugQMatch()
    if not q then print("GCDBG: could not create debug qMatch") return end

    local myId = localPID()
    local oppId = nil
    for pid, _ in pairs(q.players or {}) do
        if pid ~= myId then oppId = pid break end
    end
    if not oppId then print("GCDBG: both-balloons preview missing opponent slot") return end

    q.players[myId]  = q.players[myId]  or {}
    q.players[oppId] = q.players[oppId] or {}

    -- B's perspective: both played, opponent (A) left a comment, I haven't yet
    q.players[myId].didPlay        = true
    q.players[myId].score          = 15
    q.players[myId].words          = {"DELTA", "EPSILON", "ZETA"}
    q.players[myId].comment        = ""
    q.players[myId].commentSentAt  = nil

    q.players[oppId].didPlay       = true
    q.players[oppId].score         = 17
    q.players[oppId].words         = {"ALPHA", "BETA", "GAMMA"}
    q.players[oppId].comment       = "Nice board. I missed two obvious ones."
    q.players[oppId].commentSentAt = os.time() - 90

    q.pendingFinalOutcome = "loss"
    q.awaitingCommentBeforeFinalization = true

    currentQMatch = ensureQMatchPlayers(q, myId, oppId)
    if tbm then
        tbm.currentMatch = { matchID = q.id, participants = {} }
        tbm.isMyTurn = true
    end

    if enterQMatch then
        enterQMatch(currentQMatch)
    else
        useTurnBased = true
        currentMatchID = q.id
        currentOpponentID = oppId
        opponentAlias = q.otherName or q.opponentName or "Opponent"
        score = q.players[myId].score or 0
        foundWords = q.players[myId].words or {}
        foundWordsSet = {}
        for _, w in ipairs(foundWords) do
            if type(w) == "string" then foundWordsSet[w] = true end
        end
        state = STATE_END
    end

    endScreenSpeechBalloonsVisible = true
    endScreenCommentDraft = ""
    print("GCDBG: opened both-balloons preview for match", q.id)
end

function openDebugPostMatchReview()
    local q = makeDebugQMatch()
    if not q then print("GCDBG: could not create debug qMatch") return end

    local myId = localPID()
    local oppId = nil
    for pid, _ in pairs(q.players or {}) do
        if pid ~= myId then oppId = pid break end
    end
    if not oppId then return end

    q.players[myId]  = q.players[myId]  or {}
    q.players[oppId] = q.players[oppId] or {}

    -- Post-match: both played, both commented, match is over
    q.players[myId].didPlay        = true
    q.players[myId].score          = 15
    q.players[myId].words          = {"DELTA", "EPSILON", "ZETA"}
    q.players[myId].comment        = "Ha, yeah — QUILT was hiding in plain sight."
    q.players[myId].commentSentAt  = os.time() - 30

    q.players[oppId].didPlay       = true
    q.players[oppId].score         = 17
    q.players[oppId].words         = {"ALPHA", "BETA", "GAMMA"}
    q.players[oppId].comment       = "Nice board. I missed two obvious ones."
    q.players[oppId].commentSentAt = os.time() - 90

    q.pendingFinalOutcome = "loss"
    q.awaitingCommentBeforeFinalization = false

    currentQMatch = ensureQMatchPlayers(q, myId, oppId)
    if tbm then
        tbm.currentMatch = { matchID = q.id, participants = {} }
        tbm.isMyTurn = false
    end

    if enterQMatch then
        enterQMatch(currentQMatch)
    else
        useTurnBased = true
        currentMatchID = q.id
        currentOpponentID = oppId
        opponentAlias = q.otherName or q.opponentName or "Opponent"
        score = q.players[myId].score or 0
        foundWords = q.players[myId].words or {}
        foundWordsSet = {}
        for _, w in ipairs(foundWords) do
            if type(w) == "string" then foundWordsSet[w] = true end
        end
        state = STATE_END
    end

    endScreenSpeechBalloonsVisible = true
    endScreenCommentDraft = ""
    print("GCDBG: opened post-match review preview for match", q.id)
end

function setupGCDebugParameters()
  parameter.action("Dump Opponent Records", function()
    dumpOpponentRecords()
  end)
    -- somewhere in your GC debug setup
    parameter.action("Debug: Simulate Incoming Turn", function()
        local q = makeDebugQMatch()
        if not q then
            print("GCDBG: could not create debug qMatch")
            return
        end
        storePendingTurnMatch(q)

        -- keep badge in sync with new pending matches
        if updateMatchBadgeStatus then
            updateMatchBadgeStatus()
        end
        
        print("GCDBG: added debug match vs", q.otherName or "?", "otherId:", q.otherId or "?", "playersHasOther:", (q.players and q.otherId and q.players[q.otherId]) and "yes" or "no", "matchId:", q.id)
    end)
    parameter.action("Debug: Clear All Matches", function()
      tbm:clearAllMatches()
    end)
    parameter.action("GCDBG_LoadLocalAvatar", function()
        loadLocalPlayerAvatar()
    end)
    parameter.action("Debug: End Screen (first to play)", function()
        openDebugCommentPhasePreview()
    end)
    parameter.action("Debug: End Screen (second to play)", function()
        openDebugBothBalloonsPreview()
    end)
    parameter.action("Debug: End Screen (post-match review)", function()
        openDebugPostMatchReview()
    end)
end

-- Canonical: opponent key for whatever match is on screen right now
function opponentKeyForCurrentMatch()
    local q = currentQMatch
    if not q then return nil end
    return q.otherId or q.opponentId or (q.otherName or q.opponentName or opponentAlias or "Opponent")
end
