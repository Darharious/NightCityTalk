local M = {}
local trace = require("trace")

local function attempt(fn)
  local ok, value = pcall(fn)
  if ok then return value end
end

function M.isPolice(npc)
  return attempt(function() return npc:IsCharacterPolice() end) or
    attempt(function() return npc:GetAttitudeAgent():GetAttitudeGroup()==CName.new("police") end)
end

local scriptedCommands = {"AIMoveToCommand", "AIMoveOnSplineCommand", "AIAnimMoveOnSplineCommand",
  "AIPatrolCommand", "AIRotateToCommand", "AIUseWorkspotCommand"}
function M.questReason(npc, shopTalk, companionTalk)
  if not npc then return end
  local scenes = attempt(function() return Game.GetSceneSystem():GetScriptInterface() end)
  local inScene = attempt(function() return scenes:IsEntityInScene(npc:GetEntityID()) end)
  local ambientShop = false
  -- A recruited patrol officer can enter a background prevention scene during free roam.
  if companionTalk and inScene and not npc.m_markAsQuest and not shopTalk then
    shopTalk = M.isPolice(npc)
  end
  if shopTalk and scenes then
    local player = Game.GetPlayer()
    local playerDialogue = attempt(function() return scenes:IsEntityInDialogue(player:GetEntityID()) end)
    local npcDialogue = attempt(function() return scenes:IsEntityInDialogue(npc:GetEntityID()) end)
    if companionTalk then playerDialogue=false end
    if playerDialogue or npcDialogue then return "Идёт штатный диалог. Дождитесь его окончания." end
    local tier = attempt(function() return PlayerPuppet.GetSceneTier(player) end)
    local playerScene = attempt(function() return scenes:IsEntityInScene(player:GetEntityID()) end)
    -- Both clinic profiles can stay in a tier-2 scene between native conversations.
    local clinicTalk = shopTalk == "viktor" or shopTalk == "misty"
    ambientShop = playerDialogue == false and npcDialogue == false and
      (tier == 1 or (clinicTalk and tier == 2) or ((tier == nil or tier == 0) and playerScene == false))
    if inScene and not ambientShop then
      return "Персонаж занят игровой сценой. Дождитесь её окончания.", "tier=" .. tostring(tier) ..
        " playerScene=" .. tostring(playerScene)
    end
  end
  if not ambientShop and inScene then
    return "Персонаж занят игровой сценой. Дождитесь её окончания."
  end
  if not attempt(function() return npc.m_markAsQuest end) then return end
  local controller = attempt(function() return npc:GetAIControllerComponent() end)
  if not controller then return end
  for _, command in ipairs(scriptedCommands) do
    if not (ambientShop and command == "AIUseWorkspotCommand") and attempt(function() return controller:IsCommandActive(command) end) then
      return "Персонаж выполняет действие задания. Попробуйте позже."
    end
  end
end

function M.canFight(npc)
  return attempt(function()
    return npc:IsActive() and npc:GetTargetTrackerComponent() ~= nil and
      (attempt(function() return npc:IsAggressive() end) or RPGManager.HasStatFlag(npc, gamedataStatType.CanCloseCombat))
  end) == true
end


function M.inCombat(npc)
  return tostring(npc:GetHighLevelStateFromBlackboard()):match("%f[%a]Combat%f[%A]") ~= nil
end

function M.threat(npc, target)
  local own, other = npc:GetAttitudeAgent(), target:GetAttitudeAgent()
  if not own or not other then return false end
  if own:GetAttitudeTowards(other) ~= EAIAttitude.AIA_Hostile then
    own:SetAttitudeTowards(other, EAIAttitude.AIA_Hostile)
  end
  npc:GetTargetTrackerComponent():AddThreat(target, true, target:GetWorldPosition(), 1.0, 8.0, false)
  trace.write("combat.threat", tostring(npc:GetEntityID().hash) .. " target=" .. tostring(target:GetEntityID().hash))
  return true
end

local truces = {}

function M.endTruce(id)
  truces[tostring(id.hash)] = nil
end

function M.clearTruces()
  truces = {}
end

function M.hasTruce(npc)
  return truces[tostring(npc:GetEntityID().hash)] ~= nil
end

local function searching(npc)
  local state = tostring(npc:GetHighLevelStateFromBlackboard())
  local reaction = attempt(function() return tostring(npc:GetStimReactionComponent():GetReactionBehaviorName()) end) or ""
  return state:find("Alerted",1,true) or state:find("Combat",1,true)
    or reaction:lower():match("search") or reaction:lower():match("investigat") or reaction:lower():match("pursu") or reaction:lower():match("intruder")
end

local function canStandDown(npc, player)
  if TargetTrackingExtension.IsThreatInThreatList(npc, player, false, true) then return true end
  if M.inCombat(npc) then return false end
  local reaction = attempt(function() return npc:GetStimReactionComponent():GetActiveOrDesiredReactionData() end)
  local name = reaction and tostring(reaction.reactionBehaviorName):lower() or ""
  return searching(npc) ~= nil or name:find("investigat",1,true) ~= nil or name:find("search",1,true) ~= nil or name:find("intruder",1,true) ~= nil
end

local function stopPursuit(npc, player)
  local own, other = npc:GetAttitudeAgent(), player:GetAttitudeAgent()
  if own:GetAttitudeTowards(other) == EAIAttitude.AIA_Hostile then
    own:SetAttitudeTowards(other, EAIAttitude.AIA_Neutral)
  end
  local tracker = npc:GetTargetTrackerComponent()
  if TargetTrackingExtension.IsThreatInThreatList(npc, player, false, true) then
    attempt(function() tracker:SetThreatBeliefAccuracy(player, 0.0) end)
    tracker:RemoveThreat(tracker:MapThreat(player))
  end
  attempt(function()
    if TargetTrackingExtension.IsThreatInThreatList(player, npc, false, true) then
      local playerTracker = player:GetTargetTrackerComponent()
      playerTracker:RemoveThreat(playerTracker:MapThreat(npc))
    end
  end)
  local senses = attempt(function() return npc:GetSensesComponent() end)
  if senses and senses:GetDetection(player:GetEntityID()) > 0 then senses:ResetDetection(player:GetEntityID()) end
  local reaction = attempt(function() return npc:GetStimReactionComponent():GetActiveOrDesiredReactionData() end)
  local name = reaction and tostring(reaction.reactionBehaviorName):lower() or ""
  if searching(npc) or name:match("investigat") or name:match("search") or name:match("intruder") then
    local event = NewObject("AIEvent")
    event.name = "ExitReaction"
    npc:QueueEvent(event)
    NPCPuppet.ChangeHighLevelState(npc, gamedataNPCHighLevelState.Relaxed)
  end
  trace.write("truce.resetOnce", tostring(npc:GetEntityID().hash))
end

local firearms = {Wea_Handgun=true,Wea_Revolver=true,Wea_SubmachineGun=true,Wea_AssaultRifle=true,
  Wea_Rifle=true,Wea_PrecisionRifle=true,Wea_SniperRifle=true,Wea_Shotgun=true,Wea_ShotgunDual=true,
  Wea_LightMachineGun=true,Wea_HeavyMachineGun=true}
local function weaponKind(id)
  return attempt(function() return tostring(RPGManager.GetItemType(id)):match("Wea_[%w_]+") end)
end
local sidearms={Wea_Handgun=true,Wea_Revolver=true}
local pickedFirearms = {}
local function inventory(npc,ranged,preferred,driver)
  local read,listed,list=pcall(function() return Game.GetTransactionSystem():GetItemList(npc) end)
  if not read or not listed or not list then return nil,"inventory unavailable" end
  local first
  for _,data in ipairs(list) do
    local id=attempt(function() return data:GetID() end)
    local kind=id and weaponKind(id)
    if kind and kind~="Wea_Fists" and (not ranged or firearms[kind]) and (not driver or sidearms[kind]) then
      local weapon={id=id,kind=kind}
      if not preferred or ItemID.GetTDBID(id)==preferred then return weapon end
      first=first or weapon
    end
  end
  return first,ranged and "no firearm in inventory snapshot" or "no inventory weapon"
end

function M.inventorySidearm(npc)
  local weapon,reason=inventory(npc,true,nil,true)
  if weapon then return weapon.kind end
  if reason=="inventory unavailable" then return "инвентарь недоступен" end
  return "не обнаружен в текущем инвентаре"
end

local function equip(npc, weapon)
  local cmd = NewObject("AIEquipCommand")
  cmd.slotId, cmd.itemId = TweakDBID.new("AttachmentSlots.WeaponRight"), ItemID.GetTDBID(weapon.id)
  cmd.failIfItemNotFound = not weapon.fromLoadout
  if npc:GetAIControllerComponent():SendCommand(cmd) then return cmd end
end

function M.activeWeapon(npc)
  local weapon = attempt(function() return GameObject.GetActiveWeapon(npc) end)
  if not weapon then return end
  local loot = attempt(function()
    local drop = weapon:GetConnectedItemDrop()
    local item = drop and not drop:IsEmpty() and drop:GetItemObject()
    return item and item:GetEntityID().hash == weapon:GetEntityID().hash
  end)
  if not loot then return weapon end
end

function M.hasEquippedWeapon(npc)
  local held=M.activeWeapon(npc)
  local kind=held and attempt(function() return tostring(RPGManager.GetItemType(held:GetItemID())):match("Wea_%w+") end)
  return kind~=nil and kind~="Wea_Fists"
end

function M.vehicleWeapon(npc,driver)
  local function firearm(item)
    local kind=item and attempt(function() return weaponKind(item:GetItemID()) end)
    if firearms[kind] and (not driver or sidearms[kind]) then return kind end
  end
  local active=M.activeWeapon(npc)
  local kind=firearm(active)
  if kind then return "active "..kind,active end
  for _,slot in ipairs({"WeaponRight","WeaponLeft"}) do
    local item=attempt(function()
      return Game.GetTransactionSystem():GetItemInSlot(npc,TweakDBID.new("AttachmentSlots."..slot))
    end)
    kind=firearm(item)
    if kind then return slot.." "..kind,item end
  end
end

-- Some native loadouts keep the rifle in its body slot until combat starts.
local function carriedFirearm(npc,driver)
  local record=TweakDBInterface.GetCharacterRecord(npc:GetRecordID())
  local group=record and record:PrimaryEquipment()
  if not group then return nil,"no primary group" end
  local entries=AIActionTransactionSystem.CalculateEquipmentItems(npc,group,-1)
  local configured, fallback={},nil
  for _,entry in ipairs(entries) do
    local item=entry:Item()
    if item then
      configured[#configured+1]=tostring(item:GetID())
      if not fallback then
        local id=attempt(function() return ItemID.FromTDBID(item:GetID()) end)
        local kind=id and weaponKind(id)
        if firearms[kind] and (not driver or sidearms[kind]) then fallback={id=id,kind=kind,fromLoadout=true} end
      end
    end
    local slot=entry:OnBodySlot()
    if slot then
      local actual=Game.GetTransactionSystem():GetItemInSlot(npc,slot:GetID())
      local id=actual and actual:GetItemID()
      local kind=id and weaponKind(id)
      if firearms[kind] and (not driver or sidearms[kind]) then return {id=id,kind=kind},table.concat(configured,",") end
    end
  end
  return nil,table.concat(configured,","),fallback
end

function M.traceVehicleWeapon(npc,phase)
  local listed,reason=inventory(npc,true)
  local ok,carried,configured=pcall(carriedFirearm,npc)
  trace.write("ride.weaponSnapshot",phase.." actor="..tostring(npc:GetEntityID().hash)
    .." held="..(M.vehicleWeapon(npc) or "unconfirmed").." inventory="..(listed and listed.kind or reason)
    .." body="..(ok and carried and carried.kind or "unconfirmed")
    .." primary="..(ok and configured or "unavailable")
    ..(ok and "" or (" primaryError="..tostring(carried))))
end

function M.prepareVehicleWeapon(npc,ride,atWindow)
  local actor=npc.GetEntityID and tostring(npc:GetEntityID().hash)
  local driver=ride and ride.asDriver
  if ride and ride.equipCommand then
    local state=attempt(function() return npc:GetAIControllerComponent():GetCommandState(ride.equipCommand) end)
    if state and (state==AICommandState.Executing or state==AICommandState.Enqueued) then
      return "equip pending"
    end
    ride.equipCommand=nil
  end
  local function requestEquip(weapon)
    local command=equip(npc,weapon)
    if ride then ride.equipCommand=command end
    return command
  end
  local weapon,reason=inventory(npc,true,pickedFirearms[actor],driver)
  local fromBody=false
  if not weapon then
    local ok,carried,_,fallback=pcall(carriedFirearm,npc,driver)
    if not ok then return reason.."; body lookup failed: "..tostring(carried) end
    weapon=carried or (ride and fallback)
    fromBody=carried~=nil
  end
  if not weapon then return driver and "no driver sidearm found" or reason end
  if driver and weapon.fromLoadout and not ride.loadoutRequested then
    if not requestEquip(weapon) then return "driver loadout equip rejected "..weapon.kind end
    ride.loadoutRequested=true
    return "requested driver loadout "..weapon.kind
  end
  if atWindow and ride then
    local ts=Game.GetTransactionSystem()
    local hand=TweakDBID.new("AttachmentSlots.WeaponRight")
    if ts:GetItemInSlot(npc,hand) then
      if driver and requestEquip(weapon) then return "requested switch to "..weapon.kind end
      return "right hand occupied"
    end
    if ride.windowEquipResult then return ride.windowEquipResult end
    local accepted
    if fromBody then accepted=ts:ChangeItemToSlot(npc,hand,weapon.id)
    else accepted=ts:AddItemToSlot(npc,hand,weapon.id,true) end
    if not accepted and not driver and weapon.fromLoadout and ts:GetItemQuantity(npc,weapon.id)==0
        and not ride.loadoutGranted and ts:GiveItem(npc,weapon.id,1) then
      ride.loadoutGranted=true
      local record=ItemID.GetTDBID(weapon.id)
      local granted=inventory(npc,true,record)
      if granted and ItemID.GetTDBID(granted.id)==record and not ts:GetItemInSlot(npc,hand) then
        accepted=ts:AddItemToSlot(npc,hand,granted.id,true)
      end
    end
    ride.windowEquipResult=(accepted and "window slot accepted " or "window slot rejected ")..weapon.kind
    return ride.windowEquipResult
  end
  if weapon.fromLoadout and ride.loadoutRequested then return "awaiting loadout "..weapon.kind end
  if not requestEquip(weapon) then return "equip rejected "..weapon.kind end
  if weapon.fromLoadout then ride.loadoutRequested=true end
  return "requested "..(fromBody and "from body " or weapon.fromLoadout and "from loadout " or "")..weapon.kind
end

function M.canTryDefense(npc)
  if M.canFight(npc) then return true end
  return attempt(function()
    return npc:IsActive() and npc:GetTargetTrackerComponent() and (M.hasEquippedWeapon(npc) or inventory(npc)~=nil)
  end)==true
end

function M.drawForDefense(npc)
  if M.hasEquippedWeapon(npc) then return "already armed" end
  local weapon = inventory(npc)
  if not weapon then return "no inventory weapon" end
  return equip(npc,weapon) and ("requested " .. weapon.kind) or "equip rejected"
end

-- Compare the canonical money ID to the concrete stack, when one is present.
local function funds(npc, diagnostic)
  local ts, money = Game.GetTransactionSystem(), MarketSystem.Money()
  local direct = ts:GetItemQuantity(npc, money)
  local read, listed, entries = pcall(function() return ts:GetItemList(npc) end)
  local balance, transferId, stack = direct, money, nil
  if read and listed then
    for _, entry in ipairs(entries or {}) do
      local id = attempt(function()
        local candidate = entry:GetID()
        if ItemID.GetTDBID(candidate) == ItemID.GetTDBID(money) then return candidate end
      end)
      if id then
        stack = attempt(function() return ts:GetItemQuantity(npc, id) end)
        if stack and stack > balance then balance, transferId = stack, id end
      end
    end
  end
  if diagnostic then
    trace.write("money.balance", "id=" .. tostring(npc:GetEntityID().hash) .. " direct=" .. tostring(direct)
      .. " inventory=" .. (read and listed and tostring(#(entries or {})) or "unavailable")
      .. " stack=" .. tostring(stack) .. " player=" .. tostring(attempt(function() return ts:GetItemQuantity(Game.GetPlayer(), money) end)))
  end
  return balance, transferId
end

function M.addTestMoney(npc)
  local busy = M.questReason(npc)
  if busy then return busy end
  local before = funds(npc, false)
  local accepted = Game.GetTransactionSystem():GiveItem(npc, MarketSystem.Money(), 5)
  local after = funds(npc, false)
  trace.write("money.testDeposit", string.format("id=%s before=%d after=%d accepted=%s",
    tostring(npc:GetEntityID().hash), before, after, tostring(accepted)))
  return string.format("%s Баланс: %d → %d €$.",
    accepted and after == before+5 and "Добавлено 5 €$." or "Начисление 5 €$ не подтверждено.", before, after)
end

function M.observe(npc, down, diagnostic)
  local offer = {}
  local ok, balance = pcall(funds, npc, diagnostic~=false)
  if ok then offer.balance = balance else trace.write("money.readError", tostring(balance)) end
  offer.weapon = not down and inventory(npc)
  offer.fight = not down and M.canFight(npc)
  local facts = {"Личные евродоллары: " .. tostring(offer.balance or "неизвестно")}
  local held = M.activeWeapon(npc)
  offer.drop = held and attempt(function() return tostring(RPGManager.GetItemType(held:GetItemID())):match("Wea_%w+") end)
  if offer.drop and offer.drop ~= "Wea_Fists" then facts[#facts+1] = "доступно drop" else offer.drop = nil end
  offer.truce = not down and attempt(function()
    return canStandDown(npc, Game.GetPlayer())
  end)
  if offer.truce then facts[#facts+1] = "доступно truce" end
  if offer.balance and offer.balance > 0 then facts[#facts+1] = "доступно pay" end
  if offer.weapon then facts[#facts+1] = "доступно draw (" .. offer.weapon.kind .. ")" end
  if offer.fight then facts[#facts+1] = "доступно fight (против Ви)" end
  return offer, table.concat(facts, ", ")
end

function M.groundDrop(obj)
  if not obj then return end
  return attempt(function()
    if obj:IsA("gameItemDropObject") or obj:IsA("gameLootBag") then return obj end
    if obj:IsA("gameItemObject") or obj:IsA("ItemObject") then return obj:GetConnectedItemDrop() end
  end)
end

local function pickup(npc, drop, ts, turn)
  if not drop then return "Уточни, какой предмет подобрать." end
  local ground = Game.FindEntityByID(drop.id)
  if not ground then return "Этого предмета уже нет на месте." end
  local a,b = npc:GetWorldPosition(),ground:GetWorldPosition()
  if (a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2 > 9 then return "До предмета уже не дотянуться." end
  local before = ts:GetItemQuantity(npc,drop.item)
  local sourceCount
  local function take(method, fn)
    local detail = "turn=" .. tostring(turn) .. " method=" .. method .. " item=" .. drop.name ..
      " npcBefore=" .. tostring(before)
    trace.write("engine.call", detail)
    local ok, value = pcall(fn)
    trace.write("engine.return", detail .. " ok=" .. tostring(ok) .. " value=" .. tostring(value))
    if not ok then error(value) end
    return value
  end
  if drop.bag then
    sourceCount = ts:GetItemQuantity(ground,drop.item)
    if sourceCount < 1 then return "Этого предмета уже нет на месте." end
    if not take("TransferItem", function() return ts:TransferItem(ground,npc,drop.item,1) end) then return "Не получилось взять предмет из сумки." end
  else
    local object = ground:GetItemObject()
    if not object or object:GetEntityID().hash ~= drop.objectId.hash then return "Этого предмета уже нет на месте." end
    if not take("TakeItem", function() return ts:TakeItem(npc,object) end) then return "Не получилось подобрать предмет." end
  end
  trace.write("pickup.take", drop.key .. " " .. drop.name)
  return nil, {kind="pickup", drop=drop, sourceCount=sourceCount, before=before, age=0}
end

local function perform(action, item, turn)
  local npc, offer, player = item.entity, item.offer, Game.GetPlayer()
  if not offer or not npc:IsAttached() or not npc:IsActive() then return "Сейчас не могу, Ви." end
  local a,b = npc:GetWorldPosition(), player:GetWorldPosition()
  if (a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2 > 225 then return "Ви, ты слишком далеко." end
  local ts = Game.GetTransactionSystem()
  local index = action:match("^pickup:(%d+)$")
  if index then return pickup(npc,item.drops and item.drops[tonumber(index)],ts,turn) end
  local amount = tonumber(action:match("^pay:(%d+)$"))
  if amount then
    local before, money = funds(npc, false)
    if amount < 1 or amount > math.min(offer.balance or 0, before) then return "У меня столько нет, Ви." end
    local wallet = ts:GetItemQuantity(player, MarketSystem.Money())
    local sent = ts:TransferItem(npc, player, money, amount)
    trace.write("engine.return", "turn=" .. tostring(turn) .. " method=TransferItem amount=" .. amount .. " value=" .. tostring(sent))
    if not sent then return "Перевод не прошёл, Ви." end
    local after, received = funds(npc, false), ts:GetItemQuantity(player, MarketSystem.Money())
    trace.write("money.transfer", string.format("amount=%d npcDelta=%d playerDelta=%d turn=%s", amount, after-before, received-wallet, tostring(turn)))
    if after == before-amount and received == wallet+amount then return "Держи, Ви. " .. amount .. " евродолларов.", nil, amount end
    return "Проверь баланс, Ви. Подтверждения перевода пока нет."
  end
  if action == "drop" and offer.drop then
    local held = GameObject.GetActiveWeapon(npc)
    if held and tostring(RPGManager.GetItemType(held:GetItemID())):find(offer.drop,1,true) then
      npc:DropWeapons()
      return nil, {kind="drop", age=0}
    end
  elseif action == "truce" and offer.truce then
    local tracker, own, other = npc:GetTargetTrackerComponent(), npc:GetAttitudeAgent(), player:GetAttitudeAgent()
    if tracker and own and other and canStandDown(npc, player) then
      stopPursuit(npc, player)
      local id = npc:GetEntityID()
      local held = M.activeWeapon(npc)
      local disarm = held and tostring(RPGManager.GetItemType(held:GetItemID())):find("Wea_Fists",1,true) == nil
      if disarm then npc:DropWeapons() end
      truces[tostring(id.hash)] = id
      return nil, {kind="truce", entityID=id, disarm=disarm, age=0}
    end
  end
  if action == "draw" and offer.weapon and ts:GetItemQuantity(npc, offer.weapon.id) > 0 then
    local cmd = equip(npc, offer.weapon)
    if cmd then
      trace.write("equip.request", offer.weapon.kind)
      return nil, {kind="draw", record=cmd.itemId, age=0}
    end
  elseif action == "fight" and offer.fight and M.canFight(npc) then
    if M.threat(npc, player) then return nil, {kind="fight", age=0} end
  end
  return "Сейчас не получится, Ви."
end

function M.act(action, item, turn)
  local busy = M.questReason(item.entity)
  if busy then return busy end
  local ok, reply, check, paid = pcall(perform, action, item, turn)
  if ok then return reply, check, paid end
  trace.write("interaction.error", tostring(reply))
  return "Сейчас не получилось, Ви."
end
function M.confirm(check, npc)
  local ok, confirmed = pcall(function()
    if check.kind == "pickup" then
      local ground = Game.FindEntityByID(check.drop.id)
      check.after = Game.GetTransactionSystem():GetItemQuantity(npc,check.drop.item)
      if check.drop.bag then
        local ts = Game.GetTransactionSystem()
        return (not ground or ts:GetItemQuantity(ground,check.drop.item) < check.sourceCount)
          and check.after > check.before
      end
      local object = ground and ground:GetItemObject()
      return (not object or object:GetEntityID().hash ~= check.drop.objectId.hash or ground:IsEmpty())
        and check.after > check.before
    elseif check.kind == "attack_target" then
      local target = Game.FindEntityByID(check.target)
      return target and M.inCombat(npc) and TargetTrackingExtension.IsThreatInThreatList(npc, target, false, true)
    elseif check.kind == "drop" then
      local held = GameObject.GetActiveWeapon(npc)
      return not held or tostring(RPGManager.GetItemType(held:GetItemID())):find("Wea_Fists",1,true) ~= nil
    elseif check.kind == "truce" then
      local player = Game.GetPlayer()
      local held = M.activeWeapon(npc)
      local armed = held and not tostring(RPGManager.GetItemType(held:GetItemID())):find("Wea_Fists",1,true)
      local threat = TargetTrackingExtension.IsThreatInThreatList(npc, player, false, true)
      local hostile = npc:GetAttitudeAgent():GetAttitudeTowards(player:GetAttitudeAgent()) == EAIAttitude.AIA_Hostile
      local pursuit = searching(npc)
      check.observation = " armed=" .. tostring(armed == true) .. " threat=" .. tostring(threat)
        .. " hostile=" .. tostring(hostile) .. " searching=" .. tostring(not not pursuit)
      -- Confirmation only observes the result of the original request.
      return check.age >= 1 and M.hasTruce(npc) and not armed and not pursuit and not threat and not hostile
    end
    if check.kind == "fight" then
      return M.inCombat(npc) and TargetTrackingExtension.IsThreatInThreatList(npc, Game.GetPlayer(), false, true)
    end
    local obj = Game.GetTransactionSystem():GetItemInSlot(npc, TweakDBID.new("AttachmentSlots.WeaponRight"))
    return obj and ItemID.GetTDBID(obj:GetItemID()) == check.record
  end)
  if not ok then check.readError, confirmed = tostring(confirmed), nil end
  if confirmed or check.age >= (check.kind == "truce" and 10 or 5) then
    if confirmed and check.kind=="pickup" and firearms[weaponKind(check.drop.item)] then
      pickedFirearms[tostring(npc:GetEntityID().hash)]=ItemID.GetTDBID(check.drop.item)
    end
    if check.kind == "truce" then M.endTruce(npc:GetEntityID()) end
    trace.write("interaction.confirm", check.kind .. " observed=" .. tostring(confirmed == true) ..
      " turn=" .. tostring(check.turn) .. (check.drop and (" item=" .. check.drop.name ..
        " before=" .. tostring(check.before) .. " after=" .. tostring(check.after)) or "") ..
      (check.observation or "") .. (check.readError and " readError=" .. check.readError or ""))
    if check.kind == "pickup" then return confirmed and ("У меня в инвентаре: " .. check.drop.name .. ".") or "Не могу подтвердить подбор.", confirmed end
    if check.kind == "attack_target" then return confirmed and "Вступаю в бой." or "Не удалось вступить в бой.", confirmed end
    if check.kind == "drop" then return confirmed and "Всё, оружия в руках нет." or "Не получилось бросить оружие.", confirmed end
    if check.kind == "truce" then return confirmed and "Всё, я прекращаю бой с тобой." or "Пока не получается выйти из боя.", confirmed end
    if confirmed then return check.kind == "draw" and "Оружие в руке, Ви." or "Держись, Ви.", true end
    return check.kind == "draw" and "Не получается достать оружие, Ви." or "Пока без драки, Ви."
  end
end
return M
