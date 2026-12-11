--[[
	Studio-free tests for Thread's pure-Luau modules (Promise and the Util
	folder), run with Lune:

		lune run Tests/Lune/run

	The modules use Luau's `const` declarations, which the pinned Lune
	release cannot parse yet, so each module is loaded with `const` rewritten
	to `local` (same behaviour, without the reassignment check). Roblox's
	`task` library comes from @lune/task.
]]

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")

local function loadModule(path: string): any
	local source = fs.readFile(path)
	source = ("\n" .. source):gsub("\nconst ", "\nlocal "):sub(2)
	local chunk = luau.load(source, {
		debugName = path,
		environment = { task = task },
	})
	return chunk()
end

local Promise = loadModule("src/Promise.luau")
local Signal = loadModule("src/Util/Signal.luau")
local Trove = loadModule("src/Util/Trove.luau")
local TableUtil = loadModule("src/Util/TableUtil.luau")
local Option = loadModule("src/Util/Option.luau")
local EnumList = loadModule("src/Util/EnumList.luau")
local MathUtil = loadModule("src/Util/MathUtil.luau")
local TimerUtil = loadModule("src/Util/TimerUtil.luau")

-- Expected rejections in these tests must not spam the output.
Promise.setUnhandledRejectionHandler(function() end)

local tests: { { name: string, fn: () -> () } } = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

--------------------------------------------------
-- Promise
--------------------------------------------------

test("Promise resolves, rejects and recovers", function()
	assert(Promise.resolve(42):await() == 42, "resolve/await")
	local recovered = Promise.reject("boom")
		:catch(function(err)
			return "recovered:" .. err
		end)
		:await()
	assert(recovered == "recovered:boom", "catch did not recover")
end)

test("Promise.new does not block the caller when the executor yields", function()
	local started = os.clock()
	local promise = Promise.new(function(resolve)
		task.wait(0.05)
		resolve("late")
	end)
	assert(os.clock() - started < 0.04, "Promise.new waited for a yielding executor")
	assert(promise:getState() == "Pending", "promise settled too early")
	assert(promise:await() == "late", "yielding executor result was lost")
end)

test("Promise.new still settles synchronously when the executor does", function()
	local promise = Promise.new(function(resolve)
		resolve(1)
	end)
	assert(promise:getState() == "Resolved", "synchronous executors must settle immediately")
end)

test("Promise executor errors reject the promise", function()
	local ok, err = pcall(function()
		Promise.new(function()
			error("executor failed", 0)
		end):await()
	end)
	assert(not ok and err == "executor failed", "executor error was not surfaced")
end)

test("Promise:timeout cancels the source when it fires", function()
	local cleaned = false
	local source = Promise.new(function(_resolve, _reject, onCancel)
		onCancel(function()
			cleaned = true
		end)
	end)
	local ok = pcall(function()
		source:timeout(0.02):await()
	end)
	assert(not ok, "timeout did not reject")
	assert(cleaned and source:getState() == "Cancelled", "timeout left the source running")
end)

test("Promise:timeout keeps a source that someone else still awaits", function()
	local source = Promise.delay(0.05):andThen(function()
		return "done"
	end)
	local other = source:andThen(function(value)
		return value
	end)
	pcall(function()
		source:timeout(0.01):await()
	end)
	assert(other:await() == "done", "timeout cancelled a source another consumer needed")
end)

test("Promise.fromEvent(...):timeout disconnects the event", function()
	local signal = Signal.new()
	pcall(function()
		Promise.fromEvent(signal):timeout(0.01):await()
	end)
	assert(#signal:GetConnections() == 0, "timed-out fromEvent kept its connection")
	signal:Destroy()
end)

test("Cancelling the only consumer cancels the parent", function()
	local cleaned = false
	local parent = Promise.new(function(_resolve, _reject, onCancel)
		onCancel(function()
			cleaned = true
		end)
	end)
	local child = parent:andThen(function() end)
	child:cancel()
	assert(cleaned and parent:getState() == "Cancelled", "parent kept running without consumers")
end)

test("Cancelling one of two consumers keeps the parent", function()
	local parent = Promise.delay(0.01):andThen(function()
		return "value"
	end)
	local first = parent:andThen(function(v)
		return v
	end)
	local second = parent:andThen(function(v)
		return v
	end)
	first:cancel()
	assert(second:await() == "value", "cancelling one consumer cancelled the shared parent")
end)

test("Protected promises survive cancelled consumers", function()
	local resolveIt
	local parent = Promise.new(function(resolve)
		resolveIt = resolve
	end)
	parent._protected = true
	parent:andThen(function() end):cancel()
	assert(parent:getState() == "Pending", "protected promise was cancelled")
	resolveIt("ok")
	assert(parent:await() == "ok", "protected promise did not resolve")
end)

test("Promise.all, allSettled, race, some and retry", function()
	local all = Promise.all({ Promise.resolve(1), Promise.resolve(nil), Promise.resolve(3) }):await()
	assert(all.n == 3 and all[1] == 1 and all[2] == nil and all[3] == 3, "Promise.all")
	local settled = Promise.allSettled({ Promise.resolve("ok"), Promise.reject("fail") }):await()
	assert(settled[1].Status == "Resolved" and settled[2].Status == "Rejected", "Promise.allSettled")
	local fast = Promise.delay(0):andThen(function()
		return "fast"
	end)
	assert(Promise.race({ Promise.delay(1), fast }):await() == "fast", "Promise.race")
	assert(#Promise.some({ Promise.resolve(1), Promise.reject("x"), Promise.resolve(2) }, 2):await() == 2, "some")
	local attempts = 0
	local result = Promise.retry(function()
		attempts += 1
		if attempts < 3 then
			return Promise.reject("not yet")
		end
		return Promise.resolve("done")
	end, 5):await()
	assert(result == "done" and attempts == 3, "Promise.retry")
end)

test("Promise reports unhandled rejections", function()
	local reported
	Promise.setUnhandledRejectionHandler(function(err)
		reported = err
	end)
	Promise.reject("unhandled-on-purpose")
	task.wait()
	task.wait()
	Promise.setUnhandledRejectionHandler(function() end)
	assert(reported == "unhandled-on-purpose", "unhandled rejection was not reported")
end)

--------------------------------------------------
-- Util
--------------------------------------------------

test("Signal fires, Once fires once, Wait yields", function()
	local signal = Signal.new()
	local total, onceCount = 0, 0
	signal:Connect(function(a, b)
		total += a + b
	end)
	signal:Once(function()
		onceCount += 1
	end)
	signal:Fire(2, 3)
	signal:Fire(1, 1)
	assert(total == 7 and onceCount == 1, "Signal handlers")
	task.delay(0, function()
		signal:Fire("waited", 0)
	end)
	assert(signal:Wait() == "waited", "Signal:Wait")
	signal:Destroy()
end)

test("Trove cleans functions, objects and sub-troves", function()
	local trove = Trove.new()
	local log = {}
	trove:Add(function()
		table.insert(log, "fn")
	end)
	trove:Add({
		Destroy = function()
			table.insert(log, "obj")
		end,
	})
	trove:Extend():Add(function()
		table.insert(log, "sub")
	end)
	trove:Destroy()
	table.sort(log)
	assert(table.concat(log, ",") == "fn,obj,sub", "Trove cleanup: " .. table.concat(log, ","))
	assert(not pcall(function()
		trove:Add(function() end)
	end), "Trove accepted objects after Destroy")
end)

test("TableUtil copy, reconcile, sync and filter", function()
	local original = { a = { b = 1 } }
	local copy = TableUtil.Copy(original, true)
	copy.a.b = 2
	assert(original.a.b == 1, "deep copy aliased")
	local reconciled = TableUtil.Reconcile({ kills = 10, extra = true }, { kills = 0, deaths = 0 })
	assert(reconciled.kills == 10 and reconciled.deaths == 0 and reconciled.extra, "Reconcile")
	local synced = TableUtil.Sync({ a = 1, extra = true }, { a = 0, b = 2 })
	assert(synced.a == 1 and synced.b == 2 and synced.extra == nil, "Sync")
	local evens = TableUtil.Filter({ 1, 2, 3, 4 }, function(n)
		return n % 2 == 0
	end)
	assert(#evens == 2 and evens[2] == 4, "Filter")
end)

test("Option wraps and matches", function()
	assert(Option.Wrap(nil):IsNone() and Option.Wrap(5):Unwrap() == 5, "Option.Wrap")
	assert(Option.None:UnwrapOr(42) == 42, "Option:UnwrapOr")
end)

test("EnumList rejects names that shadow its methods", function()
	local Direction = EnumList.new("Direction", { "North", "South" })
	assert(Direction:FromName("South") == Direction.South, "FromName")
	local ok, err = pcall(EnumList.new, "Bad", { "GetName" })
	assert(not ok and string.find(tostring(err), "reserved", 1, true), "method name was not reported as reserved")
end)

test("MathUtil helpers", function()
	assert(MathUtil.Lerp(0, 10, 0.5) == 5, "Lerp")
	assert(MathUtil.MapRange(0.5, 0, 1, 0, 100) == 50, "MapRange")
	assert(MathUtil.FuzzyEquals(0.1 + 0.2, 0.3, 1e-9), "FuzzyEquals")
end)

test("TimerUtil.Trailing runs once with the last arguments", function()
	local calls = {}
	local trailing = TimerUtil.Trailing(function(value)
		table.insert(calls, value)
	end, 0.02)
	trailing(1)
	trailing(2)
	trailing(3)
	task.wait(0.05)
	assert(#calls == 1 and calls[1] == 3, "Trailing ran " .. #calls .. " times")
end)

test("TimerUtil.Debounce and Throttle", function()
	local debounced, throttled = 0, 0
	local d = TimerUtil.Debounce(function()
		debounced += 1
	end, 1)
	local t = TimerUtil.Throttle(function()
		throttled += 1
	end, 1)
	d()
	d()
	t()
	t()
	assert(debounced == 1 and throttled == 1, "cooldown wrappers ran more than once")
end)

--------------------------------------------------
-- Runner
--------------------------------------------------

local passed, failed = 0, 0
for _, case in ipairs(tests) do
	local ok, err = pcall(case.fn)
	if ok then
		passed += 1
		print(("[PASS] %s"):format(case.name))
	else
		failed += 1
		print(("[FAIL] %s: %s"):format(case.name, tostring(err)))
	end
end
print(("\n%d passed, %d failed (of %d)"):format(passed, failed, passed + failed))
process.exit(if failed > 0 then 1 else 0)
