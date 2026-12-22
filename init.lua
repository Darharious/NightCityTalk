local interactions = require("interactions")
local speechGate = require("speech_gate")
local companion = require("companion")
local proxy = require("crowd_proxy")
local trace = require("trace")
local traceRun
local tracedTurn, tracedPhrase, tracedMicState
local selected, pending, visible = nil, nil, false
local actionId, actionReply, actionCheck
local draft, answer, status, campaign = "", "", "", "V-1"
local elapsed = 0
local world = {poll=0}
local eventTurn
local voiceHeld, playback = false, nil
local stopRequested
local function stopMicrophone()
  if not stopRequested then return end
  local ok, rc = pcall(function()
    return db:exec("UPDATE turns SET status=CASE status WHEN 'mic_start' THEN 'mic_early' ELSE 'mic_stop' END WHERE id=" ..
      stopRequested .. " AND status IN ('mic_start','recording')")
  end)
  if ok and rc == 0 then
    trace.write("mic.stopSubmitted", stopRequested)
    stopRequested = nil
  end
end
local voiceTurn, captionText, captionTTL = nil, "", 0
local hud, panel, widget, fallbackText
local locked, lockAge = false, 0
local companionLock = false
local function releaseCompanionLock()
  if companionLock then
    Game.GetInteractionManager():SetBlockAllInteractions(false)
    companionLock = false
  end
end
local function updateCompanionLock()
  if locked then return end
  if companion.target() and not companion.inDialogue() then
    local manager = Game.GetInteractionManager()
    if not manager:AreSceneInteractionsBlocked() then
      manager:SetBlockAllInteractions(true)
      companionLock = true
    end
    return
  end
  releaseCompanionLock()
end
local function isCompanion(npc)
  local active=companion.target()
  local id=npc and npc:GetEntityID()
  return active and id and active:GetEntityID().hash==id.hash
end
local function nativeDialogue(npc)
  local player = Game.GetPlayer()
  if not player then return true end
  local scenes = Game.GetSceneSystem():GetScriptInterface()
  if not isCompanion(npc) and scenes:IsEntityInDialogue(player:GetEntityID()) then return true end
  return npc and scenes:IsEntityInDialogue(npc:GetEntityID())
end
local function releaseInteractions()
  if locked then
    local ok = pcall(function() Game.GetInteractionManager():SetBlockAllInteractions(false) end)
    if ok then locked = false end
  end
end
local function acquireInteractions(actor)
  local ok, acquired = pcall(function()
    if nativeDialogue(actor or selected.entity) then return false end
    local manager = Game.GetInteractionManager()
    if not locked and not companion.target() then
      releaseCompanionLock()
      if manager:AreSceneInteractionsBlocked() then return false end
      manager:SetBlockAllInteractions(true)
      locked = true
    end
    lockAge = 0
    return true
  end)
  if not (ok and acquired) then
    status = ok and "Штатный диалог или взаимодействие занято." or "Не удалось проверить состояние диалога."
    return false
  end
  return true
end
local function clearCaption()
  if widget then
    pcall(function() panel:RemoveChild(widget); hud:CalculateVisibility() end)
  end
  widget, panel, captionText, captionTTL, fallbackText = nil, nil, "", 0, nil
end
local function showCaption(text, speaker, name)
  if not hud then return false end
  if hud.m_disabledBySettings then return true end
  if not widget then
    panel = hud:GetWidget("mainPanel/subtitlesPanel")
    widget = hud:SpawnFromLocal(panel, "Line")
    hud:OnSubCreated(widget:GetController())
  end
  local line = scnDialogLineData.new()
  line.speaker, line.speakerName, line.text = speaker, name, text
  widget:GetController():SetLineData(line)
  hud:GetRootWidget():SetVisible(true)
  panel:SetVisible(true)
  widget:SetVisible(true)
  return true
end
local function display(text, speaker, name)
  local ok, shown = pcall(showCaption, text, speaker, name)
  if ok and shown then fallbackText = nil else fallbackText = name .. ": " .. text end
end
local function bump()
  local ok, feature = pcall(NewObject, "animAnimFeature_Bump")
  if not ok or not feature then feature = NewObject("AnimFeature_Bump") end
  assert(feature, "animAnimFeature_Bump unavailable")
  return feature
end
local function jaw(entity, level, closed, rounded)
  closed, rounded = closed or 0, rounded or 0
  local feature = bump()
  feature.direction = level * 0.8 * (1 - closed) * (1 - 0.65 * rounded)
  feature.source, feature.intensity = math.max(level, closed, rounded), level
  AnimationControllerComponent.ApplyFeature(entity, "nct_speech", feature, 0)
  local lips = bump()
  lips.direction, lips.source, lips.intensity = closed, 0.50 * rounded, 0.25 * rounded
  AnimationControllerComponent.ApplyFeature(entity, "nct_lips", lips, 0)
end
local faceProbe
local function stopProbe()
  if not faceProbe then return end
  local ok, err = pcall(jaw, faceProbe.entity, 0)
  print("[NightCityTalk] face test: " .. (ok and "reset sent" or tostring(err)))
  faceProbe = nil
end
local function cancelTurn(message)
  if actionCheck and actionCheck.kind == "truce" then interactions.endTruce(actionCheck.entityID) end
  actionCheck = nil
  if pending then trace.write("turn.cancel", pending) end
  if pending then
    db:exec("UPDATE turns SET status='cancelled' WHERE id=" .. pending .. " AND status NOT IN ('done','error')")
    db:exec("DELETE FROM voice_position WHERE id=" .. pending)
  end
  if playback then pcall(jaw, playback.entity, 0) end
  speechGate.release()
  eventTurn=nil
  pending, selected, voiceHeld, playback, voiceTurn = nil, nil, false, nil, nil
  stopRequested = nil
  clearCaption()
  releaseInteractions()
  status, visible = message, false
end
-- Blend four neighbouring pose samples with a cubic B-spline. The weights
-- sum to one and their slopes match where two sample intervals meet.
local function lipWeights(shapes, frame)
  local base = math.floor(frame)
  local t = frame - base
  local closed, rounded, vowel = 0, 0, 0
  local function add(index, weight)
    if index < 1 then return end
    local pose = shapes:sub(index, index)
    if pose == "M" then closed = closed + weight end
    if pose == "U" then rounded = rounded + weight end
    if pose == "A" then vowel = vowel + weight end
  end
  add(base, (1-t)^3 / 6)
  add(base+1, (4 - 6*t*t + 3*t^3) / 6)
  add(base+2, (1 + 3*t + 3*t*t - 3*t^3) / 6)
  add(base+3, t^3 / 6)
  return closed, rounded, vowel
end
local function advanceFace(dt)
  if not playback then return end
  if playback.release then
    playback.release = playback.release + dt
    local t = math.min(1, playback.release / 0.12)
    local fade = 1 - t*t*(3 - 2*t)
    local ok = pcall(jaw, playback.entity, playback.open * fade,
      playback.closed * fade, playback.rounded * fade)
    if not ok or t >= 1 then playback = nil end
    return
  end
  playback.time = playback.time + dt
  local frame = playback.time * 25
  local index = math.floor(frame) + 1
  local mix = frame - math.floor(frame)
  local a = tonumber(playback.levels:sub(index, index)) or 0
  local b = tonumber(playback.levels:sub(index + 1, index + 1)) or 0
  local energy = (a + (b - a) * mix) / 9
  local target = 0.79 * energy ^ 0.72
  local closed, rounded, vowel = lipWeights(playback.shapes, frame - 0.5)
  target = target + vowel * math.min(0.13, target)
  local previous = playback.open or 0
  local tau = target > previous and 0.035 or 0.055
  playback.open = target + (previous - target) * math.exp(-dt / tau)
  playback.closed, playback.rounded = closed, rounded
  local onset = math.min(1, playback.time / 0.06)
  local gain = onset*onset*(3 - 2*onset)
  playback.closed, playback.rounded = playback.closed * gain, playback.rounded * gain
  local ended = index > #playback.levels + 2 and playback.open < 0.002
  local ok, err = pcall(jaw, playback.entity, ended and 0 or playback.open, playback.closed, playback.rounded)
  if not ok then
    trace.write("face.error", playback.actor .. " " .. tostring(err))
    print("[NightCityTalk] jaw: " .. tostring(err))
  end
  if not ok or ended then playback.finished = true end
end
local function position(entity)
  local player = Game.GetPlayer()
  local p, n = player:GetWorldPosition(), entity:GetWorldPosition()
  local ok, f = pcall(function() return Game.GetCameraSystem():GetActiveCameraForward() end)
  if not ok or not f then f = player:GetWorldForward() end
  local x, y, z = n.x-p.x, n.y-p.y, n.z-p.z
  local d = math.sqrt(x*x+y*y+z*z)
  local norm = math.sqrt(f.x*f.x+f.y*f.y) * d
  local pan = norm > 0.001 and (x*f.y-y*f.x)/norm or 0
  return math.max(-1, math.min(1, pan)), 1/math.max(1, d/3)
end
local scannedIdentity
local localizedNames = { ["47054"] = "Мисти", ["47082"] = "Виктор Вектор" }
local profiles = {
  viktor = {"viktor", "viktor vektor", "vik", "vik vektor", "вик", "виктор", "виктор вектор"},
  misty = {"misty", "misty olszewski", "мисти", "мисти ольшевски"}
}
local function quote(s)
  return "'" .. s:gsub("'", "''") .. "'"
end
local combatFacts = {
  fight="Движок подтвердил, что ты вступил в бой именно с Ви.",
  hit_v="Ты нанёс Ви урон.",
  hit_npc="Ви нанёс тебе урон."
}
local function combatKey(npc)
  local origin=proxy.identity(npc)
  local id = (origin and origin.sourceHash or tostring(npc:GetEntityID().hash))
  -- A display name can change when the player identifies a previously unnamed NPC.
  local ok, record = pcall(function() return TweakDBID.ToStringDEBUG(npc:GetRecordID()) end)
  if ok and type(record) == "string" then return id .. "/" .. record end
  return id
end
local function rememberCombat(npc, kind)
  local key = combatKey(npc)
  local rc = db:exec("INSERT OR IGNORE INTO combat_memory(campaign,actor,kind) VALUES(" ..
    quote(campaign) .. "," .. quote(key) .. "," .. quote(kind) .. ")")
  if rc ~= 0 then trace.write("combat.memoryError", tostring(rc))
  else trace.write("combat.event", key .. " " .. kind) end
end
local describe
local function read(fn)
  local ok, value = pcall(fn)
  if ok then return value end
end
local function enum(value)
  if value then
    local text = tostring(value)
    return text:match(":%s*([%w_]+)") or text:match("^([%w_]+)$")
  end
end
local function condition(npc)
  local state = enum(read(function() return npc:GetHighLevelStateFromBlackboard() end))
  if state == "Dead" or read(function() return npc:IsDeadNoStatPool() end) then
    return "Персонаж мёртв.", nil, state
  end
  if state == "Unconscious" or read(function() return ScriptedPuppet.IsUnconscious(npc) end) then
    return "Персонаж без сознания.", nil, state
  end
  local defeated = read(function() return ScriptedPuppet.IsDefeated(npc) end)
  if not defeated and read(function() return npc:IsDead() end) then return "Персонаж мёртв.", nil, state end
  if defeated then return nil, "Выведен из боя", state end
  if read(function() return npc:IsRagdolling() end) or read(function()
    return StatusEffectSystem.ObjectHasStatusEffectOfType(npc, gamedataStatusEffectType.Knockdown)
  end) then return nil, "Сбит с ног", state end
  return nil, nil, state
end
local groundIds = {}
local observedSquads = {}
local function squadFacts(npc, state, down)
  local id = tostring(npc:GetEntityID().hash)
  if state ~= "Combat" and not down then observedSquads[id] = nil; return end
  local roster = read(function()
    return npc:GetSquadMemberComponent():MySquad(AISquadType.Combat):ListMembersWeak()
  end)
  local seen = observedSquads[id]
  if not seen and not roster then return end
  seen = seen or {}
  observedSquads[id] = seen
  for _, member in ipairs(roster or {}) do
    local mid = read(function() return member:GetEntityID() end)
    if mid and tostring(mid.hash) ~= id then seen[tostring(mid.hash)] = mid end
  end
  local total, ready, disabled = 0, 0, 0
  for _, mid in pairs(seen) do
    total = total + 1
    local member = read(function() return Game.FindEntityByID(mid) end)
    if member and read(function() return member:IsAttached() end) then
      local silent, fallen = condition(member)
      if silent or fallen then disabled = disabled+1
      elseif read(function() return member:IsActive() end) then ready = ready+1 end
    end
  end
  if total == 0 then return "Состав боевого отряда неизвестен" end
  return string.format("Боевой отряд без тебя: замечено %d, сейчас боеспособны %d, мертвы или выведены из строя %d, состояние неизвестно %d",
    total, ready, disabled, total-ready-disabled)
end
local gangStyles = {
  Maelstrom="Говори отрывисто и жёстко. Незнакомцу предложи назвать цену или доказать свою полезность. Хром для тебя привычен.",
  Animals="Цени силу и выдержку. Говори прямо и уверенно, оценивай поступки.",
  TygerClaws="Держи дистанцию. В переговорах обращай внимание на уважение и цену услуги.",
  Valentinos="Цени слово, семью и репутацию. Различай своих и случайного прохожего.",
  SixthStreet="Говори как человек на патруле. Обращай внимание на порядок и чужаков.",
  TheMox="Держись независимо. Обращай внимание на тех, кого пытаются запугать.",
  VoodooBoys="С посторонними будь сдержан. Береги сведения о своих и их делах.",
  Scavengers="Оценивай выгоду, на лишние вопросы отвечай уклончиво.",
  Wraiths="Торгуйся жёстко. Доверие чужаку нужно заслужить.",
  Aldecaldos="Цени семью и взаимовыручку. Уважай человека, который держит слово.",
  Barghest="Говори кратко и требовательно, как боец на службе."
}
local codexCache = {}
local function policeFile(npc, facts)
  local bounty = read(function() return npc:GetBounty() end)
  if bounty and bounty.m_filteredOut then return end
  local ids = bounty and bounty.m_transgressions
  if not ids or #ids == 0 then
    ids = read(function() return npc:GetPuppetPS():GetTransgressions() end)
  end
  if not ids or #ids == 0 then return end
  local charges, seen = {}, {}
  for _, id in ipairs(ids) do
    local key = read(function() return TweakDBInterface.GetTransgressionRecord(id):LocalizedDescription() end)
    if type(key) == "string" and key ~= "" then
      local text = read(function() return GetLocalizedText(key) end)
      if type(text) == "string" and text ~= "" and not text:match("^LocKey#") and not seen[text] then
        charges[#charges+1], seen[text] = text, true
      end
    end
  end
  trace.write("npc.policeFile", tostring(npc:GetEntityID().hash) .. " records=" .. #ids .. " localized=" .. #charges)
  if #charges > 0 then facts[#facts+1] = "Обвинения в полицейском досье собеседника: " .. table.concat(charges, "; ") end
  if bounty and bounty.m_moneyAmount and bounty.m_moneyAmount > 0 and not bounty.m_awarded then
    facts[#facts+1] = "Награда за этого NPC по досье: " .. tostring(bounty.m_moneyAmount) .. " евродолларов"
  end
end
local function gangLore(npc, facts, affiliation)
  local gang = type(affiliation) == "string" and affiliation:gsub("Android$", "")
  if not gangStyles[gang] then return end
  facts[#facts+1] = "Манера общения: " .. gangStyles[gang]
  local cached = codexCache[gang]
  if not cached or os.time() >= cached.expires then
    local ok, entryText = pcall(function()
      local title = read(function()
        local record = TweakDBInterface.GetCharacterRecord(npc:GetRecordID()):Affiliation()
        return GetLocalizedTextByKey(record:LocalizedName())
      end)
      local function localized(value)
        if type(value) ~= "string" or value == "" then return end
        local text = read(function() return GetLocalizedText(value) end)
        if type(text) == "string" and text ~= "" and not text:match("^LocKey#") then return text end
        if not value:match("^LocKey#") then return value end
      end
      local journal = Game.GetJournalManager()
      local context, filter = JournalRequestContext.new(), JournalRequestStateFilter.new()
      filter.active = true
      context.stateFilter = filter
      for _, category in ipairs(journal:GetCodexCategories(context) or {}) do
        for _, group in ipairs(journal:GetChildren(category,filter) or {}) do
          for _, entry in ipairs(journal:GetChildren(group,filter) or {}) do
            local id = entry:GetId():lower():gsub("[^a-z0-9]", "")
            local heading = localized(read(function() return entry:GetTitle() end))
            if id == gang:lower() or (type(title)=="string" and title~="" and heading==title) then
              for _, child in ipairs(journal:GetChildren(entry,filter) or {}) do
                local raw = localized(read(function() return child:GetTextContent() end))
                if type(raw)=="string" and raw~="" then
                  local passage = raw:gsub("<[^>]+>"," "):gsub("%s+"," ")
                  -- Cut on a word boundary so localized UTF-8 stays valid.
                  return #passage <= 1800 and passage or passage:sub(1,1800):match("^(.*)%s")
                end
              end
            end
          end
        end
      end
    end)
    cached = {text=ok and entryText or nil, expires=os.time()+60}
    codexCache[gang] = cached
    trace.write("gang.codex",gang .. (cached.text and " matched" or (ok and " no entry" or " unavailable")))
  end
  if cached.text then facts[#facts+1] = "Из игровой базы о группировке: " .. cached.text end
end
local attachedIds = {}
local requestedClips, clipClock = {}, 0
local modelSetting, modelDraft, overlayOpen = "", "", false
local speechLanguage = "ru-RU"
-- The save contains an immutable SQLite row number. Later commands must never
-- change the snapshot referenced by an earlier save.
local companionFact = "nightcitytalk_companion_snapshot"
local restoreAge, stableActor = 2, nil
local lastRestore, restoredIdentity
local function saveCompanion(action, npc, before)
  local quests = Game.GetQuestsSystem()
  local snapshot = quests:GetFactStr(companionFact)
  local actor = combatKey(npc)
  local origin=proxy.identity(npc)
  local hash=(origin and origin.sourceHash or tostring(npc:GetEntityID().hash))
  if action == "home" then
    if before ~= "inactive" and companion.mode(npc) ~= "inactive" then return end
    for row in db:nrows("SELECT actor FROM companion_snapshots WHERE id=" .. snapshot) do
      if row.actor == actor then
        quests:SetFactStr(companionFact, 0)
        restoreAge = nil
        trace.write("companion.saved", "home")
      end
    end
    return
  end
  if companion.intent(npc) ~= action then return end
  local profile = describe(npc).id
  local function rememberTemplate(snapshotId)
    local ok,err=pcall(function()
      if not origin and (not profile:match("^npc:") or npc:IsVendor() or npc.m_markAsQuest or interactions.questReason(npc)) then return end
      local record=npc:GetRecordID()
      local appearance=npc:GetCurrentAppearanceName()
      assert(db:exec("INSERT OR IGNORE INTO companion_templates VALUES("..snapshotId..","..
        tonumber(record.hash)..","..tonumber(record.length)..","..quote(appearance.value or "")..")")==0)
    end)
    if not ok then trace.write("companion.templateError",tostring(err)) end
  end
  for row in db:nrows("SELECT * FROM companion_snapshots WHERE id=" .. snapshot) do
    if row.actor == actor and row.hash == hash and row.mode == action and row.profile == profile and (tonumber(row.managed)==1)==(origin~=nil) then rememberTemplate(snapshot); return end
  end
  assert(db:exec("INSERT INTO companion_snapshots(actor,hash,mode,profile,managed) VALUES(" ..
    quote(actor) .. "," .. quote(hash) .. "," .. quote(action) .. "," .. quote(profile) .. "," .. (origin and "1" or "0") .. ")") == 0)
  local snapshotId=db:last_insert_rowid()
  quests:SetFactStr(companionFact,snapshotId)
  rememberTemplate(snapshotId)
  restoreAge = nil
  trace.write("companion.saved", action .. " " .. actor)
end
local function restoreCompanion(dt)
  if not restoreAge or not hud or not Game.GetPlayer() then return end
  restoreAge = restoreAge + dt
  if restoreAge < 2 then return end
  restoreAge = 0
  local snapshot = Game.GetQuestsSystem():GetFactStr(companionFact)
  if snapshot == 0 or companion.target() then return end
  local row
  for result in db:nrows("SELECT * FROM companion_snapshots WHERE id=" .. snapshot) do row = result end
  if row then
    local id = attachedIds[row.hash]
    if not id then
      local occupants=read(function()
        local car=Game.GetPlayer():GetMountedVehicle()
        if car then return Game.GetMountingFacility():GetMountingInfoMultipleWithIds(EntityID.new(),car:GetEntityID()) end
      end)
      for _,seat in ipairs(occupants or {}) do
        if tostring(seat.childId.hash)==row.hash then id=seat.childId; break end
      end
    end
    if row.profile and row.profile:find("{TEXT_",1,true) then
      local source=id and Game.FindEntityByID(id)
      row.profile="npc:"..row.hash..":"..(source and describe(source).name or "Житель Найт-Сити")
    end
    if tonumber(row.managed)==1 then
      for t in db:nrows("SELECT * FROM companion_templates WHERE snapshot="..snapshot) do row.template=t end
      local restored,ended=proxy.restore(row,id,condition)
      if ended then
        Game.GetQuestsSystem():SetFactStr(companionFact,0)
        trace.write("companion.restoreEnded",row.hash.." "..ended)
      end
      if restored or ended then restoreAge=nil end
      return
    end
    local npc = id and Game.FindEntityByID(id)
    if not npc and read(function() return Game.GetPlayer():GetMountedVehicle() end) then
      if not stableActor or stableActor.missing~=snapshot then
        stableActor={missing=snapshot,since=clipClock}
      elseif clipClock-stableActor.since>=12 then
        for t in db:nrows("SELECT * FROM companion_templates WHERE snapshot="..snapshot) do row.template=t end
        if row.template and proxy.restore(row,nil,condition) then
          restoreAge=nil
          trace.write("companion.vehicleRecovery",row.hash)
        end
      end
      return
    end
    if not npc or not npc:IsAttached() or not npc:IsActive() or combatKey(npc) ~= row.actor then
      stableActor = nil
      return
    end
    local reason, down = condition(npc)
    if reason or down then
      Game.GetQuestsSystem():SetFactStr(companionFact,0)
      trace.write("companion.restoreEnded",row.hash.." "..(reason or down))
      stableActor,restoreAge=nil,nil
      return
    end
    if interactions.questReason(npc) or nativeDialogue(npc) then stableActor = nil; return end
    if not stableActor or stableActor.snapshot ~= snapshot then
      stableActor = {snapshot=snapshot, hash=row.hash, since=clipClock}
      return
    end
    if lastRestore and lastRestore.snapshot == snapshot and clipClock - lastRestore.at < 30
        and clipClock - stableActor.since < 8 then return end
    lastRestore = {snapshot=snapshot, at=clipClock}
    restoreAge = nil
    local prefix = "npc:" .. row.hash .. ":"
    local profile = row.profile
    if not profile then
      -- Older saves recorded the actor ID only. Recover an unambiguous name from this campaign.
      for old in db:nrows("SELECT DISTINCT npc FROM turns WHERE campaign=" .. quote(campaign) ..
          " AND npc LIKE " .. quote(prefix .. "%") .. " AND npc!=" .. quote(prefix .. "Житель Найт-Сити") ..
          " AND status='done' LIMIT 2") do
        if profile then profile = nil; break end
        profile = old.npc
      end
    end
    if profile and profile:sub(1,#prefix)==prefix then
      restoredIdentity = {hash=row.hash, actor=row.actor, profile=profile, name=profile:sub(#prefix+1)}
      trace.write("companion.restoredName", restoredIdentity.name .. " id=" .. row.hash)
    end
    if row.mode=="follow" then
      local ok, reply, reason=pcall(proxy.recruit,describe(npc),companion)
      if ok and reason=="sceneBusy" then restoreAge=0; return end
      if ok and reply then return end
      if not ok then trace.write("follow.proxyError",tostring(reply)) end
    end
    companion.act(row.mode, id, nil, true)
    if companion.intent(npc)~=row.mode then restoreAge,stableActor=0,nil end
    trace.write("companion.restored", row.actor .. " wanted=" .. row.mode .. " actual=" .. companion.mode(npc))
  end
end
local function wantedLevel(player)
  local heat=read(function() return player:GetPreventionSystem():GetHeatStage() end)
  local n=tonumber(tostring(heat):match("Heat_([0-5])%f[^%d]")) or tonumber(heat)
  if n and n>=0 and n<=5 and n==math.floor(n) then return n end
end
local TALK_RADIUS = 30
local function snapshot(item, aim, aimedDrop)
  local npc, facts = item.entity, {}
  local function name(value)
    if type(value) == "string" then return value end
    if value then
      return read(function() return value.value end) or read(function() return NameToString(value) end)
    end
  end
  local function genderOf(raw)
    local n = type(raw) == "string" and raw:lower()
    if n == "female" or n == "woman" then return "Female" end
    if n == "male" or n == "man" then return "Male" end
  end
  local gender = genderOf(name(read(function() return npc:GetGender() end))) or
                 genderOf(name(read(function() return npc:GetResolvedGenderName() end)))
  local source = "engine"
  local appearance = name(read(function() return npc:GetCurrentAppearanceName() end))
  local function assetGender(path)
    if type(path) ~= "string" then return end
    local result
    for token in path:gsub("([a-z])([A-Z])","%1_%2"):lower():gmatch("[a-z]+") do
      if token == "wa" then result = "Female"
      elseif token == "ma" then result = "Male"
      else result = genderOf(token) or result end
    end
    return result
  end
  if not gender then
    source, gender = "appearance", assetGender(appearance)
  end
  if not gender then
    source = "record"
    gender = read(function()
      local record = TweakDBInterface.GetCharacterRecord(npc:GetRecordID())
      local template = read(function() return ResRef.GetHash(npc:GetTemplatePath()) end)
      local unique, mixed
      for i=0,record:GetGendersCount()-1 do
        local entry = record:GetGendersItem(i)
        local g = genderOf(name(entry:Gender():EnumName()))
        if g and template and template ~= 0 and ResRef.GetHash(entry:Entity()) == template then return g end
        if not g or (unique and unique ~= g) then mixed = true end
        unique = g or unique
      end
      if not mixed then return unique end
    end)
  end
  if not gender then
    source, gender = "template", assetGender(read(function() return ResRef.ToString(npc:GetTemplatePath()) end))
  end
  if not gender then
    source, gender = "recordName", assetGender(read(function() return TweakDBID.ToStringDEBUG(npc:GetRecordID()) end))
  end
  if not gender then
    gender = ({viktor="Male", misty="Female"})[item.id] or "Unknown"
    source = gender == "Unknown" and "unknown" or "profile"
  end
  if item.name == "Житель Найт-Сити" then facts[#facts+1] = "Личное имя в данных игры пока не определено. При знакомстве можешь ответить по роли или не представляться" end
  trace.write("npc.gender", item.name .. " " .. gender .. " via=" .. source)
  local function fact(label, value)
    if type(value) == "string" and value ~= "" and value ~= "Unknown" and value ~= "None" then
      facts[#facts+1] = label .. value
    end
  end
  if read(function() return npc:IsCharacterPolice() end) then facts[#facts+1] = "Полицейский" end
  if read(function() return npc:IsCharacterCivilian() end) then facts[#facts+1] = "Гражданский" end
  local affiliation = read(function() return npc:GetAffiliation() end)
  local hour,minute
  read(function()
    local t=Game.GetTimeSystem():GetGameTime()
    hour,minute=GameTime.Hours(t),GameTime.Minutes(t)
  end)
  local night=type(hour)=="number" and (hour>=22 or hour<6)
  if type(hour)=="number" and type(minute)=="number" then
    local period=night and "ночь" or (hour<12 and "утро" or (hour<18 and "день" or "вечер"))
    fact("Местное игровое время: ",string.format("%02d:%02d, %s",hour,minute,period))
  end
  local weather=read(function() return Game.GetWeatherSystem() end)
  if weather then
    local state=read(function() return weather:GetWeatherState().name.value end)
    if night and type(state)=="string" and state:lower():find("sunny",1,true) then state="ясная ночь" end
    fact("Текущая погода в игре: ",state)
    local rain=enum(read(function() return weather:GetRainIntensityType() end))
    fact("Осадки: ", ({NoRain="без дождя",LightRain="небольшой дождь",HeavyRain="сильный дождь"})[rain])
  end
  fact("Организация или группировка: ", affiliation)
  policeFile(npc, facts)
  gangLore(npc, facts, affiliation)
  read(function()
    local district = Game.GetPlayer():GetPreventionSystem():GetCurrentDistrict()
    local record = TweakDBInterface.GetDistrictRecord(district:GetDistrictID())
    fact("Текущий район собеседника: ", record:EnumName())
    if record:GetGangsCount() == 0 then record = record:ParentDistrict() end
    if record then
      local gangs = {}
      for i=0,record:GetGangsCount()-1 do gangs[#gangs+1] = name(record:GetGangsItem(i):EnumName()) end
      if #gangs > 0 then fact("Группировки на карте района: ",table.concat(gangs,", ")) end
    end
  end)
  fact("Тип персонажа: ", enum(read(function() return npc:GetNPCType() end)))
  fact("Игровой ранг: ", enum(read(function() return npc:GetNPCRarity() end)))
  fact("Отношение к собеседнику: ", enum(read(function() return GameObject.GetAttitudeTowards(npc, Game.GetPlayer()) end)))
  fact("Группа ИИ (служебная): ", name(read(function() return npc:GetAttitudeAgent():GetAttitudeGroup() end)))
  local record = read(function() return TweakDBInterface.GetCharacterRecord(npc:GetRecordID()) end)
  if record then
    fact("Твоя роль по данным игры: ", read(function() return GetLocalizedTextByKey(record:ArchetypeData():Type():LocalizedName()) end))
    fact("Архетип (служебный): ", read(function() return TweakDBID.ToStringDEBUG(record:ArchetypeData():GetID()) end))
  end
  local _, down, state = condition(npc)
  local health = read(function() return Game.GetStatPoolsSystem():GetStatPoolValue(npc:GetEntityID(), gamedataStatPoolType.Health, true) end)
  if type(health) == "number" and health >= 0 and health <= 100 then
    facts[#facts+1] = string.format("Здоровье: %.0f%%", health)
  end
  for _, limb in ipairs({{"ArmLeft","левая рука"},{"ArmRight","правая рука"},{"HandLeft","левая кисть"},{"HandRight","правая кисть"}}) do
    if read(function() return StatusEffectSystem.ObjectHasStatusEffect(npc,TweakDBID.new("BaseStatusEffect.Dismembered" .. limb[1])) end) then
      facts[#facts+1] = "Утрачена " .. limb[2]
    end
  end
  local squad = squadFacts(npc, state, down)
  if squad then facts[#facts+1] = squad end
  item.down = down
  if down then facts[#facts+1] = down end
  if read(function() return StatusEffectSystem.ObjectHasStatusEffectOfType(npc, gamedataStatusEffectType.Wounded) end) then
    facts[#facts+1] = "Ранен"
  end
  local ride=companion.rideState(npc)
  if ride then facts[#facts+1]="Поездка: "..ride end
  local stars = wantedLevel(Game.GetPlayer())
  if stars then
    facts[#facts+1] = "Полицейский розыск собеседника: " .. stars .. "/5" .. (stars==0 and " (розыска нет)" or "")
  else
    facts[#facts+1] = "Уровень полицейского розыска собеседника неизвестен"
  end
  local playerCombat = read(function() return Game.GetPlayer():IsInCombat() end)
  if playerCombat ~= nil then facts[#facts+1] = playerCombat and "Собеседник в боевом режиме" or "Собеседник вне боевого режима" end
  if state and not down then facts[#facts+1] = "Состояние: " .. state end
  local reaction = enum(read(function() return npc:GetStimReactionComponent():GetReactionBehaviorName() end))
  local reactions = {Flee="убегает", Panic="паникует", Surrender="сдаётся"}
  if reaction and reaction ~= "Ignore" then facts[#facts+1] = "Реакция: " .. (reactions[reaction] or reaction) end
  if state == "Fear" then facts[#facts+1] = "Испуган" end
  local delivery = "спокойно"
  if down then
    delivery = "ослабленно"
  elseif reaction == "Surrender" or interactions.hasTruce(npc) then
    delivery = "сдача"
  elseif state == "Combat" then
    local target = read(function()
      local value = npc:GetAIControllerComponent():GetBehaviorArgument("CombatTarget")
      return (read(function() return value:GetEntityID() end) or FromVariant(value):GetEntityID())
    end)
    if not target then
      target = read(function()
        local ok, threat = npc:GetTargetTrackerComponent():GetTopHostileThreat(false)
        if ok then return threat.entity:GetEntityID() end
      end)
    end
    local opponent = "противник пока неизвестен"
    if target then
      opponent = target.hash == Game.GetPlayer():GetEntityID().hash and "твой противник — собеседник" or "твоя текущая цель — другой участник"
    end
    facts[#facts+1] = "Ты сейчас в бою: " .. opponent
    delivery = "боевое напряжение"
  elseif state == "Fear" or reaction == "Panic" or reaction == "Flee" then
    delivery = "испуг"
  end
  local stance = enum(read(function() return npc:GetStanceStateFromBlackboard() end))
  if stance and not down then facts[#facts+1] = stance == "Crouch" and "Пригнулся" or ("Поза: " .. stance) end
  local function itemLabel(id)
    local text = read(function()
      local record = TweakDBInterface.GetItemRecord(ItemID.GetTDBID(id))
      return GetLocalizedTextByKey(record:DisplayName())
    end)
    if type(text) == "string" and text ~= "" and not text:match("^LocKey") then return text end
  end
  local function label(obj) return itemLabel(obj:GetItemID()) end
  local held = interactions.activeWeapon(npc)
  if held then fact("Экипированное оружие: ", label(held) or enum(read(function() return RPGManager.GetItemType(held:GetItemID()) end))) end
  fact("Твой пистолет или револьвер: ",interactions.inventorySidearm(npc))
  local clothes = {}
  for _, slot in ipairs({"Head","Face","Chest","Torso","Legs","Feet"}) do
    local obj = read(function() return Game.GetTransactionSystem():GetItemInSlot(npc, TweakDBID.new("AttachmentSlots." .. slot)) end)
    local garment = obj and label(obj)
    if garment then clothes[#clothes+1] = garment end
  end
  if #clothes > 0 then facts[#facts+1] = "Предметы экипировки: " .. table.concat(clothes, ", ") end
  if type(appearance) == "string" and appearance ~= "" then facts[#facts+1] = "Вариант внешности (служебная метка): " .. appearance end
  local weapon = read(function() return GameObject.GetActiveWeapon(Game.GetPlayer()) end)
  if weapon then
    local kind = enum(read(function() return RPGManager.GetItemType(weapon:GetItemID()) end))
    if kind ~= "Wea_Fists" then facts[#facts+1] = "В руках Ви: " .. (label(weapon) or kind or "оружие") end
  end
  local mode = companion.mode(npc)
  local drops, listed = {}, {}
  local function considerDrop(obj, pointed)
    if not obj then return end
    local drop = interactions.groundDrop(obj)
    if not drop then return end
    local id = drop:GetEntityID()
    local key = tostring(id.hash)
    if listed[key] then return end
    local a,b = npc:GetWorldPosition(),drop:GetWorldPosition()
    local d = math.sqrt((a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2)
    if d > TALK_RADIUS then return end
    local function add(itemId, objectId, bag)
      local kind = enum(read(function() return RPGManager.GetItemType(itemId) end))
      local title = itemLabel(itemId) or kind or "Предмет"
      drops[#drops+1] = {id=id, item=itemId, objectId=objectId, bag=bag, name=title,
        kind=kind or "", distance=d, pointed=pointed, key=key}
    end
    local object
    if not drop:IsA("gameLootBag") then object = drop:GetItemObject() end
    if not object then
      local ok, entries = Game.GetTransactionSystem():GetItemList(drop)
      if ok then
        for _, entry in ipairs(entries) do add(entry:GetID(), nil, true) end
      end
    else
      add(object:GetItemID(), object:GetEntityID(), false)
    end
    listed[key] = true
  end
  if aimedDrop then read(function() considerDrop(Game.FindEntityByID(aimedDrop),true) end) end
  for key, id in pairs(groundIds) do
    local obj = Game.FindEntityByID(id)
    if obj then read(function() considerDrop(obj,false) end) else groundIds[key] = nil end
  end
  local seen, nearby, observedActions = {}, {}, {}
  local fallenAllies = 0
  local origin = npc:GetWorldPosition()
  local function observeObject(obj)
    if not obj then return end
    considerDrop(obj,false)
    local id = tostring(obj:GetEntityID().hash)
    if seen[id] or id == tostring(npc:GetEntityID().hash) or id == tostring(Game.GetPlayer():GetEntityID().hash) then return end
    seen[id] = true
    local pos = obj:GetWorldPosition()
    local d = math.sqrt((pos.x-origin.x)^2+(pos.y-origin.y)^2+(pos.z-origin.z)^2)
    if d > TALK_RADIUS then return end
    local title = obj:IsNPC() and describe(obj).name or obj:GetDisplayName()
    if type(title) == "string" and title ~= "" and not title:match("^LocKey") then
      local silent, down, state
      if obj:IsNPC() then
        silent, down, state = condition(obj)
        local observed = silent or down or (state == "Combat" and "в боевом режиме")
        if observed then title = title .. " — " .. observed end
        local affiliation = read(function() return obj:GetAffiliation() end)
        if type(affiliation) == "string" and affiliation ~= "" and affiliation ~= "None" and affiliation ~= "Unknown" then
          title = title .. " (" .. affiliation .. ")"
          local attitude = enum(read(function() return GameObject.GetAttitudeTowards(npc,obj) end))
          if (silent or down) and attitude == "AIA_Friendly" then fallenAllies = fallenAllies + 1 end
          if attitude then title = title .. ", твоё отношение к этому человеку: " .. attitude end
        end
      end
      if obj:IsNPC() then
        local visible = read(function() return Game.GetTargetingSystem():IsVisibleTarget(npc,obj) end)
        if visible then
          title = title .. " (в поле зрения)"
          if delivery == "спокойно" and state == "Combat" and not silent and not down then delivery = "настороженно" end
        end
        if read(function() return Game.GetSceneSystem():GetScriptInterface():AreEntitiesInDialogue(npc:GetEntityID(),obj:GetEntityID()) end) then
          observedActions[#observedActions+1] = "разговариваешь с " .. describe(obj).name
          title = title .. " (разговариваешь с этим персонажем)"
        end
      elseif read(function()
        local user = Game.GetWorkspotSystem():GetDeviceUser(obj:GetEntityID())
        return user and user:GetEntityID().hash == npc:GetEntityID().hash
      end) then
        observedActions[#observedActions+1] = "используешь объект «" .. title .. "»"
      end
      nearby[#nearby+1] = {d=d, title=title, target=obj:IsNPC() and not silent and not down and read(function() return obj:IsActive() end) and obj:GetEntityID() or nil}
    end
  end
  read(function()
    local query = TargetSearchQuery.new()
    query.testedSet, query.maxDistance, query.ignoreInstigator = TargetingSet.Complete, TALK_RADIUS, true
    local _, parts = Game.GetTargetingSystem():GetTargetParts(npc, query)
    for _, part in ipairs(parts or {}) do
      read(function() observeObject(TS_TargetPartInfo.GetComponent(part):GetEntity()) end)
    end
  end)
  for key, id in pairs(attachedIds) do
    if not seen[key] then read(function() observeObject(Game.FindEntityByID(id)) end) end
  end
  facts[#facts+1] = "Подача реплики: " .. delivery
  table.sort(nearby, function(a,b) return a.d < b.d end)
  if fallenAllies > 0 then facts[#facts+1] = "Дружественных персонажей рядом мертвыми или выведенными из боя обнаружено: " .. fallenAllies end
  for i=1,math.min(4,#nearby) do facts[#facts+1] = string.format("Рядом: %s (%.0f м)",nearby[i].title,nearby[i].d) end
  if #nearby==0 then facts[#facts+1] = "Нет сведений о других участниках рядом" end
  local work = read(function() return Game.GetWorkspotSystem():IsActorInWorkspot(npc) end)
  local controller = read(function() return npc:GetAIControllerComponent() end)
  if controller and not down then
    for _, task in ipairs({{"AIPatrolCommand","выполняешь команду патрулирования"},
        {"AIHoldPositionCommand","удерживаешь позицию"}, {"AIFollowTargetCommand","выполняешь команду следования за целью"}}) do
      if read(function() return controller:IsCommandActive(task[1]) end) then
        observedActions[#observedActions+1] = task[2]
      end
    end
  end
  if work then
    facts[#facts+1] = "Выполняешь анимацию в игровой точке"
    local clip = requestedClips[tostring(npc:GetEntityID().hash)]
    if clip and clipClock - clip.at <= 2 then
      facts[#facts+1] = "Движок недавно запросил анимацию в этой точке: " .. clip.name .. " (запуск не подтверждён)"
    end
    local tags = read(function() return npc:GetCurrentWorkspotTags() end) or {}
    for i = 1, math.min(#tags, 10) do
      local tag = name(tags[i])
      if type(tag) == "string" and tag ~= "" and #tag <= 160 then
        facts[#facts+1] = "Метка текущего занятия: " .. tag
        local labels = {boxing="занимаешься боксом", sparring="участвуешь в спарринге", smoking="куришь",
          sitting="сидишь", drinking="пьёшь", eating="ешь", sleeping="спишь"}
        local label = labels[tag:lower()]
        if label then observedActions[#observedActions+1] = label end
      end
    end
    local info = read(function() return Game.GetWorkspotSystem():GetExtendedInfo(npc) end)
    if info and info.entering then facts[#facts+1] = "Приступаешь к занятию" end
    if info and info.inMotion then facts[#facts+1] = "Двигаешься во время занятия" end
    if info and info.inReaction then facts[#facts+1] = "Реагируешь на происходящее во время занятия" end
    if info and info.playingSyncAnim and type(appearance)=="string" and
        (appearance:lower():find("jock",1,true) or appearance:lower():find("workout",1,true)) then
      facts[#facts+1] = "Текущее занятие: по признакам игры парная тренировка. Если собеседник видит бокс или спарринг, это согласуется с происходящим"
    end
    if info and info.playingSyncAnim then facts[#facts+1] = "Выполняешь синхронную анимацию" end
    if type(appearance)=="string" and appearance:lower():find("workout",1,true) then
      facts[#facts+1] = "Занят в игровой точке; вариант персонажа тренировочный. Возможна тренировка, точный приём неизвестен"
    end
    local exiting = info and info.exiting
    if exiting then facts[#facts+1] = "Завершает занятие" end
  else
    local speedSquared = read(function()
      local v = npc:GetVelocity()
      return v.x*v.x + v.y*v.y
    end)
    if speedSquared then
      facts[#facts+1] = speedSquared > 0.04 and "Перемещается" or "На месте"
      if #observedActions == 0 then observedActions[1] = speedSquared > 0.04
        and "перемещаешься; цель движения неизвестна" or "остаёшься на месте; точное занятие неизвестно" end
    end
  end
  local current = #observedActions > 0 and table.concat(observedActions, ", ")
    or (work and "идёт анимация в игровой точке; точное занятие по ней не определено"
      or "точное занятие не определено; учитывай наблюдения о движении, позе и реакции")
  if ride then current=ride end
  facts[#facts+1] = "Действие собеседника сейчас: " .. current
  trace.write("npc.activity", tostring(npc:GetEntityID().hash) .. " " .. current)
  local availability
  item.offer, availability = interactions.observe(npc, down)
  table.sort(drops,function(a,b)
    if a.pointed ~= b.pointed then return a.pointed end
    if a.distance ~= b.distance then return a.distance < b.distance end
    return a.key < b.key
  end)
  item.drops = {}
  if #drops == 0 then facts[#facts+1] = "Лежащие предметы в пределах 30 м не обнаружены" end
  for i = 1, math.min(12, #drops) do
    local drop = drops[i]
    local prefix = "На земле"
    if not down and (mode == "follow" or mode == "wait") and drop.distance <= 3 then
      item.drops[#item.drops+1] = drop
      prefix = "подбор #" .. #item.drops
    end
    facts[#facts+1] = string.format("%s: %s (%s, %.1f м%s)",prefix,drop.name,drop.kind,drop.distance,
      drop.pointed and ", под прицелом" or "")
  end
  if aim and aim.hash ~= item.entityID.hash and not down and (mode == "follow" or mode == "wait") then
    local target = read(function() return Game.FindEntityByID(aim) end)
    if target and read(function() return target:IsNPC() and target:IsActive() end) and interactions.canTryDefense(npc) then
      trace.write("turn.aimTarget", item.name .. " -> " .. describe(target).name .. " id=" .. tostring(aim.hash))
      item.attackId = aim
      facts[#facts+1] = "доступно attack_target: цель под прицелом — " .. describe(target).name
    end
  end
  facts[#facts+1] = availability
  item.attackOptions={}
  if not down and (mode=="follow" or mode=="wait") and interactions.canTryDefense(npc) then
    for _,entry in ipairs(nearby) do
      if entry.target and #item.attackOptions<20 then
        local n=#item.attackOptions+1
        item.attackOptions[n]=entry.target
        facts[#facts+1]=string.format("Цель #%d [%s; %.1f м%s]",n,entry.title:gsub("[%[%]]",""),entry.d,
          aim and aim.hash==entry.target.hash and "; под прицелом" or "")
      end
    end
  end
  local actions = {item.name, "режим=" .. mode, availability}
  local blocked = interactions.questReason(npc)
  if blocked then
    actions = {item.name, "только разговор", blocked}
    facts[#facts+1] = "Доступен только разговор: " .. blocked
  else
    if not down then actions[#actions+1] = mode == "inactive" and "follow" or "follow/wait/home" end
    if #item.drops > 0 then
      for i, drop in ipairs(item.drops) do actions[#actions+1] = "pickup #" .. i .. " " .. drop.name end
    end
    if not item.offer.fight then actions[#actions+1] = down and "fight: выведен из боя" or "fight: игра не подтвердила возможность боя с Ви" end
    local attackStatus = item.attackId and "attack_target доступно" or
      ((mode ~= "follow" and mode ~= "wait") and "attack_target: нужен спутник" or
      (not interactions.canTryDefense(npc) and "attack_target: нет активного боевого ИИ с отслеживанием цели" or "attack_target: нужна другая активная цель под прицелом"))
    actions[#actions+1] = attackStatus
    if not item.attackId then facts[#facts+1] = attackStatus end
  end
  local summary = table.concat(actions, " | ")
  print("[NightCityTalk] npc.actions " .. summary)
  trace.write("npc.actions", summary)
  if companion.isDefending(npc) then facts[#facts+1] = "Движку передана цель для защиты Ви; попадание или выстрел не подтверждены" end
  for row in db:nrows("SELECT kind FROM combat_memory WHERE campaign=" .. quote(campaign) .. " AND actor=" .. quote(combatKey(npc)) .. " ORDER BY kind") do
    if combatFacts[row.kind] then facts[#facts+1] = "Запомненное событие: " .. combatFacts[row.kind] end
  end
  local receipt = 0
  for row in db:nrows("SELECT amount FROM payment_receipts WHERE campaign=" .. quote(campaign) ..
      " AND actor=" .. quote(combatKey(npc)) .. " ORDER BY turn DESC LIMIT 1") do receipt = row.amount end
  facts[#facts+1] = "Последний подтверждённый перевод Ви: " .. tostring(receipt)
  local knownContact = read(function()
    if npc:IsCrowd() or not item.name or item.name == "" then return false end
    local journal = Game.GetJournalManager()
    local context, filter = JournalRequestContext.new(), JournalRequestStateFilter.new()
    filter.active = true
    context.stateFilter = filter
    for _, contact in ipairs(journal:GetContacts(context)) do
      if contact:IsKnown(journal) and contact:GetLocalizedName(journal) == item.name then return true end
    end
  end)
  local activity = (knownContact and "Знакомый контакт. " or "") .. table.concat(facts, ", ")
  trace.write("npc.context", item.name .. " " .. gender .. " " .. activity)
  return quote(gender), quote(activity)
end
describe = function(npc)
  local origin=proxy.identity(npc)
  if origin then return {id=origin.profile,name=origin.name,entity=npc,entityID=npc:GetEntityID()} end
  local function resolve(raw)
    if type(raw) ~= "string" or raw:find("{TEXT_",1,true) or raw == "" or raw=="None" or raw=="Unknown" then return end
    local locKey = raw:match("^%s*[Ll][Oo][Cc][Kk][Ee][Yy]#%s*(%d+)%s*$")
    if locKey then
      local text = localizedNames[locKey] or read(function() return GetLocalizedText("LocKey#" .. locKey) end)
      if type(text)=="string" and text~="" and not text:find("{TEXT_",1,true) and not text:lower():find("lockey#",1,true) then return text end
    elseif not raw:match("^Character%.") then return raw end
  end
  local record = read(function() return TweakDBInterface.GetCharacterRecord(npc:GetRecordID()) end)
  local function field(fn)
    local raw = read(function() return fn(record) end)
    if raw then
      return resolve(read(function() return GetLocalizedTextByKey(raw) end)) or
        resolve(read(function() return LocKeyToString(raw) end))
    end
  end
  local name
  if record and read(function() return npc:GetPS():HasAlternativeName() end) then
    name = field(function(r) return r:AlternativeFullDisplayName() end) or field(function(r) return r:AlternativeDisplayName() end)
  end
  local live = resolve(read(function() return npc:GetDisplayName() end))
  local generic = {NPC=true,Unknown=true,["Житель Найт-Сити"]=true,["Гражданский"]=true,["Прохожий"]=true,["Неизвестный"]=true,["Офицер полиции"]=true,["Police Officer"]=true,Civilian=true}
  if not name and live and not generic[live] then name=live end
  if not name and record then
    name = field(function(r) return r:FullDisplayName() end) or field(function(r) return r:DisplayName() end)
  end
  name = name or resolve(read(function() return npc:GetTweakDBFullDisplayName(false) end))
    or resolve(read(function() return npc:GetTweakDBDisplayName(false) end)) or live or "Житель Найт-Сити"
  if restoredIdentity and generic[name] and tostring(npc:GetEntityID().hash)==restoredIdentity.hash
      and combatKey(npc)==restoredIdentity.actor then
    name=restoredIdentity.name
  end
  -- Restrict locale-dependent lowercasing to ASCII to preserve UTF-8 bytes.
  local key = name:gsub("[A-Z]", string.lower):gsub("В", "в"):gsub("М", "м"):gsub("О", "о")
  for id, aliases in pairs(profiles) do
    for _, alias in ipairs(aliases) do
      if key == alias then
        return {id=id, name=name, entity=npc, entityID=npc:GetEntityID()}
      end
    end
  end
  local id = npc:GetEntityID().hash
  if scannedIdentity and scannedIdentity.hash==tostring(id) then name=scannedIdentity.name end
  return {id="npc:" .. tostring(id) .. ":" .. name, name=name, entity=npc, entityID=npc:GetEntityID()}
end
local function pick()
  local player = Game.GetPlayer()
  if not player then return end
  local npc = Game.GetTargetingSystem():GetLookAtObject(player, false, false)
  selected = npc and npc:IsNPC() and describe(npc) or nil
end
local function conversationReason(item)
  if not item then return end
  local clinic = item.id == "viktor" or item.id == "misty"
  local shop = clinic and item.id or read(function() return item.entity:IsVendor() end)
  local reason, detail = interactions.questReason(item.entity, shop, isCompanion(item.entity))
  if reason then trace.write("conversation.block", tostring(item.name) .. " profile=" .. tostring(item.id) ..
    " shop=" .. tostring(not not shop) .. " " .. reason .. " " .. (detail or "")) end
  return reason
end
local function startAddress()
  if pending then return end
  releaseInteractions()
  local player = Game.GetPlayer()
  selected = player and {id="@address", name="Разговор с NPC рядом", entity=player} or nil
  status, answer, draft, visible = "Назовите персонажа, наведитесь на него или продолжите разговор.", "", "", true
end
local function words(s)
  s = s:gsub("[A-Z]",string.lower):gsub("Ё","е"):gsub("ё","е")
  s = s:gsub(string.char(208) .. "[" .. string.char(144) .. "-" .. string.char(175) .. "]", function(ch)
    local n = ch:byte(2) + 32
    return n < 192 and string.char(208,n) or string.char(209,n-64)
  end)
  return " " .. s:gsub("[\001-\047\058-\064\091-\096\123-\127]+"," "):gsub("^ +",""):gsub(" +$","") .. " "
end
local lastId, previousAim, voiceAim, voiceDrop, voiceCar
local previewActors = setmetatable({}, {__mode="v"})
local function aimedId()
  local ok, id, actor, drop = pcall(function()
    local npc = Game.GetTargetingSystem():GetLookAtObject(Game.GetPlayer(), false, false)
    if npc and npc:IsNPC() then return npc:GetEntityID(), npc end
    local ground = interactions.groundDrop(npc)
    if ground then return nil, nil, ground:GetEntityID() end
  end)
  if ok then return id, actor, drop end
end
local function key(id)
  return id and tostring(id.hash)
end
-- Names are UTF-8. Compare characters, including an omitted or extra letter.
local function closeName(a, b)
  local function letters(word)
    local result = {}
    for c in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do result[#result+1] = c end
    return result
  end
  local x, y = letters(a), letters(b)
  if #y < 5 or math.abs(#x-#y) > 1 then return false end
  local i, j, edits = 1, 1, 0
  while i <= #x and j <= #y do
    if x[i] == y[j] then i, j = i+1, j+1
    else
      edits = edits+1
      if edits > 1 then return false end
      if #x >= #y then i = i+1 end
      if #y >= #x then j = j+1 end
    end
  end
  return edits + (#x-i+1) + (#y-j+1) == 1
end
local function remember(item, aim)
  lastId, previousAim = item.entity:GetEntityID(), key(aim)
end
local function address(phrase, aim, voice)
  local player = Game.GetPlayer()
  local here, text = player:GetWorldPosition(), words(phrase)
  text = text:gsub(" куки ", " "):gsub(" пика ", " ")
  local matches, longest, nearby, candidates = {}, 0, {}, {}
  local opening = text:match("^ (%S+)")
  local function consider(npc)
    if not npc or not npc:IsNPC() then return end
    if proxy.sourceOfActiveCopy(npc:GetEntityID()) then return end
    local pos = npc:GetWorldPosition()
    if (pos.x-here.x)^2+(pos.y-here.y)^2+(pos.z-here.z)^2 > TALK_RADIUS^2 then return end
    local hash = key(npc:GetEntityID())
    if candidates[hash] then return end
    local item = describe(npc)
    candidates[hash] = item
    nearby[item.name] = true
    local names = profiles[item.id] or {item.name, item.name:match("^%S+")}
    for _, name in ipairs(names) do
      local alias = words(name)
      local score
      if text:sub(1, #alias) == alias then score = name:find("%s") and 6 or 5
      elseif voice and opening and not name:find("%s") then
        local first = alias:sub(2,-2)
        local finalLetter = first:match("([\194-\244][\128-\191]*)$")
        if closeName(opening, first) or (finalLetter and #first >= 10 and opening == first .. finalLetter .. "а") then
          score = 4
        end
      end
      if not score and text:find(alias,1,true) then score = name:find("%s") and 3 or 2 end
      if score then
        if score > longest then matches, longest = {}, score end
        if score == longest then matches[tostring(npc:GetEntityID().hash)] = item end
      end
    end
  end
  if voice then
    pcall(function()
      local npc = previewActors.target
      if npc and npc:IsAttached() then consider(npc) end
    end)
  end
  for _, id in pairs(attachedIds) do pcall(function() consider(Game.FindEntityByID(id)) end) end
  for _, id in pairs({aim=aim, last=lastId}) do pcall(function() consider(Game.FindEntityByID(id)) end) end
  pcall(consider, companion.target())
  local ts = Game.GetTargetingSystem()
  pcall(function() consider(ts:GetLookAtObject(player,false,false)) end)
  pcall(function()
    local query = TargetSearchQuery.new()
    query.testedSet, query.maxDistance, query.ignoreInstigator = TargetingSet.Complete, TALK_RADIUS, true
    local _, parts = ts:GetTargetParts(player, query)
    for _, part in ipairs(parts or {}) do
      pcall(function() consider(TS_TargetPartInfo.GetComponent(part):GetEntity()) end)
    end
  end)
  local function accept(item, method)
    local reason = conversationReason(item) or condition(item.entity)
    if reason then
      trace.write("turn.unavailable", item.name .. " " .. reason)
      return nil, reason
    end
    local pos = item.entity:GetWorldPosition()
    local distance = math.sqrt((pos.x-here.x)^2+(pos.y-here.y)^2+(pos.z-here.z)^2)
    trace.write("turn.distance", string.format("%s id=%s via=%s distance_m=%.2f", item.name, key(item.entity:GetEntityID()), method, distance))
    return item, nil, method
  end
  local direct = text:match("^ эй (%S+)") or opening
  if direct=="напарник" or direct=="напарница" then
    local ally=companion.target()
    local recipient=ally and candidates[key(ally:GetEntityID())]
    if recipient then return accept(recipient,"companion_alias") end
    return nil,"Спутника нет рядом."
  end
  local first, item = next(matches)
  if not first then
    local aimed, last = candidates[key(aim)], candidates[key(lastId)]
    if aimed and (key(aim) ~= previousAim or not last) then return accept(aimed, "aim") end
    if last then return accept(last, "last") end
    local names = {}
    for name in pairs(nearby) do names[#names+1] = name end
    table.sort(names)
    local hint = #names > 0 and ("Рядом: " .. table.concat(names, ", ", 1, math.min(5, #names))) or "В радиусе 30 м персонажи не найдены."
    return nil, "Не удалось определить собеседника. " .. hint .. " Наведись на NPC перед записью или назови его по имени."
  end
  if next(matches, first) then return nil, "Подходят несколько персонажей. Уточните полное имя." end
  return accept(item, longest == 4 and "name_close" or "name")
end
local function giveTestMoney()
  if pending then return end
  local ok, message = pcall(function()
    local player = Game.GetPlayer()
    local npc = player and Game.GetTargetingSystem():GetLookAtObject(player, false, false)
    if not npc or not npc:IsNPC() then return "Наведите прицел на NPC." end
    local name = describe(npc).name
    return (name ~= "" and name or "NPC") .. " — " .. interactions.addTestMoney(npc)
  end)
  if not ok then trace.write("money.testError", tostring(message)) end
  status, visible = ok and message or "Не удалось проверить начисление. Подробности в журнале.", true
end
local function playerRide(slot)
  status = companion.playerRideAction(slot)
  print("[NightCityTalk] " .. status)
end
registerHotkey("nightcitytalk_board", "NightCityTalk: сесть в машину к спутнику", function() playerRide() end)
registerHotkey("nightcitytalk_test_money", "NightCityTalk: добавить NPC 5 €$", giveTestMoney)
registerHotkey("nightcitytalk_select", "NightCityTalk: выбрать собеседника", function()
  stopProbe()
  if eventTurn then cancelTurn("") end
  local ok = pcall(startAddress)
  if not ok then status = "Не удалось определить NPC под прицелом." end
  if ok and selected and not pending and not acquireInteractions() then selected = nil end
end)
registerHotkey("nightcitytalk_face_test", "NightCityTalk: проверить челюсть NPC", function()
  if pending or locked or faceProbe then return end
  if not pcall(pick) or not selected then return end
  local ready, busy = pcall(nativeDialogue, selected.entity)
  if not ready or busy or interactions.questReason(selected.entity) then return end
  visible = false
  local ok, err = pcall(jaw, selected.entity, 1)
  print("[NightCityTalk] face test: " .. selected.id .. " " .. (ok and "open sent" or tostring(err)))
  if ok then faceProbe = {entity=selected.entity, remaining=2} end
end)
registerInput("nightcitytalk_mic", "NightCityTalk: удерживать для разговора", function(down)
  if not down then
    if voiceHeld and pending then
      stopRequested = pending
      status = "Завершаю запись…"
      trace.write("mic.keyUp", pending)
      stopMicrophone()
    end
    voiceHeld = false
    return
  end
  if eventTurn then cancelTurn("") end
  if voiceHeld or pending then return end
  stopProbe()
  if not pcall(startAddress) or not selected or not campaign:match("%S") then return end
  local preview
  voiceAim, preview, voiceDrop = aimedId()
  voiceCar = companion.aimVehicle()
  previewActors.target = nil
  local expected = voiceAim or lastId
  if lastId and key(voiceAim) == previousAim and key(lastId) ~= previousAim then
    expected, preview = lastId, nil
  end
  if expected and not preview then
    local ok, actor = pcall(function() return Game.FindEntityByID(expected) end)
    if ok then preview = actor end
  end
  if not acquireInteractions(preview or companion.target()) then selected=nil; return end
  local busyQuest = preview and conversationReason(describe(preview))
  if busyQuest or (preview and nativeDialogue(preview)) then
    releaseInteractions()
    status, visible = busyQuest or "Дождитесь окончания реплики персонажа.", true
    return
  end
  if preview then
    local here, pos = Game.GetPlayer():GetWorldPosition(), preview:GetWorldPosition()
    if (pos.x-here.x)^2+(pos.y-here.y)^2+(pos.z-here.z)^2 <= TALK_RADIUS^2 then
      speechGate.hold(preview)
      previewActors.target = preview
    end
  end
  local values = quote(campaign) .. "," .. quote(selected.id) .. ",'','mic_start'"
  if db:exec("INSERT INTO turns(campaign,npc,prompt,status,detail,trace_run) VALUES(" .. values .. "," .. quote(companion.reportedMode(selected.entity)) .. "," .. quote(traceRun) .. ")") == 0 then
    pending, voiceHeld, status = db:last_insert_rowid(), true, "Включаю микрофон…"
    trace.write("turn.voice", pending)
    clearCaption()
    voiceTurn = pending
    db:exec("INSERT OR REPLACE INTO preferences VALUES(1," .. quote(campaign) .. ")")
  else speechGate.release(); releaseInteractions() end
end)
registerForEvent("onInit", function()
  traceRun = trace.start(db)
  trace.write("session.start", "NightCityTalk 0.7.116 run=" .. tostring(traceRun))
  companion.installFearHooks()
  speechGate.install()
  local ok, err = pcall(Observe, "WorkspotGameSystem", "SendJumpToAnimEnt", function(_, actor, anim)
    if not actor or not anim then return end
    local clip = type(anim) == "string" and anim or read(function() return anim.value end)
    if type(clip) ~= "string" or clip == "" or #clip > 200 then return end
    local id = tostring(actor:GetEntityID().hash)
    requestedClips[id] = {name=clip, at=clipClock}
    trace.write("animation.request", id .. " " .. clip)
  end)
  if not ok then trace.write("observer.error", tostring(err)) end
  for _, event in ipairs({"OnWorkspotStartedEvent", "OnWorkspotFinishedEvent"}) do
    pcall(Observe, "ScriptedPuppet", event, function(actor) requestedClips[tostring(actor:GetEntityID().hash)] = nil end)
  end
  local observed, observeError = pcall(Observe, "ScriptedPuppet", "OnDamageReceived", function(victim, evt)
    if evt.totalDamageReceived <= 0 then return end
    local ok, err = pcall(function()
      local player = Game.GetPlayer()
      if not player then return end
      local source = evt.hitEvent.attackData:GetInstigator()
      if not source then return end
      local playerId = player:GetEntityID().hash
      if (companion.isDefending(source) or companion.rideState(source)) and victim:IsNPC() and victim:GetEntityID().hash~=source:GetEntityID().hash then
        local attack=evt.hitEvent.attackData
        local kind=read(function() return attack:GetAttackType() end)
        local weapon=read(function() return RPGManager.GetItemType(attack:GetWeapon():GetItemID()) end)
        trace.write(companion.rideState(source) and "ride.hit" or "defense.hit", "source=" .. tostring(source:GetEntityID().hash) .. " target=" .. tostring(victim:GetEntityID().hash) .. " attack=" .. tostring(kind) .. " weapon=" .. tostring(weapon))
      end
      if victim:GetEntityID().hash == playerId and source:IsNPC() then
        local ally=companion.target()
        if ally and ally:GetEntityID().hash==source:GetEntityID().hash then
          trace.write("follow.hitPlayer",tostring(source:GetEntityID().hash).." damage="..tostring(evt.totalDamageReceived))
        end
        rememberCombat(source, "hit_v")
        if companion.target() then companion.defend(source) end
      elseif companion.target() and victim:GetEntityID().hash==companion.target():GetEntityID().hash
          and source:GetEntityID().hash~=playerId and source:IsNPC() then
        companion.defend(source,"companionDamaged")
      elseif source:GetEntityID().hash == playerId and victim:IsNPC() then
        interactions.endTruce(victim:GetEntityID())
        rememberCombat(victim, "hit_npc")
      end
    end)
    if not ok then trace.write("combat.eventError", tostring(err)) end
  end)
  if not observed then trace.write("observer.error", tostring(observeError)) end
  for _, class in ipairs({"gameItemDropObject", "gameLootBag"}) do
    local ok, err = pcall(Observe, class, "OnGameAttached", function(obj)
      local id = obj:GetEntityID()
      groundIds[tostring(id.hash)] = id
    end)
    if not ok then trace.write("observer.error", class .. " " .. tostring(err)) end
  end
  Observe("PlayerPuppet", "OnDetach", function()
    require("target_hud").reset()
    scannedIdentity=nil
    world={poll=0}
    if eventTurn then cancelTurn("") end
    restoredIdentity=nil
    proxy.reset()
    requestedClips = {}
    interactions.clearTruces()
    companion.forgetWorld()
    attachedIds, restoreAge, stableActor, lastRestore = {}, nil, nil, nil
  end)
  Observe("PlayerPuppet", "OnGameAttached", function()
    restoreAge, stableActor = 2, nil
  end)
  for _, name in ipairs({"OnDetach", "OnGameAttached"}) do
    local event = name
    local ok, err = pcall(Observe, "NPCPuppet", event, function(npc)
      local id = npc:GetEntityID()
      if event == "OnDetach" then attachedIds[tostring(id.hash)] = nil else attachedIds[tostring(id.hash)] = id end
      companion.engineEvent(npc, event)
      if event == "OnDetach" then
        if stableActor and stableActor.hash == tostring(id.hash) then stableActor = nil end
        local actorKey = tostring(id.hash)
        interactions.endTruce(id)
        requestedClips[actorKey] = nil
        speechGate.detached(actorKey)
        if playback and playback.actorKey == actorKey then playback = nil end
        if faceProbe and faceProbe.entity == npc then faceProbe = nil end
        local previewDetached = previewActors.target == npc
        if previewDetached then previewActors.target = nil end
        if selected and (key(selected.entityID) == actorKey or (selected.id == "@address" and previewDetached)) then
          trace.write("turn.actorDetached", tostring(pending) .. " id=" .. actorKey)
          cancelTurn("Собеседник временно вышел из активной зоны.")
        end
      end
    end)
    if not ok then trace.write("observer.error", event .. " " .. tostring(err)) end
  end
  Observe("PreventionSystem", "OnToggleBlockSceneInteractions", function(_, evt)
    if evt.m_block then companionLock = false end
    if evt.m_block and locked then
      locked = false -- the game's new restriction owns the manager now
      cancelTurn("")
    end
  end)
  local hooked,hookError=pcall(Override,"GameObject","GetDisplayName",function(obj,original)
    local identity=proxy.identity(obj)
    if identity then return identity.name end
    return original()
  end)
  if not hooked then trace.write("scanner.nameHookError",tostring(hookError)) end
  ObserveAfter("NPCPuppet","CompileScannerChunks",function(npc)
    local identity=proxy.identity(npc)
    local visible=read(function()
      local preset=npc:GetRecord():ScannerModulePreset()
      local forced=npc:GetPS():GetForcedScannerPreset()
      if TDBID.IsValid(forced) then preset=TweakDBInterface.GetScannerModuleVisibilityPresetRecord(forced) end
      return preset:ShoulShowName()
    end)
    if visible==false then return end
    local defs=Game.GetAllBlackboardDefs().UI_ScannerModules
    local board=Game.GetBlackboardSystem():Get(defs)
    if not identity then
      scannedIdentity=nil
      local text=read(function() return FromVariant(board:GetVariant(defs.ScannerName)):GetDisplayName() end)
      if text and text:match("^LocKey#") then text=read(function() return GetLocalizedText(text) end) end
      if text and text~="" and not text:find("{TEXT_",1,true) and text~="Житель Найт-Сити" and not text:match("^LocKey#") then
        scannedIdentity={hash=tostring(npc:GetEntityID().hash),name=text}
      end
      return
    end
    local name=NewObject("ScannerName")
    name:Set(identity.name)
    board:SetVariant(defs.ScannerName,ToVariant(name),true)
    local displayed=read(function() return FromVariant(board:GetVariant(defs.ScannerName)):GetDisplayName() end)
    trace.write("scanner.companionName",identity.name.." board="..tostring(displayed))
  end)
  Observe("SubtitlesGameController", "OnInitialize", function(controller) hud = controller end)
  Observe("SubtitlesGameController", "OnUninitialize", function()
    observedSquads, codexCache = {}, {}
    require("target_hud").reset()
    trace.write("engine.hudUninitialize")
    speechGate.reset()
    pcall(releaseCompanionLock)
    stopProbe()
    if pending or locked or playback then cancelTurn("") end
    clearCaption()
    lastId, previousAim, voiceAim = nil, nil, nil
    hud = nil
  end)
  db:exec([[CREATE TABLE IF NOT EXISTS turns (
    id INTEGER PRIMARY KEY, campaign TEXT NOT NULL, npc TEXT NOT NULL,
    prompt TEXT NOT NULL, answer TEXT DEFAULT '', memory TEXT DEFAULT '',
    status TEXT NOT NULL DEFAULT 'pending', detail TEXT DEFAULT '',
    created INTEGER NOT NULL DEFAULT (strftime('%s','now'))
  )]])
  local columns = {}
  for row in db:nrows("PRAGMA table_info(turns)") do columns[row.name] = true end
  for _, col in ipairs({"npc_gender","npc_activity","trace_run"}) do
    if not columns[col] then db:exec("ALTER TABLE turns ADD COLUMN " .. col .. " TEXT NOT NULL DEFAULT ''") end
  end
  db:exec("CREATE TABLE IF NOT EXISTS companion_snapshots (id INTEGER PRIMARY KEY AUTOINCREMENT, actor TEXT, hash TEXT, mode TEXT)")
  db:exec("CREATE TABLE IF NOT EXISTS companion_templates (snapshot INTEGER PRIMARY KEY, hash INTEGER, length INTEGER, appearance TEXT)")
  local hasProfile,hasManaged=false,false
  for col in db:nrows("PRAGMA table_info(companion_snapshots)") do
    if col.name=="profile" then hasProfile=true end
    if col.name=="managed" then hasManaged=true end
  end
  if not hasManaged then assert(db:exec("ALTER TABLE companion_snapshots ADD COLUMN managed INTEGER DEFAULT 0")==0) end
  if not hasProfile then assert(db:exec("ALTER TABLE companion_snapshots ADD COLUMN profile TEXT")==0) end
  db:exec("CREATE TABLE IF NOT EXISTS crowd_settings (id INTEGER PRIMARY KEY, enabled INTEGER NOT NULL)")
  for pref in db:nrows("SELECT enabled FROM crowd_settings WHERE id=1") do proxy.enabled=tonumber(pref.enabled)==1 end
  db:exec("CREATE TABLE IF NOT EXISTS payment_receipts (turn INTEGER PRIMARY KEY, campaign TEXT, actor TEXT, amount INTEGER)")
  db:exec("CREATE INDEX IF NOT EXISTS receipts_by_actor ON payment_receipts(campaign,actor,turn)")
  db:exec("CREATE TABLE IF NOT EXISTS combat_memory (campaign TEXT, actor TEXT, kind TEXT, PRIMARY KEY(campaign,actor,kind))")
  db:exec("CREATE TABLE IF NOT EXISTS preferences (id INTEGER PRIMARY KEY, campaign TEXT NOT NULL)")
  db:exec("CREATE TABLE IF NOT EXISTS llm_settings (id INTEGER PRIMARY KEY, model TEXT NOT NULL)")
  db:exec("CREATE TABLE IF NOT EXISTS voice_service(id INTEGER PRIMARY KEY,stamp INTEGER,state TEXT)")
  db:exec("CREATE TABLE IF NOT EXISTS speech_settings (id INTEGER PRIMARY KEY, language TEXT NOT NULL)")
  for row in db:nrows("SELECT language FROM speech_settings WHERE id=1") do speechLanguage=row.language end
  for row in db:nrows("SELECT model FROM llm_settings WHERE id=1") do modelSetting, modelDraft = row.model, row.model end
  db:exec("CREATE TABLE IF NOT EXISTS voice_position (id INTEGER PRIMARY KEY, pan REAL, gain REAL)")
  db:exec("DELETE FROM voice_position")
  for row in db:nrows("SELECT campaign FROM preferences WHERE id=1") do campaign = row.campaign end
end)
registerForEvent("onShutdown", function() require("target_hud").reset(); speechGate.reset(); pcall(releaseCompanionLock); companion.release(); pcall(proxy.shutdown); stopProbe(); if pending or locked or playback then cancelTurn("") end end)
registerForEvent("onOverlayOpen", function() overlayOpen = true end)
registerForEvent("onOverlayClose", function()
  overlayOpen = false
  if locked and not pending then cancelTurn("") end
end)
-- Keep the last announced state while speech is busy. Multiple changes collapse
-- to the current situation, and a load or a new companion starts a fresh baseline.
local function observeWorld(dt)
  world.poll=world.poll+dt
  if world.poll<0.25 then return end
  world.poll=0
  local npc,player=companion.target(),Game.GetPlayer()
  local id=npc and key(npc:GetEntityID())
  if not npc or not player or not npc:IsAttached() or not npc:IsActive() then id=nil end
  local heat=id and wantedLevel(player)
  local combat
  if id then combat=read(function() return player:IsInCombat() end) end
  if id~=world.id then
    if eventTurn then cancelTurn("") end
    world={id=id,poll=0,heat=heat,combat=combat}
    return
  end
  if not id then return end
  local changes={}
  if heat~=nil and world.heat~=nil and heat~=world.heat then
    changes[#changes+1]="Уровень розыска собеседника изменился с "..world.heat.." до "..heat.." из 5."
  else world.heat=heat end
  if combat~=nil and world.combat~=nil and combat~=world.combat then
    changes[#changes+1]=combat and "Собеседник вступил в бой." or "Собеседник вышел из боя."
  else world.combat=combat end
  local path=companion.pathEvent()
  if path then table.insert(changes,1,path) end
  local change=table.concat(changes," ")
  if change=="" then world.change=nil; return end
  if change~=world.change then
    world.change,world.since=change,clipClock
    trace.write("world.changed",id.." "..change)
    if eventTurn then
      for row in db:nrows("SELECT status FROM turns WHERE id="..eventTurn) do
        if row.status=="world_event" or row.status=="working" then cancelTurn("") end
        break
      end
    end
    return
  end
  if not path and clipClock-world.since>15 then
    world.heat,world.combat,world.change=heat,combat,nil
    trace.write("world.expired",id)
    return
  end
  if clipClock-world.since<1 or clipClock<(world.nextSpeech or 0) or pending or voiceHeld or playback or locked
      or overlayOpen or not hud or nativeDialogue(npc) then return end
  local a,b=npc:GetWorldPosition(),player:GetWorldPosition()
  if not path and (a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2>TALK_RADIUS^2 then return end
  local item=describe(npc)
  local reason,down=condition(npc)
  if reason or down or conversationReason(item) then return end
  local gender,activity=snapshot(item)
  if db:exec("INSERT INTO turns(campaign,npc,prompt,status,detail,npc_gender,npc_activity,trace_run) VALUES("..
      quote(campaign)..","..quote(item.id)..",'','world_event',"..quote(change)..","..gender..","..activity..","..quote(traceRun)..")")~=0 then return end
  selected,pending,answer,lockAge=item,db:last_insert_rowid(),"",0
  eventTurn=pending
  if path then companion.pathEventSubmitted(path) end
  world.heat,world.combat,world.change,world.nextSpeech=heat,combat,nil,clipClock+5
  trace.write("world.submitted",pending.." "..id.." "..change)
end
registerForEvent("onUpdate", function(dt)
  if hud then require("target_hud").update(dt,aimedId,describe,condition,TALK_RADIUS,groundIds) end
  clipClock = clipClock + dt
  if not hud then world.micState=nil
  elseif not pending and clipClock>=(world.micPoll or 0) then
    world.micPoll=clipClock+1
    local state="waiting"
    for row in db:nrows("SELECT state FROM voice_service WHERE id=1 AND stamp BETWEEN strftime('%s','now')-8 AND strftime('%s','now')+1") do state=row.state end
    if world.micState~=state then
      world.micState=state
      trace.write("mic.service",state)
    end
  end
  trace.tick(dt)
  if restoreAge then
    local ok, err = pcall(restoreCompanion, dt)
    if not ok then restoreAge = nil; trace.write("companion.restoreError", tostring(err)) end
  end
  speechGate.tick(dt)
  if actionCheck and pending == actionId then actionCheck.age = actionCheck.age + dt end
  if previousAim and previousAim ~= key(lastId) and key(aimedId()) ~= previousAim then previousAim = nil end
  stopMicrophone()
  local active=companion.target()
  if active and hud and read(function() return active:IsAttached() end) and clipClock>=(world.healthAt or 0) then
    world.healthAt=clipClock+0.25
    local reason,down=condition(active)
    if reason or down then
      trace.write("companion.incapacitated",key(active:GetEntityID()).." "..(reason or down))
      companion.release()
      saveCompanion("home",active,"follow")
      proxy.leaveBody(active)
      if pending and selected and key(selected.entityID)==key(active:GetEntityID()) then cancelTurn(reason or down) end
    end
  end
  local notice, failedActor, detached = companion.update(dt)
  if detached and not companion.target() then proxy.reset(); restoreAge, stableActor = 0, nil end
  if failedActor then
    local ok, err = pcall(saveCompanion, "home", failedActor, "follow")
    if not ok then trace.write("companion.saveError", tostring(err)) end
  end
  local proxyOk, recruited=pcall(proxy.tick,dt,companion,function(source,npc)
    if speechGate.owns(source) then speechGate.hold(npc) end
    if selected and key(selected.entityID)==key(source:GetEntityID()) then selected.entity,selected.entityID=npc,npc:GetEntityID() end
    if previewActors.target and key(previewActors.target:GetEntityID())==key(source:GetEntityID()) then previewActors.target=npc end
    if playback and playback.actorKey==key(source:GetEntityID()) then playback.entity,playback.actorKey=npc,key(npc:GetEntityID()) end
  end)
  if not proxyOk then
    if proxy.enabled then trace.write("follow.proxyError",tostring(recruited)) end
    proxy.enabled=false
  elseif recruited then
    lastId=recruited:GetEntityID()
    local ok,err=pcall(saveCompanion,companion.intent(recruited),recruited,"inactive")
    if not ok then trace.write("companion.saveError",tostring(err)) end
  end
  local lockOk = pcall(updateCompanionLock)
  if not lockOk then pcall(releaseCompanionLock) end
  if notice then status, visible = notice, true end
  if faceProbe then
    faceProbe.remaining = faceProbe.remaining - dt
    if faceProbe.remaining <= 0 then stopProbe() end
  end
  if (locked or pending) and selected then
    lockAge = lockAge + dt
    local actor=selected.id=='@address' and (previewActors.target or companion.target()) or selected.entity
    local ok, busy = pcall(nativeDialogue, actor)
    if not ok or busy or (pending and lockAge > 150) then
      cancelTurn("Штатная реплика: дождитесь окончания.")
      return
    end
  end
  if playback and not playback.finished then advanceFace(dt) end
  if widget and hud and (voiceTurn or captionTTL > 0) then
    pcall(function()
      if not hud.m_disabledBySettings then
        hud:GetRootWidget():SetVisible(true)
        panel:SetVisible(true)
        widget:SetVisible(true)
      end
    end)
  end
  if captionTTL > 0 then
    captionTTL = captionTTL - dt
    if captionTTL <= 0 then clearCaption() end
  end
  local ok,err=pcall(observeWorld,dt)
  if not ok and world.error~=tostring(err) then world.error=tostring(err); trace.write("world.error",world.error) end
  if not pending then return end
  elapsed = elapsed + dt
  if elapsed < 0.08 then return end
  elapsed = 0
  if selected and selected.id ~= "@address" then
    local reason, down = condition(selected.entity)
    reason = conversationReason(selected) or reason
    if reason or (down and not selected.down) then
      reason = reason or "Персонаж упал. Обратитесь к нему снова."
      trace.write("turn.interrupted", selected.name .. " " .. reason)
      cancelTurn(reason)
      visible = true
      return
    end
  end
  local row
  for result in db:nrows("SELECT status, prompt, answer, detail FROM turns WHERE id=" .. pending) do row = result end
  if row then
    if (row.status == "mic_start" or row.status == "mic_early") and lockAge >= 10 then
      db:exec("UPDATE turns SET status='error',detail='Запись не началась. Проверьте, запущен ли сервис Алисы, и повторите реплику.' WHERE id=" ..
        pending .. " AND status IN ('mic_start','mic_early')")
      return
    end
    if tracedTurn ~= pending then tracedTurn, tracedPhrase, tracedMicState = pending, nil, nil end
    if row.status ~= tracedMicState and (row.status == "recording" or row.status == "recognizing" or row.status == "mic_stop") then
      tracedMicState = row.status
      trace.write("mic.state", pending .. " " .. row.status)
    end
    if row.status == "done" or row.status == "error" then
      trace.write("turn." .. row.status, pending .. " action=" .. (actionId == pending and "issued" or "none") .. (row.detail and row.detail ~= "" and " reason=" .. row.detail or ""))
    end
    if row.prompt ~= "" and tracedPhrase ~= row.prompt then
      tracedPhrase = row.prompt
      trace.write("turn.phrase", pending .. " " .. row.prompt)
    end
    if voiceTurn == pending and row.prompt ~= "" then
      if row.prompt ~= captionText then
        captionText = row.prompt
        display(captionText, Game.GetPlayer(), "Ви")
      end
      if row.status ~= "recording" and row.status ~= "mic_stop" and row.status ~= "recognizing" then
        captionTTL, voiceTurn = 4, nil
      end
    end
    if row.status == "address" then
      local item, reason, method = address(row.prompt, voiceAim, true)
      if not item or nativeDialogue(item.entity) then
        reason = reason or "Персонаж занят штатным диалогом."
        db:exec("UPDATE turns SET status='error',detail=" .. quote(reason) .. " WHERE id=" .. pending .. " AND status='address'")
      else
        item.aimedCar = voiceCar
        remember(item, voiceAim)
        selected = item
        speechGate.hold(item.entity)
        local gender, activity = snapshot(item, voiceAim, voiceDrop)
        trace.write("turn.addressee", pending .. " " .. item.name .. " id=" .. tostring(item.entity:GetEntityID().hash) .. " via=" .. method)
        db:exec("UPDATE turns SET npc=" .. quote(item.id) .. ",npc_gender=" .. gender .. ",npc_activity=" .. activity .. ",detail=" .. quote(companion.reportedMode(item.entity)) ..
          ",status='pending' WHERE id=" .. pending .. " AND status='address'")
      end
      return
    end
    if row.status == "action_request" then
      if actionId ~= pending then
        trace.write("turn.action", pending .. " " .. row.detail .. " mode=" .. companion.mode() ..
          " npc=" .. selected.name .. " id=" .. tostring(selected.entityID.hash))
        actionId, actionCheck = pending, nil
        if selected.down and (row.detail == "follow" or row.detail == "draw" or row.detail == "fight" or row.detail == "truce" or row.detail == "drop" or row.detail == "attack_target") then
          actionReply = "Сейчас не могу подняться."
        elseif row.detail:match("^pickup:%d+$") then
          local mode = companion.mode(selected.entity)
          if (mode == "follow" or mode == "wait") and not selected.down then
            actionReply, actionCheck = interactions.act(row.detail, selected, pending)
          else actionReply = "Сейчас не могу подобрать предмет." end
        elseif row.detail == "exit_vehicle" then
          actionReply = companion.exitVehicle(selected.entity)
        elseif row.detail == "drive" or row.detail == "passenger" then
          actionReply = companion.drive(selected.entity, row.prompt, selected.aimedCar, row.detail == "passenger")
        elseif row.detail:match("^attack_target:%d+$") then
          local index=tonumber(row.detail:match("%d+$"))
          selected.attackId=(selected.attackOptions or {})[index]
          local target=selected.attackId and Game.FindEntityByID(selected.attackId)
          if target and target:IsAttached() and target:IsActive() then
            local silent,down=condition(target)
            if silent or down then selected.attackId=nil end
          else selected.attackId=nil end
          trace.write("turn.chosenTarget",pending.." #"..index.." id="..tostring(key(selected.attackId)))
          actionReply,actionCheck=companion.attack(selected)
        elseif row.detail == "attack_target" then
          actionReply, actionCheck = companion.attack(selected)
        elseif row.detail == "follow" or row.detail == "wait" or row.detail == "home" then
          local before = companion.mode(selected.entity)
          local recruitReply
          if row.detail=="follow" then
            local ok,result=pcall(proxy.recruit,selected,companion,pending)
            if ok then recruitReply=result else trace.write("follow.proxyError",tostring(result)) end
          end
          actionReply = recruitReply or companion.act(row.detail, selected.entityID, pending)
          local ok, err = pcall(saveCompanion, row.detail, selected.entity, before)
          if not ok then trace.write("companion.saveError", tostring(err)) end
        else
          local paid
          actionReply, actionCheck, paid = interactions.act(row.detail, selected, pending)
          if actionCheck and actionCheck.kind == "truce" then
            local ok, err = pcall(companion.onTruce, selected.entity)
            if not ok then trace.write("truce.companionError", tostring(err)) end
          end
          if paid then
            local rc = db:exec("INSERT OR IGNORE INTO payment_receipts VALUES(" .. pending .. "," ..
              quote(campaign) .. "," .. quote(combatKey(selected.entity)) .. "," .. paid .. ")")
            if rc ~= 0 then trace.write("money.receiptError", pending) end
          end
          if actionCheck and actionCheck.kind == "fight" and companion.mode(selected.entity) ~= "inactive" then
            local before = companion.mode(selected.entity)
            companion.release()
            local ok, err = pcall(saveCompanion, "home", selected.entity, before)
            if not ok then trace.write("companion.saveError", tostring(err)) end
          end
        end
        if actionCheck then actionCheck.turn = pending end
        trace.write("action.dispatch", "turn=" .. pending .. " action=" .. row.detail ..
          (actionCheck and " awaiting=" .. actionCheck.kind or " reply=" .. tostring(actionReply)))
      end
      if actionCheck then
        local confirmed
        actionReply, confirmed = interactions.confirm(actionCheck, selected.entity)
        if confirmed and actionCheck.kind == "fight" then rememberCombat(selected.entity, "fight") end
        if not actionReply then return end
        trace.write("action.result", "turn=" .. pending .. " action=" .. row.detail ..
          " observed=" .. tostring(confirmed == true) .. " reply=" .. actionReply)
        actionCheck = nil
      end
      db:exec("UPDATE turns SET status='action_ack',answer=" .. quote(actionReply) ..
        " WHERE id=" .. pending .. " AND status='action_request'")
    end
    if row.status ~= "speaking" and row.status ~= "action_ack" and row.answer ~= "" and answer ~= row.answer then
      trace.write("turn.reply", pending .. " " .. row.answer)
      answer = row.answer
      display(answer, selected.entity, selected.name)
      captionTTL, voiceTurn, visible = 0, nil, false
    end
    if row.status == "speaking" or row.status == "playing" then
      if eventTurn==pending then speechGate.hold(selected.entity) end
      local ok, pan, gain = pcall(position, selected.entity)
      if ok then
        db:exec(string.format("INSERT OR REPLACE INTO voice_position VALUES(%d,%.5f,%.5f)", pending, pan, gain))
      end
    end
    if row.status == "playing" then
      -- The stock HUD can hide its subtitle container between scene lines.
      if widget and hud then
        local ok = pcall(function()
          if not hud.m_disabledBySettings then
            hud:GetRootWidget():SetVisible(true)
            panel:SetVisible(true)
            widget:SetVisible(true)
          end
        end)
        if not ok then fallbackText = selected.name .. ": " .. answer end
      end
      status = "Говорит " .. selected.name
      if not playback then
        local levels, shapes = row.detail:match("^(%d+):([AMU%-]+)$")
        playback = {entity=selected.entity, actor=selected.name, actorKey=key(selected.entityID), time=0, levels=levels or row.detail, shapes=shapes or ""}
        trace.write("face.start", selected.name .. " frames=" .. #playback.levels ..
          " voiced=" .. select(2, playback.levels:gsub("[1-9]", "")))
      end
    elseif row.status == "recording" then
      status = voiceHeld and "Говорите. Отпустите клавишу, чтобы отправить (до 15 секунд)." or "Завершаю запись…"
    elseif row.status == "recognizing" or row.status == "mic_stop" then
      status = "Распознаю речь…"
    elseif row.status == "working" then
      status = "Жду ответ…"
    elseif row.status == "done" or row.status == "error" then
      if row.answer ~= "" then captionTTL = 3 end
      if row.status == "error" or (row.detail ~= "" and row.detail ~= "Демо · без озвучки") then visible = true end
      db:exec("DELETE FROM voice_position WHERE id=" .. pending)
      if playback then
        if row.status == "done" and playback.open and not playback.finished then
          playback.release = 0
        else
          pcall(jaw, playback.entity, 0)
          playback = nil
        end
      end
      speechGate.release()
      eventTurn=nil
      status, pending, stopRequested, voiceHeld = row.detail, nil, nil, false
      releaseInteractions()
    elseif row.status == "speaking" then
      status = "Озвучка…"
    end
  end
end)
registerForEvent("onDraw", function()
  if overlayOpen then
    ImGui.Begin("Настройки NightCityTalk")
    if proxy.readySystem() then
      local enabled=ImGui.Checkbox("Эксперимент: создать спутника при согласии",proxy.enabled)
      if enabled~=proxy.enabled then
        db:exec("INSERT OR REPLACE INTO crowd_settings VALUES(1," .. (enabled and 1 or 0) .. ")")
        proxy.enabled=enabled
      end
    else
      ImGui.TextWrapped("Копия прохожего недоступна: проверьте Codeware и RED4ext. Используется обычное сопровождение.")
    end
    if hud and (companion.target() or proxy.hasCompanion() or Game.GetQuestsSystem():GetFactStr(companionFact)~=0)
        and ImGui.Button("Принудительно отпустить спутника") then
      if pending or playback or locked then cancelTurn("") end
      Game.GetQuestsSystem():SetFactStr(companionFact,0)
      restoreAge,stableActor,lastRestore,restoredIdentity=nil,nil,nil,nil
      proxy.dismiss()
      companion.release()
      releaseCompanionLock()
      status,visible="Сопровождение завершено.",true
      trace.write("companion.forceDismiss","snapshot cleared")
    end
    if companion.target() then
      for _, seat in ipairs({{"Спереди справа","seat_front_right"},{"Сзади слева","seat_back_left"},{"Сзади справа","seat_back_right"}}) do
        if ImGui.Button(seat[1]) then playerRide(seat[2]) end
      end
    end
    ImGui.TextWrapped("Язык диалога / Dialogue language: "..speechLanguage)
    for _,lang in ipairs({{"ru-RU","Русский"},{"en-US","English"},{"de-DE","Deutsch"},
                          {"he-IL","עברית (he-IL)"},{"kk-KZ","Қазақша"},{"uz-UZ","O‘zbekcha"}}) do
      if ImGui.Button(lang[2]) and db:exec("INSERT OR REPLACE INTO speech_settings VALUES(1,"..quote(lang[1])..")")==0 then
        speechLanguage=lang[1]
      end
    end
    ImGui.TextWrapped("Текстовая модель: " .. (modelSetting ~= "" and modelSetting or "по умолчанию"))
    if ImGui.Button("Alice AI LLM Flash") then modelDraft = "aliceai-llm-flash" end
    if ImGui.Button("YandexGPT Lite") then modelDraft = "yandexgpt-lite/latest" end
    modelDraft = ImGui.InputText("Модель или URI из AI Studio", modelDraft, 256)
    if ImGui.Button("По умолчанию") then modelDraft = "" end
    if ImGui.Button("Сохранить модель") then
      local value = modelDraft:match("^%s*(.-)%s*$")
      if db:exec("INSERT OR REPLACE INTO llm_settings VALUES(1," .. quote(value) .. ")") == 0 then modelSetting = value end
    end
    ImGui.End()
  end
  if fallbackText then
    ImGui.SetNextWindowBgAlpha(0.65)
    ImGui.Begin("Субтитры NightCityTalk", ImGuiWindowFlags.AlwaysAutoResize + ImGuiWindowFlags.NoTitleBar + ImGuiWindowFlags.NoInputs)
    ImGui.TextWrapped(fallbackText)
    ImGui.End()
  end
  if not visible then return end
  ImGui.Begin("NightCityTalk")
  ImGui.TextWrapped(status)
  if hud and not pending then
    local labels={ready="Голосовой ввод готов",waiting="Ожидаю голосовой сервис…",no_input="Микрофон недоступен",demo="Демо: голосовой ввод выключен"}
    ImGui.TextWrapped(labels[world.micState or "waiting"] or labels.waiting)
  end
  if selected then
    ImGui.Text(selected.name)
    if not pending then
      campaign = ImGui.InputText("Прохождение", campaign, 48)
      draft = ImGui.InputText("Реплика Ви", draft, 1600)
      if ImGui.Button("Отправить") and draft:match("%S") and campaign:match("%S") then
        local aim, _, aimedDrop = aimedId()
        local item, reason, method = address(draft, aim)
        if not item then status = reason; releaseInteractions(); ImGui.End(); return end
        item.aimedCar = companion.aimVehicle()
        selected = item
        trace.write("text.addressee", item.name .. " via=" .. method)
        if not acquireInteractions() then selected = nil; ImGui.End(); return end
        local values = quote(campaign) .. "," .. quote(selected.id) .. "," .. quote(draft)
        local gender, activity = snapshot(item, aim, aimedDrop)
        if db:exec("INSERT INTO turns(campaign,npc,prompt,detail,npc_gender,npc_activity,trace_run) VALUES(" .. values .. "," .. quote(companion.reportedMode(selected.entity)) .. "," .. gender .. "," .. activity .. "," .. quote(traceRun) .. ")") == 0 then
          speechGate.hold(item.entity)
          remember(item, aim)
          pending = db:last_insert_rowid()
          trace.write("turn.text", pending .. " " .. draft)
          db:exec("INSERT OR REPLACE INTO preferences VALUES(1," .. quote(campaign) .. ")")
          answer, draft, status = "", "", "Жду ответ. Локальный сервис должен быть запущен."
        else releaseInteractions(); status = "База занята. Отправьте ещё раз." end
      end
    end
    if pending and ImGui.Button("Отменить ожидающий запрос") then
      cancelTurn("Запрос отменён.")
    end
  end
  if not pending and ImGui.Button("Добавить NPC под прицелом 5 €$") then giveTestMoney() end
  if ImGui.Button("Закрыть") then
    if not pending then releaseInteractions() end
    visible = false
  end
  ImGui.End()
end)
