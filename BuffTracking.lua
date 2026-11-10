-- Cast confirmation supplements aura tracking for single-target buffs on
-- strangers who stop being target/mouseover before their aura update arrives.
AutoBiographer_BuffTracking = { Units = {}, PendingCasts = {} }

local Tracking = AutoBiographer_BuffTracking
local Api = AutoBiographer_Api
local EM = AutoBiographer_EventManager
local Controller = AutoBiographer_Controller

-- Base ranks only: localized spell names identify the other ranks. Group
-- spells (Prayers, Gifts, Greater Blessings, shouts, auras and totems) stay
-- on the aura path, which observes each affected group member separately.
local singleTargetBuffs = {
  1459, -- Arcane Intellect
  1008, 604, -- Amplify / Dampen Magic
  1243, 14752, 976, -- Fortitude, Divine Spirit, Shadow Protection
  139, 17, 6346, -- Renew, Power Word: Shield, Fear Ward
  1126, 467, 774, 8936, -- Mark of the Wild, Thorns, Rejuvenation, Regrowth
  19742, 19740, 20217, 1038, 19977, 20911, -- Single-target blessings
  1044, 1022, 6940, -- Freedom, Protection, Sacrifice
  5697, 131, 546, 132, -- Water breathing/walking, Detect Invisibility
  20707, 974, 33763, -- Soulstone Resurrection, Earth Shield, Lifebloom
}
local buffNames = {}

local function Readable(value, kind)
  return not EM:IsSecretValue(value) and type(value) == kind
end

function Tracking:GetFamily(spellId)
  if (not Readable(spellId, "number")) then return nil end
  for _, baseId in ipairs(singleTargetBuffs) do if (spellId == baseId) then return baseId end end
  local name = Api.GetSpellInfo(spellId)
  if (not Readable(name, "string")) then return nil end
  for _, baseId in ipairs(singleTargetBuffs) do
    if (not buffNames[baseId]) then
      local baseName = Api.GetSpellInfo(baseId)
      if (Readable(baseName, "string")) then buffNames[baseId] = baseName end
    end
    if (buffNames[baseId] == name) then return baseId end
  end
end

function Tracking:GetPreviousAura(state, spellId)
  if (not state) then return nil end
  if (state.BySpellId[spellId]) then return state.BySpellId[spellId] end
  local family = self:GetFamily(spellId)
  if (family) then
    for id, aura in pairs(state.BySpellId) do if (self:GetFamily(id) == family) then return aura end end
  end
end

function Tracking:ObserveUnit(unitId)
  if (not Api.IsWoWForever() or not EM:IsOtherPlayerAuraUnit(unitId)) then return end
  local guid = UnitGUID(unitId)
  local name, lastName = Api.GetUnitName(unitId)
  if (not Readable(guid, "string") or not Readable(name, "string") or name == "") then return end
  local success, id = pcall(HelperFunctions.GetCatalogIdFromGuid, guid)
  if (not success or not Readable(id, "string") or id == "") then return end
  local function Read(func)
    local ok, value = pcall(func, unitId)
    if (ok and not EM:IsSecretValue(value)) then return value end
  end
  local record = self.Units[guid] or { Credits = {} }
  record.Guid, record.Name = guid, name
  record.FullName = Readable(lastName, "string") and (name .. " " .. lastName) or name
  record.Catalog = CatalogUnit.New(id, Read(UnitClass), Read(UnitClassification), Read(UnitCreatureFamily),
    Read(UnitCreatureType), name, lastName, Read(UnitRace), nil, AutoBiographerEnum.UnitType.Player)
  local inParty, raidIndex = UnitInParty(unitId), UnitInRaid(unitId)
  record.Grouped = nil
  if (not EM:IsSecretValue(inParty) and not EM:IsSecretValue(raidIndex)) then record.Grouped = not not (inParty or raidIndex ~= nil) end
  record.LastSeen = GetTime()
  self.Units[guid] = record
end

function Tracking:OnCastSent(recipient, castGUID, spellId)
  if (not Api.IsWoWForever() or not Readable(recipient, "string") or not Readable(castGUID, "string")) then return end
  local family = self:GetFamily(spellId)
  if (not family) then return end
  local now = GetTime()
  for guid, record in pairs(self.Units) do if (now - record.LastSeen > 60) then self.Units[guid] = nil end end
  for guid, pending in pairs(self.PendingCasts) do if (now - pending.At > 30) then self.PendingCasts[guid] = nil end end
  local recipientRecord
  for _, record in pairs(self.Units) do
    if (record.FullName == recipient) then
      if (recipientRecord) then return end -- Names must identify exactly one observed player.
      recipientRecord = record
    end
  end
  if (not recipientRecord or recipientRecord.Grouped ~= false) then return end
  local baseline = EM.OtherPlayerAuraStates[recipientRecord.Guid]
  if (not baseline) then return end -- Unknown auras cannot establish refresh eligibility.
  local previous = self:GetPreviousAura(baseline, spellId)
  local credit = recipientRecord.Credits[family]
  -- Until this buff is observed again, don't repeatedly credit casts against
  -- the same stale pre-cast baseline. Its duration must not be invented.
  if (credit and credit.Kind == "Cast" and credit.Baseline == baseline and credit.Previous == previous) then return end
  if (not EM:ShouldTrackOtherPlayerBuff(previous)) then return end
  self.PendingCasts[castGUID] = { Unit = recipientRecord, SpellId = spellId, Family = family,
    Baseline = baseline, Previous = previous, At = now }
end

function Tracking:CancelCast(castGUID)
  if (Readable(castGUID, "string")) then self.PendingCasts[castGUID] = nil end
end

function Tracking:OnCastSucceeded(castGUID, spellId)
  if (not Readable(castGUID, "string")) then return end
  local pending = self.PendingCasts[castGUID]
  self.PendingCasts[castGUID] = nil
  if (not pending or not Readable(spellId, "number") or pending.SpellId ~= spellId or GetTime() - pending.At > 30) then return end
  local record = pending.Unit
  if (record.Grouped ~= false) then return end
  local credit = record.Credits[pending.Family]
  if (credit and credit.Kind == "Aura" and credit.At >= pending.At - 2) then return end
  if (Controller:CatalogUnitIsIncomplete(record.Catalog.Id)) then Controller:UpdateCatalogUnit(record.Catalog) end
  Controller:OnBuffedOtherPlayer(record.Catalog.Id, record.Name, false)
  record.Credits[pending.Family] = { Kind = "Cast", At = GetTime(), Baseline = pending.Baseline, Previous = pending.Previous }
end

function Tracking:WasCastCounted(unitId, auraData)
  local guid = UnitGUID(unitId)
  if (not Readable(guid, "string")) then return false end
  local record = self.Units[guid]
  local family = self:GetFamily(auraData.spellId)
  local credit = record and family and record.Credits[family]
  if (not credit or credit.Kind ~= "Cast") then return false end
  if (GetTime() - credit.At <= 2) then return true end
  -- Also recognize delayed notifications by the aura's actual application time.
  return Readable(auraData.duration, "number") and Readable(auraData.expirationTime, "number")
    and math.abs(auraData.expirationTime - auraData.duration - credit.At) <= 2
end

function Tracking:OnAuraCounted(unitId, auraData)
  local guid = UnitGUID(unitId)
  if (not Readable(guid, "string")) then return end
  local record = self.Units[guid]
  local family = self:GetFamily(auraData.spellId)
  if (record and family) then record.Credits[family] = { Kind = "Aura", At = GetTime() } end
end

function Tracking:Reset()
  self.Units, self.PendingCasts = {}, {}
end
