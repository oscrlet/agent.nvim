-- Standalone, no editor globals, runtimepath, fixtures or external services.
local root = debug.getinfo(1, "S").source:sub(2):match("^(.*[/\\])tests[/\\]run.lua$") or "./"
package.path = root .. "lua/?.lua;" .. root .. "lua/?/init.lua"
local agent = require("agent")

local total = 0
local function test(name, run)
  run()
  total = total + 1
  print("ok " .. total .. " - " .. name)
end

local function fails(expected, result, err)
  assert(result == nil and err == expected, tostring(result) .. ", " .. tostring(err))
end

local function backend(name, deferred)
  local links = {}
  local adapter = { id = name, api_version = 1, capabilities = { submit = true, reply = true } }
  function adapter.connect(binding, emit, done)
    local link = { commands = {}, replies = {}, binding = binding }
    links[#links + 1] = link
    local client = {}
    function client.submit(command, callback)
      link.commands[#link.commands + 1] = { command, callback }
    end
    function client.reply(request, callback)
      link.replies[#link.replies + 1] = { request, callback }
    end
    function client.close(mode, callback)
      link.closed = mode
      callback()
    end
    function link.ready(err) done(err, client) end
    function link.accept(index, remote, namespace)
      link.commands[index or 1][2](nil, { turn = "t", remote = remote or "r", namespace = namespace })
    end
    function link.event(kind, data, override, index)
      local command = link.commands[index or 1][1]
      local event = {
        kind = kind, data = data, turn = "t", message = "m", seq = 1, origin = "live",
        backend = binding.backend, epoch = binding.epoch, project = binding.project,
        conversation = command.conversation, operation = command.operation,
      }
      for k, v in pairs(override or {}) do event[k] = v end
      return emit(event)
    end
    link.client = client
    if not deferred then link.ready() end
    return function() link.cancelled = true end
  end
  return adapter, links
end

local function setup(deferred)
  local a, a_links = backend("a", deferred)
  local b, b_links = backend("b")
  local app = agent.setup({
    adapters = { a = a, b = b },
    profiles = {
      first = { adapter = "a", domain = "one" },
      second = { adapter = "b", domain = "one" },
      other = { adapter = "a", domain = "two" },
    },
  })
  return app, a_links, b_links
end
local function open(app, profile, id, project, cwd)
  return assert(app:open({
    project = project or "P", profile = profile or "first", id = id or "draft", cwd = cwd or "/任意 project",
  }))
end
local function draft(text)
  return { revision = 1, parts = { { kind = "text", text = text or "hi" } } }
end
local question = { id = 7, prompt = "Continue?", choices = { "yes", "no" } }

test("same local, remote, turn and request IDs across two adapters and profiles", function()
  local app, a, b = setup()
  local r1, r2, r3 = open(app), open(app, "second"), open(app, "other")
  assert(r1 == open(app) and r1 ~= r2 and r2 ~= r3 and r3 ~= r1)
  assert(#a == 0 and #b == 0)
  for _, ref in ipairs({ r1, r2, r3 }) do assert(app:submit(ref, draft())) end
  for _, link in ipairs({ a[1], b[1], a[2] }) do
    link.accept()
    assert(link.event("pending.opened", question))
  end
  local ids = {}
  for _, item in ipairs(app:pending()) do ids[item.conversation] = item.id end
  assert(#app:pending() == 3)
  assert(app:reply(ids[r3], "yes"))
  assert(#a[2].replies == 1 and #b[1].replies == 0 and #a[1].replies == 0)
  assert(a[2].replies[1][1].id == 7)
  assert(a[2].replies[1][1].conversation == r3)
  a[2].replies[1][2]()
  assert(#app:pending() == 2)
  assert(app:view(r1).remote == "r" and app:view(r2).remote == "r")
end)

test("framed IDs, pinned cwd, remote collision and explicit namespace", function()
  local app, a = setup()
  assert(open(app, "first", "b:c", "a") ~= open(app, "first", "c", "a:b"))
  local r = open(app)
  fails("location_conflict", app:open({ project = "P", profile = "first", id = "draft", cwd = "/moved" }))
  local alt = open(app, "first", "draft", "new-project")
  local third = open(app, "first", "third")
  assert(app:submit(r, draft()))
  assert(app:submit(alt, draft()))
  assert(app:submit(third, draft()))
  a[1].accept()
  a[2].accept()
  a[1].accept(2, "r", "project")
  assert(app:view(alt).error == "remote_conflict")
  assert(app:view(r).remote == "r" and app:view(third).namespace == "project")
  fails("needs_reconciliation", app:submit(alt, draft()))
end)

test("deferred connect freezes drafts and shares one transport", function()
  local app, a = setup(true)
  local r, other = open(app), open(app, "first", "local2")
  local original = draft()
  assert(app:submit(r, original))
  original.parts[1].text = "newer edit"
  assert(app:submit(other, draft()))
  fails("busy", app:submit(r, draft()))
  assert(#a == 1 and #a[1].commands == 0)
  a[1].ready()
  a[1].ready()
  assert(#a[1].commands == 2)
  for _, command in ipairs(a[1].commands) do assert(command[1].parts[1].text == "hi") end
end)

test("cancelled connect cannot leak an old send into a new generation", function()
  local app, a = setup(true)
  local r, other = open(app), open(app, "first", "local2")
  assert(app:submit(r, draft()))
  assert(app:disconnect(r))
  assert(a[1].cancelled)
  assert(app:view(r).submission == "rejected")
  assert(app:submit(other, draft()))
  a[1].ready()
  assert(a[1].closed == "detach")
  assert(app:disconnect(other))
  assert(a[2].cancelled)
  assert(app:submit(other, draft()))
  a[3].ready()
  assert(#a[3].commands == 1 and a[3].commands[1][1].conversation == other)
end)

test("only valid live events advance a bound operation, duplicate callbacks are inert", function()
  local app, a = setup()
  local r, notifications = open(app), 0
  local stop = app:subscribe(r, function(changed)
    if changed == r then notifications = notifications + 1 end
  end)
  assert(app:submit(r, draft()))
  local link = a[1]
  for _, fields in ipairs({ { origin = "replay" }, { epoch = "old" }, { project = "B" },
    { backend = "wrong" }, { conversation = "wrong" }, { operation = "wrong" } }) do
    assert(not link.event("pending.opened", question, fields))
  end
  link.event("message.delta", { text = "early " })
  assert(#app:view(r).messages == 0 and notifications == 1)
  assert(link.event("submission.accepted", { turn = "t", remote = "r" }))
  link.accept()
  link.commands[1][2]("bad")
  assert(app:view(r).messages[1].text == "early " and notifications == 2)
  assert(not link.event("message.delta", { text = "duplicate" }))
  assert(not link.event("pending.opened", question, { turn = "wrong" }))
  assert(#app:pending() == 0 and notifications == 2)
  assert(link.event("message.delta", { text = "early " }, { seq = 2 }))
  local view = app:view(r)
  assert(view.messages[1].text == "early early " and notifications == 3)
  view.messages[1].text = "local"
  assert(app:view(r).messages[1].text == "early early ")
  stop()
  assert(link.event("turn.finished", { status = "success" }))
  assert(not link.event("pending.opened", question))
  assert(app:view(r).status == "success" and notifications == 3)
  assert(app:submit(r, draft()))
  assert(link.commands[2][1].remote == "r")
  link.accept(2)
  assert(not link.event("turn.finished", { status = "failed" }))
  assert(app:view(r).status == "running")
end)

test("cancel preserves request, invalid choice and replay never grant approval", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  local link = a[1]
  link.accept()
  assert(link.event("pending.opened", question))
  local item = app:pending()[1]
  fails("cancelled", app:reply(item.id, nil))
  item.choices[1] = "bogus"
  fails("invalid_choice", app:reply(item.id, "bogus"))
  assert(#link.replies == 0 and #app:pending() == 1)
  assert(app:reply(item.id, "no"))
  fails("already_answered", app:reply(item.id, "yes"))
  link.replies[1][2]("timeout")
  fails("already_answered", app:reply(item.id, "yes"))
  assert(app:pending()[1].state == "unknown")
  assert(link.event("pending.resolved", { id = 7 }))
  assert(not link.event("pending.opened", question))
  assert(#link.replies == 1 and #app:pending() == 0)
end)

test("pending handles expire on disconnect and terminal events, late callbacks cannot answer twice", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  local link = a[1]
  link.accept()
  link.event("pending.opened", question)
  local item = app:pending()[1]
  assert(link.event("connection.lost", {}))
  assert(#app:pending() == 0)
  fails("expired", app:reply(item.id, "yes"))
  assert(link.closed == "detach")
  local other = open(app, "first", "other")
  assert(app:submit(other, draft()))
  a[2].accept(1, "fresh")
  a[2].event("pending.opened", question)
  local fresh = app:pending()[1]
  assert(fresh.id ~= item.id)
  assert(not link.event("pending.resolved", { id = 7 }))
  assert(app:reply(fresh.id, "no"))
  a[2].event("turn.finished", { status = "interrupted" })
  a[2].replies[1][2]()
  assert(#app:pending() == 0)
  fails("expired", app:reply(fresh.id, "yes"))
end)

test("uncertain send blocks retries until a reliable receipt, message gaps stay unknown", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  local link = a[1]
  link.commands[1][2]("timeout")
  fails("needs_reconciliation", app:submit(r, draft()))
  assert(link.event("submission.accepted", { turn = "t", remote = "r" }))
  assert(link.event("message.delta", { text = "lost" }, { seq = 2 }))
  assert(not link.event("turn.finished", { status = "success" }))
  assert(app:view(r).status == "unknown" and #link.commands == 1)
end)

test("incompatible, missing and unsupported adapters have no side effects", function()
  local bad, links = backend("bad")
  bad.api_version = 2
  local app = agent.setup({ adapters = { bad = bad }, profiles = {
    first = { adapter = "bad", domain = "work" },
    absent = { adapter = "off", domain = "work" },
  } })
  fails("incompatible_adapter", app:submit(open(app), draft()))
  fails("missing_adapter", app:submit(open(app, "absent"), draft()))
  assert(#links == 0)
  local other, a = setup(true)
  local ref = open(other)
  assert(other:submit(ref, draft()))
  a[1].client.capabilities = { submit = true }
  a[1].ready()
  a[1].accept()
  a[1].event("pending.opened", question)
  fails("unsupported", other:reply(other:pending()[1].id, "yes"))
  assert(#a[1].replies == 0)
end)

test("invalid input and malformed acknowledgements cannot leave the UI waiting", function()
  local app, a = setup()
  fails("invalid_identity", app:open(false))
  fails("invalid_identity", app:open({ project = "P", profile = "first", id = {}, cwd = "/cwd" }))
  local r = open(app)
  fails("unsupported_part", app:submit(r, { revision = 1, parts = { 12 } }))
  fails("invalid_draft", app:submit(r, { revision = 1, parts = { [2] = {} } }))
  assert(#a == 0)
  assert(app:submit(r, draft()))
  a[1].commands[1][2](nil, {})
  assert(app:view(r).submission == "unknown")
  assert(a[1].event("submission.accepted", { turn = "t" }))
  assert(not a[1].event("pending.opened", { id = 7, prompt = "?", choices = { false } }))
  assert(not a[1].event("message.delta", { text = 123 }))
  assert(not a[1].event("turn.finished", false))
  assert(#app:pending() == 0 and app:view(r).status == "running")
end)

test("receipt buffer overflow cannot silently discard output then report success", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  for i = 1, 257 do a[1].event("message.delta", { text = "hi" }, { seq = i }) end
  a[1].accept()
  assert(not a[1].event("turn.finished", { status = "success" }))
  assert(app:view(r).error == "missing_receipt" and app:view(r).status == "unknown")
end)

test("asynchronous reply invalidates once and prevents reentrant approval", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  a[1].accept()
  a[1].event("pending.opened", question)
  local handle = app:pending()[1].id
  local states, blocked = {}, nil
  app:subscribe(r, function()
    local request = app:pending()[1]
    states[#states + 1] = request and request.state or "resolved"
    if request then blocked = select(2, app:reply(handle, "no")) end
  end)
  assert(app:reply(handle, "yes"))
  assert(blocked == "already_answered" and #a[1].replies == 1)
  a[1].replies[1][2]()
  a[1].replies[1][2]()
  assert(table.concat(states, ",") == "sending,resolved")
end)

test("late binding enriches the receipt once without restarting a completed turn", function()
  local app, a = setup()
  local r = open(app)
  assert(app:submit(r, draft()))
  local link = a[1]
  assert(link.event("submission.accepted", { turn = "t" }))
  assert(link.event("turn.finished", { status = "success" }))
  local updates = 0
  app:subscribe(r, function() updates = updates + 1 end)
  link.accept(1, "thread-a")
  link.accept(1, "thread-a")
  assert(updates == 1 and app:view(r).remote == "thread-a" and app:view(r).status == "success")
  assert(app:submit(r, draft()))
  assert(link.commands[2][1].remote == "thread-a")
  link.accept(2, "thread-a")
  assert(link.event("pending.opened", question, nil, 2))
  assert(link.event("submission.accepted", { turn = "t", remote = "thread-b" }, nil, 2))
  assert(app:view(r).error == "remote_conflict" and app:view(r).remote == "thread-a")
  assert(#app:pending() == 0)
end)

test("synchronous connection loss releases cancellation handle returned afterwards", function()
  local adapter = backend("a")
  local count = 0
  function adapter.connect(binding, emit)
    emit({ origin = "live", kind = "connection.lost", backend = binding.backend,
      project = binding.project, epoch = binding.epoch })
    return function() count = count + 1 end
  end
  local app = agent.setup({ adapters = { a = adapter }, profiles = { first = { adapter = "a", domain = "test" } } })
  local r = open(app)
  assert(app:submit(r, draft()))
  assert(app:view(r).submission == "rejected")
  assert(app:disconnect(r))
  assert(count == 1)
end)

test("interrupt is scoped, waits for a terminal event and ignores late replies", function()
  local app, a = setup()
  local r, other = open(app), open(app, "first", "other")
  fails("not_running", app:interrupt(r))
  local op = assert(app:submit(r, draft()))
  local link = a[1]
  fails("not_running", app:interrupt(r))
  link.accept()
  fails("unsupported", app:interrupt(r))
  app.adapters.a.capabilities.interrupt = true
  local calls = {}
  function link.client.interrupt(cmd, done)
    assert(cmd.conversation == r and cmd.turn == "t" and cmd.operation == op)
    calls[#calls + 1] = done
  end
  assert(app:submit(other, draft()))
  link.accept(2, "other")
  assert(app:interrupt(r))
  fails("already_requested", app:interrupt(r))
  calls[1]({ code = "rejected" })
  assert(app:view(r).interrupt == "rejected")
  assert(app:interrupt(r))
  calls[1]()
  assert(app:view(r).interrupt == "sending")
  calls[2]()
  assert(app:view(r).status == "running" and app:view(r).interrupt == "accepted")
  fails("already_requested", app:interrupt(r))
  assert(link.event("turn.finished", { status = "interrupted" }))
  assert(app:view(r).status == "interrupted" and not app:view(r).interrupt)
  assert(app:view(other).status == "running" and not app:view(other).interrupt)
  op = assert(app:submit(r, draft()))
  link.accept(3)
  assert(app:interrupt(r))
  assert(link.event("turn.finished", { status = "success" }, nil, 3))
  op = assert(app:submit(r, draft()))
  link.accept(4)
  calls[3]("unknown")
  assert(not app:view(r).interrupt and app:view(r).status == "running")
  assert(app:interrupt(r))
  calls[4]("unknown")
  fails("already_requested", app:interrupt(r))
  assert(app:view(r).interrupt == "unknown")
  assert(app:disconnect(r))
  assert(app:view(r).status == "unknown" and not app:view(r).interrupt)
end)

test("invalid stream before receipt quarantines only that operation", function()
  local app, a = setup()
  local one, two = open(app), open(app, "first", "other")
  assert(app:submit(one, draft()))
  assert(app:submit(two, draft()))
  local link = a[1]
  link.accept(2, "other")
  link.event("pending.opened", question)
  link.event("turn.invalid", { reason = "inconsistent_response" })
  link.accept()
  assert(app:view(one).status == "unknown" and app:view(one).error == "inconsistent_response")
  assert(not link.event("turn.finished", {status = "success"}))
  assert(#app:pending() == 0)
  fails("needs_reconciliation", app:submit(one, draft()))
  assert(link.event("turn.finished", {status = "success"}, nil, 2))
  assert(app:view(two).status == "success" and not link.closed)
end)

print("PASS agent contract (" .. total .. ")")
