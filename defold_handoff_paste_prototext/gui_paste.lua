-- GUI paste: merges a clipboard GUI fragment into a GUI scene.
-- Pure: takes Prototext messages and returns new ones.

local Prototext = require("defold_handoff_paste_prototext.prototext")

--- Result of a successful paste.
---@class PasteReport
---@field pasted_count integer Number of pasted nodes.
---@field renames table<string, string> New id of each colliding id.
---@field warnings string[] Non-fatal issues to show to the user.

--- Inputs for renaming and re-parenting pasted nodes.
---@class RelocationContext
---@field renames table<string, string> New id of each colliding id.
---@field incoming_ids table<string, boolean> Ids of all fragment nodes.
---@field parent_id string? Selected node; nil pastes at the scene root.

--- Shift from a copied node's pasted position to its original position in its Figma parent.
---@class PlanarOffset
---@field x number
---@field y number

local GuiPaste = {}

--- Top-level field order of Defold .gui files.
local GUI_FIELD_ORDER = {
  "script",
  "fonts",
  "textures",
  "background_color",
  "nodes",
  "layers",
  "material",
  "layouts",
  "adjust_reference",
  "max_nodes",
  "spine_scenes",
  "particlefxs",
  "resources",
  "materials",
  "max_dynamic_textures",
}

--- Leading field order of a GUI node.
local NODE_FIELD_ORDER = { "id", "parent" }

--- Field order of a vector.
local VECTOR_FIELD_ORDER = { "x", "y", "z", "w" }

--- Key of the clipboard comment, written by Handoff's Copy GUI, that holds the original offset.
local ORIGINAL_OFFSET_KEY = "defold_handoff_original_offset"

--- Note shown when the clipboard has no original offset.
local NO_ORIGINAL_OFFSET_NOTE = "The clipboard has no original position (the layer was at the root of its Figma frame, "
    .. "or it was copied with an older Defold Handoff), so it was pasted at 0, 0."

--- Note shown when pasting at the scene root, where the original position does not apply.
local SCENE_ROOT_NOTE = "The original position is relative to the parent node, so at the scene root it was pasted at 0, 0."

--- Scene resources merged by name, with labels for warnings.
local NAMED_RESOURCE_KEYS = {
  { key = "fonts", label = "Font" },
  { key = "textures", label = "Texture" },
  { key = "layers", label = "Layer" },
  { key = "materials", label = "Material" },
  { key = "particlefxs", label = "Particle FX" },
  { key = "spine_scenes", label = "Spine scene" },
  { key = "resources", label = "Resource" },
}

--- Node fields that reference named resources, checked after the paste.
local NODE_REFERENCES = {
  { field = "layer", keys = { "layers" }, label = "layer" },
  { field = "font", keys = { "fonts" }, label = "font" },
  { field = "texture", keys = { "textures" }, label = "texture", strip_animation = true },
  { field = "material", keys = { "materials" }, label = "material" },
  { field = "particlefx", keys = { "particlefxs" }, label = "particle FX" },
  { field = "spine_scene", keys = { "spine_scenes", "resources" }, label = "Spine scene" },
}

--- New file name when no root node id is usable.
local DEFAULT_FILE_NAME = "gui_component"

--- Returns a new list with the items of both lists.
---@param list any[]
---@param other_list any[]
---@return any[]
local function concatenate(list, other_list)
  local result = {}
  for _, item in ipairs(list) do
    result[#result + 1] = item
  end
  for _, item in ipairs(other_list) do
    result[#result + 1] = item
  end
  return result
end

--- Returns a new list of transformed items.
---@param list any[]
---@param transform fun(item: any): any
---@return any[]
local function map(list, transform)
  local result = {}
  for index, item in ipairs(list) do
    result[index] = transform(item)
  end
  return result
end

--- Returns a shallow copy of a set.
---@param set table<string, boolean>
---@return table<string, boolean>
local function copy_set(set)
  local copy = {}
  for key in pairs(set) do
    copy[key] = true
  end
  return copy
end

--- Checks whether a value is a non-empty string.
---@param value any
---@return boolean
local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

--- Returns a node's id, or nil when absent or empty.
---@param node PrototextMessage
---@return string?
function GuiPaste.node_id(node)
  local id = Prototext.scalar_value(node, "id")
  return is_non_empty_string(id) and id or nil
end

--- Returns a node's parent id, or nil when absent or empty.
---@param node PrototextMessage
---@return string?
function GuiPaste.node_parent(node)
  local parent = Prototext.scalar_value(node, "parent")
  return is_non_empty_string(parent) and parent or nil
end

--- Splits a template child id such as `card/icon` into `card` and `/icon`.
---@param id string
---@return string? template_id
---@return string? child_path
local function split_template_id(id)
  return id:match("^([^/]+)(/.*)$")
end

--- Returns the set of node ids.
---@param nodes PrototextMessage[]
---@return table<string, boolean>
local function collect_node_ids(nodes)
  local ids = {}
  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    if id then
      ids[id] = true
    end
  end
  return ids
end

--- Returns the set of template ids that prefix template child ids.
---@param ids table<string, boolean>
---@return table<string, boolean>
local function collect_template_prefixes(ids)
  local prefixes = {}
  for id in pairs(ids) do
    local template_id = split_template_id(id)
    if template_id then
      prefixes[template_id] = true
    end
  end
  return prefixes
end

--- Applies renames to an id, including the template part of a template child id.
---@param id string
---@param renames table<string, string>
---@return string
function GuiPaste.rename_id(id, renames)
  if renames[id] then
    return renames[id]
  end
  local template_id, child_path = split_template_id(id)
  if template_id and renames[template_id] then
    return renames[template_id] .. child_path
  end
  return id
end

--- Returns the first free `<base_id>_N`.
---@param base_id string
---@param is_taken fun(candidate: string): boolean
---@return string
local function resolve_unique_id(base_id, is_taken)
  local suffix = 1
  while true do
    local candidate = base_id .. "_" .. suffix
    if not is_taken(candidate) then
      return candidate
    end
    suffix = suffix + 1
  end
end

--- Assigns new ids to incoming nodes whose ids exist in the destination; template children follow their template.
---@param incoming_nodes PrototextMessage[]
---@param destination_ids table<string, boolean>
---@return table<string, string>
function GuiPaste.build_id_renames(incoming_nodes, destination_ids)
  local incoming_ids = collect_node_ids(incoming_nodes)
  local taken_ids = copy_set(destination_ids)
  for id in pairs(incoming_ids) do
    taken_ids[id] = true
  end
  local taken_prefixes = collect_template_prefixes(taken_ids)

  --- Checks whether an id is in use or is a template prefix.
  ---@param candidate string
  ---@return boolean
  local function is_taken(candidate)
    return taken_ids[candidate] or taken_prefixes[candidate] or false
  end

  local renames = {}
  for _, node in ipairs(incoming_nodes) do
    local id = GuiPaste.node_id(node)
    local collides = id and destination_ids[id] and not split_template_id(id)
    if collides and not renames[id] then
      local new_id = resolve_unique_id(id, is_taken)
      taken_ids[new_id] = true
      renames[id] = new_id
    end
  end
  return renames
end

--- Applies renames and parents fragment roots to the selected node.
---@param node PrototextMessage
---@param context RelocationContext
---@param is_layout_override boolean
---@return PrototextMessage
local function relocate_node(node, context, is_layout_override)
  local result = node

  local id = GuiPaste.node_id(node)
  if id then
    local new_id = GuiPaste.rename_id(id, context.renames)
    if new_id ~= id then
      result = Prototext.with_value(result, "id", Prototext.string_scalar(new_id), NODE_FIELD_ORDER)
    end
  end

  local parent = GuiPaste.node_parent(node)
  if parent and context.incoming_ids[parent] then
    local new_parent = GuiPaste.rename_id(parent, context.renames)
    if new_parent ~= parent then
      result = Prototext.with_value(result, "parent", Prototext.string_scalar(new_parent), NODE_FIELD_ORDER)
    end
  elseif is_layout_override and not Prototext.has_key(node, "parent") then
    return result
  elseif context.parent_id then
    result = Prototext.with_value(result, "parent", Prototext.string_scalar(context.parent_id), NODE_FIELD_ORDER)
  else
    result = Prototext.without_key(result, "parent")
  end

  return result
end

--- Checks whether a node is a fragment root: no parent, or a parent outside the fragment.
---@param node PrototextMessage
---@param incoming_ids table<string, boolean>
---@return boolean
local function is_fragment_root(node, incoming_ids)
  local parent = GuiPaste.node_parent(node)
  return parent == nil or not incoming_ids[parent]
end

--- Returns a vector with one component moved by an amount; a missing component counts as 0.
---@param vector PrototextMessage
---@param key string
---@param amount number
---@return PrototextMessage
local function shift_vector_component(vector, key, amount)
  local current = Prototext.scalar_value(vector, key)
  local base = type(current) == "number" and current or 0
  local shifted = Prototext.number_scalar(base + amount)
  return Prototext.with_value(vector, key, shifted, VECTOR_FIELD_ORDER)
end

--- Returns a node with its position moved by an offset.
---@param node PrototextMessage
---@param offset PlanarOffset
---@return PrototextMessage
local function shift_node_position(node, offset)
  local positions = Prototext.messages(node, "position")
  local position = positions[1] or Prototext.message()
  local shifted_x = shift_vector_component(position, "x", offset.x)
  local shifted_position = shift_vector_component(shifted_x, "y", offset.y)
  return Prototext.with_value(node, "position", shifted_position, NODE_FIELD_ORDER)
end

--- Indexes items by `name`; the first occurrence wins.
---@param items PrototextMessage[]
---@return table<string, PrototextMessage>
local function index_by_name(items)
  local by_name = {}
  for _, item in ipairs(items) do
    local name = Prototext.scalar_value(item, "name")
    if is_non_empty_string(name) and not by_name[name] then
      by_name[name] = item
    end
  end
  return by_name
end

--- Appends incoming items with new names; a conflicting definition keeps the existing one and warns.
---@param destination_items PrototextMessage[]
---@param incoming_items PrototextMessage[]
---@param label string
---@return PrototextMessage[] items
---@return string[] warnings
local function merge_named_items(destination_items, incoming_items, label)
  local known = index_by_name(destination_items)
  local added = {}
  local warnings = {}

  for _, item in ipairs(incoming_items) do
    local name = Prototext.scalar_value(item, "name")
    if is_non_empty_string(name) then
      local existing = known[name]
      if not existing then
        known[name] = item
        added[#added + 1] = item
      elseif not Prototext.equal(existing, item) then
        warnings[#warnings + 1] = label .. " '" .. name .. "' already exists with a different definition; the existing one is kept."
      end
    end
  end

  return concatenate(destination_items, added), warnings
end

--- Relocates a layout's override nodes.
---@param layout PrototextMessage
---@param context RelocationContext
---@return PrototextMessage[]
local function relocate_layout_nodes(layout, context)
  return map(Prototext.messages(layout, "nodes"), function(node)
    return relocate_node(node, context, true)
  end)
end

--- Adds incoming overrides to layouts of the same name; new layouts are added with a warning.
---@param destination_layouts PrototextMessage[]
---@param incoming_layouts PrototextMessage[]
---@param context RelocationContext
---@return PrototextMessage[] layouts
---@return string[] warnings
local function merge_layouts(destination_layouts, incoming_layouts, context)
  local incoming_by_name = index_by_name(incoming_layouts)
  local destination_names = index_by_name(destination_layouts)
  local warnings = {}

  local merged = map(destination_layouts, function(layout)
    local name = Prototext.scalar_value(layout, "name")
    local incoming_layout = is_non_empty_string(name) and incoming_by_name[name]
    if not incoming_layout then
      return layout
    end
    local nodes = concatenate(Prototext.messages(layout, "nodes"), relocate_layout_nodes(incoming_layout, context))
    return Prototext.with_values(layout, "nodes", nodes)
  end)

  for _, layout in ipairs(incoming_layouts) do
    local name = Prototext.scalar_value(layout, "name")
    if is_non_empty_string(name) and not destination_names[name] then
      merged[#merged + 1] = Prototext.with_values(layout, "nodes", relocate_layout_nodes(layout, context))
      warnings[#warnings + 1] = "Layout '" .. name .. "' was added to the file."
    end
  end

  return merged, warnings
end

--- Lists duplicate ids, missing parents and parent cycles, sorted.
---@param nodes PrototextMessage[]
---@return string[]
function GuiPaste.find_hierarchy_problems(nodes)
  local problems = {}
  local parent_by_id = {}

  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    if id then
      if parent_by_id[id] ~= nil then
        problems[#problems + 1] = "Duplicate node id '" .. id .. "'."
      end
      parent_by_id[id] = GuiPaste.node_parent(node) or false
    end
  end

  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    local parent = GuiPaste.node_parent(node)
    if id and parent and parent_by_id[parent] == nil then
      problems[#problems + 1] = "Node '" .. id .. "' has a missing parent '" .. parent .. "'."
    end
  end

  for start_id in pairs(parent_by_id) do
    local visited = {}
    local current_id = start_id
    while current_id do
      if visited[current_id] then
        problems[#problems + 1] = "Node '" .. start_id .. "' is part of a parent cycle."
        break
      end
      visited[current_id] = true
      current_id = parent_by_id[current_id] or nil
    end
  end

  table.sort(problems)
  return problems
end

--- Returns the names of the scene resources under the given fields.
---@param scene PrototextMessage
---@param keys string[]
---@return table<string, boolean>
local function collect_resource_names(scene, keys)
  local names = {}
  for _, key in ipairs(keys) do
    for name in pairs(index_by_name(Prototext.messages(scene, key))) do
      names[name] = true
    end
  end
  return names
end

--- Warns once per resource that pasted nodes use but the scene does not define.
---@param scene PrototextMessage
---@param pasted_nodes PrototextMessage[]
---@return string[]
local function find_missing_references(scene, pasted_nodes)
  local warnings = {}
  local reported = {}

  for _, reference in ipairs(NODE_REFERENCES) do
    local available = collect_resource_names(scene, reference.keys)
    for _, node in ipairs(pasted_nodes) do
      local value = Prototext.scalar_value(node, reference.field)
      if is_non_empty_string(value) then
        local name = reference.strip_animation and value:match("^([^/]+)") or value
        local report_key = reference.field .. ":" .. name
        if not available[name] and not reported[report_key] then
          reported[report_key] = true
          warnings[#warnings + 1] = "The " .. reference.label .. " '" .. name .. "' used by pasted nodes is not defined in the file."
        end
      end
    end
  end

  return warnings
end

--- Returns the problems not in the baseline, counting repeats.
---@param problems string[]
---@param baseline string[]
---@return string[]
local function new_problems(problems, baseline)
  local known = {}
  for _, problem in ipairs(baseline) do
    known[problem] = (known[problem] or 0) + 1
  end
  local result = {}
  for _, problem in ipairs(problems) do
    if (known[problem] or 0) > 0 then
      known[problem] = known[problem] - 1
    else
      result[#result + 1] = problem
    end
  end
  return result
end

--- Reads the original offset from the clipboard comment written by Handoff's Copy GUI.
---@param text string
---@return PlanarOffset?
function GuiPaste.read_original_offset(text)
  local x_text, y_text = text:match("#%s*" .. ORIGINAL_OFFSET_KEY .. ":%s*(%S+)%s+(%S+)")
  local x = x_text and tonumber(x_text)
  local y = y_text and tonumber(y_text)
  local offset = nil
  if x and y then
    offset = { x = x, y = y }
  end
  return offset
end

--- Moves the fragment's root nodes by an offset.
---@param fragment PrototextMessage
---@param offset PlanarOffset
---@return PrototextMessage
function GuiPaste.shift_fragment_roots(fragment, offset)
  local nodes = Prototext.messages(fragment, "nodes")
  local incoming_ids = collect_node_ids(nodes)

  --- Moves a node if it is a fragment root.
  ---@param node PrototextMessage
  ---@return PrototextMessage
  local function shift_if_root(node)
    local result = node
    if is_fragment_root(node, incoming_ids) then
      result = shift_node_position(node, offset)
    end
    return result
  end

  local shifted_nodes = map(nodes, shift_if_root)
  return Prototext.with_values(fragment, "nodes", shifted_nodes, GUI_FIELD_ORDER)
end

--- Moves the fragment's roots to their original position under a parent; explains when it cannot.
---@param fragment PrototextMessage
---@param offset PlanarOffset?
---@param parent_id string?
---@return PrototextMessage fragment
---@return string? note
function GuiPaste.place_at_original_position(fragment, offset, parent_id)
  local placed_fragment = fragment
  local note = nil
  if not offset then
    note = NO_ORIGINAL_OFFSET_NOTE
  elseif not parent_id then
    note = SCENE_ROOT_NOTE
  else
    placed_fragment = GuiPaste.shift_fragment_roots(fragment, offset)
  end
  return placed_fragment, note
end

--- Pastes a fragment's nodes and resources under a node, or at the scene root when nil.
---@param scene PrototextMessage
---@param fragment PrototextMessage
---@param parent_id string?
---@return PrototextMessage? scene
---@return PasteReport|string report_or_error
function GuiPaste.paste(scene, fragment, parent_id)
  local incoming_nodes = Prototext.messages(fragment, "nodes")
  if #incoming_nodes == 0 then
    return nil, "The clipboard does not contain any GUI nodes."
  end

  local destination_nodes = Prototext.messages(scene, "nodes")
  local destination_ids = collect_node_ids(destination_nodes)
  if parent_id and not destination_ids[parent_id] then
    return nil, "The selected node '" .. parent_id .. "' is not in the target GUI file. "
        .. "Run Edit > Defold Handoff with this GUI file open to select it as the target."
  end

  local context = {
    renames = GuiPaste.build_id_renames(incoming_nodes, destination_ids),
    incoming_ids = collect_node_ids(incoming_nodes),
    parent_id = parent_id,
  }
  local pasted_nodes = map(incoming_nodes, function(node)
    return relocate_node(node, context, false)
  end)

  local warnings = {}
  local result = Prototext.with_values(scene, "nodes", concatenate(destination_nodes, pasted_nodes), GUI_FIELD_ORDER)

  for _, resource in ipairs(NAMED_RESOURCE_KEYS) do
    local incoming_items = Prototext.messages(fragment, resource.key)
    if #incoming_items > 0 then
      local merged, merge_warnings = merge_named_items(Prototext.messages(result, resource.key), incoming_items, resource.label)
      result = Prototext.with_values(result, resource.key, merged, GUI_FIELD_ORDER)
      warnings = concatenate(warnings, merge_warnings)
    end
  end

  local incoming_layouts = Prototext.messages(fragment, "layouts")
  if #incoming_layouts > 0 then
    local merged, layout_warnings = merge_layouts(Prototext.messages(result, "layouts"), incoming_layouts, context)
    result = Prototext.with_values(result, "layouts", merged, GUI_FIELD_ORDER)
    warnings = concatenate(warnings, layout_warnings)
  end

  local introduced_problems = new_problems(
    GuiPaste.find_hierarchy_problems(Prototext.messages(result, "nodes")),
    GuiPaste.find_hierarchy_problems(destination_nodes))
  if #introduced_problems > 0 then
    return nil, "Pasting would break the node hierarchy:\n" .. table.concat(introduced_problems, "\n")
  end

  warnings = concatenate(warnings, find_missing_references(result, pasted_nodes))

  return result, {
    pasted_count = #pasted_nodes,
    renames = context.renames,
    warnings = warnings,
  }
end

--- Derives a safe file name from the first root node id.
---@param fragment PrototextMessage
---@return string
function GuiPaste.suggest_file_name(fragment)
  for _, node in ipairs(Prototext.messages(fragment, "nodes")) do
    local id = GuiPaste.node_id(node)
    if id and not GuiPaste.node_parent(node) then
      local safe_name = id:gsub("[^%w_%-%.]", "_"):gsub("^%.+", "")
      if safe_name ~= "" then
        return safe_name
      end
    end
  end
  return DEFAULT_FILE_NAME
end

--- Returns `<base_name>.gui`, or the first free `<base_name>_N.gui`.
---@param base_name string
---@param exists fun(file_name: string): boolean
---@return string
function GuiPaste.unique_file_name(base_name, exists)
  local file_name = base_name .. ".gui"
  local suffix = 1
  while exists(file_name) do
    file_name = base_name .. "_" .. suffix .. ".gui"
    suffix = suffix + 1
  end
  return file_name
end

return GuiPaste
