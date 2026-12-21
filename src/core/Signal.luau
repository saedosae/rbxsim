local Signal = {__type = "RBXScriptSignal"}
Signal.__index = Signal
local Connection = {__type = "RBXScriptConnection"}
Connection.__index = Connection

-- deferred = true (or "Deferred") mirrors SignalBehavior.Deferred: listeners run on the
-- scheduler's deferred queue instead of inside :Fire. The default stays Immediate.
function Signal.new(name, scheduler, deferred)
	return setmetatable({name = name, scheduler = scheduler, connections = {}, waiters = {},
		deferred = (deferred == true or deferred == "Deferred") or nil}, Signal)
end

function Connection:Disconnect()
	if not self.Connected then return end
	self.Connected = false
	local list = self.signal.connections
	local index = table.find(list, self)
	if index then table.remove(list, index) end
	self.signal, self.fn = nil, nil
end

function Signal:Connect(fn)
	assert(type(fn) == "function", "Connect expects a function")
	local conn = setmetatable({Connected = not self.destroyed, signal = self, fn = fn}, Connection)
	if conn.Connected then table.insert(self.connections, conn) end
	return conn
end

function Signal:Once(fn)
	local conn = self:Connect(fn)
	conn.once = true
	return conn
end

function Signal:Wait()
	local thread = assert(coroutine.running(), "Signal:Wait requires a coroutine")
	assert(not self.destroyed, "cannot wait on a destroyed signal")
	self.waiters = self.waiters or {}
	self.waiters[thread] = true
	self:Once(function(...)
		if self.waiters then self.waiters[thread] = nil end
		if self.scheduler then
			self.scheduler:resumeThread(thread, ...)
		elseif coroutine.status(thread) == "suspended" then
			local ok, err = coroutine.resume(thread, ...)
			if not ok then warn(err) end
		end
	end)
	return coroutine.yield()
end

function Signal:Fire(...)
	for _, conn in table.clone(self.connections) do
		if not conn.Connected then continue end
		local fn = conn.fn
		if conn.once then conn:Disconnect() end
		if self.scheduler and self.deferred then
			self.scheduler:defer(fn, ...)
		elseif self.scheduler then
			self.scheduler:spawn(fn, ...)
		else
			local ok, err = coroutine.resume(coroutine.create(fn), ...)
			if not ok then warn(err) end
		end
	end
end

function Signal:GetConnectionCount() return #self.connections end

function Signal:Destroy()
	self.destroyed = true
	for i = #self.connections, 1, -1 do self.connections[i]:Disconnect() end
	if self.waiters then
		local pending = self.waiters
		self.waiters = {}
		for thread in pending do
			if self.scheduler then
				self.scheduler:cancel(thread)
			elseif coroutine.status(thread) == "suspended" then
				pcall(coroutine.close, thread)
			end
		end
	end
end

return Signal
