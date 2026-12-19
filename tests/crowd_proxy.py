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
local standin={GetRecordID=source.GetRecordID,GetEntityID=function() return copy end,IsActive=source.IsActive,IsAttached=source.IsAttached}
local active,present=nil,true
local creates,deletes=0,0
source.GetWorldPosition=function() return 'source position' end
source.GetWorldOrientation=function() return 'source orientation' end
source.GetEntity=function() return {Destroy=function() assert(active==standin and present); present=false end} end
CName={new=function(v) return v end}
local sys={IsReady=function() return true end,GetEntity=function() return standin end,
  IsManaged=function(_,id) return id==copy end,
  CreateEntity=function(_,spec)
    assert(present and spec.alwaysSpawned and spec.persistSpawn and spec.position=='source position' and spec.orientation=='source orientation' and spec.appearanceName=="casual")
    creates=creates+1; return copy
  end,
  DeleteEntity=function(_,id) assert(id==copy); deletes=deletes+1; return true end}
sys.GetTagged=function() return {} end
sys.IsRestored=function() return true end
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
source.IsCharacterPolice=function() return false end
source.IsAggressive=function() return false end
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
assert(not present and active==standin and proxy.identity(standin).profile==item.id)
for i=1,8 do tick() end
assert(creates==1 and deletes==0 and active==standin)
active=nil; tick(); assert(deletes==1 and not proxy.identity(standin))
sys.IsRestored=function() return true end
sys.GetTaggedID=function(_,tag) assert(tag=='NightCityTalk_7'); return copy end
assert(proxy.restore({hash='7',profile=item.id,mode='follow'},nil))
assert(tick()==standin and creates==1 and proxy.identity(standin).name==item.name)
active=nil; tick(); assert(deletes==2)
present=true
comp.act=function() end
assert(proxy.recruit(item,comp)); tick(); tick()
assert(present and creates==2 and deletes==3)
sys.GetTaggedID=function() return nil end
TweakDBID={new=function(hash,len) assert(hash==5 and len==8); return "Character.test" end}
sys.CreateEntity=function(_,spec)
  assert(spec.recordID=="Character.test" and spec.appearanceName=="casual" and spec.persistState)
  creates=creates+1;return copy
end
comp.act=function(_,id) assert(id==copy);active=standin end
local row={hash='7',profile=item.id,mode='follow',template={hash=5,length=8,appearance="casual"}}
assert(proxy.restore(row,nil) and proxy.restore(row,nil) and creates==3)
assert(tick()==standin and proxy.identity(standin).profile==item.id)
local retired=false
sys.AssignTag=function(_,id,tag) assert(id==copy and tag=="NightCityTalk_RetiredBody"); retired=true end
sys.UnassignTag=function(_,id,tag) assert(id==copy and tag=="NightCityTalk_7") end
proxy.leaveBody(standin); assert(retired and not proxy.identity(standin))
proxy.shutdown();assert(deletes==3)
active=nil
source.IsCharacterPolice=function() return true end; assert(not proxy.recruit(item,comp) and creates==3)
source.IsCharacterPolice=function() return false end
source.m_markAsQuest=true; assert(not proxy.recruit(item,comp) and creates==3)
""")
print("PASS: immediate consent, no duplicate request, source retired after binding, release, quest exclusion")
