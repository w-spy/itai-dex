--[[
	ItaiDex - loader + key gate (v1)

	Repo (public): https://github.com/w-spy/itai-dex
	Usage: loadstring(game:HttpGet("https://raw.githubusercontent.com/w-spy/itai-dex/main/loader.lua"))()

	Flow:
	  saved ticket -> POST /v1/heartbeat -> GET /v1/script -> loadstring
	  no ticket / expired -> key gate GUI (English, scrollable, close button + reopen pill):
	      "Verify Key"              -> POST /v1/redeem -> loadstring
	      "Get Free Key (Watch Ad)" -> POST /v1/start -> LootLabs -> poll /v1/claim -> redeem
	      drag the content, mouse wheel or scrollbar to scroll; drag the header bar
	      to move the window anywhere on screen; the "x" button hides the card and
	      leaves a small "Key Access" pill to bring it back
	  after load: heartbeat every 10 min; revoke / expire / ban -> close ItaiDex GUIs + reopen gate

	No secrets live in this file. The payload is stored behind the Worker (KV)
	and is only served to requests carrying a valid ticket.
]]

local CONFIG = {
	-- >>> Set the deployed Cloudflare Worker URL here (no trailing /) <<<
	-- Or set getgenv().ITAIDEX_API = "https://..." before running the loader to override
	API = "https://itaidex-keys.itaidex.workers.dev",
	DEV_MODE = false,        -- true = hide the free-key button (use keys from /v1/admin/keys for testing)
	HEARTBEAT_SEC = 600,     -- heartbeat every 10 min (tickets live 30 min)
	POLL_SEC = 3,            -- claim status poll interval after opening the ad
	POLL_MAX_FAIL = 3,       -- stop polling after this many consecutive network errors
	CLAIM_TIMEOUT = 600,     -- max seconds to wait for ad completion
}

-- ---------------------------------------------------------------- globals / config

local function getGenv()
	local ok, g = pcall(getgenv)
	if ok and type(g) == "table" then return g end
	return _G
end

local GENV = getGenv()
local API = tostring(GENV.__ITAIDEX_API or GENV.ITAIDEX_API or CONFIG.API or ""):gsub("/+$", "")
local API_READY = (API:match("^http://") ~= nil or API:match("^https://") ~= nil)
	and not API:find("YOUR%-SUBDOMAIN")
	and not API:find("REPLACE")

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")

local State = {
	hwid = nil,
	gate = nil,
	flow = 0,
	busy = false,
	pendingUrl = nil,
	pendingPuid = nil,
	key = nil,
	ticket = nil,
	keyExpiresAt = nil,
	heartbeatGen = 0,
	heartbeatTicket = nil,
}

-- forward declarations (assigned below)
local showGate, killForError, startHeartbeat, finishLoad, handleKey, startFreeFlow, bootstrap, onVerify, onAd, applyUiUrl

-- ---------------------------------------------------------------- theme / UI primitives

local COL = {
	bg = Color3.fromRGB(18, 14, 34),
	bg2 = Color3.fromRGB(9, 7, 18),
	surface = Color3.fromRGB(28, 21, 51),
	surfaceHi = Color3.fromRGB(38, 28, 68),
	row = Color3.fromRGB(35, 26, 59),
	accent = Color3.fromRGB(139, 92, 246),
	accent2 = Color3.fromRGB(217, 70, 239),
	accentSoft = Color3.fromRGB(196, 181, 253),
	text = Color3.fromRGB(245, 242, 255),
	sub = Color3.fromRGB(164, 157, 196),
	success = Color3.fromRGB(74, 222, 128),
	danger = Color3.fromRGB(251, 113, 133),
	warn = Color3.fromRGB(250, 204, 21),
	line = Color3.fromRGB(62, 49, 98),
}

local AD_DEFAULT_TEXT = "Get Free Key (Watch Ad)"

local function new(class, props, children)
	local inst = Instance.new(class)
	local parent = nil
	for k, v in pairs(props or {}) do
		if k == "Parent" then
			parent = v
		else
			inst[k] = v
		end
	end
	for _, child in ipairs(children or {}) do
		child.Parent = inst
	end
	if parent ~= nil then
		inst.Parent = parent
	end
	return inst
end

local function resolveParent()
	local ok, hidden = pcall(function()
		return gethui and gethui() or nil
	end)
	if ok and typeof(hidden) == "Instance" then
		return hidden
	end
	local lp = Players.LocalPlayer
	if lp then
		local ok2, pg = pcall(function()
			return lp:FindFirstChildOfClass("PlayerGui")
		end)
		if ok2 and pg then
			return pg
		end
	end
	local ok3, cg = pcall(function()
		return game:GetService("CoreGui")
	end)
	if ok3 and cg then
		return cg
	end
	return nil
end

local function createGate()
	local parent = resolveParent()
	if not parent then
		return nil
	end

	-- remove orphaned gate from an older run
	pcall(function()
		for _, c in ipairs(parent:GetChildren()) do
			if c.Name == "ItaiDexKeyGate" then
				c:Destroy()
			end
		end
	end)

	local screen = new("ScreenGui", {
		Name = "ItaiDexKeyGate",
		ResetOnSpawn = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		IgnoreGuiInset = true,
		DisplayOrder = 600,
		Enabled = true,
		Parent = parent,
	})

	local vp = Vector2.new(1280, 720)
	pcall(function()
		if workspace.CurrentCamera then
			vp = workspace.CurrentCamera.ViewportSize
		end
	end)
	-- UIScale only scales a GuiObject, so it is parented to the Card (not the ScreenGui).
	local scale = math.clamp(math.min(vp.X / 470, vp.Y / 470), 0.62, 1)

	-- full-screen input blocker (hidden together with the card so the game stays playable)
	local dim = new("Frame", {
		Name = "Dim",
		BackgroundColor3 = Color3.fromRGB(4, 2, 10),
		BackgroundTransparency = 0.38,
		BorderSizePixel = 0,
		Size = UDim2.fromScale(1, 1),
		Visible = true,
		Active = true,
		Parent = screen,
	})

	local card = new("Frame", {
		Name = "Card",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		-- the card is shorter than its content on purpose: GateScroll (324 px tall) always
		-- overflows (~432 px of content), so the "How it works" block peeks out below the
		-- buttons and the gate is visibly scrollable (wheel / drag / scrollbar) on every screen
		Size = UDim2.fromOffset(430, 418),
		Visible = true,
		BackgroundColor3 = COL.bg,
		BorderSizePixel = 0,
		Parent = screen,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 18) }),
		new("UIStroke", { Color = COL.accent, Transparency = 0.5, Thickness = 1.2 }),
		new("UIScale", { Name = "GateScale", Scale = scale }),
	})

	-- soft top gradient strip (pure decoration)
	new("Frame", {
		Name = "TopGlow",
		BackgroundColor3 = COL.accent,
		BackgroundTransparency = 0.9,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, 96),
		Position = UDim2.fromOffset(0, 0),
		Parent = card,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 18) }),
	})

	-- brand: logo + cropped wordmark (assets shared with aba_ui.lua)
	new("ImageLabel", {
		Name = "Logo",
		BackgroundTransparency = 1,
		Image = "rbxassetid://93762678696010",
		Size = UDim2.fromOffset(46, 46),
		Position = UDim2.fromOffset(22, 20),
		ScaleType = Enum.ScaleType.Fit,
		Parent = card,
	})

	local wm = new("Frame", {
		Name = "Wordmark",
		BackgroundTransparency = 1,
		ClipsDescendants = true,
		Size = UDim2.fromOffset(140, 36),
		Position = UDim2.fromOffset(78, 25),
		Parent = card,
	})
	-- wordmark PNG is 420x170 with wide transparent padding; crop to (30,60,330,84)
	new("ImageLabel", {
		Name = "WordmarkImage",
		BackgroundTransparency = 1,
		Image = "rbxassetid://86085574670642",
		Size = UDim2.fromOffset(179, 72),
		Position = UDim2.fromOffset(-13, -26),
		ScaleType = Enum.ScaleType.Stretch,
		Parent = wm,
	})

	new("TextLabel", {
		Name = "Badge",
		BackgroundTransparency = 1,
		Text = "KEY ACCESS",
		Font = Enum.Font.GothamBold,
		TextSize = 11,
		TextColor3 = COL.accentSoft,
		TextTransparency = 0.25,
		TextXAlignment = Enum.TextXAlignment.Right,
		Size = UDim2.new(1, -124, 0, 16),
		Position = UDim2.fromOffset(0, 34),
		Parent = card,
	})

	new("TextLabel", {
		Name = "DragHint",
		BackgroundTransparency = 1,
		Text = "Drag to move",
		Font = Enum.Font.Gotham,
		TextSize = 10,
		TextColor3 = COL.sub,
		TextTransparency = 0.35,
		TextXAlignment = Enum.TextXAlignment.Right,
		TextYAlignment = Enum.TextYAlignment.Center,
		Size = UDim2.fromOffset(160, 12),
		Position = UDim2.fromOffset(220, 64),
		Parent = card,
	})

	-- close button: hides the card (+ dim) and leaves the "Key Access" pill on screen
	local closeBtn = new("TextButton", {
		Name = "CloseButton",
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -16, 0, 18),
		Size = UDim2.fromOffset(28, 28),
		BackgroundColor3 = COL.surfaceHi,
		BorderSizePixel = 0,
		AutoButtonColor = true,
		Text = "×",
		Font = Enum.Font.GothamBold,
		TextSize = 20,
		TextColor3 = COL.sub,
		Parent = card,
	}, {
		new("UICorner", { CornerRadius = UDim.new(1, 0) }),
		new("UIStroke", { Color = COL.line, Transparency = 0.2, Thickness = 1 }),
	})

	new("Frame", {
		Name = "Line",
		BackgroundColor3 = COL.line,
		BackgroundTransparency = 0.35,
		BorderSizePixel = 0,
		Size = UDim2.new(1, -48, 0, 1),
		Position = UDim2.fromOffset(24, 82),
		Parent = card,
	})

	-- Everything below the header sits in a vertical ScrollingFrame so the
	-- gate can scroll (small screens, touch, long status messages).
	local scroll = new("ScrollingFrame", {
		Name = "GateScroll",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Position = UDim2.fromOffset(0, 86),
		Size = UDim2.new(1, 0, 1, -94),
		ScrollingEnabled = true,
		CanvasSize = UDim2.new(0, 0, 0, 0),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 6,
		ScrollBarImageColor3 = COL.accentSoft,
		ScrollBarImageTransparency = 0.1,
		VerticalScrollBarInset = Enum.ScrollBarInset.ScrollBar,
		ClipsDescendants = true,
		Parent = card,
	})
	new("UIListLayout", {
		Name = "Layout",
		FillDirection = Enum.FillDirection.Vertical,
		Padding = UDim.new(0, 12),
		SortOrder = Enum.SortOrder.LayoutOrder,
		HorizontalAlignment = Enum.HorizontalAlignment.Center,
		Parent = scroll,
	})
	new("UIPadding", {
		Name = "Padding",
		PaddingTop = UDim.new(0, 14),
		PaddingBottom = UDim.new(0, 20),
		PaddingLeft = UDim.new(0, 24),
		PaddingRight = UDim.new(0, 24),
		Parent = scroll,
	})

	new("TextLabel", {
		Name = "Heading",
		LayoutOrder = 0,
		BackgroundTransparency = 1,
		Text = "Unlock Access",
		Font = Enum.Font.GothamBold,
		TextSize = 22,
		TextColor3 = COL.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Size = UDim2.new(1, 0, 0, 28),
		Parent = scroll,
	})

	new("TextLabel", {
		Name = "Subheading",
		LayoutOrder = 1,
		BackgroundTransparency = 1,
		Text = "Enter a key or get a free key to start ItaiDex",
		Font = Enum.Font.Gotham,
		TextSize = 13,
		TextColor3 = COL.sub,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextWrapped = true,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Parent = scroll,
	})

	-- status box (auto-height: UIListLayout + UIPadding + AutomaticSize.Y)
	local statusBox = new("Frame", {
		Name = "StatusBox",
		LayoutOrder = 2,
		BackgroundColor3 = COL.surface,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Parent = scroll,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 10) }),
	})
	new("UIListLayout", {
		Name = "Layout",
		FillDirection = Enum.FillDirection.Vertical,
		Padding = UDim.new(0, 0),
		SortOrder = Enum.SortOrder.LayoutOrder,
		Parent = statusBox,
	})
	new("UIPadding", {
		Name = "Padding",
		PaddingTop = UDim.new(0, 16),
		PaddingBottom = UDim.new(0, 16),
		PaddingLeft = UDim.new(0, 12),
		PaddingRight = UDim.new(0, 12),
		Parent = statusBox,
	})
	local statusLabel = new("TextLabel", {
		Name = "Status",
		LayoutOrder = 0,
		BackgroundTransparency = 1,
		Text = "Preparing system...",
		Font = Enum.Font.GothamMedium,
		TextSize = 13,
		TextColor3 = COL.sub,
		TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Center,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Parent = statusBox,
	})

	-- key text box
	local keyBox = new("TextBox", {
		Name = "KeyInput",
		LayoutOrder = 3,
		BackgroundColor3 = COL.surface,
		BorderSizePixel = 0,
		Text = "",
		PlaceholderText = "IDX-XXXX-XXXX-XXXX",
		PlaceholderColor3 = COL.sub,
		TextColor3 = COL.text,
		TextSize = 15,
		Font = Enum.Font.GothamMedium,
		TextXAlignment = Enum.TextXAlignment.Center,
		TextYAlignment = Enum.TextYAlignment.Center,
		ClearTextOnFocus = false,
		MultiLine = false,
		Size = UDim2.new(1, 0, 0, 44),
		Parent = scroll,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 10) }),
		new("UIStroke", {
			Name = "Stroke",
			Color = COL.accent,
			Transparency = 0.72,
			Thickness = 1,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
		}),
	})

	-- primary button
	local verifyBtn = new("TextButton", {
		Name = "VerifyButton",
		LayoutOrder = 4,
		BackgroundColor3 = Color3.fromRGB(255, 255, 255),
		BorderSizePixel = 0,
		AutoButtonColor = true,
		Text = "Verify Key",
		Font = Enum.Font.GothamBold,
		TextSize = 16,
		TextColor3 = Color3.fromRGB(255, 255, 255),
		Size = UDim2.new(1, 0, 0, 46),
		Parent = scroll,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 10) }),
		new("UIGradient", {
			Color = ColorSequence.new(COL.accent, COL.accent2),
			Rotation = 0,
		}),
	})

	-- free key (LootLabs) button
	local adBtn = new("TextButton", {
		Name = "FreeKeyButton",
		LayoutOrder = 5,
		BackgroundColor3 = COL.surfaceHi,
		BorderSizePixel = 0,
		AutoButtonColor = true,
		Text = AD_DEFAULT_TEXT,
		Font = Enum.Font.GothamBold,
		TextSize = 15,
		TextColor3 = COL.accentSoft,
		Size = UDim2.new(1, 0, 0, 46),
		Parent = scroll,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 10) }),
		new("UIStroke", {
			Name = "Stroke",
			Color = COL.accent,
			Transparency = 0.45,
			Thickness = 1.2,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
		}),
	})

	-- short how-to block below the buttons: makes the scrollable area taller than the
	-- visible window even before any status/error text appears
	new("TextLabel", {
		Name = "Tips",
		LayoutOrder = 6,
		BackgroundTransparency = 1,
		Text = "How it works\n• Enter your key above and press Verify Key\n• Or press Get Free Key, finish the ad, then press Verify Key\n• 1 key = 1 device — free keys last 24 hours\n• Drag the header bar to move this window",
		Font = Enum.Font.Gotham,
		TextSize = 13,
		TextColor3 = COL.sub,
		TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Parent = scroll,
	})

	new("TextLabel", {
		Name = "Footer",
		LayoutOrder = 7,
		BackgroundTransparency = 1,
		Text = "Free key valid 24h  •  1 key = 1 device  •  New key every 1h",
		Font = Enum.Font.Gotham,
		TextSize = 12,
		TextColor3 = COL.sub,
		TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Center,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Parent = scroll,
	})

	new("TextLabel", {
		Name = "FooterBrand",
		LayoutOrder = 8,
		BackgroundTransparency = 1,
		-- map-agnostic brand line: the same key system is reused by scripts for other maps
		Text = CONFIG.DEV_MODE and "ItaiDex • DEV MODE" or "ItaiDex",
		Font = Enum.Font.GothamMedium,
		TextSize = 11,
		TextColor3 = COL.accentSoft,
		TextTransparency = 0.35,
		TextXAlignment = Enum.TextXAlignment.Center,
		Size = UDim2.new(1, 0, 0, 16),
		Parent = scroll,
	})

	-- reopen pill, shown while the card is closed (Dim is hidden, so it never blocks the game)
	local reopenBtn = new("TextButton", {
		Name = "ReopenButton",
		Visible = false,
		Position = UDim2.fromOffset(16, 56),
		Size = UDim2.fromOffset(134, 34),
		BackgroundColor3 = COL.bg,
		BackgroundTransparency = 0.04,
		BorderSizePixel = 0,
		AutoButtonColor = true,
		Text = "",
		Parent = screen,
	}, {
		new("UICorner", { CornerRadius = UDim.new(0, 10) }),
		new("UIStroke", { Color = COL.accent, Transparency = 0.3, Thickness = 1 }),
	})
	new("ImageLabel", {
		Name = "ReopenLogo",
		BackgroundTransparency = 1,
		Image = "rbxassetid://93762678696010",
		Size = UDim2.fromOffset(22, 22),
		Position = UDim2.fromOffset(8, 6),
		ScaleType = Enum.ScaleType.Fit,
		Parent = reopenBtn,
	})
	new("TextLabel", {
		Name = "ReopenLabel",
		BackgroundTransparency = 1,
		Text = "Key Access",
		Font = Enum.Font.GothamBold,
		TextSize = 12,
		TextColor3 = COL.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Center,
		Size = UDim2.new(1, -40, 1, 0),
		Position = UDim2.fromOffset(36, 0),
		Parent = reopenBtn,
	})

	-- drag-to-scroll: the native ScrollingFrame only drags on touch, so mouse drag is
	-- handled here (mouse wheel + the visible scrollbar keep working natively too)
	local function rectHit(g, x, y, pad)
		if not g then return false end
		local ok, pos, size = pcall(function()
			return g.AbsolutePosition, g.AbsoluteSize
		end)
		if not ok or not pos or not size then return false end
		local p = pad or 0
		return x >= pos.X - p and x <= pos.X + size.X + p and y >= pos.Y - p and y <= pos.Y + size.Y + p
	end

	local function maxScrollY()
		local ok, c, w = pcall(function()
			return scroll.AbsoluteCanvasSize.Y, scroll.AbsoluteWindowSize.Y
		end)
		if ok and type(c) == "number" and type(w) == "number" then
			-- Absolute sizes are screen pixels (multiplied by GateScale); CanvasPosition is not
			local v = (c - w) / scale
			if v > 0 then
				return v
			end
		end
		return 0
	end

	local conns = {}
	local function track(conn)
		conns[#conns + 1] = conn
		return conn
	end

	-- drag-to-move: holding the header strip (above the line, minus the close button)
	-- lets the whole card follow the mouse; the centre is kept inside the viewport
	local function inHeader(p)
		local ok, pos, size = pcall(function()
			return card.AbsolutePosition, card.AbsoluteSize
		end)
		if not ok or not pos or not size or type(size.Y) ~= "number" or size.Y <= 0 then return false end
		-- header band = top 80/418 of the card (Line sits at y=82)
		if p.Y < pos.Y or p.Y > pos.Y + size.Y * (80 / 418) then return false end
		if p.X < pos.X or p.X > pos.X + size.X then return false end
		if rectHit(closeBtn, p.X, p.Y, 2) then return false end
		return true
	end

	local function moveCardTo(cx, cy)
		local curVp = vp
		pcall(function()
			if workspace.CurrentCamera then
				curVp = workspace.CurrentCamera.ViewportSize
			end
		end)
		local halfW, halfH = 430 * scale / 2, 418 * scale / 2
		local minX = math.min(halfW, curVp.X / 2)
		local maxX = math.max(curVp.X - halfW, curVp.X / 2)
		local minY = math.min(halfH, curVp.Y / 2)
		local maxY = math.max(curVp.Y - halfH, curVp.Y / 2)
		card.Position = UDim2.fromOffset(math.clamp(cx, minX, maxX), math.clamp(cy, minY, maxY))
	end

	local okUis, uis = pcall(function()
		return game:GetService("UserInputService")
	end)
	if okUis and uis then
		local pressing = false
		local lastY = 0
		local moving = false
		local moveOffX, moveOffY = 0, 0 -- cursor minus card centre at grab time (screen px)
		track(uis.InputBegan:Connect(function(input)
			if input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
			if not card.Visible then return end
			local p = input.Position
			if inHeader(p) then
				local ok, pos, size = pcall(function()
					return card.AbsolutePosition, card.AbsoluteSize
				end)
				if ok and pos and size then
					moving = true
					pressing = false
					moveOffX = p.X - (pos.X + size.X / 2)
					moveOffY = p.Y - (pos.Y + size.Y / 2)
				end
				return
			end
			if not rectHit(scroll, p.X, p.Y, 0) then return end
			-- leave the scrollbar strip alone (native scrollbar drag)
			if p.X > (scroll.AbsolutePosition.X + scroll.AbsoluteSize.X - 14) then return end
			-- never start a drag on a button or the key box
			if rectHit(verifyBtn, p.X, p.Y, 3) or rectHit(adBtn, p.X, p.Y, 3) or rectHit(keyBox, p.X, p.Y, 3) then return end
			pressing = true
			lastY = p.Y
		end))
		track(uis.InputChanged:Connect(function(input)
			if input.UserInputType ~= Enum.UserInputType.MouseMovement then return end
			if moving then
				if not card.Visible then
					moving = false
					return
				end
				local x, y = input.Position.X, input.Position.Y
				pcall(function()
					moveCardTo(x - moveOffX, y - moveOffY)
				end)
				return
			end
			if not pressing then return end
			if not card.Visible then
				pressing = false
				return
			end
			local y = input.Position.Y
			local dy = y - lastY
			if dy == 0 then return end
			lastY = y
			pcall(function()
				local cur = scroll.CanvasPosition.Y
				scroll.CanvasPosition = Vector2.new(0, math.clamp(cur - dy / scale, 0, maxScrollY()))
			end)
		end))
		track(uis.InputEnded:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 then
				moving = false
				pressing = false
			elseif input.UserInputType == Enum.UserInputType.MouseMovement then
				pressing = false
			end
		end))
	end

	local gateOpen = true

	local gate = {
		screen = screen,
		destroy = function()
			for _, conn in ipairs(conns) do
				pcall(function()
					conn:Disconnect()
				end)
			end
			conns = {}
			pcall(function()
				if screen then
					screen:Destroy()
				end
			end)
		end,
		setOpen = function(v)
			gateOpen = v and true or false
			pcall(function()
				card.Visible = gateOpen
				dim.Visible = gateOpen
				dim.Active = gateOpen
				reopenBtn.Visible = not gateOpen
			end)
		end,
		isOpen = function()
			return gateOpen
		end,
		status = function(text, color)
			pcall(function()
				statusLabel.Text = text
				statusLabel.TextColor3 = color or COL.sub
			end)
		end,
		verifyEnabled = function(enabled)
			pcall(function()
				verifyBtn.Active = enabled
				verifyBtn.AutoButtonColor = enabled
				verifyBtn.TextTransparency = enabled and 0 or 0.4
			end)
		end,
		adMode = function(mode, text)
			pcall(function()
				if CONFIG.DEV_MODE or mode == "hidden" then
					adBtn.Visible = false
					return
				end
				adBtn.Visible = true
				local enabled = (mode == "enabled")
				adBtn.Active = enabled
				adBtn.AutoButtonColor = enabled
				adBtn.TextTransparency = enabled and 0 or 0.4
				adBtn.Text = text or AD_DEFAULT_TEXT
			end)
		end,
		setKey = function(k)
			pcall(function()
				keyBox.Text = k or ""
			end)
		end,
		getKey = function()
			local ok, v = pcall(function()
				return keyBox.Text
			end)
			return ok and v or ""
		end,
	}

	verifyBtn.MouseButton1Click:Connect(function()
		if onVerify then
			onVerify()
		end
	end)
	adBtn.MouseButton1Click:Connect(function()
		if onAd then
			onAd()
		end
	end)
	closeBtn.MouseButton1Click:Connect(function()
		gate.setOpen(false)
	end)
	reopenBtn.MouseButton1Click:Connect(function()
		gate.setOpen(true)
	end)

	return gate
end

showGate = function()
	if State.gate then
		return State.gate
	end
	local gate = createGate()
	if not gate then
		warn("[ItaiDex] could not create the key gate GUI (no GUI parent available)")
		return nil
	end
	State.gate = gate
	return gate
end

local function uiStatus(text, color)
	local g = State.gate
	if g then g.status(text, color) end
end

local function uiVerify(enabled)
	local g = State.gate
	if g then g.verifyEnabled(enabled) end
end

local function uiAd(mode, text)
	local g = State.gate
	if g then g.adMode(mode, text) end
end

-- bring the card back if the user had closed it (so errors are never hidden)
local function uiOpen()
	local g = State.gate
	if g and g.setOpen then
		g.setOpen(true)
	end
end

local function uiSetKey(key)
	local g = State.gate
	if g then g.setKey(key) end
end

local function destroyGate()
	local g = State.gate
	State.gate = nil
	if g then
		pcall(g.destroy)
	end
end

local function killAbaGuis()
	local names = {
		KrozMainGui = true,
		KrozToggleGui = true,
		KrozKeyGui = true,
		["__ABA_WIN"] = true,
	}
	local containers = {}
	local ok, hidden = pcall(function()
		return gethui and gethui() or nil
	end)
	if ok and typeof(hidden) == "Instance" then
		containers[#containers + 1] = hidden
	end
	local lp = Players.LocalPlayer
	if lp then
		local ok2, pg = pcall(function()
			return lp:FindFirstChildOfClass("PlayerGui")
		end)
		if ok2 and pg then
			containers[#containers + 1] = pg
		end
	end
	local ok3, cg = pcall(function()
		return game:GetService("CoreGui")
	end)
	if ok3 and cg then
		containers[#containers + 1] = cg
	end
	for _, c in ipairs(containers) do
		pcall(function()
			for _, g in ipairs(c:GetChildren()) do
				if names[g.Name] then
					g:Destroy()
				end
			end
		end)
	end
end

-- ---------------------------------------------------------------- errors / formatting

local MESSAGES = {
	invalid_key = "Invalid key — check it and try again",
	key_expired = "Key expired — get a new free key",
	expired = "Key expired — get a new free key",
	hwid_mismatch = "This key is bound to another device (1 key = 1 device)",
	banned = "This key has been banned",
	revoked = "This key has been revoked",
	invalid_hwid = "Could not read this device's HWID",
	invalid_ticket = "Invalid session — please verify your key again",
	session_expired = "Session expired — please verify your key again",
	rate_limited = "Too many requests — wait a moment and try again",
	cooldown = "Free key cooldown — try again in %s",
	not_configured = "Server is missing configuration (LOOTLINK_URL)",
	payload_missing = "Script has not been uploaded to the server yet",
	network_error = "Cannot reach the server — check your internet and try again",
	bad_response = "Unexpected response from the server",
	claim_expired = "Claim link expired — get a free key again",
	not_found = "Not found",
	server_error = "Server error — please try again",
	api_not_configured = "Worker URL is not configured in loader.lua",
}

local function fmtDuration(sec)
	sec = math.max(0, math.floor(tonumber(sec) or 0))
	local m = math.floor(sec / 60)
	local s = sec % 60
	if m >= 60 then
		local h = math.floor(m / 60)
		return string.format("%dh %dm", h, m % 60)
	end
	if m > 0 then
		return string.format("%dm %ds", m, s)
	end
	return string.format("%ds", s)
end

local function describeError(err)
	if type(err) ~= "table" then
		return MESSAGES.network_error
	end
	local code = tostring(err.error or "network_error")
	local msg = MESSAGES[code]
	if not msg then
		if string.sub(code, 1, 5) == "http_" then
			msg = "Server response error (HTTP " .. string.sub(code, 6) .. ")"
		else
			msg = "Error: " .. code
		end
	end
	local retry = tonumber(err.retry_after)
	if code == "cooldown" and retry then
		return string.format(msg, fmtDuration(retry))
	end
	if code == "rate_limited" and retry then
		return msg .. " (" .. fmtDuration(retry) .. ")"
	end
	return msg
end

-- ---------------------------------------------------------------- HWID / local storage

local DIR = "ItaiDex"
local HAS_FS = (type(writefile) == "function" and type(readfile) == "function")

local function ensureDir()
	if type(isfolder) == "function" and type(makefolder) == "function" then
		local ok, exists = pcall(isfolder, DIR)
		if not ok or not exists then
			pcall(makefolder, DIR)
		end
	end
end

local function fsRead(name)
	if not HAS_FS then return nil end
	local ok, data = pcall(readfile, DIR .. "/" .. name)
	if ok and type(data) == "string" then
		return data
	end
	return nil
end

local function fsWrite(name, value)
	if not HAS_FS then return false end
	ensureDir()
	local ok = pcall(writefile, DIR .. "/" .. name, tostring(value or ""))
	return ok
end

local function getHwid()
	if State.hwid then
		return State.hwid
	end
	local v = nil

	-- 1) executor-provided stable HWID
	local fn = gethwid or get_hwid or getHWID
	if type(fn) == "function" then
		local ok, res = pcall(fn)
		if ok and (type(res) == "string" or type(res) == "number") and #tostring(res) >= 8 then
			v = tostring(res)
		end
	end

	-- 2) persisted value (covers executors without gethwid)
	local saved = fsRead("hwid.txt")
	if (not v or #v < 8) and saved and #saved >= 8 then
		v = saved
	end

	-- 3) Roblox analytics client id
	if not v or #v < 8 then
		local ok, svc = pcall(function()
			return game:GetService("RbxAnalyticsService")
		end)
		if ok and svc then
			local ok2, res = pcall(function()
				return svc:GetClientId()
			end)
			if ok2 and type(res) == "string" and #res >= 8 then
				v = "rba:" .. res
			end
		end
	end

	-- 4) fresh GUID (executors without gethwid and without disk access)
	if not v or #v < 8 then
		v = "guid:" .. HttpService:GenerateGUID(false)
	end

	v = string.sub(tostring(v), 1, 200)
	if saved ~= v then
		fsWrite("hwid.txt", v)
	end
	State.hwid = v
	return v
end

local function sessionTable()
	local s = GENV.__ITAIDEX_SESSION
	if type(s) ~= "table" then
		s = {}
		GENV.__ITAIDEX_SESSION = s
	end
	return s
end

local function saveSession(ticket, key, keyExpiresAt)
	local s = sessionTable()
	s.ticket = ticket
	s.key = key
	s.key_expires_at = keyExpiresAt
	if ticket then fsWrite("ticket.txt", ticket) end
	if key then fsWrite("key.txt", key) end
	if keyExpiresAt then fsWrite("key_exp.txt", tostring(keyExpiresAt)) end
end

local function clearTicket()
	local s = sessionTable()
	s.ticket = nil
	fsWrite("ticket.txt", "")
end

local function loadStored()
	local s = sessionTable()

	local ticket = s.ticket
	if type(ticket) ~= "string" or #ticket ~= 32 then
		ticket = fsRead("ticket.txt")
	end
	if type(ticket) ~= "string" or #ticket ~= 32 then
		ticket = nil
	end

	local key = s.key
	if type(key) ~= "string" or key == "" then
		key = fsRead("key.txt")
	end
	if type(key) == "string" then
		key = key:match("^%s*(.-)%s*$")
		if key == "" then key = nil end
	else
		key = nil
	end

	local keyExp = tonumber(s.key_expires_at) or tonumber(fsRead("key_exp.txt") or "")
	return ticket, key, keyExp
end

-- ---------------------------------------------------------------- HTTP

local function jsonEncode(tbl)
	local ok, res = pcall(function()
		return HttpService:JSONEncode(tbl)
	end)
	if ok and type(res) == "string" then
		return res
	end
	return "{}"
end

local function jsonDecode(str)
	if type(str) ~= "string" or str == "" then
		return nil
	end
	local ok, res = pcall(function()
		return HttpService:JSONDecode(str)
	end)
	if ok and type(res) == "table" then
		return res
	end
	return nil
end

local function getRequestFn()
	if type(request) == "function" then return request end
	if type(http_request) == "function" then return http_request end
	if type(syn) == "table" and type(syn.request) == "function" then return syn.request end
	if type(http) == "table" and type(http.request) == "function" then return http.request end
	return nil
end

local function encodeQuery(tbl)
	local parts = {}
	if type(tbl) == "table" then
		for k, v in pairs(tbl) do
			if type(v) == "string" or type(v) == "number" or type(v) == "boolean" then
				parts[#parts + 1] = tostring(k) .. "=" .. HttpService:UrlEncode(tostring(v))
			end
		end
	end
	return table.concat(parts, "&")
end

-- perform(method, path, payload, wantRaw) -> code, dataOrBody, rawBody, err
local function perform(method, path, payload, wantRaw)
	local url = API .. path
	local reqFn = getRequestFn()
	local code, body, err = 0, nil, nil

	if reqFn then
		local opts = {
			Url = url,
			Method = method,
			Headers = {
				["Content-Type"] = "application/json",
				["Accept"] = "application/json, text/plain",
			},
		}
		if method ~= "GET" and payload then
			opts.Body = jsonEncode(payload)
		end
		local ok, res = pcall(reqFn, opts)
		if ok and type(res) == "table" then
			code = tonumber(res.StatusCode or res.status or res.status_code or res.Status or res.statusCode) or 0
			body = res.Body or res.body or res.body_string
			if type(body) ~= "string" then
				body = body ~= nil and tostring(body) or ""
			end
		elseif ok and type(res) == "string" then
			code, body = 200, res
		else
			err = ok and ("unexpected response: " .. type(res)) or tostring(res)
		end
	end

	-- Fallback for executors without request(): GET (or query-encoded payload) via game:HttpGet.
	-- The Worker accepts GET for start/claim/redeem/heartbeat as well.
	if (not reqFn) or (code == 0 and method == "GET") then
		local q = encodeQuery(payload)
		local full = url
		if q ~= "" then
			full = full .. (full:find("?", 1, true) and "&" or "?") .. q
		end
		local ok, res = pcall(function()
			return game:HttpGet(full)
		end)
		if ok and type(res) == "string" then
			code, body, err = 200, res, nil
		else
			err = tostring(res)
		end
	end

	if type(body) ~= "string" then
		body = ""
	end

	if code == 0 then
		return 0, nil, body, err or "network_error"
	end
	if wantRaw then
		return code, body, body, nil
	end
	local data = jsonDecode(body)
	if data then
		return code, data, body, nil
	end
	return code, nil, body, err
end

local function apiCall(method, path, payload)
	local code, data, raw, err = perform(method, path, payload, false)
	if code == 0 then
		return nil, { error = "network_error", _detail = err }, 0
	end
	if type(data) ~= "table" then
		if code >= 200 and code < 300 then
			return { ok = true }, nil, code
		end
		return nil, { error = "http_" .. tostring(code), _raw = raw }, code
	end
	if code >= 200 and code < 300 and data.ok ~= false then
		return data, nil, code
	end
	return nil, data, code
end

local function apiPost(path, payload)
	return apiCall("POST", path, payload)
end

local function apiGet(path, params)
	local q = encodeQuery(params)
	if q ~= "" then
		path = path .. (path:find("?", 1, true) and "&" or "?") .. q
	end
	return apiCall("GET", path, nil)
end

local function fetchAsset(kind, ticket)
	local path = "/v1/" .. kind .. "?ticket=" .. HttpService:UrlEncode(ticket) .. "&v=" .. tostring(math.floor(tick()))
	local code, body, _, _ = perform("GET", path, nil, true)
	if code == 200 and type(body) == "string" and #body > 0 then
		return body, nil
	end
	local parsed = type(body) == "string" and jsonDecode(body) or nil
	if parsed and type(parsed.error) == "string" then
		return nil, parsed.error
	end
	if code == 0 then
		return nil, "network_error"
	end
	return nil, "http_" .. tostring(code)
end

-- ---------------------------------------------------------------- helpers: clipboard / links / keys

local function copyText(value)
	if type(setclipboard) == "function" then
		pcall(setclipboard, value)
	end
end

local function openUrl(url)
	copyText(url)
	if type(openbrowser) == "function" then
		pcall(openbrowser, url)
	end
	if type(openBrowser) == "function" then
		pcall(openBrowser, url)
	end
	print("[ItaiDex] ad link (copied to clipboard): " .. url)
end

local function normalizeKeyInput(raw)
	local s = tostring(raw or ""):upper():gsub("%s+", "")
	if not s:find("-", 1, true) and #s == 15 and string.sub(s, 1, 3) == "IDX" then
		s = "IDX-" .. string.sub(s, 4, 7) .. "-" .. string.sub(s, 8, 11) .. "-" .. string.sub(s, 12, 15)
	end
	return s
end

local function looksLikeKey(s)
	return s:match("^IDX%-[A-Z0-9]+%-[A-Z0-9]+%-[A-Z0-9]+$") ~= nil
end

local function isFatalKeyError(code)
	return code == "key_expired"
		or code == "expired"
		or code == "banned"
		or code == "revoked"
		or code == "hwid_mismatch"
		or code == "invalid_key"
end

-- ---------------------------------------------------------------- heartbeat / kill switch

-- Point the payload at the ticket-gated UI endpoint on our Worker.
applyUiUrl = function(ticket)
	local uiUrl = API .. "/v1/ui?ticket=" .. ticket .. "&v=" .. tostring(math.floor(tick()))
	GENV.KROZ_ABA_UI_LIB = nil
	GENV.KROZ_ABA_UI_URL = uiUrl
	GENV.KROZ_NEXTGEN_UI_URL = uiUrl
	-- fallback inside payload is <KROZ_WEB_URL>/scripts/aba-ui.lua; the "#" keeps
	-- the whole suffix in the URL fragment so it still resolves to our ticket-gated /v1/ui
	-- and never reaches the old author's default host.
	GENV.KROZ_WEB_URL = uiUrl .. "#"
	return uiUrl
end

killForError = function(code, gen)
	if gen and State.heartbeatGen ~= gen then
		return
	end
	State.heartbeatGen = State.heartbeatGen + 1 -- stop current heartbeat loop
	State.heartbeatTicket = nil
	State.ticket = nil
	clearTicket()
	killAbaGuis()

	local gate = showGate()
	if gate then
		gate.setOpen(true) -- reopen the card if the user had closed it
		gate.status(describeError({ error = code }), COL.danger)
		gate.verifyEnabled(true)
		gate.adMode("enabled")
		if State.key then gate.setKey(State.key) end
	end
end

startHeartbeat = function(initialTicket)
	State.heartbeatGen = State.heartbeatGen + 1
	local gen = State.heartbeatGen
	State.heartbeatTicket = initialTicket

	task.spawn(function()
		while State.heartbeatGen == gen do
			task.wait(CONFIG.HEARTBEAT_SEC)
			if State.heartbeatGen ~= gen then break end

			local ticket = State.heartbeatTicket or initialTicket
			local data, err = apiPost("/v1/heartbeat", { ticket = ticket })
			if not data then
				local code = (err and err.error) or "network_error"

				if code == "session_expired" or code == "invalid_ticket" then
					-- ticket aged out: silently re-redeem the saved key
					local savedKey = State.key
					if not savedKey then
						local _, k = loadStored()
						savedKey = k
					end
					if savedKey then
						local r, rerr = apiPost("/v1/redeem", { key = savedKey, hwid = State.hwid })
						if r and r.ticket then
							State.ticket = r.ticket
							State.heartbeatTicket = r.ticket
							State.keyExpiresAt = r.key_expires_at
							saveSession(r.ticket, savedKey, r.key_expires_at)
							applyUiUrl(r.ticket)
						else
							local rc = (rerr and rerr.error) or "network_error"
							if isFatalKeyError(rc) then
								killForError(rc, gen)
								break
							end
						end
					else
						killForError(code, gen)
						break
					end
				elseif isFatalKeyError(code) then
					killForError(code, gen)
					break
				end
				-- network_error / server_error / http_5xx / rate_limited: transient, retry next cycle
			end
		end
	end)
end

-- ---------------------------------------------------------------- load / key submit / ad flow

finishLoad = function(ticket)
	uiStatus("Loading script...", COL.accentSoft)
	local src, ferr = fetchAsset("script", ticket)
	if not src then
		if ferr == "session_expired" or ferr == "invalid_ticket" then
			return false, "session", ferr
		end
		return false, "error", describeError({ error = ferr })
	end

	local chunk, cerr = loadstring(src, "ItaiDexAba")
	if not chunk then
		warn("[ItaiDex] payload failed to compile: " .. tostring(cerr))
		return false, "error", "Script loaded but failed to start — contact an admin"
	end

	-- everything is ready: close the gate, clear old ItaiDex windows, load payload
	destroyGate()
	killAbaGuis()

	applyUiUrl(ticket)

	State.loaded = true
	startHeartbeat(ticket)

	local ok, runErr = xpcall(chunk, function(e)
		return tostring(e) .. "\n" .. debug.traceback("", 2)
	end)
	if not ok then
		warn("[ItaiDex] stopped with an error: " .. tostring(runErr))
	end
	return true
end

handleKey = function(raw, fromStored)
	if State.busy then return end
	if not API_READY then
		uiStatus(MESSAGES.api_not_configured, COL.danger)
		uiVerify(false)
		uiAd("hidden")
		return
	end

	local keyStr = normalizeKeyInput(raw)
	if keyStr == "" then
		uiStatus("Enter a key before pressing Verify", COL.warn)
		return
	end
	if not looksLikeKey(keyStr) then
		uiStatus("Invalid key format. Example: IDX-AB12-CD34-EF56", COL.warn)
		return
	end

	State.busy = true
	State.flow = State.flow + 1 -- cancel any running ad poll
	State.pendingUrl = nil
	State.pendingPuid = nil

	uiVerify(false)
	uiAd("disabled", "Checking...")
	uiStatus("Verifying key...", COL.accentSoft)

	local data, err = apiPost("/v1/redeem", { key = keyStr, hwid = State.hwid or getHwid() })
	if not data then
		State.busy = false
		uiVerify(true)
		uiAd("enabled")
		uiOpen()
		uiStatus(describeError(err), COL.danger)
		return
	end

	State.key = keyStr
	State.ticket = data.ticket
	State.keyExpiresAt = data.key_expires_at
	saveSession(data.ticket, keyStr, data.key_expires_at)

	local ok, kind, msg = finishLoad(data.ticket)
	State.busy = false
	if not ok then
		if kind == "session" and not fromStored then
			-- ticket expired between redeem and fetch: one retry with the same key
			return handleKey(keyStr, true)
		end
		uiVerify(true)
		uiAd("enabled")
		uiOpen()
		if kind == "session" then
			uiStatus(describeError({ error = msg }), COL.danger)
		else
			uiStatus(msg or MESSAGES.network_error, COL.danger)
		end
	end
end

startFreeFlow = function()
	if not API_READY then
		uiStatus(MESSAGES.api_not_configured, COL.danger)
		uiAd("hidden")
		return
	end

	State.busy = true
	State.flow = State.flow + 1
	local myFlow = State.flow
	State.pendingUrl = nil
	State.pendingPuid = nil

	uiVerify(false)
	uiAd("disabled", "Creating link...")
	uiStatus("Creating key link...", COL.accentSoft)

	local data, err = apiPost("/v1/start", { hwid = State.hwid or getHwid() })
	if not data then
		State.busy = false
		uiVerify(true)
		uiAd("enabled")
		uiOpen()
		uiStatus(describeError(err), COL.danger)
		return
	end

	local puid = data.puid
	local url = data.url
	State.pendingUrl = url
	State.pendingPuid = puid
	openUrl(url)

	uiAd("enabled", "Copy Key Link")
	uiStatus("Finish the ad in your browser (link copied)", COL.accentSoft)

	local started = tick()
	local expiresIn = tonumber(data.expires_in) or 600
	local maxWait = math.min(expiresIn, CONFIG.CLAIM_TIMEOUT)
	local fails = 0

	while State.flow == myFlow do
		task.wait(CONFIG.POLL_SEC)
		if State.flow ~= myFlow then return end

		local cdata, cerr = apiGet("/v1/claim", { puid = puid, hwid = State.hwid })
		if cdata then
			fails = 0
			if cdata.status == "claimed" and type(cdata.key) == "string" then
				State.pendingUrl = nil
				State.pendingPuid = nil
				State.busy = false
				uiAd("disabled", "Verifying key...")
				uiSetKey(cdata.key)
				handleKey(cdata.key, true)
				return
			end
			local remain = math.max(0, maxWait - (tick() - started))
			uiStatus(
				"Waiting for ad confirmation... time left "
					.. fmtDuration(remain)
					.. "\nIf the browser did not open, press “Copy Key Link”",
				COL.accentSoft
			)
		else
			local code = (cerr and cerr.error) or "network_error"
			if code == "claim_expired" or code == "expired" then
				State.pendingUrl = nil
				State.pendingPuid = nil
				State.busy = false
				uiVerify(true)
				uiAd("enabled")
				uiOpen()
				uiStatus(MESSAGES.claim_expired, COL.warn)
				return
			elseif code == "network_error" or code == "server_error" then
				fails = fails + 1
				if fails >= CONFIG.POLL_MAX_FAIL then
					State.pendingUrl = nil
					State.pendingPuid = nil
					State.busy = false
					uiVerify(true)
					uiAd("enabled")
					uiOpen()
					uiStatus(MESSAGES.network_error, COL.danger)
					return
				end
			else
				State.pendingUrl = nil
				State.pendingPuid = nil
				State.busy = false
				uiVerify(true)
				uiAd("enabled")
				uiOpen()
				uiStatus(describeError(cerr), COL.danger)
				return
			end
		end

		if (tick() - started) >= maxWait + 15 then
			State.pendingUrl = nil
			State.pendingPuid = nil
			State.busy = false
			uiVerify(true)
			uiAd("enabled")
			uiOpen()
			uiStatus("Ad wait timed out — press Get Free Key to create a new link", COL.warn)
			return
		end
	end
end

-- ---------------------------------------------------------------- gate button callbacks

onVerify = function()
	if State.busy then return end
	local gate = State.gate
	if not gate then return end
	handleKey(gate.getKey(), false)
end

onAd = function()
	if State.pendingUrl then
		copyText(State.pendingUrl)
		uiStatus("Link copied — finish the ad in your browser", COL.accentSoft)
		return
	end
	if State.busy then return end
	startFreeFlow()
end

-- ---------------------------------------------------------------- bootstrap

bootstrap = function()
	State.hwid = getHwid()
	local gate = showGate()
	if gate then
		gate.verifyEnabled(false)
		gate.adMode("disabled", "Checking...")
		gate.status("Checking session...", COL.accentSoft)
	end

	local ticket, savedKey, keyExp = loadStored()
	if savedKey then
		uiSetKey(savedKey)
	end

	if not API_READY then
		uiStatus(MESSAGES.api_not_configured, COL.danger)
		uiAd("hidden")
		return
	end

	if ticket then
		local data, err = apiPost("/v1/heartbeat", { ticket = ticket })
		if data then
			State.ticket = ticket
			State.key = savedKey
			State.keyExpiresAt = data.key_expires_at or keyExp

			local ok, kind, msg = finishLoad(ticket)
			if ok then return end

			uiVerify(true)
			uiAd("enabled")
			if kind == "session" then
				clearTicket()
				if savedKey then
					return handleKey(savedKey, true)
				end
				uiStatus(describeError({ error = msg }), COL.danger)
			else
				uiStatus(msg or MESSAGES.network_error, COL.danger)
			end
			return
		end

		local code = (err and err.error) or "network_error"
		if code == "session_expired" or code == "invalid_ticket" then
			clearTicket()
			if savedKey then
				return handleKey(savedKey, true)
			end
			uiStatus("Session expired — enter a key or get a free key below", COL.warn)
			uiVerify(true)
			uiAd("enabled")
			return
		end

		if code == "network_error" or code == "server_error" or code == "rate_limited" then
			uiStatus(describeError(err), COL.danger)
			uiVerify(true)
			uiAd("enabled")
			return
		end

		-- key_expired / banned / revoked / hwid_mismatch / ...
		clearTicket()
		uiStatus(describeError(err), COL.danger)
		uiVerify(true)
		uiAd("enabled")
		return
	end

	-- no stored ticket
	uiVerify(true)
	uiAd("enabled")
	if savedKey then
		return handleKey(savedKey, true)
	end

	if CONFIG.DEV_MODE then
		uiStatus("Test mode: enter a key from /v1/admin/keys (no ad needed)", COL.sub)
	else
		uiStatus("Enter a key, or press “Get Free Key (Watch Ad)” below", COL.sub)
	end
end

bootstrap()
