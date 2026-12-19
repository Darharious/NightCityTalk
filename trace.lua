local M = {}
local elapsed, sequence = 0, 0
local path, clockDb
function M.start(db)
  clockDb = db
  elapsed, sequence, path = 0, 0, nil
  for row in db:nrows([[SELECT strftime('%Y-%m-%d_%H-%M-%S','now','localtime') ||
      '_' || lower(hex(randomblob(6))) AS run]]) do
    path = "traces/" .. row.run .. "_companion.txt"
    return row.run
  end
end
function M.tick(dt)
  elapsed = elapsed + dt
end
function M.write(event, detail)
  sequence = sequence + 1
  local line = string.format("%05d +%.2fs %s %s", sequence, elapsed, event,
    (tostring(detail or ""):gsub("[\r\n\t]", " ")))
  if event == "turn.action" or event:match("^native%.") then
    pcall(function()
      for row in clockDb:nrows("SELECT strftime('%H:%M:%f','now','localtime') AS wall") do
        line = line .. " local=" .. row.wall
      end
    end)
  end
  local ok = pcall(function()
    local file = assert(io.open(path, "a"))
    local written = file:write(line, "\n")
    local closed = file:close()
    assert(written and closed)
  end)
  if not ok then print("[NightCityTalk] " .. line) end
end
return M
