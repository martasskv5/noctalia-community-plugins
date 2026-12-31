--!nonstrict
-- NetBird panel: status, peer list and quick actions. Reads
-- noctalia.state("status") from service.luau and sends requests through
-- noctalia.state("command").
--
-- Noctalia v5 port of Cleboost's NetBird plugin (MIT).

local currentStatus = nil
local searchQuery = ""
local panelOpenCount = 0  -- increments every open to force scroll remount

local COLOR_CONNECTED  = "#4ade80"
local COLOR_P2P        = "#4ade80"
local COLOR_RELAYED    = "#f59e0b"
local COLOR_CONNECTING = "#60a5fa"
local COLOR_IDLE       = "#ef4444"
local COLOR_ERROR      = "#ef4444"
local COLOR_OK         = "#4ade80"

local function peerGlyph(peer)
  if peer.status == "Connected" then
    return peer.connectionType == "P2P" and "arrow-big-right-lines" or "arrow-big-right"
  elseif peer.status == "Connecting" then
    return "loader"
  else
    return "circle-x"
  end
end

local function peerColor(peer)
  if peer.status == "Connected" then
    return peer.connectionType == "P2P" and COLOR_P2P or COLOR_RELAYED
  elseif peer.status == "Connecting" then
    return COLOR_CONNECTING
  else
    return COLOR_IDLE
  end
end

local function sendCommand(action)
  noctalia.state.set("command", { action = action, ts = noctalia.nowMs() })
end

local function shellQuote(text)
  return "'" .. tostring(text or ""):gsub("'", "'\\''") .. "'"
end

-- Split a user-configured command line into argv tokens (shell-style quotes
-- and escapes) so every token can be quoted as data before shell use.
local function splitShellArgs(text)
  local args = {}
  local current = {}
  local quote = nil
  local escaped = false
  local argStarted = false
  local function pushCurrent()
    if argStarted then
      table.insert(args, table.concat(current))
      current = {}
      argStarted = false
    end
  end
  text = tostring(text or "")
  for i = 1, #text do
    local ch = text:sub(i, i)
    if escaped then
      table.insert(current, ch)
      argStarted = true
      escaped = false
    elseif quote then
      if ch == "\\" and quote == '"' then
        escaped = true
      elseif ch == quote then
        quote = nil
      else
        table.insert(current, ch)
        argStarted = true
      end
    else
      if ch:match("%s") then
        pushCurrent()
      elseif ch == "'" or ch == '"' then
        quote = ch
        argStarted = true
      elseif ch == "\\" then
        escaped = true
        argStarted = true
      else
        table.insert(current, ch)
        argStarted = true
      end
    end
  end
  if escaped then
    table.insert(current, "\\")
    argStarted = true
  end
  if quote then
    return nil, "Unterminated quoted argument"
  end
  pushCurrent()
  return args
end

-- Peer IPs come from the NetBird management server. Only accept plain
-- IPv4/IPv6 literals before putting them in a shell command.
local function validIp(ip)
  if type(ip) ~= "string" or ip == "" or #ip > 45 then
    return false
  end
  if ip:match("^%d+%.%d+%.%d+%.%d+$") then
    return true
  end
  return ip:find(":", 1, true) ~= nil and ip:match("^[%x:%.]+$") ~= nil
end

local function doPeerAction(peer, action)
  local ip = peer.ip
  if not validIp(ip) then
    noctalia.notifyError("NetBird", "Peer " .. tostring(peer.name or "?") .. " has no valid IP address")
    return
  end

  if action == "copy-ip" then
    noctalia.copyToClipboard(ip, "text/plain")
    noctalia.notify("NetBird", "Copied " .. ip)
  elseif action == "ssh" then
    local term = noctalia.getConfig("terminalCommand") or ""
    if type(term) ~= "string" then
      term = ""
    end
    local sshCmd = "ssh -- " .. shellQuote(ip)
    if term:match("^%s*$") == nil then
      local termArgs, termErr = splitShellArgs(term)
      if not termArgs then
        noctalia.notifyError("NetBird", "Terminal command: " .. tostring(termErr or "Invalid command"))
        return
      end
      local parts = {}
      for _, arg in ipairs(termArgs) do
        table.insert(parts, shellQuote(arg))
      end
      table.insert(parts, sshCmd)
      noctalia.runAsync(table.concat(parts, " "))
    else
      noctalia.runInTerminal(sshCmd)
    end
  elseif action == "ping" then
    local count = math.floor(tonumber(noctalia.getConfig("pingCount")) or 5)
    if count < 1 then
      count = 1
    elseif count > 100 then
      count = 100
    end
    noctalia.runInTerminal("ping -c " .. tostring(count) .. " " .. shellQuote(ip))
  end
end

local function renderPeerRow(peer, index)
  local defaultAction = noctalia.getConfig("defaultPeerAction") or "copy-ip"
  if defaultAction ~= "ssh" and defaultAction ~= "ping" then
    defaultAction = "copy-ip"
  end

  local subtitle = (peer.ip or "No IP")
  if peer.connectionType and peer.connectionType ~= "-" then
    subtitle = subtitle .. " · " .. peer.connectionType
  end
  if peer.latency and peer.latency > 0 then
    subtitle = subtitle .. " · " .. tostring(math.floor(peer.latency / 1000000)) .. " ms"
  end

  return ui.row({
    key = "peer-" .. tostring(index),
    gap = 8,
    align = "center",
    padding = 8,
    radius = 6,
  }, {
    ui.glyph({ name = peerGlyph(peer), size = 16, color = peerColor(peer) }),
    ui.column({
      flexGrow = 1,
      gap = 2,
      -- Clicking the peer name/IP runs the configured default action.
      onClick = function() doPeerAction(peer, defaultAction) end,
    }, {
      ui.label({ text = tostring(peer.name or "Unknown"), fontSize = 13, fontWeight = "bold", maxWidth = 260, maxLines = 1 }),
      ui.label({ text = subtitle, fontSize = 11, color = "on_surface/0.6", maxWidth = 260, maxLines = 1 }),
    }),
    ui.row({ gap = 4 }, {
      ui.button({
        glyph = "copy",
        glyphSize = 14,
        variant = "ghost",
        tooltip = "Copy IP",
        onClick = function() doPeerAction(peer, "copy-ip") end,
      }),
      ui.button({
        glyph = "terminal",
        glyphSize = 14,
        variant = "ghost",
        tooltip = "SSH",
        onClick = function() doPeerAction(peer, "ssh") end,
      }),
      ui.button({
        glyph = "activity",
        glyphSize = 14,
        variant = "ghost",
        tooltip = "Ping",
        onClick = function() doPeerAction(peer, "ping") end,
      }),
    }),
  })
end

local function renderPeers()
  if not currentStatus then
    return ui.label({ text = "Loading...", color = "on_surface/0.5" })
  end

  if not currentStatus.peers or #currentStatus.peers == 0 then
    return ui.label({ text = "No peers", color = "on_surface/0.5" })
  end

  local hideDisconnected = noctalia.getConfig("hideDisconnected") or false
  local peers = {}

  for i, peer in ipairs(currentStatus.peers) do
    local visible = not hideDisconnected or peer.status ~= "Idle"
    if visible then
      if searchQuery == "" then
        table.insert(peers, peer)
      else
        local q = string.lower(searchQuery)
        local name = string.lower(peer.name or "")
        local ip = string.lower(peer.ip or "")
        local conn = string.lower(peer.connectionType or "")
        if string.find(name, q, 1, true) or string.find(ip, q, 1, true) or string.find(conn, q, 1, true) then
          table.insert(peers, peer)
        end
      end
    end
  end

  if #peers == 0 then
    return ui.label({ text = "No peers match", color = "on_surface/0.5" })
  end

  local rows = {}
  for i, peer in ipairs(peers) do
    table.insert(rows, renderPeerRow(peer, i))
  end
  return ui.column({ gap = 4 }, rows)
end

local function renderStatusHeader()
  if not currentStatus then
    return ui.label({ text = "Loading..." })
  end

  if not currentStatus.installed then
    return ui.column({ gap = 12, align = "center" }, {
      ui.glyph({ name = "world-off", size = 48, color = COLOR_ERROR }),
      ui.label({ text = "NetBird not installed", fontSize = 16, fontWeight = "bold" }),
      ui.label({ text = "Ensure netbird is on PATH", color = "on_surface/0.6" }),
    })
  end

  local connected = currentStatus.daemonStatus == "Connected"
  local stateText = currentStatus.daemonStatus or "Unknown"

  local header = ui.row({ align = "center", justify = "space_between", padding = 8 }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = connected and "world" or "world-off", size = 20, color = connected and COLOR_CONNECTED or COLOR_ERROR }),
      ui.label({ text = stateText, fontSize = 16, fontWeight = "bold" }),
    }),
    ui.toggle({
      value = connected, -- documented prop name
      checked = connected,
      color = "primary",
      onChange = function(value)
        sendCommand(value == "true" and "up" or "down")
      end,
    }),
  })

  local details = {}

  if currentStatus.netbirdIp then
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "NetBird IP", color = "on_surface/0.7" }),
      ui.row({ gap = 8, align = "center" }, {
        ui.label({ text = currentStatus.netbirdIp, fontWeight = "medium" }),
        ui.button({
          glyph = "copy",
          glyphSize = 14,
          variant = "ghost",
          onClick = function()
            noctalia.copyToClipboard(currentStatus.netbirdIp, "text/plain")
            noctalia.notify("NetBird", "Copied IP")
          end,
        }),
      }),
    }))
  end

  if currentStatus.fqdn then
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "FQDN", color = "on_surface/0.7" }),
      ui.label({ text = currentStatus.fqdn, fontWeight = "medium" }),
    }))
  end

  if currentStatus.management then
    local mgmt = currentStatus.management
    local mgmtText = mgmt.connected and "Connected" or "Disconnected"
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "Management", color = "on_surface/0.7" }),
      ui.label({ text = mgmtText, color = mgmt.connected and COLOR_OK or COLOR_ERROR }),
    }))
  end

  if currentStatus.signal then
    local sig = currentStatus.signal
    local sigText = sig.connected and "Connected" or "Disconnected"
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "Signal", color = "on_surface/0.7" }),
      ui.label({ text = sigText, color = sig.connected and COLOR_OK or COLOR_ERROR }),
    }))
  end

  if currentStatus.relays then
    local r = currentStatus.relays
    local allOk = (r.available or 0) >= (r.total or 0)
    local relayText = string.format("%d/%d available", r.available or 0, r.total or 0)
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "Relays", color = "on_surface/0.7" }),
      ui.label({ text = relayText, color = allOk and COLOR_OK or COLOR_ERROR }),
    }))
  end

  if currentStatus.cliVersion and currentStatus.daemonVersion then
    local mismatch = currentStatus.cliVersion ~= currentStatus.daemonVersion
    table.insert(details, ui.row({ justify = "space_between" }, {
      ui.label({ text = "Version", color = "on_surface/0.7" }),
      ui.label({
        text = currentStatus.cliVersion .. " / " .. currentStatus.daemonVersion,
        color = mismatch and COLOR_RELAYED or "on_surface",
      }),
    }))
  end

  return ui.column({ gap = 12 }, {
    header,
    ui.separator(),
    ui.column({ gap = 8 }, details),
  })
end

local function render()
  -- key changes on every panel open → forces the reconciler to create a
  -- fresh native scroll control instead of reusing a stale one.
  panel.render(ui.scroll({
    key = "netbird-scroll-" .. tostring(panelOpenCount),
    -- maxHeight = 500,
    flexGrow = 1,
    fill = "surface/0.5", 
    radius = 12,
  }, {
    ui.column({
      gap = 6,
      padding = 6,
      align = "stretch",
    }, {
      renderStatusHeader(),
      ui.separator(),
      ui.row({ align = "center", justify = "space_between" }, {
        ui.label({ text = "Peers", fontSize = 14, fontWeight = "bold" }),
        ui.input({
          value = searchQuery,
          placeholder = "Search peers...",
          onChange = "onSearch",
          width = 160,
          controlSize = "sm",
        }),
      }),
      renderPeers(),
      ui.separator(),
      ui.row({ gap = 8, justify = "center" }, {
        ui.button({ text = "Admin Console", variant = "outline", onClick = "openAdmin" }),
        ui.button({ text = "Refresh", variant = "ghost", glyph = "refresh", onClick = "refreshStatus" }),
      }),
    })
  }))
end

function onOpen()
  panelOpenCount = panelOpenCount + 1
  currentStatus = noctalia.state.get("status") or {}
  render()
end

function onSearch(value)
  searchQuery = value
  render()
end

function openAdmin()
  local url = tostring(noctalia.getConfig("adminConsoleUrl") or ""):match("^%s*(.-)%s*$")
  if url == "" then
    url = "https://app.netbird.io/"
  end
  if not url:match("^https?://[^%s]+$") then
    noctalia.notifyError("NetBird", "Admin console URL must start with http:// or https://")
    return
  end
  noctalia.runAsync("xdg-open " .. shellQuote(url))
end

function refreshStatus()
  sendCommand("refresh")
end

noctalia.state.watch("status", function(value)
  currentStatus = value or {}
  render()
end)