--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LogService = game:GetService("LogService")
local StudioTestService = game:GetService("StudioTestService")

if StudioTestService:GetTestArgs() ~= "ThreadIntegration" then
	return
end

local Thread = require(ReplicatedStorage.Packages.Thread)
local unitResult = require(game:GetService("ServerScriptService").UnitTests["Thread.spec"])
if unitResult.Failed > 0 then
	StudioTestService:EndTest(("FAIL: %d unit tests failed"):format(unitResult.Failed))
	return
end

local resultRemote = Instance.new("RemoteEvent")
resultRemote.Name = "ThreadIntegrationResult"
resultRemote.Parent = ReplicatedStorage

local rateWarningCount = 0
local logConnection = LogService.MessageOut:Connect(function(message)
	if
		string.find(message, "Rate limit exceeded:", 1, true)
		and string.find(message, "IntegrationService.Limited", 1, true)
	then
		rateWarningCount += 1
	end
end)

local metricOutcomes: { [string]: { [string]: boolean } } = {}
Thread.Channel.SetMetricsHook(function(event)
	if event.Service == "IntegrationService" then
		metricOutcomes[event.Remote] = metricOutcomes[event.Remote] or {}
		metricOutcomes[event.Remote][event.Outcome] = true
	end
end)

local startedServices: { string } = {}
Thread.ServiceStarted:Connect(function(name: string)
	table.insert(startedServices, name)
end)

local IntegrationService = Thread.CreateService({
	Name = "IntegrationService",
	MaxPayloadBytes = 256,
	RemotePolicies = {
		Validated = {
			Arguments = { Thread.Validators.Number },
			AllowExtraArguments = false,
		},
		Limited = {
			RateLimit = 1,
		},
	},
	Middleware = {
		Inbound = {
			function(_player, args)
				return args[1] ~= "block"
			end,
			function(_player, args)
				-- Appending must reach the handler (args.n follows the change).
				if args[1] == "append" then
					table.insert(args, "added")
				end
				return true
			end,
		},
	},
	Client = {
		Ping = Thread.CreateSignal(),
		Burst = Thread.CreateBatchedSignal(),
		State = Thread.CreateProperty("initial"),
	},
})

local lastObservedState: string? = nil

function IntegrationService.Client:Echo(_player: Player, ...: any): ...any
	return ...
end

function IntegrationService.Client:Validated(_player: Player, value: number): number
	return value * 2
end

function IntegrationService.Client:Limited(_player: Player): boolean
	return true
end

function IntegrationService.Client:Fail(_player: Player)
	error("intentional integration failure")
end

function IntegrationService.Client:Maybe(_player: Player, _mode: string): nil
	return nil
end

function IntegrationService.Client:GetRateWarningCount(_player: Player): number
	return rateWarningCount
end

function IntegrationService.Client:SetState(_player: Player, value: string): boolean
	self.State:Set(value)
	return true
end

function IntegrationService.Client:GetObservedState(_player: Player): string?
	return lastObservedState
end

function IntegrationService.Client:RequestBurst(player: Player): boolean
	self.Burst:Fire(player, 1)
	self.Burst:Fire(player, nil, "second")
	self.Burst:Fire(player, 3)
	return true
end

function IntegrationService.Client:GetMetricOutcomes(_player: Player, remote: string): { string }
	local outcomes = {}
	for outcome in pairs(metricOutcomes[remote] or {}) do
		table.insert(outcomes, outcome)
	end
	table.sort(outcomes)
	return outcomes
end

function IntegrationService.Client:WasStartedSignalSeen(_player: Player): boolean
	return table.find(startedServices, "IntegrationService") ~= nil
		and Thread.GetServiceAsync("IntegrationService"):await() == IntegrationService
end

function IntegrationService:ThreadInit()
	return Thread.Promise.delay(0.02)
end

function IntegrationService:ThreadStart()
	self.Client.State:Observe(function(value: string)
		lastObservedState = value
	end)
	return Thread.Promise.delay(0.02):andThen(function()
		self.Client.Ping:Connect(function(player: Player, message: string)
			if message == "from-client" then
				self.Client.Ping:Fire(player, "from-server")
			end
		end)
	end)
end

function IntegrationService:ThreadStop()
	logConnection:Disconnect()
	Thread.Channel.SetMetricsHook(nil)
end

local finished = false
local resultConnection
resultConnection = resultRemote.OnServerEvent:Connect(function(_player: Player, success: boolean, message: string?)
	if finished then
		return
	end
	finished = true
	resultConnection:Disconnect()
	task.spawn(function()
		local stopOk, stopError = pcall(function()
			Thread.Stop():await()
		end)
		if not stopOk then
			StudioTestService:EndTest("FAIL: shutdown failed: " .. tostring(stopError))
		elseif success then
			StudioTestService:EndTest("PASS")
		else
			StudioTestService:EndTest("FAIL: " .. tostring(message))
		end
	end)
end)

Thread.Start():catch(function(err)
	if not finished then
		finished = true
		StudioTestService:EndTest("FAIL: startup failed: " .. tostring(err))
	end
end)

task.delay(20, function()
	if not finished then
		finished = true
		StudioTestService:EndTest("FAIL: client integration test timed out")
	end
end)
