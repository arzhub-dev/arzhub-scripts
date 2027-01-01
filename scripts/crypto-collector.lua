script_name('Crypto Collector')
script_author('ArzHub')
script_version('4.0.0')
script_url('https://arzhub.top/hub/crypto-collector')

local sampev = require("samp.events")
local inicfg = require('inicfg')
local moonloader = require('moonloader')  -- Needed for moonloader.download_status (the update check).
-- The window is built on mimgui, and not everyone has it. Hence the pcall: with no library the script still works like 2.3.0 - collection, history, settings from the ini, output to the chat.
local hasWindow, imgui = pcall(require, 'mimgui')
if not hasWindow then imgui = nil end
local encoding = require('encoding')
encoding.default = 'UTF-8'
local cyr = encoding.CP1251
local u8 = encoding.UTF8  -- imgui wants UTF-8, while the chat and the clipboard want CP1251.

-- CONSTANTS
-- Dialogs are recognized by title, not by id. A server update shifted the ids and collection stalled on the foreign-dialog guard. MiningToolFixed does the same.
local DIALOG_HOUSE_LIST = 'houses'
local DIALOG_CARDS_LIST = 'cards'
local DIALOG_CARD_ACTION = 'action'
local DIALOG_WITHDRAW = 'withdraw'

--- Dialog kind by title, or nil for a foreign dialog. Color tags and hyphens are stripped: the server inserts them unpredictably.
local function dialogKind(title)
	local clean = tostring(title):gsub('{%x%x%x%x%x%x}', ''):gsub('%-', '')
	if clean:find('Выбор дома', 1, true) then return DIALOG_HOUSE_LIST end
	if clean:find('Выберите видеокарту', 1, true) then return DIALOG_CARDS_LIST end
	if clean:find('Вывод прибыли', 1, true) then return DIALOG_WITHDRAW end
	if clean:find('Стойка №%d+ | Полка №%d+') then return DIALOG_CARD_ACTION end
	return nil
end

-- Folder under moonloader\\config holding every file of the script.
local CONFIG_SUB = 'ArzHub\\crypto-collector'

-- One-time move of the whole folder from the old place, before the first read; a failed move keeps the old folder and is retried next load.
do
	local base = getWorkingDirectory() .. '\\config\\'
	local old, new = base .. 'TheMY3\\crypto', base .. CONFIG_SUB
	if not doesDirectoryExist(new) and doesDirectoryExist(old) then
		createDirectory(base .. 'ArzHub')
		if not os.rename(old, new) then
			print('config move failed, still using ' .. old)
			CONFIG_SUB = 'TheMY3\\crypto'
		end
	end
end

local CONFIG_FILE = CONFIG_SUB .. '\\config.ini'
local DEBUG_TARGETS = {chat = true, log = true, both = true}
local CHAT_SUMMARY_MODES = {short = true, full = true, off = true}
local config = {
	settings = {
		-- No CEF packets at all: no progress ticker, no popup notifications. Results still go to the chat, so a remote/headless client loses nothing it could have seen.
		silent = false,
		-- 0 off, 1 key stages, 2 stages plus raw CEF strings (noisy - one ticker row per second).
		debug_level = 0,
		-- 'chat' | 'log' | 'both'. 'log' means the moonloader console plus our own file.
		debug_target = 'log',
		-- Cooling thresholds in percent: below urgent = red, below soon = orange.
		cooling_urgent = 20,
		cooling_soon = 50,
		-- Electricity account thresholds in MILLIONS (the account tops out at 60).
		balance_urgent = 12,
		balance_soon = 30,
		-- House numbers to skip during collection, comma-separated (e.g. "821,456").
		ignored_houses = '',
		-- Start a run on a timer: every auto_interval_hours after a finished run, auto_retry_minutes after an aborted one or a busy player.
		auto_collect = false,
		auto_interval_hours = 4,
		auto_retry_minutes = 5,
		-- Per-house summary in the chat after a run: 'full' (every house), 'short' (only houses that need attention, every house without mimgui) or 'off' (the total only).
		chat_summary = 'full',
		-- Results to the player's own Telegram bot.
		telegram = false,
		telegram_token = '',
		telegram_chat = '',
	}
}
-- Mirrors of config.settings, kept as plain locals because debugLog reads them on every line.
local DEBUG_LEVEL = config.settings.debug_level
local DEBUG_TARGET = config.settings.debug_target

-- Maintenance and balance thresholds. The values come from the config (loadConfig), these are only the initial ones - they double as the defaults when the file is missing.
local COOLING_URGENT = 20        -- Needs servicing urgently, %.
local COOLING_SOON = 50          -- Needs servicing soon, %.
local BALANCE_URGENT = 12000000  -- Top up the account urgently.
local BALANCE_SOON   = 30000000  -- Top up the account soon.
local BALANCE_MAX_MLN = 60       -- Electricity account ceiling, millions (the stepper scale).
local AUTO_INTERVAL_MAX = 24     -- Hours, the upper bound of the auto-collect interval.
local AUTO_RETRY_MAX = 60        -- Minutes, the upper bound of the auto-collect retry.

--- 'urgent' or 'soon' when the house account needs topping up, nil while it is fine.
local function balanceLevel(balance)
	if balance < BALANCE_URGENT then return 'urgent' end
	if balance < BALANCE_SOON then return 'soon' end
end

-- Live progress ticker (CEF damageInformer): resending with the same id updates the row in place, and it fades out showTime ms after the last update.
-- Single row: name = house counter, badge = cards state.
local TICKER_ID = 690100  -- The server countdown timer occupies 690000.
local TICKER_SHOW_TIME = 7000
local TICKER_BADGE_COLOR = '#32CD32'  -- The badge shows the collected total.

local tag = '{FFA31A}[ArzHub] Crypto Collector{FFFFFF}: '
local SITE_URL = 'https://arzhub.top/hub/crypto-collector'  -- The link in the help tab.

-- Made one level at a time: config\\ArzHub may not exist yet either.
local function configDir()
	local dir = getWorkingDirectory() .. '\\config'
	for part in CONFIG_SUB:gmatch('[^\\]+') do
		dir = dir .. '\\' .. part
		if not doesDirectoryExist(dir) then
			createDirectory(dir)
		end
	end
	return dir
end

--- Path of the standalone debug log (see debugLog for why it lives next to moonloader.log).
local function debugFilePath()
	return configDir() .. '\\debug.log'
end

--- Whole file as a string, or nil when it is not there. Shared by the history/config readers and by the update check.
local function readFile(path)
	local f = io.open(path, 'rb')
	if not f then return nil end
	local content = f:read('*a')
	f:close()
	return content
end

--- Clamp a hand-edited ini number into range, falling back when it is not a number at all.
local function asNumber(value, fallback, min, max)
	local n = tonumber(value)
	if not n then return fallback end
	return math.max(min, math.min(max, math.floor(n)))
end

--- Coerce an ini value to a boolean: for a hand-edited file inicfg may hand back a string.
local function asBool(value, fallback)
	if type(value) == 'boolean' then return value end
	if value == 'true' or value == '1' or value == 1 then return true end
	if value == 'false' or value == '0' or value == 0 then return false end
	return fallback
end

--- Load settings from the ini, falling back to the defaults above for anything missing or out of range. Hand-edited files are expected, so every value is validated.
local function loadConfig()
	local loaded = inicfg.load(config, CONFIG_FILE)
	if type(loaded) == 'table' and type(loaded.settings) == 'table' then
		config = loaded
	end
	local s = config.settings
	s.silent = asBool(s.silent, false)
	s.debug_level = asNumber(s.debug_level, 0, 0, 2)
	s.debug_target = DEBUG_TARGETS[tostring(s.debug_target)] and s.debug_target or 'log'
	s.cooling_urgent = asNumber(s.cooling_urgent, 20, 0, 100)
	s.cooling_soon = asNumber(s.cooling_soon, 50, 0, 100)
	s.balance_urgent = asNumber(s.balance_urgent, 12, 0, BALANCE_MAX_MLN)
	s.balance_soon = asNumber(s.balance_soon, 30, 0, BALANCE_MAX_MLN)
	-- "Urgent" cannot be milder than "soon" - otherwise the orange band disappears.
	s.cooling_urgent = math.min(s.cooling_urgent, s.cooling_soon)
	s.balance_urgent = math.min(s.balance_urgent, s.balance_soon)
	s.ignored_houses = tostring(s.ignored_houses or '')
	s.auto_collect = asBool(s.auto_collect, false)
	s.auto_interval_hours = asNumber(s.auto_interval_hours, 4, 1, AUTO_INTERVAL_MAX)
	s.auto_retry_minutes = asNumber(s.auto_retry_minutes, 5, 1, AUTO_RETRY_MAX)
	s.chat_summary = CHAT_SUMMARY_MODES[tostring(s.chat_summary)] and s.chat_summary or 'full'

	s.telegram = asBool(s.telegram, false)
	s.telegram_token = tostring(s.telegram_token or '')
	-- inicfg hands digits back as a number; a long group id must not turn into 1e+15.
	s.telegram_chat = type(s.telegram_chat) == 'number' and string.format('%.0f', s.telegram_chat) or tostring(s.telegram_chat or '')

	DEBUG_LEVEL, DEBUG_TARGET = s.debug_level, s.debug_target
	COOLING_URGENT, COOLING_SOON = s.cooling_urgent, s.cooling_soon
	BALANCE_URGENT = s.balance_urgent * 1000000
	BALANCE_SOON = s.balance_soon * 1000000
end

--- Persist settings. configDir() is called first because inicfg will not create the subfolder.
local function saveConfig()
	configDir()
	return inicfg.save(config, CONFIG_FILE)
end

--- Ignored house numbers as a set, keyed by the number as a string.
local function parseIgnoredHouses()
	local ignored = {}
	for numStr in config.settings.ignored_houses:gmatch('[^,]+') do
		local trimmed = numStr:match('^%s*(%d+)%s*$')
		if trimmed then ignored[trimmed] = true end
	end
	return ignored
end

--- Persist an ignored-house set back into the comma-separated string, sorted for a stable ini diff.
local function saveIgnoredHouses(ignored)
	local list = {}
	for numStr in pairs(ignored) do table.insert(list, numStr) end
	table.sort(list, function(a, b) return tonumber(a) < tonumber(b) end)
	config.settings.ignored_houses = table.concat(list, ',')
	saveConfig()
end

local function addIgnoredHouse(numStr)
	local ignored = parseIgnoredHouses()
	if not ignored[numStr] then
		ignored[numStr] = true
		saveIgnoredHouses(ignored)
	end
end

local function removeIgnoredHouse(numStr)
	local ignored = parseIgnoredHouses()
	if ignored[numStr] then
		ignored[numStr] = nil
		saveIgnoredHouses(ignored)
	end
end

loadConfig()

-- Where the current debug line comes from: set by the event handlers and by the main loop. Shows whether a CEF send happened inside a RakNet callback or on the main tick.
local debugCtx = 'main'
local cefSeq = 0  -- Running number of visualCEF calls, to pair the CEF> and CEF< markers.
local visualCEF   -- Defined below, but the ticker declared above already needs it.

-- Debug output.
---@param message string raw UTF-8 text, may carry {RRGGBB} tags for the chat output.
---@param level number|nil minimal DEBUG_LEVEL required to print (default 1).
---@param encoded boolean|nil true if message is already CP1251 (skip the conversion).
local function debugLog(message, level, encoded)
	if DEBUG_LEVEL < (level or 1) then
		return
	end
	local cp = encoded and message or cyr(message)
	if DEBUG_TARGET ~= 'log' then
		sampAddChatMessage(tag .. '{808080}[DEBUG] ' .. cp, -1)
	end
	if DEBUG_TARGET ~= 'chat' then
		-- Console and file get no color tags, but they do get a timestamp and the calling context.
		local plain = string.format('%s[%s] %s', os.date('[%H:%M:%S] '), debugCtx, (cp:gsub('{%x%x%x%x%x%x}', '')))
		print(plain)
		-- Reopened and closed on every line on purpose: a hard crash must not eat the tail, and nobody promises moonloader.log is flushed per line.
		local f = io.open(debugFilePath(), 'a')
		if f then
			f:write(plain .. '\n')
			f:close()
		end
	end
end

-- Collection run state.
local isEnabled = false  -- A collection run is in progress.
local collectingHouses = {}  -- Houses to walk through.
local currentHouseIndex = 0  -- Current house index.
local currentHouseCollected = {btc = 0, asc = 0}  -- Collected from the current house.
local isCollecting = false  -- Card collection mode.
local cryptoAnalysys = {btc = 0, asc = 0}  -- Crypto collected over the run.
local isMiningToolActive = false  -- Whether MiningTool was active at startup.
local expectedDialog = nil  -- Kind of the expected dialog, the guard against a foreign one.
local flashminerRetry = nil  -- {at, step}: /flashminer sent from main() if the house list has not come back after a refusal.
local spareListUntil = 0  -- Until this os.clock() one house list we did not ask for is hidden instead of stopping the run.
local finishDue = false  -- The last house was refused: main() finishes the run, not the chat hook.
local stopDue = nil  -- Reason a hook ended the run (no flash drive, no houses): main() stops it and turns auto-collect off, not the hook.
local clickedHouse = nil  -- Index of the house just clicked in the list, until its cards dialog or a refusal comes.
local isEnablingInHouse = false  -- Card-enabling phase in the current house.
local enabledCardsCount = 0  -- Cards enabled during the session.
local houseProfitableCards = 0  -- Cards with profit >= 1 in the current house (ticker total).
local houseCollectedCards = 0  -- Cards withdrawn in the current house (ticker progress).
-- Ticker state: rows are resent every second the way the server does it, while events only change the content.
local ticker = {active = false, cardsText = '...', lastSent = 0, pay = nil}  -- pay: {name, badge, last} of an electricity top-up instead of the collection.
local runStartedAt = 0  -- os.time() when the run started, needed for the duration.
local lastProgressAt = 0  -- os.time() of the start or the last dialog of the run, for the stall watchdog.
local runId = 0  -- Bumped on every start, so a thread of a stopped run cannot act on the next one.
local STALL_TIMEOUT = 15  -- Seconds without any dialog before a run counts as aborted.

-- Auto-collect (timer) state. Module level on purpose: main() only ticks it.
local AUTO_COUNTDOWN = 10       -- Seconds between the chat warning and the start.
local AUTO_SPAWN_GRACE = 120    -- Seconds after spawning before a start: login and spawn windows come first.
-- The same sentence in the settings note and on the help tab, built from the constants so it cannot drift.
local AUTO_TIMING_NOTE = 'Перед стартом в чате отсчёт ' .. AUTO_COUNTDOWN .. ' сек, после входа в игру сбор ждёт ' .. AUTO_SPAWN_GRACE / 60 .. ' мин.'
local auto = {
	lastTs = nil,        -- os.time() of the end of the last run, nil when there is none.
	lastStatus = nil,    -- 'success' | 'fail' of that run.
	nextAt = 0,          -- os.time() of the next attempt.
	countdownAt = nil,   -- os.clock() when the countdown ends and the run starts.
	spawnedAt = nil,     -- os.time() since the player is in game and spawned, nil while not.
	waitReason = nil,    -- Why the last attempt was put off, for the settings status line.
	paying = nil,        -- Whether an electricity top-up is going on, set next to it.
}

local function autoIntervalSec()
	return config.settings.auto_interval_hours * 3600
end

local function autoRetrySec()
	return config.settings.auto_retry_minutes * 60
end

--- Next attempt from the last run: the interval after a finished one, the retry after an aborted one, right away with no history.
local function recomputeAutoNext()
	auto.waitReason = nil
	if not auto.lastTs then
		auto.nextAt = 0
	elseif auto.lastStatus == 'success' then
		auto.nextAt = auto.lastTs + autoIntervalSec()
	else
		auto.nextAt = auto.lastTs + autoRetrySec()
	end
end

--- "2 ч 14 мин", "5 мин", "40 сек" (raw UTF-8).
local function formatWait(seconds)
	seconds = math.max(0, math.floor(seconds))
	if seconds >= 3600 then
		local minutes = math.floor(seconds % 3600 / 60)
		local hours = math.floor(seconds / 3600) .. ' ч'
		return minutes > 0 and hours .. ' ' .. minutes .. ' мин' or hours
	end
	if seconds >= 60 then
		return math.ceil(seconds / 60) .. ' мин'
	end
	return seconds .. ' сек'
end

--- The one switch behind the checkbox, /crauto and /crstop.
local function setAutoCollect(on)
	config.settings.auto_collect = on
	auto.countdownAt = nil
	auto.failing = false
	recomputeAutoNext()
	saveConfig()
	debugLog('автосбор: ' .. (on and 'включён' or 'выключен'))
end

--- Why a start cannot happen now, or nil. Second value: whether to defer by the retry - out of game or just spawned is waited out, a busy player or a running collection is deferred. The pause menu is not a blocker on purpose: an AFK player often sits in it.
local function autoBlocker()
	if not auto.spawnedAt then return 'вы не в игре', false end
	if os.time() - auto.spawnedAt < AUTO_SPAWN_GRACE then return 'прошло меньше ' .. formatWait(AUTO_SPAWN_GRACE) .. ' после входа', false end
	if isEnabled then return 'идёт сбор', true end
	if auto.paying() then return 'идёт пополнение', true end
	if auto.calling() then return 'узнаю курс в банке', false end
	if sampIsDialogActive() or sampIsChatInputActive() then return 'открыт диалог или чат', true end
	return nil
end

--- Note why the start waits; with defer the attempt also moves out by the retry.
local function holdAuto(reason, defer)
	auto.waitReason = reason
	if defer then
		auto.nextAt = os.time() + autoRetrySec()
		debugLog('автосбор: отложен (' .. reason .. '), повтор через ' .. formatWait(autoRetrySec()))
	end
end

--- One main() tick of the timer: spawn tracking, the readiness check, the countdown, the start. Nothing here runs from a hook.
local function tickAutoCollect()
	if sampGetGamestate() == 3 and sampIsLocalPlayerSpawned() then
		auto.spawnedAt = auto.spawnedAt or os.time()
	else
		auto.spawnedAt = nil
	end
	if not config.settings.auto_collect then
		return
	end
	-- The same check opens the countdown and closes it: a player who got busy in those seconds is not started on.
	local countingDown = auto.countdownAt ~= nil
	if countingDown and os.clock() < auto.countdownAt or not countingDown and os.time() < auto.nextAt then
		return
	end
	auto.countdownAt = nil
	local reason, defer = autoBlocker()
	if reason then
		holdAuto(reason, defer)
		return
	end
	auto.waitReason = nil
	if countingDown then
		debugLog('автосбор: старт')
		startCryptoCollection()
	else
		auto.countdownAt = os.clock() + AUTO_COUNTDOWN
		sampAddChatMessage(tag .. cyr('{FFC870}Автосбор через ' .. formatWait(AUTO_COUNTDOWN) .. '.{FFFFFF} Отключить: {FFC870}/crstop'), -1)
	end
end

--- Build one damageInformer row object (texts must be CP1251-encoded).
---@param rowId number
---@param name string white label, CEF renders it uppercase.
---@param value string green text rendered to the LEFT of the name ('' = none).
---@param badgeText string
---@param badgeColor string '#RRGGBB', background color of the badge.
---@param showTime number|nil row lifetime in ms (default TICKER_SHOW_TIME).
local function tickerRowJson(rowId, name, value, badgeText, badgeColor, showTime)
	local safeText = badgeText:gsub('\\', '\\\\'):gsub('"', '\\"')
	return string.format(
		'{"type":"incoming","id":%d,"name":"%s","nameColor":"#FFFFFF","value":"%s","valueColor":"#32CD32","imageType":0,"imageId":-1,"showTime":%d,"tag":"%s","tagTextColor":"#000000","tagBackgroundColor":"%s"}',
		rowId, name, value, showTime or TICKER_SHOW_TIME, safeText, badgeColor
	)
end

--- Resend the single ticker row: name = house counter and cards state, badge = collected total, and the badge color encodes the phase. Mirrors the server countdown mechanics: one row, same id, a resend once per second.
---@param showTime number|nil row lifetime in ms for this send (default TICKER_SHOW_TIME).
local function sendTickerRows(showTime)
	-- Silent mode: bail out before building the row, nothing downstream needs it.
	if config.settings.silent then
		return
	end
	local name, badge
	if ticker.pay then
		name, badge = ticker.pay.name, ticker.pay.badge
	else
		name = #collectingHouses > 0
			and string.format('Дом %d/%d · %s', currentHouseIndex, #collectingHouses, ticker.cardsText)
			or 'Поиск домов...'
		local collectedParts = {}
		if cryptoAnalysys.btc > 0 then
			table.insert(collectedParts, '+' .. cryptoAnalysys.btc .. ' BTC')
		end
		if cryptoAnalysys.asc > 0 then
			table.insert(collectedParts, '+' .. cryptoAnalysys.asc .. ' ASC')
		end
		-- No badge at all until something is collected.
		badge = #collectedParts > 0 and 'всего ' .. table.concat(collectedParts, ' ') or ''
	end
	if badge ~= '' then
		name = name .. ' ·'
	end
	-- The second executeEvent argument is a template-literal STRING in backticks, not a raw array.
	local str = string.format(
		'window.executeEvent(\'event.damageInformer.initializeDamageInfo\', `[%s]`);',
		tickerRowJson(TICKER_ID, cyr(name), '', cyr(badge), TICKER_BADGE_COLOR, showTime)
	)
	-- Already CP1251: name and badge went through cyr, converting them twice is not allowed.
	debugLog('ticker OUT: ' .. str, 2, true)
	visualCEF(str, true)
	ticker.lastSent = os.clock()
end

--- Stop the ticker: a final resend with a short lifetime so the row fades quickly instead of hanging for the full TICKER_SHOW_TIME.
local function stopTicker()
	ticker.active = false
	sendTickerRows(2500)
end

--- Update the ticker content and push it immediately.
---@param cardsText string raw UTF-8 for the cards slot in the name, encoded on send.
local function updateTicker(cardsText)
	ticker.active = true
	ticker.cardsText = cardsText
	sendTickerRows()
end

-- Local history in two files with different jobs: history.jsonl - one run per line, full per-house detail, ages out and gets trimmed; daily.json - per-day totals, tiny, kept forever. Details are what a player wants for recent runs, while the day totals are what the "all time" period needs, and they cost about 50 bytes a day, so nothing is ever really lost.
local HISTORY_TRIM_BYTES = 1024 * 1024  -- Trim once the detail file passes ~1 MB.
local HISTORY_KEEP = 500                -- How many of the newest records survive a trim.

local function historyPath()
	return configDir() .. '\\history.jsonl'
end

-- The per-day totals: amounts are gathered in memory, main() writes them.
local daily = {
	SAVE_DELAY = 5,  -- Seconds between the first gathered amount and the write: a top-up credits dozens of payments in a row.
	pending = {},    -- Day key -> amounts by field, not in the file yet.
	saveAt = nil,    -- os.clock() of the next write.
	onSaved = nil,   -- Set by the window: gets the new totals and whether a collection is among them.
	latest = {btcRate = true, ascRate = true, rateAt = true},  -- Fields where a new value replaces the old one, the rest add up.
}

function daily.path()
	return configDir() .. '\\daily.json'
end

--- Every day of the file, an empty table when there is none yet.
---@return table|nil days nil when the file is there but cannot be read now
function daily.read()
	local path = daily.path()
	if not doesFileExist(path) then
		if not doesFileExist(path .. '.tmp') then return {} end
		-- A write that stopped between the remove and the rename: the whole file is in .tmp.
		if not os.rename(path .. '.tmp', path) then return nil end
	end
	local content = readFile(path)
	if not content then return nil end
	local ok, decoded = pcall(decodeJson, content)
	if ok and type(decoded) == 'table' then return decoded end
	-- Broken: kept aside, the totals start anew.
	return os.rename(path, path .. '.broken-' .. os.time()) and {} or nil
end

--- Read the run history, skipping unparsable lines. A hard crash can leave the last line torn, and that must cost one record rather than the whole file. Oldest first.
---@return table[]
local function readHistory()
	local runs = {}
	local f = io.open(historyPath(), 'r')
	if not f then
		return runs
	end
	for line in f:lines() do
		if line ~= '' then
			local ok, record = pcall(decodeJson, line)
			if ok and type(record) == 'table' then
				table.insert(runs, record)
			end
		end
	end
	f:close()
	return runs
end

--- Seed the auto-collect timer from the newest parsable run, so it survives a reload, a relog and a game restart. Only the last 3 lines are decoded: a torn last line falls back to the one before it.
local function loadLastRun()
	local tail = {}
	local f = io.open(historyPath(), 'r')
	if f then
		for line in f:lines() do
			if line ~= '' then
				tail[#tail + 1] = line
				if #tail > 3 then table.remove(tail, 1) end
			end
		end
		f:close()
	end
	auto.lastTs, auto.lastStatus = nil, nil
	for i = #tail, 1, -1 do
		local ok, record = pcall(decodeJson, tail[i])
		if ok and type(record) == 'table' and tonumber(record.ts) then
			-- A clock that ran ahead when the run was written must not push the timer past the interval.
			auto.lastTs, auto.lastStatus = math.min(tonumber(record.ts), os.time()), record.status
			break
		end
	end
	recomputeAutoNext()
end
loadLastRun()

--- Append one run, then trim if the file outgrew HISTORY_TRIM_BYTES. Appending cannot corrupt what is already written, which matters in a script that sometimes takes the game down mid-run.
local function appendHistory(run)
	-- One run per line is the whole contract, so any newline inside the record breaks it.
	local encoded = encodeJson(run):gsub('[\r\n]', ' ')
	local f = io.open(historyPath(), 'a')
	if not f then
		debugLog('appendHistory: не удалось открыть ' .. historyPath())
		return
	end
	f:write(encoded .. '\n')
	local size = f:seek('end')
	f:close()

	if not size or size <= HISTORY_TRIM_BYTES then
		return
	end

	local runs = readHistory()
	local first = math.max(1, #runs - HISTORY_KEEP + 1)
	local kept = {}
	for i = first, #runs do
		table.insert(kept, (encodeJson(runs[i]):gsub('[\r\n]', ' ')))
	end
	local tmpPath = historyPath() .. '.tmp'
	local out = io.open(tmpPath, 'w')
	if not out then
		debugLog('appendHistory: не удалось открыть ' .. tmpPath .. ' для обрезки')
		return
	end
	out:write(table.concat(kept, '\n') .. '\n')
	out:close()
	os.remove(historyPath())
	os.rename(tmpPath, historyPath())
	debugLog(string.format('appendHistory: история обрезана, осталось %d записей', #kept))
end

function daily.merge(into, amounts)
	for field, amount in pairs(amounts) do
		into[field] = daily.latest[field] and amount or (tonumber(into[field]) or 0) + amount
	end
end

function daily.today()
	return os.date('%Y-%m-%d', os.time())
end

--- Add amounts to today. Local time on purpose: the player thinks in their own day, not in UTC.
---@param amounts table<string, number> any of btc, asc, runs, electricity, btcRate, ascRate, rateAt.
function daily.add(amounts)
	local day = daily.today()
	local sums = daily.pending[day] or {}
	daily.pending[day] = sums
	daily.merge(sums, amounts)
	daily.saveAt = daily.saveAt or os.clock() + daily.SAVE_DELAY
end

--- Put the days into the file through .tmp: a torn totals file loses every day at once.
---@return boolean written false leaves the old file as it was.
function daily.write(days)
	local path, encoded = daily.path(), encodeJson(days)
	local out = io.open(path .. '.tmp', 'w')
	if not out then return false end
	local written = out:write(encoded)
	if not (out:close() and written) then
		os.remove(path .. '.tmp')
		return false
	end
	if doesFileExist(path) and not os.remove(path) then return false end
	-- A failure here is not a loss: daily.read picks .tmp up.
	os.rename(path .. '.tmp', path)
	return true
end

--- Write what is gathered; after a failure it stays for the next try.
function daily.flush()
	if not next(daily.pending) then return end
	local days, hasRun = daily.read(), false
	for day, sums in pairs(days and daily.pending or {}) do
		local entry = type(days[day]) == 'table' and days[day] or {btc = 0, asc = 0, runs = 0}
		days[day] = entry
		hasRun = hasRun or sums.runs ~= nil
		daily.merge(entry, sums)
	end
	if not days or not daily.write(days) then
		debugLog('daily.flush: не удалось ' .. (days and 'записать ' or 'прочитать ') .. daily.path())
		daily.saveAt = os.clock() + daily.SAVE_DELAY
		return
	end
	daily.pending, daily.saveAt = {}, nil
	if daily.onSaved then daily.onSaved(days, hasRun) end
end

--- Forget every day, the amounts not written yet included.
function daily.clear()
	os.remove(daily.path())
	os.remove(daily.path() .. '.tmp')
	daily.pending, daily.saveAt = {}, nil
end

--- Save the last run stats to a JSON file so other tools can read them.
---@param status 'success' | 'fail'
local function writeLastRunFile(status)
	local houses = {}
	local cardLists = {}  -- Parallel to houses, attached only for the outbox.
	for _, house in ipairs(collectingHouses) do
		if house.hasCards then
			table.insert(cardLists, house.cardList or {})
			table.insert(houses, {
				name = house.name,
				collected = {btc = house.collected.btc, asc = house.collected.asc},
				cards = {
					working = house.cards.working,
					paused = house.cards.paused,
					urgent = house.cards.urgent,
					soon = house.cards.soon
				},
				balance = house.balance,
				balanceRaw = house.balanceRaw  -- Display string for /crstats (":CASH:18.138.307").
			})
		end
	end
	local run = {
		ts = os.time(),
		status = status,
		duration = os.time() - runStartedAt,
		total = {btc = cryptoAnalysys.btc, asc = cryptoAnalysys.asc},
		houses = houses
	}

	-- History first: last-run.json is an outbox the Companion consumes and deletes, while these two are the copies that stay on this machine.
	appendHistory(run)
	daily.add({btc = run.total.btc, asc = run.total.asc, runs = 1})
	daily.flush()
	auto.lastTs, auto.lastStatus = run.ts, status
	recomputeAutoNext()

	-- Per-card detail is for arzhub only: it would bloat history.jsonl, and nothing local reads it.
	for i, house in ipairs(houses) do
		house.cardList = cardLists[i]
	end

	local dir = configDir()
	-- Write to a temp file first so readers never see a half-written JSON.
	local path = dir .. '\\last-run.json'
	local tmpPath = path .. '.tmp'
	local f = io.open(tmpPath, 'w')
	if not f then
		-- Still return the run: callers format the summary from it, and nil would break them.
		debugLog('writeLastRunFile: не удалось открыть ' .. tmpPath)
		return run
	end
	f:write(encodeJson(run))
	f:close()
	os.remove(path)
	os.rename(tmpPath, path)
	debugLog('writeLastRunFile: записан прогон status=' .. status)
	return run
end


--- Format seconds as "2 мин 34 сек" or "45 сек" (raw UTF-8, encode on print).
---@param seconds number
local function formatDuration(seconds)
	seconds = math.max(0, math.floor(seconds or 0))
	if seconds >= 60 then
		return string.format('%d мин %d сек', math.floor(seconds / 60), seconds % 60)
	end
	return seconds .. ' сек'
end

-- ============================================================================
-- ELECTRICITY TOP-UP
-- ============================================================================

-- Everything about paying lives in this one table: the chunk is close to the limit of 200 locals. Hooks only change pay.run and fill pay.reply, main() sends.
local pay = {
	-- Texts the bank windows are recognised by.
	marks = {
		-- The row reads "Пополнить счёт на электричество".
		menuRow = 'на электричество',
		-- The tax, utility and /flashminer lists share the title.
		listHas = 'Баланс',
		listNot = {'Налог', 'налог', 'оммунал', 'Энергия', 'цикл'},
		inputHas = {'электроэнергию', 'Можно пополнить'},
		credited = 'Вы успешно пополнили счёт дома за электроэнергию на',
		noMoney = 'недостаточно денежных средств',
		noBasement = 'нет подвала для майнинга',
		prompt = 'Выберите дом в котором хотите пополнить счёт',
	},
	MIN = 10000,
	MAX = 10000000,
	REPLY_DELAY = 0.1,        -- Seconds between a dialog and the answer.
	TIMEOUT = 5,              -- Seconds without the expected answer before the run stops.
	LIST_WAIT = 1.5,          -- Seconds the server gets to show the house list again before the bank is opened anew.
	REOPEN_PAUSE = 0.5,       -- Seconds from closing a bank window to opening the bank again.
	CLICK_WAIT = 3,           -- Seconds a clicked house gets to open its window; nothing is paid yet, so the click may be repeated.
	MENU_WAIT = 3,            -- Seconds the bank menu gets to open.
	PHONE_VIEW = 'onActiveViewChanged|',  -- The page tells the server which Arizona window is open, 'Phone' among them.
	QUIET = 1.5,              -- Seconds after a stop when a bank window still on its way is closed, not shown.
	LATE = 60,                -- Seconds a credit line is still reported after a stop.
	run = nil,                -- {stage, houses, house, spent, ...} while a top-up goes on.
	view = nil,               -- The list with our row on screen: {id, houses}.
	reply = nil,              -- Dialog answer waiting for main().
	phone = false,            -- Whether the phone is open.
	reported = false,         -- Whether the page has reported a window since the bank was last opened.
	hangUp = nil,             -- os.clock() when main() closes the phone left open by a run.
	quiet = 0,                -- os.clock() until which a late bank window is closed, see QUIET.
	hush = 0,                 -- os.clock() until which the prompt of the last list is still kept out of the chat.
	noBasement = {},          -- Numbers of houses the server refused, passed over while their account shows 0.
	late = 0,                 -- os.clock() until which the missing credit line of the last payment is still expected.
}
pay.creditedRaw = cyr(pay.marks.credited)

function auto.paying() return pay.run ~= nil end

function pay.say(text)
	sampAddChatMessage(tag .. cyr(text), -1)
end

--- "18.138.307", ":CASH:18.138.307 / :CASH:60.000.000", "18 KK 138.307" -> a number (the part before the slash), nil without digits.
function pay.money(text)
	local head = tostring(text or ''):gsub('{%x%x%x%x%x%x}', ''):match('^[^/]*')
	local numbers = {}
	for raw in head:gmatch('%d[%d%.,]*') do
		numbers[#numbers + 1] = tonumber((raw:gsub('[%.,]', '')))
	end
	if numbers[1] and numbers[1] < 1000 and (numbers[2] or head:find('KK', 1, true)) then
		return numbers[1] * 1000000 + (numbers[2] or 0)
	end
	return numbers[1]
end

--- 49800000 -> "49,8 млн".
function pay.mln(value)
	return (string.format('%.1f', value / 1000000):gsub('%.', ',')) .. ' млн'
end

--- 22938994 -> "22.938.994", the way the server shows the account.
---@param separator? string one character, a dot by default.
function pay.grouped(value, separator)
	local digits = tostring(math.floor(tonumber(value) or 0)):reverse():gsub('(%d%d%d)', '%1' .. (separator or '.')):reverse()
	return (digits:gsub('^%D', ''))
end

--- 9567 -> "9 567", the way arzhub.top shows it.
function pay.spaced(value)
	return pay.grouped(value, ' ')
end

--- "34 320 $", "9,0 млн $", "318 млн $".
function pay.shortMoney(value)
	if value < 1000000 then return pay.spaced(value) .. ' $' end
	if value < 100000000 then return pay.mln(value) .. ' $' end
	return pay.spaced(value / 1000000 + 0.5) .. ' млн $'
end

function pay.dollars(value)
	return '$' .. pay.grouped(value)
end

--- The next house to visit and how many are left with it. Every house is opened: only its own window tells the maximum.
function pay.pick(run)
	local first, left = nil, 0
	for _, house in ipairs(run.houses) do
		if not house.done then
			first, left = first or house, left + 1
		end
	end
	return first, left
end

--- Dialog rows the way the server numbers them: blank rows do not count, a list of style 5 has a header.
function pay.rows(style, text)
	local rows = {}
	for line in text:gmatch('[^\r\n]+') do
		if line:find('%S') then rows[#rows + 1] = line end
	end
	return rows, style == 5 and table.remove(rows, 1) or nil
end

--- Vice City accounts are in another currency, its limits and rate are unknown.
function pay.viceCity(text)
	return text:find('CASHV', 1, true) or text:find('VC$', 1, true)
end

--- The bank house list with balances -> {rows, header, houses}, nil for any other dialog.
function pay.parseList(style, title, text)
	local marks = pay.marks
	if dialogKind(title) ~= DIALOG_HOUSE_LIST or not text:find(marks.listHas, 1, true) then return nil end
	for _, word in ipairs(marks.listNot) do
		if text:find(word, 1, true) then return nil end
	end
	local rows, header = pay.rows(style, text)
	local ignored = parseIgnoredHouses()
	-- An empty account may also mean a house without a basement, the list does not tell: those go last, so a refusal cannot hold up the rest.
	local houses, empty = {}, {}
	for i, line in ipairs(rows) do
		local clean = line:gsub('{%x%x%x%x%x%x}', '')
		local number = clean:match('^%s*%[%d+%][^\t]-(%d+)%s*\t')
		local balance = number and pay.money(clean:match('([^\t]*)$'))
		if balance and not ignored[number] and not pay.viceCity(clean) then
			local house = {number = number, index = i - 1, balance = balance}
			if balance > 0 then
				houses[#houses + 1] = house
			elseif not pay.noBasement[number] then
				empty[#empty + 1] = house
			end
		end
	end
	for _, house in ipairs(empty) do houses[#houses + 1] = house end
	return {rows = rows, header = header, houses = houses}
end

function pay.queueReply(id, button, item, input)
	pay.reply = {id = id, button = button, item = item, input = input or '', at = os.clock() + pay.REPLY_DELAY}
end

--- Wait for the next answer of the server. The time counts from the reply that causes it, see pay.tick.
function pay.enter(stage)
	pay.run.stage = stage
	pay.run.deadline = os.clock() + pay.patience(stage)
end

function pay.patience(stage)
	return stage == 'list' and pay.LIST_WAIT or stage == 'input' and pay.CLICK_WAIT or stage == 'menu' and pay.MENU_WAIT or pay.TIMEOUT
end

--- The progress row at the bottom of the screen, the same one the collection uses. Hooks only set it, pay.tick draws: no CEF packets from a hook.
function pay.status(text, last)
	local run = pay.run
	ticker.pay = {name = text, badge = run and run.spent > 0 and 'внесено ' .. pay.mln(run.spent) or '', last = last}
	ticker.lastSent = 0
end

--- The houses are known: pay them one by one. The list stays hidden, its answer is the first house.
function pay.begin(id, houses)
	pay.run = {houses = houses, spent = 0, paidHouses = 0, step = 0}
	pay.say('Пополняю электричество, телефон закроется сам. Остановить: {FFC870}/crstop')
	pay.nextHouse(id, houses)
end

--- End the run with a reason. A list we keep hidden is closed, a window of the player's is not touched.
function pay.stop(reason, foreign)
	local run = pay.run
	local unsent = pay.reply
	pay.run, pay.reply = nil, nil
	pay.hush = os.clock() + 1
	if not foreign then pay.hangUp = os.clock() + pay.REOPEN_PAUSE end
	-- An answer not sent yet: its dialog is closed instead, and a sum that never left is not a payment.
	if unsent then run.pending = nil end
	local hidden = unsent and unsent.id or run.listId
	pay.status('Пополнение остановлено', true)
	if hidden then pay.queueReply(hidden, 0, 0) end
	if not foreign and (not hidden or run.stage == 'menu') then pay.quiet = os.clock() + pay.QUIET end
	if run.pending then pay.late, pay.lateSum = os.clock() + pay.LATE, run.pending end
	local spent = run.spent > 0 and ' Внесено: {FFC870}' .. pay.dollars(run.spent) .. '{FFFFFF}.' or ''
	pay.say('{FF5555}Пополнение остановлено{FFFFFF}' .. (reason and ': ' .. reason or '') .. '.' .. spent)
	if run.pending then
		pay.say('{D8D8D8}Последний платёж ' .. pay.dollars(run.pending) .. ' не подтверждён, проверьте баланс дома.')
	end
end

--- Answer a fresh house list: the next house, or the end of the run.
function pay.nextHouse(id, fresh)
	local run = pay.run
	local byNumber = {}
	for _, house in ipairs(fresh) do byNumber[house.number] = house end
	for _, house in ipairs(run.houses) do
		local now = byNumber[house.number]
		if now then
			house.index, house.balance = now.index, now.balance
		elseif not house.done then
			pay.skip(house, 'его нет в списке')
		end
	end
	local house, left = pay.pick(run)
	-- The list shown after a refusal is dead: the server ignores clicks in it. Closed, then the bank is opened again.
	if not house or run.dead then
		pay.queueReply(id, 0, 0)
		pay.goOn(run, pay.REOPEN_PAUSE)
		return
	end
	if run.house ~= house then run.step = run.step + 1 end
	run.house, run.listId = house, nil
	pay.queueReply(id, 1, house.index)
	pay.enter('input')
	pay.status(string.format('Дом %d/%d · №%s', run.step, run.step - 1 + left, house.number))
end

function pay.skip(house, reason)
	house.done = true
	pay.say('{D8D8D8}Дом №' .. house.number .. ' пропущен' .. (reason and ': ' .. reason or '') .. '.')
end

--- No list to answer: through the bank to the houses that are left, or the end of the run.
function pay.goOn(run, delay)
	if pay.pick(run) then pay.goToBank(run, delay) else pay.finish() end
end

function pay.finish()
	local run = pay.run
	if run.paidHouses > 0 then
		pay.say(string.format('Пополнено домов: {FFC870}%d{FFFFFF}, потрачено {FFC870}%s{FFFFFF}.', run.paidHouses, pay.dollars(run.spent)))
	else
		pay.say(#run.houses == 0 and 'Домов для пополнения не нашлось.' or 'Все дома уже пополнены.')
	end
	pay.status('Пополнение завершено', true)
	pay.hush = os.clock() + 1
	pay.hangUp = os.clock() + pay.REOPEN_PAUSE
	pay.run = nil
end

--- The input window of the electricity account -> balance, ceiling, room, smallest and largest payment; nil when it is not that window or a number is missing.
function pay.parseInput(style, text)
	if style ~= 1 then return nil end
	for _, word in ipairs(pay.marks.inputHas) do
		if not text:find(word, 1, true) then return nil end
	end
	local state = text:match('Текущее состояние[^\r\n]*') or ''
	local balance, ceiling = pay.money(state), pay.money(state:match('/(.*)'))
	local room = pay.money(text:match('Можно пополнить[^\r\n]*'))
	if not (balance and ceiling and room) then return nil end
	return {
		balance = balance, ceiling = ceiling, room = room,
		min = pay.money(text:match('не меньше(.-) и не более')) or pay.MIN,
		max = pay.money(text:match('и не более(.-) за одно')) or pay.MAX,
	}
end

--- The sum goes in here and nowhere else.
function pay.onInput(id, window)
	local run, house = pay.run, pay.run.house
	if house.paidAt and window.balance <= house.paidAt then
		run.listId = id
		pay.stop('баланс дома №' .. house.number .. ' не вырос после платежа')
		return
	end
	-- The server refuses the round maximum itself.
	local need = math.min(window.ceiling - 1 - window.balance, window.room - 1)
	local amount = math.min(need, window.max)
	if amount < window.min then
		-- The house is full. The list does not come back after "Отмена".
		house.done = true
		pay.queueReply(id, 0, 0)
		pay.goOn(run, pay.REOPEN_PAUSE)
		return
	end
	house.silent = nil
	-- This payment fills the house, no need to open it again.
	run.fills = need - amount < window.min
	house.paidAt, run.pending = window.balance, amount
	pay.queueReply(id, 1, 0, string.format('%d', amount))
	pay.enter('credit')
end

--- Dialogs of a run. Returns false to hide the dialog, nil to leave it to the player.
function pay.onDialog(id, style, title, text)
	local run = pay.run
	local list = pay.parseList(style, title, text)
	local found, count = nil, 0
	for i, line in ipairs((pay.rows(style, text))) do
		if line:find(pay.marks.menuRow, 1, true) then found, count = i - 1, count + 1 end
	end
	-- Also when a late list got ahead of the menu: the click made in that list is lost, the menu leads to a fresh one.
	if count == 1 and run.menuDue and run.stage ~= 'credit' then
		run.menuDue, run.menuDone = nil, true
		-- Only a guess: a report since then knows better, the player may have closed the phone.
		if run.mode ~= 'blink' and not pay.reported then pay.phone = true end
		run.listId = nil
		pay.queueReply(id, 1, found)
		pay.enter('menu')
		return false
	end
	if run.stage == 'menu' then
		if list then
			if run.houses then pay.nextHouse(id, list.houses) else pay.begin(id, list.houses) end
			return false
		end
		-- The window of the last click, late: the bank is being opened again already.
		-- Kept to be closed if the run ends before the menu comes.
		if run.houses and pay.parseInput(style, text) then
			run.listId = id
			return false
		end
	elseif list and (run.stage == 'list' or run.stage == 'credit') then
		if run.stage == 'list' then
			pay.nextHouse(id, list.houses)
		else
			-- The list overtook the credit line: kept until the payment is confirmed.
			run.listId, run.fresh = id, list.houses
		end
		return false
	elseif list and run.stage == 'input' then
		-- The list instead of the window: no basement, a flat, someone else's house. Nothing was paid.
		pay.skip(run.house)
		run.dead = true
		pay.nextHouse(id, list.houses)
		return false
	elseif run.stage == 'input' or run.stage == 'list' then
		local window = pay.parseInput(style, text)
		if window then
			pay.onInput(id, window)
			return false
		end
	end
	pay.stop('открылось незнакомое окно', true)
end

--- A bank window that answers a click made right before the stop: closed instead of popping up.
function pay.closeLate(id, style, title, text)
	if os.clock() >= pay.quiet then return false end
	if not (pay.parseInput(style, text) or pay.parseList(style, title, text) or text:find(pay.marks.menuRow, 1, true)) then return false end
	pay.quiet = 0
	pay.queueReply(id, 0, 0)
	return true
end

--- Any credited payment, /crpay or made by hand, goes to the totals of the day. Called for every chat line, so the encoded text is checked first.
function pay.count(rawText)
	if not rawText:find(pay.creditedRaw, 1, true) then return end
	-- From the start of the line: players can type the same words.
	local plain = cyr:decode(rawText):gsub('{%x%x%x%x%x%x}', '')
	local sum = pay.money(plain:match('^%[Информация%]%s*' .. pay.marks.credited .. '(.*)'))
	if sum and not pay.viceCity(plain) then daily.add({electricity = sum}) end
end

--- Chat lines of the server: a payment credited, or not enough money.
function pay.onMessage(text)
	local credited = text:find(pay.marks.credited, 1, true)
	local amount = credited and pay.money(text:sub(credited))
	local run = pay.run
	if credited and not (run and run.pending and (amount or run.pending) == run.pending) then
		-- Not the payment we wait for: a late one of a stopped run, or the player's own.
		if os.clock() < pay.late and amount == pay.lateSum then
			pay.say('Платёж зачислен с опозданием: {FFC870}' .. pay.dollars(amount))
			pay.late = 0
		end
	elseif credited then
		run.spent = run.spent + run.pending
		run.pending = nil
		if run.fills then run.house.done = true end
		if not run.house.counted then
			run.house.counted = true
			run.paidHouses = run.paidHouses + 1
		end
		if run.fresh then
			local id, fresh = run.listId, run.fresh
			run.fresh = nil
			pay.nextHouse(id, fresh)
		else
			pay.enter('list')
		end
	elseif run and text:find(pay.marks.noMoney, 1, true) then
		run.pending = nil
		pay.stop('не хватает денег')
	elseif run and run.stage == 'input' and text:find(pay.marks.noBasement, 1, true) then
		-- Skipped when the list comes back, see onDialog. Remembered until the script restarts: a basement may be built.
		pay.noBasement[run.house.number] = true
	end
end

--- Our row on top of the house list, nil for any other dialog.
function pay.decorate(id, style, title, button1, button2, text)
	local list = pay.parseList(style, title, text)
	if not list or #list.houses == 0 then return nil end
	-- No sum: the list does not tell an empty account from a house nobody can pay for.
	local _, tabs = list.rows[1]:gsub('\t', '')
	local row = '{C0C0C0}[{FFA31A}»{C0C0C0}] {FFC870}Пополнить все дома' .. ('\t '):rep(tabs)
	pay.view = {id = id, houses = list.houses}
	return {id, style, cyr(title), button1, button2, cyr((list.header and list.header .. '\n' or '') .. row .. '\n' .. table.concat(list.rows, '\n'))}
end

--- /crpay: through the phone and the bank to the house list.
function pay.command()
	if pay.run then
		pay.say('Идёт пополнение. Остановить: {FFC870}/crstop')
	elseif isEnabled then
		pay.say('Идёт сбор, пополнить можно после него.')
	elseif auto.calling() then
		pay.say(auto.calling())
	elseif sampIsDialogActive() then
		pay.say('Сначала закройте открытое окно.')
	else
		pay.goToBank({spent = 0})
		pay.status('Открываю банк...')
	end
end

--- main() opens the bank on its next tick; a run in progress comes back to its houses.
function pay.goToBank(run, delay)
	pay.run = run
	spareListUntil = 0  -- The guard of a finished collection would swallow the bank list.
	run.start, run.menuDone, run.dead, run.retried = os.clock() + (delay or 0), nil, nil, nil
	pay.enter('menu')
end

--- /phone is a switch: with the phone open already it would close it, and the app would be pressed in nothing.
---@param mode string 'app' - the phone is open; 'blink' - open it and close at once; 'hold' - open it and leave till the end of the run, so that it does not flash at every house.
function pay.openBank(mode)
	pay.run.mode, pay.reported = mode, false
	if mode ~= 'app' then sampSendChat('/phone') end
	local bs, event = raknetNewBitStream(), 'launchedApp|24'
	raknetBitStreamWriteInt8(bs, 220)
	raknetBitStreamWriteInt8(bs, 18)
	raknetBitStreamWriteInt16(bs, #event)
	raknetBitStreamWriteString(bs, event)
	raknetBitStreamWriteInt32(bs, 0)
	raknetSendBitStream(bs)
	raknetDeleteBitStream(bs)
	if mode == 'blink' then sampSendChat('/phone') end
	pay.run.menuDue = true
end

--- One main() tick: the queued answer, the way into the bank, the deadline.
function pay.tick()
	local now = os.clock()
	local run = pay.run
	-- Resent once a second like the collection row; the last one fades out quickly.
	if ticker.pay and now - ticker.lastSent >= 1 then
		sendTickerRows(ticker.pay.last and 2500 or nil)
		if ticker.pay.last then ticker.pay = nil end
	end
	-- A new run may still need the phone, it closes the phone itself at its end.
	if pay.hangUp and run then
		pay.hangUp = nil
	elseif pay.hangUp and now >= pay.hangUp then
		pay.hangUp = nil
		if pay.phone then sampSendChat('/phone') end
	end
	if run and run.start and now >= run.start then
		run.start = nil
		debugLog('пополнение: открываю банк, телефон ' .. (pay.phone and 'открыт' or 'закрыт'))
		pay.openBank(pay.phone and 'app' or run.houses and 'hold' or 'blink')
	end
	if pay.reply and now >= pay.reply.at then
		local r = pay.reply
		pay.reply = nil
		debugLog(string.format('пополнение: ответ dlg=%s btn=%s item=%s "%s"', tostring(r.id), tostring(r.button), tostring(r.item), r.input))
		sampSendDialogResponse(r.id, r.button, r.item, r.input)
		if run then run.deadline = now + pay.patience(run.stage) end
	elseif run and run.stage == 'list' and now >= run.deadline then
		-- The server did not show the list again by itself. At the end of the run it may still be on its way.
		pay.goOn(run)
		if not pay.run then pay.quiet = now + pay.QUIET end
	elseif run and run.stage == 'input' and now >= run.deadline then
		-- The server kept silent about the click: once more through the bank, then the house is left out.
		local house = run.house
		if house.silent then
			pay.skip(house, 'сервер не ответил')
		end
		house.silent = true
		pay.goToBank(run)
	elseif run and run.stage == 'menu' and not run.menuDone and not run.retried and now >= run.deadline then
		-- The phone may be not in the state we think: once more the other way round.
		run.retried = true
		pay.openBank((run.mode == 'blink' or pay.phone and run.mode ~= 'app') and 'app' or 'hold')
		pay.enter('menu')
	elseif run and now >= run.deadline then
		pay.stop(run.stage == 'menu' and 'банк не открыл список домов' or 'сервер не ответил')
	end
end

-- The rates of BTC and ASC: the bank tells them by phone. Asked once a day after a collection, or with the button in the window. Hooks only fill the slots, main() sends.
local rate = {
	MARK = cyr('центрального банка'),  -- Tells the window of the bank, in the encoding of the game.
	AFTER_RUN = 2,    -- Seconds from the end of a collection to the call.
	WAIT = 5,         -- Seconds the bank gets to answer.
	LATE = 3,         -- Seconds after that when its window is still hidden. Short: the player may call by hand then.
	OPENS = 2,        -- Seconds from the call, then from its answer, in which a phone seen open is the one of the call.
	due = nil,        -- os.clock() of the call after a collection.
	closing = nil,    -- {at, till}: the player's phone is being closed before the call, the server takes none while it is open.
	asked = nil,      -- {manual, deadline} while the answer is awaited.
	hideUntil = 0,    -- os.clock() until which the window of the bank is ours, not the player's.
	reply = nil,      -- {id, at}: the window to close.
	phone = nil,      -- {since, opened, closeAt, sent}: the phone the call opens.
}

--- After a collection, when the day has no rate yet.
function rate.afterRun(days)
	local day = days[daily.today()]
	if type(day) ~= 'table' or not tonumber(day.btcRate) then rate.due = os.clock() + rate.AFTER_RUN end
end

--- From the call until its window and its phone are gone. The server may keep one dialog at a time, so nothing else is started meanwhile.
function rate.busy()
	return rate.closing ~= nil or rate.asked ~= nil or rate.reply ~= nil or rate.phone ~= nil
end

--- What to tell a player who starts something during the call, nil without one.
function auto.calling()
	return rate.busy() and 'Узнаю курс в банке, попробуйте через пару секунд.' or nil
end

--- The newest day with a rate, nil when none is known.
function rate.latest(days)
	local newest
	for day, entry in pairs(days) do
		if type(day) == 'string' and type(entry) == 'table' and tonumber(entry.btcRate) and (not newest or day > newest) then newest = day end
	end
	return newest and days[newest]
end

---@param manual boolean asked with the button: failures are told in the chat.
function rate.call(manual)
	rate.due = nil
	if rate.busy() or isEnabled or pay.run then return end
	if sampIsDialogActive() or not manual and (pay.phone or sampIsChatInputActive() or sampGetGamestate() ~= 3) then
		if manual then pay.say('Сначала закройте открытое окно.') else debugLog('курс: игрок занят, звонок пропущен') end
		return
	end
	if pay.phone then
		sampSendChat('/phone')
		rate.closing = {at = os.clock() + 0.3, till = os.clock() + 1.5}
	else
		rate.dial(manual)
	end
end

---@param manual boolean see rate.call
function rate.dial(manual)
	local now = os.clock()
	rate.asked = {manual = manual, deadline = now + rate.WAIT}
	rate.hideUntil = now + rate.WAIT + rate.LATE
	rate.phone = {since = now}
	sampSendChat('/call 8828')
end

--- The bank has answered, or will not. An answer means the call went through, maybe with a lag: the phone is looked for from now on.
function rate.done(answered)
	local now = os.clock()
	rate.asked = nil
	-- Gone when the player has closed it during the call.
	if not rate.phone then return end
	rate.phone.closeAt = now + 0.5
	if answered then rate.phone.since = now end
end

--- /phone is a switch: only the phone the call has opened is closed, and only once.
function rate.tickPhone(now)
	local phone = rate.phone
	if not phone then return end
	local opening = now <= phone.since + rate.OPENS
	if pay.phone and opening then phone.opened = true end
	if phone.opened and not pay.phone then
		rate.phone = nil
	elseif phone.closeAt and now >= phone.closeAt then
		-- A top-up uses the phone and closes it itself.
		if phone.opened and not phone.sent and not pay.run then
			sampSendChat('/phone')
			phone.sent, phone.closeAt = true, now + rate.OPENS
		elseif phone.opened or not opening then
			rate.phone = nil
		end
	end
end

--- "Курс BTC: :CASH:49.109" -> the rates, nil without them.
function rate.parse(text)
	-- The server has written BTC with Cyrillic letters too.
	local clean = text:gsub('{%x%x%x%x%x%x}', ''):gsub('Т', 'T'):gsub('С', 'C')
	local btc, asc = pay.money(clean:match('Курс BTC:([^\n]*)')), pay.money(clean:match('Курс ASC:([^\n]*)'))
	return btc and {btcRate = btc, ascRate = asc, rateAt = os.time()}
end

--- The window of the bank, read whoever has called. Returns false to hide it.
function rate.onDialog(id, rawText)
	if not rawText:find(rate.MARK, 1, true) then return end
	local text = cyr:decode(rawText)
	local rates = rate.parse(text)
	if not rates then
		debugLog('курс: окно банка не разобрано\n' .. text)
		return
	end
	daily.add(rates)
	local now = os.clock()
	daily.saveAt = now  -- The player looks at the window: main() writes and shows it on the next tick.
	if now >= rate.hideUntil then return end
	rate.hideUntil = 0
	rate.reply = {id = id, at = now + 0.1}
	if rate.asked then rate.done(true) end
	return false
end

function rate.tick()
	local now = os.clock()
	if rate.due and now >= rate.due then rate.call(false) end
	local closing = rate.closing
	if closing and now >= closing.at and (not pay.phone or now >= closing.till) then
		rate.closing = nil
		rate.dial(true)
	end
	if rate.reply and now >= rate.reply.at then
		local id = rate.reply.id
		rate.reply = nil
		sampSendDialogResponse(id, 0, 0, '')
	end
	if rate.asked and now >= rate.asked.deadline then
		debugLog('курс: банк не ответил')
		if rate.asked.manual then pay.say('Банк не ответил, курс прежний.') end
		rate.done()
	end
	rate.tickPhone(now)
end

-- Results in Telegram through the player's own bot. Messages only go to the queue, main() sends them one by one in an effil thread. The token is a part of the address: neither goes to the logs.
local tg = {
	GUIDE = 'https://arzhub.top/hub/telegram',
	-- The second is an address of Telegram itself, for providers that block the name.
	HOSTS = {'api.telegram.org', '149.154.167.220'},
	TIMEOUT = 10,     -- Seconds for one network step.
	DEADLINE = 30,    -- Seconds after which a silent thread is given up.
	effil = nil,      -- The library, nil when the player has none.
	host = 1,         -- The address that worked last.
	queue = {},       -- {body, tries, series}: series - reports a series of failures, see tg.failed.
	thread = nil,     -- The request on its way.
	deadline = 0,
	state = nil,      -- {text, bad, answer}: how the last message went, for the window.
}
do
	local ok, lib = pcall(require, 'effil')
	tg.effil = ok and lib or nil
end

---@param test? boolean from the button: sent even while the switch is off.
---@return table|nil message as queued
function tg.push(text, test)
	local s = config.settings
	if not tg.effil or not (s.telegram or test) then return end
	if s.telegram_token == '' or s.telegram_chat == '' then
		tg.state = {text = 'Впишите токен и Chat ID.', bad = true}
		return
	end
	local function encode(value)
		return (value:gsub('[^%w]', function(c) return string.format('%%%02X', c:byte()) end))
	end
	local message = {body = 'chat_id=' .. encode(s.telegram_chat) .. '&text=' .. encode(text), tries = 0}
	tg.queue[#tg.queue + 1] = message
	return message
end

--- Name of the player at the head of every message: there may be several accounts.
function tg.who()
	local ok, name = pcall(function()
		local _, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
		return sampGetPlayerNickname(id)
	end)
	return ok and name or 'Crypto Collector'
end

function tg.test()
	tg.push('✅ ' .. tg.who() .. ': уведомления Crypto Collector работают', true)
end

function tg.start(message)
	local ok, thread = pcall(function()
		return tg.effil.thread(function(url, body, seconds)
			local ok, code, answer = pcall(function()
				local http, https, ltn12 = require 'socket.http', require 'ssl.https', require 'ltn12'
				http.TIMEOUT, https.TIMEOUT = seconds, seconds
				local response = {}
				local sent, status = https.request({
					url = url, method = 'POST', source = ltn12.source.string(body), sink = ltn12.sink.table(response),
					headers = {host = 'api.telegram.org', ['content-type'] = 'application/x-www-form-urlencoded', ['content-length'] = tostring(#body)},
				})
				return sent and status, table.concat(response)
			end)
			return {ok and tonumber(code) or 0, ok and answer or ''}
		end)('https://' .. tg.HOSTS[tg.host] .. '/bot' .. config.settings.telegram_token .. '/sendMessage', message.body, tg.TIMEOUT)
	end)
	message.tries = message.tries + 1
	tg.thread, tg.deadline = ok and thread or nil, os.clock() + tg.DEADLINE
	if not ok then tg.done(0) end
end

---@param code number HTTP status, 0 when there was no answer.
function tg.done(code, answer)
	if tg.thread then pcall(function() tg.thread:cancel(0) end) end
	tg.thread = nil
	pcall(collectgarbage, 'collect')  -- GC can throw from __gc of effil handles.
	-- Telegram always answers in JSON: anything else is a page of the provider in its place.
	local ok, decoded = pcall(decodeJson, answer)
	if not ok or type(decoded) ~= 'table' then code = 0 end
	debugLog('telegram: адрес ' .. tg.host .. ', код ' .. code)
	if code == 0 then
		tg.host = tg.host % #tg.HOSTS + 1
		if tg.queue[1].tries < #tg.HOSTS then return end
		tg.state = {text = 'Не отправлено: нет связи с Telegram.', bad = true}
	elseif code == 200 then
		tg.state = {text = 'Доставлено в ' .. os.date('%H:%M')}
	else
		tg.state = {text = 'Не отправлено. Проверьте токен и Chat ID и напишите своему боту /start.', bad = true,
			answer = decoded.description or 'код ' .. code}
	end
	local message = table.remove(tg.queue, 1)
	-- Not delivered: the next failure of the series is told instead.
	if message.series and code ~= 200 then auto.failing = false end
end

function tg.tick()
	if not tg.thread then
		if tg.queue[1] then tg.start(tg.queue[1]) end
		return
	end
	local ok, result = pcall(function() return tg.thread:get(0) end)
	if ok and result then
		tg.done(result[1], result[2])
	elseif not ok or os.clock() >= tg.deadline then
		tg.done(0)
	end
end

local window      -- Window state pointer, alive only together with mimgui.
local openWindow  -- Open the window on a given tab.

if hasWindow then
-- The theme block sits unindented: the release check compares it with the shared copy line by line.
-- arzhub-theme:begin
-- ArzHub palette (arzhub.top) and the mimgui style built from it; every ArzHub script carries this same block.
local theme = {}
do
    local function rgb(hex, a)
        return imgui.ImVec4(tonumber(hex:sub(1, 2), 16) / 255, tonumber(hex:sub(3, 4), 16) / 255,
            tonumber(hex:sub(5, 6), 16) / 255, a or 1)
    end
    local function white(a) return imgui.ImVec4(1, 1, 1, a) end

    theme.rgb = rgb
    theme.bg = rgb('111213')         -- title bar, overlay background.
    theme.surface = rgb('1e1f22')    -- window background.
    theme.text = rgb('f2f2f2')
    theme.text2 = rgb('bdbdbd')      -- secondary text.
    theme.muted = rgb('ababab')      -- hints and captions.
    theme.line = white(0.12)         -- borders and separators.
    theme.accent = rgb('ff6a1a')
    theme.accentLight = rgb('ffa31a')
    theme.accentSoft = rgb('ffc870') -- highlighted values and commands.
    theme.accentTint = rgb('ff6a1a', 0.55)
    theme.ok = rgb('60ca5d')
    theme.warn = rgb('f2c14a')
    theme.bad = rgb('ff6b6b')

    -- Colours and rounding only: spacing and padding belong to each window and are set after this call.
    function theme.apply()
        local style = imgui.GetStyle()
        style.WindowRounding = 8.0
        style.ChildRounding = 6.0
        style.PopupRounding = 6.0
        style.FrameRounding = 5.0
        style.GrabRounding = 4.0
        style.ScrollbarRounding = 6.0
        style.TabRounding = 5.0
        style.WindowBorderSize = 1.0
        style.FrameBorderSize = 0.0 -- a border would swallow thin progress bars whole.

        local hover, press = rgb('ff6a1a', 0.22), rgb('ff6a1a', 0.35)
        local colors = {
            Text = theme.text, TextDisabled = theme.muted,
            WindowBg = theme.surface, ChildBg = white(0), PopupBg = theme.surface,
            Border = theme.line, BorderShadow = white(0),
            FrameBg = white(0.06), FrameBgHovered = white(0.10), FrameBgActive = white(0.14),
            TitleBg = theme.bg, TitleBgActive = theme.bg, TitleBgCollapsed = theme.bg, MenuBarBg = theme.bg,
            ScrollbarBg = white(0), ScrollbarGrab = white(0.16),
            ScrollbarGrabHovered = rgb('ff6a1a', 0.6), ScrollbarGrabActive = theme.accent,
            CheckMark = theme.accent, SliderGrab = theme.accent, SliderGrabActive = theme.accentLight,
            Button = white(0.06), ButtonHovered = hover, ButtonActive = press,
            Header = white(0.06), HeaderHovered = white(0.09), HeaderActive = rgb('ff6a1a', 0.25),
            Separator = theme.line, SeparatorHovered = rgb('ff6a1a', 0.6), SeparatorActive = theme.accent,
            ResizeGrip = white(0.08), ResizeGripHovered = rgb('ff6a1a', 0.6), ResizeGripActive = theme.accent,
            Tab = white(0.06), TabHovered = hover, TabActive = theme.accentTint,
            TabUnfocused = white(0.04), TabUnfocusedActive = white(0.08),
            PlotLines = theme.accent, PlotLinesHovered = theme.accentLight,
            PlotHistogram = theme.accent, PlotHistogramHovered = theme.accentLight,
            TableHeaderBg = theme.bg, TableBorderStrong = theme.line, TableBorderLight = white(0.06),
            TableRowBg = white(0), TableRowBgAlt = white(0.03),
            TextSelectedBg = rgb('ff6a1a', 0.35), DragDropTarget = theme.accentLight, NavHighlight = theme.accent,
            NavWindowingHighlight = white(0.7), NavWindowingDimBg = imgui.ImVec4(0, 0, 0, 0.5),
            ModalWindowDimBg = imgui.ImVec4(0, 0, 0, 0.5),
        }
        for name, col in pairs(colors) do
            -- A colour this mimgui build does not know is skipped, not fatal.
            local ok, idx = pcall(function() return imgui.Col[name] end)
            if ok and idx then style.Colors[idx] = col end
        end
    end

    local function button(label, size)
        if size then return imgui.Button(label, size) end
        return imgui.Button(label)
    end
    -- One at a time: some builds ignore the count, and a leaked push kills imgui a few frames later.
    local function pop(n)
        for _ = 1, n do imgui.PopStyleColor(1) end
    end

    -- The single filled orange button of a window, for its main action.
    function theme.primaryButton(label, size)
        imgui.PushStyleColor(imgui.Col.Button, theme.accent)
        imgui.PushStyleColor(imgui.Col.ButtonHovered, theme.accentLight)
        imgui.PushStyleColor(imgui.Col.ButtonActive, theme.accent)
        imgui.PushStyleColor(imgui.Col.Text, theme.bg)
        local pressed = button(label, size)
        pop(4)
        return pressed
    end

    -- A button with an on state: orange fill and white text while on.
    function theme.toggleButton(label, on, size)
        if on then
            imgui.PushStyleColor(imgui.Col.Button, theme.accentTint)
            imgui.PushStyleColor(imgui.Col.Text, theme.text)
        end
        local pressed = button(label, size)
        if on then pop(2) end
        return pressed
    end
end
-- arzhub-theme:end

	-- ============================================================================
	-- WINDOW (mimgui): history, settings, help
	-- ============================================================================

	window = imgui.new.bool(false)
	local forcedTab = nil          -- 'history' | 'settings' | 'help', set when the window opens.
	local historyCache = {}        -- Runs from history.jsonl, read when the window opens.
	local dailyCache = {}          -- Per-day totals from daily.json, with the income of each day.
	local lastRate = nil           -- The newest day with a rate: {btcRate, ascRate, rateAt}.
	local selectedRun = nil        -- ts of the expanded run: survives a period switch and a resort.
	local periodIndex = 1          -- Selected period on the history tab.
	local confirmClear = false     -- Second stage of the clear button.

	local PERIODS = {
		{key = 'today',     title = 'Сегодня'},
		{key = 'yesterday', title = 'Вчера'},
		{key = 'week',      title = 'Неделя'},
		{key = 'month',     title = 'Месяц'},
		{key = 'all',       title = 'Всё время'},
	}

	local ffi = require('ffi')

	-- Mirrors of the settings for the controls.
	local uiSilent = imgui.new.bool(false)
	local uiAuto = imgui.new.bool(false)
	local uiTelegram = imgui.new.bool(false)
	local uiTgToken = imgui.new.char[128](config.settings.telegram_token)
	local uiTgChat = imgui.new.char[32](config.settings.telegram_chat)
	local uiIgnoreInput = imgui.new.char[8]('')  -- House number to add to the ignore list.

	-- ImGuiTabBarFlags_NoTooltip = 1 << 5: ImGui tabs have a built-in tooltip that merely repeats the tab name. Turn it off.
	local TAB_BAR_NO_TOOLTIP = 32
	do
		local flags = rawget(imgui, 'TabBarFlags') or rawget(imgui, 'ImGuiTabBarFlags')
		if type(flags) == 'table' and tonumber(flags.NoTooltip) then
			TAB_BAR_NO_TOOLTIP = flags.NoTooltip
		end
	end

	-- ImGuiTabItemFlags_SetSelected = 1 << 1. mimgui spells the enum tables out by hand, and a build may have no TabItemFlags - then the value is taken from imgui itself.
	local TAB_SET_SELECTED = 2
	do
		local flags = rawget(imgui, 'TabItemFlags') or rawget(imgui, 'ImGuiTabItemFlags')
		if type(flags) == 'table' and tonumber(flags.SetSelected) then
			TAB_SET_SELECTED = flags.SetSelected
		end
	end

	local faicons = nil
	do
		local ok, mod = pcall(require, 'fAwesome6')
		if ok and mod then faicons = mod end
	end

	-- The icons we need and the fallback words for them. Names differ between fAwesome6 builds, so every icon has several candidates - the first one the build knows wins.
	local ICON_CANDIDATES = {
		house     = {'HOUSE', 'HOME'},
		coins     = {'COINS', 'COIN', 'SACK_DOLLAR'},
		working   = {'CIRCLE_PLAY', 'PLAY', 'CIRCLE_CHECK'},
		paused    = {'CIRCLE_PAUSE', 'PAUSE'},
		fine      = {'SNOWFLAKE'},
		soon      = {'TRIANGLE_EXCLAMATION', 'EXCLAMATION_TRIANGLE'},
		urgent    = {'CIRCLE_EXCLAMATION', 'EXCLAMATION_CIRCLE', 'FIRE'},
		money     = {'MONEY_BILL', 'MONEY_BILL_1', 'DOLLAR_SIGN'},
		failed    = {'TRIANGLE_EXCLAMATION', 'EXCLAMATION_TRIANGLE'},
		expanded  = {'CHEVRON_DOWN', 'ANGLE_DOWN', 'CARET_DOWN'},
		collapsed = {'CHEVRON_RIGHT', 'ANGLE_RIGHT', 'CARET_RIGHT'},
	}
	local glyphs = {}

	--- The whole set is probed at once rather than icon by icon. Either all of them are there and the compact icon layout is drawn, or none are and the wordy layout is drawn.
	local function probeIcons()
		if not faicons then return false end
		for key, candidates in pairs(ICON_CANDIDATES) do
			local resolved = nil
			for _, name in ipairs(candidates) do
				local ok, glyph = pcall(faicons, name)
				if ok and type(glyph) == 'string' and glyph ~= '' then
					resolved = glyph
					break
				end
			end
			if not resolved then return false end
			glyphs[key] = resolved
		end
		return true
	end

	local iconsReady = probeIcons()

	--- Icon by key, or an empty string - the caller decides what to put in its place.
	local function ic(key)
		return iconsReady and glyphs[key] or ''
	end

	--- Text for imgui. Text, TextColored and SetTooltip are printf-like: the string goes in as a format and a lone %% is eaten together with the next character, so it is doubled before output - otherwise "От 20%% до 50%%" turns into "От 20до 50".
	local function txt(text)
		return u8((tostring(text):gsub('%%', '%%%%')))
	end

	--- Text with an icon in front. With no icons no stray space appears.
	local function withIcon(key, text)
		local glyph = ic(key)
		if glyph == '' then return text end
		return glyph .. ' ' .. text
	end

	local COLOR_GOOD = theme.ok
	local COLOR_WARN = theme.warn
	local COLOR_BAD  = theme.bad
	local COLOR_GOLD = theme.accentLight
	local COLOR_HOUSE = imgui.ImVec4(0.81, 0.36, 1.00, 1.00)
	local COLOR_TIME = theme.text2  -- Readable both on the dark background and on the orange highlight.

	--- Toggle button: the selected one is highlighted by color instead of changing its text.
	local function drawToggle(text, active, id, size)
		return theme.toggleButton(txt(text) .. '###' .. id, active, size)
	end

	--- A value with two steps in each direction. A build may have no real slider, but buttons are everywhere. The value is clamped right away, going out of range is impossible.
	---@return number the new value, boolean whether it changed.
	local function drawStepper(id, value, min, max, smallStep, bigStep, suffix, color, label)
		local style = imgui.GetStyle()
		local buttonWidth = imgui.CalcTextSize(txt('-10')).x + style.FramePadding.x * 2
		local valueX = (buttonWidth + 4) * 2 + 8
		local valueWidth = imgui.CalcTextSize(txt('100 млн')).x
		local plusX = valueX + valueWidth + 8
		local labelX = plusX + (buttonWidth + 4) * 2 + 12
		local changed = false

		local function step(delta, tag, offset)
			if offset then imgui.SameLine(offset) end
			local caption = (delta > 0 and '+' or '') .. delta
			if imgui.Button(txt(caption) .. '###' .. id .. tag, imgui.ImVec2(buttonWidth, 0)) then
				value = math.max(min, math.min(max, value + delta))
				changed = true
			end
		end

		step(-bigStep, 'bigdn')
		imgui.SameLine(0, 4)
		step(-smallStep, 'smdn')
		-- The value and the plus buttons sit at fixed positions: otherwise "5" against "100" would send the right-hand buttons jumping along the row.
		local valueText = txt(value .. suffix)
		imgui.SameLine(valueX + (valueWidth - imgui.CalcTextSize(valueText).x) / 2)
		imgui.TextColored(color, valueText)
		step(smallStep, 'smup', plusX)
		imgui.SameLine(0, 4)
		step(bigStep, 'bigup')
		imgui.SameLine(labelX)
		imgui.TextDisabled(txt(label))
		return value, changed
	end

	--- Russian plural forms: 1 прогон, 2 прогона, 5 прогонов.
	local function plural(n, one, few, many)
		local last, lastTwo = n % 10, n % 100
		if last == 1 and lastTwo ~= 11 then return one end
		if last >= 2 and last <= 4 and (lastTwo < 12 or lastTwo > 14) then return few end
		return many
	end

	--- Midnight of the day the timestamp falls into, local time.
	local function dayStart(ts)
		local d = os.date('*t', ts)
		d.hour, d.min, d.sec, d.isdst = 0, 0, 0, nil
		return os.time(d)
	end

	--- Half-open range [from, to) for a period key, nil means unbounded on that side.
	local function periodRange(key)
		local today = dayStart(os.time())
		if key == 'today' then return today, nil end
		if key == 'yesterday' then return today - 86400, today end
		if key == 'week' then return today - 6 * 86400, nil end
		if key == 'month' then return today - 29 * 86400, nil end
		return nil, nil
	end

	local function inRange(ts, from, to)
		ts = tonumber(ts)
		if not ts then return false end
		if from and ts < from then return false end
		if to and ts >= to then return false end
		return true
	end

	--- Totals for a period. Taken from daily.json on purpose: it is kept forever while history.jsonl is trimmed, so "Всё время" stays correct even after a trim.
	---@return {btc: number, asc: number, runs: number, electricity: number, income: number}
	local function periodTotals(key)
		local from, to = periodRange(key)
		-- Noon, so that a daylight saving shift within the period does not move its first day.
		from = from and os.date('%Y-%m-%d', from + 43200)
		to = to and os.date('%Y-%m-%d', to + 43200)
		local totals = {btc = 0, asc = 0, runs = 0, electricity = 0, income = 0}
		for day, entry in pairs(dailyCache) do
			-- The keys are YYYY-MM-DD, they compare as text.
			if type(entry) == 'table' and type(day) == 'string' and (not from or day >= from) and (not to or day < to) then
				for field, sum in pairs(totals) do
					totals[field] = sum + (tonumber(entry[field]) or 0)
				end
			end
		end
		return totals
	end

	--- Runs of the period, newest first.
	local function periodRuns(key)
		local from, to = periodRange(key)
		local list = {}
		for _, run in ipairs(historyCache) do
			if type(run) == 'table' and inRange(run.ts, from, to) then
				table.insert(list, run)
			end
		end
		-- By time, not by line order in the file: after a trim or a hand edit it can be anything.
		table.sort(list, function(a, b) return (tonumber(a.ts) or 0) > (tonumber(b.ts) or 0) end)
		return list
	end

	--- Take the totals for drawing. Each day is worth its own rate, without one the last known before it, before the first one the first.
	local function useDaily(days)
		local order, rates = {}, {}
		for day, entry in pairs(days) do
			if type(day) == 'string' and type(entry) == 'table' then order[#order + 1] = day end
		end
		table.sort(order)
		dailyCache, lastRate = days, rate.latest(days)
		local function carry(entry)
			rates.btcRate = tonumber(entry.btcRate) or rates.btcRate
			rates.ascRate = tonumber(entry.ascRate) or rates.ascRate
		end
		-- Backwards first: leaves the earliest rates for the days before them.
		for i = #order, 1, -1 do
			local entry = days[order[i]]
			carry(entry)
		end
		for _, day in ipairs(order) do
			local entry = days[day]
			carry(entry)
			entry.income = (tonumber(entry.btc) or 0) * (rates.btcRate or 0) + (tonumber(entry.asc) or 0) * (rates.ascRate or 0)
		end
	end

	function daily.onSaved(days, hasRun)
		if not window[0] then return end
		useDaily(days)
		-- The list of runs must not fall behind the tiles.
		if hasRun then historyCache = readHistory() end
	end

	--- Reload both files. Called when the window opens, never per frame.
	local function loadWindowData()
		historyCache = readHistory()
		useDaily(daily.read() or {})
		selectedRun = nil
		confirmClear = false
	end

	local function syncSettingsToUI()
		local s = config.settings
		uiSilent[0] = s.silent
	end

	--- Open the window on a given tab, or close it when it is already open. Which tab is showing is deliberately not taken into account: only the tab bar knows that, and asking it back is not worth the trouble.
	---@param tab 'history' | 'settings' | 'help'
	openWindow = function(tab)
		if window[0] then
			window[0] = false
			return
		end
		loadWindowData()
		syncSettingsToUI()
		forcedTab = tab
		window[0] = true
	end

	--- "5 минут назад", "2 часа назад", "3 дня назад". More compact than a date, and the exact time shows up in the hover tooltip.
	local function formatRelative(ts)
		local delta = os.time() - (tonumber(ts) or 0)
		if delta < 60 then
			return 'только что'
		end
		if delta < 3600 then
			local minutes = math.floor(delta / 60)
			return minutes .. ' ' .. plural(minutes, 'минуту', 'минуты', 'минут') .. ' назад'
		end
		if delta < 86400 then
			local hours = math.floor(delta / 3600)
			return hours .. ' ' .. plural(hours, 'час', 'часа', 'часов') .. ' назад'
		end
		local days = math.floor(delta / 86400)
		if days <= 30 then
			return days .. ' ' .. plural(days, 'день', 'дня', 'дней') .. ' назад'
		end
		return nil  -- Long ago: fall back to a plain date.
	end

	-- Exposed for the test: the time plural forms cannot be checked otherwise, and they are easy to get wrong.
	function relativeForTest(ts) return formatRelative(ts) end

	local function formatDateTime(ts)
		ts = tonumber(ts)
		if not ts then return '?' end
		return os.date('%d.%m.%Y %H:%M', ts)
	end

	-- Colours and rounding come from the ArzHub theme; the spacing stays this window's own.
	local function applyTheme()
		imgui.SwitchContext()
		theme.apply()
		local style = imgui.GetStyle()
		style.WindowPadding = imgui.ImVec2(10, 10)
		style.FramePadding = imgui.ImVec2(6, 4)
		style.ItemSpacing = imgui.ImVec2(6, 4)
		style.ScrollbarSize = 12.0
		style.WindowTitleAlign = imgui.ImVec2(0.5, 0.5)
	end

	imgui.OnInitialize(function()
		imgui.GetIO().IniFilename = nil
		imgui.GetIO().Fonts:Clear()
		local glyphRanges = imgui.GetIO().Fonts:GetGlyphRangesCyrillic()
		imgui.GetIO().Fonts:AddFontFromFileTTF(getFolderPath(0x14) .. '\\trebucbd.ttf', 16.0, nil, glyphRanges)
		-- Icons are merged in as a second font. If the build cannot do that, the wordy layout stays.
		if faicons then
			local ok = pcall(function()
				local cfg = imgui.ImFontConfig()
				cfg.MergeMode = true
				local iconRanges = imgui.new.ImWchar[3](faicons.min_range, faicons.max_range, 0)
				imgui.GetIO().Fonts:AddFontFromMemoryCompressedBase85TTF(
					faicons.get_font_data_base85('solid'), 14, cfg, iconRanges)
			end)
			if not ok then
				faicons = nil
				iconsReady = false
			end
		end
		imgui.InvalidateFontsTexture()
		applyTheme()
	end)

	local function padNumber(value)
		local number = tonumber(value) or 0
		if number < 10 then
			return ' ' .. number
		end
		return tostring(number)
	end

	--- Colour as a signal: a signal value is coloured whole (an empty account too), another zero is muted, any other value is white after a coloured icon.
	local function drawSignal(icon, value, color, signal)
		local text = icon ~= '' and icon .. ' ' .. value or value
		if signal then
			imgui.TextColored(color, txt(text))
		elseif tonumber(value) == 0 then
			imgui.TextDisabled(txt(text))
		elseif icon == '' then
			imgui.Text(txt(text))
		else
			-- One group, so a tooltip after this call covers the icon as well as the value.
			imgui.BeginGroup()
			imgui.TextColored(color, txt(icon))
			imgui.SameLine(0, 4)
			imgui.Text(txt(value))
			imgui.EndGroup()
		end
	end

	--- Pairs of "icon + number" separated by a plain gap, the same tooltip over each pair. An item.signal count is a problem only while above zero.
	local function drawSlots(items, tooltip)
		for i, item in ipairs(items) do
			if i > 1 then
				imgui.SameLine(0, 14)
			end
			drawSignal(item.icon, padNumber(item.value), item.color, item.signal and tonumber(item.value) ~= 0)
			if tooltip and imgui.IsItemHovered() then
				imgui.SetTooltip(txt(tooltip))
			end
		end
	end

	local function drawRunCard(run, key, isSelected)
		local total = run.total or {}
		local btc = tonumber(total.btc) or 0
		local asc = tonumber(total.asc) or 0

		local marker
		if iconsReady then
			marker = isSelected and glyphs.expanded or glyphs.collapsed
		else
			marker = isSelected and '-' or '+'
		end
		local dateText = marker .. ' ' .. formatDateTime(run.ts)

		local tail = formatDuration(run.duration)
		if run.status ~= 'success' then
			-- The icon goes before the time, not after: that way it does not drift away from the window edge.
			tail = (iconsReady and glyphs.failed or '!') .. ' ' .. tail
		end

		-- The button label is left-aligned: imgui centers it by default.
		local style = imgui.GetStyle()
		local alignX, alignY = style.ButtonTextAlign.x, style.ButtonTextAlign.y
		style.ButtonTextAlign = imgui.ImVec2(0.0, 0.5)
		local clicked = drawToggle(dateText, isSelected, 'run' .. key, imgui.ImVec2(-1, 0))
		style.ButtonTextAlign = imgui.ImVec2(alignX, alignY)

		imgui.SameLine(style.FramePadding.x + imgui.CalcTextSize(txt(dateText .. '     ')).x)
		imgui.TextColored(COLOR_GOLD, txt(withIcon('coins', btc .. ' BTC')))
		if asc > 0 then
			imgui.SameLine(0, 12)
			imgui.TextColored(COLOR_WARN, txt(withIcon('coins', asc .. ' ASC')))
		end

		-- Not TextDisabled: the gray disappeared on the blue highlight of the selected row.
		imgui.SameLine(imgui.GetWindowWidth() - imgui.CalcTextSize(txt(tail)).x - 18)
		imgui.TextColored(COLOR_TIME, txt(tail))
		return clicked
	end

	--- The house table. With icons every number explains itself and the header labels are not needed. Without icons they come back - otherwise a bare "20 0" and "11 9 0" mean nothing.
	local function drawHouseTable(houses)
		local avail = imgui.GetContentRegionAvail().x
		local pairWidth = imgui.CalcTextSize(txt(ic('urgent') .. ' 00')).x + 12
		local cardsWidth = math.max(2 * pairWidth + 16, avail * 0.14)
		local coolingWidth = math.max(3 * pairWidth + 16, avail * 0.20)
		local restWidth = math.max(160, avail - cardsWidth - coolingWidth)

		imgui.Columns(5, '##houses', false)
		imgui.SetColumnWidth(0, restWidth * 0.24)
		imgui.SetColumnWidth(1, restWidth * 0.42)
		imgui.SetColumnWidth(2, cardsWidth)
		imgui.SetColumnWidth(3, coolingWidth)

		for _, title in ipairs({'Дом', 'Собрано', 'Карты', 'Охлаждение', 'Счёт'}) do
			imgui.Text(txt(title))
			imgui.NextColumn()
		end
		if not iconsReady then
			for _, sub in ipairs({'', '', 'раб / пауза', 'норма / скоро / срочно', ''}) do
				imgui.TextDisabled(txt(sub))
				imgui.NextColumn()
			end
		end

		local totals = {btc = 0, asc = 0, working = 0, paused = 0, fine = 0, soon = 0, urgent = 0, balance = 0}
		for _, house in ipairs(houses) do
			local cards = house.cards or {}
			local working = tonumber(cards.working) or 0
			local paused = tonumber(cards.paused) or 0
			local urgent = tonumber(cards.urgent) or 0
			local soon = tonumber(cards.soon) or 0
			local fine = math.max(0, working + paused - soon - urgent)
			local collected = house.collected or {}
			local btc = tonumber(collected.btc) or 0
			local asc = tonumber(collected.asc) or 0

			totals.btc = totals.btc + btc
			totals.asc = totals.asc + asc
			totals.working = totals.working + working
			totals.paused = totals.paused + paused
			totals.fine = totals.fine + fine
			totals.soon = totals.soon + soon
			totals.urgent = totals.urgent + urgent
			totals.balance = totals.balance + (tonumber(house.balance) or 0)

			-- "Дом №796" -> icon + 796, or "Дом 796". The № sign is deliberately dropped: it is outside the glyph range of the Cyrillic font and renders as a question mark.
			local name = tostring(house.name or '')
			local number = name:match('(%d+)')
			if not number then
				imgui.Text(txt((name:gsub('№', ''))))
			elseif iconsReady then
				drawSignal(glyphs.house, number, COLOR_HOUSE)
			else
				imgui.Text(txt('Дом ' .. number))
			end
			imgui.NextColumn()

			-- BTC and ASC are labeled on every row: a house can have both. BTC is gold when collected and muted at zero.
			if btc > 0 then
				imgui.TextColored(COLOR_GOLD, txt(withIcon('coins', btc .. ' BTC')))
			else
				imgui.TextDisabled(txt(withIcon('coins', '0 BTC')))
			end
			if asc > 0 then
				imgui.SameLine(0, 8)
				imgui.TextColored(COLOR_WARN, txt(withIcon('coins', asc .. ' ASC')))
			end
			imgui.NextColumn()

			drawSlots({
				{icon = ic('working'), value = tostring(working), color = COLOR_GOOD},
				{icon = ic('paused'), value = tostring(paused), color = COLOR_BAD, signal = true},
			}, string.format('Работают: %d\nНа паузе: %d', working, paused))
			imgui.NextColumn()

			drawSlots({
				{icon = ic('fine'), value = tostring(fine), color = COLOR_GOOD},
				{icon = ic('soon'), value = tostring(soon), color = COLOR_WARN, signal = true},
				{icon = ic('urgent'), value = tostring(urgent), color = COLOR_BAD, signal = true},
			}, string.format('Охлаждение выше %d%%: %d карт\nОт %d%% до %d%%: %d карт\nНиже %d%%: %d карт',
				COOLING_SOON, fine, COOLING_URGENT, COOLING_SOON, soon, COOLING_URGENT, urgent))
			imgui.NextColumn()

			local balance = tonumber(house.balance) or 0
			local level = balanceLevel(balance)
			local balanceColor = level == 'urgent' and COLOR_BAD or level and COLOR_WARN or COLOR_GOOD
			-- A healthy account keeps only its icon green, so the collected column stands out.
			drawSignal(ic('money'), pay.grouped(balance), balanceColor, level ~= nil)
			imgui.NextColumn()
		end

		-- The totals row: otherwise the card and cooling sums have to be added up by eye.
		if #houses > 1 then
			imgui.Separator()
			imgui.Text(txt('Итого'))
			imgui.NextColumn()

			imgui.TextColored(COLOR_GOLD, txt(withIcon('coins', totals.btc .. ' BTC')))
			if totals.asc > 0 then
				imgui.SameLine(0, 8)
				imgui.TextColored(COLOR_WARN, txt(withIcon('coins', totals.asc .. ' ASC')))
			end
			imgui.NextColumn()

			drawSlots({
				{icon = ic('working'), value = totals.working, color = COLOR_GOOD},
				{icon = ic('paused'), value = totals.paused, color = COLOR_BAD, signal = true},
			})
			imgui.NextColumn()

			drawSlots({
				{icon = ic('fine'), value = totals.fine, color = COLOR_GOOD},
				{icon = ic('soon'), value = totals.soon, color = COLOR_WARN, signal = true},
				{icon = ic('urgent'), value = totals.urgent, color = COLOR_BAD, signal = true},
			})
			imgui.NextColumn()

			drawSignal(ic('money'), pay.grouped(totals.balance), COLOR_GOOD)
			imgui.NextColumn()
		end

		imgui.Columns(1)
	end

	--- House rows of the selected run - the same numbers /crstats used to print into the chat.
	local function drawRunDetail(run)
		local houses = run.houses
		if type(houses) ~= 'table' or #houses == 0 then
			imgui.TextDisabled(txt('В этом сборе нет домов с картами.'))
			return
		end
		drawHouseTable(houses)
	end

	--- Height of the houses block from the row count. With ImVec2(-1, 0) imgui would stretch it over all the remaining space, leaving half the window empty under eight houses.
	local function detailHeight(run)
		local houses = type(run.houses) == 'table' and #run.houses or 0
		local style = imgui.GetStyle()
		local lineHeight = imgui.CalcTextSize('A').y + style.ItemSpacing.y
		local rows = math.max(1, houses) + (iconsReady and 1 or 2)  -- Header: one row or two.
		if houses > 1 then rows = rows + 1 end  -- The "Итого" row.
		return rows * lineHeight + style.WindowPadding.y * 2
	end

	--- Timestamp of the newest record in the history - regardless of the selected period.
	local function lastRunTs()
		local newest = 0
		for _, run in ipairs(historyCache) do
			local ts = tonumber(run.ts) or 0
			if ts > newest then newest = ts end
		end
		return newest > 0 and newest or nil
	end

	--- Gray text with line wrapping. TextDisabled does not wrap and gets cut at the window edge, while TextWrapped cannot do gray - so the color is swapped by hand.
	local function textNoteWrapped(text)
		imgui.PushStyleColor(imgui.Col.Text, imgui.GetStyle().Colors[imgui.Col.TextDisabled])
		imgui.TextWrapped(txt(text))
		imgui.PopStyleColor(1)
	end

	local ACTION_BAR_HEIGHT = 30

	--- A button with its chat command in a paler colour. An imgui label has one colour, so the text goes over an empty button.
	local function drawCommandButton(text, command, id, width, primary)
		command = '(' .. command .. ')'
		local pos = imgui.GetCursorPos()
		local size = imgui.ImVec2(width, ACTION_BAR_HEIGHT)
		local pressed
		if primary then pressed = theme.primaryButton('###' .. id, size) else pressed = imgui.Button('###' .. id, size) end
		local gap = 6
		local textSize, commandSize = imgui.CalcTextSize(txt(text)), imgui.CalcTextSize(txt(command))
		imgui.SetCursorPos(imgui.ImVec2(pos.x + (width - textSize.x - gap - commandSize.x) / 2, pos.y + (ACTION_BAR_HEIGHT - textSize.y) / 2))
		imgui.TextColored(primary and theme.bg or theme.text, txt(text))
		imgui.SameLine(0, gap)
		imgui.TextColored(primary and theme.rgb('111213', 0.78) or theme.muted, txt(command))
		-- Back to the right of the button, as if nothing was drawn over it.
		imgui.SetCursorPos(imgui.ImVec2(pos.x + width + imgui.GetStyle().ItemSpacing.x, pos.y))
		return pressed
	end

	--- Keep to the row, the next item of this width ends at the right edge.
	local function sameLineRight(width)
		imgui.SameLine(imgui.GetWindowWidth() - 18 - width)
	end

	--- "Курс: BTC 49 109 $ · ASC 47 000 $ · 5 минут назад" and the button on the right.
	local function drawRateRow()
		if lastRate then
			local asc = tonumber(lastRate.ascRate)
			local at = tonumber(lastRate.rateAt)
			imgui.TextDisabled(txt('Курс: BTC ' .. pay.spaced(lastRate.btcRate) .. ' $' .. (asc and ' · ASC ' .. pay.spaced(asc) .. ' $' or '')
				.. (at and ' · ' .. (formatRelative(at) or formatDateTime(at)) or '')))
		else
			imgui.TextDisabled(txt('Курс неизвестен'))
		end
		if isEnabled or pay.run then return end
		if rate.busy() then
			local wait = txt('узнаю курс...')
			sameLineRight(imgui.CalcTextSize(wait).x)
			imgui.TextDisabled(wait)
			return
		end
		local label = txt('Обновить')
		sameLineRight(imgui.CalcTextSize(label).x + imgui.GetStyle().FramePadding.x * 2)
		if imgui.SmallButton(label .. '###rate') then rate.call(true) end
	end

	--- All that drawActionBar takes: the separator, the row of the rate, the buttons.
	local function actionBarHeight()
		return 10 + imgui.CalcTextSize('A').y + imgui.GetStyle().ItemSpacing.y * 2 + ACTION_BAR_HEIGHT
	end

	--- The bottom of the main tab: both actions, or what is going on now with a stop button.
	local function drawActionBar()
		imgui.Separator()
		drawRateRow()
		imgui.Spacing()
		local avail = imgui.GetContentRegionAvail().x
		local width = (avail - imgui.GetStyle().ItemSpacing.x) / 2
		if isEnabled or pay.run then
			local status
			if isEnabled then
				status = 'Идёт сбор' .. (#collectingHouses > 0 and string.format(': дом %d из %d', currentHouseIndex, #collectingHouses) or '...')
			else
				status = 'Идёт пополнение' .. (pay.run.house and ': дом №' .. pay.run.house.number or '...')
			end
			imgui.TextColored(COLOR_GOOD, txt(status))
			imgui.SameLine(avail - width + imgui.GetStyle().WindowPadding.x)
			if drawCommandButton('Остановить', '/crstop', 'stoprun', width) then
				-- A top-up is stopped alone; for a collection it is the same as /crstop, the timer would start it again.
				if isEnabled then stopEverything() else pay.stop() end
			end
			return
		end
		-- The window closes: both jobs go on in the game, and the player should be watching that.
		if drawCommandButton(withIcon('working', 'Начать сбор'), '/crstart', 'startrun', width, true) then
			window[0] = false
			startCryptoCollection()
		end
		if drawCommandButton(withIcon('money', 'Пополнить электричество'), '/crpay', 'paystart', width) then
			window[0] = false
			pay.command()
		end
	end

	--- A row of framed tiles, a caption over a value, sharing the width evenly.
	---@param tiles {caption: string, value: number, format: function, color: table}[] zero values are muted.
	local function drawTiles(tiles)
		local style = imgui.GetStyle()
		local gap = style.ItemSpacing.x
		local width = (imgui.GetContentRegionAvail().x - gap * (#tiles - 1)) / #tiles
		-- Two spare pixels, or rounding would bring up a scrollbar.
		local height = imgui.CalcTextSize('A').y * 2 + style.ItemSpacing.y + style.WindowPadding.y * 2 + 2
		for i, tile in ipairs(tiles) do
			if i > 1 then imgui.SameLine(0, gap) end
			imgui.BeginChild('##tile' .. i, imgui.ImVec2(width, height), true)
			imgui.TextDisabled(txt(tile.caption))
			imgui.TextColored(tile.value == 0 and theme.muted or tile.color, txt(tile.format(tile.value)))
			imgui.EndChild()
		end
	end

	local function drawHistoryTab()
		-- Period switch: the buttons split the width evenly.
		local avail = imgui.GetContentRegionAvail().x
		local spacing = imgui.GetStyle().ItemSpacing.x
		local buttonWidth = (avail - spacing * (#PERIODS - 1)) / #PERIODS
		for i, period in ipairs(PERIODS) do
			if i > 1 then imgui.SameLine(0, spacing) end
			if drawToggle(period.title, periodIndex == i, 'period' .. i, imgui.ImVec2(buttonWidth, 0)) then
				periodIndex = i
				selectedRun = nil
			end
		end
		imgui.Spacing()

		local period = PERIODS[periodIndex]
		local totals = periodTotals(period.key)
		local runs = totals.runs
		drawTiles({
			{caption = 'Сбор BTC', value = totals.btc, format = pay.spaced, color = COLOR_GOLD},
			{caption = 'ASC', value = totals.asc, format = pay.spaced, color = COLOR_WARN},
			{caption = 'Электричество', value = totals.electricity, format = pay.shortMoney, color = theme.text},
			{caption = 'Доход', value = totals.income, format = lastRate and pay.shortMoney or function() return 'нет курса' end, color = COLOR_GOOD},
		})
		imgui.TextDisabled(txt(string.format('%d %s', runs, plural(runs, 'сбор', 'сбора', 'сборов'))))

		-- On the right, when the last run was.
		local newest = lastRunTs()
		if newest then
			local when = 'последний ' .. (formatRelative(newest) or formatDateTime(newest))
			sameLineRight(imgui.CalcTextSize(txt(when)).x)
			imgui.TextDisabled(txt(when))
			if imgui.IsItemHovered() then
				imgui.SetTooltip(txt('Последний сбор: ' .. formatDateTime(newest)))
			end
		end

		-- The history is not hidden behind a missing optional library: the data is shown as is, and the icons get a single line of explanation.
		if not iconsReady then
			imgui.TextDisabled(txt('Значки не найдены. Положите fAwesome6.lua в moonloader/lib - вид станет компактнее.'))
		end
		imgui.Separator()

		local list = periodRuns(period.key)
		-- The list scrolls on its own, the action bar stays at the bottom.
		imgui.BeginChild('##runs', imgui.ImVec2(-1, -actionBarHeight()), false)
		if #list == 0 then
			imgui.TextDisabled(txt('За этот период сборов не было.'))
			if runs > 0 then
				imgui.TextDisabled(txt('Итоги выше учтены, но подробности старых сборов уже вытеснены.'))
			elseif newest then
				imgui.TextDisabled(txt('Последний сбор: ' .. formatDateTime(newest)))
			end
		end
		for _, run in ipairs(list) do
			local key = tostring(run.ts)
			if drawRunCard(run, key, selectedRun == key) then
				-- An if on purpose: "X and nil or key" always returns key because nil is falsy, and the run could never be collapsed.
				if selectedRun == key then
					selectedRun = nil
				else
					selectedRun = key
				end
			end
			if selectedRun == key then
				imgui.BeginChild('##detail' .. key, imgui.ImVec2(-1, detailHeight(run)), true)
				drawRunDetail(run)
				imgui.EndChild()
			end
		end
		imgui.EndChild()
		drawActionBar()
	end

	local DEBUG_LEVEL_NAMES = {[0] = 'Выключена', [1] = 'Обычная', [2] = 'Подробная'}
	local CHAT_SUMMARY_NAMES = {{'full', 'По всем домам'}, {'short', 'Кратко'}, {'off', 'Выключена'}}
	local DEBUG_LEVEL_HINTS = {
		[0] = 'Ничего не пишется.',
		[1] = 'Пишется ход сбора: дома, карты, ответы на диалоги.',
		[2] = 'То же плюс сырые строки, уходящие в интерфейс игры. Файл растёт быстро.',
	}
	local DEBUG_TARGET_NAMES = {
		{'chat', 'в чат'},
		{'log', 'в отдельный файл'},
		{'both', 'везде'},
	}

	--- One line on what the timer is doing now, for the settings tab.
	local function autoStatusText()
		if isEnabled then return 'Идёт сбор.' end
		if auto.countdownAt then
			return 'Сбор начнётся через ' .. formatWait(math.ceil(auto.countdownAt - os.clock())) .. '.'
		end
		local left = auto.nextAt - os.time()
		if auto.waitReason then
			return 'Ждёт: ' .. auto.waitReason .. '.' .. (left > 0 and ' Повтор через ' .. formatWait(left) .. '.' or '')
		end
		if left > 0 then
			return 'Следующий сбор через ' .. formatWait(left) .. '.'
		end
		return 'Сбор начнётся, как только вы будете свободны.'
	end

	local function drawSettingsTab()
		local s = config.settings
		local dirty = false

		imgui.TextColored(COLOR_GOLD, txt('Автосбор'))
		uiAuto[0] = s.auto_collect
		if imgui.Checkbox(txt('Собирать автоматически'), uiAuto) then
			setAutoCollect(uiAuto[0])
		end
		imgui.SameLine()
		imgui.TextDisabled(txt('(/crauto)'))
		local value, changed = drawStepper('autoint', s.auto_interval_hours, 1, AUTO_INTERVAL_MAX, 1, 3, ' ч', COLOR_TIME, 'каждые')
		if changed then
			s.auto_interval_hours = value
			dirty = true
		end
		local retryChanged
		value, retryChanged = drawStepper('autoretry', s.auto_retry_minutes, 1, AUTO_RETRY_MAX, 1, 5, ' мин', COLOR_TIME, 'повтор, если вы заняты или сбор прервался')
		if retryChanged then
			s.auto_retry_minutes = value
			dirty = true
		end
		-- A new interval or retry applies to the run that already ended.
		if changed or retryChanged then
			recomputeAutoNext()
		end
		if s.auto_collect then
			imgui.TextColored(COLOR_GOOD, txt(autoStatusText()))
		end
		textNoteWrapped(AUTO_TIMING_NOTE .. ' Команда /crauto включает и выключает его. /crstop останавливает идущий сбор и тоже выключает автосбор.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Охлаждение карт: когда предупреждать'))
		value, changed = drawStepper('coolurg', s.cooling_urgent, 0, 100, 1, 10, '%', COLOR_BAD, 'ниже - красный, пора срочно')
		if changed then
			s.cooling_urgent = value
			dirty = true
		end
		value, changed = drawStepper('coolsoon', s.cooling_soon, 0, 100, 1, 10, '%', COLOR_WARN, 'ниже - жёлтый, скоро пора')
		if changed then
			s.cooling_soon = value
			dirty = true
		end
		textNoteWrapped('Влияет только на цвет в истории и на сводку в чате. Охлаждающую жидкость скрипт не заливает.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Электричество домов: когда предупреждать'))
		value, changed = drawStepper('balurg', s.balance_urgent, 0, BALANCE_MAX_MLN, 1, 5, ' млн', COLOR_BAD, 'ниже - красный, пора срочно')
		if changed then
			s.balance_urgent = value
			dirty = true
		end
		value, changed = drawStepper('balsoon', s.balance_soon, 0, BALANCE_MAX_MLN, 1, 5, ' млн', COLOR_WARN, 'ниже - жёлтый, скоро пора')
		if changed then
			s.balance_soon = value
			dirty = true
		end
		textNoteWrapped('Влияет только на цвет в истории и на сводку в чате. На пополнение не влияет: /crpay всегда пополняет до максимума.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Игнорируемые дома'))
		textNoteWrapped('Эти дома скрипт пропускает и при сборе, и при пополнении электричества.')

		local ignoredList = {}
		for numStr in pairs(parseIgnoredHouses()) do
			table.insert(ignoredList, tonumber(numStr))
		end
		table.sort(ignoredList)

		if #ignoredList == 0 then
			imgui.TextDisabled(txt('Список пуст.'))
		else
			for _, num in ipairs(ignoredList) do
				imgui.TextColored(COLOR_HOUSE, txt(withIcon('house', tostring(num))))
				imgui.SameLine()
				if imgui.Button(txt('Убрать') .. '###unignore' .. num) then
					removeIgnoredHouse(tostring(num))
				end
			end
		end

		imgui.PushItemWidth(80)
		imgui.InputTextWithHint('##ignoreinput', txt('номер'), uiIgnoreInput, ffi.sizeof(uiIgnoreInput))
		imgui.PopItemWidth()
		imgui.SameLine()
		if imgui.Button(txt('Добавить в игнор') .. '###ignoreadd') then
			local numStr = ffi.string(uiIgnoreInput):match('%d+')
			if numStr then
				addIgnoredHouse(numStr)
				uiIgnoreInput[0] = 0
			end
		end
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Сводка в чат после сбора'))
		for i, mode in ipairs(CHAT_SUMMARY_NAMES) do
			if i > 1 then imgui.SameLine() end
			if drawToggle(mode[2], s.chat_summary == mode[1], 'sum' .. mode[1]) then
				s.chat_summary = mode[1]
				dirty = true
			end
		end
		textNoteWrapped('Кратко - итог и только дома, где пора обслужить карты, пополнить счёт или карты на паузе. Всё по домам - на вкладке «Главная».')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Telegram'))
		if tg.effil then
			uiTelegram[0] = s.telegram
			if imgui.Checkbox(txt('Присылать итоги сбора в Telegram'), uiTelegram) then
				s.telegram = uiTelegram[0]
				dirty = true
			end
			imgui.SameLine()
			if imgui.Button(txt('Инструкция') .. '###telegram_guide') then
				os.execute('start ' .. tg.GUIDE)
			end
			imgui.PushItemWidth(330)
			if imgui.InputText(txt('Токен') .. '###telegram_token', uiTgToken, ffi.sizeof(uiTgToken), imgui.InputTextFlags.Password) then
				s.telegram_token = ffi.string(uiTgToken):gsub('%s', '')
				dirty = true
			end
			if imgui.InputText(txt('Chat ID') .. '###telegram_chat', uiTgChat, ffi.sizeof(uiTgChat)) then
				s.telegram_chat = ffi.string(uiTgChat):gsub('%s', '')
				dirty = true
			end
			imgui.PopItemWidth()
			if imgui.Button(txt('Проверить') .. '###telegram_test') then tg.test() end
			if tg.queue[1] then
				imgui.SameLine()
				imgui.TextDisabled(txt('Отправляю...'))
			elseif tg.state then
				if not tg.state.bad then imgui.SameLine() end
				imgui.TextColored(tg.state.bad and COLOR_BAD or COLOR_GOOD, txt(tg.state.text))
				if tg.state.answer then textNoteWrapped('Ответ Telegram: ' .. tg.state.answer) end
			end
			textNoteWrapped('Нужен свой бот, настройка займёт пару минут. Придёт итог каждого сбора, срыв и выключение автосбора.')
		else
			textNoteWrapped('Нет библиотеки effil, поэтому уведомления недоступны. Она есть в сборке MoonLoader из лаунчера Arizona.')
		end
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Отладка'))
		for level = 0, 2 do
			if level > 0 then imgui.SameLine() end
			if drawToggle(DEBUG_LEVEL_NAMES[level], s.debug_level == level, 'lvl' .. level) then
				s.debug_level = level
				dirty = true
			end
		end
		imgui.TextDisabled(txt(DEBUG_LEVEL_HINTS[s.debug_level] or ''))

		if s.debug_level > 0 then
			imgui.Text(txt('Куда выводить:'))
			for _, target in ipairs(DEBUG_TARGET_NAMES) do
				imgui.SameLine()
				if drawToggle(target[2], s.debug_target == target[1], 'tg' .. target[1]) then
					s.debug_target = target[1]
					dirty = true
				end
			end
			-- The path only makes sense when we write to a file: with chat output there is none.
			if s.debug_target ~= 'chat' then
				imgui.TextDisabled(txt(configDir()))
				if imgui.Button(txt('Открыть папку') .. '###opendir') then
					os.execute('explorer "' .. configDir() .. '"')
				end
			end
		end
		imgui.Separator()

		if imgui.Checkbox(txt('Тихий режим'), uiSilent) then
			s.silent = uiSilent[0]
			if s.silent then ticker.active = false end
			dirty = true
		end
		textNoteWrapped('Только итоги в чат, без хода сбора и пополнения на экране. Может помочь в том случае, если при сборе вылетает игра.')
		imgui.Separator()

		if dirty then
			-- "Urgent" cannot be milder than "soon": otherwise the orange band disappears. Clamped here rather than in the buttons so the rule holds for any editing order.
			s.cooling_urgent = math.max(0, math.min(100, s.cooling_urgent))
			s.cooling_soon = math.max(0, math.min(100, s.cooling_soon))
			s.balance_urgent = math.max(0, math.min(BALANCE_MAX_MLN, s.balance_urgent))
			s.balance_soon = math.max(0, math.min(BALANCE_MAX_MLN, s.balance_soon))
			s.cooling_urgent = math.min(s.cooling_urgent, s.cooling_soon)
			s.balance_urgent = math.min(s.balance_urgent, s.balance_soon)

			COOLING_URGENT, COOLING_SOON = s.cooling_urgent, s.cooling_soon
			BALANCE_URGENT = s.balance_urgent * 1000000
			BALANCE_SOON = s.balance_soon * 1000000
			DEBUG_LEVEL, DEBUG_TARGET = s.debug_level, s.debug_target
			saveConfig()
		end

		if not confirmClear then
			if imgui.Button(txt('Очистить историю') .. '###clearhistory') then
				confirmClear = true
			end
			textNoteWrapped('Удалит все сборы и дневные итоги без возможности вернуть. Настройки останутся.')
		else
			imgui.TextColored(COLOR_BAD, txt('Удалить всю историю сборов? Это необратимо.'))
			if imgui.Button(txt('Да, удалить') .. '###clearyes') then
				os.remove(historyPath())
				daily.clear()
				loadWindowData()
				-- Not "no history, start now": that would fire seconds later while this window is still open.
				auto.lastTs, auto.lastStatus = nil, nil
				auto.nextAt = os.time() + autoRetrySec()
			end
			imgui.SameLine()
			if imgui.Button(txt('Отмена') .. '###clearno') then
				confirmClear = false
			end
		end
	end

	local function drawHelpTab()
		imgui.TextColored(COLOR_GOLD, txt('Что делает'))
		imgui.TextWrapped(txt('Обходит все ваши дома с майнинг-фермами, забирает накопленную криптовалюту с каждой видеокарты и запускает те карты, что стоят на паузе, если в них осталась охлаждающая жидкость. По окончании пишет итоги в чат и сохраняет сбор в историю.'))
		textNoteWrapped('Нужна «Флешка майнера»: именно через неё скрипт открывает список домов. Без неё сбор не запустится.')
		textNoteWrapped('Охлаждающую жидкость не заливает, только показывает, где пора.')
		imgui.TextWrapped(txt('Автосбор (вкладка «Настройки» или /crauto) запускает сбор сам: через заданное число часов после прошлого сбора. Если вы заняты (открыт диалог или чат) или сбор прервался, он пробует снова через несколько минут. ' .. AUTO_TIMING_NOTE .. ' Остановить всё - /crstop.'))
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Пополнение электричества'))
		imgui.TextWrapped(txt('Введите /crpay или откройте в банке список домов и нажмите первую строку «Пополнить все дома». Скрипт сам пройдёт по домам, ход видно внизу экрана. Остановить - /crstop.'))
		textNoteWrapped('Пополняет до максимума, флешка майнера для этого не нужна. Сам, без вашей команды, не платит. Пропускает дома из списка игнорируемых и те, что игра не даёт пополнить: чужие, квартиры, без подвала.')
		textNoteWrapped('На «Главной» видно, сколько денег внесено за период. Считается и то, что вы платите в банке сами.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Доход и курс'))
		imgui.TextWrapped(txt('Доход - это добыча по курсу банка того дня, когда она собрана. Раз в день, после сбора, скрипт сам звонит в банк (8828), узнаёт курс и закрывает телефон.'))
		textNoteWrapped('Если телефон открыт, сам не звонит. Узнать курс ещё раз можно кнопкой «Обновить» на «Главной», открытый телефон она закроет. Расходы из дохода не вычитаются.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Telegram'))
		imgui.TextWrapped(txt('Скрипт может присылать итог каждого сбора в Telegram через вашего бота, а ещё написать, если сбор прервался или автосбор выключился. Включается на вкладке «Настройки», там же ссылка на инструкцию.'))
		textNoteWrapped('Если автосбор срывается несколько раз подряд, придёт одно сообщение. После /crstop ничего не приходит.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Цвета'))
		imgui.TextColored(COLOR_BAD, txt('Красный'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- пора срочно: охлаждения или денег на счёте дома осталось мало'))
		imgui.TextColored(COLOR_WARN, txt('Жёлтый'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- скоро пора'))
		textNoteWrapped('Когда менять цвет, задаётся в настройках. На сбор и пополнение это не влияет.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Страница на сайте'))
		imgui.TextWrapped(txt('Там описание, скриншоты и список изменений. Нашли ошибку, чего-то не хватает или есть идея - напишите на arzhub.top/support.'))
		imgui.TextDisabled(txt(SITE_URL))
		if imgui.Button(txt('Открыть страницу') .. '###opensite') then
			os.execute('start ' .. SITE_URL)
		end
		imgui.SameLine()
		if imgui.Button(txt('Скопировать ссылку') .. '###copysite') then
			setClipboardText(SITE_URL)
		end
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Команды'))
		imgui.Text(txt('/crypto'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- открыть это окно'))
		imgui.Text(txt('/crstart'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- начать сбор'))
		imgui.Text(txt('/crpay'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- пополнить электричество во всех домах'))
		imgui.Text(txt('/crstop'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- остановить сбор или пополнение и выключить автосбор'))
		imgui.Text(txt('/crauto'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- включить или выключить автосбор'))
		imgui.Text(txt('/crupdate'))
		imgui.SameLine()
		imgui.TextDisabled(txt('- проверить обновления (ставит менеджер ArzHub)'))
		textNoteWrapped('Сбор и пополнение можно запустить и кнопками внизу вкладки «Главная».')
		textNoteWrapped('Раньше /crypto сразу начинала сбор, теперь для этого /crstart. Команды /crstats, /crconfig и /crhelp тоже открывают это окно.')
		imgui.Separator()

		imgui.TextColored(COLOR_GOLD, txt('Файлы'))
		imgui.TextDisabled(txt(configDir()))
		if imgui.Button(txt('Открыть папку') .. '###opendirhelp') then
			os.execute('explorer "' .. configDir() .. '"')
		end
		textNoteWrapped('Там лежат настройки, история сборов и файл отладки. Историю можно удалить кнопкой в настройках. Не отправляйте никому config.ini: в нём токен вашего бота.')
		if not iconsReady then
			textNoteWrapped('Значки в окне рисует библиотека fAwesome6. Её нет - поэтому вместо значков подписи словами. Положите fAwesome6.lua в moonloader/lib, если хотите компактный вид.')
		end
	end

	imgui.OnFrame(
		function() return window[0] end,
		function()
			local resX, resY = getScreenResolution()
			imgui.SetNextWindowPos(imgui.ImVec2(resX / 2, resY / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
			imgui.SetNextWindowSize(imgui.ImVec2(720, 560), imgui.Cond.FirstUseEver)

			-- End() is mandatory even when Begin() returned false (the window is collapsed or clipped), otherwise the imgui window stack goes out of sync and the game crashes inside the library itself.
			if imgui.Begin(txt('Crypto Collector v' .. thisScript().version), window, imgui.WindowFlags.NoCollapse) then
				if imgui.BeginTabBar('##tabs', TAB_BAR_NO_TOOLTIP) then
					local function tabFlag(name)
						return forcedTab == name and TAB_SET_SELECTED or 0
					end

					if imgui.BeginTabItem(txt('Главная'), nil, tabFlag('history')) then
						drawHistoryTab()
						imgui.EndTabItem()
					end
					if imgui.BeginTabItem(txt('Настройки'), nil, tabFlag('settings')) then
						drawSettingsTab()
						imgui.EndTabItem()
					end
					if imgui.BeginTabItem(txt('Справка'), nil, tabFlag('help')) then
						drawHelpTab()
						imgui.EndTabItem()
					end
					forcedTab = nil  -- The forced tab lasts a single frame.
					imgui.EndTabBar()
				end
			end
			imgui.End()
		end
	)
end

local WM_KEYDOWN, WM_KEYUP = 0x100, 0x101
local VK_ESCAPE = 0x1B

--- Esc closes the window. Done through window messages rather than by polling the key, because only here can the message be hidden from the game - otherwise Esc would close the window and open the pause menu at the same time. The message is swallowed only while our window is open, so the pause menu keeps working the rest of the time.
function onWindowMessage(msg, wparam, lparam)
	if not hasWindow or not window[0] then
		return
	end
	if wparam ~= VK_ESCAPE or (msg ~= WM_KEYDOWN and msg ~= WM_KEYUP) then
		return
	end
	-- Esc belongs to the chat and to dialogs first: with either of them open the window stays as it is.
	if isPauseMenuActive() or sampIsChatInputActive() or sampIsDialogActive() then
		return
	end
	-- Both messages are swallowed, but the window closes on the release. If imgui never sees the key go up it keeps believing Esc is held down, and text fields in the next window that opens lose their focus.
	consumeWindowMessage(true, false)
	if msg == WM_KEYUP then
		window[0] = false
	end
end

--- Send a string to CEF to display notifications.
---@param str string
---@param is_encoded boolean
function visualCEF(str, is_encoded)
	-- Single choke point for silent mode: no emulated packet ever leaves the script.
	if config.settings.silent then
		return
	end
	-- CEF> / CEF= / CEF< bracket the emulated packet so a hard crash shows exactly which step died: a log ending on CEF> means the fault is inside the emulated dispatch.
	cefSeq = cefSeq + 1
	local seq = cefSeq
	debugLog(string.format('CEF> #%d len=%d enc=%d', seq, #str, is_encoded and 1 or 0))
	local bs = raknetNewBitStream()
	raknetBitStreamWriteInt8(bs, 17)
	raknetBitStreamWriteInt32(bs, 0)
	raknetBitStreamWriteInt16(bs, #str)
	raknetBitStreamWriteInt8(bs, is_encoded and 1 or 0)
	if is_encoded then
		raknetBitStreamEncodeString(bs, str)
	else
		raknetBitStreamWriteString(bs, str)
	end
	raknetEmulPacketReceiveBitStream(220, bs)
	debugLog(string.format('CEF= #%d emul вернулся', seq))
	raknetDeleteBitStream(bs)
	debugLog(string.format('CEF< #%d готово', seq))
end

--- Show an Arizona notification and run the callback right away. There used to be a queue with its own thread here that spaced the popups out in time, but per-house progress moved to the ticker long ago, and there are only a couple of event notifications per run, seconds apart - there was nothing left to space out.
---@param type 'info' | 'error' | 'success' | 'halloween'
---@param title string
---@param text string
---@param time number display time in ms.
---@param callback function|nil runs right after the popup is shown.
local function notify(type, title, text, time, callback)
	local function escape_js(s)
		return s:gsub("\\", "\\\\"):gsub('"', '\\"')
	end
	local str = ('window.executeEvent("event.notify.initialize", "[\\\"%s\\\", \\\"%s\\\", \\\"%s\\\", \\\"%s\\\"]");')
		:format(escape_js(type), escape_js(title), escape_js(text), escape_js(tostring(time)))
	visualCEF(str, true)
	if callback then
		callback()
	end
end

-- Dialog delay system (from MiningToolFixed).
local jsonTimer = {
	isActive = false,
	lastTime = os.clock(),
	dialogId = 0,
	button = 0,
	listItem = 0,
	text = ''
}

-- Check whether MiningTool is present.
local function checkMiningToolActivity()
	-- The config comes first, an explicit setting wins.
	local configPath = getWorkingDirectory() .. '\\config\\[JF, F] Mining Tools [Fixed]\\config.json'
	local content = readFile(configPath)
	if content then
		local config = decodeJson(content)
		if config then
			return config.on == true
		end
	end

	-- No config - check for the script file instead (enabled by default).
	local scriptPath = getWorkingDirectory() .. '\\MiningToolFixed.lua'
	return doesFileExist(scriptPath)
end

--region UPDATES (/crupdate): only through the ArzHub manager, the script just says where to get them

local UPDATE_MANIFEST_URL = 'https://arzhub.top/hub/manifest.json'
local UPDATE_SCRIPT_ID = 'crypto-collector'
local UPDATE_MANIFEST_TIMEOUT = 10 -- seconds.
local MANAGER_URL = 'https://arzhub.top/hub'
local VIA_MANAGER = 'Обновления - через менеджер ArzHub: {FFC870}' .. MANAGER_URL

-- "2.10.0" -> 2010000, so versions compare numerically.
local function versionNum(v)
	local a, b, c = tostring(v or ''):match('^(%d+)%.(%d+)%.(%d+)$')
	if not a then return nil end
	return tonumber(a) * 1000000 + tonumber(b) * 1000 + tonumber(c)
end

-- Unguarded on purpose: removing a missing file is a harmless no-op.
local function removeIfExists(path)
	return os.remove(path)
end

-- Whichever of {callback, timeout} fires first wins, the other one is a no-op.
local function withTimeout(seconds, onTimeout)
	local done = false
	lua_thread.create(function()
		wait(seconds * 1000)
		if not done then
			done = true
			onTimeout()
		end
	end)
	return function()
		if done then return false end
		done = true
		return true
	end
end

local function updateStatus(msg)
	sampAddChatMessage(tag .. cyr(msg), -1)
end

-- Asked right before a line goes out, not at load: by then every script is loaded.
local function managerRunning()
	return script.find('ArzHub') ~= nil
end

-- Exactly one of onEntry(entry) / onError() fires.
local function fetchManifestEntry(onEntry, onError)
	local manifestPath = thisScript().path .. '.manifest.tmp'
	removeIfExists(manifestPath)
	local dl_status = moonloader.download_status
	local claim = withTimeout(UPDATE_MANIFEST_TIMEOUT, function()
		removeIfExists(manifestPath)
		onError()
	end)

	-- The id and version tell the site which scripts run without the manager, nothing else is sent.
	local url = UPDATE_MANIFEST_URL .. '?script=' .. UPDATE_SCRIPT_ID .. '&v=' .. thisScript().version
	-- Only the final status: at STATUS_ENDDOWNLOADDATA the file may not be in place yet, and decodeJson('') is logged as an exception even under pcall.
	downloadUrlToFile(url, manifestPath, function(_, status)
		if status ~= dl_status.STATUSEX_ENDDOWNLOAD or not claim() then return end
		local content = readFile(manifestPath)
		removeIfExists(manifestPath)
		if not content or content == '' then
			onError()
			return
		end
		local ok, data = pcall(decodeJson, content)
		if not ok or type(data) ~= 'table' or not data.scripts then
			onError()
			return
		end
		for _, item in ipairs(data.scripts) do
			if item.id == UPDATE_SCRIPT_ID then
				onEntry(item)
				return
			end
		end
		onError()
	end)
end

-- Strictly "remote > local": a newer local build is never offered an older one.
local function isNewer(entry)
	local remote, current = versionNum(entry.version), versionNum(thisScript().version)
	return remote and current and remote > current
end

local function newVersionText(entry)
	return 'Вышла {FFC870}v' .. entry.version .. '{FFFFFF}. Обновить можно через менеджер ArzHub: {FFC870}' .. MANAGER_URL
end

local function checkForUpdate()
	if managerRunning() then
		updateStatus('Обновления - через менеджер: {FFC870}/hub')
		return
	end
	fetchManifestEntry(
		function(entry)
			if isNewer(entry) then
				updateStatus(newVersionText(entry))
			else
				updateStatus('У вас последняя версия {FFC870}v' .. thisScript().version .. '{FFFFFF}. ' .. VIA_MANAGER)
			end
		end,
		function()
			updateStatus('Не удалось проверить обновления. ' .. VIA_MANAGER)
		end
	)
end

-- Once at load, and only without the manager: silent unless a new version is out.
local function checkForUpdateSilently()
	if managerRunning() then return end
	fetchManifestEntry(
		function(entry)
			if isNewer(entry) and not managerRunning() then updateStatus(newVersionText(entry)) end
		end,
		function() end
	)
end
--endregion

function main()
	repeat wait(0) until isSampAvailable()
	wait(1000)

	-- Leftovers of the old self-updater; .old stays as the way back to the previous build.
	removeIfExists(thisScript().path .. '.tmp')
	removeIfExists(thisScript().path .. '.manifest.tmp')

	if hasWindow then
		sampAddChatMessage(tag .. cyr('Загружен {FFC870}v' .. thisScript().version .. '{FFFFFF}. Меню: {FFC870}/crypto{FFFFFF}. Сбор: {FFC870}/crstart'), -1)
	else
		sampAddChatMessage(tag .. cyr('Загружен {FFC870}v' .. thisScript().version .. '{FFFFFF}. Команды: {FFC870}/crypto{FFFFFF}. Сбор: {FFC870}/crstart'), -1)
		sampAddChatMessage(tag .. cyr('{D8D8D8}Библиотеки {FFFFFF}mimgui{D8D8D8} нет, поэтому окна не будет.'), -1)
	end
	sampRegisterChatCommand('crypto', showMain)
	sampRegisterChatCommand('crconfig', showConfig)
	sampRegisterChatCommand('crstats', showCollectionStats)
	sampRegisterChatCommand('crupdate', checkForUpdate)
	sampRegisterChatCommand('crhelp', showHelp)
	sampRegisterChatCommand('crstart', startByCommand)
	sampRegisterChatCommand('crauto', toggleAutoCollect)
	sampRegisterChatCommand('crstop', stopEverything)
	sampRegisterChatCommand('crpay', pay.command)
	-- Old names: never advertised anywhere anymore, kept only for people used to them.
	sampRegisterChatCommand('cconfig', showConfig)
	sampRegisterChatCommand('cstats', showCollectionStats)
	sampRegisterChatCommand('chelp', showHelp)
	debugLog(string.format('=== запуск v%s, тихий режим %s, уровень отладки %d, вывод %s ===',
		thisScript().version, config.settings.silent and 'вкл' or 'выкл', DEBUG_LEVEL, DEBUG_TARGET))
	checkForUpdateSilently()
	while true do
		wait(100)
		-- Anything logged from here on runs on the main tick, not inside a RakNet callback.
		debugCtx = 'main'
		-- Handle the dialog delay.
		if jsonTimer.isActive then
			if jsonTimer.lastTime + 0.125 <= os.clock() then
				jsonTimer.lastTime = os.clock()
				jsonTimer.isActive = false
				debugLog(string.format('RESP! отправляю dlg=%s btn=%s item=%s', tostring(jsonTimer.dialogId), tostring(jsonTimer.button), tostring(jsonTimer.listItem)))
				sampSendDialogResponse(jsonTimer.dialogId, jsonTimer.button, jsonTimer.listItem, jsonTimer.text)
				debugLog('RESP. отправлено')
			end
		end
		pay.tick()
		rate.tick()
		tg.tick()
		if daily.saveAt and os.clock() >= daily.saveAt then daily.flush() end
		if finishDue then
			if isEnabled then
				finishCollection()
			end
			finishDue = false
		end
		if stopDue then
			local reason = stopDue
			stopDue = nil
			-- Retrying cannot fix either reason, so the timer goes off instead of firing every few minutes; nothing was collected, so no history record.
			local wasAuto = config.settings.auto_collect
			if wasAuto then setAutoCollect(false) end
			stopCollection(false, true, (wasAuto and 'автосбор выключен. ' or 'сбор не начался. ') .. reason)
			if wasAuto then
				sampAddChatMessage(tag .. cyr('{FF5555}' .. reason .. ', автосбор выключен.{FFFFFF} Включить снова: {FFC870}/crauto'), -1)
			end
		end
		if flashminerRetry and os.clock() >= flashminerRetry.at then
			local retry = flashminerRetry
			flashminerRetry = nil
			if isEnabled and currentHouseIndex == retry.step and expectedDialog == DIALOG_HOUSE_LIST then
				debugLog('skipHouse: список не открылся, отправляем /flashminer')
				spareListUntil = os.clock() + 5
				sampSendChat('/flashminer')
			end
		end
		-- No house list after /flashminer (a CEF window on top, lag, a reconnect): without this the run would wait forever and block the timer.
		-- No dialog for a while (a CEF window on top, lag, a reconnect into the CEF login): without this the run would wait forever and block the timer.
		if isEnabled and not finishDue and os.time() - lastProgressAt >= STALL_TIMEOUT then
			debugLog('нет диалогов ' .. STALL_TIMEOUT .. ' сек, прерываю сбор')
			-- Before the house list nothing was collected: a retry every few minutes must not flood the history.
			stopCollection(false, #collectingHouses == 0)
		end
		tickAutoCollect()
		-- Keep the ticker rows fresh at a one-second cadence like the server: otherwise they age towards showTime and the next sparse update visibly recreates them.
		if isEnabled and ticker.active and os.clock() - ticker.lastSent >= 1.0 then
			sendTickerRows()
		end
	end
end

local function buildSummaryParts()
	local summaryParts = {}
	if cryptoAnalysys.btc > 0 then
		table.insert(summaryParts, string.format(':coin: {FFD700}%d BTC{FFFFFF}', cryptoAnalysys.btc))
	end
	if cryptoAnalysys.asc > 0 then
		table.insert(summaryParts, string.format(':arz: {FFA500}%d ASC{FFFFFF}', cryptoAnalysys.asc))
	end
	return summaryParts
end

-- Build the notification parts (no emoji, no colors).
local function buildNotifyParts()
	local notifyParts = {}
	if cryptoAnalysys.btc > 0 then
		table.insert(notifyParts, cryptoAnalysys.btc .. ' BTC')
	end
	if cryptoAnalysys.asc > 0 then
		table.insert(notifyParts, cryptoAnalysys.asc .. ' ASC')
	end
	return notifyParts
end

local function printHistoryHint()
	sampAddChatMessage(tag .. cyr(':bar_chart: {D8D8D8}История всех сборов: {FFC870}/crypto'), -1)
end

-- Colour as a signal in the chat, as in the window: a zero is muted, a harvest or a problem is coloured, everything else is white.
local CHAT_MUTED = '{9A9A9A}'

local function chatCount(value, signalColor, suffix)
	local color = value == 0 and CHAT_MUTED or signalColor or '{FFFFFF}'
	return color .. value .. (suffix or '') .. '{FFFFFF}'
end

--- Whether the house needs a visit: paused cards, cooling getting low or a low account.
local function houseNeedsAttention(house)
	return house.cards.paused > 0 or house.cards.soon > 0 or house.cards.urgent > 0 or balanceLevel(house.balance) ~= nil
end

--- "Дом №821: на паузе 1, срочно обслужить 2, на счету 9,0 млн" for a house that needs a visit.
function tg.houseLine(house)
	local parts = {}
	local function add(text, count) if count > 0 then parts[#parts + 1] = text .. ' ' .. count end end
	add('на паузе', house.cards.paused)
	add('срочно обслужить', house.cards.urgent)
	add('скоро обслужить', house.cards.soon)
	if balanceLevel(house.balance) then parts[#parts + 1] = 'на счету ' .. pay.mln(house.balance) end
	return '⚠️ ' .. house.name .. ': ' .. table.concat(parts, ', ')
end

--- "450 BTC, 3 ASC (≈ 22,1 млн $)" at the last known rate, nil when nothing was collected. Called before the stats are reset.
---@param days table see daily.read
function tg.collected(days)
	local parts = buildNotifyParts()
	if #parts == 0 then return nil end
	local known = rate.latest(days)
	local income = known and cryptoAnalysys.btc * known.btcRate + cryptoAnalysys.asc * (tonumber(known.ascRate) or 0) or 0
	return table.concat(parts, ', ') .. (income > 0 and ' (≈ ' .. pay.shortMoney(income) .. ')' or '')
end

---@param days table see daily.read
function tg.finished(run, days)
	auto.failing = false
	if not config.settings.telegram then return end
	local collected = tg.collected(days)
	collected = collected and 'Собрано: ' .. collected or 'Ничего не собрано'
	local lines = {'✅ ' .. tg.who() .. ': сбор завершён за ' .. formatDuration(run.duration), collected .. ', домов: ' .. #run.houses}
	for _, house in ipairs(run.houses) do
		if houseNeedsAttention(house) then lines[#lines + 1] = tg.houseLine(house) end
	end
	if config.settings.auto_collect then lines[#lines + 1] = 'Следующий автосбор через ' .. formatWait(autoIntervalSec()) end
	tg.push(table.concat(lines, '\n'))
end

--- A run that did not finish by itself.
---@param reason? string told instead of what was collected: nothing was, and auto-collect will not retry.
function tg.failed(reason)
	if reason then
		tg.push('⛔ ' .. tg.who() .. ': ' .. reason)
		return
	end
	local retries = config.settings.auto_collect
	-- Auto-collect retries every few minutes: one message for the whole series.
	if not config.settings.telegram or retries and auto.failing then return end
	local collected = tg.collected(daily.read() or {})
	local message = tg.push('❌ ' .. tg.who() .. ': сбор прерван' .. (collected and ', успели ' .. collected or '')
		.. (retries and '\nПовтор через ' .. formatWait(autoRetrySec()) .. '. О следующих неудачах подряд не пишу.' or ''))
	if message and retries then message.series, auto.failing = true, true end
end

local function printHouseLine(house, showBTC, showASC)
	local totalCards = house.cards.working + house.cards.paused
	local parts = {string.format(':u1f3da: {FFFFFF}%s', house.name)}
	if showBTC then
		table.insert(parts, ':coin: ' .. chatCount(house.collected.btc, '{FFD700}', ' BTC'))
	end
	if showASC then
		table.insert(parts, ':arz: ' .. chatCount(house.collected.asc, '{FFA500}', ' ASC'))
	end
	table.insert(parts, string.format('Карты: :u23fa:%s :u23f8:%s', chatCount(house.cards.working), chatCount(house.cards.paused, '{FF5555}')))
	table.insert(parts, string.format('Охлаждение: :cool: %s :u1f6a8: %s :sos: %s',
		chatCount(totalCards - house.cards.soon - house.cards.urgent), chatCount(house.cards.soon, '{FFA500}'), chatCount(house.cards.urgent, '{FF5555}')))
	local level = balanceLevel(house.balance)
	local balanceColor = level == 'urgent' and '{FF5555}' or level and '{FFA500}' or '{FFFFFF}'
	table.insert(parts, balanceColor .. (house.balanceRaw or tostring(house.balance)))
	sampAddChatMessage(tag .. cyr(table.concat(parts, ' | ')), -1)
end

--- Per-house lines of a run, or of the given subset of its houses.
local function printHouseStats(run, houses)
	local showBTC = run.total.btc > 0
	local showASC = run.total.asc > 0
	for _, house in ipairs(houses or run.houses) do
		printHouseLine(house, showBTC, showASC)
	end
end

--- The run header with its tail, the house lines by the summary mode and the history hint.
local function printRunSummary(run, head)
	local mode = config.settings.chat_summary
	-- With no window the chat is the only place to see the houses, so 'short' means 'full' there.
	if mode == 'short' and not hasWindow then mode = 'full' end
	local houses, tail = nil, ''
	if mode == 'full' then
		houses, tail = run.houses, ' Статистика по домам:'
	elseif mode == 'short' then
		houses = {}
		for _, house in ipairs(run.houses) do
			if houseNeedsAttention(house) then table.insert(houses, house) end
		end
		tail = #houses > 0 and ' Требуют внимания:' or ' Все дома в порядке.'
	end
	sampAddChatMessage(tag .. cyr(head .. tail), -1)
	if houses then printHouseStats(run, houses) end
	printHistoryHint()
end

--- Last run stats into the chat. Needed when there is no window: without mimgui this is the only way to see them, and it behaves like 2.3.0.
local function printLastRunToChat()
	local runs = readHistory()
	local last = nil
	for _, run in ipairs(runs) do
		if not last or (tonumber(run.ts) or 0) > (tonumber(last.ts) or 0) then
			last = run
		end
	end
	if not last or type(last.total) ~= 'table' then
		sampAddChatMessage(tag .. cyr('{D8D8D8}История пуста. Запустите сбор командой {FFC870}/crstart'), -1)
		return
	end

	local parts = {}
	if (tonumber(last.total.btc) or 0) > 0 then
		table.insert(parts, string.format(':coin: {FFD700}%d BTC{FFFFFF}', last.total.btc))
	end
	if (tonumber(last.total.asc) or 0) > 0 then
		table.insert(parts, string.format(':arz: {FFA500}%d ASC{FFFFFF}', last.total.asc))
	end
	local collected = #parts > 0 and table.concat(parts, ' | ') or '{D8D8D8}ничего{FFFFFF}'
	local interrupted = last.status ~= 'success' and ' {FF5555}Сбор был прерван.{FFFFFF}' or ''
	sampAddChatMessage(tag .. cyr(string.format(':bar_chart: {FFC870}Последний сбор (%s).{FFFFFF}%s Собрано: %s',
		formatDuration(last.duration), interrupted, collected)), -1)
	printHouseStats(last)
end

--- Help into the chat - the same text as the window tab, only shorter.
local function printHelpToChat()
	sampAddChatMessage(tag .. cyr('{FFD700}Crypto Collector{FFFFFF} собирает криптовалюту со всех домов через Флешку майнера.'), -1)
	sampAddChatMessage(tag .. cyr('{FFC870}/crstart{FFFFFF} - запустить сбор, {FFC870}/crstats{FFFFFF} - статистика последнего сбора, {FFC870}/crupdate{FFFFFF} - проверить обновления.'), -1)
	sampAddChatMessage(tag .. cyr('{FFC870}/crauto{FFFFFF} - включить или выключить автосбор раз в несколько часов, {FFC870}/crstop{FFFFFF} - остановить сбор и автосбор, {FFC870}/crpay{FFFFFF} - пополнить электричество.'), -1)
	sampAddChatMessage(tag .. cyr('{D8D8D8}Пороги охлаждения и счёта, тихий режим и отладка настраиваются в файле:'), -1)
	sampAddChatMessage(tag .. cyr('{D8D8D8}' .. configDir() .. '\\config.ini'), -1)
	sampAddChatMessage(tag .. cyr('{D8D8D8}Окно с историей и настройками появится, если положить {FFFFFF}mimgui{D8D8D8} в moonloader/lib.'), -1)
end

-- Entry points. With no mimgui there is no window, so the commands print into the chat the way 2.3.0 did. /cstats, /cconfig and /chelp still work, unadvertised, for those used to the old names.
function showHelp()
	if hasWindow then
		openWindow('help')
	else
		printHelpToChat()
	end
end

function showConfig()
	if not hasWindow then
		sampAddChatMessage(tag .. cyr('{D8D8D8}Окно требует библиотеку {FFFFFF}mimgui{D8D8D8}, её нет. Настройки правятся в файле:'), -1)
		sampAddChatMessage(tag .. cyr('{D8D8D8}' .. configDir() .. '\\config.ini'), -1)
		return
	end
	openWindow('settings')
end

-- Delayed response helper (from MiningToolFixed).
local function sampSendDialogResponsed(dialogId, button, list, text)
	jsonTimer.isActive = true
	jsonTimer.dialogId = dialogId
	jsonTimer.button = button
	jsonTimer.listItem = list
	jsonTimer.text = text or ''
	-- RESP> pairs with RESP! and RESP. in the main loop: a log ending on RESP> means the process died on the way out of the handler while cancelling the dialog RPC, and one ending on RESP! means it died inside sampSendDialogResponse itself.
	debugLog(string.format('RESP> в очередь dlg=%s btn=%s item=%s', tostring(dialogId), tostring(button), tostring(list)))
end

function finishCollection()
    debugLog(string.format('finishCollection: домов %d, собрано %d BTC / %d ASC', #collectingHouses, cryptoAnalysys.btc, cryptoAnalysys.asc))
    isEnabled = false
    expectedDialog = nil
    -- Only a finish after the last house was refused still waits for the list the server reopens.
    if not finishDue then
        spareListUntil = 0
    end
    flashminerRetry, finishDue, clickedHouse = nil, false, nil
    stopTicker()
    local run = writeLastRunFile('success')
    local days = daily.read() or {}
    rate.afterRun(days)
    tg.finished(run, days)
 	-- Build the collection summary.
	local summaryParts = buildSummaryParts()
	local notifyParts = buildNotifyParts()
	local durationText = formatDuration(run.duration)

    -- Notification suffix: the enabled cards.
    local enabledSuffix = ''
    local enabledNotifySuffix = ''
    if enabledCardsCount > 0 then
        enabledSuffix = string.format(' | :u23fa: {FFFFFF}Включено карт: {32CD32}%d{FFFFFF}', enabledCardsCount)
        enabledNotifySuffix = cyr('. Включено карт: ') .. enabledCardsCount
    end

    -- Show the notification with a callback that writes into the chat.
    if #notifyParts > 0 then
        local head = string.format(':tada: {FFC870}Сбор завершён за %s.{FFFFFF} Всего собрано: %s%s.', durationText, table.concat(summaryParts, ' | '), enabledSuffix)
        notify('success', 'Crypto Collector', cyr('Сбор завершён за ' .. durationText .. '! Собрано: ' .. table.concat(notifyParts, ', ')) .. enabledNotifySuffix, 4000, function()
            printRunSummary(run, head)
        end)
    else
        local head = ':tada: {FFC870}Сбор завершён за ' .. durationText .. '.{FFFFFF} {D8D8D8}Ничего не собрано.{FFFFFF}' .. enabledSuffix
        notify('info', 'Crypto Collector', cyr('Сбор завершён за ' .. durationText .. '. Ничего не собрано.') .. enabledNotifySuffix, 3000, function()
            printRunSummary(run, head)
        end)
    end
    if config.settings.auto_collect then
        sampAddChatMessage(tag .. cyr('{D8D8D8}Следующий автосбор через ' .. formatWait(autoIntervalSec()) .. '.'), -1)
    end

    -- The stats are saved in the file, so the memory can be cleared.
    collectingHouses = {}
    currentHouseIndex = 0
    cryptoAnalysys = {btc = 0, asc = 0}
    currentHouseCollected = {btc = 0, asc = 0}

    -- Turn MiningTool back on if it was active.
    if isMiningToolActive then
        sampProcessChatInput('/jmnt')
    end
end

--- Stop the collection when it is interrupted. quiet: /crstop already said what stopped, so only the collected summary is printed; noRecord: nothing was collected, keep it out of the history; reason: see tg.failed.
function stopCollection(quiet, noRecord, reason)
	debugLog('stopCollection: дом=' .. currentHouseIndex .. ' isCollecting=' .. tostring(isCollecting) .. ' isEnablingInHouse=' .. tostring(isEnablingInHouse))
	isEnabled = false
	isCollecting = false
	isEnablingInHouse = false
	expectedDialog = nil
	flashminerRetry, spareListUntil, finishDue, clickedHouse = nil, 0, false, nil
	stopTicker()
	-- A reply still queued for main() would click into a dialog of the stopped run.
	jsonTimer.isActive = false
	if not noRecord then
		writeLastRunFile('fail')
	end
	currentHouseIndex = 0

	-- Build the message about what was collected (before the stats are reset).
	local summaryParts = buildSummaryParts()
	local notifyParts = buildNotifyParts()
	if not quiet then tg.failed(reason) end

	-- Show the notification with a callback that writes into the chat.
	if quiet then
		if #summaryParts > 0 then
			sampAddChatMessage(tag .. cyr('Успели собрать: ' .. table.concat(summaryParts, ' | ')), -1)
			printHistoryHint()
		end
	elseif #notifyParts > 0 then
		notify('error', 'Crypto Collector', cyr('Сбор прерван! Собрано: ' .. table.concat(notifyParts, ', ')), 4000, function()
			local summaryMessage = string.format(':warning: {FF5555}Сбор прерван.{FFFFFF} Успели собрать: %s', table.concat(summaryParts, ' | '))
			sampAddChatMessage(tag .. cyr(summaryMessage), -1)
		printHistoryHint()
		end)
	else
		notify('error', 'Crypto Collector', cyr('Сбор прерван'), 3000, function()
			sampAddChatMessage(tag .. cyr(':warning: {FF5555}Сбор прерван.'), -1)
		printHistoryHint()
		end)
	end
	if config.settings.auto_collect then
		sampAddChatMessage(tag .. cyr('{D8D8D8}Повтор через ' .. formatWait(autoRetrySec()) .. '. Отключить: {FFC870}/crstop'), -1)
	end

	-- Reset all the stats.
	currentHouseIndex = 0
	collectingHouses = {}
	cryptoAnalysys = {btc = 0, asc = 0}
	currentHouseCollected = {btc = 0, asc = 0}

	-- Turn MiningTool back on if it was active.
	if isMiningToolActive then
		sampProcessChatInput('/jmnt')
	end
end

-- Step to the next house; returns false when there is none left.
local function advanceHouse(caller)
	currentHouseIndex = currentHouseIndex + 1
	debugLog(caller .. ': переход к дому ' .. currentHouseIndex .. '/' .. #collectingHouses)
	return currentHouseIndex <= #collectingHouses
end

-- Move on to the next house.
local function goToNextHouse(extraDelay)
	local run = runId
	lua_thread.create(function()
		if extraDelay then
			wait(extraDelay)
		end

		-- Stop if the run was interrupted or replaced; otherwise step to the next house, finishing after the last.
		if not isEnabled or runId ~= run then
			return
		end
		if not advanceHouse('goToNextHouse') then
			finishCollection()
			return
		end

		-- Reset the cards slot so the previous house counter does not linger.
		updateTicker('анализ...')
		wait(1000)
		-- /crstop (and maybe a new /crstart) may have come during the pause.
		if not isEnabled or runId ~= run then
			return
		end
		expectedDialog = DIALOG_HOUSE_LIST
		debugLog('goToNextHouse: отправляем /flashminer, ожидаем список домов')
		sampSendChat('/flashminer')
	end)
end

-- Skip a house the server refused: the server usually reopens the house list itself and the next house is picked from it; /flashminer goes only if no list arrives in time.
local function skipHouse(label)
	local house = collectingHouses[currentHouseIndex]
	-- Only a refusal right after a house click brings the house list back; one in the middle of a house (a card action) takes the plain route.
	local afterHouseClick = house and clickedHouse == currentHouseIndex and expectedDialog == DIALOG_CARDS_LIST
	if house and not afterHouseClick and not isCollecting and not isEnablingInHouse then
		debugLog('skipHouse: отказ не к клику по дому и не к карте, пропускаем')
		return
	end
	clickedHouse = nil
	flashminerRetry = nil
	if house then
		house.hasCards = false
	end
	isCollecting = false
	isEnablingInHouse = false
	updateTicker(label)
	if not house or not afterHouseClick then
		goToNextHouse()
		return
	end
	-- The server reopens the list in both cases; after the last house it is hidden and main() finishes the run.
	if not advanceHouse('skipHouse') then
		expectedDialog = nil
		spareListUntil = os.clock() + 2.5
		finishDue = true
		return
	end
	updateTicker('анализ...')
	expectedDialog = DIALOG_HOUSE_LIST
	-- Well past a ping spike: the server reopens the list on the same tick. Sent from main(), a thread born in this hook is a crash risk.
	flashminerRetry = {at = os.clock() + 2.5, step = currentHouseIndex}
end

--- Turn the timer on and say when it fires.
function startAutoCollect()
	setAutoCollect(true)
	local left = auto.nextAt - os.time()
	local when = left > 0 and 'следующий через ' .. formatWait(left) or 'следующий - как только вы будете свободны'
	sampAddChatMessage(tag .. cyr('{FFC870}Автосбор включён:{FFFFFF} каждые ' .. formatWait(autoIntervalSec()) .. ', ' .. when .. '. Отключить: {FFC870}/crstop'), -1)
end

--- /crauto: the timer on or off; a run in progress goes on either way.
function toggleAutoCollect()
	if config.settings.auto_collect then
		setAutoCollect(false)
		sampAddChatMessage(tag .. cyr('{FFC870}Автосбор выключен.{FFFFFF} Включить снова: {FFC870}/crauto'), -1)
	else
		startAutoCollect()
	end
end

--- /crstart: a run now, unless one is going on already.
function startByCommand()
	if isEnabled then
		sampAddChatMessage(tag .. cyr('Сбор уже идёт. Остановить: {FFC870}/crstop'), -1)
		return
	end
	startCryptoCollection()
end

--- /crstop: stop the run in progress and the timer, saying which of them was on.
function stopEverything()
	local wasRunning, wasAuto = isEnabled, config.settings.auto_collect
	if pay.run then
		pay.stop()
		if not wasRunning and not wasAuto then return end
	end
	if wasAuto then
		setAutoCollect(false)
	end
	local back = ' Включить снова: {FFC870}/crauto{FFFFFF}.'
	local message
	if wasRunning and wasAuto then
		message = 'Сбор остановлен. Автосбор тоже выключен.' .. back
	elseif wasRunning then
		message = 'Сбор остановлен.'
	elseif wasAuto then
		message = 'Автосбор выключен.' .. back
	else
		message = '{D8D8D8}Сейчас нечего останавливать.'
	end
	sampAddChatMessage(tag .. cyr(message), -1)
	if wasRunning then
		stopCollection(true)
	end
end

--- /crypto: the window, or the list of commands without mimgui.
function showMain()
	if hasWindow then
		openWindow('history')
	else
		printHelpToChat()
	end
end

function showCollectionStats()
	if hasWindow then
		openWindow('history')
	else
		printLastRunToChat()
	end
end

function startCryptoCollection()
	if pay.view and sampIsDialogActive() then
		pay.say('Сначала закройте список домов.')
		return
	end
	if pay.run then
		pay.say('Идёт пополнение, сбор можно начать после него. Остановить: {FFC870}/crstop')
		return
	end
	if auto.calling() then
		pay.say(auto.calling())
		return
	end
	-- Check MiningTool.
	isMiningToolActive = checkMiningToolActivity()
	debugLog('startCryptoCollection: MiningTool активен=' .. tostring(isMiningToolActive))

	isEnabled = true
	runStartedAt = os.time()
	lastProgressAt = runStartedAt
	runId = runId + 1
	-- A countdown is moot once a run starts; the retry is a floor in case this run ends without reaching the history.
	auto.countdownAt = nil
	auto.nextAt = os.time() + autoRetrySec()
	stopDue = nil
	-- Initialize the variables.
	collectingHouses = {}
	currentHouseIndex = 0
	currentHouseCollected = {btc = 0, asc = 0}
	isCollecting = false
	isEnablingInHouse = false
	enabledCardsCount = 0
	houseProfitableCards = 0
	houseCollectedCards = 0
	cryptoAnalysys = {btc = 0, asc = 0}
	expectedDialog = DIALOG_HOUSE_LIST
	flashminerRetry, spareListUntil, finishDue, clickedHouse = nil, 0, false, nil

	-- Turn MiningTool off if it is active.
	if isMiningToolActive then
		sampProcessChatInput('/jmnt')
	end

	updateTicker('поиск...')
	sampSendChat('/flashminer')
end

function sampev.onServerMessage(color,rawText)
	debugCtx = 'msg'
	pay.count(rawText)
	if pay.run or os.clock() < math.max(pay.late, pay.hush) then
		local text = cyr:decode(rawText)
		debugLog('пополнение: чат ' .. tostring(color) .. ' ' .. text)
		pay.onMessage(text)
		-- Comes with every list, once per payment.
		if (pay.run or os.clock() < pay.hush) and text:find(pay.marks.prompt, 1, true) then return false end
	end
	if not isEnabled then
		return
	end

    local text = cyr:decode(rawText)

	-- Hide the informational message about choosing a house.
	if text:find('Выберите дом с майнинг фермой') then
		return false
	end

	if text:find('У вас нет флешки майнера.') then
		notify('error', 'Crypto Collector', cyr('Нужна флешка майнера в инвентаре!'), 3000)
		isEnabled, stopDue = false, 'Нет флешки майнера'
		return false
	end

	-- Handle the profit withdrawal (same as MiningToolFixed).
	if text:find("^Вы вывели {ffffff}%d+ [BTCASC]+{ffff00}") then
		if text:find("BTC") then
			local amount = tonumber(text:match("Вы вывели {ffffff}(%d+)"))
			if amount then
				cryptoAnalysys.btc = cryptoAnalysys.btc + amount
				currentHouseCollected.btc = currentHouseCollected.btc + amount
				debugLog(string.format('вывод: +%d BTC (дом %d, всего %d)', amount, currentHouseIndex, cryptoAnalysys.btc))
			end
		elseif text:find("ASC") then
			local amount = tonumber(text:match("Вы вывели {ffffff}(%d+)"))
			if amount then
				cryptoAnalysys.asc = cryptoAnalysys.asc + amount
				currentHouseCollected.asc = currentHouseCollected.asc + amount
				debugLog(string.format('вывод: +%d ASC (дом %d, всего %d)', amount, currentHouseIndex, cryptoAnalysys.asc))
			end
		end

		return false
	end

	if text:find('добавлен предмет') then
		if text:find(':item1811:', 1, true) or text:find(':item5996:', 1, true) then
			return false
		end
	end

	-- If the house has no basement or is rented out, skip it.
	if text:find('В этом доме нет подвала с вентиляцией') or text:find('он еще не достроен') or text:find('Пока дом находится в аренде') then
		debugLog('дом ' .. currentHouseIndex .. ': нет подвала / не достроен / в аренде - пропуск')
		skipHouse('пропуск')
		return false
	end

	-- Failed to start a card (no coolant left).
	if isEnablingInHouse and text:find('%[Ошибка%]') and text:find('Чтобы запустить видеокарту в работу') then
		return false
	end

	-- If the player is a tenant and cannot act, skip this house.
	if text:find('%[Ошибка%]') and text:find('Жильцы дома не могут совершать такие действия') then
		debugLog('дом ' .. currentHouseIndex .. ': нет доступа (жилец) - пропуск')
		skipHouse('нет доступа')
		return false
	end
end

function sampev.onShowDialog(id, style, rawTitle, button1, button2, rawText)
	debugCtx = 'dlg:' .. tostring(id)
	-- A house list we did not ask for (reopened after the last refused house, or late after the /flashminer retry): hide it, even once the run is over.
	if os.clock() < spareListUntil and expectedDialog ~= DIALOG_HOUSE_LIST and dialogKind(cyr:decode(rawTitle)) == DIALOG_HOUSE_LIST then
		spareListUntil = 0
		debugLog('лишний список домов, скрываем')
		return false
	end
	if rate.onDialog(id, rawText) == false then return false end
	if not isEnabled then
		-- No collection: the dialog may belong to a top-up, or be the bank list our row goes into.
		pay.view = nil
		local title, text = cyr:decode(rawTitle), cyr:decode(rawText)
		if pay.run then
			debugLog('пополнение: dlg=' .. tostring(id) .. ' "' .. title .. '" стиль=' .. tostring(style) .. ' этап=' .. pay.run.stage .. '\n' .. text)
			if pay.onDialog(id, style, title, text) == false then return false end
		end
		if pay.run then return end
		if pay.closeLate(id, style, title, text) then return false end
		return pay.decorate(id, style, title, button1, button2, text)
	end

	local title = cyr:decode(rawTitle)
	local kind = dialogKind(title)
	debugLog('onShowDialog: id=' .. id .. ' "' .. title .. '" | вид=' .. tostring(kind) .. ' | ожидается=' .. tostring(expectedDialog))

	-- Interruption guard: check that the dialog that opened is the one we expected.
	if expectedDialog and kind ~= expectedDialog then
		debugLog('!!! СТОП: ожидался ' .. expectedDialog .. ', пришёл ' .. tostring(kind) .. ' (id=' .. id .. ') "' .. title .. '"')
		stopCollection()
		return  -- Let the dialog through.
	end
	lastProgressAt = os.time()

	local text = cyr:decode(rawText)

	-- Helper taken from MiningToolFixed.
	local function findLineAndRespond(pattern, checkFunc, listboxId)
		for line in text:gmatch('[^\r\n]+') do
			if line:find(pattern) and checkFunc(line) then
				sampSendDialogResponsed(id, 1, listboxId)
				return true
			end
			listboxId = listboxId + 1
		end
		return false
	end

	if kind == DIALOG_HOUSE_LIST then
		if #collectingHouses == 0 then
			-- First time round: build the house list.
			local ignoredHouses = parseIgnoredHouses()
			local listboxIndex = 0  -- Item index in the listbox (houses only).
			for n in text:gmatch('[^\r\n]+') do
				-- Look for house rows: [1] Дом №821 San Fierro 0 0 циклов (:CASH:18.138.307 / :CASH:60.000.000).
				local houseNumber = n:match('%[%d+%] (Дом №%d+)')
				if houseNumber then
					-- Ignored houses still occupy a listbox slot - skip adding them, but keep counting so later indices stay aligned.
					if ignoredHouses[houseNumber:match('%d+')] then
						listboxIndex = listboxIndex + 1
					else
						-- Extract the account balance (format :CASH:X.XXX.XXX, or :CASHV: for Vice City).
						local balance = 0
						local balanceRaw = ''
						-- Extract everything between the brackets: (:CASH:18.138.307 / :CASH:60.000.000).
						local fullBalance = n:match('%((.-)%)')
						local balanceStr = nil
						if fullBalance then
							-- Take the part before the slash.
							balanceStr = fullBalance:match('(.-)%s*/')
						end
						if balanceStr then
							-- :CASH:5.000.550 or :CASHV:5.000.550 - the dots are thousand separators.
							balanceRaw = balanceStr:match(':CASHV?:[%d%.]+') or ''
							local cashStr = balanceStr:match(':CASHV?:([%d%.]+)')
							if cashStr then
								balance = tonumber((cashStr:gsub('%.', ''))) or 0
							end
						end

						table.insert(collectingHouses, {
							name = houseNumber,
							index = listboxIndex,
							hasCards = false,
							collected = {btc = 0, asc = 0},
							balance = balance,
							balanceRaw = balanceRaw,
							cards = {
								working = 0,
								paused = 0,
								urgent = 0,
								soon = 0
							}
						})
						listboxIndex = listboxIndex + 1
					end
				end
			end

			if #collectingHouses > 0 then
				debugLog('HOUSE_LIST: найдено домов ' .. #collectingHouses .. ', кликаем на ' .. collectingHouses[1].name)
				-- Notification that the collection has started.
				notify('info', 'Crypto Collector', cyr('Найдено домов: ') .. #collectingHouses .. cyr('. Начинаю собирать криптовалюту...'), 3000)
				currentHouseIndex = 1
				-- Click the first house.
				expectedDialog = DIALOG_CARDS_LIST
				updateTicker('анализ...')
				clickedHouse = 1
				sampSendDialogResponsed(id, 1, collectingHouses[1].index)
				return false
			else
				-- Error notification.
				notify('error', 'Crypto Collector', cyr('Дома не найдены!'), 3000)
				isEnabled, stopDue = false, 'Дома для сбора не найдены'
				-- An empty list left on screen would hold every later auto attempt as "dialog open".
				return false
			end
		elseif collectingHouses[currentHouseIndex] then
			-- Back at the house list - click the next house.
			local house = collectingHouses[currentHouseIndex]
			debugLog('HOUSE_LIST: кликаем на дом ' .. currentHouseIndex .. ' (' .. house.name .. ')')
			expectedDialog = DIALOG_CARDS_LIST
			clickedHouse = currentHouseIndex
			sampSendDialogResponsed(id, 1, house.index)
			return false
		end
	elseif kind == DIALOG_CARDS_LIST then
		clickedHouse = nil
		local house = collectingHouses[currentHouseIndex]
		if not house then
			-- Index out of sync with the house list: stop instead of erroring inside the handler.
			debugLog('!!! CARDS_LIST: нет дома с индексом ' .. currentHouseIndex .. ', прерываю сбор')
			stopCollection()
			return false
		end
		-- First pass - analyze the cards.
		if not isCollecting and not isEnablingInHouse then
			local totalProfit = {btc = 0, asc = 0}
			local totalCards = 0
			local workingCards = 0
			local pausedCards = 0
			local urgentService = 0
			local soonService = 0
			local pausedWithCoolant = 0
			local profitableCards = 0
			local cardList = {}  -- Per-card snapshot for last-run.json, taken before anything is withdrawn or started.
			local rack = nil  -- Shelf numbers restart in every rack, so the "Стойка №N" header above them is part of the card id.

			for n in text:gmatch('[^\r\n]+') do
				local rackNum = n:match('Стойка №(%d+)')
				if rackNum then
					rack = tonumber(rackNum)
				end
				if n:find("^Полка") then
					totalCards = totalCards + 1

					-- Row format: Полка №1 | {BEF781}Работает	0.338811 BTC | 0.155288 ASC	1 уровень	99.91%
					-- The coins in the row give the card type: both = asic, otherwise a single-coin card.
					local hasBtc = n:find('[%d%.]+%s+BTC') ~= nil
					local hasAsc = n:find('[%d%.]+%s+ASC') ~= nil
					table.insert(cardList, {
						rack = rack,
						shelf = tonumber(n:match('^Полка №(%d+)') or ''),
						type = (hasBtc and hasAsc) and 'asic' or (hasBtc and 'btc_card') or (hasAsc and 'asc_card') or nil,
						level = tonumber(n:match('(%d+) уровень') or ''),
						coolant = tonumber(n:match('([%d%.]+)%%') or ''),
						working = n:find('Работает') ~= nil
					})

					-- The same criterion the collection loop uses to pick a card.
					local firstInt = tonumber(n:match('(%d+)%.%d+'))
					if firstInt and firstInt >= 1 then
						profitableCards = profitableCards + 1
					end

					-- Count the card statuses.
					if n:find("Работает") then
						workingCards = workingCards + 1
					elseif n:find("На паузе") then
						pausedCards = pausedCards + 1
						-- Check whether there is coolant left to start the card.
						local coolant = tonumber(n:match("(%d+%.%d+)%%?%s*$"))
						if coolant and coolant > 0 then
							pausedWithCoolant = pausedWithCoolant + 1
						end
					end

					-- Count the BTC and ASC profit.
					-- tonumber can still fail on a [%d%.]+ capture like "1.2.3" or "." - guard it.
					local profitBTC = tonumber(n:match('([%d%.]+)%s+BTC') or '')
					if profitBTC then
						totalProfit.btc = totalProfit.btc + math.floor(profitBTC)
					end
					local profitASC = tonumber(n:match('([%d%.]+)%s+ASC') or '')
					if profitASC then
						totalProfit.asc = totalProfit.asc + math.floor(profitASC)
					end

					-- Check the cooling level.
					local coolingLevel = tonumber(n:match('([%d%.]+)%%') or '')
					if coolingLevel then
						if coolingLevel < COOLING_URGENT then
							urgentService = urgentService + 1
						elseif coolingLevel < COOLING_SOON then
							soonService = soonService + 1
						end
					end
				end
			end

			-- Save the per-house stats.
			house.hasCards = totalCards > 0
			house.cards.working = workingCards
			house.cards.paused = pausedCards
			house.cards.urgent = urgentService
			house.cards.soon = soonService
			house.cardList = cardList
			house.collected = {btc = 0, asc = 0}  -- Nothing collected yet.
			currentHouseCollected = house.collected
			house.needsEnabling = pausedWithCoolant > 0
			debugLog('CARDS_LIST: ' .. house.name .. ' | карт=' .. totalCards .. ' работает=' .. workingCards .. ' пауза=' .. pausedCards .. ' BTC=' .. totalProfit.btc .. ' ASC=' .. totalProfit.asc .. ' needsEnabling=' .. tostring(house.needsEnabling))

			if totalProfit.btc > 0 or totalProfit.asc > 0 then
				-- Switch to collection mode.
				isCollecting = true
				houseProfitableCards = profitableCards
				houseCollectedCards = 0
				updateTicker(string.format('Карты 0/%d', houseProfitableCards))
				-- Keep going in collection mode (do not leave the handler).
			elseif house.needsEnabling then
				-- No profit, but there are cards to start.
				updateTicker('включаю')
				isEnablingInHouse = true
				-- Keep going in enabling mode.
			else
				-- Neither profit nor cards to start.
				updateTicker('пусто')
				goToNextHouse(1000)
				return false
			end
		end

		-- Collection mode - look for a card with profit >= 1 (BTC or ASC).
		if isCollecting then
			-- Look for a card with profit >= 1 (same as MiningToolFixed).
			expectedDialog = DIALOG_CARD_ACTION
			local foundCard = text:find('%d+%.%d+') and findLineAndRespond('%d+%.%d+', function(line)
				return tonumber(line:match('(%d+)%.%d+')) >= 1
			end, -1)
			debugLog('CARDS_LIST: isCollecting, foundCard=' .. tostring(foundCard ~= false))

			if not foundCard then
				-- No cards >= 1 found, or the list is empty.
				isCollecting = false
				-- No need to record what was collected separately: house.collected and currentHouseCollected are the same table.

				-- Move on to starting the cards if needed.
				if house.needsEnabling then
					updateTicker('включаю')
					isEnablingInHouse = true
					-- Carry on within this same call.
				else
					goToNextHouse()
					return false
				end
			end
			if isCollecting then
				return false
			end
		end

		-- Card-enabling phase in the current house.
		if isEnablingInHouse then
			expectedDialog = DIALOG_CARD_ACTION
			local found = findLineAndRespond("На паузе", function(line)
				local coolant = tonumber(line:match("(%d+%.%d+)%%?%s*$"))
				return coolant and coolant > 0
			end, -1)

			if not found then
				isEnablingInHouse = false
				goToNextHouse()
			end
			return false
		end
	elseif kind == DIALOG_CARD_ACTION then
		if isCollecting then
			expectedDialog = DIALOG_WITHDRAW
			-- Look for a row with a number >= 1 (same as MiningToolFixed).
			if not findLineAndRespond('%d+%.%d+', function(line)
				return tonumber(line:match('(%d+)%.%d+')) >= 1
			end, 0) then
				-- Nothing found - close the dialog.
				debugLog('CARD_ACTION: нет действия для вывода, закрываем')
				expectedDialog = DIALOG_CARDS_LIST
				sampSendDialogResponsed(id, 0, 0)
			else
				debugLog('CARD_ACTION: нашли вывод, ждём WITHDRAW')
			end
			return false
		elseif isEnablingInHouse then
			-- Work out which dialog this is: a start prompt or an already running card.
			if text:find("Запустить видеокарту") then
				-- Click "Запустить".
				debugLog('CARD_ACTION: запускаем карту #' .. (enabledCardsCount + 1))
				expectedDialog = DIALOG_CARD_ACTION
				findLineAndRespond("Запустить видеокарту", function() return true end, 0)
				enabledCardsCount = enabledCardsCount + 1
				-- Refresh the ticker so the row stays alive during a long enabling pass.
				updateTicker('включаю')
				-- Update the house stats.
				local house = collectingHouses[currentHouseIndex]
				if house then
					house.cards.paused = house.cards.paused - 1
					house.cards.working = house.cards.working + 1
				end
			elseif text:find("Остановить видеокарту") then
				-- The card is already running and the dialog refreshed: close it and go back to the list.
				debugLog('CARD_ACTION: карта уже запущена, закрываем')
				expectedDialog = DIALOG_CARDS_LIST
				sampSendDialogResponsed(id, 0, 0)
			else
				-- No start buttons, close it.
				debugLog('CARD_ACTION: нет кнопок включения, закрываем')
				expectedDialog = DIALOG_CARDS_LIST
				sampSendDialogResponsed(id, 0, 0)
			end
			return false
		end
	elseif kind == DIALOG_WITHDRAW then
		-- After the withdrawal we go back to the card action dialog.
		debugLog('WITHDRAW: подтверждаем вывод, возвращаемся к CARD_ACTION')
		expectedDialog = DIALOG_CARD_ACTION
		houseCollectedCards = houseCollectedCards + 1
		updateTicker(string.format('Карты %d/%d', houseCollectedCards, houseProfitableCards))
		sampSendDialogResponsed(id, 1, 0)
		return false
	end
end

--- Clicks in the house list with our row: ours starts the top-up, the rest keep the index the server knows.
function sampev.onSendDialogResponse(id, button, item, input)
	local view = pay.view
	if not view or view.id ~= id then return end
	pay.view = nil
	if button ~= 1 then return end
	if item == 0 then
		pay.begin(id, view.houses)
		return false
	end
	return {id, button, item - 1, input}
end

--- Keeps track of the phone by the page's own reports.
function onSendPacket(id, bs)
	if id ~= 220 or not bs then return end
	raknetBitStreamResetReadPointer(bs)
	local ok, err = pcall(function()
		raknetBitStreamIgnoreBits(bs, 8)
		if raknetBitStreamReadInt8(bs) ~= 18 then return end
		local event = raknetBitStreamReadString(bs, raknetBitStreamReadInt16(bs))
		if event:find(pay.PHONE_VIEW, 1, true) == 1 then
			pay.phone, pay.reported = event:sub(#pay.PHONE_VIEW + 1) == 'Phone', true
		end
	end)
	raknetBitStreamResetReadPointer(bs)
	if not ok then print('onSendPacket: ' .. tostring(err)) end
end

--- A list with our row outlives the script with shifted rows, and a kept one stays unanswered: both are closed on the server.
function onScriptTerminate(scr)
	if scr ~= thisScript() then return end
	local id = pay.view and pay.view.id or pay.reply and pay.reply.id or pay.run and pay.run.listId
	if rate.reply then sampSendDialogResponse(rate.reply.id, 0, 0, '') end
	if rate.phone and rate.phone.opened and not rate.phone.sent and pay.phone and not pay.run then sampSendChat('/phone') end
	if id then sampSendDialogResponse(id, 0, 0, '') end
	daily.flush()
end
