local identity = require("agent.core.identity")
local turn = require("agent.core.turn")
local App = {}
App.__index = App
local sequence = 0

local function serial()
  sequence = sequence + 1
  return tostring(sequence)
end

local function copy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local result = {}
  seen[value] = result
  for k, v in pairs(value) do result[k] = copy(v, seen) end
  return result
end

-- Subscribers get an invalidation, never a mutable reference to state.
local function changed(doc)
  for token, callback in pairs(doc.listeners) do
    if doc.listeners[token] then pcall(callback, doc.ref) end
  end
end

function App:subscribe(ref, callback)
  local doc = self.docs[ref]
  if not doc or type(callback) ~= "function" then return nil, "invalid_subscription" end
  local token = {}
  doc.listeners[token] = callback
  return function() doc.listeners[token] = nil end
end

function App:open(spec)
  if type(spec) ~= "table" or not identity.valid(spec.profile) then return nil, "invalid_identity" end
  local profile = self.profiles[spec.profile]
  if type(profile) ~= "table" or not identity.valid(profile.adapter) or not identity.valid(profile.domain)
    or not identity.valid(spec.project) or not identity.valid(spec.id)
    or not identity.valid(spec.cwd) then return nil, "invalid_identity" end

  local backend = identity.backend(profile.adapter, spec.profile, profile.domain)
  local ref = identity.conversation(backend, spec.project, spec.id)
  local key = identity.connection(backend, spec.project)
  local link = self.links[key]
  if not link then
    link = {
      backend = backend, project = spec.project, cwd = spec.cwd, profile = profile,
      adapter = self.adapters[profile.adapter], docs = {},
    }
    self.links[key] = link
  elseif link.cwd ~= spec.cwd then
    return nil, "location_conflict"
  end
  if not self.docs[ref] then
    local doc = { link = link, ref = ref, profile = spec.profile, listeners = {} }
    self.docs[ref], link.docs[ref] = doc, doc
  end
  return ref
end

function App:view(ref)
  local doc = self.docs[ref]
  if not doc then return nil, "unknown_conversation" end
  local t, link = doc.current or {}, doc.link
  return {
    conversation = ref, project = link.project, profile = doc.profile, backend = link.backend,
    remote = doc.remote, namespace = doc.namespace, turn = t.id, operation = t.operation,
    revision = t.revision, submission = t.submission, status = t.status or "idle",
    messages = copy(t.messages or {}), error = t.error,
    interrupt = t.status == "running" and t.interrupt or nil,
  }
end

local function supported(link, action)
  local cap = link.adapter.capabilities
  local active = link.client and link.client.capabilities
  return type(cap) == "table" and cap[action] == true
    and (active == nil or (type(active) == "table" and active[action] == true))
end

local function conflict(t, reason)
  t.error, t.status, t.submission = reason, "unknown", "unknown"
  t.early, t.requests = {}, {}
  return true
end

local function settle(app, doc, t, err, ack)
  if t.error or t.submission == "rejected" then return false end
  if err then
    if t.submission ~= "waiting" then return false end
    local rejected = type(err) == "table" and err.code == "rejected"
    t.submission = rejected and "rejected" or "unknown"
    t.status = rejected and "failed" or "unknown"
    if rejected then t.early = {} end
    return true
  end

  if type(ack) ~= "table" or not identity.valid(ack.turn) then return false end
  if t.id and t.id ~= ack.turn then return conflict(t, "turn_conflict") end

  -- A notification may identify the turn before the callback learns the remote ID.
  -- Merge late metadata without restarting a completed turn or replaying a delta.
  local bound = false
  if ack.remote ~= nil then
    local namespace = ack.namespace == nil and "global" or ack.namespace
    if not identity.valid(ack.remote) or not identity.valid(namespace) then return false end
    local key = identity.remote(doc.link.backend, namespace, ack.remote)
    if (app.remotes[key] and app.remotes[key] ~= doc.ref) or
      (doc.remote and (doc.remote ~= ack.remote or doc.namespace ~= namespace)) then
      return conflict(t, "remote_conflict")
    end
    bound = not doc.remote
    app.remotes[key] = doc.ref
    doc.remote, doc.namespace = ack.remote, namespace
  end

  if t.submission == "accepted" then return bound end
  t.submission, t.status, t.id = "accepted", "running", ack.turn
  for _, event in ipairs(t.early) do turn.apply(t, event) end
  t.early = {}
  return true
end

local function close(client)
  if type(client) == "table" then pcall(client.close, "detach", function() end) end
end

local function detach(link)
  local client, cancel = link.client, link.cancel
  link.epoch, link.client, link.cancel = nil, nil, nil
  local notify = {}
  for _, doc in pairs(link.docs) do
    local t = doc.current
    if t and (t.status == "running" or t.submission == "waiting" or t.submission == "unknown") then
      if t.submission ~= "unknown" then notify[#notify + 1] = doc end
      turn.expire(t)
    end
  end
  if cancel then pcall(cancel) end
  close(client)
  for _, doc in ipairs(notify) do changed(doc) end
end

function App:disconnect(ref)
  local doc = self.docs[ref]
  if not doc then return nil, "unknown_conversation" end
  if doc.link.epoch then detach(doc.link) end
  return true
end

local function receive(app, link, epoch, event)
  if link.epoch ~= epoch or type(event) ~= "table" or event.origin ~= "live"
    or event.epoch ~= epoch or event.project ~= link.project or event.backend ~= link.backend then
    return false
  end
  if event.kind == "connection.lost" then detach(link); return true end
  local doc = link.docs[event.conversation]
  local t = doc and doc.current
  if not t or t.sent ~= epoch or t.operation ~= event.operation or type(event.data) ~= "table" then
    return false
  end
  local updated
  if event.kind == "submission.accepted" then
    if event.turn and event.turn ~= event.data.turn then return false end
    updated = settle(app, doc, t, nil, event.data)
  elseif t.submission == "waiting" or t.submission == "unknown" then
    if t.error or not identity.valid(event.turn) then return false end
    if event.kind ~= "pending.opened" and event.kind ~= "pending.resolved"
      and event.kind ~= "turn.finished" and event.kind ~= "turn.invalid" and event.kind ~= "message.delta" then return false end
    if #t.early >= 256 then
      updated = conflict(t, "missing_receipt")
    else
      t.early[#t.early + 1] = copy(event)
    end
  else
    updated = turn.apply(t, event)
  end
  if updated then changed(doc) end
  return updated == true
end

local function send(app, doc, epoch)
  local link, t = doc.link, doc.current
  if link.epoch ~= epoch or not t or not t.command then return end
  local command = t.command
  t.command = nil
  if not supported(link, "submit") then
    settle(app, doc, t, { code = "rejected" })
    t.error = "unsupported"
    return changed(doc)
  end
  t.sent = epoch
  local function done(err, ack)
    if link.epoch ~= epoch or doc.current ~= t then return end
    local updated = settle(app, doc, t, err, ack)
    if not updated and t.submission == "waiting" then updated = settle(app, doc, t, "invalid_receipt") end
    if updated then changed(doc) end
  end
  local ok = pcall(link.client.submit, command, done)
  if not ok then done("unknown") end
end

local function connect(app, link)
  local epoch, completed = serial(), false
  link.epoch = epoch
  local function done(err, client)
    if completed then return end
    completed = true
    if link.epoch ~= epoch then return close(client) end
    link.cancel = nil
    if err or type(client) ~= "table" or type(client.submit) ~= "function"
      or type(client.close) ~= "function" then
      close(client)
      return detach(link)
    end
    link.client = client
    for _, doc in pairs(link.docs) do send(app, doc, epoch) end
  end
  local binding = {
    backend = link.backend, project = link.project, cwd = link.cwd,
    launch = copy(link.profile), epoch = epoch,
  }
  local ok, cancel = pcall(link.adapter.connect, binding,
    function(event) return receive(app, link, epoch, event) end, done)
  if not ok then done("failed")
  elseif not completed and type(cancel) == "function" then
    if link.epoch == epoch then link.cancel = cancel else pcall(cancel) end
  end
end

function App:submit(ref, draft)
  local doc = self.docs[ref]
  if not doc then return nil, "unknown_conversation" end
  local link, previous = doc.link, doc.current
  local adapter = link.adapter
  if type(adapter) ~= "table" or adapter.id ~= link.profile.adapter then return nil, "missing_adapter" end
  if adapter.api_version ~= 1 then return nil, "incompatible_adapter" end
  if not supported(link, "submit") or type(adapter.connect) ~= "function" then return nil, "unsupported" end
  if previous then
    if previous.status == "unknown" then return nil, "needs_reconciliation" end
    if previous.status == "running" or previous.submission == "waiting" then return nil, "busy" end
  end
  if type(draft) ~= "table" or type(draft.parts) ~= "table" or #draft.parts == 0
    or (type(draft.revision) ~= "number" and not identity.valid(draft.revision)) then return nil, "invalid_draft" end
  local parts = {}
  for index, part in ipairs(draft.parts) do
    if type(part) ~= "table" or part.kind ~= "text" or type(part.text) ~= "string" then
      return nil, "unsupported_part"
    end
    parts[index] = { kind = "text", text = part.text }
  end
  for key in pairs(draft.parts) do
    if not parts[key] then return nil, "invalid_draft" end
  end
  local t = turn.new(serial(), draft.revision)
  doc.current = t
  t.command = {
    conversation = ref, operation = t.operation, revision = t.revision, parts = parts,
    remote = doc.remote, namespace = doc.namespace,
  }
  changed(doc)
  if doc.current ~= t or not t.command then return t.operation end
  if link.client then send(self, doc, link.epoch)
  elseif not link.epoch then connect(self, link) end
  return t.operation
end

-- Acknowledging a stop request does not settle the turn. A normal completion
-- can race the interrupt. Only the matching turn.finished is authoritative.
function App:interrupt(ref)
  local doc = self.docs[ref]
  if not doc then return nil, "unknown_conversation" end
  local t, link = doc.current, doc.link
  if not t or t.status ~= "running" then return nil, "not_running" end
  if not supported(link, "interrupt") or type(link.client.interrupt) ~= "function" then
    return nil, "unsupported"
  end
  if t.interrupt and t.interrupt ~= "rejected" then return nil, "already_requested" end
  t.interrupt = "sending"
  local delivered = false
  local function done(err)
    if delivered or doc.current ~= t or t.status ~= "running" or t.sent ~= link.epoch then return end
    delivered = true
    local rejected = type(err) == "table" and err.code == "rejected"
    t.interrupt = not err and "accepted" or rejected and "rejected" or "unknown"
    changed(doc)
  end
  local ok = pcall(link.client.interrupt, {
    conversation = ref, turn = t.id, operation = t.operation,
  }, done)
  if not ok then done("unknown") end
  if not delivered and doc.current == t and t.status == "running" then changed(doc) end
  return true
end

function App:pending()
  local items = {}
  for _, doc in pairs(self.docs) do
    for _, req in pairs(doc.current and doc.current.requests or {}) do
      if req then
        items[#items + 1] = {
          id = req.handle, conversation = doc.ref, turn = doc.current.id, prompt = req.prompt,
          choices = copy(req.choices), state = req.state,
        }
      end
    end
  end
  return items
end

function App:reply(handle, choice)
  if choice == nil then return nil, "cancelled" end
  for _, doc in pairs(self.docs) do
    local t, link = doc.current, doc.link
    for _, req in pairs(t and t.requests or {}) do
      if req and req.handle == handle then
        if req.state ~= "open" then return nil, "already_answered" end
        if not supported(link, "reply") or type(link.client.reply) ~= "function" then
          return nil, "unsupported"
        end
        local valid = false
        for _, value in ipairs(req.choices) do if value == choice then valid = true end end
        if not valid then return nil, "invalid_choice" end
        req.state = "sending"
        local function done(err)
          if t.requests[req.id] ~= req or req.state ~= "sending" then return end
          if err then req.state = "unknown" else t.requests[req.id] = false end
          changed(doc)
        end
        local ok = pcall(link.client.reply, {
          id = req.id, choice = choice, operation = t.operation, conversation = doc.ref, turn = t.id,
        }, done)
        if not ok then done("unknown") end
        if req.state == "sending" and t.requests[req.id] == req then changed(doc) end
        return true
      end
    end
  end
  return nil, "expired"
end

local M = { version = "0.2.0" }
function M.setup(opts)
  opts = opts or {}
  return setmetatable({
    adapters = copy(opts.adapters or {}), profiles = copy(opts.profiles or {}),
    docs = {}, links = {}, remotes = {},
  }, App)
end

return M
