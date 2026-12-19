-- Optional Codeware stand-in. Never delete or disable an ambient actor.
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
  local p=player:GetWorldPosition()
  local f=player:GetWorldForward()
  spec.recordID,spec.appearanceName=c.record,c.appearance
  spec.position=Vector4.new(p.x-1.6*f.x,p.y-1.6*f.y,p.z,1)
  spec.orientation=player:GetWorldOrientation()
  spec.alwaysSpawned,spec.spawnInView,spec.active=true,true,true
  spec.persistSpawn,spec.persistState=false,false
  local id=sys:CreateEntity(spec)
  if not id or not EntityID.IsDefined(id) then return "Движок отклонил создание спутника." end
  c.proxy=id
  candidate=c
  trace.write("follow.proxyRequested",tostring(c.source.hash).." -> "..tostring(id.hash).." on consent")
  return "Подожди секунду, я подойду."
end

function M.sourceOfActiveCopy(id)
  return candidate and candidate.bound and candidate.source.hash==id.hash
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

function M.tick(dt,companion)
  local c=candidate
  if not c then return end
  c.age=c.age+dt
  c.poll=(c.poll or 0)+dt
  if c.poll<0.25 then return end
  c.poll=0
  local target=companion.target()
  local ours=target and target:GetEntityID().hash==c.proxy.hash
  if c.retire or not M.enabled or (target and not ours) or (c.bound and not ours) then
    if ours then companion.release() end
    remove(c)
    return
  end
  if c.bound then return end
  local sys=M.readySystem()
  if not sys then return end
  local npc=sys:GetEntity(c.proxy)
  if npc and npc:IsAttached() and npc:IsActive() then
    companion.act("follow",c.proxy,c.turn,true)
    c.bound=companion.intent(npc)=="follow"
    trace.write("follow.proxyBound",tostring(c.bound))
    if c.bound then return npc end
    c.retire=true
  elseif c.age>12 then
    trace.write("follow.proxyTimeout",tostring(c.proxy.hash))
    c.retire=true
  end
end

function M.shutdown()
  if candidate then remove(candidate) end
end
return M
