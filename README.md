# agent.nvim

Version 0.2.0 · experimental adapter API 1

This initial release contains the in-memory session core. It depends only on Lua 5.1-compatible language features. Loading it installs no commands, keymaps, jobs or autocmds. Buffer editing, persistence, migration, backend transports, and request timeouts belong to other components.

## Load and test

Add the checkout to Neovim's runtimepath or add its `lua/?.lua` and `lua/?/init.lua` to Lua's search path. From the checkout run either command.

```sh
nvim --headless -u NONE -i NONE -n -l tests/run.lua
lua tests/run.lua
```

The test script also accepts an absolute path from any directory. It uses only its own code and two deterministic adapters.

## Host

```lua
local app = require("agent").setup({
  adapters = { example = adapter },
  profiles = { work = { adapter = "example", domain = "service/account" } },
})
local ref = assert(app:open({project = "project-7", profile = "work", id = "draft-3", cwd = "/repo"}))
local unsubscribe = app:subscribe(ref, function(changed_ref)
  local state = app:view(changed_ref)
  -- Read a fresh snapshot. The host controls scheduling and drawing.
end)
local op = assert(app:submit(ref, {revision = 1, parts = {{kind = "text", text = "Hello"}}}))
-- When leaving this view
unsubscribe()
```

- Each setup returns an independent application. The host supplies stable, non-secret project IDs, profile names, account/service domains and local conversation IDs. No identity is inferred from the working directory. Keep domain mappings immutable. Missing identities and conflicting working directories fail before launch.
- Opening is lazy. Submitting returns a local operation ID. The host saves the draft first and consumes only the identical revision after observing `submission == "accepted"`. A send in progress blocks another send. Definite rejection allows a new explicit attempt. Uncertain delivery, conflicting remote bindings and sequence gaps block retries pending reconciliation. This release has no automated history recovery.
- `app:view(ref)` returns the latest operation with its revision, submission, turn status, messages and optional error. The host owns history. `app:subscribe(ref, callback)` returns an unsubscribe function and sends invalidations synchronously on changes, without an initial call.
- `app:pending()` returns snapshots of active requests. Pass the opaque item ID and an offered choice to `app:reply(item.id, choice)`. A nil choice cancels selection and retains the request. In-flight and uncertain responses cannot be approved again. The host must render choices and determine user intent.
- `app:interrupt(ref)` targets one running operation when the adapter advertises `interrupt = true`. The client implements `interrupt({conversation, operation, turn}, done)`. Only `done({code = "rejected"})` allows another explicit attempt. Acknowledgement and uncertainty both block resending. Inspect `view.interrupt` while running and wait for the terminal event to determine the actual outcome.
- `app:disconnect(ref)` detaches the **entire shared connection** for the project and backend profile, expiring requests in every affected conversation. Do not call it to close a view. It never interrupts a remote task. Local operation IDs and pending handles must never be persisted or reused across application instances.
- Synchronous failures return `nil, reason`. Exceptions during adapter submission or reply are treated as uncertain delivery. All exposed views and submitted text are copied.

A `turn.invalid` event marks only the affected operation as unknown when a final answer conflicts with the stream. Other conversations on the connection can continue.

## Adapter

Declare `id`, `api_version = 1`, `capabilities = {submit = true, reply = true}` and `connect(binding, emit, done)`. Reply support is optional. Connect receives the backend key, project, cwd, immutable epoch identifier and a copy of the launch profile. Return an optional cancellation function. Complete with `done(err, client)`. A client can narrow capabilities by supplying a complete capabilities table. Use plain functions, not methods.

| Client operation | Contract |
| --- | --- |
| `submit(command, done)` | Command includes conversation, operation, revision, text parts and optional remote/namespace. Acknowledge with `done(nil, {turn = "t", remote = "r"})`. The remote ID is optional and the namespace defaults to `global` within one backend. Use `done({code = "rejected"})` only for proven non-delivery. Report timeouts as other errors |
| `reply(request, done)` | Check the original request ID, choice, turn, operation and conversation. Call `done(nil)` only when resolved. Error leaves the response uncertain |
| `close("detach", done)` | Detach resources and complete once. Stale callback generations are ignored |

Emit live events with these routing fields copied unchanged.

```lua
emit({
  origin = "live", backend = binding.backend, project = binding.project, epoch = binding.epoch,
  conversation = command.conversation, operation = command.operation, turn = "t",
  kind = "message.delta", message = "m", seq = 1, data = {text = "result"},
})
```

- `submission.accepted` carries the same data as a receipt, including `data.turn`. A late valid receipt on the same connection can resolve an uncertain send. Up to 256 pre-receipt events are held for that operation. Overflow blocks automatic recovery.
- `message.delta` uses a per-message positive sequence starting at one. A gap invalidates the active turn. Duplicate sequence numbers are ignored.
- `pending.opened` uses `data = {id = 7, prompt = "Continue?", choices = {"yes", "no"}}`. `pending.resolved` uses `data = {id = 7}`. An ID is unique within one operation. Replay never creates requests.
- `turn.finished` carries `data.status` of `success`, `failed` or `interrupted`. Terminal events expire open requests.
- `connection.lost` needs only live origin, backend, project and epoch. It acts on the shared connection. Explicit recovery after disconnection is outside this initial contract.

## Changes

0.1.0 adds lazy adapter registration, scoped identifiers, receipt matching, stream sequencing, request handling and subscriptions.
