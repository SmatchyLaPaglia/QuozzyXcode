-- ResultStore: each player's round (score, words, comment) mirrored to CloudKit.
--
-- Why: GameKit only tells the other phone about a result through an exchange or an in-place
-- save, and neither reliably produces an event, so a waiting opponent could sit on a stale
-- match for hours. A CloudKit record is simply there to be read: each player writes ONE record
-- of their own (public database, named after match + player, so nobody can overwrite the
-- other's) and the opponent's device fetches it whenever it refreshes the match.
-- The record is written as soon as the round ends (score) and rewritten once the comment is
-- decided, which may be after GameKit has ended the match: comments live only here and in each
-- device's local copy (RS.cache, persisted). GameKit still owns matchmaking, the handshake, turns
-- and ending the match. No pushes: the app reads on open/refresh. Each device deletes its own
-- records RS.KEEP_SECONDS after their last save (RS.cleanup). Spec: STRUCTURE.md "CloudKit result store".
--
-- The CloudKit work is in Swift (Quozzy/QuozzyCloud.swift, class QZCloud) and NEVER calls Lua: a Lua
-- callback from CloudKit crashed LuaKit on device (see STRUCTURE.md). Lua calls QZCloud's methods and
-- collects what happened with `objc.QZCloud.poll` (JSON text) from ResultStore.pump(), once per few
-- frames. Without QZCloud (Codea editor, tests) everything is a quiet no-op.
ResultStore = ResultStore or {}
local RS = ResultStore

RS.enabled = (RS.enabled == nil) and true or RS.enabled
RS.FETCH_MIN_INTERVAL = 6          -- seconds between fetches of the same record
RS.POLL_EVERY = 15                 -- frames between polls of the Swift event queue
RS.KEEP_SECONDS = 30 * 24 * 3600   -- my record is deleted this long after its last save
RS.FORGET_SECONDS = 90 * 24 * 3600 -- local copies (and delete tombstones) are dropped after this
RS.CLEANUP_EVERY = 3600            -- seconds (ElapsedTime) between cleanup passes
RS.STORE_KEY = "RS_Records"
-- key -> { raw, slot, at (os.time of last save/fetch), match, player, mine, gone }
-- Persisted (raw only, not slot): a late comment must survive a relaunch, and `mine` entries are
-- both the cleanup ledger and the forward-only guard for my own record.
RS.cache = RS.cache or {}
RS.putBusy = RS.putBusy or {}      -- key -> { raw, slot } currently being saved
RS.putQueued = RS.putQueued or {}  -- key -> {matchId, playerId, slot} waiting for the save in flight
RS.deleteBusy = RS.deleteBusy or {}
RS.fetchBusy = RS.fetchBusy or {}  -- key -> true while a fetch is in flight
RS.fetchAt = RS.fetchAt or {}      -- key -> time of the last fetch start
RS.waiters = RS.waiters or {}      -- key -> onChanged(slot) for the fetch in flight
RS.lastError = RS.lastError or nil
RS.needsSignIn = RS.needsSignIn or false   -- a send/fetch failed for lack of an iCloud account

-- Fields of a player slot that only mean something on the device that owns it.
-- (commentWindowStartedAt is sent: the opponent stops waiting for a comment 24 h after it.)
local LOCAL_ONLY = { scoreSent = true, commentSent = true }

local frames = 0
local loaded = false
local function nowT() return ElapsedTime or os.clock() end
local function log(...) if devLog then devLog("RS", ...) end end

-- Identifies a match+player pair in this module's tables (the Swift side builds its own record name).
function RS.recordName(matchId, playerId)
  return tostring(matchId) .. "|" .. tostring(playerId)
end

function RS.encodeSlot(slot)
  if type(slot) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(slot) do if not LOCAL_ONLY[k] then out[k] = v end end
  local ok, raw = pcall(json.encode, out)
  return ok and raw or nil
end

function RS.decodeSlot(raw)
  if type(raw) ~= "string" or raw == "" then return nil end
  local ok, t = pcall(json.decode, raw)
  if ok and type(t) == "table" then return t end
  return nil
end

-- Would `incoming` tell me something `current` doesn't? Same forward-only rule as
-- mergeOpponentSlot: a result never un-plays, a comment never un-decides.
function RS.isNewer(current, incoming)
  if type(incoming) ~= "table" or incoming.didPlay ~= true then return false end
  if type(current) ~= "table" or current.didPlay ~= true then return true end
  if incoming.commentDecided == true and current.commentDecided ~= true then return true end
  return false
end

-- Do two slots say the same thing? Compared by content, not encoded text: json.encode's key
-- order isn't fixed, so one slot can encode to different strings.
function RS.sameResult(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  return (a.didPlay == true) == (b.didPlay == true)
    and (a.commentDecided == true) == (b.commentDecided == true)
    and (a.comment or "") == (b.comment or "")
    and (tonumber(a.score) or 0) == (tonumber(b.score) or 0)
    and #(a.words or {}) == #(b.words or {})
end

-- Would replacing `current` with `incoming` undo something (the reverse of isNewer)?
function RS.isBehind(current, incoming)
  if type(current) ~= "table" then return false end
  if type(incoming) ~= "table" then return true end
  if current.didPlay == true and incoming.didPlay ~= true then return true end
  if current.commentDecided == true and incoming.commentDecided ~= true then return true end
  return false
end

-- Is a player's comment still worth waiting for? True until their record says they played and
-- decided, or until COMMENT_WINDOW_SECONDS after their round ended (their own device would have
-- timed it out to blank by then, if it ever runs again). `fallbackStart` stands in for a slot
-- without commentWindowStartedAt (older builds); with neither, keep waiting.
function RS.awaitingResult(slot, now, fallbackStart)
  if type(slot) ~= "table" or slot.didPlay ~= true then return true end
  if slot.commentDecided == true then return false end
  local started = tonumber(slot.commentWindowStartedAt) or tonumber(fallbackStart)
  if not started then return true end
  local window = COMMENT_WINDOW_SECONDS or 24 * 60 * 60
  return ((now or os.time()) - started) < window
end

function RS.persist()
  local out = {}
  for key, c in pairs(RS.cache) do
    out[key] = { raw = c.raw, at = c.at, match = c.match, player = c.player, mine = c.mine, gone = c.gone }
  end
  local ok, txt = pcall(json.encode, out)
  if ok and txt and saveLocalData then saveLocalData(RS.STORE_KEY, txt) end
end

-- Reads the persisted copies once, dropping those older than FORGET_SECONDS.
function RS.load(now)
  if loaded then return end
  loaded = true
  local txt = readLocalData and readLocalData(RS.STORE_KEY)
  if type(txt) ~= "string" or txt == "" then return end
  local ok, t = pcall(json.decode, txt)
  if not (ok and type(t) == "table") then return end
  now = now or os.time()
  local dropped = false
  for key, c in pairs(t) do
    if type(c) == "table" and (now - (tonumber(c.at) or 0)) < RS.FORGET_SECONDS then
      if not RS.cache[key] then
        c.slot = RS.decodeSlot(c.raw)
        RS.cache[key] = c
      end
    else
      dropped = true
    end
  end
  if dropped then RS.persist() end
end

-- Test hook: forget everything in memory so the next call re-reads the persisted copies.
function RS.resetForTests()
  RS.cache, RS.putBusy, RS.putQueued, RS.deleteBusy = {}, {}, {}, {}
  RS.fetchBusy, RS.fetchAt, RS.waiters = {}, {}, {}
  RS.lastError, RS.needsSignIn, RS._cleanAt = nil, false, nil
  loaded = false
end

-- Local copy of a player's record for a match (nil if never saved/fetched, or deleted).
function RS.slotFor(matchId, playerId)
  RS.load()
  local c = RS.cache[RS.recordName(matchId, playerId)]
  return c and not c.gone and c.slot or nil
end

local function native()
  if not (RS.enabled and objc) then return nil end
  local ok, c = pcall(function() return objc.QZCloud end)
  if ok and c then return c end
  return nil
end

-- Can results be sent through CloudKit right now (the Swift class is there and the store is on)?
function RS.canPublish() return native() ~= nil end

-- Is CloudKit confirmed to hold this slot, or a later version of it (same or more decided)?
function RS.isPublished(matchId, playerId, slot)
  RS.load()
  local c = RS.cache[RS.recordName(matchId, playerId)]
  if not (c and c.mine and c.slot and type(slot) == "table") then return false end
  return not RS.isNewer(c.slot, slot)
end

-- Save my slot (the record is rewritten each time it changes: score first, comment later).
-- Idempotent: skipped when this exact payload is already saved or in flight, so callers can invoke
-- it speculatively. Forward-only: a slot older than what's already saved (a stale reload) is never
-- written over it. One save per record at a time; a newer slot waits for the one in flight.
-- A failed save is retried by the next call (the Swift side reports "error").
function RS.put(matchId, playerId, slot)
  local c = native()
  if not (c and matchId and playerId) then return false end
  RS.load()
  local raw = RS.encodeSlot(slot)
  if not raw then return false end
  local key = RS.recordName(matchId, playerId)
  local have = RS.cache[key]
  if have and have.gone then return false end
  if have and have.mine and (RS.sameResult(have.slot, slot) or RS.isBehind(have.slot, slot)) then return false end
  local busy = RS.putBusy[key]
  if busy then
    local queued = RS.putQueued[key]
    if not (RS.sameResult(busy.slot, slot) or RS.isBehind(busy.slot, slot))
       and not (queued and (RS.sameResult(queued.slot, slot) or RS.isBehind(queued.slot, slot))) then
      RS.putQueued[key] = { matchId = matchId, playerId = playerId, slot = slot }
    end
    return false
  end
  RS.putBusy[key] = { raw = raw, slot = RS.decodeSlot(raw) }
  local ok, e = pcall(function() c:resultSend_player_payload_(tostring(matchId), tostring(playerId), raw) end)
  if not ok then
    RS.putBusy[key] = nil
    RS.lastError = tostring(e)
    log("put failed", tostring(e))
    return false
  end
  return true
end

-- Fetch the opponent's record. onChanged(slot) runs (from pump, in draw) only when it holds something
-- newer than what's cached. Throttled per record; pass force to skip the throttle.
function RS.fetch(matchId, playerId, onChanged, force)
  local c = native()
  if not (c and matchId and playerId) then return false end
  RS.load()
  local key = RS.recordName(matchId, playerId)
  if RS.fetchBusy[key] then return false end
  local t = nowT()
  if not force and RS.fetchAt[key] and t - RS.fetchAt[key] < RS.FETCH_MIN_INTERVAL then return false end
  RS.fetchAt[key] = t
  RS.fetchBusy[key] = true
  RS.waiters[key] = onChanged
  local ok, e = pcall(function() c:resultFetch_player_(tostring(matchId), tostring(playerId)) end)
  if not ok then
    RS.fetchBusy[key] = nil
    RS.waiters[key] = nil
    RS.lastError = tostring(e)
    log("fetch failed", tostring(e))
    return false
  end
  return true
end

-- Deletes my records whose last save is more than KEEP_SECONDS old (by then the opponent has had a
-- month to read the comment, and both devices keep their own copy). The entry stays as a tombstone
-- so a stale reload can't publish the record again; RS.load forgets it after FORGET_SECONDS.
function RS.cleanup(now)
  local c = native()
  if not c then return 0 end
  RS.load()
  now = now or os.time()
  local started = 0
  for key, e in pairs(RS.cache) do
    if started >= 5 then break end
    if e.mine and not e.gone and not RS.deleteBusy[key] and not RS.putBusy[key]
       and (now - (tonumber(e.at) or now)) >= RS.KEEP_SECONDS then
      RS.deleteBusy[key] = true
      local ok, err = pcall(function() c:resultDelete_player_(tostring(e.match), tostring(e.player)) end)
      if ok then started = started + 1 else RS.deleteBusy[key] = nil; log("delete failed", tostring(err)) end
    end
  end
  if started > 0 then log("cleanup: deleting", started) end
  return started
end

-- One event from the Swift queue (see QuozzyCloud.swift). Split out so tests can feed it directly.
function RS.handleEvent(e)
  if type(e) ~= "table" then return end
  RS.load()
  local key = RS.recordName(e.match, e.player)
  if e.t == "saved" then
    local raw = e.payload or (RS.putBusy[key] and RS.putBusy[key].raw)
    RS.putBusy[key] = nil
    local slot = RS.decodeSlot(raw)
    local have = RS.cache[key]
    if slot and not (have and RS.isBehind(have.slot, slot)) then
      RS.cache[key] = { raw = raw, slot = slot, at = os.time(), match = e.match, player = e.player, mine = true }
      RS.persist()
    end
    log("saved", key, "decided=", tostring(slot and slot.commentDecided))
    local q = RS.putQueued[key]
    RS.putQueued[key] = nil
    if q then RS.put(q.matchId, q.playerId, q.slot) end
  elseif e.t == "result" then
    RS.fetchBusy[key] = nil
    local onChanged = RS.waiters[key]
    RS.waiters[key] = nil
    local slot = RS.decodeSlot(e.payload)
    local cached = RS.cache[key]
    if slot and not (cached and (cached.raw == e.payload or RS.isBehind(cached.slot, slot))) then
      RS.cache[key] = { raw = e.payload, slot = slot, at = os.time(), match = e.match, player = e.player }
      RS.persist()
      log("fetched", key, "didPlay=", tostring(slot.didPlay), "decided=", tostring(slot.commentDecided))
      if onChanged then onChanged(slot) end
    end
  elseif e.t == "missing" then
    RS.fetchBusy[key] = nil        -- the opponent just hasn't saved anything yet: normal
    RS.waiters[key] = nil
  elseif e.t == "deleted" then
    RS.deleteBusy[key] = nil
    local have = RS.cache[key]
    if have then
      have.gone, have.raw, have.slot, have.at = true, nil, nil, os.time()
      RS.persist()
    end
    log("deleted", key)
  elseif e.t == "error" then
    if e.op == "send" then
      RS.putBusy[key] = nil
      local q = RS.putQueued[key]
      RS.putQueued[key] = nil
      if q then RS.put(q.matchId, q.playerId, q.slot) end
    elseif e.op == "delete" then
      RS.deleteBusy[key] = nil
    else
      RS.fetchBusy[key] = nil; RS.waiters[key] = nil
    end
    RS.lastError = tostring(e.text)
    if e.signIn then RS.needsSignIn = true end
    log(e.op or "?", "failed", key, tostring(e.text))
  end
end

-- Collect what the Swift side has finished, and now and then delete my expired records.
-- Called from draw(); cheap (a property read every few frames).
function RS.pump()
  local c = native()
  if not c then return end
  frames = frames + 1
  if frames % RS.POLL_EVERY ~= 0 then return end
  local t = nowT()
  if t > 20 and (RS._cleanAt == nil or t - RS._cleanAt >= RS.CLEANUP_EVERY) then
    RS._cleanAt = t
    pcall(RS.cleanup)
  end
  local ok, txt = pcall(function() return c.poll end)
  if not ok or type(txt) ~= "string" or txt == "[]" then return end
  local events = RS.decodeSlot(txt)   -- a JSON array decodes to a table too
  if type(events) ~= "table" then return end
  for _, e in ipairs(events) do
    local okE, err = pcall(RS.handleEvent, e)
    if not okE then log("event failed", tostring(err)) end
  end
end

-- One-line status for tools/dbg.sh.
function RS.status()
  RS.load()
  local n, mine = 0, 0
  for _, c in pairs(RS.cache) do n = n + 1; if c.mine and not c.gone then mine = mine + 1 end end
  return string.format("enabled=%s native=%s cached=%d mine=%d lastError=%s",
    tostring(RS.enabled), tostring(native() ~= nil), n, mine, tostring(RS.lastError))
end
