local identity = require("agent.core.identity")
local M = {}

local function valid_request(id)
  return identity.valid(id) or (type(id) == "number" and id % 1 == 0)
end

local function begin_request(turn, data)
  if not valid_request(data.id) or turn.requests[data.id] ~= nil then return false end
  if type(data.prompt) ~= "string" or type(data.choices) ~= "table" or #data.choices == 0 then
    return false
  end
  local choices = {}
  for i, value in ipairs(data.choices) do
    if not identity.valid(value) then return false end
    choices[i] = value
  end
  turn.requests[data.id] = {
    id = data.id, prompt = data.prompt, choices = choices, state = "open",
    handle = turn.operation .. "/" .. tostring(turn.next_request),
  }
  turn.next_request = turn.next_request + 1
  return true
end

local function append(turn, event)
  local seq, id, text = event.seq, event.message, event.data.text
  if not identity.valid(id) or type(text) ~= "string" or type(seq) ~= "number"
    or seq < 1 or seq % 1 ~= 0 then return false end
  local stream = turn.streams[id]
  local last = stream and stream.seq or 0
  if seq <= last then return false end
  if seq ~= last + 1 then
    -- A fragment was lost. Never present a truncated response as complete.
    turn.status, turn.requests, turn.error = "unknown", {}, "sequence_gap"
    return true
  end
  if not stream then
    stream = { id = id, text = "" }
    turn.streams[id] = stream
    turn.messages[#turn.messages + 1] = stream
  end
  stream.seq, stream.text = seq, stream.text .. text
  return true
end

local finished = { success = true, failed = true, interrupted = true }

-- Requests are scoped to this operation. A false entry is a tombstone, including
-- for a resolution received before its corresponding open notification.
function M.apply(turn, event)
  if turn.status ~= "running" or event.turn ~= turn.id then return false end
  local data = event.data
  if event.kind == "message.delta" then
    return append(turn, event)
  elseif event.kind == "pending.opened" then
    return begin_request(turn, data)
  elseif event.kind == "pending.resolved" and valid_request(data.id) then
    local was_open = turn.requests[data.id]
    turn.requests[data.id] = false
    return not not was_open
  elseif event.kind == "turn.invalid" then
    turn.status, turn.requests, turn.error = "unknown", {}, "inconsistent_response"
    return true
  elseif event.kind == "turn.finished" and finished[data.status] then
    turn.status, turn.requests = data.status, {}
    return true
  end
  return false
end

function M.new(operation, revision)
  return {
    operation = operation, revision = revision, submission = "waiting", status = "idle",
    messages = {}, streams = {}, requests = {}, next_request = 1, early = {},
  }
end

function M.expire(turn)
  if turn.submission == "waiting" then turn.submission = turn.sent and "unknown" or "rejected" end
  if turn.submission == "unknown" or turn.status == "running" then turn.status = "unknown" end
  turn.requests, turn.early, turn.command = {}, {}, nil
end

return M
