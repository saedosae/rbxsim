local Scheduler = {}
Scheduler.__index = Scheduler

function Scheduler.new(opts)
	opts = opts or {}
	return setmetatable({
		now = 0, frame = 0, wallStart = os.clock(), epoch = opts.epoch or os.time(),
		onError = opts.onError, deferred = {}, deferredHead = 1, depth = 0, running = 0, timers = {}, waits = {}, nextToken = 0,
		jobs = setmetatable({}, { __mode = "k" }),
		contexts = setmetatable({}, { __mode = "k" }),
	}, Scheduler)
end

function Scheduler:clock() return self.now end
function Scheduler:unixNow() return self.epoch + self.now end

function Scheduler:_error(err, trace, label)
	if self.onError then
		local ok, problem = pcall(self.onError, err, trace, label)
		if not ok then warn(problem) end
	else
		warn(trace)
	end
end

function Scheduler:_thread(fn, label)
	if type(fn) == "thread" then return fn end
	assert(type(fn) == "function", "expected function or thread")
	local thread = coroutine.create(function(...)
		xpcall(fn, function(err)
			if not pcall(tostring, err) then err = "error object whose __tostring failed" end
			if type(label) == "table" then label.failed = tostring(err) end
			self:_error(err, debug.traceback(tostring(err), 2), label)
		end, ...)
	end)
	-- A script that disables itself may still start threads before it yields; those are not stopped.
	if type(label) == "table" and label.run and label.run.stopped then label = { vm = label.vm, script = label.script } end
	self.contexts[thread] = label
	return thread
end

-- Roblox drops the threads of a disabled script: whatever is waiting never resumes.
function Scheduler:_stopped(thread)
	local label = self.contexts[thread]
	return type(label) == "table" and label.run ~= nil and label.run.stopped == true
end

function Scheduler:stopRun(run)
	run.stopped = true
	local threads = {}
	for thread, label in self.contexts do
		if type(label) == "table" and label.run == run and coroutine.status(thread) == "suspended" then table.insert(threads, thread) end
	end
	for _, thread in threads do self:cancel(thread) end
end

local HOST_CALL = newproxy()

function Scheduler:hostCall(fn, arg)
	if self._hostThread == coroutine.running() and coroutine.isyieldable() then
		local ok, val = coroutine.yield(HOST_CALL, fn, arg)
		if not ok then
			error(val, 0)
		end
		return val
	end
	return fn(arg)
end

function Scheduler:resumeThread(thread, ...)
	if coroutine.status(thread) ~= "suspended" or self:_stopped(thread) then return false end
	local prevHost = self._hostThread
	local canBubble = self.running == 0 or prevHost == coroutine.running()
	self._hostThread = if canBubble then thread else nil
	self.running += 1
	local ok, a, b, c = coroutine.resume(thread, ...)
	self.running -= 1
	self._hostThread = prevHost
	while ok and a == HOST_CALL and coroutine.status(thread) == "suspended" do
		local callOk, callVal
		if self.running > 0 then
			callOk, callVal = coroutine.yield(HOST_CALL, b, c)
		else
			callOk, callVal = pcall(b, c)
		end
		self._hostThread = if canBubble then thread else nil
		self.running += 1
		ok, a, b, c = coroutine.resume(thread, callOk, callVal)
		self.running -= 1
		self._hostThread = prevHost
	end
	if not ok then
		self:_error(a, debug.traceback(thread, tostring(a)), self.contexts[thread])
	end
	return ok
end

function Scheduler:resumeUser(thread, ...)
	if type(thread) ~= "thread" then
		return coroutine.resume(thread, ...)
	end
	local prevHost = self._hostThread
	local canBubble = self.running == 0 or prevHost == coroutine.running()
	self._hostThread = if canBubble then thread else nil
	self.running += 1
	local results = table.pack(coroutine.resume(thread, ...))
	self.running -= 1
	self._hostThread = prevHost
	while results[1] and results[2] == HOST_CALL and coroutine.status(thread) == "suspended" do
		local callOk, callVal
		if self.running > 0 then
			callOk, callVal = coroutine.yield(HOST_CALL, results[3], results[4])
		else
			callOk, callVal = pcall(results[3], results[4])
		end
		self._hostThread = if canBubble then thread else nil
		self.running += 1
		results = table.pack(coroutine.resume(thread, callOk, callVal))
		self.running -= 1
		self._hostThread = prevHost
	end
	return table.unpack(results, 1, results.n)
end

function Scheduler:makeCoroutineLib()
	local co = table.clone(coroutine)
	co.resume = function(thread, ...)
		return self:resumeUser(thread, ...)
	end
	co.wrap = function(...)
		local thread = coroutine.create(...)
		return function(...)
			local results = table.pack(self:resumeUser(thread, ...))
			if not results[1] then
				error(results[2], 2)
			end
			return table.unpack(results, 2)
		end
	end
	return table.freeze(co)
end

-- True only inside a simulated thread. The host thread can yield too, but nothing resumes it.
function Scheduler:canYield()
	return self.running > 0 and coroutine.isyieldable()
end

function Scheduler:spawn(fn, ...)
	local thread = self:_thread(fn, "spawn")
	self:resumeThread(thread, ...)
	return thread
end

-- Roblox drops a deferred chain that keeps re-deferring itself instead of hanging the frame. The limit
-- covers task.defer as well as events, and is 80 (staff, devforum 1688115 and 1688124; the docs still say 10).
local MAX_DEFER_DEPTH = 80

function Scheduler:defer(fn, ...)
	local thread = self:_thread(fn, "defer")
	table.insert(self.deferred, {thread = thread, args = table.pack(...), depth = self.depth + 1})
	return thread
end

-- First index whose deadline is later than wakeAt.
local function upperBound(queue, wakeAt)
	local lo, hi = 1, #queue + 1
	while lo < hi do
		local mid = (lo + hi) // 2
		if queue[mid].wakeAt > wakeAt then hi = mid else lo = mid + 1 end
	end
	return lo
end

-- Keep equal deadlines in insertion order. Timers always cross a frame boundary, so
-- task.delay(0) and task.wait() resume on the next frame, never in the one that made them.
function Scheduler:_timer(entry)
	entry.frame = self.frame + 1
	self.jobs[entry.thread] = entry
	table.insert(self.timers, upperBound(self.timers, entry.wakeAt), entry)
end

function Scheduler:delay(sec, fn, ...)
	local thread = self:_thread(fn, "delay")
	self:_timer({thread = thread, wakeAt = self.now + math.max(0, sec or 0), args = table.pack(...)})
	return thread
end

function Scheduler:wait(sec)
	local thread = assert(coroutine.running(), "wait requires a coroutine")
	self:_timer({thread = thread, wakeAt = self.now + math.max(0, sec or 0), start = self.now})
	return coroutine.yield()
end

function Scheduler:cancel(thread)
	local job = self.jobs[thread]
	if job then
		self.jobs[thread] = nil
		local queue = self.timers
		local i = upperBound(queue, job.wakeAt) - 1
		while queue[i] and queue[i].wakeAt == job.wakeAt do
			if queue[i] == job then table.remove(queue, i) break end
			i -= 1
		end
	end
	local matching = {}
	for token, info in self.waits do
		if info.thread == thread then
			table.insert(matching, { token = token, info = info })
		end
	end
	for _, entry in matching do
		self:clearWait(entry.token)
		if entry.info.cancel then entry.info.cancel() end
	end
	-- Deferred and due entries need no removal: a closed thread is skipped when its turn comes.
	if coroutine.status(thread) == "suspended" then pcall(coroutine.close, thread) end
end

function Scheduler:flushDeferred()
	local outer = self.depth
	while true do
		local head = self.deferredHead
		local job = self.deferred[head]
		if not job then break end
		self.deferred[head] = false
		self.deferredHead = head + 1
		if job.conn and job.conn.dropped then
			pcall(coroutine.close, job.thread)
			continue
		end
		if job.depth > MAX_DEFER_DEPTH then
			local err = `Maximum event re-entrancy depth exceeded ({MAX_DEFER_DEPTH})`
			self:_error(err, err, self.contexts[job.thread])
			continue
		end
		self.depth = job.depth
		self:resumeThread(job.thread, table.unpack(job.args, 1, job.args.n))
		self.depth = outer
	end
	table.clear(self.deferred)
	self.deferredHead = 1
end

function Scheduler:step(dt)
	self.now += dt
	self.frame += 1
	self:flushDeferred()
	-- Everything a resumed thread schedules belongs to a later frame, so one batch is complete.
	local timers, due, keep = self.timers, {}, 1
	local last = upperBound(timers, self.now) - 1
	for i = 1, last do
		local job = timers[i]
		if job.frame <= self.frame then
			table.insert(due, job)
		else
			timers[keep] = job
			keep += 1
		end
	end
	if #due > 0 then
		local total = #timers
		table.move(timers, last + 1, total, keep)
		for i = total - #due + 1, total do timers[i] = nil end
	end
	for _, job in due do
		if self.jobs[job.thread] == job then self.jobs[job.thread] = nil end
		if job.start then
			self:resumeThread(job.thread, self.now - job.start)
		else
			self:resumeThread(job.thread, table.unpack(job.args, 1, job.args.n))
		end
		self:flushDeferred()
	end
end

function Scheduler:registerWait(info)
	self.nextToken += 1
	self.waits[self.nextToken] = info
	return self.nextToken
end

function Scheduler:clearWait(token) self.waits[token] = nil end

function Scheduler:getPendingWaits()
	local out = {}
	for _, info in self.waits do table.insert(out, info) end
	return out
end

function Scheduler:makeTaskLib(label)
	local lib = {
		wait = function(sec) return self:wait(sec) end,
		cancel = function(thread)
			assert(type(thread) == "thread", "invalid argument #1 to 'cancel' (thread expected)")
			local status = coroutine.status(thread)
			if status == "running" or status == "normal" then error("cannot cancel thread", 2) end
			self:cancel(thread)
		end,
		synchronize = function() end, desynchronize = function() end,
	}
	for _, method in {"spawn", "defer"} do
		lib[method] = function(fn, ...)
			return self[method](self, self:_thread(fn, label or method), ...)
		end
	end
	lib.delay = function(sec, fn, ...)
		return self:delay(sec, self:_thread(fn, label or "delay"), ...)
	end
	return lib
end

return Scheduler
