local M = {}
local interactions = require("interactions")
local trace = require("trace")
local rides = require("rides")
local session
local tracked
local detachNotice
local lastFailedWorkspot, retryDelay
local function endDetached(s)
  -- Streaming invalidates native components. Forget the session without calling them.
  session = nil
  trace.write("follow.detachedEnd", tostring(s.entityID.hash) .. " turn=" .. tostring(s.turn)
    .. " cause=unknown lastRequest=" .. tostring(s.despawnEvent or "none")
    .. " requestAge=" .. tostring(s.despawnAge) .. " lastSnapshot=" .. tostring(s.detachSnapshot))
  detachNotice = "Спутник временно вне активной зоны. Жду его возвращения."
end
function M.engineEvent(npc, name)
  if not tracked then return end
  local ok, id = pcall(function() return npc:GetEntityID().hash end)
  if ok and id == tracked then
    trace.write("engine." .. name, "id=" .. tostring(id) .. " mode=" .. M.mode())
    if name == "OnDetach" and session then endDetached(session) end
  end
end
local function logChair(npc, phase)
  local ok, hand = pcall(function()
    local item = Game.GetTransactionSystem():GetItemInSlot(npc, TweakDBID.new("AttachmentSlots.WeaponRight"))
    if not item then return "empty" end
    return TweakDBID.ToStringDEBUG(ItemID.GetTDBID(item:GetItemID()))
  end)
  print("[NightCityTalk] chair " .. phase .. " WeaponRight=" .. (ok and tostring(hand) or "unknown"))
  trace.write("chair." .. phase, "WeaponRight=" .. (ok and tostring(hand) or "unknown"))
end
local function distance(a, b)
  return math.sqrt((a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2)
end
local function clearDefenseTarget(s)
  if not s.defense or not s.defense.assigned then return end
  local ok, err = pcall(function()
    local ready, context = s.ai:GetScriptContext()
    if not ready then return end
    local current = ScriptExecutionContext.GetArgumentObject(context, "CommandCombatTarget")
    if current and current:GetEntityID().hash == s.defense.target then
      ScriptExecutionContext.SetArgumentObject(context, "CommandCombatTarget", nil)
    end
  end)
  if not ok then trace.write("defense.clearError", tostring(err)) end
end
local function finishDefense(s)
  local d = s.defense
  clearDefenseTarget(s)
  if d.addedThreat then
    local ok, err = pcall(function()
      local target = Game.FindEntityByID(d.entityID)
      if target and TargetTrackingExtension.IsThreatInThreatList(s.npc, target, false, true) then
        local tracker = s.npc:GetTargetTrackerComponent()
        tracker:RemoveThreat(tracker:MapThreat(target))
      end
    end)
    if not ok then trace.write("defense.releaseThreatError", tostring(err)) end
  end
  if interactions.inCombat(s.npc) and not Game.GetPlayer():IsInCombat() then
    local ok, err = pcall(function()
      local threats = s.npc:GetTargetTrackerComponent():GetHostileThreats(false)
      if threats and #threats == 0 then NPCPuppet.ChangeHighLevelState(s.npc, gamedataNPCHighLevelState.Relaxed) end
    end)
    if not ok then trace.write("defense.relaxError", tostring(err)) end
  end
  s.defense = nil
  s.holsterAge, s.holsterRequested, s.holsterFallback = 0, nil, nil
end
local function stop(s)
  s.resumeAge = nil
  s.streetOrigin, s.streetAge = nil, 0
  if s.policy then
    s.movement:PopPolicies(s.policy)
    s.policy, s.movement = nil, nil
  end
  if not s.cmd then return end
  local state = s.ai:GetCommandState(s.cmd)
  if state == AICommandState.Executing then
    assert(s.ai:StopExecutingCommand(s.cmd, false), "stop rejected")
  elseif state == AICommandState.Enqueued then
    assert(s.ai:CancelCommand(s.cmd), "cancel rejected")
  end
  s.cmd = nil
end
-- Faction AI can reacquire V as an enemy when a persistent puppet is loaded.
local function syncAllegiance(s,player,phase)
  local agent,other=s.npc:GetAttitudeAgent(),player:GetAttitudeAgent()
  if not agent or not other then return end
  local previous=agent:GetAttitudeTowards(other)
  if previous~=EAIAttitude.AIA_Friendly then
    agent:SetAttitudeTowards(other,EAIAttitude.AIA_Friendly)
    s.previousAttitude=s.previousAttitude or previous
    trace.write("follow.playerAttitude",tostring(s.entityID.hash).." "..phase.." from="..tostring(previous)
      .." to="..tostring(agent:GetAttitudeTowards(other)))
  end
  if TargetTrackingExtension.IsThreatInThreatList(s.npc,player,false,true) then
    local tracker=s.npc:GetTargetTrackerComponent()
    tracker:RemoveThreat(tracker:MapThreat(player))
    local senses=s.npc:GetSensesComponent()
    if senses then senses:ResetDetection(player:GetEntityID()) end
    trace.write("follow.playerThreatCleared",tostring(s.entityID.hash).." "..phase)
  end
  if phase=="restore" or phase=="restorePending" then
    local ready,context=s.ai:GetScriptContext()
    if ready then
      for _,key in ipairs({"CommandCombatTarget","CombatTarget"}) do
        local target=ScriptExecutionContext.GetArgumentObject(context,key)
        if target and target:GetEntityID().hash==player:GetEntityID().hash then
          ScriptExecutionContext.SetArgumentObject(context,key,nil)
          trace.write("follow.playerTargetCleared",key)
        end
      end
    end
  end
end

local function guardAllegiance(s,player,phase)
  local ok,err=pcall(syncAllegiance,s,player,phase)
  if not ok and tostring(err)~=s.allegianceError then
    s.allegianceError=tostring(err)
    trace.write("follow.allegianceError",s.allegianceError)
  end
end

local function restoreAttitude(s)
  if not s or not s.previousAttitude then return end
  local ok,err=pcall(function()
    local agent,other=s.npc:GetAttitudeAgent(),Game.GetPlayer():GetAttitudeAgent()
    if agent:GetAttitudeTowards(other)==EAIAttitude.AIA_Friendly then
      agent:SetAttitudeTowards(other,s.previousAttitude)
    end
  end)
  if not ok then trace.write("follow.attitudeRestoreError",tostring(err)) end
end
local function setFollower(s)
  if s.role then return end
  local ok, err = pcall(function()
    if s.ai:IsPlayerCompanion() then return end
    local previous = s.ai:GetAIRole()
    local role = NewObject("AIFollowerRole")
    role:SetFollowTarget(Game.GetPlayer())
    s.previousRole, s.role = previous, role
    AIHumanComponent.SetCurrentRole(s.npc, role)
    trace.write("follow.role", "assigned=" .. tostring(s.ai:IsPlayerCompanion()))
  end)
  if not ok then trace.write("follow.roleError", tostring(err)) end
end
local function restoreRole(s)
  if not s.role then return end
  local ok, err = pcall(function()
    if s.ai:GetAIRole() == s.role then
      AIHumanComponent.SetCurrentRole(s.npc, s.previousRole or NewObject("AINoRole"))
    end
  end)
  if not ok then trace.write("follow.restoreError", tostring(err)) end
  s.role, s.previousRole = nil, nil
end
function M.release()
  local s = session
  if not s then return end
  trace.write("mod.release", "mode=" .. tostring(s.mode) .. " id=" .. tostring(s.entityID.hash))
  rides.cancel(s)
  clearDefenseTarget(s)
  session = nil
  local ok, err = pcall(stop, s)
  if not ok then print("[NightCityTalk] companion stop: " .. tostring(err)) end
  restoreRole(s)
  restoreAttitude(s)
end
function M.target()
  return session and session.npc
end
function M.forgetWorld()
  session, tracked, detachNotice, lastFailedWorkspot, retryDelay = nil, nil, nil, nil, nil
end
function M.intent(npc)
  if M.mode(npc) == "inactive" then return end
  if session.resumeAge then return "follow" end
  return session.afterRise and session.mode == "rising" and session.afterRise or session.mode
end
function M.inDialogue()
  return session and session.dialogue
end
function M.mode(npc)
  if npc and session and npc:GetEntityID().hash ~= session.entityID.hash then return "inactive" end
  return session and session.mode or "inactive"
end
function M.pathEvent()
  return session and session.pathEvent
end
function M.pathEventSubmitted(event)
  if session and session.pathEvent==event then session.pathEvent=nil end
end
function M.rideState(npc)
  local s=session
  if s and s.ride and s.ride.seated and s.entityID.hash==npc:GetEntityID().hash then
    if not s.ride.asDriver then return "едешь на пассажирском месте" end
    return s.ride.escape and "ведёшь машину, пытаешься оторваться от преследования" or
      (s.ride.destination and "ведёшь машину к метке собеседника; название места неизвестно" or "за рулём, ждёшь маршрут")
  end
end
function M.reportedMode(npc)
  local mode = M.mode(npc)
  if mode == "follow" and session.pendingFollow then return "follow_pending" end
  return mode
end
local function requestExit(ws, s, npc, preferSlow)
  if s.fastNode and not preferSlow then
    local ok, err = pcall(function()
      ws:SendFastExitSignal(npc, Vector3.new(0, 1, 0), true, true, false, true)
    end)
    trace.write("mod.fastExit", ok and "animated, blend to walk" or tostring(err))
    if ok then return end
  end
  local ok, err = pcall(function() ws:SendSlowExitSignal(npc, "", true) end)
  trace.write("mod.slowExit", ok and "interrupt current animation" or tostring(err))
end
local function distressed(npc)
  local ok, reaction = pcall(function() return tostring(npc:GetStimReactionComponent():GetReactionBehaviorName()) end)
  if not ok then return end
  return reaction:match("%f[%a]Flee%f[%A]") or reaction:match("%f[%a]Panic%f[%A]") or reaction:match("%f[%a]Surrender%f[%A]")
end
local function protectedFromFear(component)
  local s = session
  if not s or s.dialogue or (s.mode ~= "follow" and s.mode ~= "wait" and s.mode ~= "rising") then return false end
  local ok, protected = pcall(function()
    local owner = component:GetOwner()
    return owner and owner:GetEntityID().hash == s.entityID.hash and not interactions.questReason(owner)
      and not Game.GetSceneSystem():GetScriptInterface():IsEntityInDialogue(s.entityID)
  end)
  return ok and protected
end

function M.installFearHooks()
  rides.installDoorChoice(function() return session end)
  local function guarded(id)
    return session and id and id.hash == session.entityID.hash
  end
  local function watch(class, method, actor)
    local installed, err = pcall(Observe,class,method,function(owner,id)
      if not session then return end
      if actor then id=owner:GetEntityID() end
      if not guarded(id) then return end
      session.despawnEvent, session.despawnAge = method, 0
      trace.write("engine."..method,"id="..tostring(id.hash).." mode="..tostring(session.mode))
    end)
    if not installed then trace.write("engine.observeError",method.." "..tostring(err)) end
  end
  watch("NPCPuppet","OnSmartDespawnRequest",true)
  watch("NPCPuppet","OnCancelSmartDespawnRequest",true)
  watch("PreventionSpawnSystem","RequestDespawn",false)
  local installed, why = pcall(Override,"ReactionSystem","TryAndJoinTraffic",function(system,npc,pos,run,original)
    local s=session
    if s and s.streetFollower and s.mode=="follow" and not s.defense and not s.dialogue
        and not run and npc and guarded(npc:GetEntityID()) and not interactions.inCombat(npc)
        and not interactions.questReason(npc) then
      if not s.trafficBlocked then trace.write("follow.trafficBlocked",tostring(s.entityID.hash)); s.trafficBlocked=true end
      return false
    end
    return original(npc,pos,run)
  end)
  if not installed then trace.write("follow.trafficHookError",tostring(why)) end
  installed, why = pcall(Override,"PatrolCommandHandler","Update",function(task,context,original)
    local s=session
    if s and s.mode=="follow" and not s.defense and not s.dialogue then
      local npc=ScriptExecutionContext.GetOwner(context)
      if npc and guarded(npc:GetEntityID()) and not interactions.inCombat(npc) and not interactions.questReason(npc) then
        if not s.patrolBlocked then trace.write("follow.patrolBlocked",tostring(s.entityID.hash)); s.patrolBlocked=true end
        return AIbehaviorUpdateOutcome.FAILURE
      end
    end
    return original(context)
  end)
  if not installed then trace.write("follow.patrolHookError",tostring(why)) end
  installed,why=pcall(Override,"PassivePatrolConditions","CalculateValue",function(task,context,original)
    local s=session
    if s and s.streetFollower and s.mode=="follow" and not s.defense and not s.dialogue then
      local npc=ScriptExecutionContext.GetOwner(context)
      if npc and guarded(npc:GetEntityID()) and not interactions.inCombat(npc) and not interactions.questReason(npc) then
        return ToVariant(false)
      end
    end
    return original(context)
  end)
  if not installed then trace.write("follow.patrolHookError",tostring(why)) end
  local ok, err = pcall(Override,"ReactionSystem","MarkDespawnCandidate",function(system,id,original)
    if guarded(id) then
      if not session.blockedDespawn then
        session.blockedDespawn=true
        trace.write("follow.despawnBlocked",tostring(id.hash))
      end
      return
    end
    return original(id)
  end)
  if not ok then trace.write("follow.despawnHookError",tostring(err)) end
  ok, err = pcall(Override,"PreventionSystem","TrySetNPCMarkedForDespawnAI",function(system,id,mark,original)
    if mark and guarded(id) then
      if not session.blockedPoliceMark then
        trace.write("follow.despawnBlocked","PreventionSystem mark id="..tostring(id.hash))
        session.blockedPoliceMark=true
      end
      return false
    end
    return original(id,mark)
  end)
  if not ok then trace.write("follow.despawnHookError",tostring(err)) end
  local function install(method, hook)
    local ok, err = pcall(Override, "ReactionManagerComponent", method, hook)
    if not ok then trace.write("companion.fearHookError", method .. " " .. tostring(err)) end
  end
  install("OnCrowdReaction", function(component, event, original)
    if protectedFromFear(component) then
      trace.write("companion.fearBlocked", "crowd " .. tostring(session.entityID.hash))
      return false
    end
    return original( event)
  end)
  install("TriggerBehaviorReaction", function(component, reaction, task, data, original)
    if session and reaction then
      local behavior = tostring(reaction.reactionBehavior)
      if (behavior:match("%f[%a]Flee%f[%A]") or behavior:match("%f[%a]Panic%f[%A]")) and protectedFromFear(component) then
        trace.write("companion.fearBlocked", behavior .. " " .. tostring(session.entityID.hash))
        return
      end
    end
    return original( reaction, task, data)
  end)
end

local function startNavigation(s, player, allowStreetRecovery)
  if s.riseTime and not s.ai:IsPlayerCompanion() and (not allowStreetRecovery or Game.GetWorkspotSystem():IsActorInWorkspot(s.npc)) then
    trace.write("follow.workspotNavigationSkipped", tostring(s.entityID.hash))
    return false
  end
  if s.streetFollower and not allowStreetRecovery then
    trace.write("follow.streetNavigationSkipped", tostring(s.entityID.hash) .. " turn=" .. tostring(s.turn))
    return false
  end
  local ok, started = pcall(function()
    local movement = s.npc:GetMovePolicesComponent()
    if not movement then return false end
    local policy = NewObject("movePolicies")
    if not policy then return false end
    policy:SetDestinationObject(player)
    policy:SetDistancePolicy(2, 0.8)
    policy:SetMovementType(moveMovementType.Walk)
    policy:SetDynamicTargetUpdateTimer(0.5, 0.5)
    policy:SetCollisionAvoidancePolicy(true, true)
    movement:AddPolicies(policy)
    s.movement, s.policy = movement, policy
    s.last, s.still, s.elapsed = s.npc:GetWorldPosition(), 0, 0
    s.progressOrigin, s.progressAge = s.last, 0
    s.mode, s.pendingFollow = "follow", true
    return true
  end)
  trace.write(ok and started and "follow.policyStart" or "follow.policyUnavailable", tostring(s.entityID.hash))
  return ok and started
end
local function perform(action, npc, finishingRise, turn, restoring)
  local s = session
  local proxy=restoring and require("crowd_proxy").identity(npc)
  if not s and proxy and proxy.mode then
    local early={npc=npc,ai=npc:GetAIControllerComponent(),entityID=npc:GetEntityID(),previousAttitude=proxy.previousAttitude}
    guardAllegiance(early,Game.GetPlayer(),"restorePending")
    proxy.previousAttitude=early.previousAttitude
  end
  local busy = interactions.questReason(npc,nil,s and s.entityID.hash==npc:GetEntityID().hash)
  if busy then return busy end
  if s and s.entityID.hash ~= npc:GetEntityID().hash then
    return "Сначала отпусти текущего спутника."
  end
  local reaction = distressed(npc)
  if action ~= "home" and reaction and (not s or reaction == "Surrender") then
    if s then M.release() end
    return "Погоди, Ви! Сейчас не могу."
  end
  if not s then
    if action ~= "follow" and not (restoring and action == "wait") then return "Я пока на своём месте, Ви." end
    if action == "follow" and retryDelay and lastFailedWorkspot == npc:GetEntityID().hash then
      trace.write("follow.retryDeferred", tostring(lastFailedWorkspot))
      return "Пока не могу отойти. Дай мне несколько секунд."
    end
    trace.write("follow.prepare", tostring(npc:GetEntityID().hash))
    -- The game's interaction manager already owns the companion lock.
    -- A streamed pawn's individual interaction component can be replaced.
    local ai = npc:GetAIControllerComponent()
    trace.write("follow.controllerRead", tostring(ai ~= nil))
    s = {npc=npc, ai=ai, home=npc:GetWorldPosition(), entityID=npc:GetEntityID()}
    if proxy then s.previousAttitude=proxy.previousAttitude end
    assert(s.ai, "AI controller missing")
    session = s
    tracked = s.entityID.hash
    trace.write("follow.sessionReady", tostring(s.entityID.hash))
    guardAllegiance(s,Game.GetPlayer(),restoring and "restore" or "join")
    if restoring and action=="follow" then
      local ok,seated=pcall(rides.restoreSeat,s,Game.GetPlayer())
      if ok and seated then s.mode,s.elapsed="follow",0; return "Я с тобой." end
      local read,inVehicle=pcall(function()
        return npc:GetStanceStateFromBlackboard()==gamedataNPCStanceState.Vehicle
      end)
      if read and inVehicle then
        s.mode,s.elapsed,s.awaitSeat="follow",0,true
        trace.write("ride.restorePending",tostring(s.entityID.hash))
        return "Я с тобой."
      end
    end
  end
  if action == "follow" and s.mode == "wait" and s.cmd and not s.defense then
    s.turn = turn or s.turn
    if not s.resumeAge then
      trace.write("follow.waitFinish", tostring(s.entityID.hash))
      local state = s.ai:GetCommandState(s.cmd)
      if state == AICommandState.Executing then
        if not s.ai:StopExecutingCommand(s.cmd, true) then return "Пока не могу закончить ожидание." end
      elseif state == AICommandState.Enqueued then
        trace.write("follow.waitStillQueued", tostring(s.entityID.hash))
        return "Пока не получается остановиться."
      else
        return "Ожидание уже прервано."
      end
      s.resumeAge = 0
    end
    return "Заканчиваю ожидание."
  end
  s.turn = turn or s.turn
  if action == "wait" then s.resumeAge = nil end
  if s.ride and action == "wait" then return "Сначала выйдем из машины." end
  if action == "home" then
    trace.write("mod.returnToRoutine", "from=" .. tostring(s.mode) .. " id=" .. tostring(s.entityID.hash))
    stop(s)
    M.release()
    return "Возвращаюсь к своим делам, Ви."
  end
  if s.mode == "rising" then
    s.afterRise = action
    return action == "wait" and "Как освобожусь, подожду здесь." or "Пытаюсь закончить, Ви."
  end
  if s.defense and not s.defense.ordered and (s.defense.quietAge or 0) >= 1
      and not Game.GetPlayer():IsInCombat() then
    finishDefense(s)
    s.mode = nil
  end
  if s.defense then
    s.mode = action
    if s.defense.endedInScene then return "Здесь меня пока держит сцена." end
    return "После боя, Ви."
  end
  if s.waitingForPath then
    s.waitingForPath,s.pathEvent=nil,nil
    if action=="follow" then s.mode=nil end
  end
  if s.mode == action then
    if action == "wait" and s.waitPending then return "Пытаюсь остановиться." end
    if action == "follow" and s.pendingFollow then return "Пока не получается пойти за тобой, Ви." end
    return ({follow="Я с тобой.", wait="Жду здесь."})[action]
  end
  local cmd
  if action == "wait" then
    cmd = NewObject("AIHoldPositionCommand")
    cmd.duration = -1
  elseif action == "follow" then
    trace.write("native.begin", "NewObject AIFollowTargetCommand turn=" .. tostring(s.turn))
    cmd = NewObject("AIFollowTargetCommand")
    cmd.target, cmd.desiredDistance, cmd.tolerance = Game.GetPlayer(), 2.0, 0.8
    cmd.movementType, cmd.matchSpeed, cmd.stopWhenDestinationReached = moveMovementType.Walk, true, false
    cmd.teleport = false
    trace.write("native.end", "configure AIFollowTargetCommand")
    trace.write("native.begin", "check workspot")
    local ws = Game.GetWorkspotSystem()
    local seated = not finishingRise and ws:IsActorInWorkspot(npc)
    trace.write("native.end", "check workspot seated=" .. tostring(seated))
    if seated then
      stop(s)
      logChair(npc, "start")
      local read, slow, fast = pcall(function()
        return ws:HasExitNodes(npc, false, true, true), ws:HasExitNodes(npc, true, false, true)
      end)
      s.slowNode, s.fastNode = read and slow, read and fast
      trace.write("chair.exitNodes", read and ("slow=" .. tostring(slow) .. " fast=" .. tostring(fast)) or "unknown")
      requestExit(ws, s, npc)
      s.wasEntering, s.retriedExit = false, false
      s.sequenceAdvanced, s.stopRequested = false, false
      s.sawExit, s.exitSettled, s.nextNodeCheck = false, 0, 2
      s.exitFlags = nil
      s.mode, s.afterRise, s.riseTime, s.elapsed = "rising", "follow", 0, 0
      return (s.slowNode or s.fastNode) and "Заканчиваю здесь, Ви." or "Если смогу отойти, пойду с тобой."
    end
  else
    error("unknown companion command")
  end
  stop(s)
  if action == "follow" then
    trace.write("native.begin", "classify follow actor")
    local ok, street = pcall(function()
      return npc:IsCharacterCivilian() or npc:GetRecord():IsCrowd()
    end)
    s.streetFollower = not ok or street
    trace.write("native.end", "classify follow actor street=" .. tostring(s.streetFollower))
    if not s.streetFollower or require("crowd_proxy").identity(npc) then
      trace.write("native.begin", "assign follower role")
      setFollower(s)
      trace.write("native.end", "assign follower role")
    end
  end
  trace.write("mod.send", action .. " turn=" .. tostring(s.turn))
  if not s.ai:SendCommand(cmd) then
    trace.write("engine.rejected", action .. " turn=" .. tostring(s.turn))
    if action == "follow" and startNavigation(s, Game.GetPlayer()) then return "Пытаюсь пойти за тобой, Ви." end
    error("command rejected")
  end
  trace.write("engine.accepted", action .. " turn=" .. tostring(s.turn))
  print("[NightCityTalk] companion command accepted: " .. action)
  s.cmd, s.mode, s.queueAge = cmd, action, 0
  s.traceState = nil
  local executing = s.ai:GetCommandState(cmd) == AICommandState.Executing
  s.waitPending = action == "wait" and not executing
  if action == "wait" and executing then restoreRole(s) end
  s.pendingFollow = action == "follow" and not executing
  if s.waitPending then
    s.last, s.still, s.elapsed = npc:GetWorldPosition(), 0, 0
    return "Пытаюсь остановиться."
  end
  if s.pendingFollow then
    s.last, s.still, s.elapsed = npc:GetWorldPosition(), 0, 0
    return "Пытаюсь пойти за тобой, Ви."
  end
  s.last, s.still, s.elapsed = npc:GetWorldPosition(), 0, 0
  return ({follow="Иду с тобой, Ви.", wait="Хорошо, подожду здесь."})[action]
end
function M.isDefending(npc)
  return session and session.defense and session.entityID.hash == npc:GetEntityID().hash
end
function M.defend(attacker, reasonCode)
  local s, player = session, Game.GetPlayer()
  if not s or (s.mode ~= "follow" and s.mode ~= "wait") or s.dialogue then return end
  if not attacker or not attacker:IsNPC() or not attacker:IsActive() then return end
  local direct = reasonCode==nil or reasonCode=="companionDamaged" or reasonCode=="recentHit"
  local ambient = direct and not s.npc.m_markAsQuest
  local blocked = interactions.hasTruce(attacker) and "truce" or interactions.questReason(s.npc,ambient,true)
    or interactions.questReason(attacker,direct and not attacker.m_markAsQuest)
  if blocked then
    if direct and blocked~=s.lastDefenseBlock then trace.write("defense.blocked",tostring(attacker:GetEntityID().hash).." "..blocked) end
    s.lastDefenseBlock=blocked
    return
  end
  s.lastDefenseBlock=nil
  local id = attacker:GetEntityID().hash
  if id == s.entityID.hash or id == player:GetEntityID().hash then return end
  if s.ride then
    if s.ride.seated and (reasonCode==nil or reasonCode=="companionDamaged") then
      if s.ride.attackerId==nil or s.ride.attackerId.hash~=id then trace.write("ride.attacker",tostring(id)) end
      s.recentHit={id=attacker:GetEntityID(),remaining=8,companion=reasonCode=="companionDamaged"}
      s.ride.attackerId=attacker:GetEntityID()
      s.ride.victim=reasonCode=="companionDamaged" and "companion" or "player"
      s.ride.hitUntil=s.ride.age+6
    end
    return
  end
  local capable=interactions.canFight(s.npc)
  local reason = distressed(s.npc)
  if reason ~= "Surrender" and (reason == "Flee" or reason == "Panic") and interactions.canFight(s.npc) then reason = nil end
  if not reason and not s.npc:IsActive() then reason = "inactive" end
  if not reason and not interactions.canTryDefense(s.npc) then reason = "no combat capability" end
  if reason then
    if s.defenseSkip ~= reason then trace.write("defense.skipped", tostring(reason)); s.defenseSkip = reason end
    return
  end
  if Game.GetSceneSystem():GetScriptInterface():IsEntityInDialogue(s.entityID) then return end
  if distance(s.npc:GetWorldPosition(), player:GetWorldPosition()) > 35 then return end
  if s.defense and s.defense.target == id then
    if reasonCode=="companionDamaged" then s.defense.selfDefense=true end
    return true
  end
  if s.defense and reasonCode ~= "order" then
    local current = Game.FindEntityByID(s.defense.entityID)
    if current and current:IsActive() and not interactions.hasTruce(current)
        and TargetTrackingExtension.IsThreatInThreatList(current, player, false, true) then return true end
  end
  if not capable and s.nativeRetryId==id and (s.nativeRetry or 0)>0 then return end
  local weaponOutcome
  if not capable and not s.defense then
    local drawn,outcome=pcall(interactions.drawForDefense,s.npc)
    if drawn then weaponOutcome=outcome end
    trace.write("defense.prepareWeapon",tostring(outcome))
  end
  local known, trackedBefore = pcall(TargetTrackingExtension.IsThreatInThreatList, s.npc, attacker, false, true)
  local ok, started = pcall(function() return AIActionHelper.TryStartCombatWithTarget(s.npc, attacker) end)
  if not capable then
    s.nativeRetryId,s.nativeRetry=id,5
    trace.write("defense.civilianNative",tostring(id).." accepted="..tostring(ok and started==true))
    -- An armed civilian with a tracker can still receive a threat through the normal fallback below.
  end
  s.defenseSkip=nil
  if not (ok and started) and not interactions.threat(s.npc, attacker) then
    trace.write("defense.skipped", "engine rejected target")
    return
  end
  stop(s)
  trace.write("defense.target", "id=" .. tostring(id) .. " engine=" .. tostring(ok and started))
  local weaponMissing
  if weaponOutcome then
    weaponMissing=weaponOutcome=="no inventory weapon"
  elseif not s.defense then
    local ok, outcome = pcall(interactions.drawForDefense, s.npc)
    weaponMissing = ok and outcome == "no inventory weapon"
    trace.write("defense.weapon", tostring(outcome))
  end
  if capable then
    trace.write("defense.requestCombatBegin", tostring(id).." civilian="..tostring(not capable))
    local changed, err = pcall(function()
      NPCPuppet.ChangeHighLevelState(s.npc, gamedataNPCHighLevelState.Combat)
    end)
    trace.write("defense.requestCombat", tostring(id) .. " requested=" .. tostring(changed) .. (changed and "" or " " .. tostring(err)))
  end
  clearDefenseTarget(s)
  local bound, assigned = pcall(function()
    local ready, context = s.ai:GetScriptContext()
    if not ready then return false end
    if ScriptExecutionContext.GetArgumentObject(context, "CommandCombatTarget") then return false end
    return AIActionHelper.SetCommandCombatTarget(context, attacker, false, 0)
  end)
  s.holsterAge, s.holsterRequested = nil, nil
  s.defense = {selfDefense=reasonCode=="companionDamaged",retryArmed=not capable and not (ok and started), target=id, entityID=attacker:GetEntityID(), age=0, assigned=bound and assigned, retryWeapon=weaponMissing, addedThreat=known and not trackedBefore, ordered=reasonCode == "order"}
  trace.write("defense.commandTarget", tostring(id) .. " assigned=" .. tostring(s.defense.assigned) ..
    (bound and "" or " error=" .. tostring(assigned)))
  trace.write("defense.start", "target=" .. tostring(id) .. " resume=" .. s.mode .. " via=" .. (reasonCode or "damage"))
  return true
end
function M.onTruce(enemy)
  local s = session
  if not s or not s.npc or s.entityID.hash == enemy:GetEntityID().hash then return end
  if s.defense and s.defense.target == enemy:GetEntityID().hash then clearDefenseTarget(s) end
  for _, pair in ipairs({{s.npc, enemy}, {enemy, s.npc}}) do
    local owner, target = pair[1], pair[2]
    if TargetTrackingExtension.IsThreatInThreatList(owner, target, false, true) then
      local tracker = owner:GetTargetTrackerComponent()
      owner:GetAttitudeAgent():SetAttitudeTowards(target:GetAttitudeAgent(), EAIAttitude.AIA_Neutral)
      if TargetTrackingExtension.IsThreatInThreatList(owner, target, false, true) then
        tracker:RemoveThreat(tracker:MapThreat(target))
      end
    end
  end
end
local function activeOpponent(npc, player)
  if not player:IsInCombat() then return end
  local threats = player:GetTargetTrackerComponent():GetHostileThreats(false)
  for _, location in ipairs(threats or {}) do
    local actor = location.entity
    if actor and actor:IsNPC() and actor:IsActive() and not interactions.hasTruce(actor) and actor:GetEntityID().hash ~= npc:GetEntityID().hash
        and TargetTrackingExtension.IsThreatInThreatList(actor, player, false, true) then
      return actor
    end
  end
end

function M.attack(item)
  local ok, started = pcall(function()
    if not session or not item.attackId or session.entityID.hash ~= item.entityID.hash then return end
    local target = Game.FindEntityByID(item.attackId)
    if not target or not target:IsAttached() or not target:IsActive() or not interactions.canTryDefense(session.npc) then return end
    if distance(target:GetWorldPosition(), Game.GetPlayer():GetWorldPosition()) > 35 then return end
    return M.defend(target, "order")
  end)
  if ok and started then return nil, {kind="attack_target", target=item.attackId, age=0} end
  return "Сейчас не могу атаковать эту цель."
end
M.aimVehicle = rides.aim
function M.playerRideAction(slot)
  local ok, message = pcall(rides.playerAction, session, slot)
  if ok then return message end
  trace.write("ride.playerError",tostring(message))
  return "Не удалось выполнить действие в машине."
end
function M.exitVehicle(npc)
  if M.mode(npc)=="inactive" or not npc or interactions.questReason(npc,nil,true) then return "Сейчас не могу выйти." end
  local ok,reply=pcall(rides.exitVehicle,session,Game.GetPlayer())
  if ok then return reply end
  trace.write("ride.exitError",tostring(reply))
  return "Не удалось запросить выход."
end
function M.drive(npc, phrase, aimed, passenger)
  local s = session
  if not npc or not s or M.mode(npc) == "inactive" or s.defense or s.dialogue or interactions.questReason(npc,nil,true) then
    return "Сейчас не могу сесть за руль."
  end
  local ok, reply = pcall(rides.drive, s, Game.GetPlayer(), stop, phrase, aimed, passenger)
  if ok then return reply end
  trace.write("ride.error", tostring(reply))
  return "Не удалось начать поездку."
end
function M.act(action, id, turn, restoring)
  local ok, reply = pcall(function()
    trace.write("mod.resolve", action .. " " .. tostring(id.hash))
    local npc = Game.FindEntityByID(id)
    if not npc or not npc:IsAttached() or not npc:IsActive() then
      trace.write("mod.unavailable", tostring(id.hash))
      return "Сейчас не могу, Ви."
    end
    trace.write("mod.actorReady", action .. " " .. tostring(id.hash))
    return perform(action, npc, false, turn, restoring)
  end)
  if ok then return reply end
  print("[NightCityTalk] companion: " .. tostring(reply))
  trace.write("mod.error", reply)
  M.release()
  return "Не получилось, Ви. Попробуем ещё раз."
end
local function protectFromDespawn(s, seconds)
  s.protectionAge = (s.protectionAge or 1) + seconds
  if s.protectionAge < 1 then return end
  s.protectionAge = 0
  local ok, err = pcall(function() Game.GetReactionSystem():UnmarkDespawnCandidate(s.entityID) end)
  local read, registered = pcall(function()
    local system = Game.GetScriptableSystemsContainer():Get("PreventionSystem")
    return system:TrySetNPCMarkedForDespawnAI(s.entityID, false)
  end)
  local status = "reactionCall=" .. tostring(ok) .. " preventionCall=" .. tostring(read)
  if not ok then status = status .. " reactionError=" .. tostring(err) end
  if not read then status = status .. " preventionError=" .. tostring(registered) end
  if status ~= s.protectionStatus then
    trace.write("follow.despawnGuard", tostring(s.entityID.hash) .. " " .. status)
    s.protectionStatus = status
  end
end
local function monitor(s, seconds)
  local npc, player = s.npc, Game.GetPlayer()
  if not player then M.release(); return end
  local attached = npc and pcall(function() assert(npc:IsAttached()) end)
  if not attached then
    endDetached(s)
    return
  end
  if s.recentHit then
    s.recentHit.remaining=s.recentHit.remaining-seconds
    if s.recentHit.remaining<=0 then s.recentHit=nil end
  end
  if s.nativeRetry then s.nativeRetry=s.nativeRetry-seconds end
  if s.despawnAge then s.despawnAge=s.despawnAge+seconds end
  s.snapshotAge=(s.snapshotAge or 3)+seconds
  if s.snapshotAge>=3 then
    s.snapshotAge=0
    local ok, snapshot=pcall(function()
      return string.format("mode=%s distance=%.1fm state=%s ride=%s seated=%s",tostring(s.mode),
        distance(npc:GetWorldPosition(),player:GetWorldPosition()),tostring(npc:GetHighLevelStateFromBlackboard()),
        tostring(s.ride and s.ride.id.hash),tostring(s.ride and s.ride.seated or false))
    end)
    if ok then s.detachSnapshot=snapshot end
  end
  local busy = interactions.questReason(npc, s.ride and s.ride.seated and true or nil, true)
  local d = s.defense
  if d then
    local inPlayerCombat = player.IsInCombat and player:IsInCombat()
    if inPlayerCombat then d.sawPlayerCombat = true end
    local target = Game.FindEntityByID(d.entityID)
    local ended = not inPlayerCombat and (not d.ordered or d.sawPlayerCombat or not target or not target:IsActive())
    if ended and d.selfDefense and target and target:IsActive() and interactions.inCombat(npc)
        and not interactions.hasTruce(target) and TargetTrackingExtension.IsThreatInThreatList(target,npc,false,true) then
      ended=false
    end
    d.quietAge = ended and ((d.quietAge or 0) + seconds) or 0
    if d.quietAge >= 3 then
      if busy then
        d.scenePaused = true
        if not d.endedInScene then trace.write("defense.endedInScene", tostring(d.target)); d.endedInScene = true end
        return
      end
      local resume = s.mode
      finishDefense(s)
      s.mode = nil
      trace.write("defense.resume", resume .. " playerCombat=false")
      return perform(resume,npc)
    end
  end
  if busy then
    if s.defense then
      if not s.defense.scenePaused then trace.write("defense.pauseScene", busy) end
      s.defense.scenePaused = true
      return
    end
    if require("crowd_proxy").identity(npc) then
      if s.proxyScene~=busy then trace.write("follow.proxyScenePause",busy); s.proxyScene=busy end
      guardAllegiance(s,player,"scene")
      return
    end
    if s.ride and s.ride.seated then
      if s.ride.scenePause~=busy then trace.write("ride.scenePause",busy); s.ride.scenePause=busy end
      return
    end
    local resumeAfterScene=not require("crowd_proxy").identity(npc)
    trace.write("follow.questRelease", tostring(s.entityID.hash) .. " " .. busy)
    M.release()
    return busy,nil,resumeAfterScene
  end
  guardAllegiance(s,player,"active")
  s.proxyScene=nil
  if s.ride then s.ride.scenePause=nil end
  protectFromDespawn(s, seconds)
  local scenes = Game.GetSceneSystem():GetScriptInterface()
  if scenes:IsEntityInDialogue(npc:GetEntityID()) then
    if s.mode ~= "follow" and s.mode ~= "wait" then M.release(); return end
    if not s.dialogue then
      s.dialogue = true
      stop(s)
      clearDefenseTarget(s)
      restoreRole(s)
      s.defense = nil
      trace.write("follow.pauseDialogue", s.mode)
    end
    return
  elseif s.dialogue then
    local resume = s.mode
    s.dialogue, s.mode, s.queueRetried = nil, nil, nil
    trace.write("follow.resumeDialogue", resume)
    perform(resume,npc)
    return
  end
  if not s.defense and s.mode == "follow" then
    local busyRide, finished, failure = rides.update(s, player, seconds, stop)
    if failure then M.release(); return failure,npc end
    if finished then
      s.mode = nil
      return perform("follow", npc)
    end
    if busyRide then
      if s.ride then s.awaitSeat=nil end
      return
    end
    if s.awaitSeat then
      s.awaitSeat,s.mode=nil,nil
      return perform("follow",npc)
    end
  end
  if not s.ride and s.recentHit and not s.defense then
    local hit=s.recentHit
    s.recentHit=nil
    local enemy=Game.FindEntityByID(hit.id)
    if enemy and (player:IsInCombat() or interactions.inCombat(enemy)) and M.defend(enemy,hit.companion and "companionDamaged" or "recentHit") then return end
  end
  if s.defense and s.defense.scenePaused then
    s.defense.scenePaused = nil
    local target = Game.FindEntityByID(s.defense.entityID)
    if target and target:IsActive() and not interactions.hasTruce(target)
        and TargetTrackingExtension.IsThreatInThreatList(target, player, false, true) then
      clearDefenseTarget(s)
      local previous = s.defense
      s.defense = nil
      if not M.defend(target, "sceneEnded") then s.defense = previous end
    end
  end
  if s.holsterAge and not s.defense and not player:IsInCombat() and not interactions.inCombat(npc) then
    s.holsterAge = s.holsterAge + seconds
    if s.holsterAge >= 1 then
      local ok, outcome = pcall(function()
        local held = interactions.activeWeapon(npc)
        if not held or tostring(RPGManager.GetItemType(held:GetItemID())):find("Wea_Fists",1,true) then
          return "hands clear"
        end
        if s.holsterRequested then
          if s.holsterAge >= 8 then return "still armed" end
          if s.holsterAge >= 5 and not s.holsterFallback then
            s.holsterFallback = true
            local ts = Game.GetTransactionSystem()
            local slot = TweakDBID.new("AttachmentSlots.WeaponRight")
            local item = ts:GetItemInSlot(npc, slot)
            if item and item:GetEntityID().hash == held:GetEntityID().hash then
              local removed = ts:RemoveItemFromSlot(npc, slot, true)
              trace.write("defense.holsterSlot", "unequipped=" .. tostring(removed))
            end
          end
          return
        end
        local cmd = NewObject("AIUnequipCommand")
        cmd.slotId = TweakDBID.new("AttachmentSlots.WeaponRight")
        if not s.ai:SendCommand(cmd) then return "rejected" end
        s.holsterRequested = true
        trace.write("defense.holster", "requested")
      end)
      if not ok or outcome then
        trace.write("defense.holster", tostring(outcome))
        s.holsterAge = nil
      end
    end
  end
  local reaction = distressed(npc)
  if reaction == "Panic" or reaction == "Flee" then
    if not s.exitingFear then
      s.exitingFear = true
      local ok, err = pcall(function()
        local event = NewObject("AIEvent")
        event.name = "ExitReaction"
        npc:QueueEvent(event)
      end)
      trace.write("companion.fearExit", ok and reaction or tostring(err))
    end
    reaction = nil
  else
    s.exitingFear = nil
  end
  if s.streetPause and s.mode == "follow" and not reaction and not s.defense then
    if player:IsInCombat() then
      s.streetPause = 0
      return
    end
    s.streetPause = s.streetPause + seconds
    if s.streetPause < 4 then return end
    s.streetPause, s.mode = nil, nil
    trace.write("follow.resumeAfterInterruption", tostring(s.entityID.hash))
    return perform("follow", npc)
  end
  if s.streetFollower and s.mode == "follow" and not s.defense and not s.streetResumed
      and not reaction and s.cmd and s.ai:GetCommandState(s.cmd) == AICommandState.Interrupted then
    s.streetPause, s.streetResumed = 0, true
    trace.write("follow.pauseInterruption", tostring(s.entityID.hash))
    return
  end
  if reaction and not (s.defense and reaction ~= "Surrender") then
    trace.write("companion.reaction", reaction .. " mode=" .. tostring(s.mode))
    M.release()
    return "Персонаж прервал сопровождение из-за опасности."
  end
  if s.defense then
    local d = s.defense
    d.age = d.age + seconds
    if d.retryWeapon and d.age >= (d.nextWeaponCheck or 2) then
      local outcome = interactions.drawForDefense(npc)
      d.retryWeapon = outcome == "no inventory weapon" and d.age < 10
      d.nextWeaponCheck = d.age + 3
      trace.write("defense.weaponRecheck", tostring(outcome))
    end
    local fighting = interactions.inCombat(npc)
    if d.retryArmed and not fighting and d.age>=1 and interactions.hasEquippedWeapon(npc) then
      local target=Game.FindEntityByID(d.entityID)
      if target and target:IsActive() and not interactions.hasTruce(target) then
        d.retryArmed=false
        local ok,started=pcall(AIActionHelper.TryStartCombatWithTarget,npc,target)
        trace.write("defense.armedRetry",tostring(d.target).." accepted="..tostring(ok and started==true))
      end
    end
    if fighting and not d.started then
      d.started = true
      trace.write("defense.combatObserved", tostring(d.target))
    end
    local contested = false
    if not fighting and (d.started or d.age >= 4) then
      local target = Game.FindEntityByID(d.entityID)
      contested = target and target:IsActive() and not interactions.hasTruce(target) and player:IsInCombat()
        and TargetTrackingExtension.IsThreatInThreatList(target, player, false, true)
      if contested and not d.pendingLogged then
        trace.write("defense.awaitCombat", tostring(d.target))
        d.pendingLogged = true
      end
    end
    if not fighting and not contested and (d.started or d.age >= 4) then
      local resume = s.mode
      finishDefense(s)
      s.mode = nil
      trace.write("defense.resume", resume .. " combatObserved=" .. tostring(d.started == true))
      perform(resume, npc)
    end
    return
  end
  if s.resumeAge then
    s.resumeAge = s.resumeAge + seconds
    local state = s.ai:GetCommandState(s.cmd)
    if state == AICommandState.Success then
      trace.write("follow.waitEnded", tostring(state))
      s.cmd, s.mode, s.resumeAge, s.queueRetried, s.retried = nil, nil, nil, nil, nil
      return perform("follow", npc, true)
    elseif state == AICommandState.Cancelled or state == AICommandState.Interrupted or state == AICommandState.Failure then
      trace.write("follow.waitInterrupted", tostring(state))
      s.cmd = nil
      M.release()
      return "Игра прервала ожидание. Сопровождение завершено.", npc
    elseif s.resumeAge >= 5 then
      trace.write("follow.waitTimeout", tostring(state))
      s.resumeAge = nil
      return "Игра пока не завершила ожидание."
    end
    return
  end
  if s.mode == "follow" or s.mode == "wait" then
    local ok, opponent = pcall(activeOpponent, npc, player)
    if ok and opponent and M.defend(opponent, "combat") then return end
  end
  if s.mode == "rising" then
    s.riseTime = s.riseTime + seconds
    local ws = Game.GetWorkspotSystem()
    local seated = ws:IsActorInWorkspot(npc)
    local info
    if seated then
      local ok, value = pcall(function() return ws:GetExtendedInfo(npc) end)
      if ok then info = value end
      local read, flags = pcall(function()
        return "entering=" .. tostring(info.entering) .. " exiting=" .. tostring(info.exiting)
          .. " sync=" .. tostring(info.playingSyncAnim)
      end)
      if read and flags ~= s.exitFlags then
        s.exitFlags = flags
        trace.write("engine.chair", flags)
      end
    end
    local exitEnded = info and s.sawExit and not info.exiting and not info.entering and not info.playingSyncAnim
    if info and info.exiting then s.sawExit = true end
    if exitEnded then s.exitSettled = s.exitSettled + seconds else s.exitSettled = 0 end
    if info and info.entering then s.sawExit = false end
    if not seated or (exitEnded and s.exitSettled >= 0.8) then
      if exitEnded then trace.write("workspot.exitPhaseEnded", tostring(s.entityID.hash)) end
      logChair(npc, "finished")
      s.mode = nil
      perform(s.afterRise, npc, true)
    elseif seated then
      local animating = info and (info.exiting or info.entering or info.playingSyncAnim)
      if info and info.entering then s.wasEntering = true end
      if s.wasEntering and info and not animating and not s.sawExit and not s.retriedExit then
        s.retriedExit = true
        requestExit(ws, s, npc)
      end
      if not animating and not s.slowNode and not s.fastNode and s.riseTime >= s.nextNodeCheck then
        s.nextNodeCheck = s.riseTime + 2
        local read, slow, fast = pcall(function()
          return ws:HasExitNodes(npc, false, true, true), ws:HasExitNodes(npc, true, false, true)
        end)
        if read and (slow or fast) then
          s.slowNode, s.fastNode = slow, fast
          trace.write("workspot.exitAvailable", "slow=" .. tostring(slow) .. " fast=" .. tostring(fast))
          requestExit(ws, s, npc)
        end
      end
      if (s.riseTime >= 24 and not animating) or s.riseTime >= 40 then
        trace.write("workspot.exitTimeout", tostring(s.entityID.hash))
        M.release()
        return "Персонаж пока занят. Игра не завершила текущую анимацию.", npc
      elseif not animating and not s.sawExit and not s.sequenceAdvanced and
          ((s.riseTime >= 4 and not s.slowNode and not s.fastNode) or ((s.slowNode or s.fastNode) and s.riseTime >= 6)) then
        s.sequenceAdvanced = true
        local sent, err = pcall(function() ws:SendForwardSignal(npc) end)
        trace.write("workspot.advance", sent and "sent" or tostring(err))
        if sent and s.fastNode then requestExit(ws, s, npc, s.slowNode) end
      elseif info and not animating and not s.sawExit and not s.stopRequested and s.riseTime >= 2 then
        s.stopRequested = true
        local ok, err = pcall(function() ws:StopNpcInWorkspot(npc) end)
        trace.write("workspot.stopRequest", ok and "sent" or tostring(err))
      end
    end
    return
  end
  local pos = npc:GetWorldPosition()
  s.traceAge = (s.traceAge or 5) + seconds
  if s.traceAge >= 5 then
    s.traceAge = 0
    trace.write("poll.position", string.format("mode=%s xyz=%.1f,%.1f,%.1f player=%.1fm clinic=%.1fm",
      s.mode, pos.x, pos.y, pos.z, distance(pos, player:GetWorldPosition()), distance(pos, s.home)))
  end
  if s.sample and distance(s.sample, pos) > math.max(4, 9 * seconds) then
    print(string.format("[NightCityTalk] companion displacement: id=%s mode=%s distance=%.1fm dt=%.2fs",
      tostring(s.entityID.hash), s.mode, distance(s.sample, pos), seconds))
  end
  s.sample = pos
  if s.waitingForPath and s.mode=="follow" then
    local goal=player:GetWorldPosition()
    if distance(pos,goal)>8 or math.abs(pos.z-goal.z)>2 then return end
    s.waitingForPath,s.mode=nil,nil
    trace.write("follow.pathResume",tostring(s.entityID.hash))
    s.pathEvent="path_reunited"
    perform("follow",npc)
    return
  end
  if s.policy then
    local goal = player:GetWorldPosition()
    local gap = distance(pos, goal)
    if gap>1000 and require("crowd_proxy").identity(npc) then
      if not s.remotePosition then trace.write("follow.positionOutOfRange",tostring(gap)) end
      s.remotePosition=true
      s.progressOrigin,s.progressAge=nil,0
      return
    end
    if s.remotePosition then s.progressOrigin,s.progressAge=pos,0 end
    s.remotePosition=nil
    if gap <= 4 then
      s.progressOrigin, s.progressAge = pos, 0
    else
      s.progressAge = s.progressAge + seconds
      -- Net advance toward the current target excludes sideways pacing and
      -- cancels out player movement while the pawn stands still.
      local advance = distance(s.progressOrigin, goal) - gap
      if advance >= 1 then
        s.progressOrigin, s.progressAge = pos, 0
        if s.pendingFollow then
          s.pendingFollow = false
          trace.write("follow.policyMovement", tostring(s.entityID.hash) .. " turn=" .. tostring(s.turn))
        end
      end
    end
    local combat = player.IsInCombat and player:IsInCombat()
    if combat then s.progressAge, s.progressOrigin = 0, pos end
    if not combat and (s.progressAge >= 10 or s.movement:IsPathfindingFailed()) then
      trace.write("follow.policyFailed", string.format("%s gap=%.1f noProgress=%.1f", tostring(s.entityID.hash), gap, s.progressAge))
      stop(s)
      s.waitingForPath,s.pendingFollow=true,true
      trace.write("follow.pathWaiting",tostring(s.entityID.hash))
      s.pathEvent="path_blocked"
      return
    end
    return
  end
  if not s.cmd then return end
  local state = s.ai:GetCommandState(s.cmd)
  if state ~= s.traceState then
    s.traceState = state
    trace.write("engine.commandState", s.mode .. " " .. tostring(state) .. " turn=" .. tostring(s.turn))
  end
  s.pendingFollow = s.mode == "follow" and state ~= AICommandState.Executing
  if s.mode == "wait" then
    if s.waitPending and state == AICommandState.Executing then restoreRole(s) end
    s.waitPending = state ~= AICommandState.Executing
    if state == AICommandState.Enqueued then
      s.queueAge = s.queueAge + seconds
      if s.queueAge >= 4 then
        trace.write("follow.waitQueueTimeout", tostring(s.entityID.hash))
        M.release()
        return "Персонаж не смог остановиться и вернулся к своим делам.", npc
      end
      return
    end
    if s.waitPending then
      trace.write("follow.waitEndedOutsideResume", tostring(state))
      s.cmd = nil
      M.release()
      return "Игра завершила ожидание. Сопровождение прервано.", npc
    end
  end
  if state == AICommandState.Enqueued and s.mode == "follow" then
    s.queueAge = s.queueAge + seconds
    if s.queueAge >= (s.streetFollower and 2 or 1.5) then
      if s.streetFollower and not s.queueGrace then
        s.queueGrace, s.queueAge = true, 0
        local ok, err = pcall(function()
          local crowd = npc:GetCrowdMemberComponent()
          if crowd and crowd:IsInCrowd() then
            crowd:TryStopTrafficMovement()
            trace.write("follow.interrupt", "street movement")
          end
          for _, name in ipairs({"AIPatrolCommand","AIUseWorkspotCommand"}) do
            local id = s.ai:GetActiveCommandID(name)
            if id and id > 0 and s.ai:IsCommandActive(name) then
              trace.write("follow.interrupt", name .. " cancelled=" .. tostring(s.ai:CancelCommandById(id, false)))
            end
          end
        end)
        if not ok then trace.write("follow.interruptError", tostring(err)) end
        trace.write("follow.queueGrace", tostring(s.entityID.hash))
        return
      end
      stop(s)
      if startNavigation(s,player,true) then return end
      if not s.streetFollower and not s.riseTime and not s.queueRetried then
        s.queueRetried, s.mode = true, nil
        trace.write("follow.queueRetry", tostring(s.entityID.hash))
        perform("follow", npc)
      else
        if s.riseTime then lastFailedWorkspot, retryDelay = s.entityID.hash, 8 end
        trace.write("follow.queueTimeout", tostring(s.entityID.hash))
        M.release()
        return "Персонаж согласился, но игра не запустила сопровождение.", npc
      end
    end
    return
  end
  s.queueAge, s.queueRetried, s.queueGrace = 0, nil, nil
  local travel = s.mode == "follow" and distance(pos, player:GetWorldPosition()) > 4
  if travel and s.streetFollower and state == AICommandState.Executing and not s.defense
      and not (player.IsInCombat and player:IsInCombat()) then
    local goal = player:GetWorldPosition()
    if not s.streetOrigin or distance(s.streetOrigin, goal) - distance(pos, goal) >= 1 then
      s.streetOrigin, s.streetAge = pos, 0
    else
      s.streetAge = s.streetAge + seconds
    end
    if s.streetAge >= 10 then
      trace.write("follow.streetStalled", string.format("%s turn=%s gap=%.1fm noProgress=%.1fs",
        tostring(s.entityID.hash), tostring(s.turn), distance(pos, goal), s.streetAge))
      stop(s)
      if startNavigation(s, player, true) then return end
      M.release()
      return "Персонаж не смог построить маршрут до тебя.", npc
    end
  else
    s.streetOrigin, s.streetAge = nil, 0
  end
  if travel and distance(pos, s.last) < 0.15 then s.still = s.still + seconds else s.still = 0; s.last = pos end
  if state == AICommandState.Failure or state == AICommandState.Interrupted or state == AICommandState.Cancelled
      or state == AICommandState.Success or s.still >= 12 then
    stop(s)
    if s.mode == "follow" and startNavigation(s, player) then return end
    if s.mode == "follow" and s.streetFollower then
      M.release()
      return "Персонаж согласился, но не смог продолжить сопровождение.", npc
    end
    if s.mode == "follow" and not s.retried and distance(pos, player:GetWorldPosition()) > 4 then
      s.retried, s.mode = true, nil
      perform("follow", npc)
      return
    end
    s.mode = "stopped"
    return "Спутник остановился. Снова скажите «Иди за мной» или «Возвращайся к работе»."
  end
end
function M.update(dt)
  if retryDelay then
    retryDelay = retryDelay - dt
    if retryDelay <= 0 then lastFailedWorkspot, retryDelay = nil, nil end
  end
  if detachNotice then
    local message = detachNotice
    detachNotice = nil
    return message, nil, true
  end
  if not session then return end
  session.elapsed = session.elapsed + dt
  local interval = (session.mode == "rising") and 0.1 or 0.5
  if session.elapsed < interval then return end
  local seconds = session.elapsed
  session.elapsed = 0
  local ok, message, failedActor, retryRestore = pcall(monitor, session, seconds)
  if ok then return message, failedActor, retryRestore end
  print("[NightCityTalk] companion update: " .. tostring(message))
  trace.write("mod.updateError", message)
  M.release()
  return "Связь со спутником потеряна."
end
return M
