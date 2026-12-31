--!nonstrict
-- Panel built from the declarative ui.* vocabulary. There's no native file
-- picker in the plugin API, so "Add Key" takes a typed path, or opens a
-- zenity file dialog ("Browse…") when the path field is empty.
--
-- Everything here is a thin client: it reads noctalia.state("status")
-- (published by service.luau) and requests actions by writing to the
-- "command" channel. It never touches ssh-agent/ssh-add directly.

local status = noctalia.state.get("status") or {}

local editing = false
local selectedSessionName = ""
local editName, editHost, editUser, editPort, editKeyPath, editExtraArgs = "", "", "", "22", "", ""
local addKeyPath = ""

local function sendCommand(action, extra)
	local cmd = extra or {}
	cmd.action = action
	cmd.ts = noctalia.nowMs()
	noctalia.state.set("command", cmd)
end

local function shellQuote(text)
	return "'" .. tostring(text or ""):gsub("'", "'\\''") .. "'"
end

local function clearForm()
	editing = false
	selectedSessionName = ""
	editName, editHost, editUser, editPort, editKeyPath, editExtraArgs = "", "", "", "22", "", ""
end

local function loadIntoForm(session)
	editing = true
	selectedSessionName = session.name or ""
	editName = session.name or ""
	editHost = session.host or ""
	editUser = session.user or ""
	editPort = tostring(session.port or "22")
	editKeyPath = session.key_path or ""
	editExtraArgs = session.extra_args or ""
end

local function render()
	-- 1. Build Loaded Keys list
	local keyRows = {}
	for _, key in ipairs(status.loaded_keys or {}) do
		table.insert(keyRows, ui.row({ gap = 8, align = "center" }, {
			ui.label({ text = key.name or "(unknown)", flexGrow = 1 }),
			ui.label({ text = key.type or "", color = "on_surface_variant", fontSize = 11 }),
			ui.button({
				glyph = "trash",
				variant = "ghost",
				controlSize = "sm",
				onClick = function()
					sendCommand("remove-key", { name = key.name, fingerprint = key.fingerprint })
				end,
			}),
		}))
	end
	if #keyRows == 0 then
		table.insert(keyRows, ui.label({ text = "No keys loaded", color = "on_surface_variant" }))
	end

	local children = {
		-- Header row
		ui.row({ align = "center", justify = "space_between", gap = 8 }, {
			ui.label({ text = "SSH Agent", fontSize = 16, fontWeight = "bold", color = "on_surface", flexGrow = 1 }),
			ui.label({
				text = status.agent_problem and "Unsafe socket" or (status.agent_running and "Running" or "Stopped"),
				color = status.agent_running and "primary" or "error",
			}),
			ui.button({
				glyph = status.agent_running and "player-stop" or "player-play",
				variant = "ghost",
				controlSize = "sm",
				onClick = "onToggleAgentClicked",
			}),
			ui.button({ glyph = "close", variant = "ghost", controlSize = "sm", onClick = "onCloseClicked" }),
		}),
	}

	if status.agent_problem then
		table.insert(children, ui.label({ text = status.agent_problem, color = "error", fontSize = 11 }))
	end

	table.insert(children, ui.separator({}))

	-- Loaded Keys Section
	table.insert(children, ui.column({ gap = 8, align = "stretch" }, {
		ui.row({ align = "center", justify = "space_between", gap = 8 }, {
			ui.label({ text = "Loaded Keys", fontWeight = "medium", color = "on_surface_variant", flexGrow = 1 }),
			ui.button({ glyph = "refresh", variant = "ghost", controlSize = "sm", onClick = "onRefreshClicked" }),
		}),
		ui.column({ gap = 4 }, keyRows),
		ui.row({ gap = 8, align = "center" }, {
			ui.input({
				key = "add_key_path",
				placeholder = "Path to private key…",
				value = addKeyPath,
				onChange = "onAddKeyPathChange",
				onSubmit = "onAddKeySubmit",
				flexGrow = 1
			}),
			ui.button({
				text = (not addKeyPath or addKeyPath == "") and "Browse…" or "Add Key",
				onClick = "onAddKeyClicked",
			}),
		}),
	}))

	-- Conditionally evaluate and load Saved Sessions
	local showSessionsConfig = noctalia.getConfig("show_saved_sessions")
	if showSessionsConfig == true or showSessionsConfig == "true" then
		local sessionRows = {}
		for _, s in ipairs(status.sessions or {}) do
			table.insert(sessionRows, ui.row({ gap = 4, align = "center" }, {
				ui.label({ text = s.name or "", fontWeight = "medium", flexGrow = 1 }),
				ui.label({ text = s.host or "", color = "on_surface_variant", fontSize = 11, flexGrow = 1 }),
				ui.button({
					glyph = "terminal", variant = "ghost", controlSize = "sm",
					onClick = function() sendCommand("launch-session", { session = s }) end,
				}),
				ui.button({
					glyph = "edit", variant = "ghost", controlSize = "sm",
					onClick = function() loadIntoForm(s); render() end,
				}),
				ui.button({
					glyph = "trash", variant = "ghost", controlSize = "sm",
					onClick = function() sendCommand("delete-session", { name = s.name }) end,
				}),
			}))
		end
		if #sessionRows == 0 then
			table.insert(sessionRows, ui.label({ text = "No saved sessions", color = "on_surface_variant" }))
		end

		table.insert(children, ui.separator({}))
		table.insert(children, ui.column({ gap = 8, align = "stretch" }, {
			ui.row({ align = "center", justify = "space_between", gap = 8 }, {
				ui.label({ text = "Saved Sessions", fontWeight = "medium", color = "on_surface_variant", flexGrow = 1 }),
				ui.button({ text = "New Session", glyph = "plus", variant = "ghost", controlSize = "sm", onClick = "onNewSessionClicked" }),
			}),
			-- Local box scroll for sessions
			ui.scroll({
				maxHeight = 180, 
				flexGrow = 0, 
				fill = "surface_container/0.4", 
				radius = 8,
				padding = 8,
			}, {
				ui.column({ gap = 4 }, sessionRows)
			}),
		}))
	end

	-- Editor Form Section
	if editing then
		table.insert(children, ui.separator({}))
		table.insert(children, ui.column({ gap = 8, align = "stretch" }, {
			ui.label({ text = selectedSessionName ~= "" and "Edit Session" or "New Session", fontWeight = "medium" }),
			ui.row({ gap = 8 }, {
				ui.input({ key = "name", placeholder = "Name", value = editName, onChange = "onNameChange", flexGrow = 1 }),
				ui.input({ key = "host", placeholder = "Host", value = editHost, onChange = "onHostChange", flexGrow = 1 }),
			}),
			ui.row({ gap = 8 }, {
				ui.input({ key = "user", placeholder = "User", value = editUser, onChange = "onUserChange", flexGrow = 1 }),
				ui.input({ key = "port", placeholder = "Port", value = editPort, onChange = "onPortChange", width = 80 }),
			}),
			ui.input({ key = "key_path", placeholder = "Key path", value = editKeyPath, onChange = "onKeyPathChange" }),
			ui.input({ key = "extra_args", placeholder = "Extra SSH args", value = editExtraArgs, onChange = "onExtraArgsChange" }),
			ui.row({ gap = 8, justify = "end" }, {
				ui.button({ text = "Cancel", variant = "secondary", onClick = "onCancelEdit" }),
				ui.button({ text = (selectedSessionName ~= "" and "Update Session" or "Save Session"), variant = "primary", glyph = "device-floppy", onClick = "onSaveSession" }),
			}),
		}))
	end

	-- Root layout: outer ui.scroll with flexGrow = 1 fills the host's fixed panel size.
	-- Note the { } wrapping the ui.column — ui.scroll expects a table of children!
	panel.render(ui.scroll({ 
		flexGrow = 1, 
	}, {
		ui.column({ 
			gap = 8, 
			align = "stretch",
			padding = 8,
		}, children)
	}))
end

function onOpen(_context)
	status = noctalia.state.get("status") or {}
	render()
end

noctalia.state.watch("status", function(value)
	status = value or {}
	render()
end)

function onNameChange(value)
	editName = value
end
function onHostChange(value)
	editHost = value
end
function onUserChange(value)
	editUser = value
end
function onPortChange(value)
	editPort = value
end
function onKeyPathChange(value)
	editKeyPath = value
end
function onExtraArgsChange(value)
	editExtraArgs = value
end
function onAddKeyPathChange(value)
	addKeyPath = value
end

function onNewSessionClicked()
	clearForm()
	editing = true
	render()
end

function onCancelEdit()
	clearForm()
	render()
end

-- Mirrors the service-side checks so a typo doesn't wipe the form.
local function formError()
	local name = editName:match("^%s*(.-)%s*$")
	local host = editHost:match("^%s*(.-)%s*$")
	local user = editUser:match("^%s*(.-)%s*$")
	local port = editPort:match("^%s*(.-)%s*$")
	if name == "" or host == "" then
		return "Session name and host are required"
	end
	if host:find("^%-") or host:find("[%s@]") then
		return "Host must not start with '-' or contain spaces or '@' (put the user name in the User field)"
	end
	if user ~= "" and (user:find("^%-") or user:find("[%s@]")) then
		return "User must not start with '-' or contain spaces or '@'"
	end
	local n = tonumber(port)
	if port ~= "" and (not port:match("^%d+$") or not n or n < 1 or n > 65535) then
		return "Port must be a number between 1 and 65535"
	end
	return nil
end

function onSaveSession()
	local err = formError()
	if err then
		noctalia.notifyError("Saved Sessions", err)
		return
	end
	sendCommand("upsert-session", {
		session = {
			name = editName,
			host = editHost,
			user = editUser,
			port = editPort,
			key_path = editKeyPath,
			extra_args = editExtraArgs,
		},
	})
	clearForm()
	render()
end

-- function onAddKeyClicked()
-- 	if addKeyPath ~= "" then
-- 		sendCommand("add-key", { path = addKeyPath })
-- 		addKeyPath = ""
-- 		render()
-- 	end
-- end

function onAddKeySubmit(value)
	addKeyPath = value
	if addKeyPath ~= "" then
		sendCommand("add-key", { path = addKeyPath })
		addKeyPath = ""
	end
	render()
end

function onRefreshClicked()
	sendCommand("refresh")
end

function onToggleAgentClicked()
	if status.agent_running then
		sendCommand("stop-agent")
	else
		sendCommand("start-agent", { kill = false })
	end
end

function onCloseClicked()
	panel.close()
end

local function openFileBrowser(callback)
    -- panel.close()  -- Close the panel before opening the file browser
	local defaultPath = noctalia.expandPath((noctalia.getConfig("default_key_browse_path") or "~/.ssh"))
	defaultPath = tostring(defaultPath or "")
	if defaultPath == "" then
		defaultPath = noctalia.expandPath("~/.ssh")
	end
	if defaultPath:sub(-1) ~= "/" then
		defaultPath = defaultPath .. "/"
	end

	local command = "zenity --file-selection --title=" .. shellQuote("Select SSH Private Key") .. " --filename=" .. shellQuote(defaultPath) .. " 2>/dev/null"

	noctalia.runAsync(command, function(res)
        local output = (res and res.stdout) or ""
        if res and res.exitCode == 0 and output ~= "" then
            callback((output:gsub("%s+$", "")))
        else
            callback(nil)
        end
    end, 60000)

    -- Reopen the panel after a short delay to ensure the file browser has closed
    -- if noctalia.getConfig("reopen_panel_on_key_add") then
    --     noctalia.runAsync("sleep 0.5 && noctalia msg panel-toggle martasskv5/ssh-agent:ssh-agent-panel", function() end)
    -- end
end

function onAddKeyClicked()
	if not addKeyPath or addKeyPath:match("^%s*$") then
		openFileBrowser(function(selectedPath)
			if selectedPath then
				addKeyPath = selectedPath
				onAddKeySubmit(selectedPath)
			end
		end)
	else
		onAddKeySubmit(addKeyPath)
	end
end

