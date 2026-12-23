-- DENG Fish It Tracker has moved into DENG Rejoin.
-- This old link no longer sends anything. Your inventory now shows live in DENG Rejoin › Inventory › Fish It:
--   https://dengrejoin.com
local msg = "DENG Fish It Tracker sekarang ada di DENG Rejoin (menu Inventory). Buka dengrejoin.com"
print("[DENG] " .. msg)
pcall(function()
  game:GetService("StarterGui"):SetCore("SendNotification", { Title = "DENG", Text = msg, Duration = 12 })
end)
return nil
