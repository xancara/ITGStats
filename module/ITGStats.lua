-- ITGStats.lua -- drop-in Simply Love module streaming live session stats to the
--
-- For use with ITGStats extension v0.1.0+ on Twitch
--
-- Install: copy into Themes/Simply Love/Modules/, put your key in Save/itgstats.ini
-- (copy it from the extension config page), and add the stats host to
-- HttpAllowHosts in Save/Preferences.ini. Full guide: https://github.com/xancara/ITGStats/blob/main/module/README.md.
--
-- Requires ITGmania >= 1.2.0 and Simply Love >= 5.8.1.
-- 

local MODULE_VERSION = "0.2.0"
local PROTOCOL_VERSION = 1
-- New installs use Save/itgstats.ini; the legacy Save/TwitchStats.ini is still read so
-- streamers from before the rename keep working without re-copying anything. First match wins.
local INI_PATHS = { "Save/itgstats.ini", "Save/TwitchStats.ini" }
local PROGRESS_MIN_INTERVAL = 2.0 -- seconds
local MAX_QUEUE = 50 -- 
local MAX_QUEUED_DETAILS = 5 -- 

-- ------------------------------------------------------------------------
-- state (locals only; modules must not pollute the global namespace

local config = nil -- { apiKey, url, sendProgress, shareProfileNames, tournamentKey, machineId }
local initialized = false
local dormant = false

local ws = nil
local connected = false
local authFailures = 0
local lastOpenClock = nil -- when the socket last opened (rapid-cycle detection)
local quickFails = 0 -- consecutive closes within seconds of opening
local queue = {} -- { {t=<type>, body=<encoded frame>} ... }

local QUICK_FAIL_WINDOW = 5 -- seconds: a close this soon after open counts as a failure
local QUICK_FAIL_LIMIT = 10 -- consecutive quick failures before going dormant

local session = nil -- { id, startClock, playersKey, play, restartTotals }
local current = nil -- per-play state, see OnGameplayStart
local prevScreen, curScreen = "", ""
local lastProgressClock = -math.huge

local statusActor = nil -- BitmapText indicator on ScreenSelectMusic (set in InitCommand)

-- ------------------------------------------------------------------------
-- small helpers

local function Log(text)
	Trace("[ITGStats] " .. tostring(text))
end

local function Announce(text)
	SCREENMAN:SystemMessage("ITGStats: " .. tostring(text))
end

-- Every entry point is wrapped so a stats/network problem can never crash a screen.
local function Safely(fn)
	local ok, err = pcall(fn)
	if not ok then
		Log("error: " .. tostring(err))
	end
end

-- ITGmania Lua has no os library; the only clock is monotonic seconds since app
-- start. Envelope ts is therefore monotonic.
local function Clock()
	return GetTimeSinceStart()
end

local function Round(value, places)
	local mult = 10 ^ (places or 0)
	if value >= 0 then
		return math.floor(value * mult + 0.5) / mult
	end
	return math.ceil(value * mult - 0.5) / mult
end

local function Truncate(s, max)
	s = tostring(s or "")
	if #s > max then
		return s:sub(1, max)
	end
	return s
end

local function PlayerEnum(pn)
	return (pn == "P1") and PLAYER_1 or PLAYER_2
end

-- "P1"/"P2" for each joined side (pattern: SL-OnlineHelpers GetMachineState)
local function JoinedPlayers()
	local list = {}
	for _, player in ipairs(GAMESTATE:GetHumanPlayers()) do
		list[#list + 1] = ToEnumShortString(player)
	end
	return list
end

-- True when this side's attempt is being played by autoplay (engine plays the chart to
-- be observed) rather than a human. The controller is per-ATTEMPT, so this is read on
-- every gameplay start and is authoritative at completion (RESEARCH.md 8c;
-- SL-Helpers.lua:588 IsAutoplay). PlayerController_{Human,Autoplay,Cpu}; only Autoplay
-- counts as "not a genuine play".
local function IsAutoplay(pn)
	local ps = GAMESTATE:GetPlayerState(PlayerEnum(pn))
	return ps ~= nil and ps:GetPlayerController() == "PlayerController_Autoplay"
end

-- ------------------------------------------------------------------------
-- on-screen connection indicator (song wheel only): green = connected,
-- yellow = connecting/retrying (native backoff), red = dormant. Opt-in via the hidden
-- ini Debug flag -- hidden by default (and always when no ini exists) so a healthy
-- install adds no song-wheel clutter; turn it on only to troubleshoot the connection.

local STATUS_COLORS = {
	connected = { 0.25, 0.9, 0.45, 0.85 },
	connecting = { 1.0, 0.8, 0.25, 0.85 },
	off = { 1.0, 0.4, 0.4, 0.85 },
}

local function StatusState()
	if dormant then
		return "off", "ITGStats: off"
	end
	if connected then
		return "connected", "ITGStats: connected"
	end
	return "connecting", "ITGStats: connecting..."
end

local function UpdateStatus()
	if not statusActor then
		return
	end
	-- Indicator is opt-in via the hidden ini Debug flag (config.debug); hidden otherwise
	-- so a working install shows no extra UI on the song wheel. ScreenSelectCourse is
	-- SL's course-mode wheel (SL-Branches.lua SelectMusicOrCourse) -- courses stream
	-- as of 0.2.0, so the debug indicator must be visible there too.
	if not config or not config.debug
		or (curScreen ~= "ScreenSelectMusic" and curScreen ~= "ScreenSelectCourse") then
		statusActor:visible(false)
		return
	end
	local state, text = StatusState()
	local c = STATUS_COLORS[state]
	statusActor:visible(true)
	statusActor:settext(text)
	statusActor:diffuse(c[1], c[2], c[3], c[4])
end

-- songId: first 16 hex chars of SHA-256 over
-- pack \n title \n stepstype \n difficulty (untruncated, lowercased enums).
-- SHA256String returns the raw 32-byte digest, not hex -- BinaryToHex
-- (engine global, lowercase output) makes it printable.
local function ChartSongId(song, steps)
	local input = (song:GetGroupName() or "")
		.. "\n" .. (song:GetDisplayMainTitle() or "")
		.. "\n" .. ToEnumShortString(steps:GetStepsType()):lower()
		.. "\n" .. ToEnumShortString(steps:GetDifficulty()):lower()
	return BinaryToHex(CRYPTMAN:SHA256String(input)):sub(1, 16)
end

-- ------------------------------------------------------------------------
-- config (IniFile.ReadFile from _fallback; values are type-coerced, so
-- SendProgress=1 arrives as the number 1)

local function LoadConfig()
	if type(IniFile) ~= "table" or type(IniFile.ReadFile) ~= "function" then
		return nil, "theme is missing the IniFile helper (unsupported install)"
	end
	-- Read the new filename first, then the legacy one; accept either the new [ITGStats]
	-- section or the old [ITGStats] section so pre-rename installs load untouched.
	local section
	for _, path in ipairs(INI_PATHS) do
		local ini = IniFile.ReadFile(path)
		if type(ini) == "table" then
			local s = ini.ITGStats or ini.TwitchStats
			if type(s) == "table" then
				section = s
				break
			end
		end
	end
	if type(section) ~= "table" then
		return nil, "no " .. INI_PATHS[1] .. " found. Download one from the extension config page on Twitch."
	end
	if type(section.ApiKey) ~= "string" or section.ApiKey == ""
		or type(section.Url) ~= "string" or section.Url == "" then
		return nil, INI_PATHS[1] .. " is missing ApiKey or Url. Re-download it from the extension config page."
	end
	return {
		apiKey = section.ApiKey,
		url = section.Url,
		sendProgress = (section.SendProgress == 1 or section.SendProgress == true),
		shareProfileNames = (section.ShareProfileNames == 1 or section.ShareProfileNames == true),
		-- Tournament mode (PROTOCOL.md 3.1): TournamentKey= joins this machine's stream
		-- into an event aggregate (the channel ApiKey is still required). MachineId= is
		-- an optional hand-edited label (e.g. LEFT-CAB); blank falls back to the machine
		-- profile GUID at hello time. Values are truncated to the wire caps so a
		-- hand-mangled ini can never fail the strict hello schema.
		tournamentKey = (type(section.TournamentKey) == "string" and section.TournamentKey ~= "")
			and string.sub(section.TournamentKey, 1, 128) or nil,
		machineId = (section.MachineId ~= nil and tostring(section.MachineId) ~= "")
			and string.sub(tostring(section.MachineId), 1, 64) or nil,
		-- Hidden, hand-added flag (the config page never writes it): shows the song-wheel
		-- connection indicator. Absent/false => hidden, so a healthy install adds no UI.
		-- Accept either case since it's typed by hand; IniFile coerces true/1 for us.
		debug = (section.Debug == 1 or section.Debug == true
			or section.debug == 1 or section.debug == true),
	}
end

-- Stable identity for this install inside a tournament (RESEARCH.md 15d:
-- PROFILEMAN:GetMachineProfile() Luadoc:4902 -> Profile:GetGUID() Luadoc:4732).
-- The ini MachineId= label wins when set; pcall because a missing machine profile
-- must degrade to "no machineId", never break the hello.
local function MachineIdentity()
	if config.machineId then
		return config.machineId
	end
	local ok, guid = pcall(function()
		return PROFILEMAN:GetMachineProfile():GetGUID()
	end)
	if ok and type(guid) == "string" and guid ~= "" then
		return string.sub(guid, 1, 64)
	end
	return nil
end

local function Init()
	if initialized then
		return
	end
	initialized = true
	local cfg, err = LoadConfig()
	if not cfg then
		dormant = true
		Announce(err)
		Log("dormant: " .. err)
		return
	end
	config = cfg
end

-- ------------------------------------------------------------------------
-- outbound queue + send

local function QueuePush(msgType, body)
	queue[#queue + 1] = { t = msgType, body = body }

	-- keep only the newest MAX_QUEUED_DETAILS song_detail messages
	local details = 0
	for i = #queue, 1, -1 do
		if queue[i].t == "song_detail" then
			details = details + 1
			if details > MAX_QUEUED_DETAILS then
				table.remove(queue, i)
			end
		end
	end

	-- bounded queue: drop oldest progress first, then oldest anything
	while #queue > MAX_QUEUE do
		local idx = 1
		for i = 1, #queue do
			if queue[i].t == "progress" then
				idx = i
				break
			end
		end
		table.remove(queue, idx)
	end
end

local MAX_FRAME_BYTES = 4096 -- EBS schema.ts MAX_MESSAGE_BYTES
local MAX_DETAIL_FRAME_BYTES = 524288 -- 512 KB; keep in sync with EBS schema.ts MAX_DETAIL_BYTES

local function Encode(msgType, data)
	return JsonEncode({ v = PROTOCOL_VERSION, type = msgType, ts = math.floor(Clock()), data = data }, true)
end

-- Returns the encoded frame when it was sent or queued (nil when dropped), so a caller
-- can keep it for an exact re-send (song_start on reconnect, see the Open handler).
local function Emit(msgType, data)
	if dormant or not config then
		return nil
	end
	local body = Encode(msgType, data)
	local cap = (msgType == "song_detail") and MAX_DETAIL_FRAME_BYTES or MAX_FRAME_BYTES
	if #body > cap then
		-- The EBS rejects a frame over this cap (schema.ts parseMessage), so sending it only
		-- risks the socket for nothing. Drop it here. (Long-chart song_detail can blow the
		-- 512 KB cap: one offset entry per note -- restored by downsampling, see MapOffsets.)
		Log("drop oversized " .. msgType .. " frame: " .. #body .. " bytes (cap " .. cap .. ")")
		return nil
	end
	if connected and ws then
		if ws:Send(body) then
			return body
		end
		connected = false -- failed send: treat as disconnected, queue it
	end
	QueuePush(msgType, body)
	return body
end

-- ------------------------------------------------------------------------
-- session lifecycle

local function ProfileNames(players)
	if not config.shareProfileNames then
		return nil
	end
	local names = nil
	for _, pn in ipairs(players) do
		local player = PlayerEnum(pn)
		-- pattern: (ScreenEvaluation Storage.lua:28-32)
		if PROFILEMAN:IsPersistentProfile(player) then
			local profile = PROFILEMAN:GetProfile(player)
			local name = profile and profile:GetDisplayName()
			if type(name) == "string" and name ~= "" then
				names = names or {}
				names[pn] = Truncate(name, 32)
			end
		end
	end
	return names
end

local function PlayersKey(players, names)
	local key = table.concat(players, ",")
	if names then
		for _, pn in ipairs(players) do
			key = key .. ";" .. pn .. "=" .. (names[pn] or "")
		end
	end
	return key
end

local function SessionStartData()
	local players = JoinedPlayers()
	local names = ProfileNames(players)
	session.playersKey = PlayersKey(players, names)
	local data = { sessionId = session.id, players = players }
	if names then
		data.profileNames = names
	end
	return data
end

local function StartSession()
	session = {
		id = CRYPTMAN:GenerateRandomUUID(),
		startClock = Clock(),
		playersKey = "",
		play = 0,
		restartTotals = {},
	}
	current = nil
	Log("DIAG session start id=" .. tostring(session.id):sub(1, 8))
	Emit("session_start", SessionStartData())
end

local function SyncPlayers()
	if not session then
		return
	end
	local players = JoinedPlayers()
	if #players == 0 then
		return
	end
	-- Key includes profile names so a profile switch on the same pads (new card
	-- on P2 etc.) also announces -- the overlay groups scores per profile.
	local names = ProfileNames(players)
	local key = PlayersKey(players, names)
	if key ~= session.playersKey then
		session.playersKey = key
		local data = { players = players }
		if names then
			data.profileNames = names
		end
		Emit("players_changed", data)
	end
end

local function EmitSummary()
	if not session then
		return
	end
	local per = {}
	local any = false
	for pn, total in pairs(session.restartTotals) do
		per[pn] = { totalRestarts = total }
		any = true
	end
	for _, pn in ipairs(JoinedPlayers()) do
		if not per[pn] then
			per[pn] = { totalRestarts = 0 }
			any = true
		end
	end
	if not any then
		per.P1 = { totalRestarts = 0 } -- schema requires at least one player
	end
	Emit("session_summary", {
		durationSec = math.floor(Clock() - session.startClock + 0.5),
		perPlayer = per,
	})
end

local function EndSession(reason)
	if not session then
		return
	end
	Log("DIAG session end reason=" .. tostring(reason) .. " id=" .. tostring(session.id):sub(1, 8))
	EmitSummary()
	Emit("session_end", { reason = reason })
	session, current = nil, nil
end

-- ------------------------------------------------------------------------
-- connection (NETWORK:WebSocket; reconnection/backoff is native via
-- automaticReconnect; close *reason strings* are the contract -- the binding does
-- not expose close codes to Lua)

local function GoDormant(message, quiet)
	if dormant then
		return
	end
	dormant = true
	connected = false
	if ws then
		ws:Close() -- stops native auto-reconnection
		ws = nil
	end
	if not quiet then
		Announce(message)
	end
	Log("dormant: " .. tostring(message))
	UpdateStatus()
end

local DORMANT_REASONS = {
	["invalid key"] = "API key rejected. Generate new itgstats.ini from the extension config page.",
	["key revoked"] = "API key was revoked. Generate a new key on the extension config page.",
	["key rotated"] = "API key was rotated. Update Save/itgstats.ini with the new key.",
	["unsupported protocol version"] = "this module version is too old. Download the latest ITGStats.lua from the ITGStats Github",
}

-- Reconnect: re-announce the song still being played. If the EBS restarted, it lost
-- all state, and without its song_start every progress frame for the rest of the song
-- is ignored (progress only updates an existing in-progress row) -- an hour-long song
-- would show nothing until it ends. Re-sends the original frame byte for byte. If the
-- EBS kept its state, the duplicate play number just replaces the same in-progress row
-- (EBS + overlay rule), and the next progress frame restores the live counts. Skipped
-- when that song_start is still waiting in the queue (it is about to be sent anyway).
-- The restart count is re-applied after it: song_start resets the row's restarts to 0.
local function ResendCurrentSong()
	if not current or current.completed or not current.startBody then
		return
	end
	for _, item in ipairs(queue) do
		if item.body == current.startBody then
			return
		end
	end
	Log("DIAG reconnect: re-sending song_start play=" .. tostring(current.play))
	ws:Send(current.startBody)
	if (current.restartCount or 0) > 0 then
		ws:Send(Encode("song_restart", { songId = current.topSongId, restartCount = current.restartCount }))
	end
end

local function OnSocketMessage(msg)
	if dormant then
		return
	end
	local kind = ToEnumShortString(msg.type)

	if kind == "Open" then
		connected = true
		authFailures = 0
		lastOpenClock = Clock()
		Log("DIAG ws open")
		-- hello first, then a fresh session_start, then the queued backlog
		local helloBody = {
			apiKey = config.apiKey,
			slVersion = tostring(GetThemeVersion()),
			itgVersion = tostring(ProductVersion()),
			moduleVersion = MODULE_VERSION,
		}
		-- Tournament join is additive (PROTOCOL.md 3.1): machineId only rides along
		-- with a key -- it means nothing on its own.
		if config.tournamentKey then
			helloBody.tournamentKey = config.tournamentKey
			local machineId = MachineIdentity()
			if machineId then
				helloBody.machineId = machineId
			end
		end
		ws:Send(Encode("hello", helloBody))
		if session then
			ws:Send(Encode("session_start", SessionStartData()))
			ResendCurrentSong()
		end
		local pending = queue
		queue = {}
		for _, item in ipairs(pending) do
			if not (connected and ws and ws:Send(item.body)) then
				QueuePush(item.t, item.body)
			end
		end

	elseif kind == "Close" then
		connected = false
		local reason = tostring(msg.reason or "")
		Log("DIAG ws close reason='" .. reason .. "' lived=" .. tostring(lastOpenClock and math.floor(Clock() - lastOpenClock) or -1) .. "s")
		if reason == "superseded by newer connection" then
			-- another machine took over this channel: stop quietly
			GoDormant("superseded by a newer connection", true)
		elseif DORMANT_REASONS[reason] then
			authFailures = authFailures + 1
			if authFailures >= 3 or reason == "unsupported protocol version" then
				GoDormant(DORMANT_REASONS[reason])
			end
		elseif lastOpenClock and (Clock() - lastOpenClock) < QUICK_FAIL_WINDOW then
			-- Close reason strings can be stripped by proxies in production, 
			-- so reason-based dormancy alone is not enough.
			-- A connection that the server accepts and then drops within seconds, many
			-- times in a row, is a rejection loop -- stop hammering the server.
			quickFails = quickFails + 1
			if quickFails >= QUICK_FAIL_LIMIT then
				GoDormant("the stats server keeps rejecting the connection. Re-copy itgstats.ini from the extension config page, then restart ITGmania.")
			end
		else
			quickFails = 0 -- the connection lived a while: genuine drop, let it retry
		end
		-- other closes: native automaticReconnect retries with backoff

	elseif kind == "Error" then
		connected = false
		local reason = tostring(msg.reason or "")
		-- blocked by the HttpAllowHosts allowlist: actionable + dormant
		if reason:find("not allowed", 1, true) then
			GoDormant("ITGmania blocked the connection. Add the stats server host to HttpAllowHosts in Save/Preferences.ini.")
		end
	end
	-- "Message" frames from the EBS are ignored in protocol v1
	UpdateStatus()
end

local function EnsureConnected()
	if dormant or ws ~= nil or not config then
		return
	end
	if type(NETWORK) ~= "userdata" and type(NETWORK) ~= "table" then
		GoDormant("this ITGmania build has no NETWORK API (need ITGmania 1.2+).")
		return
	end
	ws = NETWORK:WebSocket{
		url = config.url,
		pingInterval = 15, -- lobby client pattern
		automaticReconnect = true,
		onMessage = function(msg)
			Safely(function()
				OnSocketMessage(msg)
			end)
		end,
	}
	-- nil return = URL not allow-listed; the Error callback may have
	-- already gone dormant with the actionable message -- this is the backstop.
	if ws == nil then
		GoDormant("ITGmania blocked the connection. Add the stats server host to HttpAllowHosts in Save/Preferences.ini.")
	end
end

-- ------------------------------------------------------------------------
-- course & marathon support (v0.2.0 feature M; every fact cited in RESEARCH.md 15d)
--
-- A course runs entirely on ONE ScreenGameplay: the engine swaps songs in place and
-- fires the CurrentSongChanged broadcast at each entry boundary -- crucially AFTER
-- GetCourseSongIndex() already reports the NEW entry's 0-based index (LoadNextSong
-- increments it before m_pCurSong.Set, ScreenGameplay.cpp:1250-1269). Each entry is
-- an ordinary play (its own play number and song_start/progress/song_complete)
-- carrying a course tag; per-entry figures are DELTAS of the cumulative
-- PlayerStageStats / SL ex_counts values snapshotted at each boundary. The course
-- eval screen is ScreenEvaluationNonstop. No song_detail for course entries (SL's
-- eval storage is per-stage = the whole course -- docs/deferred-work.md).
--
-- Casual-mode courses stay untracked: SL's judgment/EX helpers are mode-gated
-- (GetExJudgmentCounts' window loop is ITG-only, the EX tracker bails in Casual),
-- and Casual has no course UI to reach one anyway.

-- SL applies its GradePercentTier thresholds to the dance-point percent (SL sets
-- GradeWeight* == PercentScoreWeight* in every mode -- R 15d), so a course entry's
-- grade is the tier lookup of its derived per-entry percent. THEME:GetMetric reads
-- the live values; this table mirrors SL Metrics.ini [PlayerStageStats] as the
-- fallback. The lookup uses the already-rounded percent so the shown score and the
-- shown grade can never disagree.
local GRADE_TIER_FALLBACK = {
	1.00, 0.99, 0.98, 0.96, 0.94, 0.92, 0.89, 0.86, 0.83, 0.80,
	0.76, 0.72, 0.68, 0.64, 0.60, 0.55, -999,
}
local gradeTiers = nil

local function GradeTiers()
	if gradeTiers then
		return gradeTiers
	end
	gradeTiers = {}
	for i = 1, #GRADE_TIER_FALLBACK do
		local ok, v = pcall(function()
			return THEME:GetMetric("PlayerStageStats", string.format("GradePercentTier%02d", i))
		end)
		gradeTiers[i] = (ok and type(v) == "number") and v or GRADE_TIER_FALLBACK[i]
	end
	return gradeTiers
end

local function GradeForPercent(pct01, failed)
	if failed then
		return "Failed"
	end
	local tiers = GradeTiers()
	for i = 1, #tiers do
		if pct01 >= tiers[i] then
			return string.format("Tier%02d", i)
		end
	end
	return string.format("Tier%02d", #tiers)
end

-- Stable course identity: course path + trail signature, the same recipe family as
-- ChartSongId (untruncated inputs, lowercased enums, first 16 hex of SHA-256).
local function CourseId(course, trail)
	local input = (course:GetCourseDir() or "")
		.. "\n" .. (course:GetDisplayFullTitle() or "")
		.. "\n" .. ToEnumShortString(trail:GetStepsType()):lower()
		.. "\n" .. ToEnumShortString(trail:GetDifficulty()):lower()
	return BinaryToHex(CRYPTMAN:SHA256String(input)):sub(1, 16)
end

-- SL's EX bookkeeping keys (TrackExScoreJudgments.lua ex_counts + SL.ExWeights).
local EX_KEYS = { "W0", "W1", "W2", "W3", "W4", "W5", "Miss", "Held", "LetGo", "HitMine" }

-- Copy the live ex_counts values (cumulative per stage; a course is one stage) so a
-- boundary can delta against them. Missing table/keys read as 0.
local function SnapshotExCounts(pn)
	local storage = current.storage[pn]
	local src = storage and storage.ex_counts
	local snap = {}
	for _, k in ipairs(EX_KEYS) do
		snap[k] = (type(src) == "table" and src[k]) or 0
	end
	return snap
end

-- Cumulative judgment reads for delta derivation (R 15d): ITG mode via
-- GetExJudgmentCounts (engine TNS + the W0 split; W4/W5 present only when those
-- windows are active); FA+ shifts raw TNS down one window exactly like the normal
-- FA+ completion path (the helper's window loop is ITG-only). Holds/rolls held are
-- radar actuals via the same helper in both modes (cumulative, so deltas are valid;
-- its Mines figure is NOT delta-safe mid-course -- ex_counts.HitMine is used instead).
local function CourseJudgmentReads(pn)
	local player = PlayerEnum(pn)
	local reads = { j = {} }
	local ok, c = pcall(GetExJudgmentCounts, player)
	c = (ok and type(c) == "table") and c or {}
	if SL.Global.GameMode == "ITG" then
		reads.j.W0 = c.W0 or 0
		reads.j.W1 = c.W1 or 0
		reads.j.W2 = c.W2 or 0
		reads.j.W3 = c.W3 or 0
		if c.W4 ~= nil then reads.j.W4 = c.W4 end
		if c.W5 ~= nil then reads.j.W5 = c.W5 end
		reads.j.Miss = c.Miss or 0
	else
		local pss = STATSMAN:GetCurStageStats():GetPlayerStageStats(player)
		reads.j.W0 = pss:GetTapNoteScores("TapNoteScore_W1")
		reads.j.W1 = pss:GetTapNoteScores("TapNoteScore_W2")
		reads.j.W2 = pss:GetTapNoteScores("TapNoteScore_W3")
		reads.j.W3 = pss:GetTapNoteScores("TapNoteScore_W4")
		reads.j.W4 = pss:GetTapNoteScores("TapNoteScore_W5")
		reads.j.Miss = pss:GetTapNoteScores("TapNoteScore_Miss")
	end
	reads.holds = c.Holds or 0
	reads.rolls = c.Rolls or 0
	return reads
end

-- Static per-entry totals from the ENTRY's own chart (GetExJudgmentCounts totals are
-- the whole Trail's in course mode -- R 15d).
local function EntryTotals(pn, steps)
	local possible = steps and steps:GetRadarValues(PlayerEnum(pn))
	return {
		notes = (possible and possible:GetValue("RadarCategory_TapsAndHolds")) or 0,
		holds = (possible and possible:GetValue("RadarCategory_Holds")) or 0,
		rolls = (possible and possible:GetValue("RadarCategory_Rolls")) or 0,
		mines = (possible and possible:GetValue("RadarCategory_Mines")) or 0,
	}
end

-- Everything snapshotted at an entry's start that a boundary deltas against.
local function CourseBaseline(pn)
	local pss = STATSMAN:GetCurStageStats():GetPlayerStageStats(PlayerEnum(pn))
	if not pss then
		return nil
	end
	local b = CourseJudgmentReads(pn)
	b.actual = pss:GetActualDancePoints()
	b.possible = pss:GetCurrentPossibleDancePoints()
	b.ex = SnapshotExCounts(pn)
	-- Stage-cumulative fail flag at entry start: a course is ONE stage, so pss:GetFailed()
	-- latches for the rest of the course once any song fails. Snapshot it so FinalizeCourseEntry
	-- can report per-entry failed = failed-during-THIS-entry (delta), like every other stat.
	b.failed = pss:GetFailed() and true or false
	return b
end

-- Per-entry EX, computed manually: CalculateExScore's total_possible is the whole
-- Trail's in course mode, so delta counts can't be passed to it (R 15d). Mirrors SL
-- exactly -- SL.ExWeights, the NoMines adjustment, and floor-to-2dp rounding. Also returns
-- the raw earned/possible EX points so the run can accumulate a cumulative course EX from
-- per-entry radars (valid for every course type, unlike trail-wide CalculateExScore).
local function CourseEntryEx(pn, exDelta, totals)
	local weights = SL.ExWeights
	if type(weights) ~= "table" then
		return nil
	end
	local possible = totals.notes * (weights.W0 or 3.5)
		+ (totals.holds + totals.rolls) * (weights.Held or 1)
	if possible <= 0 then
		return nil
	end
	local points = 0
	for _, k in ipairs(EX_KEYS) do
		points = points + (exDelta[k] or 0) * (weights[k] or 0)
	end
	local ok, noMines = pcall(function()
		return GAMESTATE:GetPlayerState(PlayerEnum(pn))
			:GetPlayerOptions("ModsLevel_Preferred"):NoMines()
	end)
	if ok and noMines then
		points = points + totals.mines * (weights.HitMine or -1)
	end
	return math.max(0, math.floor(points / possible * 10000) / 100), points, possible
end

-- Live per-entry percent for progress frames: deltas against the entry baseline (the
-- cumulative percent would show the whole course so far, not this song).
local function CourseProgressScore(pn, pss)
	local base = current.courseBaseline and current.courseBaseline[pn]
	if not base then
		return Round(pss:GetPercentDancePoints() * 100, 2)
	end
	local dPossible = pss:GetCurrentPossibleDancePoints() - base.possible
	if dPossible <= 0 then
		return 0
	end
	local dActual = pss:GetActualDancePoints() - base.actual
	return Round(math.max(0, math.min(100, dActual / dPossible * 100)), 2)
end

-- Finalize the current entry: per-song values from deltas, cumulative course values
-- from the ordinary cumulative reads. Emits song_complete (+ summary, mirroring the
-- normal completion path) and records the cumulative pair as the next entry's
-- "entering" values.
local function FinalizeCourseEntry()
	local ctx = current.course
	local per = {}
	local have = false
	local throughEnd = {}
	for _, pn in ipairs(JoinedPlayers()) do
		local base = current.courseBaseline[pn]
		if base and current.songIds[pn] then
			local pss = STATSMAN:GetCurStageStats():GetPlayerStageStats(PlayerEnum(pn))
			if pss then
				local now = CourseJudgmentReads(pn)
				local dj = {}
				for k, v in pairs(now.j) do
					dj[k] = math.max(0, v - (base.j[k] or 0))
				end
				local exNow = SnapshotExCounts(pn)
				local exDelta = {}
				for _, k in ipairs(EX_KEYS) do
					exDelta[k] = math.max(0, exNow[k] - base.ex[k])
				end
				local totals = EntryTotals(pn, current.charts[pn])
				local dPossible = pss:GetCurrentPossibleDancePoints() - base.possible
				local score = 0
				if dPossible > 0 then
					local dActual = pss:GetActualDancePoints() - base.actual
					score = Round(math.max(0, math.min(100, dActual / dPossible * 100)), 2)
				end
				local failed = (pss:GetFailed() and not base.failed) and true or false
				local out = {
					score = score,
					grade = GradeForPercent(score / 100, failed),
					failed = failed,
					judgments = dj,
					holdsHeld = math.max(0, now.holds - base.holds),
					holdsTotal = totals.holds,
					rollsHeld = math.max(0, now.rolls - base.rolls),
					rollsTotal = totals.rolls,
					minesHit = exDelta.HitMine,
					minesTotal = totals.mines,
					notesHit = (dj.W0 or 0) + (dj.W1 or 0) + (dj.W2 or 0)
						+ (dj.W3 or 0) + (dj.W4 or 0) + (dj.W5 or 0),
					notesTotal = totals.notes,
				}
				if current.autoplay and current.autoplay[pn] then
					out.autoplay = true
				end
				local ex, exPts, exPoss = CourseEntryEx(pn, exDelta, totals)
				if ex ~= nil then
					out.exScore = ex
				end
				local mods = SL[pn] and SL[pn].ActiveModifiers
				if mods and mods.ShowExScore then
					out.displayEx = true
				end
				-- Cumulative course score THROUGH this entry's end (P 3.7): actual /
				-- possible-so-far. GetPercentDancePoints divides by the WHOLE course's possible,
					-- so mid-course it reads far too low (0.58 after one 100% song of four); this
					-- ratio never touches the trail radar, so it is right for random courses too.
				local curPoss = pss:GetCurrentPossibleDancePoints()
				local soFar = (type(curPoss) == "number" and curPoss > 0)
					and Round(pss:GetActualDancePoints() / curPoss * 100, 2) or 0
				out.courseScoreSoFar = soFar
				-- Cumulative EX so far: accumulate each entry's EX points/possible into the
				-- run (per-player). The entry's own chart radar is valid even for random
				-- courses, so this is correct where the old trail-wide CalculateExScore was
				-- bogus (RADAR_VAL_UNKNOWN) and had to be omitted.
				local exSoFar = nil
				if exPts ~= nil and exPoss ~= nil then
					ctx.exAccum = ctx.exAccum or {}
					local acc = ctx.exAccum[pn] or { points = 0, possible = 0 }
					acc.points = acc.points + exPts
					acc.possible = acc.possible + exPoss
					ctx.exAccum[pn] = acc
					if acc.possible > 0 then
						exSoFar = math.max(0, math.floor(acc.points / acc.possible * 10000) / 100)
						out.courseExScoreSoFar = exSoFar
					end
				end
				throughEnd[pn] = { score = soFar, ex = exSoFar }
				per[pn] = out
				have = true
			end
		end
	end
	if have then
		Emit("song_complete", { play = current.play, songId = current.topSongId, perPlayer = per })
		EmitSummary()
	end
	ctx.entering = throughEnd
end

-- Start entry index0 (0-based): a fresh play whose song_start carries the course tag
-- plus the cumulative "entering" values captured at the previous boundary (absent on
-- entry 1 -- P 3.4). Replaces `current` wholesale, like any new play.
local function BeginCourseEntry(ctx, index0, players)
	local perPlayer, charts, songIds = {}, {}, {}
	local topSongId, entrySong = nil, nil
	for _, pn in ipairs(players) do
		local trail = ctx.trails[pn]
		local entries = trail and trail:GetTrailEntries()
		local entry = type(entries) == "table" and entries[index0 + 1] or nil
		if entry then
			local song, steps = entry:GetSong(), entry:GetSteps()
			if song and steps then
				local id = ChartSongId(song, steps)
				local info = {
					songId = id,
					stepsType = ToEnumShortString(steps:GetStepsType()):lower(),
					difficulty = ToEnumShortString(steps:GetDifficulty()):lower(),
					meter = steps:GetMeter(),
				}
				-- No chartHash for course entries: SL.Streams.Hash is parsed at song
				-- select and goes stale as the course swaps songs.
				if IsAutoplay(pn) then
					info.autoplay = true
				end
				local entering = ctx.entering and ctx.entering[pn]
				if entering then
					if entering.score ~= nil then info.courseScoreSoFar = entering.score end
					if entering.ex ~= nil then info.courseExScoreSoFar = entering.ex end
				end
				perPlayer[pn] = info
				charts[pn] = steps
				songIds[pn] = id
				topSongId = topSongId or id
				entrySong = entrySong or song
			end
		end
	end
	if topSongId == nil then
		return false
	end

	session.play = session.play + 1
	if ctx.run == nil then
		ctx.run = session.play -- the run's grouping key: its first entry's play number
	end
	ctx.index0 = index0

	local rate = (SL.Global.ActiveModifiers and SL.Global.ActiveModifiers.MusicRate) or 1.0
	current = {
		play = session.play,
		topSongId = topSongId,
		restartCount = 0,
		completed = false,
		song = entrySong,
		rate = rate,
		charts = charts,
		songIds = songIds,
		storage = {},
		progress = {},
		autoplay = {},
		course = ctx,
		courseBaseline = {},
	}
	for _, pn in ipairs(players) do
		if perPlayer[pn] then
			if SL[pn] and SL[pn].Stages and SL.Global.Stages then
				current.storage[pn] = SL[pn].Stages.Stats[SL.Global.Stages.PlayedThisGame + 1]
			end
			current.progress[pn] = { W0 = 0, W1 = 0, W2 = 0, W3 = 0, W4 = 0, W5 = 0, Miss = 0, notesHit = 0 }
			-- Controller re-read per entry, same per-attempt rule as normal plays.
			current.autoplay[pn] = IsAutoplay(pn)
			current.courseBaseline[pn] = CourseBaseline(pn)
		end
	end

	current.startBody = Emit("song_start", {
		play = current.play,
		songId = topSongId,
		title = Truncate(entrySong:GetDisplayMainTitle(), 80),
		artist = Truncate(entrySong:GetDisplayArtist(), 80),
		pack = Truncate(entrySong:GetGroupName(), 80),
		rate = rate,
		course = { id = ctx.id, title = ctx.title, run = ctx.run, index = index0 + 1, count = ctx.count },
		perPlayer = perPlayer,
	})
	return true
end

-- ScreenGameplay ModuleCommand in course mode (fires ONCE per course, not per entry).
local function OnCourseGameplayStart()
	-- A hanging entry here means the gameplay screen was re-entered mid-course --
	-- engine restart semantics for courses are unverified on hardware (R 15d), so the
	-- defensive reading is: the old run is dead, abort its entry and start a fresh
	-- run (hosted-test item in docs/deferred-work.md).
	if current and not current.completed then
		current.completed = true
		Emit("song_abort", { play = current.play, songId = current.topSongId })
	end

	local course = GAMESTATE:GetCurrentCourse()
	if not course then
		return
	end
	local players = JoinedPlayers()
	local trails, firstTrail = {}, nil
	for _, pn in ipairs(players) do
		local trail = GAMESTATE:GetCurrentTrail(PlayerEnum(pn))
		if trail then
			trails[pn] = trail
			firstTrail = firstTrail or trail
		end
	end
	if not firstTrail then
		return
	end
	local entries = firstTrail:GetTrailEntries()
	local count = (type(entries) == "table" and #entries) or 0
	if count == 0 then
		return
	end

	local ctx = {
		id = CourseId(course, firstTrail),
		title = Truncate(course:GetDisplayFullTitle(), 80),
		run = nil,
		count = count,
		trails = trails,
		index0 = 0,
		entering = nil,
	}
	local index0 = GAMESTATE:GetCourseSongIndex()
	if type(index0) ~= "number" or index0 < 0 or index0 >= count then
		index0 = 0
	end
	BeginCourseEntry(ctx, index0, players)
end

-- CurrentSongChanged broadcast: the course entry boundary. Module actors hear every
-- broadcast on every screen (music-wheel hovers fire this constantly) -- gate hard.
-- The index gate also absorbs duplicate broadcasts and ReloadCurrentSong's re-set of
-- the same entry (same index -- R 15d).
local function OnCourseSongChanged()
	if dormant or not config or not session or not current then
		return
	end
	local ctx = current.course
	if not ctx or current.completed then
		return
	end
	if not GAMESTATE:IsCourseMode() or curScreen ~= "ScreenGameplay" then
		return
	end
	local newIndex = GAMESTATE:GetCourseSongIndex()
	if type(newIndex) ~= "number" or newIndex <= ctx.index0 then
		return
	end
	FinalizeCourseEntry()
	current.completed = true -- the finalized entry is done whatever happens next
	if newIndex < ctx.count then
		BeginCourseEntry(ctx, newIndex, JoinedPlayers())
	end
	-- newIndex >= count never happens in-engine (LoadNextSong wraps its index, and
	-- the last entry ends at ScreenEvaluationNonstop) -- if it somehow does, the
	-- entry above was finalized and the play is closed; the eval screen no-ops.
end

-- Whole-course reduced detail builder (PROTOCOL.md §3.10 "Course detail"). Defined after
-- DetailFor (it shares DetailFor's offset/column mappers), so forward-declare it here for
-- OnEvaluationNonstop.
local CourseDetailFor

-- ScreenEvaluationNonstop: finalize the LAST entry (no CurrentSongChanged follows it),
-- then emit ONE whole-course song_detail keyed to the run (the first entry's play) so the
-- overlay's course header becomes tap-for-detail (PROTOCOL.md §3.10/§6.1). Per-ENTRY
-- eval-pane data does not exist, but a course is one SL stage, so the WHOLE-course pane
-- does (R §8b/§15d).
local function OnEvaluationNonstop()
	if dormant or not config or not session or not current or current.completed then
		return
	end
	if not current.course then
		return
	end
	FinalizeCourseEntry()
	current.completed = true
	-- Casual mode has no eval-pane storage (SL trackers early-exit) -- no detail there.
	if SL.Global.GameMode == "Casual" then
		return
	end
	local perDetail, haveDetail = {}, false
	for _, pn in ipairs(JoinedPlayers()) do
		if current.storage[pn] then
			perDetail[pn] = CourseDetailFor(pn)
			haveDetail = true
		end
	end
	if haveDetail then
		Emit("song_detail", {
			play = current.course.run,
			songId = current.course.id,
			perPlayer = perDetail,
		})
	end
end

-- ------------------------------------------------------------------------
-- gameplay: song_start / song_restart (restart heuristic)

local function OnGameplayStart()
	Init()
	if dormant or not config then
		return
	end
	-- demonstration/attract never records
	if GAMESTATE:IsDemonstration() then
		return
	end
	if GAMESTATE:IsCourseMode() then
		-- Course & marathon support (v0.2.0 feature M) -- ITG/FA+ modes only; Casual
		-- courses stay untracked (SL's helpers are mode-gated, see the course section).
		if SL.Global.GameMode == "Casual" then
			return
		end
		EnsureConnected()
		if not session then
			StartSession()
		else
			SyncPlayers()
		end
		OnCourseGameplayStart()
		return
	end
	EnsureConnected()
	if not session then
		StartSession()
	else
		SyncPlayers()
	end

	local song = GAMESTATE:GetCurrentSong()
	if not song then
		return
	end

	local players = JoinedPlayers()
	local perPlayer, charts, songIds = {}, {}, {}
	local topSongId = nil
	for _, pn in ipairs(players) do
		local steps = GAMESTATE:GetCurrentSteps(PlayerEnum(pn))
		if steps then
			local id = ChartSongId(song, steps)
			local entry = {
				songId = id,
				stepsType = ToEnumShortString(steps:GetStepsType()):lower(),
				difficulty = ToEnumShortString(steps:GetDifficulty()):lower(),
				meter = steps:GetMeter(),
			}
			-- GrooveStats v3 chart hash when SL has parsed one
			local hash = SL[pn] and SL[pn].Streams and SL[pn].Streams.Hash
			if type(hash) == "string" and hash ~= "" then
				entry.chartHash = hash
			end
			-- Autoplay hint so an in-progress watch can be dimmed live; only a hint (a
			-- restart can supersede it) -- completion is authoritative. Omit when false
			-- (absent = human, P 3.4). Only rides the fresh song_start; a restart re-reads
			-- the controller for the capture below and emits no perPlayer.
			if IsAutoplay(pn) then
				entry.autoplay = true
			end
			perPlayer[pn] = entry
			charts[pn] = steps
			songIds[pn] = id
			topSongId = topSongId or id
		end
	end
	if topSongId == nil then
		return
	end

	-- Restart rule: a restart is only an *in-gameplay* retry (Ctrl+R during
	-- ScreenGameplay), which happens BEFORE the play finishes — so the current play is
	-- the same chart and is ~not yet completed~. A replay launched from the
	-- evaluation screen happens AFTER the play finished (OnEvaluation set
	-- current.completed), so it is a fresh play of the same song (new play number), as
	-- is a manual re-pick from the music wheel. Completion state is used rather than
	-- screen-transition flags because ITGmania fires ModuleCommand a frame late
	-- (queuecommand), making the screen flags unreliable for this distinction.
	local isRestart = current ~= nil
		and current.topSongId == topSongId
		and not current.completed

	local rate = (SL.Global.ActiveModifiers and SL.Global.ActiveModifiers.MusicRate) or 1.0

	if isRestart then
		current.restartCount = current.restartCount + 1
		for _, pn in ipairs(players) do
			session.restartTotals[pn] = (session.restartTotals[pn] or 0) + 1
		end
		Emit("song_restart", { songId = topSongId, restartCount = current.restartCount })
	else
		session.play = session.play + 1
		current = { play = session.play, topSongId = topSongId, restartCount = 0 }
		current.startBody = Emit("song_start", {
			play = current.play,
			songId = topSongId,
			title = Truncate(song:GetDisplayMainTitle(), 80),
			artist = Truncate(song:GetDisplayArtist(), 80),
			pack = Truncate(song:GetGroupName(), 80),
			rate = rate,
			perPlayer = perPlayer,
		})
	end

	-- per-play capture (fresh on every attempt; SL recreates its stage storage on
	-- each ScreenGameplay load)
	current.song = song
	current.rate = rate
	current.charts = charts
	current.songIds = songIds
	current.completed = false
	current.storage = {}
	current.progress = {}
	current.autoplay = {}
	for _, pn in ipairs(players) do
		if SL[pn] and SL[pn].Stages and SL.Global.Stages then
			current.storage[pn] = SL[pn].Stages.Stats[SL.Global.Stages.PlayedThisGame + 1]
		end
		current.progress[pn] = { W0 = 0, W1 = 0, W2 = 0, W3 = 0, W4 = 0, W5 = 0, Miss = 0, notesHit = 0 }
		-- Re-read the controller for THIS attempt (this block re-runs on restarts too),
		-- so current.autoplay[pn] is the finished attempt's controller at evaluation.
		current.autoplay[pn] = IsAutoplay(pn)
	end
end

-- ------------------------------------------------------------------------
-- live progress from engine Judgment broadcasts (optional per ini)

local function ProgressJudgments(counts)
	return {
		W0 = counts.W0, W1 = counts.W1, W2 = counts.W2, W3 = counts.W3,
		W4 = counts.W4, W5 = counts.W5, Miss = counts.Miss,
	}
end

-- Live progress score. When a player has Simply Love's "Display EX Score" enabled
-- (SL[pn].ActiveModifiers.ShowExScore), the score on their gameplay screen is the running
-- EX percent (CalculateExScore reads the same ex_counts SL tracks every judgment), so the
-- live feed must match it -- otherwise the overlay shows a different number than the one on
-- the streamer's screen. The setting is per-player, so each side resolves independently;
-- fall back to the ITG percent (GetPercentDancePoints x100) when EX doesn't apply. EX is
-- unavailable in Casual mode (CalculateExScore returns 0 there), so force the ITG percent.
-- Returns (score, isEx): the displayed percent and whether it is the EX value. We tag it
-- (progress.displayEx / song_complete.displayEx) so the overlay can label the number "EX" and
-- keep a completed row on the same system -- no EX->ITG flip at song end.
local function ProgressScore(pn, pss)
	if SL.Global.GameMode ~= "Casual" then
		local mods = SL[pn] and SL[pn].ActiveModifiers
		if mods and mods.ShowExScore then
			local ok, ex = pcall(CalculateExScore, PlayerEnum(pn))
			if ok and type(ex) == "number" then
				return Round(ex, 2), true
			end
		end
	end
	return Round(pss:GetPercentDancePoints() * 100, 2), false
end

local function OnJudgment(params)
	if dormant or not config or not config.sendProgress then
		return
	end
	if not session or not current or current.completed then
		return
	end
	-- module actors hear every broadcast on every screen: gate hard
	if curScreen ~= "ScreenGameplay" then
		return
	end
	if not params or not params.Player or not params.TapNoteScore then
		return
	end
	if params.HoldNoteScore then
		return -- hold judgments don't carry tap offsets
	end

	local tns = ToEnumShortString(params.TapNoteScore)
	local pn = ToEnumShortString(params.Player)
	local p = current.progress[pn]
	if not p then
		return
	end

	if tns == "Miss" then
		p.Miss = p.Miss + 1
	elseif p[tns] ~= nil then
		-- FA+ split via SL's own helper when available
		if tns == "W1" and SL.Global.GameMode == "ITG"
			and type(IsW0Judgment) == "function" and IsW0Judgment(params, params.Player) then
			p.W0 = p.W0 + 1
		else
			p[tns] = p[tns] + 1
		end
		p.notesHit = p.notesHit + 1
	else
		return -- mines, checkpoints, etc.
	end

	if connected and (Clock() - lastProgressClock) >= PROGRESS_MIN_INTERVAL then
		lastProgressClock = Clock()
		local per = {}
		for ppn, counts in pairs(current.progress) do
			local pss = STATSMAN:GetCurStageStats():GetPlayerStageStats(PlayerEnum(ppn))
			local score, isEx
			if current.course then
				-- Course entry: the live number is the per-entry derived percent (the
				-- cumulative reads span the whole course). Always the ITG percent --
				-- a live per-entry EX would need the same delta math per judgment;
				-- the entry's EX arrives with its song_complete.
				score, isEx = CourseProgressScore(ppn, pss), false
			else
				score, isEx = ProgressScore(ppn, pss)
			end
			per[ppn] = {
				score = score,
				notesHit = counts.notesHit,
				judgments = ProgressJudgments(counts),
			}
			-- Omit when false (absent = ITG, P 3.6).
			if isEx then per[ppn].displayEx = true end
		end
		Emit("progress", { songId = current.topSongId, perPlayer = per })
	end
end

-- ------------------------------------------------------------------------
-- evaluation: song_complete + song_detail

local function CompleteFor(pn, pss)
	local player = PlayerEnum(pn)
	local mode = SL.Global.GameMode
	local out = {
		score = Round(pss:GetPercentDancePoints() * 100, 2),
		grade = ToEnumShortString(pss:GetGrade()),
		failed = pss:GetFailed() and true or false,
	}

	-- Authoritative autoplay flag for THIS finished attempt (captured per attempt in
	-- OnGameplayStart, which re-runs on restarts). Set once here so both the Casual and the
	-- ITG/FA+ return paths carry it. Omit when false (absent = human, P 3.7).
	if current.autoplay and current.autoplay[pn] then
		out.autoplay = true
	end

	if mode == "Casual" then
		-- SL's helpers must not be used in Casual: raw engine counts only
		local j = {}
		for _, w in ipairs({ "W1", "W2", "W3", "W4", "W5", "Miss" }) do
			j[w] = pss:GetTapNoteScores("TapNoteScore_" .. w)
		end
		out.judgments = j
		local steps = current.charts[pn]
		local actual = pss:GetRadarActual()
		local possible = steps and steps:GetRadarValues(player)
		local minesTotal = possible and possible:GetValue("RadarCategory_Mines") or 0
		out.holdsHeld = actual:GetValue("RadarCategory_Holds")
		out.holdsTotal = possible and possible:GetValue("RadarCategory_Holds") or 0
		out.rollsHeld = actual:GetValue("RadarCategory_Rolls")
		out.rollsTotal = possible and possible:GetValue("RadarCategory_Rolls") or 0
		out.minesHit = math.max(0, minesTotal - actual:GetValue("RadarCategory_Mines"))
		out.minesTotal = minesTotal
		out.notesTotal = possible and possible:GetValue("RadarCategory_TapsAndHolds") or 0
		-- notesHit = judged non-miss rows. On a fail-out the unjudged remainder is
		-- neither hit nor missed -- totals minus misses would overcount hits.
		out.notesHit = (j.W1 or 0) + (j.W2 or 0) + (j.W3 or 0) + (j.W4 or 0) + (j.W5 or 0)
		return out
	end

	-- ITG / FA+ modes: counts + totals via SL's helper
	local counts = GetExJudgmentCounts(player)
	local j
	if mode == "ITG" then
		j = { W1 = counts.W1 or 0, W2 = counts.W2 or 0, W3 = counts.W3 or 0, Miss = counts.Miss or 0 }
		if counts.W0 ~= nil then j.W0 = counts.W0 end
		if counts.W4 ~= nil then j.W4 = counts.W4 end
		if counts.W5 ~= nil then j.W5 = counts.W5 end
		-- Blue/white Fantastic split: current SL returns W0 from GetExJudgmentCounts,
		-- but some builds omit it -- then counts.W1 is the *combined* Fantastic and the
		-- FA+/Fan split silently collapses. ex_counts.W0_total is tracked unconditionally
		-- in ITG mode, so fall back to it and rebalance the white count
		-- against the engine's combined Fantastic total (TapNoteScore_W1).
		if j.W0 == nil then
			local storage = current.storage[pn]
			local w0 = storage and storage.ex_counts and storage.ex_counts.W0_total
			if type(w0) == "number" then
				local fa = pss:GetTapNoteScores("TapNoteScore_W1")
				j.W0 = w0
				j.W1 = math.max(0, fa - w0)
			end
		end
	else
		-- FA+ mode: the engine's W1 *is* the FA+ window; shift raw counts down one
		-- (GetExJudgmentCounts only splits W0/W1 in ITG mode -- SL-Helpers.lua:650).
		j = {
			W0 = pss:GetTapNoteScores("TapNoteScore_W1"),
			W1 = pss:GetTapNoteScores("TapNoteScore_W2"),
			W2 = pss:GetTapNoteScores("TapNoteScore_W3"),
			W3 = pss:GetTapNoteScores("TapNoteScore_W4"),
			W4 = pss:GetTapNoteScores("TapNoteScore_W5"),
			Miss = pss:GetTapNoteScores("TapNoteScore_Miss"),
		}
	end
	out.judgments = j
	out.exScore = Round((CalculateExScore(player)) or 0, 2)
	-- Tag the player's displayed system so the overlay headlines exScore (labelled EX) and the
	-- completed row matches what was shown live. Only ITG/FA+ reach here; Casual returned above
	-- (always ITG). Omit when false (absent = ITG, P 3.7).
	local mods = SL[pn] and SL[pn].ActiveModifiers
	if mods and mods.ShowExScore then
		out.displayEx = true
	end
	out.holdsHeld = counts.Holds or 0
	out.holdsTotal = counts.totalHolds or 0
	out.rollsHeld = counts.Rolls or 0
	out.rollsTotal = counts.totalRolls or 0
	out.minesHit = counts.Mines or 0
	out.minesTotal = counts.totalMines or 0
	out.notesTotal = counts.totalSteps or 0
	-- notesHit = judged non-miss rows; on a fail-out the unjudged remainder is
	-- neither hit nor missed (totals minus misses would overcount hits).
	out.notesHit = (j.W0 or 0) + (j.W1 or 0) + (j.W2 or 0) + (j.W3 or 0) + (j.W4 or 0) + (j.W5 or 0)
	return out
end

local ZERO_EARLY = { W0 = 0, W1 = 0, W2 = 0, W3 = 0, W4 = 0, W5 = 0 }

-- Offset + per-column mappers, shared by the single-song detail (DetailFor) and the
-- whole-course detail (CourseDetailFor). Both read SL's per-stage storage tables
-- (sequential_offsets / column_judgments, R §8b); for a course that stage storage spans
-- every entry (a course is one stage), so the same mapping is exact course-wide.

-- offsets: SL sequential_offsets {musicSecond, offsetSeconds|"Miss", is_autohit}; a miss
-- is the 1-element entry [timeCs] (JsonEncode cannot emit null in arrays). Returns the
-- protocol offset array plus the largest timeCs seen (course scatter x-scaling, R §16c).
-- Cap the per-player offset count so a very long chart's song_detail stays under the
-- 512 KB frame cap (SL stores one sequential_offsets entry PER NOTE -- an hour-long chart
-- is ~28k, ~390 KB, and a 7-hour chart is multiple MB, which the EBS rejects, dropping the
-- whole detail). Only the SCATTER is sampled: the histogram field carries exact 1 ms bins
-- over every hit, so the histogram pane and every timing statistic are exact at any chart
-- length, and the dots just get proportionally sparser.
local MAX_OFFSETS = 6000
-- npsPerMeasure is one value per measure -> also unbounded with song length (a multi-hour
-- song has 10k+ measures). Pooled to a bucket mean (see DetailFor); the overlay maps
-- measure index -> x proportionally (charts.ts drawTimeline), so the density stays aligned.
local MAX_NPS = 3000

-- Returns offsets (the capped scatter sample), maxCs (scatter x-scale) and histogram
-- (EXACT 1 ms bins over every hit, PROTOCOL.md 3.10). The histogram is what the timing
-- statistics are computed from, so mean/sd/max stay exact however long the chart is --
-- only the scatter dots are ever sampled.
local function MapOffsets(storage)
	local offsets, maxCs = {}, 0
	local bins, minMs, maxMs, missTotal = {}, nil, nil, 0
	if type(storage.sequential_offsets) == "table" then
		local seq = storage.sequential_offsets
		local n = #seq
		-- Pass 1: scan every entry for maxCs (scatter x-scale), hit/miss counts, and the
		-- exact histogram. Bins are built from ALL hits, never from the sample.
		local missCount, hitCount = 0, 0
		for i = 1, n do
			local entry = seq[i]
			local timeCs = math.floor((entry[1] or 0) * 100 + 0.5)
			if timeCs > maxCs then maxCs = timeCs end
			local off = entry[2]
			if off == "Miss" then
				missCount = missCount + 1
			elseif type(off) == "number" then
				hitCount = hitCount + 1
				-- SL 5.9.0 marks engine-hit notes with a third element, and its own Pane5
				-- leaves them out of the histogram and the stats (R 16b). Dance never sets
				-- the flag; this is about staying byte-faithful to SL, not a visible fix.
				-- They stay in the scatter (SL draws them) and keep their place in the hit
				-- budget, so the entry cap holds no matter what the flag is set on.
				if entry[3] ~= true then
					local ms = Round(off * 1000, 0)
					-- Windows can be scaled by mods, but a full second off is not a judgment;
					-- clamping bounds counts at 2001 entries (the protocol's max).
					if ms < -1000 then ms = -1000 elseif ms > 1000 then ms = 1000 end
					bins[ms] = (bins[ms] or 0) + 1
					if minMs == nil or ms < minMs then minMs = ms end
					if maxMs == nil or ms > maxMs then maxMs = ms end
				end
			end
		end
		missTotal = missCount
		-- Misses are the countable judgment (viewers compare the red ticks to the exact
		-- "Miss N"), so keep every miss and stride only the hits, keeping the total <= the
		-- cap. Degenerate valve: if misses alone meet the cap, the misses are strided instead
		-- and the hits are dropped -- see the branch below for why striding everything is wrong.
		local missStride, hitStride = 1, 1
		if missCount >= MAX_OFFSETS then
			-- Degenerate: misses alone meet or exceed the budget. Give the whole budget to the
			-- misses (evenly strided) and drop every hit. Striding ALL entries instead (the
			-- previous valve) keeps misses only at their natural density -- ~145 of a 250k-note
			-- chart's 6000 misses -- and keeps ZERO of them whenever the stride shares a factor
			-- with the chart's miss spacing, so a heavily-missed marathon showed no red ticks at
			-- all. Misses are the countable judgment; the hit dots are decorative at this density.
			missStride = math.ceil(missCount / MAX_OFFSETS)
			hitStride = 0 -- sentinel: drop every hit (math.huge would break the modulo)
		else
			local hitBudget = MAX_OFFSETS - missCount
			hitStride = (hitCount > hitBudget) and math.ceil(hitCount / hitBudget) or 1
		end
		-- Park-Miller LCG, seeded from the note count: deterministic per chart (the same
		-- play always yields the same sample) without touching math.random's global state.
		-- Products stay under 2^53, so this is exact in both Lua 5.1 and 5.4 doubles.
		local rngState = (n % 2147483646) + 1
		-- Pass 2: emit in play order. missStride is 1 unless the valve fired, so the normal
		-- case still keeps EVERY miss. Hits are sampled one per stride group at a
		-- pseudo-random position rather than always the first: a fixed stride phase-locks
		-- with periodic charts (a 16-note pattern sampled every 32nd note can report a mean
		-- offset that is 6 ms off), which is exactly the bias the scatter is read for.
		local hitSeen, missSeen, pick = 0, 0, 0
		for i = 1, n do
			local entry = seq[i]
			local timeCs = math.floor((entry[1] or 0) * 100 + 0.5)
			local off = entry[2]
			if off == "Miss" then
				if missSeen % missStride == 0 then
					offsets[#offsets + 1] = { timeCs }
				end
				missSeen = missSeen + 1
			elseif type(off) == "number" then
				if hitStride > 0 then
					local slot = hitSeen % hitStride
					if slot == 0 and hitStride > 1 then
						rngState = (rngState * 16807) % 2147483647
						pick = rngState % hitStride
					end
					if slot == pick then
						offsets[#offsets + 1] = { timeCs, Round(off * 1000, 0) }
					end
				end
				hitSeen = hitSeen + 1
			end
		end
	end
	-- Dense counts from the lowest bin up, so the wire carries one number per ms rather
	-- than a key/value pair. No hits at all is a valid, empty histogram (JsonEncode emits
	-- [] for an empty table) -- misses are still exact, which is what the valve needs.
	local counts = {}
	if minMs ~= nil then
		for ms = minMs, maxMs do
			counts[#counts + 1] = bins[ms] or 0
		end
	end
	local histogram = { fromMs = minMs or 0, counts = counts, misses = missTotal }
	return offsets, maxCs, histogram
end

-- per-column judgments: SL column_judgments (one table per column). Always returns at
-- least one column so the protocol's columns.min(1) holds even with no tracked data.
local function MapColumns(storage)
	local columns = {}
	if type(storage.column_judgments) == "table" then
		for _, c in ipairs(storage.column_judgments) do
			columns[#columns + 1] = {
				W0 = c.W0 or 0, W1 = c.W1 or 0, W2 = c.W2 or 0, W3 = c.W3 or 0,
				W4 = c.W4 or 0, W5 = c.W5 or 0, Miss = c.Miss or 0,
				MissBecauseHeld = c.MissBecauseHeld or 0,
				Early = c.Early and {
					W0 = c.Early.W0 or 0, W1 = c.Early.W1 or 0, W2 = c.Early.W2 or 0,
					W3 = c.Early.W3 or 0, W4 = c.Early.W4 or 0, W5 = c.Early.W5 or 0,
				} or ZERO_EARLY,
			}
		end
	end
	if #columns == 0 then
		columns[1] = { W0 = 0, W1 = 0, W2 = 0, W3 = 0, W4 = 0, W5 = 0, Miss = 0,
			MissBecauseHeld = 0, Early = ZERO_EARLY }
	end
	return columns
end

local function DetailFor(pn, pss)
	local storage = current.storage[pn] or {}
	local out = {}

	local offsets, _, histogram = MapOffsets(storage)
	out.offsets = offsets
	out.histogram = histogram
	out.columns = MapColumns(storage)

	-- life line: engine binding, 100 samples
	local song = current.song
	local lastSecond = (song and song:GetLastSecond()) or 0
	local life = {}
	local ok, record = pcall(function()
		return pss:GetLifeRecord(lastSecond, 100)
	end)
	if ok and type(record) == "table" then
		for _, v in ipairs(record) do
			life[#life + 1] = Round(math.max(0, math.min(1, v or 0)), 2)
		end
	end
	out.lifeRecord = life

	-- density graph: SL chart parser output. One value per measure -> subsample to MAX_NPS
	-- so a multi-hour chart's density stays within the frame cap (see MAX_OFFSETS rationale).
	local streams = SL[pn] and SL[pn].Streams
	local nps = {}
	if streams and type(streams.NPSperMeasure) == "table" then
		local src = streams.NPSperMeasure
		local n = #src
		local stride = (n > MAX_NPS) and math.ceil(n / MAX_NPS) or 1
		-- Mean per bucket, not "every Nth measure": the density graph is an area, and a
		-- fixed stride phase-locks with periodic charts -- a 1-in-5 burst pattern renders
		-- as a flat 8 or a flat 24 depending on where the stride lands. The bucket mean is
		-- the correct anti-aliased downsample and keeps the index -> x mapping the overlay
		-- relies on. peakNps stays the engine's true peak, so peaks still read correctly.
		for i = 1, n, stride do
			local sum, count = 0, 0
			for j = i, math.min(n, i + stride - 1) do
				sum = sum + math.max(0, src[j] or 0)
				count = count + 1
			end
			nps[#nps + 1] = Round(sum / count, 1)
		end
	end
	out.npsPerMeasure = nps
	out.peakNps = Round(math.max(0, (streams and streams.PeakNPS) or 0), 1)

	-- graph alignment + fail point (Graphs.lua math, TrackFailTime storage)
	local steps = current.charts[pn]
	local firstSecond = 0
	if steps then
		local okTd, td = pcall(function()
			return steps:GetTimingData()
		end)
		if okTd and td then
			firstSecond = math.min(td:GetElapsedTimeFromBeat(0), 0)
		end
	end
	local meta = {
		firstSecond = Round(firstSecond, 1),
		chartStartSecond = Round((song and song:GetFirstSecond()) or 0, 1),
		lastSecond = Round(lastSecond, 1),
		totalSeconds = Round(math.max(0, storage.TotalSeconds or lastSecond), 1),
	}
	if type(storage.DeathSecond) == "number" then
		meta.deathSecond = Round(math.max(0, storage.DeathSecond), 1)
	end
	out.graphMeta = meta

	-- stream breakdown: level 0 first, escalate minimization until it fits
	-- the 256-char protocol budget (mirrors the eval screen's fit-to-width loop)
	if type(GenerateBreakdownText) == "function" then
		local okBd, text = pcall(function()
			for level = 0, 3 do
				local t = GenerateBreakdownText(pn, level)
				if type(t) == "string" and #t <= 256 then
					return t
				end
			end
			return nil
		end)
		if okBd and type(text) == "string" and text ~= "" and text ~= "Not available!" then
			out.breakdown = text
		end
	end

	-- modifier list, e.g. "C980, 55% Mini, Overhead"
	if type(GetPlayerOptionsString) == "function" then
		local okMods, modsText = pcall(function()
			return GetPlayerOptionsString(PlayerEnum(pn))
		end)
		if okMods and type(modsText) == "string" and modsText ~= "" then
			out.mods = Truncate(modsText, 120)
		end
	end

	return out
end

-- Whole-course reduced detail (PROTOCOL.md §3.10 "Course detail"). A course is one SL
-- stage, so current.storage[pn] spans every entry: the offset histogram, timing stats and
-- per-column judgments are exact course-wide. The scatter's seconds run continuously over
-- the whole course -- SL adds the preceding entries' lengths to every stored second in
-- course mode (R §16c, correcting §15d) -- so graphMeta scales x to the largest timeCs
-- seen, which is the course length. The per-chart panes (NPS density, life line, stream
-- breakdown) do not map to a multi-song course and are omitted; mods are constant across
-- the course and kept. Assigns the forward-declared upvalue OnEvaluationNonstop calls.
function CourseDetailFor(pn)
	local storage = current.storage[pn] or {}
	local offsets, maxCs, histogram = MapOffsets(storage)
	local totalSec = Round(maxCs / 100, 1)
	local meta = {
		firstSecond = 0,
		chartStartSecond = 0,
		lastSecond = totalSec,
		totalSeconds = math.max(0, totalSec),
	}
	if type(storage.DeathSecond) == "number" then
		meta.deathSecond = Round(math.max(0, storage.DeathSecond), 1)
	end
	local out = {
		offsets = offsets,
		histogram = histogram,
		columns = MapColumns(storage),
		lifeRecord = {},
		npsPerMeasure = {},
		peakNps = 0,
		graphMeta = meta,
	}
	if type(GetPlayerOptionsString) == "function" then
		local okMods, modsText = pcall(function()
			return GetPlayerOptionsString(PlayerEnum(pn))
		end)
		if okMods and type(modsText) == "string" and modsText ~= "" then
			out.mods = Truncate(modsText, 120)
		end
	end
	return out
end

local function OnEvaluation()
	if dormant or not config or not session or not current or current.completed then
		return
	end
	-- Course entries never finalize here: their last entry ends on
	-- ScreenEvaluationNonstop (OnEvaluationNonstop) and mid-course boundaries on
	-- CurrentSongChanged. Guard on the play's own course tag, not global state.
	if current.course then
		return
	end
	current.completed = true

	local isCasual = (SL.Global.GameMode == "Casual")
	local perComplete, perDetail = {}, {}
	local haveComplete, haveDetail = false, false
	for _, pn in ipairs(JoinedPlayers()) do
		if current.songIds[pn] then
			local pss = STATSMAN:GetCurStageStats():GetPlayerStageStats(PlayerEnum(pn))
			if pss then
				perComplete[pn] = CompleteFor(pn, pss)
				haveComplete = true
				if not isCasual then
					perDetail[pn] = DetailFor(pn, pss)
					haveDetail = true
				end
			end
		end
	end
	if not haveComplete then
		return
	end

	Emit("song_complete", { play = current.play, songId = current.topSongId, perPlayer = perComplete })
	if haveDetail then
		Emit("song_detail", { play = current.play, songId = current.topSongId, perPlayer = perDetail })
	end
	EmitSummary()
end

-- ------------------------------------------------------------------------
-- screen tracking + session end (the lobby's disconnect screens)

local END_SCREENS = {
	ScreenTitleMenu = true,
	ScreenGameOver = true,
	ScreenNameEntryTraditional = true,
	ScreenOptionsService = true,
}

-- Screens that legitimately follow gameplay: reaching one is a completion, not an
-- abort. Courses evaluate on ScreenEvaluationNonstop, single songs on
-- ScreenEvaluationStage (R 15d).
local EVAL_SCREENS = {
	ScreenEvaluationStage = true,
	ScreenEvaluationNonstop = true,
}

-- Song/course selection wheels. Landing on one with a play still "in progress" means the
-- player abandoned that play (backed out). We normally catch that on the direct
-- gameplay->non-eval edge below, but some hardware back-outs transit an intermediate screen,
-- so that edge is not always the one OnScreenChanged observes (found in live course testing:
-- the aborted entry stayed open and the next start folded into the same course). Arriving
-- back at a wheel with an open play is the reliable fallback signal. A normal finish sets
-- current.completed first (OnEvaluation/FinalizeCourseEntry), so this never fires on a
-- completed play; a restart stays on ScreenGameplay, so it never fires there either.
local ABANDON_SCREENS = {
	ScreenSelectMusic = true,
	ScreenSelectCourse = true,
}

local function OnScreenChanged()
	local screen = SCREENMAN:GetTopScreen()
	local name = screen and screen:GetName() or ""
	if name == curScreen then
		return
	end
	prevScreen, curScreen = curScreen, name
	Log("DIAG screen " .. tostring(prevScreen) .. " -> " .. tostring(name))

	-- Escaping out of gameplay without reaching evaluation abandons the play: tell the EBS
	-- so the row doesn't stay "playing" forever. For a course this aborts only the entry in
	-- progress (later entries never start). Two triggers: the direct gameplay->non-eval edge,
	-- and (fallback) arriving back at a selection wheel with a play still open when that
	-- direct edge was missed. Restarts don't trip this (gameplay->gameplay keeps curScreen).
	if session and current and not current.completed
		and ((prevScreen == "ScreenGameplay" and not EVAL_SCREENS[name]) or ABANDON_SCREENS[name]) then
		current.completed = true
		Emit("song_abort", { play = current.play, songId = current.topSongId })
	end

	if session and END_SCREENS[name] then
		EndSession("screen")
	end
	UpdateStatus()
end

-- ------------------------------------------------------------------------
-- module actors (loader contract: table of ScreenName → Actor; actors live
-- in ScreenSystemLayer and ModuleCommand fires on entry to the named screen)

local t = {}

t["ScreenSelectMusic"] = Def.ActorFrame{
	ModuleCommand = function(self)
		Safely(function()
			Init()
			if dormant or not config or GAMESTATE:IsDemonstration() then
				UpdateStatus()
				return
			end
			EnsureConnected()
			if not session then
				StartSession()
			else
				SyncPlayers()
			end
			UpdateStatus()
		end)
	end,
	-- broadcast: fires on every screen change, on every screen
	ScreenChangedMessageCommand = function(self)
		Safely(OnScreenChanged)
	end,
	-- ScreenSystemLayer teardown = game exit / theme change: best-effort goodbye
	OffCommand = function(self)
		Safely(function()
			if session then
				EndSession("shutdown")
			end
			if ws then
				ws:Close()
				ws = nil
			end
			connected = false
		end)
	end,

	-- The connection indicator. Lives in ScreenSystemLayer (drawn above every
	-- screen) so UpdateStatus() keeps it hidden everywhere except the song
	-- wheel, and only when the hidden ini Debug flag is set. Adjust xy/zoom here if
	-- it collides with another theme element.
	Def.BitmapText{
		Font = "Common Normal",
		InitCommand = function(self)
			statusActor = self
			self:xy(SCREEN_LEFT + 14, SCREEN_TOP + 44)
			self:zoom(0.65)
			self:halign(0)
			self:shadowlength(0.4)
			self:visible(false)
			Safely(UpdateStatus)
		end,
	},
}

-- Course-mode wheel (SL routes course mode here instead of ScreenSelectMusic --
-- SL-Branches.lua SelectMusicOrCourse). Same session anchor as the music wheel, so
-- booting straight into course mode connects/inits before gameplay and the Debug
-- indicator has a loaded config to show. The indicator BitmapText and OffCommand
-- live once on the ScreenSelectMusic actor (system layer, always loaded).
t["ScreenSelectCourse"] = Def.Actor{
	ModuleCommand = function(self)
		Safely(function()
			Init()
			if dormant or not config or GAMESTATE:IsDemonstration() then
				UpdateStatus()
				return
			end
			EnsureConnected()
			if not session then
				StartSession()
			else
				SyncPlayers()
			end
			UpdateStatus()
		end)
	end,
}

t["ScreenGameplay"] = Def.Actor{
	ModuleCommand = function(self)
		Safely(OnGameplayStart)
	end,
	JudgmentMessageCommand = function(self, params)
		Safely(function()
			OnJudgment(params)
		end)
	end,
	-- Course entry boundary (R 15d): fires whenever the engine swaps the current
	-- song -- on every screen (wheel hovers included), so OnCourseSongChanged gates
	-- hard on an active course play during gameplay.
	CurrentSongChangedMessageCommand = function(self)
		Safely(OnCourseSongChanged)
	end,
}

t["ScreenEvaluationStage"] = Def.Actor{
	ModuleCommand = function(self)
		Safely(OnEvaluation)
	end,
}

-- Course/marathon evaluation screen: finalizes the course's last entry (R 15d).
t["ScreenEvaluationNonstop"] = Def.Actor{
	ModuleCommand = function(self)
		Safely(OnEvaluationNonstop)
	end,
}

return t
