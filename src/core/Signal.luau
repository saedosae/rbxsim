local Signal = {__type = "RBXScriptSignal", __sim = true}
Signal.__index = Signal
local Connection = {__type = "RBXScriptConnection", __sim = true}
Connection.__index = Connection

-- deferred = true (or "Deferred") mirrors SignalBehavior.Deferred: listeners run on the
-- scheduler's deferred queue instead of inside :Fire. The default stays Immediate.
function Signal.new(name, scheduler, deferred)
	return setmetatable({name = name, scheduler = scheduler, connections = {}, waiters = {},
		deferred = (deferred == true or deferred == "Deferred") or nil}, Signal)
end

local function detach(self)
	if not self.Connected then return end
	self.Connected = false
	local list = self.signal.connections
	local index = table.find(list, self)
	if index then table.remove(list, index) end
	self.signal, self.fn = nil, nil
end

-- An explicit Disconnect also drops handler calls still waiting on the deferred queue.
-- Once and Destroy detach without dropping them (SignalBehavior.Deferred).
function Connection:Disconnect()
	self.dropped = true
	detach(self)
end

-- Deliver events queued by FireQueued, in order, once something listens.
local function deliverPending(self)
	self.delivering = nil
	while self.pending and #self.connections > 0 do
		local args = table.remove(self.pending, 1)
		if #self.pending == 0 then self.pending = nil end
		self:Fire(table.unpack(args, 1, args.n))
	end
end

function Signal:Connect(fn)
	assert(type(fn) == "function", "Connect expects a function")
	local conn = setmetatable({Connected = not self.destroyed, signal = self, fn = fn}, Connection)
	if conn.Connected then
		local runOf = self.scheduler and self.scheduler.runOf
		if runOf then conn.run = runOf(fn) end
		table.insert(self.connections, conn)
		if self.pending and not self.delivering then
			self.delivering = true
			if self.scheduler then self.scheduler:defer(deliverPending, self) else deliverPending(self) end
		end
	end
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

-- RemoteEvents hold a limited number of events until the first handler connects.
local MAX_PENDING = 1024
function Signal:FireQueued(...)
	if #self.connections > 0 and not self.pending then return self:Fire(...) end
	if self.destroyed then return end
	self.pending = self.pending or {}
	if #self.pending < MAX_PENDING then table.insert(self.pending, table.pack(...)) end
end

function Signal:Fire(...)
	if #self.connections == 0 then return end
	local list = table.clone(self.connections)
	for i = #list, 1, -1 do
		local conn = list[i]
		if not conn.Connected then continue end
		if conn.run and conn.run.stopped then detach(conn) continue end
		local fn = conn.fn
		if conn.once then detach(conn) end
		if self.scheduler and self.deferred then
			self.scheduler:defer(fn, ...)
			local queue = self.scheduler.deferred
			queue[#queue].conn = conn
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
	self.destroyed, self.pending = true, nil
	self:DisconnectAll()
end

function Signal:DisconnectAll()
	for i = #self.connections, 1, -1 do detach(self.connections[i]) end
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
