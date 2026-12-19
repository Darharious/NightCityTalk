-- Optional Codeware stand-in. Never delete or disable an ambient actor.
local trace=require("trace")
local M={enabled=false}
local candidate

function M.reset()
  candidate=nil
end

function M.identity(npc)
  local c=candidate
  if c and c.proxy and npc:GetEntityID().hash==c.proxy.hash then return c end
end

function M.arm(item)
  if not M.enabled or candidate then return end
  local npc=item.entity
  if not item.id:match("^npc:") or not npc:IsCrowd() or npc:IsVendor() or npc.m_markAsQuest then return end
  local sys=Game.GetDynamicEntitySystem()
  if not sys or not sys:IsReady() then return end
  candidate={source=npc:GetEntityID(), record=npc:GetRecordID(), appearance=npc:GetCurrentAppearanceName(),
    name=item.name, profile=item.id, age=0}
  trace.write("follow.proxyArmed",tostring(candidate.source.hash))
end

function M.detached(id,eligible)
  if candidate and candidate.source.hash==id.hash and not candidate.proxy then
    if eligible and candidate.healthy then candidate.missing=true else M.reset() end
  end
end

local function remove(c)
  if c.proxy then
    local sys=Game.GetDynamicEntitySystem()
    if not sys or not sys:IsReady() then return false end
    if sys:IsManaged(c.proxy) and not sys:DeleteEntity(c.proxy) then return false end
    trace.write("follow.proxyRemoved",tostring(c.proxy.hash))
  end
  M.reset()
  return true
end

function M.tick(dt,companion,turnBusy)
  local c=candidate
  if not c then return end
  c.age=c.age+dt
  if c.age<0.5 then return end
  local step=c.age
  c.age=0
  local target=companion.target()
  if not c.missing then
    if not target or target:GetEntityID().hash~=c.source.hash or not M.enabled then M.reset(); return end
    c.healthy=target:IsActive() and not target:IsDead() and not target.m_markAsQuest
      and not Game.GetPlayer():IsInCombat() and companion.canReplaceOnDetach()
    return
  end
  local original=Game.FindEntityByID(c.source)
  local returned=original and original:IsAttached()
  local ours=target and c.proxy and target:GetEntityID().hash==c.proxy.hash
  if returned or not M.enabled or c.retire or (target and not ours) or (c.bound and not ours) then
    if turnBusy then return end
    if ours then companion.release() end
    -- Request ordinary snapshot restoration only when the original has returned.
    if remove(c) then return returned and not companion.target() end
    return
  end
  if c.bound or turnBusy then return end
  local player=Game.GetPlayer()
  if not player or player:IsInCombat() or player:GetMountedVehicle() then return end
  if Game.GetSceneSystem():GetScriptInterface():IsEntityInScene(player:GetEntityID()) then return end
  c.delay=(c.delay or 0)+step
  if c.delay<2 then return end
  local sys=Game.GetDynamicEntitySystem()
  if not sys or not sys:IsReady() then return end
  if not c.proxy then
    local spec=NewObject("DynamicEntitySpec")
    local p=player:GetWorldPosition()
    local f=player:GetWorldForward()
    spec.recordID,spec.appearanceName=c.record,c.appearance
    spec.position=Vector4.new(p.x-1.6*f.x,p.y-1.6*f.y,p.z,1)
    spec.orientation=player:GetWorldOrientation()
    spec.alwaysSpawned,spec.spawnInView,spec.active=true,true,true
    spec.persistSpawn,spec.persistState=false,false
    local id=sys:CreateEntity(spec)
    if not id or not EntityID.IsDefined(id) then M.reset(); return end
    c.proxy,c.delay=id,0
    trace.write("follow.proxyRequested",tostring(c.source.hash).." -> "..tostring(id.hash))
    return
  end
  local npc=sys:GetEntity(c.proxy)
  if npc and npc:IsAttached() and npc:IsActive() then
    companion.act("follow",c.proxy,nil,true)
    c.bound=companion.target() and companion.target():GetEntityID().hash==c.proxy.hash
    trace.write("follow.proxyBound",tostring(c.bound or false))
    c.retire=not c.bound
  elseif c.delay>12 then c.retire=true end
end

function M.shutdown()
  if candidate then remove(candidate) end
end
return M
