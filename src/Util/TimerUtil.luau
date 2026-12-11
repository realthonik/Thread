--!strict
--[[
	TimerUtil - debounce/throttle wrappers for rate-limiting how often a
	function runs. Self-written for Thread, no external dependency.

	local onClick = TimerUtil.Debounce(function()
		print("clicked")
	end, 1)

	button.MouseButton1Click:Connect(onClick) -- ignores clicks within 1s of the last one
]]

const TimerUtil = {}

-- Wraps `fn` so the first call runs immediately, then any call within
-- `seconds` after that is ignored until the cooldown expires. This is the
-- Roblox "debounce" idiom (a leading-edge cooldown) for things like
-- preventing a Touched event from double-firing. For the classic web-style
-- debounce that waits for calls to stop, use TimerUtil.Trailing.
function TimerUtil.Debounce<T...>(fn: (T...) -> (), seconds: number): (T...) -> ()
	assert(type(fn) == "function", "TimerUtil.Debounce: fn must be a function")
	assert(type(seconds) == "number" and seconds >= 0, "TimerUtil.Debounce: seconds must be non-negative")
	local ready = true
	return function(...: T...)
		if not ready then
			return
		end
		ready = false
		task.delay(seconds, function()
			ready = true
		end)
		fn(...)
	end
end

-- Wraps `fn` so it runs at most once every `seconds` - the first call in a
-- burst runs immediately, calls before the interval elapses are dropped
-- (no trailing call is scheduled for them).
function TimerUtil.Throttle<T...>(fn: (T...) -> (), seconds: number): (T...) -> ()
	assert(type(fn) == "function", "TimerUtil.Throttle: fn must be a function")
	assert(type(seconds) == "number" and seconds >= 0, "TimerUtil.Throttle: seconds must be non-negative")
	local lastRun = -math.huge
	return function(...: T...)
		local now = os.clock()
		if now - lastRun < seconds then
			return
		end
		lastRun = now
		fn(...)
	end
end

-- Wraps `fn` so it runs once, `seconds` after the last call in a burst, with
-- that last call's arguments. Each new call restarts the wait. Useful for
-- reacting once a value stops changing (search boxes, camera settling).
function TimerUtil.Trailing<T...>(fn: (T...) -> (), seconds: number): (T...) -> ()
	assert(type(fn) == "function", "TimerUtil.Trailing: fn must be a function")
	assert(type(seconds) == "number" and seconds >= 0, "TimerUtil.Trailing: seconds must be non-negative")
	local pending: thread? = nil
	return function(...: T...)
		if pending then
			pcall(task.cancel, pending)
		end
		local args = table.pack(...)
		pending = task.delay(seconds, function()
			pending = nil
			fn(table.unpack(args, 1, args.n))
		end)
	end
end

return TimerUtil
