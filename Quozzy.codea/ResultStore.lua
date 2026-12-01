-- ResultStore: each player's finished round (score, words, comment) mirrored to CloudKit.
--
-- Why: GameKit only tells the other phone about a result through an exchange or an in-place
-- save, and neither reliably produces an event, so a waiting opponent could sit on a stale
-- match for hours. A CloudKit record is simply there to be read: each player writes ONE record
-- of their own (public database, named after match + player, so nobody can overwrite the
-- other's) and the opponent's device fetches it whenever it refreshes the match.
-- GameKit still owns matchmaking, the handshake, turns and ending the match; this only patches
-- result delivery. Spec/trial: STRUCTURE.md "CloudKit result store".
--
-- CLAUDE.md rules: every objc callback below only hands off (handOff); all decoding and state
-- changes run in draw(). Everything is pcall'd; with no iCloud the game behaves as before.
ResultStore = ResultStore or {}
local RS = ResultStore

RS.CONTAINER = "iCloud.com.jessewonderclark.letterquake"
RS.RECORD_TYPE = "MatchResult"
-- DISABLED BY DEFAULT: with this on, two-device play crashed the app on device (SIGSEGV inside LuaKit
-- while a CloudKit completion callback ran re-entrantly during an objc.getproperty hop -- see
-- STRUCTURE.md "CloudKit result store"). Flip with `ResultStore.enabled = true` (tools/dbg.sh) to test.
RS.enabled = (RS.enabled == nil) and false or RS.enabled
RS.FETCH_MIN_INTERVAL = 6          -- seconds between fetches of the same record
RS.cache = RS.cache or {}          -- key -> { raw = string, slot = table }
RS.putDone = RS.putDone or {}      -- key -> raw last confirmed saved (this launch)
RS.putBusy = RS.putBusy or {}      -- key -> raw currently being saved
RS.fetchBusy = RS.fetchBusy or {}  -- key -> true while a fetch is in flight
RS.fetchAt = RS.fetchAt or {}      -- key -> ElapsedTime of the last fetch start
RS.lastError = RS.lastError or nil

-- Fields of a player slot that only mean something on the device that owns it.
local LOCAL_ONLY = { scoreSent = true, commentSent = true, commentWindowStartedAt = true }

local function nowT() return ElapsedTime or os.clock() end
local function log(...) if devLog then devLog("RS", ...) end end

-- CloudKit record names: ASCII, <=255 chars, must not start with "_".
function RS.recordName(matchId, playerId)
  return "R-" .. tostring(matchId) .. "-" .. tostring(playerId)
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

local function available()
  return RS.enabled and objc and objc.CKContainer and objc.CKRecord and objc.CKRecordID
end

local function db()
  if not RS.container then RS.container = objc.CKContainer:containerWithIdentifier_(RS.CONTAINER) end
  return RS.container.publicCloudDatabase
end

local function errText(e)
  if not e then return "ok" end
  local ok, s = pcall(function() return tostring(e.localizedDescription) .. " (code " .. tostring(e.code) .. ")" end)
  return ok and s or "error"
end

-- Single-flight request queue. CloudKit calls are NOT issued where they are asked for: a call made
-- mid-frame (the vs-list loop, decide -> attemptLegSend) was followed by many other bridge calls, and a
-- completion landing in the middle of those crashed LuaKit on device (SIGSEGV in luaG_typeerror /
-- "attempt to call a boolean value" inside objc.getproperty). So requests only queue here; pump() --
-- called as the LAST thing in draw() -- issues one at a time, with a gap after each completion.
RS.queue = RS.queue or {}
RS.inFlight = RS.inFlight or false
RS.inFlightSince = RS.inFlightSince or 0
RS.lastDoneAt = RS.lastDoneAt or 0
RS.GAP = 1.0          -- seconds between one request finishing and the next starting
RS.WATCHDOG = 25      -- a request that never calls back is abandoned after this long

local function enqueue(fn) RS.queue[#RS.queue + 1] = fn end
local function requestDone() RS.inFlight = false; RS.lastDoneAt = nowT() end

function RS.pump()
  if not RS.enabled then return end
  local now = nowT()
  if RS.inFlight and now - RS.inFlightSince > RS.WATCHDOG then
    log("request timed out; abandoning")
    RS.inFlight = false
  end
  if RS.inFlight or #RS.queue == 0 or now - RS.lastDoneAt < RS.GAP then return end
  local fn = table.remove(RS.queue, 1)
  RS.inFlight = true
  RS.inFlightSince = now
  local ok, e = pcall(fn)
  if not ok then
    RS.lastError = tostring(e)
    log("request setup failed", tostring(e))
    requestDone()
  end
end

-- Save my slot. A result is published ONCE, when it is final (round over, comment decided), so
-- this only ever creates the record -- never updates it. Idempotent: skipped when this exact payload
-- is already saved or in flight, so callers can invoke it speculatively; a failed save is retried
-- by the next call. If the record already exists (a relaunch re-sending it, CKErrorServerRecordChanged
-- = 14) it is already there, which counts as success.
-- (An earlier fetch-then-modify version crashed the app on device -- the fetched CKRecord was reused
-- while CloudKit still held it -- and so did setting a CKModifyRecordsOperation block property.
-- A plain saveRecord of a fresh record is the shape that is safe through the bridge.)
function RS.put(matchId, playerId, slot)
  if not (available() and matchId and playerId) then return false end
  local raw = RS.encodeSlot(slot)
  if not raw then return false end
  local key = RS.recordName(matchId, playerId)
  if RS.putDone[key] == raw or RS.putBusy[key] == raw then return false end
  RS.putBusy[key] = raw
  enqueue(function()
    local rid = objc.CKRecordID:alloc():initWithRecordName_(key)
    local rec = objc.CKRecord:alloc():initWithRecordType_recordID_(RS.RECORD_TYPE, rid)
    rec:setObject_forKey_(tostring(matchId), "matchID")
    rec:setObject_forKey_(tostring(playerId), "playerID")
    rec:setObject_forKey_(raw, "payload")
    rec:setObject_forKey_(os.time(), "updatedAt")
    db():saveRecord_completionHandler_(rec, function(o__saved, o__errSave)
      handOff(function(o__errSave) RS._onPut(key, raw, o__errSave) end, o__errSave)
    end)
  end)
  return true
end

function RS._onPut(key, raw, o__err)
  requestDone()
  RS.putBusy[key] = nil
  if o__err and tonumber(o__err.code) ~= 14 then
    RS.lastError = errText(o__err)
    log("put failed", key, RS.lastError)
    return
  end
  RS.putDone[key] = raw
  log("put ok", key, o__err and "(already there)" or "")
end

-- Fetch the opponent's record. onChanged(slot) runs (in draw) only when it holds something newer
-- than what's cached. Throttled per record; pass force to skip the throttle.
function RS.fetch(matchId, playerId, onChanged, force)
  if not (available() and matchId and playerId) then return false end
  local key = RS.recordName(matchId, playerId)
  if RS.fetchBusy[key] then return false end
  local t = nowT()
  if not force and RS.fetchAt[key] and t - RS.fetchAt[key] < RS.FETCH_MIN_INTERVAL then return false end
  RS.fetchAt[key] = t
  RS.fetchBusy[key] = true
  enqueue(function()
    local rid = objc.CKRecordID:alloc():initWithRecordName_(key)
    db():fetchRecordWithID_completionHandler_(rid, function(o__rec, o__err)
      handOff(function(o__rec, o__err) RS._onFetched(key, onChanged, o__rec, o__err) end, o__rec, o__err)
    end)
  end)
  return true
end

function RS._onFetched(key, onChanged, o__rec, o__err)
  requestDone()
  RS.fetchBusy[key] = nil
  if o__err then
    -- 11 = CKErrorUnknownItem: the opponent just hasn't saved anything yet. Normal, not an error.
    local code = tonumber(o__err.code)
    if code ~= 11 then
      RS.lastError = errText(o__err)
      log("fetch failed", key, RS.lastError)
    end
    return
  end
  local raw = o__rec and o__rec:objectForKey_("payload")
  raw = raw and tostring(raw) or nil
  local slot = RS.decodeSlot(raw)
  if not slot then return end
  local cached = RS.cache[key]
  if cached and cached.raw == raw then return end
  RS.cache[key] = { raw = raw, slot = slot }
  log("fetched", key, "didPlay=", tostring(slot.didPlay), "decided=", tostring(slot.commentDecided))
  if onChanged then onChanged(slot) end
end

-- One-line status for tools/dbg.sh.
function RS.status()
  local n = 0
  for _ in pairs(RS.cache) do n = n + 1 end
  return string.format("enabled=%s cached=%d lastError=%s", tostring(RS.enabled), n, tostring(RS.lastError))
end
