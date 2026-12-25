-- Hierarchy matching: pairs pasted items (GUI nodes or game objects) with existing ones by id.
-- Pure: works on plain ids and parent ids, without knowing the file format.

--- Item of a hierarchy.
---@class HierarchyItem
---@field id string
---@field parent string?
---@field is_locked boolean? Never matched or reported, such as a node inside a template.

--- Pairs of incoming and existing items.
---@class HierarchyMatch
---@field existing_ids table<string, string> Existing id by incoming id.
---@field root_ids table<string, boolean> Incoming ids of the fragment's roots.
---@field scope table<string, boolean> Existing ids under the matched roots, including them.

local Hierarchy = {}

--- Most ids named in one message.
local MAXIMUM_LISTED_IDS = 15

--- Escapes a string for use in a Lua pattern.
---@param text string
---@return string
local function escape_pattern(text)
  local escaped_text = text:gsub("%W", "%%%0")
  return escaped_text
end

--- Checks whether an existing id is the incoming id with a number added by an earlier paste.
---@param existing_id string
---@param incoming_id string
---@return boolean
local function is_numbered_id(existing_id, incoming_id)
  local pattern = "^" .. escape_pattern(incoming_id) .. "_%d+$"
  return existing_id:find(pattern) ~= nil
end

--- Checks whether an existing id is the incoming id with a prefix, as in an export of the whole screen.
---@param existing_id string
---@param incoming_id string
---@return boolean
local function is_prefixed_id(existing_id, incoming_id)
  local suffix = "_" .. incoming_id
  return #existing_id > #suffix and existing_id:sub(-#suffix) == suffix
end

--- Ways an existing id can correspond to an incoming one, strongest first.
local ID_RULES = {
  function(existing_id, incoming_id) return existing_id == incoming_id end,
  is_numbered_id,
  is_prefixed_id,
}

--- Returns the first free `<base_id>_N`.
---@param base_id string
---@param is_taken fun(candidate: string): boolean
---@return string
function Hierarchy.resolve_unique_id(base_id, is_taken)
  local suffix = 1
  while is_taken(base_id .. "_" .. suffix) do
    suffix = suffix + 1
  end
  return base_id .. "_" .. suffix
end

--- Formats ids for a message, cutting long lists.
---@param ids string[]
---@return string
function Hierarchy.format_ids(ids)
  local listed_ids = {}
  for index = 1, math.min(#ids, MAXIMUM_LISTED_IDS) do
    listed_ids[index] = ids[index]
  end
  local text = table.concat(listed_ids, ", ")
  if #ids > MAXIMUM_LISTED_IDS then
    text = text .. " and " .. (#ids - MAXIMUM_LISTED_IDS) .. " more"
  end
  return text
end

--- Indexes items by id; the first occurrence wins.
---@param items HierarchyItem[]
---@return table<string, HierarchyItem>
local function index_by_id(items)
  local items_by_id = {}
  for _, item in ipairs(items) do
    items_by_id[item.id] = items_by_id[item.id] or item
  end
  return items_by_id
end

--- Returns the ids of the given items and everything under them.
---@param items HierarchyItem[]
---@param root_ids table<string, boolean>
---@return table<string, boolean>
local function collect_descendant_ids(items, root_ids)
  local items_by_id = index_by_id(items)
  local descendant_ids = {}
  for _, item in ipairs(items) do
    local visited = {}
    local current = item
    while current and not visited[current.id] do
      if root_ids[current.id] then
        descendant_ids[item.id] = true
        break
      end
      visited[current.id] = true
      current = current.parent and items_by_id[current.parent]
    end
  end
  return descendant_ids
end

--- Returns the only existing id that satisfies a rule, or nil when there is none or several.
---@param existing_items HierarchyItem[]
---@param incoming_id string
---@param rule fun(existing_id: string, incoming_id: string): boolean
---@return string?
local function find_single_id(existing_items, incoming_id, rule)
  local found_id = nil
  local count = 0
  for _, item in ipairs(existing_items) do
    if rule(item.id, incoming_id) then
      found_id = item.id
      count = count + 1
    end
  end
  return count == 1 and found_id or nil
end

--- Finds the existing item a fragment root stands for, by the strongest rule that gives one result.
---@param existing_items HierarchyItem[]
---@param incoming_id string
---@return string?
local function find_root_id(existing_items, incoming_id)
  local found_id = nil
  for _, rule in ipairs(ID_RULES) do
    found_id = found_id or find_single_id(existing_items, incoming_id, rule)
  end
  return found_id
end

--- Returns the items that pass a check.
---@param items HierarchyItem[]
---@param predicate fun(item: HierarchyItem): boolean
---@return HierarchyItem[]
local function filter_items(items, predicate)
  local result = {}
  for _, item in ipairs(items) do
    if predicate(item) then
      result[#result + 1] = item
    end
  end
  return result
end

--- Pairs fragment roots with existing items: the selected item first, then the ones under it.
---@param existing_items HierarchyItem[]
---@param incoming_roots HierarchyItem[]
---@param selected_id string?
---@return table<string, string> existing_ids
local function match_roots(existing_items, incoming_roots, selected_id)
  local scope = selected_id and collect_descendant_ids(existing_items, { [selected_id] = true }) or nil
  local candidates = filter_items(existing_items, function(item)
    return not item.is_locked and (scope == nil or scope[item.id] == true)
  end)
  local selected_items = filter_items(candidates, function(item)
    return item.id == selected_id
  end)

  local existing_ids = {}
  for _, root in ipairs(incoming_roots) do
    local selected_match = #incoming_roots == 1 and find_root_id(selected_items, root.id) or nil
    existing_ids[root.id] = selected_match or find_root_id(candidates, root.id)
  end
  return existing_ids
end

--- Returns the prefix that existing ids have over incoming ones, judging by a matched root.
---@param existing_ids table<string, string>
---@return string? prefix
local function find_id_prefix(existing_ids)
  local prefix = nil
  for incoming_id, existing_id in pairs(existing_ids) do
    if is_prefixed_id(existing_id, incoming_id) then
      prefix = existing_id:sub(1, #existing_id - #incoming_id)
    end
  end
  return prefix
end

--- Pairs incoming items with existing ones. Roots are looked up at the selected item, the rest under the matched roots.
---@param existing_items HierarchyItem[]
---@param incoming_items HierarchyItem[]
---@param selected_id string?
---@return HierarchyMatch? match Nil when no root has a counterpart.
function Hierarchy.match(existing_items, incoming_items, selected_id)
  local incoming_by_id = index_by_id(incoming_items)
  local incoming_roots = filter_items(incoming_items, function(item)
    return not (item.parent and incoming_by_id[item.parent])
  end)
  local existing_ids = match_roots(existing_items, incoming_roots, selected_id)

  local root_ids = {}
  for _, root in ipairs(incoming_roots) do
    root_ids[root.id] = true
  end
  local matched_ids = {}
  for _, existing_id in pairs(existing_ids) do
    matched_ids[existing_id] = true
  end
  if next(matched_ids) == nil then
    return nil
  end

  local scope = collect_descendant_ids(existing_items, matched_ids)
  local existing_by_id = index_by_id(existing_items)
  local prefix = find_id_prefix(existing_ids)

  --- Checks whether an existing item can still be paired.
  ---@param existing_id string
  ---@return boolean
  local function is_available(existing_id)
    local item = existing_by_id[existing_id]
    return item ~= nil and not item.is_locked and scope[existing_id] == true and not matched_ids[existing_id]
  end

  --- Pairs an incoming item with an existing one.
  ---@param incoming_id string
  ---@param existing_id string
  local function pair(incoming_id, existing_id)
    existing_ids[incoming_id] = existing_id
    matched_ids[existing_id] = true
  end

  -- Exact ids go first for all items, so that a guessed match never takes them.
  for _, exact_prefix in ipairs({ prefix or "", "" }) do
    for _, item in ipairs(incoming_items) do
      if not existing_ids[item.id] and not root_ids[item.id] and is_available(exact_prefix .. item.id) then
        pair(item.id, exact_prefix .. item.id)
      end
    end
  end

  for _, item in ipairs(incoming_items) do
    if not existing_ids[item.id] and not root_ids[item.id] then
      local parent_id = existing_ids[item.parent]
      local siblings = filter_items(existing_items, function(existing_item)
        return existing_item.parent == parent_id and is_available(existing_item.id)
      end)
      local numbered_id = parent_id and find_single_id(siblings, item.id, is_numbered_id)
      if numbered_id then
        pair(item.id, numbered_id)
      end
    end
  end

  return { existing_ids = existing_ids, root_ids = root_ids, scope = scope }
end

--- Returns the ids of existing items under the matched roots that have no incoming counterpart.
---@param existing_items HierarchyItem[]
---@param match HierarchyMatch
---@return string[]
function Hierarchy.find_unmatched_ids(existing_items, match)
  local matched_ids = {}
  for _, existing_id in pairs(match.existing_ids) do
    matched_ids[existing_id] = true
  end
  local unmatched_ids = {}
  for _, item in ipairs(existing_items) do
    if match.scope[item.id] and not matched_ids[item.id] and not item.is_locked then
      unmatched_ids[#unmatched_ids + 1] = item.id
    end
  end
  return unmatched_ids
end

--- Orders siblings like the design. The others stay behind the sibling they followed.
---@param current_ids string[]
---@param design_ids string[] Siblings in design order; ones that are not in the current list are ignored.
---@return string[]
function Hierarchy.merge_sibling_order(current_ids, design_ids)
  local is_current = {}
  for _, id in ipairs(current_ids) do
    is_current[id] = true
  end
  local is_design = {}
  for _, id in ipairs(design_ids) do
    is_design[id] = is_current[id]
  end

  local leading_ids = {}
  local followers_by_id = {}
  local followed_id = nil
  for _, id in ipairs(current_ids) do
    if is_design[id] then
      followed_id = id
      followers_by_id[id] = {}
    elseif followed_id then
      table.insert(followers_by_id[followed_id], id)
    else
      leading_ids[#leading_ids + 1] = id
    end
  end

  local result = leading_ids
  for _, id in ipairs(design_ids) do
    if is_design[id] then
      result[#result + 1] = id
      for _, follower_id in ipairs(followers_by_id[id]) do
        result[#result + 1] = follower_id
      end
    end
  end
  return result
end

return Hierarchy
