local M = {}
local trace = require("trace")

local function same(a, b)
  return a and b and a:GetEntityID().hash == b:GetEntityID().hash
end

local function mounted(npc)
  local info = Game.GetMountingFacility():GetMountingInfoSingleWithObjects(npc)
  if EntityID.IsDefined(info.parentId) then return Game.FindEntityByID(info.parentId) end
end

local function driver(npc)
  local info = Game.GetMountingFacility():GetMountingInfoSingleWithObjects(npc)
  return EntityID.IsDefined(info.parentId) and info.slotId.id == VehicleComponent.GetDriverSlotName()
end

local function available(car, slot)
  local mountSlot = MountingSlotId.new()
  mountSlot.id = slot
  local info = Game.GetMountingFacility():GetMountingInfoSingleWithIds(EntityID.new(), car:GetEntityID(), mountSlot)
  local ai = car:GetAIComponent()
  return not EntityID.IsDefined(info.childId) and ai and not ai:IsSeatReserved(slot)
end

local function boardingPoint(car,slot)
  local name=tostring(slot.value or slot)
  local side=name:find("right",1,true) and 1 or (name:find("left",1,true) and -1)
  if not side then return end
  local ok,seat=AIActionHelper.GetTargetSlotPosition(car,slot)
  if not ok or not seat then return end
  local right=car:GetWorldRight()
  return Vector4.new(seat.x+side*right.x,seat.y+side*right.y,car:GetWorldPosition().z,1)
end

local function weaponSnapshot(npc,phase)
  local ok,err=pcall(function() require("interactions").traceVehicleWeapon(npc,phase) end)
  if not ok then trace.write("ride.weaponSnapshotError",phase.." "..tostring(err)) end
end

local function identitySnapshot(npc,phase)
  local ok,value=pcall(function()
    return tostring(npc:GetEntityID().hash).." record="..TweakDBID.ToStringDEBUG(npc:GetRecordID())
      .." appearance="..tostring(npc:GetCurrentAppearanceName())
  end)
  if ok then trace.write("ride.identity",phase.." "..value) end
end

local function passengerSlot(car, preferred)
  local seats = TweakDBInterface.GetVehicleRecord(car:GetRecordID()):VehDataPackage():VehSeatSet()
  for i=0,seats:GetVehSeatsCount()-1 do
    local slot = seats:GetVehSeatsItem(i):SeatName()
    if slot ~= VehicleComponent.GetDriverSlotName() and (not preferred or slot == CName.new(preferred)) and available(car, slot) then return slot end
  end
end

local function lookedAt(player)
  local car = Game.GetTargetingSystem():GetLookAtObject(player, false, false)
  if car and car:IsVehicle() then return car end
end

function M.aim()
  local ok, id = pcall(function()
    local car = lookedAt(Game.GetPlayer())
    return car and car:GetEntityID()
  end)
  if ok then return id end
end

-- Compare localized names and Cyrillic pronunciations of Latin model names.
local letters = {}
local sounds = {"a","b","v","g","d","e","zh","z","i","i","k","l","m","n","o","p","r","s","t","u","f","h","ts","ch","sh","sh","","y","","e","yu","ya"}
local index = 0
for letter in ("абвгдежзийклмнопрстуфхцчшщъыьэюя"):gmatch("..") do
  index=index+1; letters[letter]=sounds[index]
end
index=0
for letter in ("АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ"):gmatch("..") do
  index=index+1; letters[letter]=sounds[index]
end
letters["ё"], letters["Ё"] = "e","e"
local function normalize(value)
  local words = tostring(value or ""):gsub("[\208\209][\128-\191]",letters):lower():gsub("([a-z])%1","%1")
  return " " .. words:gsub("[^a-z0-9]+"," ") .. " "
end

local function chooseCar(player, phrase, aimed, passenger)
  local here, list, seen = player:GetWorldPosition(), {}, {}
  local function add(car, shown)
    if not car or not car:IsVehicle() then return end
    local id = tostring(car:GetEntityID().hash)
    if seen[id] then return end
    local pos=car:GetWorldPosition()
    local d=(pos.x-here.x)^2+(pos.y-here.y)^2+(pos.z-here.z)^2
    if d>225 then return end
    local named,name=pcall(function() return car:GetDisplayName() end)
    local resolved,record=pcall(function() return TweakDBID.ToStringDEBUG(car:GetRecordID()) end)
    name=named and name or ""
    record=resolved and record or ""
    local rank=shown and 2 or 1
    local words=normalize(phrase)
    for word in normalize(tostring(name).." "..tostring(record)):gmatch("[a-z0-9]+") do
      if #word>=3 and words:find(" "..word.." ",1,true) then rank=3 end
    end
    if math.abs(car:GetCurrentSpeed())>1 then return end
    if passenger then
      if not passengerSlot(car) then return end
    elseif not available(car,VehicleComponent.GetDriverSlotName()) then return end
    seen[id]=true
    list[#list+1]={car=car,d=d,rank=rank,name=name}
  end
  if aimed then pcall(add,Game.FindEntityByID(aimed),true) end
  pcall(function() add(lookedAt(player),true) end)
  local q=TargetSearchQuery.new()
  q.testedSet,q.maxDistance,q.ignoreInstigator=TargetingSet.Complete,15,true
  local _, parts=Game.GetTargetingSystem():GetTargetParts(player,q)
  for _,part in ipairs(parts or {}) do
    pcall(function() add(TS_TargetPartInfo.GetComponent(part):GetEntity(),false) end)
  end
  table.sort(list,function(a,b) if a.rank==b.rank then return a.d<b.d end return a.rank>b.rank end)
  local best=list[1]
  if best then
    trace.write("ride.selected",({"nearest","aim","name"})[best.rank].." "..tostring(best.name))
    return best.car
  end
end

local function seatCommand(car, slot, kind)
  local data = NewObject("gameMountEventData")
  if not data then trace.write("ride.createFailed","gameMountEventData"); return end
  data.mountParentEntityId, data.slotName = car:GetEntityID(), slot
  data.isInstant, data.ignoreHLS = false, true
  local cmd = NewObject(kind)
  if not cmd then trace.write("ride.createFailed",kind); return end
  cmd.mountData = data
  return cmd
end

local function vehicleDistance(actor, car)
  local p, v = actor:GetWorldPosition(), car:GetWorldPosition()
  return math.sqrt((p.x-v.x)^2 + (p.y-v.y)^2 + (p.z-v.z)^2)
end

local function mountPassenger(actor, car, slot, companionOccupant, companionSeat)
  if not slot or not available(car,slot) or math.abs(car:GetCurrentSpeed()) > 1 or vehicleDistance(actor,car)>6 then return false end
  local facility = Game.GetMountingFacility()
  local info = facility:GetMountingInfoSingleWithObjects(actor)
  if EntityID.IsDefined(info.parentId) then return false end
  if companionOccupant then
    -- The regular mount path marks even a neutral driver as non-friendly.
    -- Only substitute the companion; let the game handle any other occupants.
    local occupants = facility:GetMountingInfoMultipleWithIds(EntityID.new(),car:GetEntityID())
    local found = false
    for _, occupant in ipairs(occupants) do
      if EntityID.IsDefined(occupant.childId) then
        if occupant.childId.hash == companionOccupant:GetEntityID().hash then
          found = occupant.slotId.id == companionSeat
        else
          local other = Game.FindEntityByID(occupant.childId)
          if not other or GameObject.GetAttitudeTowards(actor,other) ~= EAIAttitude.AIA_Friendly then return false end
        end
      end
    end
    if not found then return false end
  end
  local request = NewObject("gamemountingMountingRequest")
  local data, options = NewObject("gameMountEventData"), NewObject("gameMountEventOptions")
  if not request or not data or not options then return false end
  local seat = MountingSlotId.new()
  seat.id = slot
  info.childId, info.parentId, info.slotId = actor:GetEntityID(),car:GetEntityID(),seat
  data.slotName, data.mountParentEntityId = slot,info.parentId
  -- The player uses a door interaction. A stalled NPC can still be metres away.
  data.isInstant = companionOccupant == nil
  options.occupiedByNonFriendly = false
  data.mountEventOptions = options
  request.lowLevelMountingInfo, request.mountData = info, data
  request.preservePositionAfterMounting = companionOccupant ~= nil
  facility:Mount(request)
  return true
end

function M.playerAction(s, preferred)
  if not s or not s.ride or s.dialogue then return "Дождись посадки спутника." end
  local r, player = s.ride, Game.GetPlayer()
  local car = Game.FindEntityByID(r.id)
  if not car or not same(mounted(s.npc),car) then return "Дождись посадки спутника." end
  if require("interactions").questReason(s.npc,true) then return "Дождись окончания игровой сцены." end
  if r.playerRequestAge then return "Посадка уже запрошена." end
  local slot
  if not preferred and not r.asDriver then slot = VehicleComponent.GetDriverSlotName()
  else slot = passengerSlot(car,preferred) end
  if not mountPassenger(player,car,slot,s.npc,r.slot) then return "Подойди к остановившейся машине и выбери свободное место." end
  r.playerRequestAge=0
  trace.write("ride.playerBoard",tostring(slot))
  return slot == VehicleComponent.GetDriverSlotName() and "Сажусь за руль." or "Запрошена посадка пассажиром."
end

-- Use the native passenger-door choice. Its mount record supplies the seat
-- to the game's regular interaction handler, including when facing the driver.
function M.installDoorChoice(getSession)
  local installed,why=pcall(Override,"ShouldExitVehicle","Check",function(self,context,original)
    local s=getSession()
    if s and s.ride and s.ride.seated and not s.ride.exiting then
      local ok,stay=pcall(function()
        local owner=ScriptExecutionContext.GetOwner(context)
        return same(owner,s.npc) and same(mounted(owner),Game.GetPlayer():GetMountedVehicle())
      end)
      if ok and stay then return AIbehaviorConditionOutcomes.False end
    end
    return original(context)
  end)
  if not installed then trace.write("ride.seatGuardUnavailable",tostring(why)) end
  local function regularPassenger(s, parent, child, slot)
    local player = Game.GetPlayer()
    if child.hash ~= player:GetEntityID().hash or slot == s.ride.slot
        or parent.hash ~= s.ride.id.hash or s.dialogue then return false end
    local car = Game.FindEntityByID(parent)
    if not car or require("interactions").questReason(s.npc,true) then return false end
    return mountPassenger(player,car,slot,s.npc,s.ride.slot)
  end
  local installed,why = pcall(Override,"gamevehicleVehicleMountableComponent","MountEntityToSlot",function(component,parent,child,slot,kind,original)
    local s=getSession()
    if s and s.ride and s.ride.seated and kind == MountType.Regular then
      local ok,handled=pcall(regularPassenger,s,parent,child,slot)
      if ok and handled then
        trace.write(slot == VehicleComponent.GetDriverSlotName() and "ride.friendlyDriver" or "ride.friendlyPassenger",tostring(slot))
        return
      end
      if not ok then trace.write("ride.mountError",tostring(handled)) end
    end
    return original(parent,child,slot,kind)
  end)
  if not installed then trace.write("ride.mountError",tostring(why)) end
  local function replace(ps, interaction, context, s)
    local car = ps:GetOwnerEntity()
    if not car or car:GetEntityID().hash ~= s.ride.id.hash then return false end
    local layer = context.interactionLayerTag
    local door = tostring(layer):match("seat_[%w_]+")
    if not door or s.dialogue or math.abs(car:GetCurrentSpeed()) > 1 then return false end
    local player = Game.GetPlayer()
    if not same(context.processInitiatorObject,player) or player:GetMountedVehicle()
        or not same(mounted(s.npc),car) or require("interactions").questReason(s.npc,true) then return false end
    local driverSlot = VehicleComponent.GetDriverSlotName()
    local seat
    if not s.ride.asDriver and (layer == driverSlot or layer == s.ride.slot) then
      if not available(car,driverSlot) then return false end
      seat = driverSlot
    else
      seat = passengerSlot(car,door) or passengerSlot(car)
    end
    if not seat then return false end
    local name = tostring(seat):match("seat_[%w_]+")
    if not name then return false end
    local action = ps:ActionVehicleDoorInteraction(name,true,false)
    action:SetExecutor(player)
    local choice = action:GetInteractionChoice()
    local record = InteractionChoiceMetaData.GetTweakData(choice.choiceMetaData)
    if not record or record:Tag() ~= CName.new("mount") or record:VehicleMountSlot() ~= seat then return false end
    choice.caption = seat == driverSlot and "Сесть за руль" or "Сесть пассажиром"
    interaction:SetChoices({choice},layer)
    if s.ride.lastDoor ~= name then trace.write("ride.doorChoice",name); s.ride.lastDoor=name end
    return true
  end
  local ok,err = pcall(Override,"VehicleComponentPS","PushActionsToInteractionComponent",function(ps,interaction,choices,context,original)
    local s=getSession()
    if s and s.ride and s.ride.seated then
      local read,changed=pcall(replace,ps,interaction,context,s)
      if read and changed then return end
      if not read and s.ride.doorError~=tostring(changed) then
        s.ride.doorError=tostring(changed); trace.write("ride.doorError",tostring(changed))
      end
    end
    return original(interaction,choices,context)
  end)
  if not ok then trace.write("ride.doorError",tostring(err)) end
end

local function requestExit(npc, car, instant)
  local facility = Game.GetMountingFacility()
  local info = facility:GetMountingInfoSingleWithObjects(npc)
  if not EntityID.IsDefined(info.parentId) or info.parentId.hash ~= car:GetEntityID().hash then return false end
  local req = NewObject("gamemountingUnmountingRequest")
  local data, options = NewObject("gameMountEventData"), NewObject("gameMountEventOptions")
  if not req or not data or not options then return false end
  data.slotName, data.mountParentEntityId, data.isInstant = info.slotId.id, info.parentId, instant
  data.mountEventOptions = options
  req.lowLevelMountingInfo, req.mountData = info, data
  facility:Unmount(req)
  trace.write("ride.nativeExit",instant and "instant recovery" or "animated")
  return true
end

local function cancelCommand(ai, cmd)
  if not cmd or not ai then return end
  local state = ai:GetCommandState(cmd)
  if state == AICommandState.Executing then ai:StopExecutingCommand(cmd, false)
  elseif state == AICommandState.Enqueued then ai:CancelCommand(cmd) end
end

-- Only release the aim target installed by this ride; scene commands own their targets.
local function aimAt(s,r,enemy)
  if not enemy and not r.aimId then return end
  local ready,context=s.ai:GetScriptContext()
  if not ready then return end
  local current=ScriptExecutionContext.GetArgumentObject(context,"CommandCombatTarget")
  if current and current:GetEntityID().hash~=r.aimId then return end
  if enemy then
    local id=enemy:GetEntityID().hash
    if current and id==r.aimId then return end
    if AIActionHelper.SetCommandCombatTarget(context,enemy,false,0) then r.aimId=id end
  else
    if current then ScriptExecutionContext.SetArgumentObject(context,"CommandCombatTarget",nil) end
    r.aimId=nil
  end
end

function M.cancel(s)
  local r = s.ride
  if not r then return end
  pcall(aimAt,s,r,nil)
  s.ride = nil
  local ok, err = pcall(function()
    cancelCommand(s.ai, r.seatCommand)
    cancelCommand(s.ai, r.exitCommand)
    local car = Game.FindEntityByID(r.id)
    if not car then return end
    if r.driveCommand then cancelCommand(car:GetAIComponent(), r.driveCommand) end
    if same(mounted(s.npc), car) and not r.exiting then
      requestExit(s.npc,car,false)
    end
  end)
  if not ok then trace.write("ride.cancelError", tostring(err)) end
end

local function board(s, car, slot, destination, stop)
  local cmd = seatCommand(car,slot,"AIMountCommand")
  if not cmd then return false end
  weaponSnapshot(s.npc,"beforeBoard")
  stop(s)
  s.ride = {id=car:GetEntityID(), slot=slot, destination=destination, age=0}
  local r = s.ride
  if s.ai:SendCommand(cmd) then r.seatCommand = cmd end
  trace.write("ride.board", tostring(slot) .. " accepted=" .. tostring(r.seatCommand ~= nil))
  if not r.seatCommand then s.ride=nil end
  return r.seatCommand ~= nil
end

local function marker()
    local map = Game.GetMappinSystem()
    local pin = map:GetMappin(map:GetManuallyTrackedMappinID())
    if pin and pin:GetVariant() == gamedataMappinVariant.CustomPositionVariant then
      local p = pin:GetWorldPosition()
      return Vector3.new(p.x,p.y,p.z)
    end
end

function M.drive(s, player, stop, phrase, aimed, passenger)
  if not s.ride then M.restoreSeat(s,player) end
  if s.ride then
    if not passenger and s.ride.asDriver and not s.ride.destination then
      s.ride.destination=marker()
      return s.ride.destination and "Вижу метку. Поедем, когда ты будешь в машине." or "Жду метку на карте."
    end
    return "Мы уже начали посадку или поездку."
  end
  if s.mode ~= "follow" and s.mode ~= "wait" then return "Сначала дождись меня." end
  local car = player:GetMountedVehicle()
  if car and driver(player) and not passenger then return "Освободи водительское место и попроси ещё раз." end
  car = car or chooseCar(player, phrase, aimed, passenger)
  if not car or not car:IsVehicle() then return "В пределах 15 метров не вижу стоящей машины со свободным местом водителя." end
  local pos, here = car:GetWorldPosition(), player:GetWorldPosition()
  if (pos.x-here.x)^2 + (pos.y-here.y)^2 + (pos.z-here.z)^2 > 225 then return "Подойди ближе к машине." end
  if math.abs(car:GetCurrentSpeed()) > 1 then return "Сначала останови машину." end
  local slot = VehicleComponent.GetDriverSlotName()
  if passenger then
    slot = passengerSlot(car)
    if not slot then return "Нет свободного пассажирского места." end
  end
  if not available(car,slot) then
    return "Место водителя недоступно."
  end
  local destination
  if not passenger then destination = marker() end
  s.mode = "follow"
  if not board(s, car, slot, destination, stop) then
    return "Игра отклонила посадку за руль."
  end
  if passenger then
    s.ride.waitForPlayer = true
    return "Сажусь на пассажирское место."
  end
  s.ride.asDriver = true
  if not destination then return "Сажусь за руль. Поставь метку и скажи, когда ехать." end
  return "Сажусь за руль. Поедем, когда ты будешь в машине."
end

local function vehiclePose(npc)
  local stance=npc:GetStanceStateFromBlackboard()
  return stance~=nil and (stance==gamedataNPCStanceState.Vehicle or stance==gamedataNPCStanceState.VehicleWindow)
end

function M.restoreSeat(s,player)
  if not vehiclePose(s.npc) then return false end
  local info=Game.GetMountingFacility():GetMountingInfoSingleWithObjects(s.npc)
  if not EntityID.IsDefined(info.parentId) or not info.slotId or not info.slotId.id then return false end
  local car=Game.FindEntityByID(info.parentId)
  if not car or not car.GetCurrentSpeed then return false end
  local together=same(car,player:GetMountedVehicle() or mounted(player))
  s.ride={id=info.parentId,slot=info.slotId.id,seated=true,playerBoarded=together,waitForPlayer=true,age=0,
    asDriver=info.slotId.id==VehicleComponent.GetDriverSlotName()}
  weaponSnapshot(s.npc,"restoredSeat")
  trace.write("ride.restoredSeat",tostring(info.slotId.id))
  return true
end

function M.exitVehicle(s,player)
  if not s.ride then M.restoreSeat(s,player) end
  local r=s.ride
  if not r then return "Движок пока не подтверждает моё место в машине." end
  local car=Game.FindEntityByID(r.id)
  if not car or math.abs(car:GetCurrentSpeed())>1 then return "Сначала останови машину." end
  r.leaveRequested=true
  s.boardAttempt=r.id.hash
  trace.write("ride.exitRequested",tostring(r.id.hash))
  return "Выхожу."
end

local function vehicleEnemy(r,npc,player,api)
  local function eligible(enemy,direct)
    return enemy and enemy:IsNPC() and enemy:IsActive() and not same(enemy,npc)
      and not same(enemy,player) and not api.hasTruce(enemy) and not api.questReason(enemy,direct and not enemy.m_markAsQuest)
  end
  if r.attackerId and r.age<=r.hitUntil then
    local enemy=Game.FindEntityByID(r.attackerId)
    if eligible(enemy,true) then return enemy,"hit_"..r.victim end
  end
  local first, source
  for _,owner in ipairs({npc,player}) do
    local tracker=owner:GetTargetTrackerComponent()
    for _,entry in ipairs(tracker and tracker:GetHostileThreats(false) or {}) do
      local enemy=entry.entity
      if eligible(enemy) and api.inCombat(enemy) and TargetTrackingExtension.IsThreatInThreatList(enemy,owner,false,true) then
        local via=owner==npc and "companion" or "player"
        if enemy:GetEntityID().hash==r.fireTarget then return enemy,via end
        if not first then first,source=enemy,via end
      end
    end
  end
  if not first and api.inCombat(npc) and npc.GetAIControllerComponent then
    local ready,context=npc:GetAIControllerComponent():GetScriptContext()
    if ready then
      local target=ScriptExecutionContext.GetArgumentObject(context,"CombatTarget")
      if eligible(target) then return target,"npc_combat_target" end
    end
  end
  return first,source
end

local function closeCombatWindow(s,r)
  pcall(aimAt,s,r,nil)
  if r.windowRequested and s.npc:GetStanceStateFromBlackboard()==gamedataNPCStanceState.VehicleWindow then
    NPCPuppet.ChangeStanceState(s.npc,gamedataNPCStanceState.Vehicle)
  end
  r.windowRequested=nil
  r.windowEquipResult,r.windowEquipAttempted=nil,nil
end

local function update(s, player, seconds, stop)
  local car = player:GetMountedVehicle()
  local r = s.ride
  if not r and s.npc.GetStanceStateFromBlackboard and gamedataNPCStanceState
      and vehiclePose(s.npc) then
    if not M.restoreSeat(s,player) then s.awaitSeat=true; return true end
    stop(s)
    r=s.ride
  end
  if not r then
    if not car then s.boardAttempt = nil; return end
    if player.IsInCombat and player:IsInCombat() then return end
    if s.boardAttempt == car:GetEntityID().hash or not driver(player) or mounted(s.npc) then return end
    if math.abs(car:GetCurrentSpeed()) > 1 then return end
    local slot = passengerSlot(car)
    if not slot then return end
    s.boardAttempt = car:GetEntityID().hash
    if board(s, car, slot, nil, stop) then s.ride.autoBoard=true; return true end
    return false, true
  end
  r.age = r.age + seconds
  local vehicle = Game.FindEntityByID(r.id)
  if not vehicle then M.cancel(s); return false, true end
  local together = same(car or mounted(player), vehicle)
  local info = Game.GetMountingFacility():GetMountingInfoSingleWithObjects(s.npc)
  local linked = EntityID.IsDefined(info.parentId) and info.parentId.hash==r.id.hash
  local actual = info.slotId and info.slotId.id
  if linked and actual~=r.slot then
    -- Mounting can report the vehicle before the seat, or select a different seat.
    if r.lastSlotReport~=tostring(actual) then
      r.lastSlotReport=tostring(actual)
      trace.write("ride.slotPending","requested="..tostring(r.slot).." actual="..tostring(actual))
    end
    if not actual or not vehiclePose(s.npc) then return true end
    local ok,valid=pcall(function()
      local seats=TweakDBInterface.GetVehicleRecord(vehicle:GetRecordID()):VehDataPackage():VehSeatSet()
      for i=0,seats:GetVehSeatsCount()-1 do
        if seats:GetVehSeatsItem(i):SeatName()==actual then return true end
      end
      return false
    end)
    if not ok or not valid then return true end
    cancelCommand(vehicle:GetAIComponent(),r.driveCommand)
    r.driveCommand,r.destination,r.escape=nil,nil,nil
    -- A passenger request never authorizes driving.
    r.asDriver=r.asDriver and actual==VehicleComponent.GetDriverSlotName()
    r.slot=actual
    trace.write("ride.actualSeat",tostring(actual))
  end
  local seated = linked and actual==r.slot
  if r.autoBoard and not r.seated and not EntityID.IsDefined(info.parentId)
      and player.IsInCombat and player:IsInCombat() then
    trace.write("ride.autoBoardInterrupted","player in combat")
    M.cancel(s)
    return false,true
  end
  if r.playerRequestAge then
    r.playerRequestAge=r.playerRequestAge+seconds
    if together or r.playerRequestAge>=6 then r.playerRequestAge=nil end
  end
  if together then r.playerBoarded = true end
  r.playerAway = together and 0 or (r.playerAway or 0) + seconds
  local playerLeft = r.playerAway >= 1.5 and (r.playerBoarded or (not r.asDriver and not r.waitForPlayer))
  if playerLeft and r.driveCommand then
    cancelCommand(vehicle:GetAIComponent(),r.driveCommand)
    r.driveCommand,r.destination,r.escape=nil,nil,nil
    trace.write("ride.stopForExit",tostring(r.id.hash))
  end
  local left = playerLeft and math.abs(vehicle:GetCurrentSpeed()) <= 1
  if r.exiting or left or (r.leaveRequested and math.abs(vehicle:GetCurrentSpeed())<=1) then
    if seated then closeCombatWindow(s,r) end
    if not seated then
      if r.exiting then
        local inSeatPose=vehiclePose(s.npc)
        if inSeatPose or r.age<1.5 then
          if inSeatPose and not r.poseLogged then
            trace.write("ride.exitPending","seat free, vehicle pose"); r.poseLogged=true
          end
          if inSeatPose and r.age>=8 and not r.poseRecovery then
            r.poseRecovery=true
            local ws=Game.GetWorkspotSystem()
            if ws:IsActorInWorkspot(s.npc) then ws:StopNpcInWorkspot(s.npc) end
          end
          if r.age>=20 then
            trace.write("ride.exitFailed","seat free, vehicle pose still active")
            return false,false,"Движок не завершил выход из машины. Сопровождение приостановлено."
          end
          return true
        end
        weaponSnapshot(s.npc,"afterExit")
        identitySnapshot(s.npc,"afterExit")
        trace.write("ride.exitConfirmed",tostring(r.id.hash).." seat free, vehicle pose cleared")
      end
      M.cancel(s); return false, true
    end
    if not r.exiting then
      cancelCommand(vehicle:GetAIComponent(), r.driveCommand)
      r.driveCommand = nil
      identitySnapshot(s.npc,"beforeExit")
      local cmd=seatCommand(vehicle,r.slot,"AIUnmountCommand")
      if cmd and s.ai:SendCommand(cmd) then r.exitCommand=cmd end
      r.exiting = r.exitCommand~=nil or requestExit(s.npc,vehicle,false)
      trace.write("ride.exit",r.exitCommand and "AIUnmountCommand accepted" or "facility")
      r.age = 0
      if not r.exiting then
        -- Keep the seat until the facility confirms the unmount, including on retry.
        trace.write("ride.exitPending","unmount rejected; retry scheduled")
        r.exiting=true
      end
    elseif r.age > 8 and not r.exitRecovery and math.abs(vehicle:GetCurrentSpeed()) <= 1 then
      r.exitRecovery = true
      cancelCommand(s.ai,r.exitCommand)
      r.exitCommand=nil
      requestExit(s.npc,vehicle,false)
    elseif r.age>15 and r.exitRecovery and not r.instantExit and math.abs(vehicle:GetCurrentSpeed())<=1 then
      r.instantExit=true
      requestExit(s.npc,vehicle,true)
    elseif r.instantExit and r.age>22 then
      trace.write("ride.exitFailed","seat still occupied")
      return false,false,"Спутник остался в кресле. Сопровождение приостановлено."
    end
    return true
  end
  if not seated and (r.seated or r.lastSlotReport) and not EntityID.IsDefined(info.parentId) and math.abs(vehicle:GetCurrentSpeed())>1 then
    if not r.movingSeatLost then trace.write("ride.seatLostMoving",tostring(r.slot)) end
    r.movingSeatLost=true
    return true
  end
  if seated then r.movingSeatLost=nil end
  if not seated and r.seated and together and not EntityID.IsDefined(info.parentId) then
    r.lostSeatAge=(r.lostSeatAge or 0)+seconds
    if r.lostSeatAge<=3 then return true end
    if (not r.reboarded or (r.asDriver and r.escape)) and math.abs(vehicle:GetCurrentSpeed())<=1 and vehicleDistance(s.npc,vehicle)<=6 and available(vehicle,r.slot) then
      local cmd=seatCommand(vehicle,r.slot,"AIMountCommand")
      if cmd and s.ai:SendCommand(cmd) then
        r.reboarded,r.seated,r.age,r.seatCommand=true,false,0,cmd
        r.directTried,r.confirmUntil,r.approach,r.lostSeatAge=nil,nil,nil,nil
        cancelCommand(vehicle:GetAIComponent(),r.driveCommand)
        r.driveCommand,r.routeEnded,r.retryDrive=nil,nil,nil
        trace.write("ride.reboard",tostring(r.slot))
        return true
      end
    end
  elseif seated then r.lostSeatAge=nil end
  if not seated then
    local gap=vehicleDistance(s.npc,vehicle)
    local speed=math.abs(vehicle:GetCurrentSpeed())
    local commandState=r.seatCommand and s.ai:GetCommandState(r.seatCommand)
    local state=tostring(commandState or "none")
    local details=string.format("slot=%s distance=%.1fm speed=%.1f state=%s",tostring(r.slot),gap,speed,state)
    if state~=r.lastBoardState then trace.write("ride.boardState",details); r.lastBoardState=state end
    -- Leave an active mount command in control while the passenger walks to the door
    -- and during the door animation. Being close to the car is not a failure.
    local pending = commandState and (commandState==AICommandState.Executing or commandState==AICommandState.Enqueued)
    if pending and not r.asDriver and not r.approach and not r.directTried then
      if not r.boardGap or gap<=r.boardGap-0.5 then
        r.boardGap,r.boardProgressAt=gap,r.age
      end
      if r.age-r.boardProgressAt<8 and r.age<30 then return true end
      trace.write("ride.boardStalled",details)
    end
    if not r.seated and not EntityID.IsDefined(info.parentId) and not r.directTried and (r.age>=8 or (not r.asDriver and gap<=4 and r.age>=2)) and speed<=1 then
      local found,point=pcall(boardingPoint,vehicle,r.slot)
      local doorGap
      if found and point then
        local pos=s.npc:GetWorldPosition()
        doorGap=math.sqrt((pos.x-point.x)^2+(pos.y-point.y)^2+(pos.z-point.z)^2)
      end
      if doorGap and doorGap>1.3 and not r.doorAttempt then
        r.doorAttempt=true
        local ok,cmd=pcall(function()
          local move=NewObject("AIMoveToCommand")
          local wp=WorldPosition.new()
          WorldPosition.SetVector4(wp,point)
          local spec=AIPositionSpec.new()
          AIPositionSpec.SetWorldPosition(spec,wp)
          move.movementTarget,move.movementType=spec,moveMovementType.Walk
          move.desiredDistanceFromTarget,move.finishWhenDestinationReached=0.6,true
          return move
        end)
        if ok and cmd then
          cancelCommand(s.ai,r.seatCommand)
          r.seatCommand=nil
          if s.ai:SendCommand(cmd) then
            r.seatCommand,r.approach,r.doorUntil=cmd,true,r.age+12
            trace.write("ride.doorApproach",details.." doorDistance="..tostring(doorGap))
            return true
          end
        end
      end
      if r.doorUntil and doorGap and doorGap>1.3 and r.age<r.doorUntil
          and (commandState==AICommandState.Executing or commandState==AICommandState.Enqueued) then return true end
      if gap>6 and not r.approach then
        local cmd=NewObject("AIFollowTargetCommand")
        if cmd then
          cancelCommand(s.ai,r.seatCommand)
          cmd.target,cmd.desiredDistance,cmd.tolerance=vehicle,2.5,0.8
          cmd.movementType,cmd.teleport,cmd.stopWhenDestinationReached=moveMovementType.Walk,false,true
          r.approach=true
          r.seatCommand=nil
          if s.ai:SendCommand(cmd) then r.seatCommand=cmd end
          trace.write("ride.approach",details.." accepted="..tostring(r.seatCommand~=nil))
        end
      elseif gap<=6 then
        r.directTried=true
        cancelCommand(s.ai,r.seatCommand)
        r.seatCommand=nil
        vehicle:GetAIComponent():ReleaseSeatReservedBy(s.entityID)
        local slot = r.slot
        if not r.asDriver and not available(vehicle,slot) then slot=passengerSlot(vehicle) end
        if slot and available(vehicle,slot) then
          local evt=NewObject("gameMountAIEvent")
          local data=NewObject("gameMountEventData")
          if evt and data then
            data.slotName,data.mountParentEntityId=slot,r.id
            data.isInstant,data.ignoreHLS=false,true
            evt.name,evt.data=CName.new("Mount"),data
            s.npc:QueueEvent(evt)
            r.slot,r.confirmUntil,r.mountEventAge=slot,r.age+12,r.age
          end
        end
        trace.write("ride.animatedMount",details.." requested="..tostring(r.confirmUntil~=nil))
      end
    end
    local atDoor = not r.asDriver and r.mountEventAge and r.age-r.mountEventAge>=5 and gap<=3
    if r.confirmUntil and (atDoor or r.age>r.confirmUntil) and not r.finalBoard and speed<=1 and gap<=6
        and not EntityID.IsDefined(info.parentId) and available(vehicle,r.slot) then
      r.finalBoard=true
      local cmd=seatCommand(vehicle,r.slot,"AIMountCommand")
      if cmd and s.ai:SendCommand(cmd) then
        r.seatCommand,r.confirmUntil=cmd,r.age+12
        trace.write("ride.retryMount",details)
        return true
      end
    end
    if r.seated or EntityID.IsDefined(info.parentId) or (not r.seatCommand and not r.confirmUntil)
        or r.age > (r.confirmUntil or (r.approach and 28 or 15)) then
      trace.write("ride.boardEnded","seated=false age="..tostring(r.age).." "..details)
      M.cancel(s)
      return false, true
    end
    return true
  end
  if not r.seated and not vehiclePose(s.npc) then
    r.poseWait=(r.poseWait or 0)+seconds
    if r.poseWait>8 and math.abs(vehicle:GetCurrentSpeed())<=1 then
      trace.write("ride.poseMismatch",tostring(r.slot))
      requestExit(s.npc,vehicle,false)
      M.cancel(s)
      return false,true
    end
    return true
  end
  if not r.seated then
    r.seated, r.seatCommand, r.age = true, nil, 0
    weaponSnapshot(s.npc,"seated")
    trace.write("ride.seated", tostring(r.slot))
  end
  if (r.asDriver or r.waitForPlayer) and not together and r.age > 60 then M.cancel(s); return false, true end
  local combat=player.IsInCombat and player:IsInCombat()
  local api=require("interactions")
  local readCombat,npcCombat=pcall(api.inCombat,s.npc)
  local defending=(together and combat) or (r.hitUntil and r.age<=r.hitUntil) or (readCombat and npcCombat)
  if defending and r.age>=(r.nextFire or 0) then
    r.nextFire=r.age+2
    local ok,result=pcall(function()
      if not api.canFight(s.npc) then return "no combat AI" end
      local role=r.asDriver and "driver" or "passenger"
      local vs=Game.GetVehicleSystem()
      local allowed
      if r.asDriver then allowed=vs:CanDriverShootInCarChase(r.id)
      else allowed=vs:CanPassengersShootInCarChase(r.id) end
      local info=role.." chaseAllowed="..tostring(allowed)
      local enemy,via=vehicleEnemy(r,s.npc,player,api)
      if not enemy then closeCombatWindow(s,r); r.fireTarget=nil; return info.." no hostile target" end
      local id=enemy:GetEntityID().hash
      if r.aimId and r.aimId~=id then aimAt(s,r,nil) end
      local held,weapon=api.vehicleWeapon(s.npc,r.asDriver)
      if r.asDriver and not held then
        closeCombatWindow(s,r)
        r.fireTarget,r.fireAccepted=nil,nil
        if r.age>=(r.nextEquip or 0) then
          r.weaponRequest=api.prepareVehicleWeapon(s.npc,r,true)
          r.nextEquip=r.age+6
        end
        return info.." driving target="..tostring(id).." equip="..tostring(r.weaponRequest)
      end
      if r.fireTarget~=id or (held and held~=r.lastHeld) or
          (r.age>=(r.retryFireAt or 0) and (not r.fireAccepted or not api.inCombat(s.npc))) then
        local started=AIActionHelper.TryStartCombatWithTarget(s.npc,enemy)
        r.fireAccepted=started or api.threat(s.npc,enemy)
        r.fireVia=started and "native" or (r.fireAccepted and "tracker" or "rejected")
        if r.fireAccepted and not api.inCombat(s.npc) then
          NPCPuppet.ChangeHighLevelState(s.npc,gamedataNPCHighLevelState.Combat)
        end
        r.fireTarget,r.retryFireAt=id,r.age+6
      end
      r.lastHeld=held
      if r.fireAccepted and readCombat and npcCombat and not r.windowRequested
          and s.npc:GetStanceStateFromBlackboard()==gamedataNPCStanceState.Vehicle then
        if r.windowSupported==nil then
          local record=TweakDBInterface.GetVehicleRecord(vehicle:GetRecordID())
          local package=record and record:VehDataPackage()
          r.windowSupported=package and package:WindowsRollDown() or false
        end
        if r.windowSupported then
          NPCPuppet.ChangeStanceState(s.npc,gamedataNPCStanceState.VehicleWindow)
          r.windowRequested=true
          trace.write("ride.windowCombat",role.." requested target="..tostring(id))
        end
      end
      local atWindow=npcCombat==true and s.npc:GetStanceStateFromBlackboard()==gamedataNPCStanceState.VehicleWindow
      if not held and atWindow and (not r.windowEquipAttempted or r.age>=(r.nextEquip or 0)) then
        r.weaponRequest=api.prepareVehicleWeapon(s.npc,r,atWindow)
        r.windowEquipAttempted=atWindow
        r.nextEquip=r.age+6
      end
      if atWindow and r.fireAccepted and weapon and weapon:IsAttached() then
        local seen=Game.GetTargetingSystem():IsVisibleTarget(s.npc,enemy)
        local senses=not seen and s.npc:GetSensesComponent()
        local visible=seen or (senses and senses:IsAgentVisible(enemy))
        info=info.." visibility="..(seen and "targeting" or visible and "senses" or "unconfirmed")
        local trigger=weapon:GetCurrentTriggerMode()
        if visible and trigger then
          local ok=pcall(aimAt,s,r,enemy)
          local targeting=Game.GetTargetingSystem()
          local part=targeting:GetBestComponentOnTargetObject(weapon:GetWorldPosition(),weapon:GetWorldForward(),
            enemy,TargetComponentFilterType.Shooting)
          local pos=part and Matrix.GetTranslation(part:GetLocalToWorld())
          if not pos then
            local found,slot=AIActionHelper.GetTargetSlotPosition(enemy,CName.new("Head"))
            if found then pos=slot end
          end
          if not pos then return info.." aim=no target point target="..tostring(id) end
          if AIActionHelper.ShouldShootDirectlyAtTarget(s.npc,weapon,pos) then
            AIWeapon.Fire(s.npc,weapon,r.age,1.0,trigger:Type(),pos,enemy)
            trace.write("ride.fireRequest",role.." target="..tostring(id).." weapon="..held.." aim="..(part and "component" or "head"))
          else
            info=info.." aim=waiting bound="..tostring(ok and r.aimId==id)
          end
        end
      end
      info=info.." target="..tostring(id).." via="..via.." held="..(held or "unconfirmed").." equip="..(r.weaponRequest or "none")
      return info..(r.fireAccepted and " target accepted" or " target rejected").." viaCombat="..tostring(r.fireVia)
        .." npcCombat="..tostring(npcCombat).." windowsRollDown="..tostring(r.windowSupported)
        .." stance="..tostring(s.npc:GetStanceStateFromBlackboard())
    end)
    if result~=r.fireStatus then trace.write(ok and "ride.combat" or "ride.combatError",tostring(result));r.fireStatus=result end
  elseif not defending then
    closeCombatWindow(s,r)
    r.fireTarget,r.fireStatus,r.lastHeld,r.nextEquip,r.weaponRequest=nil,nil,nil,nil,nil
  end
  if r.asDriver and together then
    local ok,heat=pcall(function() return player:GetPreventionSystem():GetHeatStage() end)
    local stars=ok and (tonumber(tostring(heat):match("Heat_([0-5])")) or tonumber(heat))
    local escape=combat==true or (type(stars)=='number' and stars>0)
    local pin=not escape and marker() or nil
    local old=r.destination
    local moved=pin and (not old or (pin.x-old.x)^2+(pin.y-old.y)^2+(pin.z-old.z)^2>1)
    if moved or escape~=(r.escape==true) or r.routeStopping then
      if r.driveCommand then
        if not r.routeStopping then
          cancelCommand(vehicle:GetAIComponent(),r.driveCommand)
          r.routeStopping=true
        end
        local state=vehicle:GetAIComponent():GetCommandState(r.driveCommand)
        if state==AICommandState.Executing or state==AICommandState.Enqueued then return true end
      end
      if not escape then r.destination=pin end
      r.escape,r.driveCommand,r.routeEnded,r.routeStopping,r.retryDrive=escape,nil,nil,nil,nil
      if moved then trace.write("ride.waypoint",string.format("%.1f %.1f %.1f",pin.x,pin.y,pin.z)) end
      trace.write("ride.navigation",escape and "escape" or "waypoint")
    end
  end
  if r.escape and r.routeEnded and r.age>=(r.retryDrive or 0) then
    r.driveCommand,r.routeEnded=nil,nil
  end
  if (r.escape or r.destination) and together and not r.driveCommand and not r.routeEnded then
    if not driver(s.npc) then M.cancel(s); return false, true end
    local cmd
    if r.escape then
      cmd=NewObject("AIVehiclePanicCommand")
      cmd.allowSimplifiedMovement,cmd.ignoreTickets,cmd.useSpeedBasedLookupRange=true,true,true
      cmd.tryDriveAwayFromPlayer=false
    else
      cmd=NewObject("AIVehicleDriveToPointAutonomousCommand")
      cmd.targetPosition,cmd.minimumDistanceToTarget,cmd.maxSpeed=r.destination,6,12
      cmd.driveDownTheRoadIndefinitely=false
    end
    if not vehicle:GetAIComponent():SendCommand(cmd) then
      trace.write("ride.routeRejected",tostring(r.id.hash))
      r.routeEnded,r.retryDrive=true,r.age+4
      return true
    end
    r.driveCommand=cmd
    trace.write("ride.route",tostring(r.id.hash)..(r.escape and " native escape" or " maxSpeed=12"))
  elseif r.driveCommand and not r.routeEnded then
    local state = vehicle:GetAIComponent():GetCommandState(r.driveCommand)
    if state == AICommandState.Success or state == AICommandState.Failure or state == AICommandState.Interrupted or state == AICommandState.Cancelled then
      r.routeEnded,r.retryDrive=true,r.age+4
      trace.write("ride.routeEnd", tostring(state))
    end
  end
  return true
end

function M.update(s, player, seconds, stop)
  if not player.GetMountedVehicle then return end
  local ok, busy, ended, failure = pcall(update,s,player,seconds,stop)
  if ok then return busy, ended, failure end
  if s.rideError ~= tostring(busy) then trace.write("ride.error", tostring(busy)); s.rideError = tostring(busy) end
  if s.ride and s.ride.seated then return true end
  if s.ride then M.cancel(s); return false, true end
end
return M
