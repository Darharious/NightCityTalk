-- Swap a free crowd actor only after its managed replacement accepts the role.
local trace=require("trace")
local M={enabled=true}
local candidate

-- CET can throw on lookup of a missing Game member, even before a call.
function M.readySystem()
  local ok, sys=pcall(function()
    local system=Game.GetDynamicEntitySystem()
    if system and system:IsReady() then return system end
  end)
  if ok then return sys end
end

function M.reset()
  candidate=nil
end

function M.identity(npc)
  local c=candidate
  if c and c.proxy and npc:GetEntityID().hash==c.proxy.hash then return c end
end

-- Start the request on the consent turn, before assigning any AI role to the source.
function M.recruit(item,companion,turn)
  if not M.enabled then trace.write("follow.proxySkipped","disabled"); return end
  if companion.target() then trace.write("follow.proxySkipped","companion already active"); return end
  if candidate then return "Подожди, смена спутника ещё не завершена." end
  local npc=item.entity
  if not item.id:match("^npc:") then return end
  local crowd = npc:IsCrowd()
  if not crowd then
    local ok, fromRecord = pcall(function() return npc:GetRecord():IsCrowd() end)
    crowd = ok and fromRecord
  end
  if not crowd or npc:IsVendor() or npc.m_markAsQuest then
    trace.write("follow.proxySkipped","not eligible crowd actor"); return
  end
  if npc:IsCharacterPolice() or npc:IsAggressive() then
    trace.write("follow.proxySkipped","combat actor uses original entity")
    return
  end
  local sys=M.readySystem()
  if not sys then trace.write("follow.proxySkipped","Codeware unavailable"); return end
  local player=Game.GetPlayer()
  if not npc:IsAttached() or not npc:IsActive() or npc:IsDead() or player:IsInCombat()
      or player:GetMountedVehicle() or require("interactions").questReason(npc) then trace.write("follow.proxySkipped","actor or player busy"); return end
  local scene=Game.GetSceneSystem():GetScriptInterface()
  local playerScene=scene:IsEntityInScene(player:GetEntityID())
  local playerDialogue=scene:IsEntityInDialogue(player:GetEntityID())
  local npcDialogue=scene:IsEntityInDialogue(npc:GetEntityID())
  local tier
  if playerScene then
    local ok, value=pcall(function() return PlayerPuppet.GetSceneTier(player) end)
    if ok then tier=value end
  end
  trace.write("follow.sceneCheck",string.format("turn=%s playerScene=%s tier=%s playerDialogue=%s npcDialogue=%s",
    tostring(turn),tostring(playerScene),tostring(tier),tostring(playerDialogue),tostring(npcDialogue)))
  if playerDialogue or npcDialogue or (playerScene and tier~=1) then
    trace.write("follow.proxySkipped","native scene or dialogue active")
    return "Дождись окончания игровой сцены и позови меня ещё раз.", "sceneBusy"
  end
  local c={source=npc:GetEntityID(), record=npc:GetRecordID(), appearance=npc:GetCurrentAppearanceName(),
    name=item.name, profile=item.id, age=0, turn=turn}
  local spec=NewObject("DynamicEntitySpec")
  c.sourceHash=tostring(c.source.hash)
  spec.tags={CName.new('NightCityTalk_'..c.sourceHash)}
  spec.recordID,spec.appearanceName=c.record,c.appearance
  spec.position=npc:GetWorldPosition()
  spec.orientation=npc:GetWorldOrientation()
  spec.alwaysSpawned,spec.spawnInView,spec.active=true,true,true
  spec.persistSpawn,spec.persistState=true,true
  local id=sys:CreateEntity(spec)
  if not id or not EntityID.IsDefined(id) then return "Движок отклонил создание спутника." end
  c.proxy=id
  candidate=c
  trace.write("follow.proxyRequested",tostring(c.source.hash).." -> "..tostring(id.hash).." on consent")
  return "Подожди секунду, я подойду."
end

function M.sourceOfActiveCopy(id)
  return candidate and candidate.bound and candidate.sourceHash==tostring(id.hash)
end

local function remove(c)
  if c.proxy then
    local sys=M.readySystem()
    if not sys then return false end
    if sys:IsManaged(c.proxy) and not sys:DeleteEntity(c.proxy) then return false end
    trace.write("follow.proxyRemoved",tostring(c.proxy.hash))
  end
  M.reset()
  return true
end

local bodyTag="NightCityTalk_RetiredBody"
local cleanupAge=0

function M.leaveBody(npc)
  local c=M.identity(npc)
  if not c then return end
  M.reset()
  local sys=M.readySystem()
  if sys then
    sys:AssignTag(c.proxy,CName.new(bodyTag))
    sys:UnassignTag(c.proxy,CName.new("NightCityTalk_"..c.sourceHash))
  end
  trace.write("follow.bodyReleased",tostring(c.proxy.hash))
end

local function cleanupBodies()
  local sys=M.readySystem()
  local player=Game.GetPlayer()
  if not sys or not player or not sys:IsRestored() then return end
  local pos=player:GetWorldPosition()
  for _,body in ipairs(sys:GetTagged(CName.new(bodyTag))) do
    local p=body:GetWorldPosition()
    if (p.x-pos.x)^2+(p.y-pos.y)^2+(p.z-pos.z)^2>120^2 then
      local id=body:GetEntityID()
      local removed=sys:DeleteEntity(id)
      trace.write("follow.bodyCleanup",tostring(id.hash).." beyond=120m removed="..tostring(removed))
    end
  end
end

function M.restore(row,source,condition)
  if candidate then return true end
  local sys=M.readySystem()
  if not sys or not sys:IsRestored() then return false end
  local id=sys:GetTaggedID(CName.new("NightCityTalk_"..row.hash))
  if not id or not EntityID.IsDefined(id) then
    if not row.template or not M.enabled then return false end
    local t=row.template
    local spec=NewObject("DynamicEntitySpec")
    spec.recordID=TweakDBID.new(t.hash,t.length)
    spec.appearanceName=CName.new(t.appearance)
    local player=Game.GetPlayer()
    local car=player:GetMountedVehicle()
    if car and math.abs(car:GetCurrentSpeed())>1 then return false end
    local anchor=car or player
    local pos,fwd=anchor:GetWorldPosition(),anchor:GetWorldForward()
    local offset=car and 5 or 1.6
    spec.position=Vector4.new(pos.x-offset*fwd.x,pos.y-offset*fwd.y,pos.z,1)
    spec.orientation=player:GetWorldOrientation()
    spec.tags={CName.new("NightCityTalk_"..row.hash)}
    spec.alwaysSpawned,spec.spawnInView,spec.active=true,true,true
    spec.persistSpawn,spec.persistState=true,true
    id=sys:CreateEntity(spec)
    if not id or not EntityID.IsDefined(id) then return false end
    trace.write("follow.proxyRecreated",row.hash.." -> "..tostring(id.hash))
  else
    local npc=sys:GetEntity(id)
    if not npc or not npc:IsAttached() then return false end
    if condition then
      local reason,down=condition(npc)
      if reason or down then return false,reason or down end
    end
    if not npc:IsActive() then return false end
    trace.write("follow.proxyRestored",row.hash.." -> "..tostring(id.hash))
  end
  local prefix="npc:"..row.hash..":"
  candidate={source=source,sourceHash=row.hash,proxy=id,profile=row.profile,
    name=row.profile:sub(#prefix+1),age=0,mode=row.mode}
  return true
end

function M.tick(dt,companion,onSwap)
  cleanupAge=cleanupAge+dt
  if cleanupAge>=10 then cleanupAge=0; cleanupBodies() end
  local c=candidate
  if not c then return end
  c.age=c.age+dt
  c.poll=(c.poll or 0)+dt
  if c.mode and not c.bound and c.retryAt and c.age<c.retryAt then return end
  if c.bound and c.poll<0.25 then return end
  c.poll=0
  local target=companion.target()
  local ours=target and target:GetEntityID().hash==c.proxy.hash
  if c.bound and not target and not c.retire and M.enabled then
    local sys=M.readySystem()
    local npc=sys and sys:GetEntity(c.proxy)
    if not npc or not npc:IsAttached() then M.reset(); return end
  end
  if c.retire or not M.enabled or (target and not ours) or (c.bound and not ours) then
    if ours then companion.release() end
    remove(c)
    return
  end
  if c.bound then
    if c.checkRemoval then
      local original=Game.FindEntityByID(c.source)
      if not original or not original:IsAttached() then
        trace.write("follow.sourceDetached",c.sourceHash)
        c.checkRemoval=nil
      elseif c.age-c.checkRemoval>2 then
        trace.write("follow.sourceStillAttached",c.sourceHash)
        c.checkRemoval=nil
      end
    end
    return
  end
  local sys=M.readySystem()
  if not sys then return end
  local npc=sys:GetEntity(c.proxy)
  if npc and npc:IsAttached() and npc:IsActive() then
    local source=c.source and Game.FindEntityByID(c.source)
    if source and source:GetRecordID()~=npc:GetRecordID() then source=nil end
    local mode=c.mode or "follow"
    if source and (source:IsVendor() or source.m_markAsQuest or require("interactions").questReason(source)
        or Game.GetSceneSystem():GetScriptInterface():IsEntityInDialogue(c.source)) then
      c.retire=true
      return
    end
    companion.act(mode,c.proxy,c.turn,true)
    c.bound=companion.intent(npc)==mode
    if c.bound and source then
      if onSwap then onSwap(source,npc) end
      local ok,err=pcall(function() source:GetEntity():Destroy() end)
      trace.write("follow.sourceRemoval",tostring(c.source.hash).." requested="..tostring(ok))
      if ok then c.checkRemoval=c.age end
      if not ok then
        trace.write("follow.proxyError",tostring(err))
        if onSwap then onSwap(npc,source) end
        companion.release()
        remove(c)
        return
      end
    end
    trace.write("follow.proxyBound",tostring(c.bound))
    if c.bound then return npc end
    if c.mode then c.retryAt=c.age+3 else c.retire=true end
  elseif c.mode then
    c.retryAt=c.age+2
  elseif c.age>12 then
    trace.write("follow.proxyTimeout",tostring(c.proxy.hash))
    c.retire=true
  end
end

function M.hasCompanion()
  return candidate~=nil and not candidate.retire
end

function M.dismiss()
  if candidate then
    candidate.retire=true
    candidate.retryAt=nil
  end
end

function M.shutdown()
  if candidate and not candidate.bound then remove(candidate) else M.reset() end
end
return M
