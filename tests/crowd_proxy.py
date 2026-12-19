from pathlib import Path
from lupa import LuaRuntime

lua = LuaRuntime()
lua.globals().package.path = str(Path(__file__).resolve().parents[1] / "?.lua")
lua.execute("""
package.loaded.trace={write=function() end}
package.loaded.interactions={questReason=function() end}
local proxy=require("crowd_proxy")
local original,copy={hash=7},{hash=19}
local source={GetEntityID=function() return original end,IsCrowd=function() return true end,
  IsActive=function() return true end,IsDead=function() return false end,IsVendor=function() return false end,
  GetRecordID=function() return "Character.test" end,GetCurrentAppearanceName=function() return "casual" end,
  IsAttached=function() return true end}
local standin={GetEntityID=function() return copy end,IsActive=source.IsActive,IsAttached=source.IsAttached}
local active,present=nil,true
local creates,deletes=0,0
local sys={IsReady=function() return true end,GetEntity=function() return standin end,
  IsManaged=function(_,id) return id==copy end,
  CreateEntity=function(_,spec)
    assert(present and spec.alwaysSpawned and not spec.persistSpawn and spec.appearanceName=="casual")
    creates=creates+1; return copy
  end,
  DeleteEntity=function(_,id) assert(id==copy); deletes=deletes+1; return true end}
local player={GetEntityID=function() return {hash=1} end,IsInCombat=function() return false end,GetMountedVehicle=function() end,
  GetWorldPosition=function() return {x=2,y=3,z=4} end,GetWorldOrientation=function() return {} end,
  GetWorldForward=function() return {x=1,y=0} end}
Game={GetPlayer=function() return player end,GetDynamicEntitySystem=function() return sys end,
  GetSceneSystem=function() return {GetScriptInterface=function() return {IsEntityInScene=function() return false end,IsEntityInDialogue=function() return false end} end} end,
  FindEntityByID=function(id) if present and id==original then return source end end}
EntityID={IsDefined=function(id) return id==copy end}
NewObject=function() return {} end
Vector4={new=function() return {} end}
local comp={target=function() return active end,intent=function(npc) if npc==active then return 'follow' end end,
  act=function(_,id) assert(id==copy); active=standin end,release=function() active=nil end}
local function tick() return proxy.tick(1,comp,false) end
local item={entity=source,id="npc:7:Тест",name="Тест"}
assert(proxy.enabled); proxy.enabled=false
assert(not proxy.recruit(item,comp)); assert(creates==0)
proxy.enabled=true
local originalGame=Game
Game=setmetatable({}, {__index=function(_, member)
  if member=="GetDynamicEntitySystem" then error("not a GameInstance member") end
  return originalGame[member]
end})
assert(not proxy.readySystem() and not proxy.recruit(item,comp) and creates==0)
Game=originalGame
source.IsCrowd=function() return false end
source.GetRecord=function() return {IsCrowd=function() return true end} end
local tier, playerDialogue, npcDialogue = 2,false,false
PlayerPuppet={GetSceneTier=function() return tier end}
Game.GetSceneSystem=function() return {GetScriptInterface=function() return {
  IsEntityInScene=function(_,id) return id.hash==1 end,
  IsEntityInDialogue=function(_,id) return (id.hash==1 and playerDialogue) or (id.hash==7 and npcDialogue) end}
end} end
assert(select(2,proxy.recruit(item,comp))=="sceneBusy" and creates==0)
tier,playerDialogue=1,true
assert(select(2,proxy.recruit(item,comp))=="sceneBusy" and creates==0)
playerDialogue,npcDialogue=false,true
assert(select(2,proxy.recruit(item,comp))=="sceneBusy" and creates==0)
npcDialogue=false
assert(proxy.recruit(item,comp)); assert(creates==1 and not active)
proxy.recruit(item,comp); assert(creates==1)
assert(tick()==standin and proxy.sourceOfActiveCopy(original))
assert(active==standin and proxy.identity(standin).profile==item.id)
for i=1,8 do tick() end
assert(creates==1 and deletes==0 and active==standin)
active=nil; tick(); assert(deletes==1 and not proxy.identity(standin))
source.m_markAsQuest=true; assert(not proxy.recruit(item,comp) and creates==1)
""")
print("PASS: immediate consent, no duplicate request, original retains routine, release, quest exclusion")
