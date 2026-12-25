-- Protobuf text format: tokenizer, parser, serializer and pure message helpers.
-- Parsed scalars keep their source text, so unchanged content round-trips.

local Prototext = {}

--- Scalar field value.
---@class PrototextScalar
---@field kind "scalar"
---@field type "string"|"number"|"bool"|"identifier"
---@field value string|number|boolean
---@field source string?

--- Field of a message; a repeated field is several entries with the same key.
---@class PrototextEntry
---@field key string
---@field value PrototextScalar|PrototextMessage

--- Message as an ordered list of entries.
---@class PrototextMessage
---@field kind "message"
---@field entries PrototextEntry[]

--- Lexical token.
---@class PrototextToken
---@field kind "string"|"number"|"identifier"|"symbol"|"end"
---@field value any
---@field source string
---@field position integer
---@field has_raw_line_break boolean?

--- Largest difference between numbers that count as equal; Handoff writes three decimals.
local NUMBER_TOLERANCE = 0.001

--- Indentation per nesting level in serialized output.
local INDENTATION = "  "

--- Characters decoded from single-character escapes.
local SIMPLE_ESCAPES = {
  a = "\a",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
  v = "\v",
  ["\\"] = "\\",
  ["'"] = "'",
  ['"'] = '"',
  ["?"] = "?",
}

--- Escape sequences written when serializing strings.
local ESCAPED_CHARACTERS = {
  ["\a"] = "\\a",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
  ["\v"] = "\\v",
  ["\\"] = "\\\\",
  ["'"] = "\\'",
  ['"'] = '\\"',
}

--- Float keywords, matched case-insensitively.
local SPECIAL_FLOAT_VALUES = {
  inf = math.huge,
  infinity = math.huge,
  nan = 0 / 0,
}

--- Punctuation tokens.
local SYMBOLS = {
  ["{"] = true,
  ["}"] = true,
  ["<"] = true,
  [">"] = true,
  [":"] = true,
  ["["] = true,
  ["]"] = true,
  [","] = true,
  [";"] = true,
}

--- Closing symbol for each message opening symbol.
local CLOSING_SYMBOLS = {
  ["{"] = "}",
  ["<"] = ">",
}

--- Returns the 1-based line number of a position.
---@param text string
---@param position integer
---@return integer
local function line_number_at(text, position)
  local line_number = 1
  for _ in text:sub(1, position - 1):gmatch("\n") do
    line_number = line_number + 1
  end
  return line_number
end

--- Prefixes an error message with the line number of a position.
---@param text string
---@param position integer
---@param message string
---@return string
local function format_error(text, position, message)
  return "line " .. line_number_at(text, position) .. ": " .. message
end

--- Returns the next position that is not whitespace or a `#` comment.
---@param text string
---@param position integer
---@return integer
local function skip_whitespace_and_comments(text, position)
  while position <= #text do
    local whitespace_end = select(2, text:find("^%s+", position))
    if whitespace_end then
      position = whitespace_end + 1
    elseif text:sub(position, position) == "#" then
      local line_end = text:find("\n", position, true)
      position = line_end and line_end + 1 or #text + 1
    else
      return position
    end
  end
  return position
end

--- Decodes the escape sequence starting at a backslash.
---@param text string
---@param backslash_position integer
---@return string? decoded
---@return integer|string next_position_or_error
local function decode_escape(text, backslash_position)
  local escape_position = backslash_position + 1
  local escape_character = text:sub(escape_position, escape_position)

  local octal_digits = text:match("^[0-7][0-7]?[0-7]?", escape_position)
  if octal_digits then
    local byte = tonumber(octal_digits, 8)
    if byte > 255 then
      return nil, "octal escape \\" .. octal_digits .. " is out of range"
    end
    return string.char(byte), escape_position + #octal_digits
  end

  if escape_character == "x" or escape_character == "X" then
    local hexadecimal_digits = text:match("^%x%x?", escape_position + 1)
    if not hexadecimal_digits then
      return nil, "\\x escape without hexadecimal digits"
    end
    return string.char(tonumber(hexadecimal_digits, 16)), escape_position + 1 + #hexadecimal_digits
  end

  local simple_escape = SIMPLE_ESCAPES[escape_character]
  if simple_escape then
    return simple_escape, escape_position + 1
  end

  return nil, "unsupported escape \\" .. escape_character
end

--- Returns the length of the line break at a position: 2 for CRLF, 1 for LF or CR, 0 otherwise.
---@param text string
---@param position integer
---@return integer
local function line_break_length(text, position)
  local character = text:sub(position, position)
  if character == "\r" and text:sub(position + 1, position + 1) == "\n" then
    return 2
  elseif character == "\n" or character == "\r" then
    return 1
  end
  return 0
end

--- Reads a single- or double-quoted string token; a raw line break inside it is read as `\n`.
---@param text string
---@param start_position integer
---@return PrototextToken? token
---@return integer|string next_position_or_error
local function read_string_token(text, start_position)
  local quote = text:sub(start_position, start_position)
  local parts = {}
  local has_raw_line_break = false
  local position = start_position + 1

  while position <= #text do
    local character = text:sub(position, position)
    local break_length = line_break_length(text, position)
    if character == quote then
      local token = {
        kind = "string",
        value = table.concat(parts),
        source = text:sub(start_position, position),
        position = start_position,
        has_raw_line_break = has_raw_line_break,
      }
      return token, position + 1
    elseif break_length > 0 then
      parts[#parts + 1] = "\n"
      has_raw_line_break = true
      position = position + break_length
    elseif character == "\\" then
      local decoded, next_position_or_error = decode_escape(text, position)
      if not decoded then
        return nil, format_error(text, position, next_position_or_error)
      end
      parts[#parts + 1] = decoded
      position = next_position_or_error
    else
      parts[#parts + 1] = character
      position = position + 1
    end
  end

  return nil, format_error(text, start_position, "unterminated string")
end

--- Converts number text to a number, ignoring a float `f` suffix.
---@param source string
---@return number?
local function parse_number_source(source)
  local is_hexadecimal = source:find("^[%-+]?0[xX]") ~= nil
  local without_suffix = is_hexadecimal and source or source:gsub("[fF]$", "")
  return tonumber(without_suffix)
end

--- Reads a number token, including signed exponents.
---@param text string
---@param start_position integer
---@return PrototextToken? token
---@return integer|string next_position_or_error
local function read_number_token(text, start_position)
  local word = text:match("^[%-+]?[%d%.][%w%.]*", start_position)
  if word and word:find("[eE]$") then
    local exponent = text:match("^[%-+]%d+[fF]?", start_position + #word)
    word = exponent and word .. exponent or word
  end

  local value = parse_number_source(word)
  if value == nil then
    return nil, format_error(text, start_position, "invalid number '" .. word .. "'")
  end
  return { kind = "number", value = value, source = word, position = start_position }, start_position + #word
end

--- Reads an identifier or a special float such as `-inf`.
---@param text string
---@param start_position integer
---@return PrototextToken? token
---@return integer|string next_position_or_error
local function read_word_token(text, start_position)
  local sign, word = text:match("^([%-+]?)([%a_][%w_%.]*)", start_position)
  local source = sign .. word
  local special_value = SPECIAL_FLOAT_VALUES[word:lower()]

  if special_value then
    local value = sign == "-" and -special_value or special_value
    return { kind = "number", value = value, source = source, position = start_position }, start_position + #source
  end
  if sign ~= "" then
    return nil, format_error(text, start_position, "unexpected sign before '" .. word .. "'")
  end
  return { kind = "identifier", value = word, source = word, position = start_position }, start_position + #word
end

--- Reads the token at a position.
---@param text string
---@param position integer
---@return PrototextToken? token
---@return integer|string next_position_or_error
local function read_token(text, position)
  local character = text:sub(position, position)
  if SYMBOLS[character] then
    return { kind = "symbol", value = character, source = character, position = position }, position + 1
  elseif character == '"' or character == "'" then
    return read_string_token(text, position)
  elseif text:find("^[%-+]?[%d%.]", position) then
    return read_number_token(text, position)
  elseif text:find("^[%-+]?[%a_]", position) then
    return read_word_token(text, position)
  end
  return nil, format_error(text, position, "unexpected character '" .. character .. "'")
end

--- Splits text into tokens, terminated by an `end` token.
---@param text string
---@return PrototextToken[]? tokens
---@return string? error
local function tokenize(text)
  local tokens = {}
  local position = skip_whitespace_and_comments(text, 1)

  while position <= #text do
    local token, next_position_or_error = read_token(text, position)
    if not token then
      return nil, next_position_or_error
    end
    tokens[#tokens + 1] = token
    position = skip_whitespace_and_comments(text, next_position_or_error)
  end

  tokens[#tokens + 1] = { kind = "end", value = "", source = "", position = #text + 1 }
  return tokens
end

--- Creates a message.
---@param entries PrototextEntry[]?
---@return PrototextMessage
function Prototext.message(entries)
  return { kind = "message", entries = entries or {} }
end

--- Creates a number scalar; it has no source text, so it is serialized with `tostring`.
---@param value number
---@return PrototextScalar
function Prototext.number_scalar(value)
  return { kind = "scalar", type = "number", value = value }
end

--- Creates a string scalar; it has no source text, so it is serialized escaped.
---@param value string
---@return PrototextScalar
function Prototext.string_scalar(value)
  return { kind = "scalar", type = "string", value = value }
end

--- Creates a string scalar for embedded protobuf text, one quoted string per line like Defold writes it.
---@param value string
---@return PrototextScalar
function Prototext.embedded_text_scalar(value)
  local sources = {}
  for line in value:gmatch("[^\n]*\n?") do
    if line ~= "" then
      sources[#sources + 1] = '"' .. Prototext.escape_string(line) .. '"'
    end
  end
  local source = #sources > 0 and table.concat(sources, "\n") or '""'
  return { kind = "scalar", type = "string", value = value, source = source }
end

--- Converts a value token to a scalar; `true` and `false` become booleans.
---@param token PrototextToken
---@return PrototextScalar
local function scalar_from_token(token)
  if token.kind == "identifier" and (token.value == "true" or token.value == "false") then
    return { kind = "scalar", type = "bool", value = token.value == "true", source = token.source }
  end
  return { kind = "scalar", type = token.kind, value = token.value, source = token.source }
end

--- Parses tokens into the root message.
---@param text string
---@param tokens PrototextToken[]
---@return PrototextMessage? message
---@return string? error
local function parse_tokens(text, tokens)
  local index = 1

  --- Returns the token at the cursor.
  ---@return PrototextToken
  local function current_token()
    return tokens[index]
  end

  --- Returns the token at the cursor and moves past it.
  ---@return PrototextToken
  local function advance()
    local token = tokens[index]
    index = index + 1
    return token
  end

  --- Returns a parse error located at a token.
  ---@param token PrototextToken
  ---@param message string
  ---@return nil
  ---@return string error
  local function fail(token, message)
    return nil, format_error(text, token.position, message)
  end

  --- Checks whether a token is the given symbol.
  ---@param token PrototextToken
  ---@param symbol string
  ---@return boolean
  local function is_symbol(token, symbol)
    return token.kind == "symbol" and token.value == symbol
  end

  --- Declared ahead: messages nest recursively.
  local parse_message_body

  --- Parses a scalar; adjacent strings are concatenated.
  ---@return PrototextScalar? scalar
  ---@return string? error
  local function parse_scalar()
    local token = advance()
    if token.kind == "string" then
      local values = { token.value }
      local sources = { token.source }
      local has_raw_line_break = token.has_raw_line_break
      while current_token().kind == "string" do
        local continuation = advance()
        values[#values + 1] = continuation.value
        sources[#sources + 1] = continuation.source
        has_raw_line_break = has_raw_line_break or continuation.has_raw_line_break
      end
      -- Source with a raw line break is dropped so the string is serialized escaped; adjacent strings stay on their own lines.
      local source = not has_raw_line_break and table.concat(sources, "\n") or nil
      return { kind = "scalar", type = "string", value = table.concat(values), source = source }
    elseif token.kind == "number" or token.kind == "identifier" then
      return scalar_from_token(token)
    end
    return fail(token, "expected a value, found '" .. token.source .. "'")
  end

  --- Parses a `{ ... }` or `< ... >` message.
  ---@return PrototextMessage? message
  ---@return string? error
  local function parse_nested_message()
    local opening = advance()
    local closing = CLOSING_SYMBOLS[opening.value]
    local message, parse_error = parse_message_body(closing)
    if not message then
      return nil, parse_error
    end
    local closing_token = advance()
    if not is_symbol(closing_token, closing) then
      return fail(opening, "missing '" .. closing .. "' for this message")
    end
    return message
  end

  --- Parses a nested message or a scalar.
  ---@return (PrototextScalar|PrototextMessage)? value
  ---@return string? error
  local function parse_value()
    local token = current_token()
    if is_symbol(token, "{") or is_symbol(token, "<") then
      return parse_nested_message()
    end
    return parse_scalar()
  end

  --- Parses a `[ ... ]` list, appending one entry per value.
  ---@param key string
  ---@param entries PrototextEntry[]
  ---@return true? parsed
  ---@return string? error
  local function parse_list(key, entries)
    advance()
    if is_symbol(current_token(), "]") then
      advance()
      return true
    end
    while true do
      local value, parse_error = parse_value()
      if not value then
        return nil, parse_error
      end
      entries[#entries + 1] = { key = key, value = value }
      local separator = advance()
      if is_symbol(separator, "]") then
        return true
      elseif not is_symbol(separator, ",") then
        return fail(separator, "expected ',' or ']' in list")
      end
    end
  end

  --- Parses one field and appends it to the entries.
  ---@param entries PrototextEntry[]
  ---@return true? parsed
  ---@return string? error
  local function parse_entry(entries)
    local key_token = advance()
    if key_token.kind ~= "identifier" then
      return fail(key_token, "expected a field name, found '" .. key_token.source .. "'")
    end

    local token = current_token()
    if is_symbol(token, ":") then
      advance()
      if is_symbol(current_token(), "[") then
        return parse_list(key_token.value, entries)
      end
      local value, parse_error = parse_value()
      if not value then
        return nil, parse_error
      end
      entries[#entries + 1] = { key = key_token.value, value = value }
      return true
    elseif is_symbol(token, "{") or is_symbol(token, "<") then
      local message, parse_error = parse_nested_message()
      if not message then
        return nil, parse_error
      end
      entries[#entries + 1] = { key = key_token.value, value = message }
      return true
    end
    return fail(token, "expected ':' or '{' after '" .. key_token.value .. "'")
  end

  --- Parses entries up to the closing symbol, or to the end of text for the root.
  ---@param closing string?
  ---@return PrototextMessage? message
  ---@return string? error
  parse_message_body = function(closing)
    local entries = {}
    while true do
      local token = current_token()
      if token.kind == "end" then
        if closing then
          return fail(token, "unexpected end of text, missing '" .. closing .. "'")
        end
        return Prototext.message(entries)
      elseif closing and is_symbol(token, closing) then
        return Prototext.message(entries)
      elseif is_symbol(token, ",") or is_symbol(token, ";") then
        advance()
      else
        local parsed, parse_error = parse_entry(entries)
        if not parsed then
          return nil, parse_error
        end
      end
    end
  end

  return parse_message_body(nil)
end

--- Parses protobuf text; malformed text gives a `line N: ...` error.
---@param text string
---@return PrototextMessage? message
---@return string? error
function Prototext.parse(text)
  local tokens, tokenize_error = tokenize(text or "")
  if not tokens then
    return nil, tokenize_error
  end
  return parse_tokens(text or "", tokens)
end

--- Formats a byte as a three-digit octal escape.
---@param byte_value integer
---@return string
local function octal_escape(byte_value)
  local hundreds = math.floor(byte_value / 64)
  local tens = math.floor(byte_value / 8) % 8
  local units = byte_value % 8
  return "\\" .. hundreds .. tens .. units
end

--- Escapes a string like protobuf's printer: C escapes, octal for other non-printable bytes.
---@param value string
---@return string
function Prototext.escape_string(value)
  local parts = {}
  for index = 1, #value do
    local character = value:sub(index, index)
    local byte_value = character:byte()
    if ESCAPED_CHARACTERS[character] then
      parts[#parts + 1] = ESCAPED_CHARACTERS[character]
    elseif byte_value < 32 or byte_value >= 127 then
      parts[#parts + 1] = octal_escape(byte_value)
    else
      parts[#parts + 1] = character
    end
  end
  return table.concat(parts)
end

--- Serializes a scalar, preferring its source text.
---@param scalar PrototextScalar
---@param indentation string Put before the lines of a string split into adjacent strings.
---@return string
local function serialize_scalar(scalar, indentation)
  if scalar.source then
    local indented_source = scalar.source:gsub("\n", "\n" .. indentation)
    return indented_source
  elseif scalar.type == "string" then
    return '"' .. Prototext.escape_string(tostring(scalar.value)) .. '"'
  elseif scalar.type == "bool" then
    return scalar.value and "true" or "false"
  end
  return tostring(scalar.value)
end

--- Appends the serialized lines of a message's entries.
---@param message PrototextMessage
---@param indentation string
---@param lines string[]
local function append_message_lines(message, indentation, lines)
  for _, entry in ipairs(message.entries) do
    if entry.value.kind == "scalar" then
      lines[#lines + 1] = indentation .. entry.key .. ": " .. serialize_scalar(entry.value, indentation) .. "\n"
    else
      lines[#lines + 1] = indentation .. entry.key .. " {\n"
      append_message_lines(entry.value, indentation .. INDENTATION, lines)
      lines[#lines + 1] = indentation .. "}\n"
    end
  end
end

--- Serializes a message to protobuf text.
---@param message PrototextMessage
---@return string
function Prototext.serialize(message)
  local lines = {}
  append_message_lines(message, "", lines)
  return table.concat(lines)
end

--- Returns all values of a field.
---@param message PrototextMessage
---@param key string
---@return (PrototextScalar|PrototextMessage)[]
function Prototext.values(message, key)
  local values = {}
  for _, entry in ipairs(message.entries) do
    if entry.key == key then
      values[#values + 1] = entry.value
    end
  end
  return values
end

--- Returns the message values of a field.
---@param message PrototextMessage
---@param key string
---@return PrototextMessage[]
function Prototext.messages(message, key)
  local messages = {}
  for _, value in ipairs(Prototext.values(message, key)) do
    if value.kind == "message" then
      messages[#messages + 1] = value
    end
  end
  return messages
end

--- Returns the decoded value of a field's first scalar.
---@param message PrototextMessage
---@param key string
---@return any
function Prototext.scalar_value(message, key)
  for _, entry in ipairs(message.entries) do
    if entry.key == key and entry.value.kind == "scalar" then
      return entry.value.value
    end
  end
  return nil
end

--- Checks whether a message has a field.
---@param message PrototextMessage
---@param key string
---@return boolean
function Prototext.has_key(message, key)
  for _, entry in ipairs(message.entries) do
    if entry.key == key then
      return true
    end
  end
  return false
end

--- Compares two values structurally, ignoring scalar source text.
---@param first PrototextScalar|PrototextMessage
---@param second PrototextScalar|PrototextMessage
---@return boolean
function Prototext.equal(first, second)
  if first.kind ~= second.kind then
    return false
  elseif first.kind == "scalar" then
    return first.type == second.type and first.value == second.value
  elseif #first.entries ~= #second.entries then
    return false
  end
  for index, entry in ipairs(first.entries) do
    local other_entry = second.entries[index]
    if entry.key ~= other_entry.key or not Prototext.equal(entry.value, other_entry.value) then
      return false
    end
  end
  return true
end

--- Compares two decoded values; numbers may differ by rounding.
---@param first string|number|boolean
---@param second string|number|boolean
---@return boolean
function Prototext.is_value_equal(first, second)
  if type(first) == "number" and type(second) == "number" then
    return math.abs(first - second) <= NUMBER_TOLERANCE
  end
  return first == second
end

--- Returns the position of a field in a field order.
---@param field_order string[]?
---@param key string
---@return integer?
local function field_order_index(field_order, key)
  for index, ordered_key in ipairs(field_order or {}) do
    if ordered_key == key then
      return index
    end
  end
  return nil
end

--- Returns where a new field goes to keep the field order; unordered fields go last.
---@param entries PrototextEntry[]
---@param key string
---@param field_order string[]?
---@return integer
local function insertion_position(entries, key, field_order)
  local key_order = field_order_index(field_order, key)
  if not key_order then
    return #entries + 1
  end

  local after_preceding_field = nil
  local before_following_field = nil
  for index, entry in ipairs(entries) do
    local entry_order = field_order_index(field_order, entry.key)
    if entry_order and entry_order < key_order then
      after_preceding_field = index + 1
    elseif entry_order and entry_order > key_order and not before_following_field then
      before_following_field = index
    end
  end
  return after_preceding_field or before_following_field or #entries + 1
end

--- Returns a copy with a field's values replaced, in place of the first occurrence or by field order.
---@param message PrototextMessage
---@param key string
---@param values (PrototextScalar|PrototextMessage)[]
---@param field_order string[]?
---@return PrototextMessage
function Prototext.with_values(message, key, values, field_order)
  local entries = {}
  local inserted = false

  --- Appends the new values to the entries.
  local function insert_values()
    for _, value in ipairs(values) do
      entries[#entries + 1] = { key = key, value = value }
    end
    inserted = true
  end

  for _, entry in ipairs(message.entries) do
    if entry.key == key then
      if not inserted then
        insert_values()
      end
    else
      entries[#entries + 1] = entry
    end
  end

  if inserted then
    return Prototext.message(entries)
  end

  local position = insertion_position(entries, key, field_order)
  local result = {}
  for index = 1, position - 1 do
    result[#result + 1] = entries[index]
  end
  for _, value in ipairs(values) do
    result[#result + 1] = { key = key, value = value }
  end
  for index = position, #entries do
    result[#result + 1] = entries[index]
  end
  return Prototext.message(result)
end

--- Returns a copy with a field set to a single value.
---@param message PrototextMessage
---@param key string
---@param value PrototextScalar|PrototextMessage
---@param field_order string[]?
---@return PrototextMessage
function Prototext.with_value(message, key, value, field_order)
  return Prototext.with_values(message, key, { value }, field_order)
end

--- Returns a copy without a field.
---@param message PrototextMessage
---@param key string
---@return PrototextMessage
function Prototext.without_key(message, key)
  return Prototext.with_values(message, key, {})
end

return Prototext
