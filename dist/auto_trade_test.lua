-- DENG trade test (owner only). One trade of ONE low-tier fish between two of the owner's own spare accounts, done with the
-- same calls Fish It's own trade buttons make, at the game's own pace (read from its trade code, place version 6349).
-- Nothing is hooked: it connects to the same trade events the game's own window uses.
-- BAC-safe: the remotes come from TradeData.Remotes (the real RemoteFunction / RemoteEvent instances the game itself
-- uses), NOT from Net:RemoteFunction / Net:RemoteEvent. That Net wrapper is trapped by BAC: called from an executor
-- script it silently fires a hidden "RE/<hash>" trap remote and the server kicks ~10-20 s later (CODE BAC-XXXX).
-- State also lives in getgenv(), not _G (BAC's client script can read _G).
-- The website sends this text only to the two accounts of a test the owner started; the first line (local J = ...) is
-- written by the website. Every step is reported, so a refusal by the game is seen exactly where it happened.
-- One exit for everything: any failure, stop or script error goes through finish(), which closes a trade left open.
local Players, RS, Http = game:GetService("Players"), game:GetService("ReplicatedStorage"), game:GetService("HttpService")
local lp, sleep, now = Players.LocalPlayer, task.wait, os.clock
local REQ = (syn and syn.request) or http_request or request or (http and http.request)
local PEER = tonumber(J.peer)
local MAX_TIER = 3 -- never trade anything above this tier, even when it is the lowest the account has

local GV = (type(getgenv) == "function" and getgenv()) or _G
GV.DENG_TR = GV.DENG_TR or {}
if GV.DENG_TR[J.id] then return end
GV.DENG_TR[J.id] = true
if type(REQ) ~= "function" then return warn("[DENG] this executor has no request function, trade test not started") end

-- run fn, but never wait longer than secs for it: returns pcall's results, or nil when it did not answer in time
local function within(secs, fn, ...)
  local args, res = table.pack(...), nil
  task.spawn(function() res = table.pack(pcall(fn, table.unpack(args, 1, args.n))) end)
  local t0 = now()
  while not res and now() - t0 < secs do sleep(0.1) end
  if res then return table.unpack(res, 1, res.n) end
  return nil
end

-- ---- reports to the website: sent in order in the background, so a slow website never delays a step of the trade ----
local queue, sending = {}, false
local peerReady, stopped = false, false

local function clean(msg)
  local s = tostring(msg == nil and "" or msg)
  if not utf8.len(s) then s = s:gsub("[\128-\255]", "?") end
  if #s > 160 then
    s = s:sub(1, 160)
    while #s > 0 and not utf8.len(s) do s = s:sub(1, -2) end -- do not cut a letter in half: JSONEncode refuses that
  end
  return s
end

local function post(body)
  for try = 1, 3 do
    local ok, r = within(12, REQ, { Url = J.url, Method = "POST", Headers = { ["Content-Type"] = "application/json" }, Body = body })
    if ok == nil then return end -- no answer in time: it may have arrived, so it is not sent twice
    local code = ok and type(r) == "table" and tonumber(r.StatusCode) or nil
    if ok and type(r) == "table" and not (code and (code == 0 or code >= 500)) then
      local okJ, j = pcall(function() return Http:JSONDecode(r.Body) end)
      if okJ and type(j) == "table" then
        peerReady = j.peer == 1
        if j.stop == 1 then stopped = true end
      end
      return
    end
    if try < 3 then sleep(try) end
  end
end

local function say(step, ok, msg)
  queue[#queue + 1] = Http:JSONEncode({ id = J.id, k = J.k, rid = lp.UserId, s = step, ok = ok and 1 or 0, m = clean(msg) })
  if sending then return end
  sending = true
  task.spawn(function()
    while #queue > 0 do pcall(post, table.remove(queue, 1)) end
    sending = false
  end)
end

local function flush(secs)
  local t0 = now()
  while sending and now() - t0 < secs do sleep(0.1) end
end

-- ---- trade state ----
local conns = {}
local live = false -- only events of OUR trade count: true from our offer on, so an older trade that closes is ignored
local started, ended, completed, offerFrom = nil, nil, nil, nil
local Replion, ItemUtility, TradeData, RF, RE = nil, nil, nil, {}, {}

local function quit(step, msg) error({ step = step, msg = msg }, 0) end

-- ---- remotes directly from TradeData: the game's own controllers use these exact instances, no Net wrapper call ----
local function findTradeRemote(name, class)
  -- the net package keeps every remote as its own child, named "RF/Trading/<name>" / "RE/Trading/<name>"
  local full = (class == "RemoteFunction" and "RF/" or "RE/") .. "Trading/" .. name
  for _, o in ipairs(RS:GetDescendants()) do
    if o.Name == full and o:IsA(class) then return o end
  end
  return nil
end

local function loadTradeRemotes()
  local t = TradeData and TradeData.Remotes
  for _, n in ipairs({ "SendTradeOffer", "AcceptTradeOffer", "AddItem", "SetReady", "ConfirmTrade", "CancelTrade" }) do
    local r = t and t[n]
    if not (typeof(r) == "Instance" and r:IsA("RemoteFunction")) then r = findTradeRemote(n, "RemoteFunction") end
    if not r then return false, n end
    RF[n] = r
  end
  for _, n in ipairs({ "TradeStarted", "TradeEnded", "TradeCompleted", "TradeOfferReceived" }) do
    local r = t and t[n]
    if not (typeof(r) == "Instance" and r:IsA("RemoteEvent")) then r = findTradeRemote(n, "RemoteEvent") end
    if not r then return false, n end
    RE[n] = r
  end
  return true
end

-- a call to the game: result, its text, and lost = true when it broke or gave no answer (then nobody knows if it counted)
local function call(name, ...)
  local args = table.pack(...)
  local rf = RF[name]
  if not rf then return false, "trade remote missing: " .. tostring(name), false end
  local ok, r1, r2 = within(12, function() return rf:InvokeServer(table.unpack(args, 1, args.n)) end)
  if ok == nil then return false, "no answer from the game in 12 s", true end
  if not ok then return false, "error: " .. tostring(r1), true end
  return r1, tostring(r2 == nil and r1 or r2), false
end

local function peerNow() return Players:GetPlayerByUserId(PEER) end

-- leaves the test at once when there is no reason to go on
local function check()
  if stopped then quit("end", "stopped from the website") end
  if live and ended and not completed then quit("trade", "the trade was closed: " .. ended) end
  if not peerNow() then quit("peer", "the other account left this server") end
end
local function pause(secs)
  local t0 = now()
  repeat check() sleep(0.25) until now() - t0 >= secs
  check()
end
local function waitFor(f, secs)
  local t0 = now()
  while true do
    local v = f()
    if v then return v end
    check()
    if now() - t0 >= secs then return nil end
    sleep(0.25)
  end
end

local function closeOldTrade()
  if not lp:GetAttribute("IsTrading") then return end
  local r, text = call("CancelTrade")
  say("clear", r ~= false, "closed an old trade: " .. text)
  waitFor(function() return not lp:GetAttribute("IsTrading") end, 5)
end

-- the one item: the lowest tier fish the game itself would let this account trade (chosen once the trade is open)
local function pickItem()
  local ok, data = within(10, function() return Replion.Client:WaitReplion("Data") end)
  if not ok or not data then return nil end
  local best, bestType, bestTier, bestName = nil, nil, MAX_TIER + 1, ""
  for cat, list in pairs(data:Get({ "Inventory" }) or {}) do
    if type(list) == "table" then
      for _, it in pairs(list) do
        if type(it) == "table" and it.UUID and it.Id and not it.Favorited and (tonumber(it.Quantity) or 1) == 1 then
          local okD, d = pcall(ItemUtility.GetItemDataFromItemType, cat, it.Id)
          if okD and type(d) == "table" and d.Data and d.Data.Type == "Fish" then
            local tier = tonumber(d.Data.Tier) or math.huge
            if tier < bestTier then
              local okT, can = pcall(TradeData.FollowTradeRules, d, it)
              if okT and can then best, bestType, bestTier, bestName = it, d.Data.Type, tier, tostring(d.Data.Name) end
            end
          end
        end
      end
    end
  end
  return best, bestType, bestTier, bestName
end

-- what the game itself looks at before it allows an offer; told back when an offer is refused, so the reason is seen
local function facts()
  local peer = peerNow()
  local t = {
    "me trading=" .. tostring(lp:GetAttribute("IsTrading")),
    "me fishing=" .. tostring(lp:GetAttribute("ActiveMinigame")),
    "other trading=" .. tostring(peer and peer:GetAttribute("IsTrading")),
  }
  pcall(function()
    local rp = Replion.Client:GetReplion("ReplicatedPlayerData")
    for who, id in pairs({ me = lp.UserId, other = PEER }) do
      local u = rp and rp:Get("User_" .. id)
      local ts = u and u.TradeSettings
      t[#t + 1] = who .. " accepts trades=" .. tostring(ts and ts.Trades)
    end
  end)
  return table.concat(t, ", ")
end

-- The game shows its own "Trade request from ... do you want to accept?" box. Answering that box with its Yes button lets
-- the game accept by itself and close the box (first test, Dec 29: accepting by the call alone left the box open).
-- BAC-safe press: the Yes button's own connected handler is called directly through getconnections (the same handler
-- firesignal would call, without using an executor signal function). firesignal is only a fallback for executors that
-- have no getconnections, and the plain AcceptTradeOffer call is the last fallback.
local function onScreen(o)
  while o and not o:IsA("LayerCollector") do
    if o:IsA("GuiObject") and not o.Visible then return false end
    o = o.Parent
  end
  return o ~= nil and o.Enabled
end
local function hasName(text, name) -- the whole name, so "Bob" does not match a request from "Bobby"
  local from = 1
  while name ~= "" do
    local a, b = text:find(name, from, true)
    if not a then return false end
    if not text:sub(a - 1, a - 1):match("[%w_]") and not text:sub(b + 1, b + 1):match("[%w_]") then return true end
    from = a + 1
  end
  return false
end
-- finds our peer's request box and the Yes button inside it (never someone else's box)
local function findYesButton(p)
  local pg = lp:FindFirstChildOfClass("PlayerGui")
  if not pg then return nil, "no screen" end
  local box = nil
  for _, o in ipairs(pg:GetDescendants()) do
    if o:IsA("TextLabel") and o.Text:find("Trade request from", 1, true) and onScreen(o) then
      local text = o.Text:gsub("<[^>]->", "")
      if hasName(text, p.Name) or hasName(text, p.DisplayName) then box = o break end -- never someone else's request
    end
  end
  if not box then return nil, "request box of the other account not found" end
  local root, yes = box.Parent, nil
  for _ = 1, 6 do
    if yes or not root or root == pg then break end
    for _, o in ipairs(root:GetDescendants()) do
      if o:IsA("GuiButton") and onScreen(o) then
        local t = o:IsA("TextButton") and o.Text or ""
        if t == "" then
          local l = o:FindFirstChildWhichIsA("TextLabel", true)
          t = l and l.Text or ""
        end
        if t:match("^%s*Yes%s*$") then yes = o break end
      end
    end
    root = root.Parent
  end
  if not yes then return nil, "Yes button not found" end
  return yes
end

-- Press one signal of the Yes button. Preferred: call every handler connected to it straight from getconnections (the
-- same thing firesignal does, no executor signal function involved). Returns handlers started + report text; 0 when none.
local function pressSignal(sig, method)
  if type(getconnections) == "function" then
    local okL, list = pcall(getconnections, sig)
    if okL and type(list) == "table" then
      local n = 0
      for _, c in ipairs(list) do
        local okF, fn = pcall(function() return c.Function end)
        if okF and type(fn) == "function" then
          n = n + 1
          task.spawn(function() pcall(fn) end)
        end
      end
      if n > 0 then return n, "pressed Yes, handler called (" .. method .. " x" .. n .. ")" end
      if #list == 0 then return 0, "" end -- no handler on this signal at all
      -- handlers exist but their shape is unknown: fall through to firesignal
    end
  end
  if type(firesignal) == "function" and pcall(firesignal, sig) then
    return 1, "pressed Yes with firesignal (" .. method .. ")"
  end
  return 0, ""
end

local function sendSide()
  -- wait until the other account listens (the website says so), then send the offer the way the Trade button does
  local t0 = now()
  while not peerReady do
    if now() - t0 >= 400 then quit("wait", "the other account never started") end
    pause(5)
    say("wait", true, "for the other account")
    flush(15)
  end
  -- an old trade still open on this account blocks a new offer: close it first
  closeOldTrade()
  local peer = peerNow()
  local free = waitFor(function()
    peer = peerNow()
    return peer and not (lp:GetAttribute("ActiveMinigame") or lp:GetAttribute("IsTrading") or peer:GetAttribute("IsTrading"))
  end, 20)
  if not free then quit("busy", "an account is still busy [" .. facts() .. "]") end

  live = true
  local r, text, lost = call("SendTradeOffer", peer)
  if not r and not lost and not started then -- a clear no: once more. A lost answer is not sent again, the offer may be out
    say("offer", false, text .. " [" .. facts() .. "]")
    ended = nil
    pause(6)
    r, text, lost = call("SendTradeOffer", peer)
  end
  local out = r or lost or started
  say("offer", r or started, (r or started) and text or (text .. " [" .. facts() .. "]"))
  if not out then quit("end", "offer refused") end
  if not waitFor(function() return started end, 60) then quit("accept", "the offer was not accepted in 60 s") end
  say("opened", true, "trade is open")

  pause(2)
  local pick, pickType, tier, name = pickItem()
  if not pick then quit("item", "no tradable fish of tier " .. MAX_TIER .. " or lower on this account, trade cancelled") end
  check()
  say("item", true, name .. " (tier " .. tier .. ")")
  r, text = call("AddItem", pickType, pick.UUID)
  say("add", r, text)
  if not r then quit("end", "item refused, trade cancelled") end
end

local function receiveSide()
  closeOldTrade()
  say("listen", true, "waiting for the offer")
  local p = waitFor(function() return offerFrom end, 460)
  if not p then quit("offer", "no offer arrived") end

  -- the box needs a moment to appear; wait for it, then press Yes without firesignal (see pressSignal)
  local pressed, how, why, yes = false, "", "the request box did not appear in 8 s", nil
  local t0 = now()
  while not started and now() - t0 < 8 do
    pause(0.5)
    if started then pressed, how = true, "already accepted" break end
    local err
    yes, err = findYesButton(p)
    if yes then break end
    why = err or why
  end
  if yes and not started then
    for _, method in ipairs({ "Activated", "MouseButton1Click" }) do
      local n, via = pressSignal(yes[method], method)
      if n > 0 then
        pressed, how = true, via
        if waitFor(function() return started end, 4) then break end
      end
    end
  end
  say("accept", pressed or started ~= nil, (pressed or started ~= nil) and how or why)
  if not started then
    local r, text, lost = call("AcceptTradeOffer", p) -- the way that worked in the first test; the game's box then stays open
    say("accept", r or started, text)
    if not r and not lost and not started then quit("end", "accept refused") end
    if not waitFor(function() return started end, 30) then quit("opened", "the trade did not open") end
  end
  say("opened", true, "trade is open")
  pause(15) -- the sender adds its item in this time
end

local function bothReady()
  local ok, rep = pcall(function() return Replion.Client:GetReplion(started) end)
  local v = ok and rep and rep.Data and rep.Data.PlayersReady
  if type(v) ~= "table" then return v end
  local n = 0
  for _, on in pairs(v) do if on then n = n + 1 end end
  return n >= 2
end

local function main()
  if not PEER or PEER == lp.UserId or (J.role ~= "send" and J.role ~= "recv") then quit("error", "wrong test settings from the website") end
  local t0 = now()
  while not peerNow() and now() - t0 < 30 do sleep(0.5) end -- it may still be joining
  if not peerNow() then quit("peer", "the other account is not in this server") end
  if lp:GetAttribute("ActiveMinigame") then quit("busy", "this account is fishing right now; stop auto fishing for the test") end

  local function mod(...)
    local o = RS
    for _, n in ipairs({ ... }) do o = o:WaitForChild(n, 20) or quit("error", "game part not found: " .. n) end
    return require(o)
  end
  Replion = mod("Packages", "Replion")
  ItemUtility, TradeData = mod("Shared", "ItemUtility"), mod("Shared", "Trading", "TradeData")
  local okR, missing = loadTradeRemotes()
  if not okR then quit("error", "trade remote not found: " .. tostring(missing)) end

  local function on(name, f) conns[#conns + 1] = RE[name].OnClientEvent:Connect(f) end
  on("TradeStarted", function(id) if live then started = id end end)
  on("TradeEnded", function(why) if live then ended = tostring(why) end end)
  on("TradeCompleted", function(_, text) if live then completed = text == nil and "completed" or tostring(text) end end)
  if J.role == "recv" then
    on("TradeOfferReceived", function(p)
      if typeof(p) == "Instance" and p:IsA("Player") and p.UserId == PEER then offerFrom, live = p, true end
    end)
  end

  say("start", true, J.role)
  flush(15)
  check()
  if J.role == "send" then sendSide() else receiveSide() end

  -- Ready, the game's own countdown, then Confirm: exactly the two presses of the Accept button
  pause((tonumber(TradeData.ChangeCountdownTime) or 5) + 1)
  local r, text = call("SetReady", true)
  say("ready", r ~= false, text)
  if r == false then quit("end", "ready refused, trade cancelled") end
  if not waitFor(bothReady, 60) then quit("ready2", "the other side did not get ready, trade cancelled") end
  pause((tonumber(TradeData.ConfirmCountdownTime) or 5) + 1.5)
  if not bothReady() then quit("ready2", "the trade changed before Confirm, trade cancelled") end

  -- from here on only the game decides: a website stop comes too late
  local lost
  r, text, lost = call("ConfirmTrade")
  say("confirm", r ~= false, text)
  if r == false and not lost and not completed then quit("end", "confirm refused, trade cancelled") end
  t0 = now()
  local endAt = nil
  while not completed and now() - t0 < 45 do
    if ended then -- the game may say "ended" just before "completed"
      endAt = endAt or now()
      if now() - endAt >= 3 then break end
    end
    sleep(0.25)
  end
  if not completed then quit("end", ended and ("the trade was closed: " .. ended) or "no answer from the game after Confirm") end
end

local function finish(ok, err)
  if live and not completed and not ended and (started or lp:GetAttribute("IsTrading")) then pcall(call, "CancelTrade") end
  for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
  if completed then
    say("end", true, completed)
  elseif not ok then
    local step, msg = "error", tostring(err)
    if type(err) == "table" then step, msg = err.step, err.msg end
    if step ~= "end" then say(step, false, msg) end
    say("end", false, step == "end" and msg or "stopped")
  end
  flush(40)
end

if GV.DENG_TR_BUSY then
  say("busy", false, "another trade test is still running on this account")
  say("end", false, "stopped")
  return
end
GV.DENG_TR_BUSY = true
local ok, err = pcall(main)
pcall(finish, ok, err)
GV.DENG_TR_BUSY = nil
