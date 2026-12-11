--!strict

const Thread = {}
const Channel = require(script.Channel)
const Promise = require(script.Promise)
const Metadata = require(script.Generated.Metadata)
const GeneratedServiceManifest = require(script.Generated.ServiceManifest) :: {
	[string]: { { Name: string, Kind: string, Class: string } },
}
const GeneratedClients = require(script.Generated.Clients)
const GeneratedPolicies = require(script.Generated.Policies) :: {
	[string]: { [string]: { any } },
}
const Signal = require(script.Util.Signal)
const RunService = game:GetService("RunService")

export type Middleware = Channel.Middleware
export type ServiceDef = {
	Name: string,
	Client: { [any]: any }?,
	Dependencies: { string }?,
	Middleware: Middleware?,
	RemotePolicies: { [string]: Channel.RemotePolicy }?,
	Critical: boolean?,
	RateLimit: number?,
	InvokeRateLimit: number?,
	MaxPayloadBytes: number?,
	ThreadInit: ((self: any) -> any)?,
	ThreadStart: ((self: any) -> any)?,
	ThreadStop: ((self: any) -> any)?,
	InitTimeout: number?,
	StartTimeout: number?,
	StopTimeout: number?,
	[any]: any,
}
export type Service = ServiceDef
export type RegisterResult = {
	Module: ModuleScript,
	Success: boolean,
	Result: any,
	Error: any,
}

Thread.Version = Metadata.Version
Thread.Metadata = Metadata
Thread.GeneratedServiceManifest = GeneratedServiceManifest
Thread.Clients = GeneratedClients
Thread.Debug = false
Thread.HaltOnCriticalFailure = false
Thread.GeneratedValidation = false
Thread.GeneratedPolicies = GeneratedPolicies
-- Fires (serviceName, service) each time a service finishes ThreadStart,
-- including after Thread.ReloadService.
Thread.ServiceStarted = Signal.new()
Thread._Register = {} :: { [string]: Service }
Thread._Started = false
Thread._Stopped = false
Thread._StartResolved = false
Thread._Order = {} :: { string }
Thread._Status = {} :: { [string]: string }
Thread._NeedsStop = {} :: { [string]: boolean }

const StartPromise = Promise.new(function(resolve, reject)
	Thread._ResolveStart = resolve
	Thread._RejectStart = reject
end)
const StopPromise = Promise.new(function(resolve, reject)
	Thread._ResolveStop = resolve
	Thread._RejectStop = reject
end)
-- Callers only ever receive derived observers, and cancelling those must
-- never cancel Thread's own lifecycle.
const InternalStartPromise: any = StartPromise
const InternalStopPromise: any = StopPromise
InternalStartPromise._protected = true
InternalStopPromise._protected = true
Thread._StopStarted = false

const function ObserveLifecycle(promise)
	return promise:andThen(function(value)
		return value
	end)
end

const function Log(...)
	if Thread.Debug then
		print("[Thread]", ...)
	end
end

const function Warn(...)
	warn("[Thread]", ...)
end

function Thread.Configure(config: { Debug: boolean?, HaltOnCriticalFailure: boolean?, GeneratedValidation: boolean? })
	assert(type(config) == "table", "Thread.Configure expects a table")
	for key in pairs(config :: any) do
		assert(
			key == "Debug" or key == "HaltOnCriticalFailure" or key == "GeneratedValidation",
			("Thread.Configure: unknown option '%s'"):format(tostring(key))
		)
	end
	if config.GeneratedValidation ~= nil then
		assert(type(config.GeneratedValidation) == "boolean", "Thread.Configure: GeneratedValidation must be a boolean")
		assert(not Thread._Started, "Thread.Configure: GeneratedValidation must be set before Thread.Start()")
		Thread.GeneratedValidation = config.GeneratedValidation
	end
	if config.Debug ~= nil then
		assert(type(config.Debug) == "boolean", "Thread.Configure: Debug must be a boolean")
		Thread.Debug = config.Debug
		Thread.Channel.Debug = config.Debug
	end
	if config.HaltOnCriticalFailure ~= nil then
		assert(
			type(config.HaltOnCriticalFailure) == "boolean",
			"Thread.Configure: HaltOnCriticalFailure must be a boolean"
		)
		Thread.HaltOnCriticalFailure = config.HaltOnCriticalFailure
	end
end

Thread.Channel = Channel
Thread.Promise = Promise
Thread.CreateSignal = Channel.CreateSignal
Thread.CreateUnreliableSignal = Channel.CreateUnreliableSignal
Thread.CreateBatchedSignal = Channel.CreateBatchedSignal
Thread.CreateProperty = Channel.CreateProperty
Thread.Validators = Channel.Validators
Thread.Signal = Signal
Thread.Trove = require(script.Util.Trove)
Thread.TableUtil = require(script.Util.TableUtil)
Thread.Option = require(script.Util.Option)
Thread.EnumList = require(script.Util.EnumList)
Thread.MathUtil = require(script.Util.MathUtil)
Thread.TimerUtil = require(script.Util.TimerUtil)

const function ValidateServiceDef(service: ServiceDef)
	assert(type(service.Name) == "string" and #service.Name > 0, "Service requires a non-empty Name")
	if service.Client ~= nil then
		assert(type(service.Client) == "table", "Service.Client must be a table")
	end
	if service.Dependencies ~= nil then
		assert(type(service.Dependencies) == "table", "Service.Dependencies must be a table of service names")
		local seen = {}
		local dependencyCount = 0
		for index, dependency in pairs(service.Dependencies) do
			assert(type(index) == "number" and index % 1 == 0 and index >= 1, "Service.Dependencies must be an array")
			assert(
				type(dependency) == "string" and #dependency > 0,
				"Service.Dependencies entries must be non-empty strings"
			)
			assert(
				not seen[dependency],
				("Service '%s' lists dependency '%s' more than once"):format(service.Name, dependency)
			)
			seen[dependency] = true
			dependencyCount += 1
		end
		assert(dependencyCount == #service.Dependencies, "Service.Dependencies must be a dense array")
	end
	if service.RemotePolicies ~= nil then
		assert(type(service.RemotePolicies) == "table", "Service.RemotePolicies must be a table")
		assert(type(service.Client) == "table", "Service.RemotePolicies requires a Client table")
	end
	if service.Critical ~= nil then
		assert(type(service.Critical) == "boolean", "Service.Critical must be a boolean")
	end
	for _, field in ipairs({ "ThreadInit", "ThreadStart", "ThreadStop" }) do
		local value = (service :: any)[field]
		assert(value == nil or type(value) == "function", ("Service.%s must be a function"):format(field))
	end
	for _, field in ipairs({ "RateLimit", "InvokeRateLimit", "MaxPayloadBytes" }) do
		local value = (service :: any)[field]
		if value ~= nil then
			assert(type(value) == "number" and value >= 0, ("Service.%s must be a non-negative number"):format(field))
			if field == "MaxPayloadBytes" then
				assert(value % 1 == 0, "Service.MaxPayloadBytes must be an integer")
			end
		end
	end
	for _, field in ipairs({ "InitTimeout", "StartTimeout", "StopTimeout" }) do
		local value = (service :: any)[field]
		assert(
			value == nil or (type(value) == "number" and value > 0),
			("Service.%s must be a positive number of seconds"):format(field)
		)
	end
end

function Thread.CreateService(service: ServiceDef): Service
	assert(type(service) == "table", "Thread.CreateService expects a table")
	assert(not Thread._Started, "Cannot create a service after Thread.Start()")
	ValidateServiceDef(service)
	if Thread._Register[service.Name] then
		error(("[Thread] Duplicate service name: '%s' is already registered"):format(service.Name), 0)
	end
	Thread._Register[service.Name] = service
	Thread._Status[service.Name] = "Registered"
	Log("Registered service:", service.Name)
	return service
end

function Thread.GetService(name: string): Service
	assert(type(name) == "string", "Thread.GetService expects a string")
	local service = Thread._Register[name]
	assert(service ~= nil, ("[Thread] No service named '%s' is registered"):format(name))
	return service
end

function Thread.GetServices(): { [string]: Service }
	return table.clone(Thread._Register)
end

function Thread.GetServiceStatus(name: string): string?
	return Thread._Status[name]
end

-- Resolves with the service once it has finished ThreadStart. Rejects if
-- startup finishes (or fails) without that service starting.
function Thread.GetServiceAsync(name: string)
	assert(type(name) == "string", "Thread.GetServiceAsync expects a string")
	return Promise.new(function(resolve, reject, onCancel)
		if Thread._Status[name] == "Started" then
			resolve(Thread._Register[name])
			return
		end
		local connection = Thread.ServiceStarted:Connect(function(startedName, service)
			if startedName == name then
				resolve(service)
			end
		end)
		onCancel(function()
			connection:Disconnect()
		end)
		local function settleAfterStartup()
			connection:Disconnect()
			if Thread._Status[name] == "Started" then
				resolve(Thread._Register[name])
			elseif Thread._Register[name] == nil then
				reject(("[Thread] No service named '%s' is registered"):format(name))
			else
				reject(("[Thread] Service '%s' did not start (status: %s)"):format(name, Thread._Status[name] or "?"))
			end
		end
		StartPromise:andThen(settleAfterStartup, settleAfterStartup)
	end)
end

function Thread.Unregister(name: string): boolean
	assert(type(name) == "string", "Thread.Unregister expects a string")
	assert(not Thread._Started, "Cannot unregister after Thread.Start()")
	if Thread._Register[name] then
		Thread._Register[name] = nil
		Thread._Status[name] = nil
		Log("Unregistered service:", name)
		return true
	end
	return false
end

function Thread.Register(folder: Instance, recursive: boolean?): { RegisterResult }
	assert(typeof(folder) == "Instance", "Thread.Register expects an Instance (folder)")
	assert(not Thread._Started, "Cannot register after Thread.Start()")
	local results: { RegisterResult } = {}
	local function registerFolder(target: Instance)
		for _, module in ipairs(target:GetChildren()) do
			if module:IsA("ModuleScript") then
				local success, result = pcall(require, module)
				table.insert(results, {
					Module = module,
					Success = success,
					Result = if success then result else nil,
					Error = if success then nil else result,
				})
				if not success then
					Warn("Failed loading:", module.Name, result)
				end
			elseif recursive and module:IsA("Folder") then
				registerFolder(module)
			end
		end
	end
	registerFolder(folder)
	return results
end

const function TopoSort(register: { [string]: Service }): ({ string }?, string?)
	local order: { string } = {}
	local state: { [string]: "Visiting" | "Done" } = {}
	local errorMessage: string? = nil
	local names = {}
	for name in pairs(register) do
		table.insert(names, name)
	end
	table.sort(names)

	local function visit(name: string, stack: { string })
		if errorMessage or state[name] == "Done" then
			return
		end
		if state[name] == "Visiting" then
			errorMessage = ("Circular dependency detected: %s -> %s"):format(table.concat(stack, " -> "), name)
			return
		end
		local service = register[name]
		if not service then
			errorMessage = ("Service '%s' declares a dependency on unknown service '%s'"):format(
				stack[#stack] or "?",
				name
			)
			return
		end
		state[name] = "Visiting"
		table.insert(stack, name)
		if service.Dependencies then
			for _, dependency in ipairs(service.Dependencies) do
				visit(dependency, stack)
				if errorMessage then
					return
				end
			end
		end
		table.remove(stack)
		state[name] = "Done"
		table.insert(order, name)
	end

	for _, name in ipairs(names) do
		visit(name, {})
		if errorMessage then
			return nil, errorMessage
		end
	end
	return order, nil
end

const TIMEOUT_FIELDS = table.freeze({
	ThreadInit = "InitTimeout",
	ThreadStart = "StartTimeout",
	ThreadStop = "StopTimeout",
})

-- Runs a lifecycle hook and waits for it (and any Promise it returns). With
-- InitTimeout / StartTimeout / StopTimeout set, the hook fails once that many
-- seconds pass; a returned Promise is cancelled, but a hook that yields
-- directly keeps running in the background.
const function AwaitLifecycle(service: Service, methodName: string): (boolean, any)
	local method = (service :: any)[methodName]
	if type(method) ~= "function" then
		return true, nil
	end
	local traceback = function(err)
		return debug.traceback(tostring(err), 2)
	end
	local promise = Promise.new(function(resolve, reject)
		local ok, result = xpcall(method, traceback, service)
		if ok then
			resolve(result)
		else
			reject(result)
		end
	end)
	local timeout = (service :: any)[TIMEOUT_FIELDS[methodName]]
	if type(timeout) == "number" then
		promise = promise:timeout(timeout, ("%s timed out after %.3gs"):format(methodName, timeout))
	end
	return xpcall(function()
		return promise:await()
	end, function(err)
		return if type(err) == "string" then err else tostring(err)
	end)
end

const function BuildPolicies(service: Service): { [string]: Channel.RemotePolicy }?
	local policies = service.RemotePolicies
	local generated = GeneratedPolicies[service.Name]
	if not Thread.GeneratedValidation or not generated or type(service.Client) ~= "table" then
		return policies
	end
	local merged = if policies then table.clone(policies) else {}
	for member, descriptors in pairs(generated) do
		if merged[member] == nil and (service.Client :: any)[member] ~= nil then
			local validators = {}
			for index, descriptor in ipairs(descriptors) do
				validators[index] = Channel.ValidatorFromDescriptor(descriptor)
			end
			merged[member] = { Arguments = validators }
		end
	end
	return merged
end

const function WrapOptions(service: Service): Channel.WrapOptions
	return {
		Middleware = service.Middleware,
		Policies = BuildPolicies(service),
		RateLimit = service.RateLimit,
		InvokeRateLimit = service.InvokeRateLimit,
		MaxPayloadBytes = service.MaxPayloadBytes,
		DeferReady = true,
	}
end

const function RejectStart(message: string)
	if Thread._StartResolved then
		return
	end
	Thread._StartResolved = true
	Thread._RejectStart(message)
	if Thread.HaltOnCriticalFailure then
		task.defer(error, "[Thread] " .. message, 0)
	else
		Warn(message)
	end
end

const function CompareGeneratedManifest(serviceName: string): string?
	local expected = GeneratedServiceManifest[serviceName]
	if expected == nil then
		return nil
	end
	local actual = Channel.GetServiceManifest(serviceName)
	if #actual ~= #expected then
		return ("generated manifest expects %d remotes, but the Client table exposes %d"):format(#expected, #actual)
	end
	for index, expectedEntry in ipairs(expected) do
		local actualEntry = actual[index]
		if
			not actualEntry
			or actualEntry.Name ~= expectedEntry.Name
			or actualEntry.Kind ~= expectedEntry.Kind
			or actualEntry.Class ~= expectedEntry.Class
		then
			return ("generated manifest entry %d does not match the Client table"):format(index)
		end
	end
	return nil
end

const function RunStartup()
	if Channel.IsServer then
		for serviceName in pairs(GeneratedServiceManifest) do
			if Thread._Register[serviceName] == nil then
				RejectStart(("Generated service '%s' was not registered"):format(serviceName))
				return
			end
		end
	end

	local amount = 0
	for _ in pairs(Thread._Register) do
		amount += 1
	end
	if amount == 0 then
		Warn("No services registered")
		Thread._StartResolved = true
		Thread._ResolveStart(Thread)
		return
	end

	local order, dependencyError = TopoSort(Thread._Register)
	if not order then
		RejectStart("Dependency resolution failed: " .. (dependencyError :: string))
		return
	end
	Thread._Order = order
	Log("Starting", amount, "services in dependency order:", table.concat(order, ", "))

	local failed: { [string]: string } = {}
	local wrapped: { [string]: boolean } = {}
	local criticalFailure: string? = nil
	local function recordFailure(name: string, phase: string, err: any)
		local message = ("Service '%s' failed %s: %s"):format(name, phase, tostring(err))
		failed[name] = message
		Thread._Status[name] = "Failed"
		Warn(message)
		if Thread._Register[name].Critical and not criticalFailure then
			criticalFailure = "Critical " .. message:sub(1, 1):lower() .. message:sub(2)
		end
	end
	local function failedDependency(name: string): string?
		for _, dependency in ipairs(Thread._Register[name].Dependencies or {}) do
			if failed[dependency] then
				return dependency
			end
		end
		return nil
	end
	local function destroyWrapped(allServices: boolean)
		for name in pairs(wrapped) do
			if allServices or failed[name] then
				Channel.Destroy(name)
				wrapped[name] = nil
			end
		end
	end

	for _, name in ipairs(order) do
		local service = Thread._Register[name]
		if Channel.IsServer and type(service.Client) == "table" then
			local ok, err = pcall(Channel.WrapService, name, service.Client, WrapOptions(service))
			if ok then
				wrapped[name] = true
				Thread._Status[name] = "Bound"
			else
				Channel.Destroy(name)
				recordFailure(name, "Client remote binding", err)
			end
		end
		if Channel.IsServer and not failed[name] then
			local manifestError = CompareGeneratedManifest(name)
			if manifestError then
				Channel.Destroy(name)
				wrapped[name] = nil
				recordFailure(name, "generated manifest validation", manifestError)
				criticalFailure = ("Generated manifest mismatch for service '%s': %s"):format(name, manifestError)
			end
		end
	end
	if criticalFailure then
		destroyWrapped(true)
		RejectStart(criticalFailure)
		return
	end

	for _, name in ipairs(order) do
		local dependency = failedDependency(name)
		if dependency and not failed[name] then
			recordFailure(name, "dependency check", ("dependency '%s' did not initialize"):format(dependency))
		end
		if not failed[name] then
			local ok, err = AwaitLifecycle(Thread._Register[name], "ThreadInit")
			if ok then
				Thread._NeedsStop[name] = true
				Thread._Status[name] = "Initialized"
			else
				recordFailure(name, "ThreadInit", err)
			end
		end
		if criticalFailure then
			destroyWrapped(true)
			RejectStart(criticalFailure)
			return
		end
	end

	for _, name in ipairs(order) do
		local dependency = failedDependency(name)
		if dependency and not failed[name] then
			recordFailure(name, "dependency check", ("dependency '%s' did not start"):format(dependency))
		end
		if not failed[name] then
			local ok, err = AwaitLifecycle(Thread._Register[name], "ThreadStart")
			if ok then
				Thread._Status[name] = "Started"
				Thread.ServiceStarted:Fire(name, Thread._Register[name])
			else
				recordFailure(name, "ThreadStart", err)
			end
		end
		if criticalFailure then
			destroyWrapped(true)
			RejectStart(criticalFailure)
			return
		end
	end

	destroyWrapped(false)
	for _, name in ipairs(order) do
		if wrapped[name] and not failed[name] then
			local ok, err = pcall(Channel.MarkServiceReady, name)
			if not ok then
				recordFailure(name, "ready publication", err)
				Channel.Destroy(name)
				wrapped[name] = nil
				if criticalFailure then
					destroyWrapped(true)
					RejectStart(criticalFailure)
					return
				end
			end
		end
	end

	Thread._StartResolved = true
	Thread._ResolveStart(Thread)
	Log("Thread startup complete")
end

function Thread.Start()
	if Thread._Started then
		Warn("Start called twice")
		return ObserveLifecycle(StartPromise)
	end
	assert(not Thread._Stopped, "Cannot start Thread after it has stopped")
	Thread._Started = true
	task.spawn(function()
		local ok, err = xpcall(RunStartup, function(message)
			return debug.traceback(tostring(message), 2)
		end)
		if not ok then
			RejectStart("Startup crashed: " .. tostring(err))
		end
	end)
	return ObserveLifecycle(StartPromise)
end

function Thread.OnStart()
	return ObserveLifecycle(StartPromise)
end

function Thread.Stop()
	if Thread._StopStarted then
		return ObserveLifecycle(StopPromise)
	end
	assert(Thread._Started, "Thread.Stop requires Thread.Start to have been called")
	Thread._StopStarted = true
	task.spawn(function()
		pcall(function()
			StartPromise:await()
		end)
		local errors = {}
		for index = #Thread._Order, 1, -1 do
			local name = Thread._Order[index]
			if Thread._NeedsStop[name] then
				local ok, err = AwaitLifecycle(Thread._Register[name], "ThreadStop")
				Thread._NeedsStop[name] = nil
				if not ok then
					table.insert(errors, ("Service '%s' failed ThreadStop: %s"):format(name, tostring(err)))
					Thread._Status[name] = "StopFailed"
				elseif Thread._Status[name] ~= "Failed" then
					-- Keep "Failed" visible: the service never ran successfully.
					Thread._Status[name] = "Stopped"
				end
			end
			if Channel.IsServer then
				Channel.Destroy(name)
			end
		end
		Thread._Stopped = true
		if #errors > 0 then
			Thread._RejectStop(table.concat(errors, "\n"))
		else
			Thread._ResolveStop(Thread)
		end
	end)
	return ObserveLifecycle(StopPromise)
end

function Thread.OnStop()
	return ObserveLifecycle(StopPromise)
end

-- Studio-only hot reload: stops the running service, tears down its remotes,
-- and starts `service` (a fresh definition with the same Name) in its place.
-- Other services keep any reference they already hold to the old table, and
-- clients must call BuildClient again to reach the new remotes.
function Thread.ReloadService(service: ServiceDef)
	assert(RunService:IsStudio(), "Thread.ReloadService is only available in Roblox Studio")
	assert(type(service) == "table", "Thread.ReloadService expects a service definition table")
	ValidateServiceDef(service)
	local name = service.Name
	assert(Thread._Register[name] ~= nil, ("[Thread] No service named '%s' is registered"):format(name))
	assert(Thread._StartResolved, "Thread.ReloadService requires Thread startup to have finished")
	assert(not Thread._StopStarted, "Cannot reload a service after Thread.Stop()")
	local position = table.find(Thread._Order, name) or math.huge
	for _, dependency in ipairs(service.Dependencies or {}) do
		assert(
			Thread._Status[dependency] == "Started",
			("Thread.ReloadService: dependency '%s' is not running"):format(dependency)
		)
		assert(
			(table.find(Thread._Order, dependency) or math.huge) < position,
			("Thread.ReloadService: dependency '%s' must start before '%s'"):format(dependency, name)
		)
	end

	return Promise.new(function(resolve, reject)
		local old = Thread._Register[name]
		if Thread._NeedsStop[name] then
			Thread._NeedsStop[name] = nil
			local ok, err = AwaitLifecycle(old, "ThreadStop")
			if not ok then
				Warn(("Service '%s' failed ThreadStop during reload: %s"):format(name, tostring(err)))
			end
		end
		if Channel.IsServer then
			Channel.Destroy(name)
		end
		Thread._Register[name] = service
		Thread._Status[name] = "Registered"

		local function fail(phase: string, err: any)
			Thread._Status[name] = "Failed"
			if Channel.IsServer then
				Channel.Destroy(name)
			end
			reject(("Service '%s' failed %s during reload: %s"):format(name, phase, tostring(err)))
		end

		local hasClient = Channel.IsServer and type(service.Client) == "table"
		if hasClient then
			local ok, err = pcall(Channel.WrapService, name, service.Client, WrapOptions(service))
			if not ok then
				fail("Client remote binding", err)
				return
			end
			local manifestError = CompareGeneratedManifest(name)
			if manifestError then
				fail("generated manifest validation", manifestError)
				return
			end
		end

		local initOk, initErr = AwaitLifecycle(service, "ThreadInit")
		if not initOk then
			fail("ThreadInit", initErr)
			return
		end
		Thread._NeedsStop[name] = true
		Thread._Status[name] = "Initialized"
		local startOk, startErr = AwaitLifecycle(service, "ThreadStart")
		if not startOk then
			fail("ThreadStart", startErr)
			return
		end
		if hasClient then
			local readyOk, readyErr = pcall(Channel.MarkServiceReady, name)
			if not readyOk then
				fail("ready publication", readyErr)
				return
			end
		end
		Thread._Status[name] = "Started"
		Log("Reloaded service:", name)
		Thread.ServiceStarted:Fire(name, service)
		resolve(service)
	end)
end

return Thread
