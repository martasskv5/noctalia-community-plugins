--!nonstrict
-- Bar widget — a thin client of the [[service]] entry (service.luau owns all
-- the process/state logic).
--
-- v5 bar widgets don't support a custom multi-item right-click context menu
-- (there's no ui.* menu component), so actions map onto gestures instead:
--   left click   -> toggle the panel (start/stop agent, keys, sessions)
--   right click  -> quick refresh
--   middle click -> opens this plugin's settings (built-in host default)

local PLUGIN_PANEL = "martasskv5/ssh-agent:ssh-agent-panel"

local agentRunning = false
local agentProblem = nil
local loadedKeys = {}

local function render()
	if agentProblem then
		barWidget.setGlyph("key-off")
		barWidget.setGlyphColor("error")
		barWidget.setTooltip("Unsafe socket — " .. agentProblem)
		return
	end

	barWidget.setGlyph(agentRunning and "key" or "key-off")
	barWidget.setGlyphColor(agentRunning and "primary" or "on_surface_variant")

	local count = #loadedKeys
	local tooltip = agentRunning and "Running" or "Stopped"
	if count > 0 then
		tooltip = tooltip .. " — Keys: " .. count
	end
	barWidget.setTooltip(tooltip)
end

local function applyStatus(status)
	if type(status) == "table" then
		agentRunning = status.agent_running == true
		agentProblem = status.agent_problem
		loadedKeys = status.loaded_keys or {}
	end
	render()
end

applyStatus(noctalia.state.get("status"))
noctalia.state.watch("status", applyStatus)

function onClick()
	noctalia.togglePanel(PLUGIN_PANEL)
end

function onRightClick()
	noctalia.state.set("command", { action = "refresh", ts = noctalia.nowMs() })
end
