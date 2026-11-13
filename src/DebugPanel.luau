--!strict
--[[
	DebugPanel - an in-game overlay that shows the state of every Thread
	service and the network traffic flowing through Channel.

	Server (optional, lets authorized clients see server-side state):

		Thread.DebugPanel.Serve({
			Authorize = function(player)
				return game:GetService("RunService"):IsStudio()
					or player.UserId == game.CreatorId
			end,
		})

	Client:

		Thread.DebugPanel.Mount({ ToggleKey = Enum.KeyCode.F4 })

	Without Serve() the panel still shows client-side services and traffic,
	plus the list of server services that published their ready marker.
]]

const RunService = game:GetService("RunService")
const Players = game:GetService("Players")
const UserInputService = game:GetService("UserInputService")

const Monitor = require(script.Parent.Monitor)
const Channel = require(script.Parent.Channel)
const Metadata = require(script.Parent.Generated.Metadata)

const DebugPanel = {}

const ENDPOINT_NAME = "ThreadDebug"
const MIN_REQUEST_INTERVAL = 0.25
const SERVER_RECENT_LIMIT = 60
const SERVER_REMOTE_LIMIT = 60
const CLIENT_RECENT_LIMIT = 60

export type ServeOptions = {
	Authorize: ((player: Player) -> boolean)?,
	RecordTraffic: boolean?,
}

export type MountOptions = {
	ToggleKey: Enum.KeyCode?,
	Visible: boolean?,
	RefreshInterval: number?,
	RecordTraffic: boolean?,
	View: ("Services" | "Network")?,
	Realm: ("Client" | "Server")?,
}

--------------------------------------------------
-- Server endpoint
--------------------------------------------------

local endpoint: RemoteFunction? = nil

-- The endpoint is created directly (not through Channel) so polling the panel
-- never shows up in the traffic it is displaying.
function DebugPanel.Serve(options: ServeOptions?): RemoteFunction
	assert(RunService:IsServer(), "Thread.DebugPanel.Serve is server-only")
	assert(options == nil or type(options) == "table", "Thread.DebugPanel.Serve: options must be a table")
	local opts: ServeOptions = options or {}
	assert(
		opts.Authorize == nil or type(opts.Authorize) == "function",
		"Thread.DebugPanel.Serve: Authorize must be a function"
	)
	if endpoint and endpoint.Parent then
		return endpoint
	end

	if opts.RecordTraffic ~= false then
		Monitor.Enable()
	end

	local authorize = opts.Authorize or function(_player: Player): boolean
		return RunService:IsStudio()
	end

	local lastRequest: { [Player]: number } = {}
	Players.PlayerRemoving:Connect(function(player)
		lastRequest[player] = nil
	end)

	local remote = Instance.new("RemoteFunction")
	remote.Name = ENDPOINT_NAME
	remote.OnServerInvoke = function(player: Player, action: any)
		local ok, allowed = pcall(authorize, player)
		if not ok or allowed ~= true then
			return { Ok = false, Reason = "DENIED" }
		end
		local now = os.clock()
		local previous = lastRequest[player]
		if previous and now - previous < MIN_REQUEST_INTERVAL then
			return { Ok = false, Reason = "RATE_LIMITED" }
		end
		lastRequest[player] = now
		if action == "ResetTraffic" then
			Monitor.ResetTraffic()
		end
		return { Ok = true, Snapshot = Monitor.GetSnapshot(SERVER_RECENT_LIMIT, SERVER_REMOTE_LIMIT) }
	end
	remote.Parent = Channel.Root
	endpoint = remote
	return remote
end

--------------------------------------------------
-- Formatting
--------------------------------------------------

const Colors = table.freeze({
	Background = Color3.fromRGB(21, 23, 28),
	Header = Color3.fromRGB(32, 36, 44),
	Button = Color3.fromRGB(44, 49, 60),
	ButtonActive = Color3.fromRGB(58, 110, 190),
	Border = Color3.fromRGB(60, 66, 80),
	Text = Color3.fromRGB(215, 218, 224),
	Dim = Color3.fromRGB(127, 135, 148),
})

const Hex = table.freeze({
	Text = "#d7dae0",
	Dim = "#7f8794",
	Accent = "#5aa9ff",
	Good = "#4cc38a",
	Warn = "#e5b454",
	Bad = "#f26b6b",
	Info = "#9d8cf0",
})

const StatusHex: { [string]: string } = table.freeze({
	Registered = Hex.Dim,
	Bound = Hex.Info,
	Initializing = Hex.Warn,
	Initialized = Hex.Accent,
	Starting = Hex.Warn,
	Started = Hex.Good,
	Stopping = Hex.Warn,
	Stopped = Hex.Dim,
	Failed = Hex.Bad,
	StopFailed = Hex.Bad,
})

const function Escape(text: string): string
	return (text:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;"))
end

const function Paint(hex: string, text: string): string
	return ('<font color="%s">%s</font>'):format(hex, Escape(text))
end

-- Fixed-width column (the panel uses a monospace font).
const function Col(text: string, width: number): string
	if #text > width - 1 then
		text = text:sub(1, math.max(width - 2, 1)) .. "~"
	end
	return text .. string.rep(" ", width - #text)
end

const function PaintCol(hex: string, text: string, width: number): string
	return Paint(hex, Col(text, width))
end

const function FormatBytes(bytes: number): string
	if bytes < 1024 then
		return ("%d B"):format(bytes)
	elseif bytes < 1024 * 1024 then
		return ("%.1f KB"):format(bytes / 1024)
	end
	return ("%.2f MB"):format(bytes / (1024 * 1024))
end

const function FormatSeconds(seconds: number?): string
	if seconds == nil then
		return "-"
	elseif seconds < 1 then
		return ("%.1fms"):format(seconds * 1000)
	elseif seconds < 60 then
		return ("%.1fs"):format(seconds)
	elseif seconds < 3600 then
		return ("%dm%02ds"):format(seconds // 60, seconds % 60)
	end
	return ("%dh%02dm"):format(seconds // 3600, (seconds % 3600) // 60)
end

const function StatusColor(status: string): string
	if status == "OK" then
		return Hex.Good
	end
	return StatusHex[status] or Hex.Bad
end

const function Matches(filter: string, ...: string): boolean
	if filter == "" then
		return true
	end
	for index = 1, select("#", ...) do
		local value = select(index, ...)
		if value:lower():find(filter, 1, true) then
			return true
		end
	end
	return false
end

--------------------------------------------------
-- View rendering (pure: snapshot -> rich-text lines)
--------------------------------------------------

type RateState = { Clock: number, Totals: Monitor.Totals, Rates: { [string]: number } }

const function UpdateRates(previous: RateState?, snapshot: Monitor.Snapshot): RateState
	local rates = { InCount = 0, OutCount = 0, InBytes = 0, OutBytes = 0 }
	if previous then
		local elapsed = snapshot.Clock - previous.Clock
		if elapsed <= 0 then
			return previous
		end
		for key in pairs(rates) do
			local delta = (snapshot.Totals :: any)[key] - (previous.Totals :: any)[key]
			rates[key] = math.max(delta, 0) / elapsed
		end
	end
	return { Clock = snapshot.Clock, Totals = snapshot.Totals, Rates = rates }
end

const function RenderServices(snapshot: Monitor.Snapshot, filter: string, realm: string): { string }
	local lines = {}
	local counts: { [string]: number } = {}
	for _, service in ipairs(snapshot.Services) do
		counts[service.Status] = (counts[service.Status] or 0) + 1
	end
	local failed = (counts.Failed or 0) + (counts.StopFailed or 0)
	table.insert(
		lines,
		("<b>%s</b>  %s  %s  %s"):format(
			Escape(realm),
			Paint(Hex.Text, ("%d services"):format(#snapshot.Services)),
			Paint(Hex.Good, ("%d started"):format(counts.Started or 0)),
			Paint(if failed > 0 then Hex.Bad else Hex.Dim, ("%d failed"):format(failed))
		)
	)
	if #snapshot.Services == 0 then
		table.insert(lines, Paint(Hex.Dim, "No services are registered in this realm."))
		return lines
	end
	table.insert(
		lines,
		Paint(
			Hex.Dim,
			Col("  SERVICE", 26)
				.. Col("STATUS", 14)
				.. Col("FOR", 8)
				.. Col("INIT", 9)
				.. Col("START", 9)
				.. "DEPENDS ON"
		)
	)
	for _, service in ipairs(snapshot.Services) do
		if not Matches(filter, service.Name, service.Status) then
			continue
		end
		local color = StatusHex[service.Status] or Hex.Text
		local name = service.Name .. (if service.Critical then " *" else "")
		table.insert(
			lines,
			Paint(color, "● ")
				.. PaintCol(Hex.Text, name, 24)
				.. PaintCol(color, service.Status, 14)
				.. PaintCol(Hex.Dim, FormatSeconds(snapshot.Clock - service.Since), 8)
				.. PaintCol(Hex.Dim, FormatSeconds(service.Timings.ThreadInit), 9)
				.. PaintCol(Hex.Dim, FormatSeconds(service.Timings.ThreadStart), 9)
				.. Paint(Hex.Dim, if #service.Dependencies > 0 then table.concat(service.Dependencies, ", ") else "-")
		)
		if service.Error and (service.Status == "Failed" or service.Status == "StopFailed") then
			local message = service.Error
			if #message > 400 then
				message = message:sub(1, 400) .. "..."
			end
			table.insert(lines, "    " .. Paint(Hex.Bad, message))
		end
	end
	table.insert(lines, Paint(Hex.Dim, "* critical service"))
	return lines
end

const function RenderNetwork(snapshot: Monitor.Snapshot, rates: RateState?, filter: string, realm: string): { string }
	local lines = {}
	local totals = snapshot.Totals
	local r = if rates then rates.Rates else { InCount = 0, OutCount = 0, InBytes = 0, OutBytes = 0 }

	if not snapshot.Recording then
		table.insert(lines, Paint(Hex.Warn, ("Traffic recording is off in the %s realm."):format(realm:lower())))
	end
	table.insert(
		lines,
		Paint(Hex.Good, "IN   ")
			.. PaintCol(Hex.Text, ("%.1f msg/s"):format(r.InCount), 13)
			.. PaintCol(Hex.Text, FormatBytes(r.InBytes) .. "/s", 13)
			.. Paint(Hex.Dim, ("total %d · %s"):format(totals.InCount, FormatBytes(totals.InBytes)))
	)
	table.insert(
		lines,
		Paint(Hex.Accent, "OUT  ")
			.. PaintCol(Hex.Text, ("%.1f msg/s"):format(r.OutCount), 13)
			.. PaintCol(Hex.Text, FormatBytes(r.OutBytes) .. "/s", 13)
			.. Paint(Hex.Dim, ("total %d · %s"):format(totals.OutCount, FormatBytes(totals.OutBytes)))
	)
	table.insert(
		lines,
		Paint(if totals.Errors > 0 then Hex.Bad else Hex.Dim, Col(("ERRORS %d"):format(totals.Errors), 31))
			.. Paint(Hex.Dim, "recording for " .. FormatSeconds(snapshot.RecordingFor))
	)

	table.insert(lines, "")
	table.insert(lines, "<b>Remotes</b>")
	table.insert(
		lines,
		Paint(
			Hex.Dim,
			Col("REMOTE", 30)
				.. Col("KIND", 9)
				.. Col("IN", 7)
				.. Col("OUT", 7)
				.. Col("BYTES", 10)
				.. Col("ERR", 5)
				.. Col("AVG", 9)
				.. "LAST"
		)
	)
	local shown = 0
	for _, stats in ipairs(snapshot.Remotes) do
		if not Matches(filter, stats.Service, stats.Remote, stats.Kind, stats.LastStatus) then
			continue
		end
		shown += 1
		local average = if stats.TimedCount > 0 then stats.TotalDuration / stats.TimedCount else nil
		table.insert(
			lines,
			PaintCol(Hex.Text, stats.Service .. "." .. stats.Remote, 30)
				.. PaintCol(Hex.Dim, stats.Kind, 9)
				.. PaintCol(Hex.Good, tostring(stats.InCount), 7)
				.. PaintCol(Hex.Accent, tostring(stats.OutCount), 7)
				.. PaintCol(Hex.Text, FormatBytes(stats.InBytes + stats.OutBytes), 10)
				.. PaintCol(if stats.Errors > 0 then Hex.Bad else Hex.Dim, tostring(stats.Errors), 5)
				.. PaintCol(Hex.Dim, FormatSeconds(average), 9)
				.. Paint(StatusColor(stats.LastStatus), stats.LastStatus)
		)
	end
	if shown == 0 then
		table.insert(lines, Paint(Hex.Dim, "No traffic recorded yet."))
	end

	table.insert(lines, "")
	table.insert(lines, "<b>Recent</b>  " .. Paint(Hex.Dim, "← in   → out   ! rejected by a handler"))
	table.insert(
		lines,
		Paint(
			Hex.Dim,
			Col("AGE", 8)
				.. "  "
				.. Col("REMOTE", 30)
				.. Col("KIND", 9)
				.. Col("BYTES", 10)
				.. Col("TIME", 9)
				.. Col("STATUS", 20)
				.. "PLAYER"
		)
	)
	shown = 0
	for _, entry in ipairs(snapshot.Recent) do
		if not Matches(filter, entry.Service, entry.Remote, entry.Kind, entry.Status, entry.Player or "") then
			continue
		end
		shown += 1
		local arrow = if entry.Annotation
			then Paint(Hex.Bad, "! ")
			elseif entry.Direction == "In" then Paint(Hex.Good, "← ")
			else Paint(Hex.Accent, "→ ")
		local bytes = FormatBytes(entry.Bytes)
		if entry.ResponseBytes and entry.ResponseBytes > 0 then
			bytes ..= "+" .. FormatBytes(entry.ResponseBytes)
		end
		local who = entry.Player
			or (if entry.Targets and entry.Targets > 1 then ("%d players"):format(entry.Targets) else "")
		table.insert(
			lines,
			PaintCol(Hex.Dim, "-" .. FormatSeconds(snapshot.Clock - entry.Time), 8)
				.. arrow
				.. PaintCol(Hex.Text, entry.Service .. "." .. entry.Remote, 30)
				.. PaintCol(Hex.Dim, entry.Kind, 9)
				.. PaintCol(Hex.Text, if entry.Annotation then "" else bytes, 10)
				.. PaintCol(Hex.Dim, if entry.Duration then FormatSeconds(entry.Duration) else "", 9)
				.. PaintCol(StatusColor(entry.Status), entry.Status, 20)
				.. Paint(Hex.Dim, who)
		)
	end
	if shown == 0 then
		table.insert(lines, Paint(Hex.Dim, "Nothing yet."))
	end
	return lines
end

-- Exposed for tests and for custom panels.
DebugPanel.RenderServices = RenderServices
DebugPanel.RenderNetwork = RenderNetwork

--------------------------------------------------
-- Client UI
--------------------------------------------------

type Controller = {
	Show: () -> (),
	Hide: () -> (),
	Toggle: () -> (),
	IsVisible: () -> boolean,
	Destroy: () -> (),
}

local mounted: Controller? = nil

const function Create(className: string, props: { [string]: any }, children: { Instance }?): any
	local instance = Instance.new(className :: any)
	for key, value in pairs(props) do
		if key ~= "Parent" then
			(instance :: any)[key] = value
		end
	end
	for _, child in ipairs(children or {}) do
		child.Parent = instance
	end
	if props.Parent then
		instance.Parent = props.Parent
	end
	return instance
end

const function Corner(radius: number): UICorner
	return Create("UICorner", { CornerRadius = UDim.new(0, radius) })
end

const function Padding(px: number): UIPadding
	return Create("UIPadding", {
		PaddingLeft = UDim.new(0, px),
		PaddingRight = UDim.new(0, px),
		PaddingTop = UDim.new(0, px),
		PaddingBottom = UDim.new(0, px),
	})
end

function DebugPanel.Mount(options: MountOptions?): Controller
	assert(RunService:IsClient(), "Thread.DebugPanel.Mount is client-only")
	assert(options == nil or type(options) == "table", "Thread.DebugPanel.Mount: options must be a table")
	if mounted then
		return mounted
	end
	local opts: MountOptions = options or {}
	local toggleKey = opts.ToggleKey or Enum.KeyCode.F4
	local refreshInterval = math.max(opts.RefreshInterval or 0.5, 0.1)
	if opts.RecordTraffic ~= false then
		Monitor.Enable()
	end

	local player = Players.LocalPlayer
	assert(player, "Thread.DebugPanel.Mount requires a LocalPlayer")
	local playerGui = player:WaitForChild("PlayerGui")

	local state = {
		Visible = opts.Visible == true,
		Realm = opts.Realm or "Client",
		View = opts.View or "Services",
		Paused = false,
		Filter = "",
		ServerSnapshot = nil :: Monitor.Snapshot?,
		ServerStatus = "Waiting for server...",
		ServerFetching = false,
		ServerFetchedAt = -math.huge,
		Rates = {} :: { [string]: RateState },
		Destroyed = false,
	}
	local connections: { RBXScriptConnection } = {}

	-- Layout ----------------------------------------------------------

	local gui = Create("ScreenGui", {
		Name = "ThreadDebugPanel",
		ResetOnSpawn = false,
		DisplayOrder = 1000,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Enabled = state.Visible,
	})

	local window = Create("Frame", {
		Name = "Window",
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -12, 0, 48),
		Size = UDim2.fromOffset(680, 460),
		BackgroundColor3 = Colors.Background,
		BackgroundTransparency = 0.04,
		BorderSizePixel = 0,
		Active = true,
		Parent = gui,
	}, {
		Corner(8),
		Create("UIStroke", { Color = Colors.Border, Thickness = 1 }),
		Create("UISizeConstraint", { MinSize = Vector2.new(320, 220) }),
	})

	-- Keep the window on screen on small (phone) viewports.
	local function fitToViewport()
		local camera = workspace.CurrentCamera
		if not camera then
			return
		end
		local viewport = camera.ViewportSize
		window.Size = UDim2.fromOffset(math.min(680, viewport.X - 24), math.min(460, viewport.Y - 72))
	end
	fitToViewport()
	if workspace.CurrentCamera then
		table.insert(
			connections,
			workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(fitToViewport)
		)
	end

	local titleBar = Create("Frame", {
		Name = "TitleBar",
		Size = UDim2.new(1, 0, 0, 30),
		BackgroundColor3 = Colors.Header,
		BorderSizePixel = 0,
		Active = true,
		Parent = window,
	}, { Corner(8) })
	-- Square off the title bar's bottom corners.
	Create("Frame", {
		Size = UDim2.new(1, 0, 0, 8),
		Position = UDim2.new(0, 0, 1, -8),
		BackgroundColor3 = Colors.Header,
		BorderSizePixel = 0,
		Parent = titleBar,
	})
	Create("TextLabel", {
		Text = ('<b>Thread</b> debug  <font color="%s">v%s · %s to toggle</font>'):format(
			Hex.Dim,
			Escape(tostring(Metadata.Version)),
			Escape(toggleKey.Name)
		),
		RichText = true,
		Font = Enum.Font.GothamMedium,
		TextSize = 13,
		TextColor3 = Colors.Text,
		TextXAlignment = Enum.TextXAlignment.Left,
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(10, 0),
		Size = UDim2.new(1, -200, 1, 0),
		ZIndex = 2,
		Parent = titleBar,
	})

	local function makeButton(parent: Instance, text: string, width: number, onClick: () -> ()): TextButton
		local button = Create("TextButton", {
			Text = text,
			Font = Enum.Font.GothamMedium,
			TextSize = 12,
			TextColor3 = Colors.Text,
			AutoButtonColor = true,
			BackgroundColor3 = Colors.Button,
			BorderSizePixel = 0,
			Size = UDim2.fromOffset(width, 22),
			ZIndex = 2,
			Parent = parent,
		}, { Corner(4) })
		table.insert(connections, button.Activated:Connect(onClick))
		return button
	end

	local titleButtons = Create("Frame", {
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -6, 0.5, 0),
		Size = UDim2.fromOffset(190, 22),
		ZIndex = 2,
		Parent = titleBar,
	}, {
		Create("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			HorizontalAlignment = Enum.HorizontalAlignment.Right,
			Padding = UDim.new(0, 4),
			SortOrder = Enum.SortOrder.LayoutOrder,
		}),
	})

	local toolbar = Create("Frame", {
		Name = "Toolbar",
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(8, 36),
		Size = UDim2.new(1, -16, 0, 22),
		Parent = window,
	}, {
		Create("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			Padding = UDim.new(0, 4),
			SortOrder = Enum.SortOrder.LayoutOrder,
			VerticalAlignment = Enum.VerticalAlignment.Center,
		}),
	})

	local statusLabel = Create("TextLabel", {
		Name = "Status",
		BackgroundTransparency = 1,
		Position = UDim2.new(0, 10, 1, -20),
		Size = UDim2.new(1, -20, 0, 16),
		Font = Enum.Font.Gotham,
		TextSize = 11,
		TextColor3 = Colors.Dim,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Text = "",
		Parent = window,
	})

	local body = Create("ScrollingFrame", {
		Name = "Body",
		Position = UDim2.fromOffset(8, 64),
		Size = UDim2.new(1, -16, 1, -88),
		BackgroundColor3 = Color3.fromRGB(15, 17, 21),
		BorderSizePixel = 0,
		ScrollBarThickness = 6,
		ScrollBarImageColor3 = Colors.Border,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.XY,
		ScrollingDirection = Enum.ScrollingDirection.XY,
		Parent = window,
	}, {
		Corner(6),
		Padding(6),
		Create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 1) }),
	})

	-- Buttons ---------------------------------------------------------

	local render: () -> ()
	local fetchServer: (action: string?) -> ()
	local tabButtons: { [string]: TextButton } = {}

	local function refreshTabs()
		for key, button in pairs(tabButtons) do
			local selected = key == state.Realm or key == state.View
			button.BackgroundColor3 = if selected then Colors.ButtonActive else Colors.Button
		end
	end

	local pauseButton: TextButton
	pauseButton = makeButton(titleButtons, "Pause", 54, function()
		state.Paused = not state.Paused
		pauseButton.Text = if state.Paused then "Resume" else "Pause"
		render()
	end)
	pauseButton.LayoutOrder = 1
	makeButton(titleButtons, "Clear", 50, function()
		if state.Realm == "Server" then
			fetchServer("ResetTraffic")
		else
			Monitor.ResetTraffic()
		end
		state.Rates[state.Realm] = nil
		render()
	end).LayoutOrder =
		2
	makeButton(titleButtons, "X", 24, function()
		gui.Enabled = false
		state.Visible = false
	end).LayoutOrder = 3

	for index, key in ipairs({ "Client", "Server" }) do
		local button = makeButton(toolbar, key, 62, function()
			state.Realm = key
			refreshTabs()
			if key == "Server" then
				fetchServer()
			end
			render()
		end)
		button.LayoutOrder = index
		tabButtons[key] = button
	end
	Create("Frame", { BackgroundTransparency = 1, Size = UDim2.fromOffset(10, 1), LayoutOrder = 3, Parent = toolbar })
	for index, key in ipairs({ "Services", "Network" }) do
		local button = makeButton(toolbar, key, 72, function()
			state.View = key
			refreshTabs()
			render()
		end)
		button.LayoutOrder = 3 + index
		tabButtons[key] = button
	end
	Create("Frame", { BackgroundTransparency = 1, Size = UDim2.fromOffset(10, 1), LayoutOrder = 6, Parent = toolbar })
	local filterBox = Create("TextBox", {
		LayoutOrder = 7,
		PlaceholderText = "Filter...",
		Text = "",
		ClearTextOnFocus = false,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		TextColor3 = Colors.Text,
		PlaceholderColor3 = Colors.Dim,
		TextXAlignment = Enum.TextXAlignment.Left,
		BackgroundColor3 = Colors.Button,
		BorderSizePixel = 0,
		Size = UDim2.fromOffset(160, 22),
		Parent = toolbar,
	}, { Corner(4), Padding(4) })
	table.insert(
		connections,
		filterBox:GetPropertyChangedSignal("Text"):Connect(function()
			state.Filter = filterBox.Text:lower()
			render()
		end)
	)
	refreshTabs()

	-- Dragging --------------------------------------------------------

	local dragInput: InputObject? = nil
	local dragStart = Vector3.zero
	local windowStart = window.Position
	table.insert(
		connections,
		titleBar.InputBegan:Connect(function(input)
			if
				input.UserInputType == Enum.UserInputType.MouseButton1
				or input.UserInputType == Enum.UserInputType.Touch
			then
				dragInput = input
				dragStart = input.Position
				windowStart = window.Position
			end
		end)
	)
	table.insert(
		connections,
		UserInputService.InputChanged:Connect(function(input)
			if not dragInput then
				return
			end
			if
				input.UserInputType == Enum.UserInputType.MouseMovement
				or (input.UserInputType == Enum.UserInputType.Touch and input == dragInput)
			then
				local delta = input.Position - dragStart
				window.Position = UDim2.new(
					windowStart.X.Scale,
					windowStart.X.Offset + delta.X,
					windowStart.Y.Scale,
					windowStart.Y.Offset + delta.Y
				)
			end
		end)
	)
	table.insert(
		connections,
		UserInputService.InputEnded:Connect(function(input)
			if input == dragInput or (dragInput and input.UserInputType == Enum.UserInputType.MouseButton1) then
				dragInput = nil
			end
		end)
	)

	-- Rendering -------------------------------------------------------

	local rows: { TextLabel } = {}

	local function setLines(lines: { string })
		for index, line in ipairs(lines) do
			local row = rows[index]
			if not row then
				row = Create("TextLabel", {
					BackgroundTransparency = 1,
					AutomaticSize = Enum.AutomaticSize.XY,
					Size = UDim2.fromOffset(0, 15),
					Font = Enum.Font.Code,
					TextSize = 12,
					TextColor3 = Colors.Text,
					TextXAlignment = Enum.TextXAlignment.Left,
					RichText = true,
					LayoutOrder = index,
					Parent = body,
				})
				rows[index] = row
			end
			row.Text = if line == "" then " " else line
			row.Visible = true
		end
		for index = #lines + 1, #rows do
			rows[index].Visible = false
		end
	end

	local function readyMarkerLines(): { string }
		local lines = {
			Paint(Hex.Dim, "Server services that published a ready marker (replicated, no authorization needed):"),
		}
		local servicesFolder = Channel.Root:FindFirstChild("Services")
		local names = {}
		if servicesFolder then
			for _, marker in ipairs(servicesFolder:GetChildren()) do
				table.insert(names, marker.Name)
			end
		end
		table.sort(names)
		for _, name in ipairs(names) do
			if Matches(state.Filter, name) then
				table.insert(lines, Paint(Hex.Good, "● ") .. Paint(Hex.Text, name))
			end
		end
		if #names == 0 then
			table.insert(lines, Paint(Hex.Dim, "None yet."))
		end
		return lines
	end

	render = function()
		if state.Destroyed or not state.Visible or state.Paused then
			return
		end
		local snapshot: Monitor.Snapshot? = nil
		local lines: { string }
		if state.Realm == "Client" then
			snapshot = Monitor.GetSnapshot(CLIENT_RECENT_LIMIT)
		else
			snapshot = state.ServerSnapshot
		end

		if snapshot == nil then
			lines = {
				Paint(Hex.Warn, state.ServerStatus),
				Paint(
					Hex.Dim,
					"Server-side state needs Thread.DebugPanel.Serve() on the server and an authorized player."
				),
				"",
			}
			for _, line in ipairs(readyMarkerLines()) do
				table.insert(lines, line)
			end
		elseif state.View == "Services" then
			lines = RenderServices(snapshot, state.Filter, state.Realm)
		else
			lines = RenderNetwork(snapshot, state.Rates[state.Realm], state.Filter, state.Realm)
		end
		setLines(lines)

		local status = if state.Realm == "Client"
			then ("Client · %d players"):format(#Players:GetPlayers())
			else "Server · " .. state.ServerStatus
		if state.Paused then
			status ..= " · paused"
		end
		statusLabel.Text = status
	end

	fetchServer = function(action: string?)
		if state.ServerFetching then
			return
		end
		local remote = Channel.Root:FindFirstChild(ENDPOINT_NAME)
		if not remote or not remote:IsA("RemoteFunction") then
			state.ServerStatus = "Server endpoint not found (Thread.DebugPanel.Serve() was not called)."
			return
		end
		state.ServerFetching = true
		state.ServerFetchedAt = os.clock()
		task.spawn(function()
			local ok, response = pcall(function()
				return (remote :: RemoteFunction):InvokeServer(action)
			end)
			state.ServerFetching = false
			if state.Destroyed then
				return
			end
			if not ok or type(response) ~= "table" then
				state.ServerStatus = "Request failed: " .. tostring(response)
			elseif response.Ok ~= true then
				if response.Reason == "DENIED" then
					state.ServerSnapshot = nil
					state.ServerStatus = "Access denied by the server's Authorize callback."
				end
			else
				local snapshot = response.Snapshot :: Monitor.Snapshot
				if action == "ResetTraffic" then
					state.Rates.Server = nil
				end
				state.Rates.Server = UpdateRates(state.Rates.Server, snapshot)
				state.ServerSnapshot = snapshot
				state.ServerStatus = "live"
			end
			if state.Realm == "Server" then
				render()
			end
		end)
	end

	-- Loop ------------------------------------------------------------

	task.spawn(function()
		while not state.Destroyed do
			if state.Visible and not state.Paused then
				if state.Realm == "Client" then
					state.Rates.Client = UpdateRates(state.Rates.Client, Monitor.GetSnapshot(0, 0))
				elseif os.clock() - state.ServerFetchedAt >= math.max(refreshInterval, 1) then
					fetchServer()
				end
				render()
			end
			task.wait(refreshInterval)
		end
	end)

	local controller: Controller
	controller = {
		Show = function()
			state.Visible = true
			gui.Enabled = true
			if state.Realm == "Server" then
				fetchServer()
			end
			render()
		end,
		Hide = function()
			state.Visible = false
			gui.Enabled = false
		end,
		Toggle = function()
			if state.Visible then
				controller.Hide()
			else
				controller.Show()
			end
		end,
		IsVisible = function()
			return state.Visible
		end,
		Destroy = function()
			state.Destroyed = true
			for _, connection in ipairs(connections) do
				connection:Disconnect()
			end
			gui:Destroy()
			if mounted == controller then
				mounted = nil
			end
		end,
	}

	table.insert(
		connections,
		UserInputService.InputBegan:Connect(function(input, gameProcessed)
			if not gameProcessed and input.KeyCode == toggleKey then
				controller.Toggle()
			end
		end)
	)

	gui.Parent = playerGui
	mounted = controller
	if state.Visible then
		controller.Show()
	end
	return controller
end

function DebugPanel.Toggle()
	if mounted then
		mounted.Toggle()
	end
end

function DebugPanel.Show()
	if mounted then
		mounted.Show()
	end
end

function DebugPanel.Hide()
	if mounted then
		mounted.Hide()
	end
end

function DebugPanel.Unmount()
	if mounted then
		mounted.Destroy()
	end
end

return DebugPanel
