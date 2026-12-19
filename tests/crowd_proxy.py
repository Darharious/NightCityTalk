from pathlib import Path
from lupa import LuaRuntime

lua = LuaRuntime()
lua.globals().package.path = str(Path(__file__).resolve().parents[1] / "?.lua")
lua.execute("""
package.loaded.trace={write=function() end}
local proxy=require("crowd_proxy")
local original,copy={hash=7},{hash=19}
local source={GetEntityID=function() return original end,IsCrowd=function() return true end,
  IsActive=function() return true end,IsDead=function() return false end,IsVendor=function() return false end,
  GetRecordID=function() return "Character.test" end,GetCurrentAppearanceName=function() return "casual" end,
  IsAttached=function() return true end}
local standin={GetEntityID=function() return copy end,IsActive=source.IsActive,IsAttached=source.IsAttached}
local active,present=source,true
local creates,deletes=0,0
local sys={IsReady=function() return true end,GetEntity=function() return standin end,
  IsManaged=function(_,id) return id==copy end,
  CreateEntity=function(_,spec)
    assert(not present and spec.alwaysSpawned and not spec.persistSpawn and spec.appearanceName=="casual")
    creates=creates+1; return copy
  end,
  DeleteEntity=function(_,id) assert(id==copy); deletes=deletes+1; return true end}
local player={GetEntityID=function() return {hash=1} end,IsInCombat=function() return false end,GetMountedVehicle=function() end,
  GetWorldPosition=function() return {x=2,y=3,z=4} end,GetWorldOrientation=function() return {} end,
  GetWorldForward=function() return {x=1,y=0} end}
Game={GetPlayer=function() return player end,GetDynamicEntitySystem=function() return sys end,
  GetSceneSystem=function() return {GetScriptInterface=function() return {IsEntityInScene=function() return false end} end} end,
  FindEntityByID=function(id) if present and id==original then return source end end}
EntityID={IsDefined=function(id) return id==copy end}
NewObject=function() return {} end
Vector4={new=function() return {} end}
local comp={target=function() return active end,canReplaceOnDetach=function() return true end,
  act=function(_,id) assert(id==copy); active=standin end,release=function() active=nil end}
local function tick() return proxy.tick(1,comp,false) end
local item={entity=source,id="npc:7:Тест",name="Тест"}
proxy.enabled=true; proxy.arm(item); tick(); assert(creates==0)
proxy.detached(original,true); present=false; active=nil
for i=1,8 do tick() end
assert(creates==1 and active==standin and proxy.identity(standin).profile==item.id)
present=true; assert(tick() and deletes==1 and active==nil and not proxy.identity(standin))
active=source; proxy.arm(item); tick(); proxy.detached(original,false); active=nil; present=false
for i=1,8 do tick() end
assert(creates==1 and deletes==1)
""")
print("PASS: original retained, one transient copy, identity, handback, excluded detach")
