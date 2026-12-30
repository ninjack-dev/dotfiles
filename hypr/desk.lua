local asus = "desc:ASUSTek COMPUTER INC XG32UQWMS W7LMQS004440"
local koorui = "desc:HKC OVERSEAS LIMITED 24E3 0000000000001"

hl.monitor({
	output = asus,
	mode = "3840x2160@240.02",
	position = "0x0",
	scale = 1.5,
	bitdepth = 10,
})

hl.monitor({
	output = koorui,
	mode = "preferred",
	position = "auto-right",
	scale = "1",
	transform = 3,
	icc = "/home/jacksonb/.local/share/icc/HKC-24E3-techless-D65-sRGB.icm",
})

local e14 = "eDP-1"

hl.on("hyprland.start", function()
	local function update_laptop_position()
		local position = hl.get_monitor(asus) and "auto-left" or "auto"

		hl.monitor({
			output = e14,
			position = position,
		})
	end

	if hl.get_monitor(e14) then
		update_laptop_position()

		hl.on("monitor.added", update_laptop_position)
		hl.on("monitor.removed", update_laptop_position)
    hl.on("config.reloaded", update_laptop_position)
	end
end)
