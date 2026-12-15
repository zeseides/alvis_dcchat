local NS = type(Config.NickSync) == 'table' and Config.NickSync or {}
local TOKEN = GetConvar('dcchat_token', '')
if not NS.Enabled or TOKEN == '' then return end

local API = 'https://discord.com/api/v10'
local NICK_MAX = 32
local guild, owner = '', nil
local nicks, busy = {}, {}

local function discordOf(src)
    local id = GetPlayerIdentifierByType(src, 'discord')
    return id and id:gsub('^discord:', '') or nil
end

local function cut(s, n)
    local ok, off = pcall(utf8.offset, s, n + 1)
    return (ok and off) and s:sub(1, off - 1) or s
end

local function request(method, path, body)
    local p = promise.new()
    PerformHttpRequest(API .. path, function(status, resp)
        local ok, data = pcall(json.decode, resp or '')
        p:resolve({ status = status, data = ok and data or nil })
    end, method, body and json.encode(body) or '', {
        Authorization = 'Bot ' .. TOKEN,
        ['Content-Type'] = 'application/json',
        ['X-Audit-Log-Reason'] = 'alvis_dcchat nick sync',
    })
    return Citizen.Await(p)
end

local function push(id, nick)
    if guild == '' or id == owner or busy[id] then return end
    busy[id] = true
    local r = request('PATCH', ('/guilds/%s/members/%s'):format(guild, id), { nick = nick })
    SetTimeout(3000, function() busy[id] = nil end)
    if r.status >= 300 and r.status ~= 404 then
        print(('[alvis_dcchat] nick sync: Discord rejected %s (HTTP %s), the bot needs Manage Nicknames and a role above this member'):format(id, r.status))
    end
end

local function storedNick(id)
    if nicks[id] == nil then
        nicks[id] = MySQL.scalar.await('SELECT nick FROM alvis_dcchat_link WHERE discord = ?', { id }) or false
    end
    return nicks[id] or nil
end

local function apply(src, first, last)
    local id = discordOf(src)
    if not id or not first or first == '' then return end
    local nick = cut(last and last ~= '' and ('%s %s'):format(first, last) or first, NICK_MAX)
    if storedNick(id) ~= nick then
        nicks[id] = nick
        MySQL.update.await('UPDATE alvis_dcchat_link SET nick = ? WHERE discord = ?', { nick, id })
    end
    push(id, nick)
end

MySQL.ready(function()
    MySQL.query.await('ALTER TABLE alvis_dcchat_link ADD COLUMN IF NOT EXISTS nick VARCHAR(64) NULL')
end)

AddEventHandler('alvis_dcchat:config', function(g)
    guild = tostring(g or '')
    CreateThread(function()
        local r = request('GET', '/guilds/' .. guild)
        owner = r.status == 200 and r.data and tostring(r.data.owner_id) or nil
    end)
end)

AddEventHandler('esx:playerLoaded', function(src, xPlayer)
    if not xPlayer then return end
    CreateThread(function() apply(src, xPlayer.get('firstName'), xPlayer.get('lastName')) end)
end)

AddEventHandler('esx_identity:completedRegistration', function(src, data)
    if type(data) ~= 'table' then return end
    CreateThread(function() apply(src, data.firstname, data.lastname) end)
end)

AddEventHandler('alvis_dcchat:member', function(d)
    local id = d and d.user and tostring(d.user.id)
    if not id or busy[id] or id == owner then return end
    CreateThread(function()
        local want = storedNick(id)
        if want and d.nick ~= want then push(id, want) end
    end)
end)
