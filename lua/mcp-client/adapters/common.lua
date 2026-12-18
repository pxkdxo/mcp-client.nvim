local M = {}

function M.names(separator)
  local aliases, owners = {}, {}
  return function(client, tool)
    local identity = client.tool_policy and client.tool_policy.id or client.id
    local key = vim.json.encode({ identity, tool })
    if aliases[key] then
      return aliases[key]
    end

    local name = "mcp_" .. client.name .. separator .. tool
    if #name > 64 or name:find("[^A-Za-z0-9_-]") or name:sub(1, 6) == "mcp_x_" or owners[name] then
      local label = (client.name .. separator .. tool):gsub("[^A-Za-z0-9_-]", "_")
      name = "mcp_x_" .. label:sub(1, 32) .. "_" .. vim.fn.sha256(key):sub(1, 25)
    end
    owners[name], aliases[key] = key, name
    return name
  end
end

function M.instructions(client)
  local instructions = client.instructions
  if type(instructions) == "string" and instructions:find("%S") then
    return string.format("Usage instructions supplied by MCP server %s:\n%s", client.name, instructions)
  end
end

local schema_maps = {
  ["$defs"] = true,
  definitions = true,
  dependentSchemas = true,
  patternProperties = true,
  properties = true,
}
local schema_lists = { allOf = true, anyOf = true, oneOf = true, prefixItems = true }
local child_schemas = {
  additionalProperties = true,
  contains = true,
  ["else"] = true,
  ["if"] = true,
  items = true,
  ["not"] = true,
  propertyNames = true,
  ["then"] = true,
  unevaluatedItems = true,
  unevaluatedProperties = true,
}
local omitted = {
  ["$comment"] = true,
  ["$id"] = true,
  ["$schema"] = true,
  deprecated = true,
  examples = true,
  readOnly = true,
  writeOnly = true,
  ["x-mcp-header"] = true,
}

function M.schema(schema)
  if type(schema) ~= "table" then
    return schema
  end
  local clean = vim.empty_dict()
  for keyword, value in pairs(schema) do
    if keyword == "const" then
      if schema.enum == nil then
        clean.enum = { value }
      else
        clean[keyword] = value
      end
    elseif not omitted[keyword] then
      if type(value) == "table" and (schema_maps[keyword] or schema_lists[keyword]) then
        local children = schema_maps[keyword] and vim.empty_dict() or {}
        for key, child in pairs(value) do
          children[key] = M.schema(child)
        end
        clean[keyword] = children
      elseif child_schemas[keyword] then
        clean[keyword] = M.schema(value)
      else
        clean[keyword] = value
      end
    end
  end
  return clean
end

return M
