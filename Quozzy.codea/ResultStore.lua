-- ResultStore: each player's finished round (score, words, comment) mirrored to CloudKit.
--
-- Why: GameKit only tells the other phone about a result through an exchange or an in-place
-- save, and neither reliably produces an event, so a waiting opponent could sit on a stale
-- match for hours. A CloudKit record is simply there to be read: each player writes ONE record
-- of their own (public database, named after match + player, so nobody can overwrite the
-- other's) and the opponent's device fetches it whenever it refreshes the match.
-- GameKit still owns matchmaking, the handshake, turns and ending the match; this only patches
-- result delivery. No pushes: the app reads on open/refresh. Spec: STRUCTURE.md "CloudKit result store".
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
RS.cache = RS.cache or {}          -- key -> { raw = string, slot = table }
RS.putDone = RS.putDone or {}      -- key -> raw last confirmed saved (this launch)
RS.putBusy = RS.putBusy or {}      -- key -> raw currently being saved
RS.fetchBusy = RS.fetchBusy or {}  -- key -> true while a fetch is in flight
RS.fetchAt = RS.fetchAt or {}      -- key -> time of the last fetch start
RS.waiters = RS.waiters or {}      -- key -> onChanged(slot) for the fetch in flight
RS.lastError = RS.lastError or nil
RS.needsSignIn = RS.needsSignIn or false   -- a send/fetch failed for lack of an iCloud account

-- Fields of a player slot that only mean something on the device that owns it.
local LOCAL_ONLY = { scoreSent = true, commentSent = true, commentWindowStartedAt = true }

local frames = 0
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

-- Cached copy of a player's record for a match (nil if never fetched / absent).
function RS.slotFor(matchId, playerId)
  local c = RS.cache[RS.recordName(matchId, playerId)]
  return c and c.slot or nil
end

local function native()
  if not (RS.enabled and objc) then return nil end
  local ok, c = pcall(function() return objc.QZCloud end)
  if ok and c then return c end
  return nil
end

-- Can results be sent through CloudKit right now (the Swift class is there and the store is on)?
function RS.canPublish() return native() ~= nil end

-- Has this exact slot been confirmed saved to CloudKit this launch?
function RS.isPublished(matchId, playerId, slot)
  local raw = RS.encodeSlot(slot)
  return raw ~= nil and RS.putDone[RS.recordName(matchId, playerId)] == raw
end

-- Save my slot. A result is published ONCE, when it is final (round over, comment decided).
-- Idempotent: skipped when this exact payload is already saved or in flight, so callers can invoke
-- it speculatively; a failed save is retried by the next call (the Swift side reports "error").
function RS.put(matchId, playerId, slot)
  local c = native()
  if not (c and matchId and playerId) then return false end
  local raw = RS.encodeSlot(slot)
  if not raw then return false end
  local key = RS.recordName(matchId, playerId)
  if RS.putDone[key] == raw or RS.putBusy[key] == raw then return false end
  RS.putBusy[key] = raw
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

-- One event from the Swift queue (see QuozzyCloud.swift). Split out so tests can feed it directly.
function RS.handleEvent(e)
  if type(e) ~= "table" then return end
  local key = RS.recordName(e.match, e.player)
  if e.t == "saved" then
    if RS.putBusy[key] then RS.putDone[key] = RS.putBusy[key]; RS.putBusy[key] = nil end
    log("saved", key)
  elseif e.t == "result" then
    RS.fetchBusy[key] = nil
    local onChanged = RS.waiters[key]
    RS.waiters[key] = nil
    local slot = RS.decodeSlot(e.payload)
    local cached = RS.cache[key]
    if slot and not (cached and cached.raw == e.payload) then
      RS.cache[key] = { raw = e.payload, slot = slot }
      log("fetched", key, "didPlay=", tostring(slot.didPlay), "decided=", tostring(slot.commentDecided))
      if onChanged then onChanged(slot) end
    end
  elseif e.t == "missing" then
    RS.fetchBusy[key] = nil        -- the opponent just hasn't saved anything yet: normal
    RS.waiters[key] = nil
  elseif e.t == "error" then
    if e.op == "send" then RS.putBusy[key] = nil else RS.fetchBusy[key] = nil; RS.waiters[key] = nil end
    RS.lastError = tostring(e.text)
    if e.signIn then RS.needsSignIn = true end
    log(e.op or "?", "failed", key, tostring(e.text))
  end
end

-- Collect what the Swift side has finished. Called from draw(); cheap (a property read every few frames).
function RS.pump()
  local c = native()
  if not c then return end
  frames = frames + 1
  if frames % RS.POLL_EVERY ~= 0 then return end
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
  local n = 0
  for _ in pairs(RS.cache) do n = n + 1 end
  return string.format("enabled=%s native=%s cached=%d lastError=%s",
    tostring(RS.enabled), tostring(native() ~= nil), n, tostring(RS.lastError))
end
