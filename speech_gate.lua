local trace = require("trace")
local M = {}
local activeLines, owner, mutedComponent = {}, nil, nil
local now = 0

local function entityKey(actor)
  local id = actor and actor:GetEntityID()
  if id then return tostring(id.hash) end
end

function M.owns(actor)
  return owner ~= nil and entityKey(actor) == owner
end

local graceUntil, heldActor
local eventActor
local function voicesetLines(actor, enabled)
  local evt = NewObject("entChangeVoicesetStateEvent")
  evt.enableVoicesetLines, evt.enableVoicesetGrunts = enabled, true
  actor:QueueEvent(evt)
end

function M.release()
  if owner then trace.write("speech.release", owner) end
  owner, graceUntil, heldActor = nil, nil, nil
  if eventActor then
    local ok, err = pcall(voicesetLines,eventActor,true)
    if not ok then trace.write("speech.restoreError", tostring(err)) end
    eventActor = nil
  end
  if mutedComponent then
    local ok, err = pcall(function() mutedComponent:Toggle(true) end)
    if not ok then trace.write("speech.restoreError", tostring(err)) end
    mutedComponent = nil
  end
end

function M.hold(actor)
  local key = entityKey(actor)
  if key == owner then graceUntil = nil; return end
  M.release()
  owner, heldActor = key, actor
  if not actor then return end
  trace.write("speech.hold", key)
  -- Codeware can enumerate components even when a template gives them custom names.
  local function mute(component, knownType)
    if component and (knownType or component:IsA("scnVoicesetComponent")) and component:IsEnabled() then
      component:Toggle(false)
      mutedComponent = component
      trace.write("speech.voiceset", key)
      return true
    end
  end
  local checked, muted = pcall(function() return mute(actor:FindComponentByType("scnVoicesetComponent"), true) end)
  if checked and muted then return end
  for _, name in ipairs({"voiceset", "voiceSetComponent"}) do
    local checked, muted = pcall(function() return mute(actor:FindComponentByName(name)) end)
    if checked and muted then return end
  end
  local ok, err = pcall(voicesetLines,actor,false)
  if ok then eventActor = actor end
  trace.write(ok and "speech.voicesetEvent" or "speech.voicesetUnavailable", key .. (ok and "" or " " .. tostring(err)))
end

function M.busy(actor)
  local key = entityKey(actor)
  for _, line in pairs(activeLines) do
    if line.actor == key then return true end
  end
  return false
end

function M.finish()
  if owner then graceUntil = now + 4 end
end

function M.detached(key)
  if owner == key then
    owner, graceUntil, heldActor, eventActor, mutedComponent = nil, nil, nil, nil, nil
  end
  for id, line in pairs(activeLines) do
    if line.actor == key then activeLines[id] = nil end
  end
end

function M.tick(dt)
  now = now + dt
  if graceUntil then
    local ok, scene = pcall(function() return Game.GetSceneSystem():GetScriptInterface():IsEntityInScene(heldActor:GetEntityID()) end)
    if now >= graceUntil or (ok and scene) then M.release() end
  end
  for id, line in pairs(activeLines) do
    if line.expires and line.expires <= now then activeLines[id] = nil end
  end
end

function M.reset()
  M.release()
  activeLines = {}
end

function M.install()
  local function register(tool, class, method, handler)
    local ok, err = pcall(tool, class, method, handler)
    if not ok then trace.write("speech.hookError", class .. "." .. method .. " " .. tostring(err)) end
  end
  local function lineKey(id)
    local ok, hash = pcall(function() return id.hash end)
    return tostring(ok and hash or id)
  end
  register(Observe, "BaseSubtitlesGameController", "ShowDialogLines", function(_, lines)
    for _, line in ipairs(lines or {}) do
      if line.speaker then
        local duration = tonumber(line.duration)
        activeLines[lineKey(line.id)] = {actor=entityKey(line.speaker),
          expires=duration and duration > 0 and now+duration+0.2 or nil}
      end
    end
  end)
  register(Observe, "BaseSubtitlesGameController", "HideDialogLinesByData", function(_, lines)
    for _, line in ipairs(lines or {}) do activeLines[lineKey(line.id)] = nil end
  end)
  register(Observe, "BaseSubtitlesGameController", "HideDialogLine", function(_, ids)
    for _, id in ipairs(ids or {}) do activeLines[lineKey(id)] = nil end
  end)
  local unpackArgs = table.unpack or unpack
  for _, class in ipairs({"GameObject", "ChatterHelper"}) do
    local returnsDelay = class == "GameObject"
    register(Override, class, "PlayVoiceOver", function(actor, ...)
      local n = select("#", ...)
      local args = {...}
      if owner and actor and entityKey(actor) == owner then
        trace.write("speech.blocked", owner)
        if returnsDelay then return DelayID.new() end
        return
      end
      return args[n](actor, unpackArgs(args,1,n-1))
    end)
  end
end
return M
