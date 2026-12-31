--!nonstrict
-- Headless [[service]] entry. Owns the ssh-agent process, ssh-add calls, and
-- the sessions file. Runs for the whole session. Other entries (widget.luau,
-- panel.luau) never call these functions directly — Luau VMs are isolated per
-- entry — they instead:
--   * read published data via noctalia.state.watch("status", ...)
--   * request actions by writing noctalia.state.set("command", {...})
--   * or drive it externally via:
--       noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all <event>
--
-- Security notes
--   * Every command that talks to the agent first checks that the socket is a
--     real socket (not a symlink) owned by the current user. This stops another
--     local user from planting a socket and collecting the keys we add.
--   * The default socket lives in $XDG_RUNTIME_DIR (mode 0700), not in /tmp.
--   * All values interpolated into shell commands go through shellQuote().

local agentRunning = false
local agentProblem = nil -- string describing why the socket can't be used, or nil
local warnedProblem = nil
local loadingKeys = false
local loadedKeys = {}
local sessions = {}
local sshVersion = "Loading..."
local isStartupPhase = true

local function trimmed(s)
	return (tostring(s or ""):match("^%s*(.-)%s*$"))
end

local function shellQuote(text)
	return "'" .. tostring(text or ""):gsub("'", "'\\''") .. "'"
end

-- Escape a literal string for use inside a POSIX extended regex (pkill -f).
local function eregEscape(text)
	return (tostring(text or ""):gsub("[%^%$%(%)%.%[%]%*%+%?%{%}%|\\]", "\\%0"))
end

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

-- ── Settings (shared across all of this plugin's entries via getConfig) ────

local function defaultSocketPath()
	local runtime = trimmed(noctalia.getenv("XDG_RUNTIME_DIR"))
	if runtime ~= "" then
		return runtime .. "/noctalia-ssh-agent.sock"
	end
	-- No per-user runtime dir: fall back to ~/.ssh, which must already be private.
	return noctalia.expandPath("~/.ssh/noctalia-ssh-agent.sock")
end

local function agentSocketPath()
	local v = trimmed(noctalia.getConfig("socket_path"))
	if v == "" then
		return defaultSocketPath()
	end
	return noctalia.expandPath(v)
end

local function sessionsFilePath()
	local v = trimmed(noctalia.getConfig("sessions_file"))
	if v == "" then
		return "~/.ssh/sessions.json"
	end
	return v
end

local function terminalCommand()
	return trimmed(noctalia.getConfig("terminal_command"))
end

local function showNotifications()
	local v = noctalia.getConfig("show_notifications")
	if v == nil then
		return true
	end
	return v == true
end

local function autoStartMode()
	local v = trimmed(noctalia.getConfig("auto_start_mode"))
	if v == "" then
		return "connect_existing"
	end
	return v
end

-- Extra ssh-add flags: key lifetime (-t, minutes in settings) and
-- per-use confirmation (-c).
local function addKeyOptions()
	local opts = {}
	local lifetime = math.floor(tonumber(noctalia.getConfig("key_lifetime")) or 0)
	if lifetime > 0 then
		table.insert(opts, "-t " .. tostring(lifetime * 60))
	end
	if noctalia.getConfig("confirm_key_use") == true then
		table.insert(opts, "-c")
	end
	return table.concat(opts, " ")
end

local function notifyInfo(title, msg)
	if showNotifications() then
		noctalia.notify(title, msg or "")
	end
end

local function notifyError(title, msg)
	noctalia.notifyError(title, msg or "")
end

-- ── Shell snippets ──────────────────────────────────────────────────────────

-- Locate a graphical askpass helper so ssh-add (passphrases) and ssh-agent
-- (-c confirmations) can prompt without a terminal.
local ASKPASS_PRELUDE = table.concat({
	"ASKPASS=${SSH_ASKPASS:-}",
	"if [ -z \"$ASKPASS\" ] || [ ! -x \"$ASKPASS\" ]; then",
	"  for p in /usr/bin/ksshaskpass /usr/bin/ssh-askpass /usr/lib/ssh/ssh-askpass /usr/libexec/openssh/ssh-askpass /usr/bin/lxqt-openssh-askpass; do",
	"    if [ -x \"$p\" ]; then ASKPASS=\"$p\"; break; fi",
	"  done",
	"fi",
	"if [ -n \"$ASKPASS\" ]; then",
	"  export SSH_ASKPASS=\"$ASKPASS\"",
	"  export SSH_ASKPASS_REQUIRE=prefer",
	"fi",
}, "\n")

-- Abort (exit 4) unless the socket is a real socket owned by us, then export
-- SSH_AUTH_SOCK for the rest of the script.
local function socketGuard(sock)
	return table.concat({
		"s=" .. shellQuote(sock),
		"if [ -L \"$s\" ] || [ ! -S \"$s\" ] || [ ! -O \"$s\" ]; then",
		"  echo \"Refusing to use $s: it is not a socket owned by you\" >&2",
		"  exit 4",
		"fi",
		"export SSH_AUTH_SOCK=\"$s\"",
	}, "\n")
end

-- Matches only processes whose argv[0] is ssh-agent and that listen on `sock`.
-- Anchoring on argv[0] keeps pkill from matching (and killing) the /bin/sh
-- that runs the pkill command itself.
local function agentProcessPattern(sock)
	return "^([^ ]*/)?ssh-agent .*-a " .. eregEscape(sock) .. "( |$)"
end

local function pkillAgentCommand(sock)
	return "pkill -u \"$(id -u)\" -f " .. shellQuote(agentProcessPattern(sock))
end

-- ── Publish state for widget.luau / panel.luau ─────────────────────────────

local function publishStatus()
	noctalia.state.set("status", {
		agent_running = agentRunning,
		agent_problem = agentProblem,
		socket_path = agentSocketPath(),
		loading_keys = loadingKeys,
		loaded_keys = loadedKeys,
		sessions = sessions,
		ssh_version = sshVersion,
	})
end

-- Show a yes/no zenity dialog; onYes runs on "OK", onNo (optional) otherwise.
local function confirmDialog(text, okLabel, cancelLabel, onYes, onNo)
	local cmd = "zenity --question --no-markup --title=" .. shellQuote("SSH Agent")
		.. " --text=" .. shellQuote(text)
		.. " --ok-label=" .. shellQuote(okLabel)
		.. " --cancel-label=" .. shellQuote(cancelLabel)
		.. " 2>/dev/null"
	noctalia.runAsync(cmd, function(res)
		if res.exitCode == 0 then
			onYes()
		elseif onNo then
			onNo()
		end
	end, 60000)
end

-- ── ssh-agent lifecycle ─────────────────────────────────────────────────────

local function extractVersionLine(output)
	for line in tostring(output or ""):gmatch("[^\r\n]+") do
		local l = trimmed(line)
		if l ~= "" then
			local lower = l:lower()
			if lower:sub(1, 6) ~= "usage:" and not lower:find("^unknown option") and not lower:find("^option requires an argument") then
				return l
			end
		end
	end
	return "Unknown"
end

local function getSshVersion()
	noctalia.runAsync(
		"if command -v ssh >/dev/null 2>&1; then ssh -V 2>&1; else echo 'Not installed'; fi",
		function(res)
			sshVersion = extractVersionLine(res.stdout ~= "" and res.stdout or res.stderr)
			publishStatus()
		end,
		5000
	)
end

-- Exit codes of the probe script.
local PROBE_LIVE = 0
local PROBE_FOREIGN = 4

local function checkAgentRunning(onDone)
	local sock = agentSocketPath()
	local script = table.concat({
		"s=" .. shellQuote(sock),
		"[ -e \"$s\" ] || [ -L \"$s\" ] || exit 3", -- absent
		"if [ -L \"$s\" ] || [ ! -S \"$s\" ] || [ ! -O \"$s\" ]; then exit 4; fi", -- not ours
		"SSH_AUTH_SOCK=\"$s\" ssh-add -l >/dev/null 2>&1",
		"[ $? -eq 2 ] && exit 5", -- stale socket, nothing listening
		"exit 0",
	}, "\n")

	noctalia.runAsync(script, function(res)
		agentRunning = res.exitCode == PROBE_LIVE
		if res.exitCode == PROBE_FOREIGN then
			agentProblem = sock .. " exists but is not a socket owned by you. Refusing to use it."
			if warnedProblem ~= agentProblem then
				warnedProblem = agentProblem
				notifyError("SSH Agent", agentProblem)
			end
		else
			agentProblem = nil
			warnedProblem = nil
		end
		publishStatus()
		if onDone then
			onDone()
		end
	end, 5000)
end

local function parseLoadedKeys(text, exitCode)
	text = tostring(text or "")
	if exitCode ~= 0 then
		loadedKeys = {}
		local noKeys = text:find("The agent has no identities") or text:find("The agent has no keys")
		if not noKeys and not isStartupPhase and trimmed(text) ~= "" then
			notifyError("SSH Agent", trimmed(text))
		end
		return
	end

	local keys = {}
	for line in text:gmatch("[^\r\n]+") do
		local l = trimmed(line)
		if l ~= "" then
			local bits, fingerprint, rest = l:match("^(%d+)%s+(%S+)%s+(.*)$")
			if bits then
				local name, ktype = rest:match("^(.-)%s+%(([^%)]+)%)$")
				if not name then
					name = rest
					ktype = ""
				end
				table.insert(keys, { bits = bits, fingerprint = fingerprint, name = name, type = ktype })
			end
		end
	end
	loadedKeys = keys
end

local function refreshLoadedKeys()
	if not agentRunning then
		loadingKeys = false
		loadedKeys = {}
		publishStatus()
		return
	end
	loadingKeys = true
	publishStatus()
	local cmd = socketGuard(agentSocketPath()) .. "\nssh-add -l 2>&1"
	noctalia.runAsync(cmd, function(res)
		loadingKeys = false
		parseLoadedKeys(res.stdout, res.exitCode)
		publishStatus()
	end, 8000)
end

local function refreshState(onDone)
	checkAgentRunning(function()
		refreshLoadedKeys()
		if onDone then
			onDone()
		end
	end)
end

local function startAgent(killPrevious)
	local startupAttempt = isStartupPhase
	local sock = agentSocketPath()
	local dir = sock:match("^(.*)/[^/]*$") or "."
	if dir == "" then
		dir = "/"
	end

	local lines = {
		"s=" .. shellQuote(sock),
		"if [ -L \"$s\" ] || { [ -e \"$s\" ] && { [ ! -S \"$s\" ] || [ ! -O \"$s\" ]; }; }; then",
		"  echo \"Refusing to use $s: it exists but is not a socket owned by you\" >&2",
		"  exit 4",
		"fi",
	}
	if killPrevious then
		table.insert(lines, pkillAgentCommand(sock) .. " 2>/dev/null")
		-- Give the old agent a moment to shut down and remove its socket.
		table.insert(lines, "i=0")
		table.insert(lines, "while [ -S \"$s\" ] && [ $i -lt 20 ]; do")
		table.insert(lines, "  SSH_AUTH_SOCK=\"$s\" ssh-add -l >/dev/null 2>&1")
		table.insert(lines, "  [ $? -eq 2 ] && break")
		table.insert(lines, "  sleep 0.1")
		table.insert(lines, "  i=$((i + 1))")
		table.insert(lines, "done")
	end
	table.insert(lines, "if [ -S \"$s\" ]; then")
	table.insert(lines, "  SSH_AUTH_SOCK=\"$s\" ssh-add -l >/dev/null 2>&1")
	table.insert(lines, "  if [ $? -ne 2 ]; then echo \"An SSH agent is already listening on $s\" >&2; exit 6; fi")
	table.insert(lines, "  rm -f \"$s\"") -- stale socket left behind by a crashed agent
	table.insert(lines, "fi")
	table.insert(lines, "mkdir -p -m 700 " .. shellQuote(dir))
	table.insert(lines, ASKPASS_PRELUDE)
	table.insert(lines, "ssh-agent -a \"$s\" >/dev/null")

	noctalia.runAsync(table.concat(lines, "\n"), function(res)
		local msg = trimmed(res.stderr ~= "" and res.stderr or res.stdout)
		if res.exitCode == 0 then
			if not startupAttempt then
				notifyInfo("SSH Agent", "Agent started")
			end
		elseif res.exitCode == 6 and startupAttempt then
			-- Raced with another agent at startup; just connect to it.
		elseif msg ~= "" then
			notifyError("SSH Agent", msg)
		else
			notifyError("SSH Agent", "Failed to start ssh-agent")
		end
		refreshState()
	end, 8000)
end

local function stopAgent()
	local sock = agentSocketPath()
	noctalia.runAsync(pkillAgentCommand(sock), function(res)
		if res.exitCode == 0 then
			notifyInfo("SSH Agent", "Agent stopped")
		elseif res.exitCode == 1 then
			notifyError("SSH Agent", "No ssh-agent listening on " .. sock .. " was found")
		else
			notifyError("SSH Agent", trimmed(res.stderr ~= "" and res.stderr or "Failed to stop ssh-agent"))
		end
		refreshState()
	end, 5000)
end

-- Asked at startup when auto_start_mode = "ask_each_time".
local function askAtStartup()
	if agentProblem then
		return -- already reported; never offer to reuse a foreign socket
	end
	local sock = agentSocketPath()
	if agentRunning then
		confirmDialog(
			"An SSH agent is already running on " .. sock .. ".\n\nReplace it with a new agent? Keys loaded in the current agent will be lost.",
			"Replace",
			"Keep existing",
			function()
				startAgent(true)
			end
		)
	else
		confirmDialog("No SSH agent is running on " .. sock .. ".\n\nStart one now?", "Start", "Not now", function()
			startAgent(false)
		end)
	end
end

-- ── Keys ─────────────────────────────────────────────────────────────────

local function requireAgent(title)
	if agentRunning then
		return true
	end
	notifyError(title, agentProblem or "The SSH agent is not running")
	return false
end

local function addKey(keyPath)
	local path = noctalia.expandPath(trimmed(keyPath))
	if path == "" or not requireAgent("Failed to Add Key") then
		return
	end
	local opts = addKeyOptions()
	local script = table.concat({
		socketGuard(agentSocketPath()),
		ASKPASS_PRELUDE,
		"ssh-add " .. (opts ~= "" and (opts .. " ") or "") .. "-- " .. shellQuote(path) .. " 2>&1",
	}, "\n")

	-- Long timeout: an askpass GUI prompt can sit open for a while.
	noctalia.runAsync(script, function(res)
		if res.exitCode == 0 then
			notifyInfo("SSH Key Added", path)
		else
			local msg = trimmed(res.stderr ~= "" and res.stderr or res.stdout)
			notifyError("Failed to Add Key", msg ~= "" and msg or path)
		end
		refreshLoadedKeys()
	end, 60000)
end

local function removeKey(keyName)
	local displayName = ""
	local fingerprint = ""

	if type(keyName) == "table" then
		displayName = trimmed(keyName.name or "")
		fingerprint = trimmed(keyName.fingerprint or "")
	else
		displayName = trimmed(keyName or "")
	end

	if fingerprint == "" then
		fingerprint = displayName
	end

	if fingerprint == "" or not requireAgent("Failed to Unload Key") then
		return
	end

	local cmd = table.concat({
		socketGuard(agentSocketPath()),
		"keys_file=$(mktemp)",
		"tmp=$(mktemp)",
		"trap 'rm -f \"$keys_file\" \"$tmp\"' EXIT INT HUP TERM",
		"ssh-add -L 2>/dev/null > \"$keys_file\"",
		"status=1",
		"while IFS= read -r public_key_line; do",
		"  [ -n \"$public_key_line\" ] || continue",
		"  current_fingerprint=$(printf '%s\\n' \"$public_key_line\" | ssh-keygen -lf - 2>/dev/null | awk '{print $2; exit}')",
		"  if [ \"$current_fingerprint\" = " .. shellQuote(fingerprint) .. " ]; then",
		"    printf '%s\\n' \"$public_key_line\" > \"$tmp\"",
		"    ssh-add -d \"$tmp\" 2>&1",
		"    status=$?",
		"    break",
		"  fi",
		"done < \"$keys_file\"",
		"exit $status",
	}, "\n")
	noctalia.runAsync(cmd, function(res)
		if res.exitCode == 0 then
			notifyInfo("SSH Key Unloaded", displayName ~= "" and displayName or fingerprint)
		else
			local msg = trimmed(res.stderr ~= "" and res.stderr or res.stdout)
			notifyError("Failed to Unload Key", msg ~= "" and msg or (displayName ~= "" and displayName or fingerprint))
		end
		refreshLoadedKeys()
	end, 8000)
end

local function removeAllKeys()
	if not requireAgent("Failed to Remove Keys") then
		return
	end
	local cmd = socketGuard(agentSocketPath()) .. "\nssh-add -D 2>&1"
	noctalia.runAsync(cmd, function(res)
		if res.exitCode == 0 then
			notifyInfo("SSH Agent", "All keys removed")
		else
			notifyError("Failed to Remove Keys", trimmed(res.stderr ~= "" and res.stderr or res.stdout))
		end
		refreshLoadedKeys()
	end, 8000)
end

-- ── Sessions ─────────────────────────────────────────────────────────────

-- ssh options that run local commands or pull in other config. Sessions using
-- them need an explicit confirmation before launch, because sessions.json is
-- the kind of file people copy between machines and share.
local COMMAND_OPTIONS = {
	proxycommand = true,
	localcommand = true,
	permitlocalcommand = true,
	knownhostscommand = true,
	include = true,
	match = true,
}

-- Short ssh options that take an argument, so bundled flags such as
-- `-voProxyCommand=...` or `-vFother_config` are still inspected correctly.
local SSH_ARG_OPTIONS = {
	B = true, b = true, c = true, D = true, E = true, e = true, I = true,
	i = true, J = true, L = true, l = true, m = true, O = true, P = true,
	p = true, Q = true, R = true, S = true, W = true, w = true,
}

local function riskyOption(args)
	local i = 1
	while i <= #args do
		local arg = args[i]
		if arg == "--" then
			break
		end
		if #arg > 1 and arg:sub(1, 1) == "-" and arg:sub(1, 2) ~= "--" then
			local j = 2
			while j <= #arg do
				local ch = arg:sub(j, j)
				if ch == "F" then
					return "-F (alternative config file)"
				elseif ch == "o" then
					local value = arg:sub(j + 1)
					if value == "" then
						value = args[i + 1] or ""
						i += 1
					end
					local keyword = (value:match("^%s*([%a]+)") or ""):lower()
					if COMMAND_OPTIONS[keyword] then
						return keyword
					end
					break -- the rest of the argument is the option value
				elseif SSH_ARG_OPTIONS[ch] then
					if j == #arg then
						i += 1 -- the option consumes the next argument
					end
					break
				else
					j += 1
				end
			end
		end
		i += 1
	end
	return nil
end

local function normalizeSession(raw)
	local port = trimmed(tostring((raw and raw.port) or "22"))
	if port == "" then
		port = "22"
	end
	return {
		name = trimmed(raw and raw.name),
		host = trimmed(raw and raw.host),
		user = trimmed(raw and raw.user),
		port = port,
		key_path = trimmed(raw and raw.key_path),
		extra_args = trimmed(raw and raw.extra_args),
	}
end

-- Returns an error message, or nil when the session is usable. Leading "-"
-- is rejected so a host/user can never be parsed by ssh as an option.
local function validateSession(session)
	if session.name == "" then
		return "Session name is required"
	end
	if session.host == "" then
		return "Host is required"
	end
	if session.host:find("^%-") or session.host:find("[%s@]") then
		return "Host must not start with '-' or contain spaces or '@' (put the user name in the User field)"
	end
	if session.user ~= "" and (session.user:find("^%-") or session.user:find("[%s@]")) then
		return "User must not start with '-' or contain spaces or '@'"
	end
	local portNum = tonumber(session.port)
	if not session.port:match("^%d+$") or not portNum or portNum < 1 or portNum > 65535 then
		return "Port must be a number between 1 and 65535"
	end
	return nil
end

local function launchSession(rawSession)
	if type(rawSession) ~= "table" then
		return
	end
	local session = normalizeSession(rawSession)
	local invalid = validateSession(session)
	if invalid then
		notifyError("Launch Failed", invalid)
		return
	end

	local destination = session.user ~= "" and (session.user .. "@" .. session.host) or session.host
	local keyPath = session.key_path ~= "" and noctalia.expandPath(session.key_path) or ""
	local extraArgs, parseErr = splitShellArgs(session.extra_args)
	if not extraArgs then
		notifyError("Launch Failed", parseErr or "Invalid SSH arguments")
		return
	end

	local sshArgs = { "ssh", "-p", session.port }
	if keyPath ~= "" then
		table.insert(sshArgs, "-i")
		table.insert(sshArgs, keyPath)
	end
	for _, arg in ipairs(extraArgs) do
		table.insert(sshArgs, arg)
	end
	table.insert(sshArgs, "--") -- everything after this is the destination
	table.insert(sshArgs, destination)

	local quotedArgs = {}
	for _, arg in ipairs(sshArgs) do
		table.insert(quotedArgs, shellQuote(arg))
	end
	local sshCmd = table.concat(quotedArgs, " ")

	-- Only hand the session our agent if it passed the ownership check.
	local wrapped = sshCmd
	if agentRunning then
		wrapped = "SSH_AUTH_SOCK=" .. shellQuote(agentSocketPath()) .. " " .. sshCmd
	end

	local function launch()
		local term = terminalCommand()
		if term ~= "" then
			local termArgs, termErr = splitShellArgs(term)
			if not termArgs then
				notifyError("Launch Failed", "Terminal command: " .. (termErr or "Invalid command"))
				return
			end
			local parts = {}
			for _, arg in ipairs(termArgs) do
				table.insert(parts, shellQuote(arg))
			end
			table.insert(parts, "-e")
			table.insert(parts, "sh")
			table.insert(parts, "-lc")
			table.insert(parts, shellQuote(wrapped))
			noctalia.runAsync(table.concat(parts, " "))
		elseif not noctalia.runInTerminal(wrapped) then
			notifyError("Launch Failed", "No terminal available to launch the session")
		end
	end

	local risky = riskyOption(extraArgs)
	if risky then
		confirmDialog(
			"The session '" .. session.name .. "' uses the ssh option " .. risky
				.. ", which can run commands on this computer.\n\nExtra arguments:\n" .. session.extra_args
				.. "\n\nLaunch it anyway?",
			"Launch",
			"Cancel",
			launch
		)
	else
		launch()
	end
end

local function writeSessions()
	local path = sessionsFilePath()
	local encoded = noctalia.json.encode(sessions, true)
	local expanded = noctalia.expandPath(path)
	local dir = expanded:match("^(.*)/[^/]*$")
	if dir and dir ~= "" then
		noctalia.mkdirAll(dir)
	end
	local ok, err = noctalia.writeFile(path, (encoded or "[]") .. "\n")
	if not ok then
		notifyError("Saved Sessions", err or "Failed to save sessions")
		return
	end
	-- Host names and users are not secrets, but nobody else needs to read them.
	noctalia.runAsync("chmod 600 " .. shellQuote(expanded))
end

local function upsertSession(raw)
	if type(raw) ~= "table" then
		return
	end
	local session = normalizeSession(raw)
	local invalid = validateSession(session)
	if invalid then
		notifyError("Saved Sessions", invalid)
		return
	end
	local _, parseErr = splitShellArgs(session.extra_args)
	if parseErr then
		notifyError("Saved Sessions", "Extra SSH args: " .. parseErr)
		return
	end

	local updated = {}
	local replaced = false
	for _, s in ipairs(sessions) do
		if s.name == session.name then
			table.insert(updated, session)
			replaced = true
		else
			table.insert(updated, s)
		end
	end
	if not replaced then
		table.insert(updated, session)
	end

	sessions = updated
	writeSessions()
	notifyInfo("Saved Sessions", "Stored '" .. session.name .. "'")
	publishStatus()
end

local function deleteSession(name)
	local n = trimmed(name)
	if n == "" then
		return
	end
	local updated = {}
	for _, s in ipairs(sessions) do
		if s.name ~= n then
			table.insert(updated, s)
		end
	end
	sessions = updated
	writeSessions()
	notifyInfo("Saved Sessions", "Deleted '" .. n .. "'")
	publishStatus()
end

local function loadSessionsFromDisk()
	local path = sessionsFilePath()
	local contents = noctalia.readFile(path)
	if not contents or trimmed(contents) == "" then
		sessions = {}
		publishStatus()
		return
	end

	local ok, decoded, err = pcall(noctalia.json.decode, trimmed(contents))
	local list = ok and not err and decoded or nil
	if type(list) == "table" and type(list.entries) == "table" then
		list = list.entries
	end
	if type(list) ~= "table" then
		sessions = {}
		if not isStartupPhase then
			notifyError("Saved Sessions", "Invalid JSON in sessions file")
		end
		publishStatus()
		return
	end

	local cleaned = {}
	for _, raw in ipairs(list) do
		if type(raw) == "table" then
			local s = normalizeSession(raw)
			if s.name ~= "" and s.host ~= "" then
				table.insert(cleaned, s)
			end
		end
	end
	sessions = cleaned
	publishStatus()
end

-- ── Cross-entry command channel ─────────────────────────────────────────────
-- widget.luau / panel.luau write here; each write includes a fresh `ts` so
-- repeat commands (e.g. clicking "refresh" twice) still trigger the watcher.

noctalia.state.watch("command", function(cmd)
	if type(cmd) ~= "table" or not cmd.action then
		return
	end
	local action = cmd.action
	if action == "refresh" then
		refreshState()
	elseif action == "start-agent" then
		startAgent(cmd.kill == true)
	elseif action == "stop-agent" then
		stopAgent()
	elseif action == "add-key" then
		addKey(cmd.path)
	elseif action == "remove-key" then
		removeKey({ name = cmd.name, fingerprint = cmd.fingerprint })
	elseif action == "remove-all-keys" then
		removeAllKeys()
	elseif action == "launch-session" then
		launchSession(cmd.session)
	elseif action == "upsert-session" then
		upsertSession(cmd.session)
	elseif action == "delete-session" then
		deleteSession(cmd.name)
	end
end)

-- ── External IPC ─────────────────────────────────────────────────────────
-- noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all refresh
-- noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all start-agent
-- noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all restart-agent
-- noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all stop-agent
-- noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all remove-all-keys

function onIpc(event, _payload)
	if event == "refresh" then
		refreshState()
	elseif event == "start-agent" then
		startAgent(false)
	elseif event == "restart-agent" then
		startAgent(true)
	elseif event == "stop-agent" then
		stopAgent()
	elseif event == "remove-all-keys" then
		removeAllKeys()
	end
end

-- Plugin-level settings changed (e.g. socket path edited in Settings).
function onConfigChanged()
	refreshState()
	loadSessionsFromDisk()
end

-- ── Startup ──────────────────────────────────────────────────────────────
-- The first update() tick waits for the agent probe to finish before deciding
-- whether to start an agent, so we never race the probe and spawn a second
-- one. After that the service settles into a slow background sync.

refreshState()
getSshVersion()
loadSessionsFromDisk()

local ticks = 0
noctalia.setUpdateInterval(500)

function update()
	ticks += 1
	if ticks == 1 then
		noctalia.setUpdateInterval(60000) -- background sync every minute thereafter
		checkAgentRunning(function()
			local mode = autoStartMode()
			if mode == "create_new" then
				startAgent(true)
			elseif mode == "ask_each_time" then
				askAtStartup()
			elseif not agentRunning and not agentProblem then
				startAgent(false)
			end
			isStartupPhase = false
		end)
	else
		refreshState()
	end
end
