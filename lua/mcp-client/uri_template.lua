local M = {}

local operators = {
  [""] = { prefix = "", separator = "," },
  ["+"] = { prefix = "", separator = ",", reserved = true },
  ["#"] = { prefix = "#", separator = ",", reserved = true },
  ["."] = { prefix = ".", separator = "." },
  ["/"] = { prefix = "/", separator = "/" },
  [";"] = { prefix = ";", separator = ";", named = true },
  ["?"] = { prefix = "?", separator = "&", named = true },
  ["&"] = { prefix = "&", separator = "&", named = true },
}

local reserved = ":/?#[]@!$&'()*+,;="

local function encode(value, keep_reserved)
  local encoded = value:gsub(".", function(char)
    if char:match("[A-Za-z0-9_.~%-]") or (keep_reserved and reserved:find(char, 1, true)) then
      return char
    end
    return string.format("%%%02X", char:byte())
  end)
  if keep_reserved then
    encoded = encoded:gsub("%%25(%x%x)", "%%%1")
  end
  return encoded
end

function M.parse(template)
  if type(template) ~= "string" or template == "" then
    return nil, "resource template must be a non-empty string"
  end
  local parts, variables, optional, seen = {}, {}, {}, {}
  local pos = 1
  while pos <= #template do
    local first, last, expression = template:find("{([^{}]+)}", pos)
    local literal = template:sub(pos, first and first - 1 or #template)
    if literal:find("[{}]") then
      return nil, "malformed resource template"
    end
    parts[#parts + 1] = literal
    if not first then
      break
    end
    local operator = expression:sub(1, 1)
    if operators[operator] then
      expression = expression:sub(2)
    else
      operator = ""
    end
    local names = vim.split(expression, ",", { plain = true })
    for _, name in ipairs(names) do
      if not name:match("^[A-Za-z0-9_][A-Za-z0-9_.]*$") then
        return nil, "unsupported resource template variable: " .. name
      end
      if not seen[name] then
        seen[name] = true
        variables[#variables + 1] = name
        optional[name] = operator == "?" or operator == "&" or operator == ";"
      elseif operator ~= "?" and operator ~= "&" and operator ~= ";" then
        optional[name] = false
      end
    end
    parts[#parts + 1] = { operator = operator, names = names }
    pos = last + 1
  end
  return { parts = parts, variables = variables, optional = optional }
end

function M.expand(template, values)
  local uri = {}
  for _, part in ipairs(template.parts) do
    if type(part) == "string" then
      uri[#uri + 1] = part
    else
      local operator = operators[part.operator]
      local items = {}
      for _, name in ipairs(part.names) do
        local value = values[name]
        if value ~= nil then
          value = encode(value, operator.reserved)
          if operator.named then
            value = name .. (value == "" and part.operator == ";" and "" or "=" .. value)
          end
          items[#items + 1] = value
        end
      end
      if #items > 0 then
        uri[#uri + 1] = operator.prefix .. table.concat(items, operator.separator)
      end
    end
  end
  return table.concat(uri)
end

function M.matcher(template)
  local pattern, names = { "^" }, {}
  local previous_variable = false
  for _, part in ipairs(template.parts) do
    if type(part) == "string" then
      pattern[#pattern + 1] = vim.pesc(part)
      if part ~= "" then
        previous_variable = false
      end
    else
      local prefix = part.operator
      if #part.names ~= 1 or (prefix ~= "" and prefix ~= "/") or (prefix == "" and previous_variable) then
        return nil, "native templates require separated {variable} or {/variable} expressions"
      end
      pattern[#pattern + 1] = prefix .. "([A-Za-z0-9_.~%%%-]*)"
      names[#names + 1] = part.names[1]
      previous_variable = true
    end
  end
  pattern[#pattern + 1] = "$"
  if #names > 32 then
    return nil, "native template has too many variables"
  end
  local matcher = table.concat(pattern)
  return function(uri)
    local matches = { uri:match(matcher) }
    if #matches == 0 then
      return nil
    end
    local values = {}
    for i, name in ipairs(names) do
      local encoded = matches[i]
      if encoded:gsub("%%%x%x", ""):find("%%") then
        return nil
      end
      local decoded = (encoded:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
      end))
      if values[name] ~= nil and values[name] ~= decoded then
        return nil
      end
      values[name] = decoded
    end
    return values
  end
end

return M
