-- Theme: DBM
local folder, Skada = ...

Skada.Tooltip = Skada.Tooltip or {}
local Tooltip = Skada.Tooltip
local L = Skada.Locale

local FLAT = "Interface\\Buttons\\WHITE8X8"
local MEDIA = "Interface\\AddOns\\Skada\\Media\\Tooltip\\"
local MEDIUM = MEDIA .. "fonts\\Roboto-Medium.ttf"
local REGULAR = MEDIA .. "fonts\\Roboto-Regular.ttf"

local TITLE = {MEDIUM, 14}
local LABEL = {MEDIUM, 12}
local BODY = {REGULAR, 12}

local PAD, SECTION_GAP, ROW_GAP = 12, 12, 6
local MIN_WIDTH = 220
local LOGO_SIZE, LOGO_GAP = 20, 6
local HEADER_HEIGHT, STATE_HEIGHT, CHIP_HEIGHT, CHIP_PAD = 20, 14, 20, 8
local VALUE_GAP, KEY_GAP = 12, 8
local ANCHOR_GAP, MARGIN = 6, 8

local KEY_ROWS = 4

local function hex(s)
	return {tonumber(s:sub(1, 2), 16) / 255, tonumber(s:sub(3, 4), 16) / 255, tonumber(s:sub(5, 6), 16) / 255}
end

local FALLBACK = {
	surfaceContainerHigh = hex("2b292f"),
	onSurface = hex("e6e0e9"),
	onSurfaceVariant = hex("cac4cf"),
	outlineVariant = hex("49454e"),
	primary = hex("d0bcff"),
	secondaryContainer = hex("4a4458"),
	onSecondaryContainer = hex("e8def8"),
}

local frame
local color

local function channel(c, i, name)
	local v = c[i]
	if v == nil then v = c[name] end
	return tonumber(v)
end

local function saved(role)
	local DBM = _G.DBM
	local palette = DBM and DBM.Options and DBM.Options.MaterialPalette
	local c = type(palette) == "table" and palette[role]
	if type(c) == "table" then
		local r, g, b = channel(c, 1, "r"), channel(c, 2, "g"), channel(c, 3, "b")
		if r and g and b then return r, g, b end
	end
end

local function fallback(role)
	local f = FALLBACK[role]
	return f[1], f[2], f[3]
end

local function colorSet()
	for role in pairs(FALLBACK) do
		if not saved(role) then
			return fallback
		end
	end
	return saved
end

local function mediaInstalled()
	return true
end

local function pixelSize(owner)
	local res = GetCVar and GetCVar("gxResolution")
	local h = type(res) == "string" and tonumber(res:match("%d+x(%d+)"))
	local scale = owner:GetEffectiveScale()
	if not h or h <= 0 or not scale or scale <= 0 then return 1 end
	return 768 / (h * scale)
end

local function pixels(owner, n)
	return n * pixelSize(owner)
end

local function snapUnits(owner, units)
	if units == 0 then return 0 end
	local px = pixelSize(owner)
	local snapped = math.floor(units / px + 0.5) * px
	if units > 0 and snapped < px then return px end
	return snapped
end

local function nine(owner, layer, file, texSize, slice, outset)
	local ns = {textures = {}, file = file, slice = slice, outset = outset}
	local s = slice / texSize
	local u = {0, s, 1 - s, 1}
	local function piece(col, row)
		local t = owner:CreateTexture(nil, layer)
		t:SetTexCoord(u[col], u[col + 1], u[row], u[row + 1])
		ns.textures[#ns.textures + 1] = t
		return t
	end
	local o = outset
	local tl, tc, tr = piece(1, 1), piece(2, 1), piece(3, 1)
	local ml, mc, mr = piece(1, 2), piece(2, 2), piece(3, 2)
	local bl, bc, br = piece(1, 3), piece(2, 3), piece(3, 3)
	ns.corners = {tl, tr, bl, br}
	ns.horizontal, ns.vertical = {tc, bc}, {ml, mr}

	tl:SetPoint("TOPLEFT", owner, "TOPLEFT", -o, o)
	tr:SetPoint("TOPRIGHT", owner, "TOPRIGHT", o, o)
	bl:SetPoint("BOTTOMLEFT", owner, "BOTTOMLEFT", -o, -o)
	br:SetPoint("BOTTOMRIGHT", owner, "BOTTOMRIGHT", o, -o)
	tc:SetPoint("TOPLEFT", tl, "TOPRIGHT", 0, 0)
	tc:SetPoint("TOPRIGHT", tr, "TOPLEFT", 0, 0)
	bc:SetPoint("BOTTOMLEFT", bl, "BOTTOMRIGHT", 0, 0)
	bc:SetPoint("BOTTOMRIGHT", br, "BOTTOMLEFT", 0, 0)
	ml:SetPoint("TOPLEFT", tl, "BOTTOMLEFT", 0, 0)
	ml:SetPoint("BOTTOMLEFT", bl, "TOPLEFT", 0, 0)
	mr:SetPoint("TOPRIGHT", tr, "BOTTOMRIGHT", 0, 0)
	mr:SetPoint("BOTTOMRIGHT", br, "TOPRIGHT", 0, 0)
	mc:SetPoint("TOPLEFT", tl, "BOTTOMRIGHT", 0, 0)
	mc:SetPoint("BOTTOMRIGHT", br, "TOPLEFT", 0, 0)
	return ns
end

local function paint(ns, rounded, width, height, r, g, b)
	local w, h = width + 2 * ns.outset, height + 2 * ns.outset
	local c = math.max(1, math.min(ns.slice, math.floor(w / 2), math.floor(h / 2)))
	for _, t in ipairs(ns.textures) do
		t:SetTexture(rounded and (MEDIA .. ns.file) or FLAT)
		t:SetVertexColor(r, g, b, 1)
		t:Show()
	end
	for _, t in ipairs(ns.corners) do t:SetSize(c, c) end
	for _, t in ipairs(ns.horizontal) do t:SetHeight(c) end
	for _, t in ipairs(ns.vertical) do t:SetWidth(c) end
end

local function text(parent, style, role)
	local fs = parent:CreateFontString(nil, "OVERLAY")
	frame.texts[#frame.texts + 1] = fs
	fs.style, fs.role = style, role
	return fs
end

local function write(fs, value, rounded)
	fs:SetFont(rounded and fs.style[1] or _G.STANDARD_TEXT_FONT, fs.style[2])
	fs:SetTextColor(color(fs.role))
	fs:SetText(value)
	return fs:GetStringWidth()
end

local function filledChip(textRole)
	local chip = CreateFrame("Frame", nil, frame)
	chip.fill = nine(chip, "BORDER", "round-r8.tga", 64, 8, 0)
	chip.text = text(chip, LABEL, textRole)
	chip.text:SetPoint("CENTER", chip, "CENTER", 0, 0)
	frame.chips[#frame.chips + 1] = chip
	return chip
end

local function outlinedChip()
	local chip = CreateFrame("Frame", nil, frame)
	chip.ring = nine(chip, "BORDER", "round-r8.tga", 64, 8, 0)
	chip.inner = CreateFrame("Frame", nil, chip)
	chip.fill = nine(chip.inner, "BORDER", "round-r8.tga", 64, 8, 0)
	chip.text = text(chip.inner, LABEL, "onSurfaceVariant")
	chip.text:SetPoint("CENTER", chip.inner, "CENTER", 0, 0)
	frame.chips[#frame.chips + 1] = chip
	return chip
end

local function build()
	frame = CreateFrame("Frame", nil, UIParent)
	frame:Hide()
	frame:SetFrameStrata("TOOLTIP")
	frame:EnableMouse(false)
	frame:SetClampedToScreen(true)
	frame.texts, frame.chips = {}, {}

	frame.shadow = nine(frame, "BACKGROUND", "shadow-e2.tga", 128, 48, 32)
	frame.surface = nine(frame, "BORDER", "round-r12.tga", 64, 12, 0)

	frame.icon = frame:CreateTexture(nil, "ARTWORK")
	frame.icon:SetSize(LOGO_SIZE, LOGO_SIZE)
	frame.title = text(frame, TITLE, "primary")
	frame.version = filledChip("onSecondaryContainer")

	frame.state = {}
	frame.divider = frame:CreateTexture(nil, "ARTWORK")
	frame.divider:SetTexture(FLAT)
	frame.keys = {}
	for i = 1, KEY_ROWS do
		frame.keys[i] = {chip = outlinedChip(), action = text(frame, BODY, "onSurface")}
	end
end

local collector = {rows = {}, count = 0}

function collector:AddDoubleLine(left, right)
	local count = self.count + 1
	local row = self.rows[count]
	if not row then
		row = {}
		self.rows[count] = row
	end
	row[1], row[2] = tostring(left or ""), tostring(right or "")
	self.count = count
end

function collector:AddLine(line)
	self:AddDoubleLine(line)
end

local FIRST = {"Damage", "Absorbs and Healing", "Damage Taken"}
local FIRST_RANK = {["Damage"] = true, ["Absorbs and Healing"] = true, ["Damage Taken"] = true}
local reported = {}

local function addMode(mode, set)
	local before = collector.count
	local ok, err = pcall(mode.AddToTooltip, mode, set, collector)
	if not ok then
		collector.count = before
		if not reported[mode] then
			reported[mode] = true
			geterrorhandler()(err)
		end
	end
end

function Tooltip:Model()
	collector.count = 0
	local set = Skada:GetSet("current")
	if set then
		collector:AddDoubleLine(L["Segment Time"], Skada:FormatTime(Skada:GetSetTime(set)))
		local modes = Skada.modes
		for j = 1, #FIRST do
			for i = 1, #modes do
				local mode = modes[i]
				if mode and mode.moduleName == FIRST[j] and mode.AddToTooltip then
					addMode(mode, set)
				end
			end
		end
		for i = 1, #modes do
			local mode = modes[i]
			if mode and mode.AddToTooltip and not FIRST_RANK[mode.moduleName] then
				addMode(mode, set)
			end
		end
	end
	return collector.rows, collector.count
end

local function put(region, point, x, y)
	region:ClearAllPoints()
	region:SetPoint(point, frame, "TOPLEFT", x, y)
end

local function sizeChip(chip, textWidth, rounded, role)
	local width = snapUnits(frame, textWidth + 2 * CHIP_PAD)
	chip:SetSize(width, CHIP_HEIGHT)
	if chip.ring then
		local r, g, b = color("outlineVariant")
		paint(chip.ring, rounded, width, CHIP_HEIGHT, r, g, b)
		local d = snapUnits(chip, 1) + pixels(chip, 0.5)
		chip.inner:ClearAllPoints()
		chip.inner:SetPoint("TOPLEFT", chip, "TOPLEFT", d, -d)
		chip.inner:SetPoint("BOTTOMRIGHT", chip, "BOTTOMRIGHT", -d, d)
		r, g, b = color(role)
		paint(chip.fill, rounded, width - 2 * d, CHIP_HEIGHT - 2 * d, r, g, b)
	else
		local r, g, b = color(role)
		paint(chip.fill, rounded, width, CHIP_HEIGHT, r, g, b)
	end
	return width
end

local function stateRow(i)
	local row = frame.state[i]
	if not row then
		row = {label = text(frame, BODY, "onSurfaceVariant"), value = text(frame, LABEL, "primary")}
		frame.state[i] = row
	end
	return row
end

local function layout(rows, count)
	local rounded = mediaInstalled()
	color = colorSet()

	frame.icon:SetTexture(Skada.logo)
	local content = LOGO_SIZE + LOGO_GAP + write(frame.title, folder, rounded)
	content = content + VALUE_GAP
		+ sizeChip(frame.version, write(frame.version.text, "v" .. Skada.version, rounded), rounded, "secondaryContainer")

	for i = 1, count do
		local row = stateRow(i)
		row.label:Show()
		row.value:Show()
		local labelWidth = write(row.label, rows[i][1], rounded)
		local valueWidth = write(row.value, rows[i][2], rounded)
		content = math.max(content, labelWidth + VALUE_GAP + valueWidth)
	end
	for i = count + 1, #frame.state do
		frame.state[i].label:Hide()
		frame.state[i].value:Hide()
	end

	local keys = {
		{L["Left-Click"], L["Toggle Windows"]},
		{L["Ctrl+Left-Click"], L["Show/Hide Windows"]},
		{L["Shift+Left-Click"], L["Reset"]},
		{L["Right-Click"], L["Open Menu"]},
	}
	local chipColumn, actionColumn = 0, 0
	for i, row in ipairs(frame.keys) do
		local chipWidth = sizeChip(row.chip, write(row.chip.text, keys[i][1], rounded), rounded,
			"surfaceContainerHigh")
		chipColumn = math.max(chipColumn, chipWidth)
		actionColumn = math.max(actionColumn, write(row.action, keys[i][2], rounded))
	end
	content = math.max(content, chipColumn + KEY_GAP + actionColumn)

	local wanted = math.max(MIN_WIDTH, content + 2 * PAD)
	local width = snapUnits(frame, wanted)
	if width < wanted then width = width + pixelSize(frame) end

	local middle = -(PAD + HEADER_HEIGHT / 2)
	put(frame.icon, "LEFT", PAD, middle)
	put(frame.title, "LEFT", PAD + LOGO_SIZE + LOGO_GAP, middle)
	put(frame.version, "TOPRIGHT", width - PAD, -(PAD + (HEADER_HEIGHT - CHIP_HEIGHT) / 2))

	local y = PAD + HEADER_HEIGHT + SECTION_GAP
	for i = 1, count do
		local row = frame.state[i]
		if i > 1 then y = y + ROW_GAP end
		put(row.label, "LEFT", PAD, -(y + STATE_HEIGHT / 2))
		put(row.value, "RIGHT", width - PAD, -(y + STATE_HEIGHT / 2))
		y = y + STATE_HEIGHT
	end
	if count > 0 then y = y + SECTION_GAP end
	local line = pixels(frame, 1.5)
	frame.divider:SetSize(width - 2 * PAD, line)
	frame.divider:SetVertexColor(color("outlineVariant"))
	put(frame.divider, "TOPLEFT", PAD, -snapUnits(frame, y))
	y = y + line + SECTION_GAP
	for i, row in ipairs(frame.keys) do
		if i > 1 then y = y + ROW_GAP end
		put(row.action, "LEFT", PAD, -(y + CHIP_HEIGHT / 2))
		put(row.chip, "TOPRIGHT", width - PAD, -y)
		y = y + CHIP_HEIGHT
	end

	local height = snapUnits(frame, y + PAD)
	frame:SetSize(width, height)
	local r, g, b = color("surfaceContainerHigh")
	paint(frame.surface, rounded, width, height, r, g, b)
	if rounded then
		paint(frame.shadow, rounded, width, height, 1, 1, 1)
	else
		for _, t in ipairs(frame.shadow.textures) do t:Hide() end
	end
end

local function place(anchor)
	local scale = frame:GetEffectiveScale()
	local ratio = anchor:GetEffectiveScale() / scale
	local centre, top, bottom = anchor:GetCenter(), anchor:GetTop(), anchor:GetBottom()
	if not (centre and top and bottom) then return false end
	local screenRatio = UIParent:GetEffectiveScale() / scale
	local screenWidth, screenHeight = UIParent:GetWidth() * screenRatio, UIParent:GetHeight() * screenRatio
	local width, height = frame:GetWidth(), frame:GetHeight()
	local x = centre * ratio - width / 2
	local y = bottom * ratio - ANCHOR_GAP
	if y - height < MARGIN then
		y = top * ratio + ANCHOR_GAP + height
	end
	x = math.max(MARGIN, math.min(x, screenWidth - MARGIN - width))
	y = math.max(MARGIN + height, math.min(y, screenHeight - MARGIN))
	frame:ClearAllPoints()
	frame:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", math.floor(x), math.floor(y))
	return true
end

local REFRESH = 0.5
local shownAnchor, shownState, elapsed
local parts = {}

local function stateKey(rows, count)
	for i = 1, count do
		parts[2 * i - 1], parts[2 * i] = rows[i][1], rows[i][2]
	end
	return table.concat(parts, "\n", 1, 2 * count)
end

local function refresh(_, delta)
	elapsed = elapsed + delta
	if elapsed < REFRESH then return end
	elapsed = 0
	local rows, count = Tooltip:Model()
	local key = stateKey(rows, count)
	if key == shownState then return end
	shownState = key
	layout(rows, count)
	if not place(shownAnchor) then frame:Hide() end
end

local function hide()
	Tooltip:Hide()
end

function Tooltip:Show(anchor)
	if not frame then
		build()
		self.frame = frame
		frame:SetScript("OnUpdate", refresh)
	end
	if not anchor.SkadaTooltipHooked then
		anchor.SkadaTooltipHooked = true
		anchor:HookScript("OnMouseDown", hide)
		anchor:HookScript("OnHide", hide)
	end
	local rows, count = Tooltip:Model()
	shownAnchor, shownState, elapsed = anchor, stateKey(rows, count), 0
	layout(rows, count)
	if place(anchor) then
		frame:Show()
	else
		frame:Hide()
	end
end

function Tooltip:Hide()
	if frame then frame:Hide() end
end

function Tooltip:IsShown()
	return frame ~= nil and frame:IsShown() and true or false
end
