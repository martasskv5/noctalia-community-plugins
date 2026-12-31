--!nonstrict
-- Headless [[service]] entry: polls `netbird status --json`, publishes the
-- result on noctalia.state("status"), and runs `netbird up/down` on request.
-- The widget and panel send requests through noctalia.state("command").
--
-- Noctalia v5 port of Cleboost's NetBird plugin (MIT).

local status = {
  installed = false,
  daemonStatus = "unknown",
  netbirdIp = nil,
  netbirdIpRaw = nil,
  fqdn = nil,
  management = nil,
  signal = nil,
  relays = nil,
  peers = {},
  peerCount = { connected = 0, total = 0 },
  error = nil,
  cliVersion = nil,
  daemonVersion = nil,
}

local refreshing = false
local MIN_INTERVAL_MS = 1000

local function stripCidr(ip)
  if type(ip) ~= "string" then return ip end
  return string.match(ip, "^([^/]+)") or ip
end

local function parseStatusJson(raw)
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" then
    return false, "Failed to parse JSON"
  end

  local result = {
    installed = true,
    daemonStatus = data.daemonStatus or "unknown",
    netbirdIpRaw = data.netbirdIp or nil,
    netbirdIp = stripCidr(data.netbirdIp),
    fqdn = data.fqdn or nil,
    management = data.management or nil,
    signal = data.signal or nil,
    relays = data.relays or nil,
    peers = {},
    peerCount = { connected = 0, total = 0 },
    cliVersion = data.cliVersion or nil,
    daemonVersion = data.daemonVersion or nil,
  }

  local peersData = data.peers
  if type(peersData) == "table" then
    result.peerCount.connected = peersData.connected or 0
    result.peerCount.total = peersData.total or 0

    local details = peersData.details
    if type(details) == "table" then
      for _, peer in ipairs(details) do
        local p = {
          name = peer.fqdn or "Unknown",
          ip = stripCidr(peer.netbirdIp),
          connectionType = peer.connectionType or "-",
          status = peer.status or "Idle",
          fqdn = peer.fqdn or nil,
          relayAddress = peer.relayAddress or nil,
          transferReceived = peer.transferReceived or 0,
          transferSent = peer.transferSent or 0,
          latency = peer.latency or 0,
          networks = peer.networks,
        }
        table.insert(result.peers, p)
      end
    end
  end

  return true, result
end

local function publish()
  noctalia.state.set("status", status)
end

local function refresh()
  if refreshing then return end
  refreshing = true

  if not noctalia.commandExists("netbird") then
    status = {
      installed = false,
      daemonStatus = "unknown",
      netbirdIp = nil,
      netbirdIpRaw = nil,
      fqdn = nil,
      management = nil,
      signal = nil,
      relays = nil,
      peers = {},
      peerCount = { connected = 0, total = 0 },
      error = "NetBird not installed",
      cliVersion = nil,
      daemonVersion = nil,
    }
    publish()
    refreshing = false
    return
  end

  noctalia.runAsync("timeout 5 netbird status --json", function(result)
    refreshing = false

    if result.timedOut then
      status.daemonStatus = "daemon-down"
      status.error = "NetBird daemon not responding"
      publish()
      return
    end

    if result.exitCode ~= 0 then
      local err = (result.stderr and result.stderr ~= "") and result.stderr or "unknown error"
      if result.exitCode == 124 then
        status.daemonStatus = "daemon-down"
        status.error = "NetBird daemon not responding"
      else
        status.error = "Status check failed: " .. err
      end
      publish()
      return
    end

    local ok, parsed = parseStatusJson(result.stdout)
    if not ok then
      status.error = parsed
      publish()
      return
    end

    status = parsed
    status.error = nil
    publish()
  end, 8000)
end

-- Runs `netbird up` / `netbird down`, reports failures, then refreshes.
local function setConnected(up)
  local verb = up and "up" or "down"
  noctalia.runAsync("netbird " .. verb, function(result)
    if result.exitCode ~= 0 then
      local msg = (result.stderr and result.stderr ~= "") and result.stderr or result.stdout
      noctalia.notifyError("NetBird", "netbird " .. verb .. " failed: " .. tostring(msg or "unknown error"))
    end
    refreshing = false
    refresh()
  end, 60000)
end

local function handle(action)
  if action == "refresh" then
    refresh()
  elseif action == "up" then
    setConnected(true)
  elseif action == "down" then
    setConnected(false)
  elseif action == "toggle" then
    setConnected(status.daemonStatus ~= "Connected")
  end
end

function update()
  local interval = math.floor(tonumber(noctalia.getConfig("refreshInterval")) or 5000)
  if interval < MIN_INTERVAL_MS then
    interval = MIN_INTERVAL_MS
  end
  noctalia.setUpdateInterval(interval)
  refresh()
end

-- noctalia msg plugin martasskv5/netbird:service all <refresh|up|down|toggle>
function onIpc(cmd)
  handle(cmd)
end

-- Requests from widget.luau / panel.luau. Each carries a fresh `ts` so
-- repeated requests still fire the watcher.
noctalia.state.watch("command", function(cmd)
  if type(cmd) == "table" then
    handle(cmd.action)
  end
end)