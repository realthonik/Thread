--!strict
--[[
	Monitor - runtime instrumentation for Thread.

	Records two things:

	1. Service lifecycle state (always on - it is a handful of table writes per
	   service, so a debug panel opened late still shows the full history).
	2. Network traffic through Channel (opt-in via Monitor.Enable(), because
	   payload sizes are estimated by walking every argument).

	Everything returned by Monitor.GetSnapshot() is plain data (strings,
	numbers, booleans, arrays) so it can be sent through a RemoteFunction.
]]

const Monitor = {}

Monitor.Enabled = false
Monitor.HistorySize = 250

export type Direction = "In" | "Out"

export type TrafficRecord = {
	Direction: Direction,
	Service: string,
	Remote: string,
	Kind: string,
	Status: string?,
	Bytes: number?,
	ResponseBytes: number?,
	Player: Player?,
	Duration: number?,
	Targets: number?,
	-- An annotation for traffic that was already counted (for example a
	-- handler rejecting a Signal payload). Counted as an error, not a message.
	Annotation: boolean?,
}

export type TrafficEntry = {
	Id: number,
	Time: number,
	Direction: Direction,
	Service: string,
	Remote: string,
	Kind: string,
	Status: string,
	Bytes: number,
	ResponseBytes: number?,
	Player: string?,
	Duration: number?,
	Targets: number?,
	Annotation: boolean,
}

export type RemoteStats = {
	Service: string,
	Remote: string,
	Kind: string,
	InCount: number,
	OutCount: number,
	InBytes: number,
	OutBytes: number,
	Errors: number,
	TimedCount: number,
	TotalDuration: number,
	MaxDuration: number,
	LastStatus: string,
	LastTime: number,
}

export type ServiceState = {
	Name: string,
	Status: string,
	Since: number,
	Error: string?,
	Critical: boolean,
	Dependencies: { string },
	Timings: { [string]: number },
	History: { { Status: string, Time: number } },
}

export type Totals = {
	InCount: number,
	OutCount: number,
	InBytes: number,
	OutBytes: number,
	Errors: number,
}

const OK = "OK"
const MAX_STATUS_HISTORY = 12

const Services: { [string]: ServiceState } = {}
local serviceOrder: { string } = {}
const Remotes: { [string]: RemoteStats } = {}
const History: { TrafficEntry } = {}
local historyHead = 0
local nextId = 0
local enabledAt: number? = nil
const totals: Totals = { InCount = 0, OutCount = 0, InBytes = 0, OutBytes = 0, Errors = 0 }

--------------------------------------------------
-- Control
--------------------------------------------------

function Monitor.Enable()
	if not Monitor.Enabled then
		Monitor.Enabled = true
		enabledAt = os.clock()
	end
end

function Monitor.Disable()
	Monitor.Enabled = false
end

-- Clears recorded traffic. Service states are kept because they describe the
-- current lifecycle, not a time window.
function Monitor.ResetTraffic()
	table.clear(Remotes)
	table.clear(History)
	historyHead = 0
	totals.InCount = 0
	totals.OutCount = 0
	totals.InBytes = 0
	totals.OutBytes = 0
	totals.Errors = 0
	if Monitor.Enabled then
		enabledAt = os.clock()
	end
end

--------------------------------------------------
-- Services
--------------------------------------------------

const function GetServiceState(name: string): ServiceState
	local state = Services[name]
	if not state then
		state = {
			Name = name,
			Status = "Unknown",
			Since = os.clock(),
			Error = nil,
			Critical = false,
			Dependencies = {},
			Timings = {},
			History = {},
		}
		Services[name] = state
	end
	return state
end

function Monitor.RegisterService(name: string, critical: boolean?, dependencies: { string }?)
	local state = GetServiceState(name)
	state.Critical = critical == true
	state.Dependencies = if dependencies then table.clone(dependencies) else {}
end

function Monitor.RemoveService(name: string)
	Services[name] = nil
	local index = table.find(serviceOrder, name)
	if index then
		table.remove(serviceOrder, index)
	end
end

function Monitor.SetServiceOrder(order: { string })
	serviceOrder = table.clone(order)
end

function Monitor.SetServiceStatus(name: string, status: string, err: any?)
	local state = GetServiceState(name)
	local now = os.clock()
	state.Status = status
	state.Since = now
	if err ~= nil then
		state.Error = tostring(err)
	end
	table.insert(state.History, { Status = status, Time = now })
	if #state.History > MAX_STATUS_HISTORY then
		table.remove(state.History, 1)
	end
end

-- Records how long a lifecycle phase (ThreadInit / ThreadStart / ThreadStop)
-- took for a service, in seconds.
function Monitor.SetServiceTiming(name: string, phase: string, seconds: number)
	GetServiceState(name).Timings[phase] = seconds
end

function Monitor.GetServiceState(name: string): ServiceState?
	return Services[name]
end

--------------------------------------------------
-- Traffic
--------------------------------------------------

function Monitor.Record(record: TrafficRecord)
	if not Monitor.Enabled then
		return
	end

	local now = os.clock()
	local status = record.Status or OK
	local bytes = record.Bytes or 0
	local isError = status ~= OK
	local key = record.Service .. "\1" .. record.Remote .. "\1" .. record.Kind

	local stats = Remotes[key]
	if not stats then
		stats = {
			Service = record.Service,
			Remote = record.Remote,
			Kind = record.Kind,
			InCount = 0,
			OutCount = 0,
			InBytes = 0,
			OutBytes = 0,
			Errors = 0,
			TimedCount = 0,
			TotalDuration = 0,
			MaxDuration = 0,
			LastStatus = OK,
			LastTime = now,
		}
		Remotes[key] = stats
	end

	if not record.Annotation then
		-- Messages that carry a response (Methods, Functions) count the reply
		-- bytes in the opposite direction.
		local responseBytes = record.ResponseBytes or 0
		if record.Direction == "In" then
			stats.InCount += 1
			stats.InBytes += bytes
			stats.OutBytes += responseBytes
			totals.InCount += 1
			totals.InBytes += bytes
			totals.OutBytes += responseBytes
		else
			local targets = record.Targets or 1
			stats.OutCount += targets
			stats.OutBytes += bytes * targets
			stats.InBytes += responseBytes
			totals.OutCount += targets
			totals.OutBytes += bytes * targets
			totals.InBytes += responseBytes
		end
	end
	if isError then
		stats.Errors += 1
		totals.Errors += 1
	end
	if record.Duration then
		stats.TimedCount += 1
		stats.TotalDuration += record.Duration
		stats.MaxDuration = math.max(stats.MaxDuration, record.Duration)
	end
	stats.LastStatus = status
	stats.LastTime = now

	nextId += 1
	historyHead = (historyHead % math.max(Monitor.HistorySize, 1)) + 1
	History[historyHead] = {
		Id = nextId,
		Time = now,
		Direction = record.Direction,
		Service = record.Service,
		Remote = record.Remote,
		Kind = record.Kind,
		Status = status,
		Bytes = bytes,
		ResponseBytes = record.ResponseBytes,
		Player = if record.Player then record.Player.Name else nil,
		Duration = record.Duration,
		Targets = record.Targets,
		Annotation = record.Annotation == true,
	}
end

-- Most recent traffic first.
function Monitor.GetRecent(limit: number?): { TrafficEntry }
	local count = #History
	local wanted = math.min(limit or count, count)
	local out = table.create(wanted)
	local index = historyHead
	for _ = 1, wanted do
		if index < 1 then
			index = count
		end
		table.insert(out, table.clone(History[index]))
		index -= 1
	end
	return out
end

function Monitor.GetRemoteStats(): { RemoteStats }
	local out = {}
	for _, stats in pairs(Remotes) do
		table.insert(out, table.clone(stats))
	end
	table.sort(out, function(a, b)
		local aTotal = a.InCount + a.OutCount
		local bTotal = b.InCount + b.OutCount
		if aTotal ~= bTotal then
			return aTotal > bTotal
		end
		return a.Service .. a.Remote < b.Service .. b.Remote
	end)
	return out
end

function Monitor.GetTotals(): Totals
	return table.clone(totals)
end

--------------------------------------------------
-- Snapshot
--------------------------------------------------

export type Snapshot = {
	Clock: number,
	Recording: boolean,
	RecordingFor: number,
	Totals: Totals,
	Services: { ServiceState },
	Remotes: { RemoteStats },
	Recent: { TrafficEntry },
}

-- Services are returned in dependency (startup) order once Thread has sorted
-- them; registered services that were never sorted follow alphabetically.
function Monitor.GetSnapshot(recentLimit: number?, remoteLimit: number?): Snapshot
	local now = os.clock()
	local services = {}
	local seen = {}
	for _, name in ipairs(serviceOrder) do
		local state = Services[name]
		if state then
			seen[name] = true
			table.insert(services, state)
		end
	end
	local rest = {}
	for name, state in pairs(Services) do
		if not seen[name] then
			table.insert(rest, state)
		end
	end
	table.sort(rest, function(a, b)
		return a.Name < b.Name
	end)
	for _, state in ipairs(rest) do
		table.insert(services, state)
	end

	local copies = table.create(#services)
	for index, state in ipairs(services) do
		local copy = table.clone(state)
		copy.Dependencies = table.clone(state.Dependencies)
		copy.Timings = table.clone(state.Timings)
		copy.History = table.clone(state.History)
		copies[index] = copy
	end

	local remotes = Monitor.GetRemoteStats()
	if remoteLimit and #remotes > remoteLimit then
		local trimmed = table.move(remotes, 1, remoteLimit, 1, table.create(remoteLimit))
		remotes = trimmed
	end

	return {
		Clock = now,
		Recording = Monitor.Enabled,
		RecordingFor = if enabledAt then now - enabledAt else 0,
		Totals = Monitor.GetTotals(),
		Services = copies,
		Remotes = remotes,
		Recent = Monitor.GetRecent(recentLimit),
	}
end

return Monitor
