local interactions=require("interactions")
local companion=require("companion")
local trace=require("trace")
local M={}
local panel,title,health,bar,details
local elapsed,lastError=0,nil

local function label(parent,size,color)
  local text=assert(NewObject("inkTextWidget"),"inkTextWidget unavailable")
  text:SetFontFamily([[base\gameplay\gui\fonts\raj\raj.inkfontfamily]],CName.new("Medium"))
  text:SetFontSize(size)
  text:SetTintColor(color)
  text:SetHAlign(inkEHorizontalAlign.Left)
  text:Reparent(parent)
  return text
end

function M.reset()
  if panel then pcall(function() panel:GetParentWidget():RemoveChild(panel) end) end
  panel,title,health,bar,details=nil,nil,nil,nil,nil
  elapsed,lastError=0,nil
end

local function create()
  local layer=Game.GetInkSystem():GetLayer(CName.new("inkHUDLayer"))
  local window=layer and layer:GetVirtualWindow()
  local root=window and window:GetWidget(0)
  if not root then return end
  local box=assert(NewObject("inkVerticalPanelWidget"),"inkVerticalPanelWidget unavailable")
  box:SetName(CName.new("NightCityTalkTarget"))
  box:SetAnchor(inkEAnchor.CenterLeft)
  box:SetAnchorPoint(0,0.5)
  box:SetMargin(60,0,0,60)
  box:SetFitToContent(true)
  local cyan=HDRColor.new({Red=0.37,Green=0.90,Blue=0.93,Alpha=1})
  title=label(box,34,cyan)
  health=label(box,24,cyan)
  bar=assert(NewObject("inkRectangleWidget"),"inkRectangleWidget unavailable")
  bar:SetHAlign(inkEHorizontalAlign.Left)
  bar:SetTintColor(cyan)
  bar:Reparent(box)
  details=label(box,17,HDRColor.new({Red=0.88,Green=0.90,Blue=0.92,Alpha=1}))
  box:Reparent(root)
  panel=box
  trace.write("hud.targetReady","inkHUDLayer")
end

local function draw(aimedId,describe,condition,radius,groundIds)
  local player=Game.GetPlayer()
  local board=player and player:GetPlayerStateMachineBlackboard()
  if not board or board:GetInt(Game.GetAllBlackboardDefs().PlayerStateMachine.Vision)~=1 then
    if panel then panel:SetVisible(false) end
    return
  end
  local _,npc=aimedId()
  if not npc or not player then if panel then panel:SetVisible(false) end; return end
  local a,b=npc:GetWorldPosition(),player:GetWorldPosition()
  if (a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2>radius^2 then
    if panel then panel:SetVisible(false) end
    return
  end
  if not panel then create(); if not panel then return end end
  title:SetText(describe(npc).name)
  local ok,hp=pcall(function() return Game.GetStatPoolsSystem():GetStatPoolValue(npc:GetEntityID(),gamedataStatPoolType.Health,true) end)
  local known=ok and type(hp)=="number" and hp>=0 and hp<=100
  health:SetText(known and string.format("Здоровье  %.0f%%",hp) or "Здоровье неизвестно")
  bar:SetVisible(known and hp>0)
  if known then bar:SetSize(2*hp,4) end
  local unavailable,down=condition(npc)
  local mode=companion.mode(npc)
  local blocked=unavailable or interactions.questReason(npc)
  local lines={}
  if blocked then lines[1]=blocked
  else
    local offer=interactions.observe(npc,down,false)
    if down then lines[#lines+1]=down end
    if not down then
      if mode=="inactive" and not companion.target() then lines[#lines+1]="Предложить сопровождение"
      elseif mode=="follow" then lines[#lines+1]="Попросить подождать · Отпустить"
      elseif mode=="wait" then lines[#lines+1]="Позвать за собой · Отпустить" end
    end
    if not down then table.insert(lines,1,"Поговорить") end
    if offer.weapon then lines[#lines+1]="Достать оружие" end
    if offer.drop then lines[#lines+1]="Бросить оружие" end
    if offer.balance and offer.balance>0 then lines[#lines+1]="Передать евродоллары" end
    if offer.truce then lines[#lines+1]="Предложить перемирие" end
    if offer.fight then lines[#lines+1]="Вызвать на бой с Ви" end
    if not down and (mode=="follow" or mode=="wait") then
      for _,id in pairs(groundIds or {}) do
        local obj=Game.FindEntityByID(id)
        if obj then
          local pos=obj:GetWorldPosition()
          if (a.x-pos.x)^2+(a.y-pos.y)^2+(a.z-pos.z)^2<=9 then
            local ok,available=pcall(function()
              if not obj:IsA("gameLootBag") and obj:GetItemObject() then return true end
              local listed,items=Game.GetTransactionSystem():GetItemList(obj)
              return listed and #items>0
            end)
            if ok and available then lines[#lines+1]="Подобрать предмет рядом"; break end
          end
        end
      end
      lines[#lines+1]="Попросить сесть в машину рядом"
      if interactions.inCombat(npc) then lines[#lines+1]="Спутник в бою"
      elseif companion.isDefending(npc) then lines[#lines+1]="Цель назначена"
      elseif interactions.canTryDefense(npc) then lines[#lines+1]="Попросить атаковать указанную цель" end
    end
  end
  details:SetText(table.concat(lines,"\n"))
  panel:SetVisible(true)
end

function M.update(dt,aimedId,describe,condition,radius,groundIds)
  elapsed=elapsed+dt
  if elapsed<0.4 then return end
  elapsed=0
  local ok,err=pcall(draw,aimedId,describe,condition,radius,groundIds)
  if not ok then
    if panel then pcall(function() panel:SetVisible(false) end) end
    if tostring(err)~=lastError then lastError=tostring(err); trace.write("hud.targetError",lastError) end
  else lastError=nil end
end
return M
