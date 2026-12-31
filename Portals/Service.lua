-- Team portal bookings. Separate wire kinds keep ordinary rides and Eats orders intact.
local _, W = ...
local P = W.Module("Portals.Service", { "Net.Base", "Net.Transport", "Eats.Order" })
W.TeamPortals = P

-- This service reuses the existing Liminal Passage item/cooldown and inn checks.
function P.Available()
    return W.Eats ~= nil and type(W.Eats.HasScrollReady) == "function" and type(W.Eats.IsResting) == "function"
end

local cities = {
    A = { { name = "Stormwind", spell = 10059 }, { name = "Ironforge", spell = 11416 }, { name = "Darnassus", spell = 11419 } },
    H = { { name = "Orgrimmar", spell = 11417 }, { name = "Undercity", spell = 11418 }, { name = "Thunder Bluff", spell = 11420 } },
}
local providers, booking = {}, nil
local advertising, advertisedMask, lastBeacon = false, 0, -120
local lastRequest, lastAsk, lastReply = -120, -120, -120
local nextBeaconAttempt, lastAttemptMask = 0, 0
local status = "Choose a city and an available mage."
local BEACON_INTERVAL, PROVIDER_TTL = 60, 150
local REQUEST_TTL, BOOKING_TTL, PORTAL_TTL = 45, 600, 180
local MAX_PROVIDERS = 50

function P.Cities() return cities[W.Faction()] or {} end
function P.IsMage() return P.Available() and W.Eats.IsMage() == true end
function P.Status() return status end
function P.Advertising() return advertising end
function P.Booking() return booking end
local function clock() return W.Now() end
local function changed(message)
    if message then status = message end
    W.Fire("TEAM_PORTALS")
end
local function peerMessage(address, action, id, city)
    return W.SendTo(address, "TQ", "p1", action, id, city or "", W.Faction(), W.RealmClaimTag() or "") == true
end
local function sameWorld(faction, claim)
    if faction ~= W.Faction() or not cities[faction] then return false end
    local _, other = W.Mod("Net.Beacons").claimType(claim)
    return not other
end
local function hasCity(mask, city)
    return math.floor(mask / (2 ^ (city - 1))) % 2 == 1
end
local function countItem(id)
    local fn = C_Item and C_Item.GetItemCount or GetItemCount
    if type(fn) ~= "function" then return 0 end
    local ok, count = pcall(fn, id)
    return ok and W.Num(count) or 0
end
local function knownMask()
    local known = IsPlayerSpell or IsSpellKnown
    if type(known) ~= "function" then return 0 end
    local mask = 0
    for i, city in ipairs(P.Cities()) do
        local ok, yes = pcall(known, city.spell)
        if ok and W.Plain(yes) == true then mask = mask + 2 ^ (i - 1) end
    end
    return mask
end
local function otherJob()
    local ride = W.ride
    if ride and not W.RIDE_ENDED[ride.state] then return true end
    if W.Eats then
        local order = W.Eats.MyOrder and W.Eats.MyOrder()
        if order and (order.state == "waiting" or order.state == "accepted") then return true end
        if W.Eats.Offers and #W.Eats.Offers() > 0 then return true end
    end
    return false
end
local function readyMask()
    if not P.IsMage() or W.InCombat() or W.InGroup() or otherJob() then return 0 end
    if W.Eats.Delivering and W.Eats.Delivering() then return 0 end
    if not W.Eats.HasScrollReady() or countItem(17032) < 1 then return 0 end
    if W.Eats.PauseReason and W.Eats.PauseReason() then return 0 end
    return knownMask()
end
local function beacon(mask)
    nextBeaconAttempt, lastAttemptMask = clock() + 15, mask
    if W.SendChannel("TP", "p1", "list", W.Faction(), mask, W.RealmClaimTag() or "") then
        lastBeacon, advertisedMask = clock(), mask
        return true
    end
    return false
end
local function refreshBeacon(force)
    local mask = advertising and not booking and readyMask() or 0
    if force or mask ~= lastAttemptMask or (clock() >= nextBeaconAttempt and (mask ~= advertisedMask or (mask > 0 and clock() - lastBeacon >= BEACON_INTERVAL))) then
        -- Retry a failed queue attempt on the next scheduled tick, but do not advertise repeatedly.
        beacon(mask)
    end
end
function P.SetAdvertising(on)
    if on and (booking or readyMask() == 0) then return false, "To offer portals, leave your group, stop food deliveries, and have a ready Scroll of Liminal Passage, a Rune of Portals, and a learned portal spell." end
    advertising = on == true
    refreshBeacon(true)
    changed(advertising and "Available for team portal bookings." or "Portal availability is off.")
    return true
end
local function prune()
    for key, provider in pairs(providers) do
        if clock() - provider.at >= PROVIDER_TTL then providers[key] = nil end
    end
end
function P.Providers(city)
    if not P.Cities()[city] then return {} end
    prune()
    local result = {}
    for _, provider in pairs(providers) do
        if hasCity(provider.mask, city) then result[#result + 1] = provider end
    end
    table.sort(result, function(a, b) return a.name < b.name end)
    return result
end
function P.Discover()
    if clock() - lastAsk < BEACON_INTERVAL then return true end
    if not W.SendChannel("TP", "p1", "ask", W.Faction(), 0, W.RealmClaimTag() or "") then
        return false, "Wyft network is unavailable. Try again shortly."
    end
    lastAsk = clock()
    return true
end
local function groupSize()
    return W.Num(GetNumGroupMembers and GetNumGroupMembers()) or 0
end
local function canBook()
    if W.InCombat() then return false, "Finish combat first." end
    if otherJob() then return false, "Finish your current ride or delivery first." end
    if not P.Available() or not W.Eats.IsResting() then return false, "Your team must be at an inn or resting area." end
    if not W.InGroup() or groupSize() < 2 then return false, "Form your team first." end
    if groupSize() >= ((IsInRaid and W.Plain(IsInRaid()) == true) and 40 or 5) then return false, "Make room for the mage in your group first." end
    if not (UnitIsGroupLeader and W.Plain(UnitIsGroupLeader("player")) == true) and not (UnitIsGroupAssistant and W.Plain(UnitIsGroupAssistant("player")) == true) then
        return false, "Ask your group leader or raid assistant to book the mage."
    end
    return true
end
function P.Request(key, city)
    if booking then return false, "You already have a portal booking." end
    if not P.Cities()[city] then return false, "Choose a valid faction city." end
    local ok, reason = canBook()
    if not ok then return false, reason end
    if clock() - lastRequest < 15 then return false, "Wait a few seconds before requesting again." end
    prune()
    local mage = providers[key]
    if not mage or not hasCity(mage.mask, city) then return false, "That mage is no longer listed for this city." end
    local id = W.NewRideId()
    if not peerMessage(mage.addr, "request", id, city) then return false, "Could not send the booking request. Try again." end
    lastRequest = clock()
    booking = { id = id, role = "team", peer = key, name = mage.name, addr = mage.addr, city = city, phase = "waiting", expires = clock() + REQUEST_TTL }
    refreshBeacon(false)
    changed("Waiting for " .. mage.name .. " to accept.")
    return true
end
local function finish(message)
    booking = nil
    refreshBeacon(false)
    changed(message)
    W.Print(message)
end
function P.Accept()
    local b = booking
    if not b or b.role ~= "mage" or b.phase ~= "offered" then return false, "No pending request." end
    if clock() >= b.expires or not hasCity(readyMask(), b.city) then return false, "You are no longer ready to accept this request." end
    if not peerMessage(b.addr, "accept", b.id, b.city) then return false, "Could not send acceptance. Try again." end
    b.phase, b.expires = "accepted", clock() + BOOKING_TTL
    changed("Accepted. Wait for the team's invitation. Use your Liminal Passage scroll to reach the member at the inn.")
    return true
end
function P.Cancel()
    local b = booking
    if not b then return false, "No active booking." end
    local sent = peerMessage(b.addr, "cancel", b.id, b.city)
    finish(sent and "Portal booking cancelled." or "Portal booking cancelled locally. The other player may need to wait for their booking to expire.")
    return true
end
function P.AtInn()
    local b = booking
    if not b or b.role ~= "mage" or b.phase ~= "accepted" or clock() >= b.expires then return false, "No accepted mage booking." end
    if not W.Eats or not W.InGroupWith(b.peer) or not W.Eats.IsResting() then return false, "Join the team and reach their inn first." end
    if W.InCombat() then return false, "Finish combat first." end
    if not peerMessage(b.addr, "arrived", b.id, b.city) then return false, "Could not send arrival. Try again." end
    b.phase = "arrived"
    changed("At the inn. Cast Portal: " .. P.Cities()[b.city].name .. " from your spellbook.")
    return true
end
function P.ConfirmTeam()
    local b = booking
    if not b or b.role ~= "team" or b.phase ~= "portal" or clock() >= b.expires then return false, "Wait for the booked portal to open." end
    if not peerMessage(b.addr, "done", b.id, b.city) then return false, "Could not send completion. Try again." end
    finish("Team portal completed.")
    return true
end
local function heardBeacon(addr, name, key, f, chan, viaComm)
    if not P.Available() or f[1] ~= "p1" or not sameWorld(f[3], f[5]) or viaComm then return end
    if f[2] == "ask" then
        if advertising and not booking and clock() - lastReply >= 15 then
            local mask = readyMask()
            if mask > 0 and W.SendTo(addr, "TP", "p1", "list", W.Faction(), mask, W.RealmClaimTag() or "") then lastReply = clock() end
        end
        return
    end
    local mask = tonumber(f[4])
    if f[2] ~= "list" or not mask or mask < 0 or mask > 7 or mask ~= math.floor(mask) then return end
    if mask == 0 then providers[key] = nil
    else
        prune()
        local n = 0
        for _ in pairs(providers) do n = n + 1 end
        if n >= MAX_PROVIDERS and not providers[key] then return end
        providers[key] = { key = key, name = name, addr = addr, mask = mask, at = clock() }
    end
    changed()
end
local function heardBooking(addr, name, key, f)
    if not P.Available() then return end
    local action, id, city = f[2], f[3], tonumber(f[4])
    if f[1] ~= "p1" or type(id) ~= "string" or not id:match("^%a%a%a%a%a%a$") or not P.Cities()[city or 0] or not sameWorld(f[5], f[6]) then return end
    if action == "request" then
        if booking and booking.id == id and booking.peer == key then return end
        if not advertising or booking then return end
        if not hasCity(readyMask(), city) then return end
        booking = { id = id, role = "mage", peer = key, name = name, addr = addr, city = city, phase = "offered", expires = clock() + REQUEST_TTL }
        refreshBeacon(false)
        changed(name .. " requested a team portal to " .. P.Cities()[city].name .. ".")
        W.Print(status .. " Open /wyft portal to respond.")
        return
    end
    local b = booking
    if not b or b.id ~= id or b.peer ~= key or b.city ~= city or clock() >= b.expires then return end
    if action == "cancel" then finish(name .. " cancelled the portal booking.")
    elseif action == "accept" and b.role == "team" and b.phase == "waiting" then
        b.phase, b.expires = "accepted", clock() + BOOKING_TTL
        changed(name .. " accepted. Invite the mage to your team and stay at the inn for Liminal Passage.")
        W.Print(status)
    elseif action == "arrived" and b.role == "team" and b.phase == "accepted" then
        b.phase = "arrived"
        changed("Your mage is at the inn. Wait for Portal: " .. P.Cities()[city].name .. ".")
    elseif action == "portal" and b.role == "team" and (b.phase == "accepted" or b.phase == "arrived") then
        b.phase, b.expires = "portal", clock() + PORTAL_TTL
        changed("Portal to " .. P.Cities()[city].name .. " is open. Have the entire team use it, then confirm.")
        W.Print(status)
    elseif action == "done" and b.role == "mage" and b.phase == "portal" then finish("The team confirmed their portal is complete.") end
end
function P.SpellSucceeded(unit, _, spell)
    local b = booking
    if unit ~= "player" or not b or b.role ~= "mage" or b.phase ~= "arrived" or clock() >= b.expires or not W.InGroupWith(b.peer) then return end
    if W.Num(spell) ~= P.Cities()[b.city].spell then return end
    b.phase, b.expires = "portal", clock() + PORTAL_TTL
    b.portalSent = peerMessage(b.addr, "portal", b.id, b.city)
    changed("Portal is open. Wait for the team to confirm everyone has travelled.")
end
function P.Tick()
    if booking and clock() >= booking.expires then
        local b = booking
        peerMessage(b.addr, "cancel", b.id, b.city)
        finish("Portal booking timed out.")
    elseif booking and booking.role == "mage" and booking.phase == "portal" and not booking.portalSent then
        booking.portalSent = peerMessage(booking.addr, "portal", booking.id, booking.city)
    end
    refreshBeacon(false)
    prune()
    changed()
end
W.NetKind("TP", { channel = true, whisperToo = true }, heardBeacon)
W.NetKind("TQ", {}, heardBooking)
W.On("UNIT_SPELLCAST_SUCCEEDED", P.SpellSucceeded)
W.OnLogin(function() if P.Available() then W.Every(5, P.Tick) end end)
