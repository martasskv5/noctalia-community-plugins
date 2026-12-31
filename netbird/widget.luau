--!nonstrict
-- NetBird bar widget. Reads noctalia.state("status") from service.luau.
--   left click  -> toggle the panel
--   right click -> connect / disconnect
--
-- Noctalia v5 port of Cleboost's NetBird plugin (MIT).

local currentStatus = nil

-- Semantic hex colors (guaranteed to work in ui.* trees)
local COLOR_CONNECTED = "#4ade80"   -- green
local COLOR_DEGRADED  = "#f59e0b"   -- amber/orange
local COLOR_ERROR     = "#ef4444"   -- red
local COLOR_OFF       = "#9ca3af"   -- gray

local function updateWidget()
  if not currentStatus then
    barWidget.render(ui.glyph({ name = "world", size = 16, color = "on_surface/0.4" }))
    return
  end

  -- `x or true` would ignore a `false` setting, so compare explicitly.
  local compact = noctalia.getConfig("compactMode") == true
  local showIp = noctalia.getConfig("showIpAddress") ~= false
  local showPeers = noctalia.getConfig("showPeerCount") ~= false

  if not currentStatus.installed then
    if compact then
      barWidget.render(ui.glyph({ name = "world-off", size = 16, color = COLOR_ERROR }))
    else
      barWidget.render(ui.row({ gap = 6, align = "center" }, {
        ui.glyph({ name = "world-off", size = 16, color = COLOR_ERROR }),
        ui.label({ text = "?", fontSize = 13 }),
      }))
    end
    return
  end

  local connected = currentStatus.daemonStatus == "Connected"
  local degraded = connected and (
    (currentStatus.management and not currentStatus.management.connected) or
    (currentStatus.signal and not currentStatus.signal.connected) or
    (currentStatus.relays and (currentStatus.relays.available or 0) < (currentStatus.relays.total or 0))
  )

  local glyph = connected and "world" or "world-off"
  local color = COLOR_OFF
  if connected then
    color = degraded and COLOR_DEGRADED or COLOR_CONNECTED
  end

  if compact then
    barWidget.render(ui.glyph({ name = glyph, size = 16, color = color }))
    return
  end

  local parts = {}
  if connected then
    if showIp and currentStatus.netbirdIp then
      table.insert(parts, currentStatus.netbirdIp)
    end
    if showPeers then
      local pc = currentStatus.peerCount or {}
      table.insert(parts, string.format("%d/%d", pc.connected or 0, pc.total or 0))
    end
  else
    table.insert(parts, currentStatus.daemonStatus or "Off")
  end

  local text = table.concat(parts, " · ")
  local container = barWidget.isVertical() and ui.column or ui.row

  local children = {
    ui.image({ path = "icons/netbird.svg", width = 16, height = 16 }),
  }
  if text ~= "" then
    table.insert(children, ui.label({ text = text, fontSize = 13, color = color }))
  end
  barWidget.render(container({ gap = 6, align = "center" }, children))
end

function update()
  currentStatus = noctalia.state.get("status")
  updateWidget()
end

function onClick()
  noctalia.togglePanel("martasskv5/netbird:panel")
end

function onRightClick()
  noctalia.state.set("command", { action = "toggle", ts = noctalia.nowMs() })
end

function onIpc(cmd)
  if cmd == "toggle" then
    noctalia.togglePanel("martasskv5/netbird:panel")
  end
end

noctalia.state.watch("status", function(value)
  currentStatus = value
  updateWidget()
end)