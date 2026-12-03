include("autorun/client/showclips_showtriggers.lua")
include("autorun/client/picker3.lua")

local function stubbed(self)
	self._NextThink = RealTime() + 0.1
end

hook.Add("PopulateMenuBar", "mapinspect", function(menubar)
	local m = menubar:AddOrGetMenu("Map Inspect")
	if GetConVar("_mapinspect_showtriggers") ~= nil then
		local o = m:AddCVar("Show Triggers", "_mapinspect_showtriggers", "1", "0", function()
			RunConsoleCommand("showtriggers_lua")
		end)
		o.OnChecked = stubbed
	end
	if GetConVar("_mapinspect_showclips") ~= nil then
		local o = m:AddCVar("Show Clip Brushes", "_mapinspect_showclips", "1", "0", function()
			RunConsoleCommand("r_drawclipbrushes_lua")
		end)
		o.OnChecked = stubbed
	end
	if GetConVar("_mapinspect_picker") ~= nil then
		local o = m:AddCVar("Picker", "_mapinspect_picker", "1", "0", function()
			RunConsoleCommand("picker3")
		end)
		o.OnChecked = stubbed
	end
end)
