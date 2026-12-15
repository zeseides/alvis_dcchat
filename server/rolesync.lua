local RS = type(Config.RoleSync) == 'table' and Config.RoleSync or {}

local TOKEN = GetConvar('dcchat_token', '')
local API = 'https://discord.com/api/v10'
local NICK_MAX = 32
local guild = ''
local busy = {}
local ESX

local function esx()
    if ESX then return ESX end
    if GetResourceState('es_extended') ~= 'started' then return nil end
    local ok, obj = pcall(function() return exports.es_extended:getSharedObject() end)
    ESX = ok and obj or nil
    return ESX
end

local function request(method, path, body)
    for _ = 1, 3 do
        local p = promise.new()
        PerformHttpRequest(API .. path, function(status, resp)
            local ok, data = pcall(json.decode, resp or '')
            p:resolve({ status = status, data = ok and data or nil })
        end, method, body and json.encode(body) or '', {
            Authorization = 'Bot ' .. TOKEN,
            ['Content-Type'] = 'application/json',
            ['X-Audit-Log-Reason'] = 'alvis_dcchat role sync',
        })
        local r = Citizen.Await(p)
        if r.status ~= 429 then return r end
        Wait(math.ceil(((r.data and r.data.retry_after) or 1) * 1000) + 100)
    end
    return { status = 429 }
end

local function discordOf(src)
    local id = GetPlayerIdentifierByType(src, 'discord')
    return id and id:gsub('^discord:', '') or nil
end

local function srcOf(discordId)
    for _, s in ipairs(GetPlayers()) do
        if discordOf(s) == discordId then return tonumber(s) end
    end
end

local function byJob(name, grade)
    grade = tonumber(grade)
    for _, e in ipairs(RS.Jobs or {}) do
        if e.job == name and e.grade ~= nil and tonumber(e.grade) == grade then return e end
    end
    for _, e in ipairs(RS.Jobs or {}) do
        if e.job == name and e.grade == nil then return e end
    end
end

local function byRoles(roles)
    local has = {}
    for _, r in ipairs(roles or {}) do has[tostring(r)] = true end
    for _, e in ipairs(RS.Jobs or {}) do
        if has[tostring(e.role)] then return e end
    end
end

local function nickOn()
    if type(Config.NickSync) == 'table' and Config.NickSync.Enabled then return false end
    return type(RS.NickFormat) == 'string' and RS.NickFormat ~= ''
end

local function shownName(member)
    return member.nick or (member.user and (member.user.global_name or member.user.username)) or ''
end

local function baseName(member)
    local name = shownName(member)
    if not nickOn() then return name end
    for _, e in ipairs(RS.Jobs or {}) do
        if e.prefix and e.prefix ~= '' then
            local pre = RS.NickFormat:format(e.prefix, '')
            if name:sub(1, #pre) == pre then return name:sub(#pre + 1) end
        end
    end
    return name
end

local function cut(s, n)
    local ok, off = pcall(utf8.offset, s, n + 1)
    return (ok and off) and s:sub(1, off - 1) or s
end

local function fetchMember(id)
    if guild == '' then return nil end
    local r = request('GET', ('/guilds/%s/members/%s'):format(guild, id))
    return r.status == 200 and r.data or nil
end

local function pushToDiscord(id, member, entry)
    local mapped, keep, changed = {}, {}, false
    for _, e in ipairs(RS.Jobs or {}) do mapped[tostring(e.role)] = true end
    local want = entry and tostring(entry.role)
    local hasWant = false
    for _, r in ipairs(member.roles or {}) do
        r = tostring(r)
        if r == want then hasWant = true end
        if not mapped[r] or r == want then keep[#keep + 1] = r else changed = true end
    end
    if want and not hasWant then
        keep[#keep + 1] = want
        changed = true
    end

    local body = {}
    if changed then body.roles = keep end
    if nickOn() then
        local base = baseName(member)
        local nick = (entry and entry.prefix and entry.prefix ~= '') and RS.NickFormat:format(entry.prefix, base) or base
        nick = cut(nick, NICK_MAX)
        if nick ~= shownName(member) then body.nick = nick end
    end
    if not body.roles and not body.nick then return end

    busy[id] = true
    local path = ('/guilds/%s/members/%s'):format(guild, id)
    local r = request('PATCH', path, body)
    if r.status == 403 and body.nick and body.roles then
        body.nick = nil
        r = request('PATCH', path, body)
    end
    if r.status >= 300 then
        print(('[alvis_dcchat] role sync: Discord rejected the update for %s (HTTP %s), check the bot has Manage Roles and Manage Nicknames and sits above these roles'):format(id, r.status))
    end
    SetTimeout(3000, function() busy[id] = nil end)
end

local function pullToGame(xPlayer, entry)
    if not entry or not xPlayer.job then return false end
    local wrongGrade = entry.grade ~= nil and tonumber(xPlayer.job.grade) ~= tonumber(entry.grade)
    if xPlayer.job.name ~= entry.job or wrongGrade then
        xPlayer.setJob(entry.job, entry.grade or 0)
        return true
    end
    return false
end

local function syncJoin(src)
    local E = esx()
    local xPlayer = E and E.GetPlayerFromId(src)
    local id = discordOf(src)
    if not xPlayer or not id then return end
    local member = fetchMember(id)
    if not member then return end
    local entry = byRoles(member.roles)
    if RS.OnJoin == 'discord' and pullToGame(xPlayer, entry) then return end
    pushToDiscord(id, member, byJob(xPlayer.job and xPlayer.job.name, xPlayer.job and xPlayer.job.grade))
end

local function sortedJobs(jobs)
    local list = {}
    for _, job in pairs(jobs) do list[#list + 1] = job end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

local function sortedGrades(job)
    local list = {}
    for _, g in pairs(job.grades or {}) do list[#list + 1] = g end
    table.sort(list, function(a, b) return (tonumber(b.grade) or 0) < (tonumber(a.grade) or 0) end)
    return list
end

local function createRoles(withGrades)
    local E = esx()
    if not E then return print('[alvis_dcchat] dcroles needs es_extended') end
    if guild == '' then return print('[alvis_dcchat] dcroles: Discord is not connected yet, check dcchat_token and dcchat_webhook') end
    local r = request('GET', ('/guilds/%s/roles'):format(guild))
    if r.status ~= 200 or type(r.data) ~= 'table' then
        return print(('[alvis_dcchat] dcroles: could not read Discord roles (HTTP %s)'):format(r.status))
    end
    local existing = {}
    for _, role in ipairs(r.data) do existing[role.name] = role.id end

    local made, lines = 0, {}
    local function ensure(name)
        if existing[name] then return existing[name] end
        local c = request('POST', ('/guilds/%s/roles'):format(guild), { name = name, mentionable = false, hoist = false })
        if c.status ~= 200 or not c.data then
            print(('[alvis_dcchat] dcroles: could not create "%s" (HTTP %s), the bot needs Manage Roles'):format(name, c.status))
            return nil
        end
        existing[name] = c.data.id
        made = made + 1
        return c.data.id
    end

    for _, job in ipairs(sortedJobs(E.GetJobs())) do
        if withGrades then
            for _, g in ipairs(sortedGrades(job)) do
                local id = ensure(('%s-%s'):format(job.name, g.name))
                if id then lines[#lines + 1] = ("    { job = '%s', grade = %s, role = '%s', prefix = '%s' },"):format(job.name, g.grade, id, g.label or g.name) end
            end
        else
            local id = ensure(job.name)
            if id then lines[#lines + 1] = ("    { job = '%s', role = '%s', prefix = '%s' },"):format(job.name, id, job.label or job.name) end
        end
    end

    print(('[alvis_dcchat] dcroles: created %d role(s). Paste into Config.RoleSync.Jobs and reorder (top wins):'):format(made))
    print('Jobs = {\n' .. table.concat(lines, '\n') .. '\n},')
end

RegisterCommand('dcroles', function(src, args)
    if src ~= 0 then return end
    if TOKEN == '' then return print('[alvis_dcchat] dcroles: dcchat_token is not set') end
    CreateThread(function() createRoles(args[1] == 'grades') end)
end, true)

AddEventHandler('alvis_dcchat:config', function(g)
    guild = tostring(g or '')
end)

if not RS.Enabled or TOKEN == '' then return end

AddEventHandler('alvis_dcchat:config', function()
    CreateThread(function()
        if not esx() then return print('[alvis_dcchat] role sync needs es_extended, feature disabled') end
        for _, s in ipairs(GetPlayers()) do
            syncJoin(tonumber(s))
            Wait(500)
        end
    end)
end)

AddEventHandler('esx:playerLoaded', function(src)
    CreateThread(function() syncJoin(src) end)
end)

AddEventHandler('esx:setJob', function(src, job)
    local id = discordOf(src)
    if not id or guild == '' then return end
    CreateThread(function()
        local member = fetchMember(id)
        if member then pushToDiscord(id, member, byJob(job and job.name, job and job.grade)) end
    end)
end)

AddEventHandler('alvis_dcchat:member', function(d)
    local id = d and d.user and tostring(d.user.id)
    if not id or busy[id] then return end
    local src = srcOf(id)
    local E = esx()
    local xPlayer = src and E and E.GetPlayerFromId(src)
    if xPlayer then pullToGame(xPlayer, byRoles(d.roles)) end
end)
