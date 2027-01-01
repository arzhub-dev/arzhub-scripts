script_name('Hired Plus')
script_author('ArzHub')
script_version('1.0.1')
script_url('https://arzhub.top/hub/hired-plus')

local moonloader = require('moonloader') -- download_status for the update check.
local sampev = require('samp.events')
local inicfg = require('inicfg')
local encoding = require('encoding')
encoding.default = 'CP1251'
local u8 = encoding.UTF8
local function cp(s) return u8:decode(s) end

local tag = '{FFA31A}[ArzHub] Hired Plus{FFFFFF}: '

local function notify(text)
    sampAddChatMessage(tag .. cp(text), -1)
end

local function readFile(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local content = f:read('*a')
    f:close()
    return content
end

-- ============================================================================
-- CONFIG: whether water is topped up
-- ============================================================================

local configPath = 'ArzHub/hired-plus/config.ini'
local config = inicfg.load({ settings = { water = true } }, configPath)

local function saveConfig()
    -- One level at a time: config\ArzHub may not exist yet either.
    local dir = getWorkingDirectory() .. '\\config'
    for part in configPath:match('(.+)/'):gmatch('[^/]+') do
        dir = dir .. '\\' .. part
        if not doesDirectoryExist(dir) then createDirectory(dir) end
    end
    inicfg.save(config, configPath)
end

-- ============================================================================
-- DIALOGS: recognised by title and style, ids change with server updates
-- ============================================================================

local KINDS = {
    { kind = 'menu', style = 4, title = cp('Меню фермера') },
    { kind = 'storage', style = 5, title = cp('Склад фермера') },
    { kind = 'take', style = 1, title = cp('Забрать') },
    { kind = 'deposit', style = 1, title = cp('Положить на склад фермера') },
}

local function plain(s)
    return (s:gsub('{%x%x%x%x%x%x}', ''))
end

local function dialogKind(style, title)
    title = plain(title):match('^%s*(.-)%s*$')
    for _, k in ipairs(KINDS) do
        if k.style == style and k.title == title then return k.kind end
    end
end

-- "1296", "1.296" -> 1296.
local function toCount(s)
    return s and tonumber((s:gsub('%D', '')))
end

-- The launcher drops empty lines before numbering the rows, so they never count.
local function nonEmptyLines(text)
    local lines = {}
    for line in text:gmatch('[^\r\n]+') do lines[#lines + 1] = line end
    return lines
end

-- "352 / 400" -> 352, 48; nil when the text has no such pair.
local function usedAndRoom(s)
    local used, cap = s:match('(%d[%d%.]*)%s*/%s*(%d[%d%.]*)')
    if used then return toCount(used), toCount(cap) - toCount(used) end
end

-- Row of the storage in the farmer menu and the free room left there.
local function parseMenu(text)
    for i, line in ipairs(nonEmptyLines(text)) do
        line = plain(line)
        if line:find(cp('Склад'), 1, true) then
            local _, room = usedAndRoom(line)
            return i - 1, room
        end
    end
end

-- { header, rows = { raw lines }, items = { { name, amount, index } }, deposit = index, total, water }.
local function parseStorage(text)
    local rows = nonEmptyLines(text)
    local list = { header = table.remove(rows, 1) or '', rows = rows, items = {}, total = 0, water = 0 }
    local waterName
    for i, raw in ipairs(rows) do
        local line = plain(raw)
        if line:match('^%s*%[%+%]') then
            list.deposit = i - 1
            waterName = line:match("'(.-)'")
        end
    end
    for i, raw in ipairs(rows) do
        local name, amount = plain(raw):match('^%s*%[%d+%]%s*(.-)%s*\t%s*(%d[%d%.]*)')
        amount = toCount(amount)
        if amount and (name == waterName or name:find(cp('Вода'), 1, true) == 1) then
            list.water = amount
        elseif amount and amount > 0 then
            list.items[#list.items + 1] = { name = name, amount = amount, index = i - 1 }
            list.total = list.total + amount
        end
    end
    return list
end

local function field(text, label)
    return plain(text):match(cp(label) .. ':%s*([^\r\n]*)') or ''
end

-- ============================================================================
-- COLLECTING: hooks move the run forward, the main loop sends answers and presses ALT
-- ============================================================================

local REPLY_DELAY = 0.1       -- seconds between a dialog and the answer.
local ANSWER_TIMEOUT = 0.7    -- no dialog after an answer: send it again.
local MAX_SENDS = 5           -- first send plus four repeats.
local CONFIRM_TIMEOUT = 2     -- seconds to wait for the server's chat line.
local MAX_TAKES = 3           -- tries per resource when the server refuses.
local MENU_TIMEOUT = 6        -- seconds of pressing ALT before giving up.
local RUN_TIMEOUT = 60        -- safety net for the whole run.
local ALT_HOLD, ALT_GAP = 0.08, 0.2
local AFTER_TAKE = 0.25       -- pause before ALT, the server ignores it right after a take.
local QUIET = 1               -- seconds after a run when a late farmer dialog is closed, not shown.
local VK_MENU = 18

-- Item ids of the usual crops, to tell their chat line from another item's.
local ITEM_IDS = {
    [cp('Лён')] = 595,
    [cp('Хлопок')] = 594,
    [cp('Укроп')] = 510,
    [cp('Кусок редкой ткани')] = 1692,
}

local run = nil       -- the current run, nil when idle.
local reply = nil     -- the answer waiting for the main loop: { at, id, button, item, input }.
local shown = nil     -- the farmer window on screen: { id, map, list or storageRow }.
local freeRoom = nil  -- free room in the storage from the last farmer menu.
local quietUntil = 0
local needSave = false
local altHeld, altAt = false, 0

local function setAlt(down)
    if altHeld == down then return end
    altHeld = down
    setVirtualKeyDown(VK_MENU, down)
end

local function queueReply(id, button, item, input)
    reply = { at = os.clock() + REPLY_DELAY, id = id, button = button, item = item, input = input or '' }
end

local function enter(stage, timeout)
    run.stage = stage
    run.deadline = os.clock() + timeout
    setAlt(false)
end

-- A picked row is kept to be repeated if the server drops it. Typed amounts are not: after a lost one
-- the storage list shows what really happened.
local function answer(stage, id, item, button)
    run.sent = { id = id, item = item, button = button or 1 }
    run.sends = 1
    enter(stage, REPLY_DELAY + ANSWER_TIMEOUT)
end

local function openMenu(delay)
    enter('menu', delay + MENU_TIMEOUT)
    altAt = os.clock() + delay
end

local function collectedText()
    local parts = {}
    for _, t in ipairs(run.taken) do
        parts[#parts + 1] = u8(t.name) .. ' {FFC870}' .. t.amount .. '{FFFFFF}'
            .. (t.left and ' (осталось ' .. t.left .. ')' or '')
    end
    return #parts > 0 and 'Собрано: ' .. table.concat(parts, ', ') .. '.' or nil
end

local function endRun(text)
    setAlt(false)
    run = nil
    quietUntil = os.clock() + QUIET
    notify(text)
end

local function finish(waterText)
    endRun((collectedText() or 'Собирать нечего.') .. (waterText and ' ' .. waterText or ''))
end

local function notPoured(reason)
    finish('Вода не залита: ' .. reason .. '.')
end

local function stop(reason)
    local collected = collectedText()
    reply = nil
    endRun('{FF5555}' .. reason .. ', сбор остановлен.{FFFFFF}' .. (collected and ' ' .. collected or ''))
end

local function failTake()
    stop('Не получилось забрать ' .. u8(run.item.name))
end

local function isTaken(name)
    for _, t in ipairs(run.taken) do
        if t.name == name then return true end
    end
    return false
end

local function nextItem(list)
    for _, item in ipairs(list.items) do
        if not isTaken(item.name) then return item end
    end
end

local function addTaken(amount, left)
    run.taken[#run.taken + 1] = { name = run.item.name, amount = amount, left = left }
    run.item = nil
end

local function itemTaken()
    addTaken(run.item.amount)
    if nextItem(run.list) or run.water then
        openMenu(AFTER_TAKE)
    else
        finish()
    end
end

-- Picks the next row of a storage list. Returns its index, nil when the run is over.
local function pickNext(id, list)
    run.list = list
    local item = nextItem(list)
    if item then
        if not run.item or run.item.name ~= item.name then run.tries = 0 end
        run.tries = run.tries + 1
        run.item = item
        answer('take', id, item.index)
        return item.index
    end
    if not run.water then
        finish()
    elseif not list.deposit then
        notPoured('фермер её сейчас не принимает')
    else
        answer('deposit', id, list.deposit)
        return list.deposit
    end
end

-- A list that arrives while a take is unconfirmed shows whether the take went through.
local function resolveByList(list)
    local now = 0
    for _, item in ipairs(list.items) do
        if item.name == run.item.name then now = item.amount end
    end
    if now < run.item.amount then
        addTaken(run.item.amount - now, now > 0 and now or nil)
    elseif run.tries >= MAX_TAKES then
        failTake()
    end
end

-- A farmer window that comes back after the pour shows whether the water was taken.
local function resolvePour(water)
    if water > run.waterBefore then
        finish('Воды залито: {FFC870}' .. water - run.waterBefore .. '{FFFFFF}.')
    else
        notPoured('сервер её не принял')
    end
end

local function onRunStorage(id, text)
    local list = parseStorage(text)
    if run.poured then return resolvePour(list.water) end
    if run.item then resolveByList(list) end
    local index = run and pickNext(id, list)
    if index then queueReply(id, 1, index) end
end

local function onRunTake(id, text)
    local amount = toCount(field(text, 'Количество'):match('%d[%d%.]*'))
    -- Another resource behind the row means the list has moved: never take the wrong one.
    if not run.item or not amount or field(text, 'Наименование'):match('^(.-)%s*$') ~= run.item.name then
        if run.item then failTake() else stop('Список склада изменился') end
        return
    end
    -- The same window again: the amount was refused.
    if run.stage == 'confirm' then
        run.tries = run.tries + 1
        if run.tries > MAX_TAKES then return failTake() end
    end
    run.item.amount = amount
    queueReply(id, 1, 0, tostring(amount))
    enter('confirm', REPLY_DELAY + CONFIRM_TIMEOUT)
end

local function onRunDeposit(id, text)
    local have = toCount(field(text, 'Имеется у Вас'):match('%d[%d%.]*'))
    local water, room = usedAndRoom(field(text, 'Имеется у фермера'))
    if water and run.poured then
        -- A repeated pick opens the window twice, and the second one is not a refusal.
        if water > run.waterBefore or run.sends == 1 then return resolvePour(water) end
        run.sends = 1
    end
    local reason
    if not room or not have then
        reason = 'не удалось прочитать окно фермера'
    elseif room <= 0 or freeRoom and freeRoom <= 0 then
        reason = 'склад полон'
    elseif have <= 0 then
        reason = 'у вас её нет'
    end
    if reason then
        notPoured(reason)
        return
    end
    run.waterBefore = water
    run.poured = math.min(have, room, freeRoom or room)
    queueReply(id, 1, 0, tostring(run.poured))
    enter('confirm', REPLY_DELAY + CONFIRM_TIMEOUT)
end

-- Starts a run from the menu or the storage on screen. Returns the row to answer with.
local function startRun(id, view)
    run = { taken = {}, water = config.settings.water, endsAt = os.clock() + RUN_TIMEOUT }
    if view.list then return pickNext(id, view.list) end
    answer('storage', id, view.storageRow)
    return view.storageRow
end

local function collectRow(hasItems, water, right)
    local label = hasItems and (water and 'Собрать всё и залить воду' or 'Собрать всё') or 'Залить воду'
    return '{C0C0C0}[{FFA31A}' .. cp('»') .. '{C0C0C0}] {FFC870}' .. cp(label) .. '\t' .. right
end

-- Rows with their targets: a server row index, 'collect' or 'switch'.
local function newView()
    local view = { out = {}, map = {} }
    function view.add(row, target)
        view.out[#view.out + 1] = row
        view.map[#view.map + 1] = target
    end
    return view
end

local function decorateMenu(text)
    local view = newView()
    view.add(collectRow(true, config.settings.water, ' '), 'collect')
    for i, row in ipairs(nonEmptyLines(text)) do view.add(row, i - 1) end
    view.add('{C0C0C0}[~] {FFFFFF}' .. cp('Автозалив воды') .. '\t{FFFFFF}[ '
        .. (config.settings.water and '{90EE90}' .. cp('Вкл') or '{FF6347}' .. cp('Выкл')) .. ' {FFFFFF}]', 'switch')
    return table.concat(view.out, '\n'), view.map
end

local function decorateStorage(list)
    local view = newView()
    local water = config.settings.water and list.deposit ~= nil
    if #list.items > 0 or water then
        view.add(collectRow(#list.items > 0, water, list.total > 0 and '{FFFACD}' .. list.total .. cp(' ед.') or ' '), 'collect')
    end
    for i, row in ipairs(list.rows) do view.add(row, i - 1) end
    return list.header .. '\n' .. table.concat(view.out, '\n'), view.map
end

function sampev.onShowDialog(id, style, title, button1, button2, text)
    local kind = dialogKind(style, title)
    -- A dialog of another script may stay hidden while our window is on screen: its row map has to survive,
    -- without it a click on the storage would reach the server as the row that removes the farmer.
    if kind or shown and shown.id == id then shown = nil end
    local storageRow
    if kind == 'menu' then storageRow, freeRoom = parseMenu(text) end
    if run and run.switching then
        if kind == 'storage' then
            run.hidden = id
            answer('back', id, 0, 0)
            queueReply(id, 0, 0)
            return false
        end
        run = nil
    end
    if run then
        if storageRow then
            answer('storage', id, storageRow)
            queueReply(id, 1, storageRow)
        elseif kind == 'storage' then
            onRunStorage(id, text)
        elseif kind == 'take' then
            onRunTake(id, text)
        elseif kind == 'deposit' then
            onRunDeposit(id, text)
        else
            stop('Открылось другое окно')
            return
        end
        -- The run ended inside this hidden dialog: close it.
        if run then run.hidden = id else queueReply(id, 0, 0) end
        return false
    end
    if kind and os.clock() < quietUntil then
        queueReply(id, 0, 0)
        return false
    end
    if storageRow then
        local newText, map = decorateMenu(text)
        shown = { id = id, map = map, storageRow = storageRow }
        return { id, style, title, button1, button2, newText }
    elseif kind == 'storage' then
        local list = parseStorage(text)
        local newText, map = decorateStorage(list)
        shown = { id = id, map = map, list = list }
        return { id, style, title, button1, button2, newText }
    end
end

function sampev.onSendDialogResponse(id, button, item, input)
    if not shown or shown.id ~= id then return end
    local view, target = shown, shown.map[item + 1]
    shown = nil
    if button ~= 1 or not target then return end
    if target == 'switch' then
        config.settings.water = not config.settings.water
        needSave = true
        -- The storage opens hidden and its "back" shows the menu again with the new state.
        run = { switching = true, endsAt = os.clock() + RUN_TIMEOUT }
        answer('storage', id, view.storageRow)
        return { id, 1, view.storageRow, '' }
    elseif target == 'collect' then
        return { id, 1, startRun(id, view), '' }
    end
    return { id, 1, target, input }
end

function sampev.onServerMessage(_, text)
    if not run then return end
    text = plain(text)
    if run.item and run.stage == 'confirm' and text:find(cp('добавлен предмет'), 1, true) then
        -- The item comes as ":item595:" without the amount, the game draws that itself. Another item may
        -- arrive at the same moment, so the id has to match.
        local itemId, known = tonumber(text:match(':item(%d+)')), ITEM_IDS[run.item.name]
        if not itemId and text:find(run.item.name, 1, true) or itemId and itemId == known then
            itemTaken()
        elseif itemId and not known then
            openMenu(AFTER_TAKE) -- an id we cannot check: the storage list tells.
        end
    elseif run.poured and text:find(cp('Вы положили на склад'), 1, true) then
        local amount = toCount(text:match(cp('в кол%-ве') .. '%s*(%d[%d%.]*)')) or run.poured
        finish('Воды залито: {FFC870}' .. amount .. '{FFFFFF}.')
        return false -- the summary already says it.
    end
end

local function tickRun(now)
    if now >= run.endsAt then
        local id = run.hidden
        stop('Сбор занял слишком много времени')
        if id then queueReply(id, 0, 0) end
    elseif run.stage == 'menu' then
        if now >= run.deadline then
            stop('Меню фермера не открылось')
        elseif now >= altAt then
            setAlt(not altHeld)
            altAt = now + (altHeld and ALT_HOLD or ALT_GAP)
        end
    elseif now < run.deadline then
        return
    elseif run.stage == 'confirm' then
        -- No chat line: open the storage again and look at what is left.
        openMenu(0)
    elseif run.sends < MAX_SENDS then
        run.sends = run.sends + 1
        run.deadline = now + ANSWER_TIMEOUT
        sampSendDialogResponse(run.sent.id, run.sent.button, run.sent.item, '')
    else
        local id, stage = run.sent.id, run.stage
        if run.switching then
            run = nil
            notify('Автозалив воды ' .. (config.settings.water and 'включён' or 'выключен') .. '.')
        elseif stage == 'take' then
            failTake()
        elseif stage == 'deposit' then
            notPoured('сервер не ответил')
        else
            stop('Склад фермера не открылся')
        end
        -- The window was hidden from the player, so close it here.
        queueReply(id, 0, 0)
    end
end

-- ============================================================================
-- UPDATES (/hpupdate): only through the ArzHub manager, the script just says where to get them
-- ============================================================================

local UPDATE_MANIFEST_URL = 'https://arzhub.top/hub/manifest.json'
local UPDATE_SCRIPT_ID = 'hired-plus'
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
        notify('Обновления - через менеджер: {FFC870}/hub')
        return
    end
    fetchManifestEntry(
        function(entry)
            if isNewer(entry) then
                notify(newVersionText(entry))
            else
                notify('У вас последняя версия {FFC870}v' .. thisScript().version .. '{FFFFFF}. ' .. VIA_MANAGER)
            end
        end,
        function()
            notify('Не удалось проверить обновления. ' .. VIA_MANAGER)
        end
    )
end

-- Once at load, and only without the manager: silent unless a new version is out.
local function checkForUpdateSilently()
    if managerRunning() then return end
    fetchManifestEntry(
        function(entry)
            if isNewer(entry) and not managerRunning() then notify(newVersionText(entry)) end
        end,
        function() end
    )
end

function onScriptTerminate(scr)
    if scr ~= thisScript() then return end
    setAlt(false)
    -- Our window outlives the script with shifted rows: closed on the server, its clicks do nothing.
    local id = shown and shown.id or run and run.hidden
    if id then sampSendDialogResponse(id, 0, 0, '') end
    shown, run, reply = nil, nil, nil
end

function main()
    while not isSampAvailable() do wait(0) end
    removeIfExists(thisScript().path .. '.manifest.tmp')
    wait(1500)

    notify('Загружен {FFC870}v' .. thisScript().version .. '{FFFFFF}. Сбор урожая - первой строкой в меню фермера.')
    sampRegisterChatCommand('hpupdate', checkForUpdate)
    checkForUpdateSilently()

    while true do
        wait(0)
        local now = os.clock()
        if needSave then
            needSave = false
            saveConfig()
        end
        if reply and now >= reply.at then
            local r = reply
            reply = nil
            sampSendDialogResponse(r.id, r.button, r.item, r.input)
        end
        if run then tickRun(now) end
    end
end
