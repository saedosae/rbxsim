local Scheduler = {}
Scheduler.__index = Scheduler

function Scheduler.new(opts)
	opts = opts or {}
	return setmetatable({
		now = 0, frame = 0, wallStart = os.clock(), epoch = opts.epoch or os.time(),
		onError = opts.onError, deferred = {}, timers = {}, waits = {}, nextToken = 0,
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
			self:_error(err, debug.traceback(tostring(err), 2), label)
		end, ...)
	end)
	self.contexts[thread] = label
	return thread
end

function Scheduler:resumeThread(thread, ...)
	if coroutine.status(thread) ~= "suspended" then return false end
	local ok, err = coroutine.resume(thread, ...)
	if not ok then
		self:_error(err, debug.traceback(thread, tostring(err)), self.contexts[thread])
	end
	return ok
end

function Scheduler:spawn(fn, ...)
	local thread = self:_thread(fn, "spawn")
	self:resumeThread(thread, ...)
	return thread
end

function Scheduler:defer(fn, ...)
	local thread = self:_thread(fn, "defer")
	table.insert(self.deferred, {thread = thread, args = table.pack(...)})
	return thread
end

-- Keep equal deadlines in insertion order. Sleepers always cross a frame boundary.
function Scheduler:_timer(entry)
	local queue = self.timers
	local i = #queue + 1
	while i > 1 and queue[i-1].wakeAt > entry.wakeAt do i -= 1 end
	table.insert(queue, i, entry)
end

function Scheduler:delay(sec, fn, ...)
	local thread = self:_thread(fn, "delay")
	self:_timer({thread = thread, wakeAt = self.now + math.max(0, sec or 0), args = table.pack(...)})
	return thread
end

function Scheduler:wait(sec)
	local thread = assert(coroutine.running(), "wait requires a coroutine")
	self:_timer({thread = thread, wakeAt = self.now + math.max(0, sec or 0),
		start = self.now, frame = self.frame + 1})
	return coroutine.yield()
end

function Scheduler:cancel(thread)
	for _, queue in {self.timers, self.deferred} do
		for i = #queue, 1, -1 do
			if queue[i].thread == thread then table.remove(queue, i) end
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
	if coroutine.status(thread) == "suspended" then pcall(coroutine.close, thread) end
end

function Scheduler:flushDeferred()
	local count = 0
	while #self.deferred > 0 do
		count += 1
		assert(count <= 10000, "deferred task loop exceeded 10000 iterations")
		local job = table.remove(self.deferred, 1)
		self:resumeThread(job.thread, table.unpack(job.args, 1, job.args.n))
	end
end

function Scheduler:step(dt)
	self.now += dt
	self.frame += 1
	self:flushDeferred()
	local count = 0
	while true do
		local i = 1
		while self.timers[i] and (self.timers[i].frame or 0) > self.frame do i += 1 end
		local job = self.timers[i]
		if not job or job.wakeAt > self.now then break end
		count += 1
		assert(count <= 10000, "timer loop exceeded 10000 iterations")
		table.remove(self.timers, i)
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
		cancel = function(thread) self:cancel(thread) end,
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
