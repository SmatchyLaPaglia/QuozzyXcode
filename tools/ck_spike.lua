-- CloudKit spike harness: can one device write a record the other can read?
-- Load into the running app with:
--   tools/dbg.sh -f tools/ck_spike.lua            (device)   or  DBG_SIM=<udid> ... (simulator)
-- then drive it with one-line calls, e.g.  tools/dbg.sh 'return CK.status()'
-- Callbacks only record into CK.log (no Codea/UIKit work inside them); read results with
--   tools/dbg.sh 'return CK.dump()'
-- Needs the iCloud/CloudKit capability (container iCloud.com.jessewonderclark.letterquake).
-- Public database, record type "SpikeResult" (schema auto-created in the Development environment).
CK = CK or {}
CK.log = CK.log or {}
CK.CONTAINER = "iCloud.com.jessewonderclark.letterquake"

local function L(...)
  local t = {}
  for i = 1, select('#', ...) do t[#t + 1] = tostring((select(i, ...))) end
  local line = os.date("%H:%M:%S") .. " " .. table.concat(t, " ")
  CK.log[#CK.log + 1] = line
  if devLog then devLog("CK " .. table.concat(t, " ")) end
end
CK.L = L

local function s(v) if v == nil then return "nil" end local ok, r = pcall(tostring, v) return ok and r or "?" end
local function err(e) if not e then return "ok" end return s(e.localizedDescription) .. " (code " .. s(e.code) .. ")" end

local function container()
  if not CK.c then CK.c = objc.CKContainer:containerWithIdentifier_(CK.CONTAINER) end
  return CK.c
end
local function pub() return container().publicCloudDatabase end

-- 0 couldNotDetermine, 1 available, 2 restricted, 3 noAccount, 4 temporarilyUnavailable
function CK.status()
  container():accountStatusWithCompletionHandler_(function(iStatus, o__err)
    L("accountStatus", s(iStatus), err(o__err))
  end)
  return "asked (CK.dump())"
end

-- Write one record. Returns its name; pass that name to CK.read on the OTHER device.
function CK.write(comment)
  local me = "?"
  pcall(function() me = objc.GKLocalPlayer.localPlayer.gamePlayerID end)
  local name = "spike-" .. tostring(math.floor(os.time()))
  local rid = objc.CKRecordID:alloc():initWithRecordName_(name)
  local rec = objc.CKRecord:alloc():initWithRecordType_recordID_("SpikeResult", rid)
  rec:setObject_forKey_(s(me), "playerID")
  rec:setObject_forKey_(42, "score")
  rec:setObject_forKey_(comment or "hello from the spike", "comment")
  pub():saveRecord_completionHandler_(rec, function(o__rec, o__err)
    L("save", name, err(o__err))
  end)
  CK.lastName = name
  return name
end

-- Fetch a record by name (no index needed).
function CK.read(name)
  local rid = objc.CKRecordID:alloc():initWithRecordName_(name)
  pub():fetchRecordWithID_completionHandler_(rid, function(o__rec, o__err)
    if o__err then L("fetch", name, err(o__err)) return end
    L("fetch", name, "player=" .. s(o__rec:objectForKey_("playerID")),
      "score=" .. s(o__rec:objectForKey_("score")), "comment=" .. s(o__rec:objectForKey_("comment")))
  end)
  return "asked (CK.dump())"
end

-- List every SpikeResult (what the real app would do: query by matchID). Needs the recordName
-- "Queryable" index on SpikeResult in the CloudKit Dashboard if it errors.
function CK.query()
  local q = objc.CKQuery:alloc():initWithRecordType_predicate_("SpikeResult", objc.NSPredicate:predicateWithValue_(true))
  pub():performQuery_inZoneWithID_completionHandler_(q, nil, function(o__recs, o__err)
    if o__err then L("query", err(o__err)) return end
    local n = 0
    pcall(function() n = o__recs.count end)
    L("query returned", s(n))
  end)
  return "asked (CK.dump())"
end

function CK.dump() return table.concat(CK.log, "\n") end
function CK.clear() CK.log = {} return "cleared" end
