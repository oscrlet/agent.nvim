-- Length framing keeps user supplied IDs unambiguous without relying on path rules.
local M = {}

function M.valid(id)
  return type(id) == "string" and id ~= ""
end

local function key(...)
  local parts = { ... }
  for i, value in ipairs(parts) do parts[i] = #value .. ":" .. value end
  return table.concat(parts)
end

function M.backend(adapter, profile, domain)
  return key(adapter, profile, domain)
end

function M.connection(backend, project)
  return key(backend, project)
end

function M.conversation(backend, project, id)
  return key(backend, project, id)
end

function M.remote(backend, namespace, id)
  return key(backend, namespace, id)
end

return M
