-- GUI paste: merges a clipboard GUI fragment into a GUI scene, as new nodes or as an update of existing ones.
-- Pure: takes Prototext messages and returns new ones.

local Prototext = require("defold_handoff_paste_prototext.prototext")
local Hierarchy = require("defold_handoff_paste_prototext.hierarchy")

--- Result of a successful paste.
---@class PasteReport
---@field pasted_count integer Number of pasted nodes.
---@field renames table<string, string> New id of each colliding id.
---@field warnings string[] Non-fatal issues to show to the user.

--- Result of a successful update.
---@class UpdateReport
---@field updated_ids string[] Existing items that changed.
---@field added_ids string[] New items.
---@field unmatched_ids string[] Existing items that are not in the clipboard; they are kept.
---@field unchanged_count integer
---@field renames table<string, string> New id of each colliding new item.
---@field warnings string[] Non-fatal issues to show to the user.

--- Inputs for renaming and re-parenting pasted nodes.
---@class RelocationContext
---@field renames table<string, string> New id of each colliding id.
---@field incoming_ids table<string, boolean> Ids of all fragment nodes.
---@field parent_id string? Selected node; nil pastes at the scene root.

--- Where each incoming node goes in an update.
---@class UpdateContext
---@field new_nodes PrototextMessage[] Incoming nodes without a counterpart.
---@field incoming_by_scene_id table<string, PrototextMessage>
---@field scene_ids table<string, string> Id in the updated scene by incoming id.
---@field root_ids table<string, boolean> Incoming ids of the fragment's roots.
---@field renames table<string, string> New id of each colliding new node.

--- What an update did to the existing nodes.
---@class NodeUpdateReport
---@field updated_nodes PrototextMessage[]
---@field unchanged_count integer
---@field warnings string[]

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

--- Node fields that an update takes from the design; a field missing from the clipboard has its default value there.
--- Everything else stays as it is in Defold: layer, material, anchors, adjust mode, blend mode, enabled, inherit alpha.
local DESIGN_FIELDS = {
  "position", "rotation", "scale", "size", "size_mode", "color", "alpha", "type", "custom_type", "visible",
  "text", "text_leading", "text_tracking", "line_break", "font", "outline", "outline_alpha", "shadow", "shadow_alpha",
  "texture", "slice9", "pivot", "clipping_mode", "clipping_visible", "clipping_inverted",
  "template", "spine_scene", "spine_default_animation", "spine_skin",
}

--- Design fields that Handoff writes only when they are set, so a missing one is left alone.
local OPTIONAL_DESIGN_FIELDS = { spine_default_animation = true, spine_skin = true }

--- Fields that an update takes for a node whose type was changed in Defold.
local PLACEMENT_FIELDS = { "position", "rotation", "scale", "size" }

--- Default components of the vector fields; components that Defold ignores are left out.
local VECTOR_DEFAULTS = {
  position = { x = 0, y = 0, z = 0 },
  rotation = { x = 0, y = 0, z = 0 },
  scale = { x = 1, y = 1, z = 1 },
  size = { x = 0, y = 0 },
  color = { x = 1, y = 1, z = 1 },
  outline = { x = 0, y = 0, z = 0 },
  shadow = { x = 0, y = 0, z = 0 },
  slice9 = { x = 0, y = 0, z = 0, w = 0 },
}

--- Defaults of the other design fields; the rest default to an empty string.
local SCALAR_DEFAULTS = {
  size_mode = "SIZE_MODE_MANUAL",
  alpha = 1,
  type = "TYPE_BOX",
  custom_type = 0,
  visible = true,
  text_leading = 1,
  text_tracking = 0,
  line_break = false,
  outline_alpha = 1,
  shadow_alpha = 1,
  pivot = "PIVOT_CENTER",
  clipping_mode = "CLIPPING_MODE_NONE",
  clipping_visible = true,
  clipping_inverted = false,
}

--- Node types that Handoff switches between by itself, for example when it merges a text into its frame.
local INTERCHANGEABLE_TYPES = { TYPE_BOX = true, TYPE_TEXT = true }

--- Shown when no node corresponds to the clipboard's root.
local NO_MATCH_MESSAGE = "Found no node to update with '%s'. Select the node that was pasted from this layer (its id must be the same, "
    .. "or the same with a number or a prefix), or use Paste from Defold Handoff to add it."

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
      local new_id = Hierarchy.resolve_unique_id(id, is_taken)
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

--- Adds the fragment's fonts, textures and other named resources to a scene.
---@param scene PrototextMessage
---@param fragment PrototextMessage
---@return PrototextMessage scene
---@return string[] warnings
local function merge_resources(scene, fragment)
  local result = scene
  local warnings = {}
  for _, resource in ipairs(NAMED_RESOURCE_KEYS) do
    local incoming_items = Prototext.messages(fragment, resource.key)
    if #incoming_items > 0 then
      local existing_items = Prototext.messages(result, resource.key)
      local merged, merge_warnings = merge_named_items(existing_items, incoming_items, resource.label)
      result = Prototext.with_values(result, resource.key, merged, GUI_FIELD_ORDER)
      warnings = concatenate(warnings, merge_warnings)
    end
  end
  return result, warnings
end

--- Describes hierarchy problems that a change introduced, or returns nil.
---@param nodes PrototextMessage[]
---@param original_nodes PrototextMessage[]
---@return string?
local function describe_introduced_problems(nodes, original_nodes)
  local problems = GuiPaste.find_hierarchy_problems(nodes)
  local original_problems = GuiPaste.find_hierarchy_problems(original_nodes)
  local introduced_problems = new_problems(problems, original_problems)
  local description = nil
  if #introduced_problems > 0 then
    description = "Pasting would break the node hierarchy:\n" .. table.concat(introduced_problems, "\n")
  end
  return description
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

  local scene_with_nodes = Prototext.with_values(scene, "nodes", concatenate(destination_nodes, pasted_nodes), GUI_FIELD_ORDER)
  local result, warnings = merge_resources(scene_with_nodes, fragment)

  local incoming_layouts = Prototext.messages(fragment, "layouts")
  if #incoming_layouts > 0 then
    local merged, layout_warnings = merge_layouts(Prototext.messages(result, "layouts"), incoming_layouts, context)
    result = Prototext.with_values(result, "layouts", merged, GUI_FIELD_ORDER)
    warnings = concatenate(warnings, layout_warnings)
  end

  local result_nodes = Prototext.messages(result, "nodes")
  local problem = describe_introduced_problems(result_nodes, destination_nodes)
  if problem then
    return nil, problem
  end

  warnings = concatenate(warnings, find_missing_references(result, pasted_nodes))

  return result, {
    pasted_count = #pasted_nodes,
    renames = context.renames,
    warnings = warnings,
  }
end

--- Describes nodes as hierarchy items; nodes inside templates are locked.
---@param nodes PrototextMessage[]
---@return HierarchyItem[]
local function describe_nodes(nodes)
  local items = {}
  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    if id then
      local is_locked = Prototext.scalar_value(node, "template_node_child") == true
      items[#items + 1] = { id = id, parent = GuiPaste.node_parent(node), is_locked = is_locked }
    end
  end
  return items
end

--- Indexes nodes by id; the first occurrence wins.
---@param nodes PrototextMessage[]
---@return table<string, PrototextMessage>
local function index_nodes(nodes)
  local nodes_by_id = {}
  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    if id and not nodes_by_id[id] then
      nodes_by_id[id] = node
    end
  end
  return nodes_by_id
end

--- Returns a vector field's component, or its default.
---@param node PrototextMessage
---@param field string
---@param component string
---@return number
local function vector_component(node, field, component)
  local vectors = Prototext.messages(node, field)
  local value = vectors[1] and Prototext.scalar_value(vectors[1], component)
  return value or VECTOR_DEFAULTS[field][component]
end

--- Returns a scalar design field's value, or its default.
---@param node PrototextMessage
---@param field string
---@return any
local function scalar_field_value(node, field)
  local value = Prototext.scalar_value(node, field)
  if value == nil then
    value = SCALAR_DEFAULTS[field]
  end
  return value == nil and "" or value
end

--- Checks whether a design field has the same value in both nodes, up to rounding and written-out defaults.
---@param first PrototextMessage
---@param second PrototextMessage
---@param field string
---@return boolean
local function is_field_equal(first, second, field)
  local defaults = VECTOR_DEFAULTS[field]
  local is_equal = true
  if defaults then
    for component in pairs(defaults) do
      local first_value = vector_component(first, field, component)
      local second_value = vector_component(second, field, component)
      is_equal = is_equal and Prototext.is_value_equal(first_value, second_value)
    end
  else
    local first_value = scalar_field_value(first, field)
    local second_value = scalar_field_value(second, field)
    is_equal = Prototext.is_value_equal(first_value, second_value)
  end
  return is_equal
end

--- Checks whether a node's size comes from its texture; Handoff leaves the size out then.
---@param node PrototextMessage
---@return boolean
local function has_automatic_size(node)
  return scalar_field_value(node, "size_mode") == "SIZE_MODE_AUTO"
end

--- Copies fields from the incoming node to the existing one where they differ.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@param fields string[]
---@param skipped_fields table<string, boolean>
---@return PrototextMessage
local function take_design_fields(existing, incoming, fields, skipped_fields)
  local result = existing
  for _, field in ipairs(fields) do
    local values = Prototext.values(incoming, field)
    local is_optional = OPTIONAL_DESIGN_FIELDS[field] or (field == "size" and has_automatic_size(incoming))
    local is_left_alone = skipped_fields[field] or (#values == 0 and is_optional)
    if not is_left_alone and not is_field_equal(existing, incoming, field) then
      result = Prototext.with_values(result, field, values)
    end
  end
  return result
end

--- Checks whether an update may set a node's type and content: Defold still has the type Handoff gave it.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@return boolean
local function has_compatible_type(existing, incoming)
  local existing_type = scalar_field_value(existing, "type")
  local incoming_type = scalar_field_value(incoming, "type")
  return existing_type == incoming_type or INTERCHANGEABLE_TYPES[existing_type] == true
end

--- Returns the scale the fragment's root gets: a copied root loses its flip, so the existing signs stay.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@return PrototextMessage
local function resolve_root_scale(existing, incoming)
  local scales = Prototext.messages(incoming, "scale")
  local scale = scales[1] or Prototext.message()
  for _, component in ipairs({ "x", "y" }) do
    if vector_component(existing, "scale", component) < 0 then
      local value = vector_component(incoming, "scale", component)
      local flipped_value = Prototext.number_scalar(-math.abs(value))
      scale = Prototext.with_value(scale, component, flipped_value, VECTOR_FIELD_ORDER)
    end
  end
  return scale
end

--- Returns a pivot's position relative to the node's center, in halves of its size.
---@param pivot string
---@return number x
---@return number y
local function pivot_direction(pivot)
  local direction = pivot:gsub("^PIVOT_", "")
  if direction == "CENTER" then
    return 0, 0
  end
  local x = direction:find("E", 1, true) and 1 or direction:find("W", 1, true) and -1 or 0
  local y = direction:find("N", 1, true) and 1 or direction:find("S", 1, true) and -1 or 0
  return x, y
end

--- Moves a root whose pivot changed, so that it stays where it was.
---@param existing PrototextMessage
---@param updated PrototextMessage
---@return PrototextMessage
local function compensate_root_pivot(existing, updated)
  local old_x, old_y = pivot_direction(scalar_field_value(existing, "pivot"))
  local new_x, new_y = pivot_direction(scalar_field_value(updated, "pivot"))
  local result = updated
  if old_x ~= new_x or old_y ~= new_y then
    local width = vector_component(existing, "size", "x") * vector_component(existing, "scale", "x")
    local height = vector_component(existing, "size", "y") * vector_component(existing, "scale", "y")
    local angle = math.rad(vector_component(existing, "rotation", "z"))
    local shift_x = (new_x - old_x) * width / 2
    local shift_y = (new_y - old_y) * height / 2
    result = shift_node_position(updated, {
      x = shift_x * math.cos(angle) - shift_y * math.sin(angle),
      y = shift_x * math.sin(angle) + shift_y * math.cos(angle),
    })
  end
  return result
end

--- Updates the node a fragment root stands for. It keeps its place: a copied root's position and rotation are relative to itself.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@return PrototextMessage
local function update_root_node(existing, incoming)
  local scale = resolve_root_scale(existing, incoming)
  local incoming_with_scale = Prototext.with_value(incoming, "scale", scale)
  local fields = has_compatible_type(existing, incoming) and DESIGN_FIELDS or PLACEMENT_FIELDS
  local updated = take_design_fields(existing, incoming_with_scale, fields, { position = true, rotation = true })
  return compensate_root_pivot(existing, updated)
end

--- Updates a node below the root, following the design to a new parent. A node that was put into a container made in Defold stays there, where it is.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@param design_parent_id string
---@param is_parent_from_design boolean Whether the existing parent comes from the design too.
---@return PrototextMessage
local function update_child_node(existing, incoming, design_parent_id, is_parent_from_design)
  local fields = has_compatible_type(existing, incoming) and DESIGN_FIELDS or PLACEMENT_FIELDS
  local existing_parent_id = GuiPaste.node_parent(existing)
  local is_moved_in_defold = existing_parent_id ~= design_parent_id and not is_parent_from_design
  local skipped_fields = is_moved_in_defold and { position = true, rotation = true } or {}
  local result = take_design_fields(existing, incoming, fields, skipped_fields)
  if existing_parent_id ~= design_parent_id and is_parent_from_design then
    local parent = Prototext.string_scalar(design_parent_id)
    result = Prototext.with_value(result, "parent", parent, NODE_FIELD_ORDER)
  end
  return result
end

--- Groups node ids by parent id, in list order; root nodes are under an empty string.
---@param nodes PrototextMessage[]
---@return table<string, string[]>
local function group_child_ids(nodes)
  local child_ids = {}
  for _, node in ipairs(nodes) do
    local id = GuiPaste.node_id(node)
    if id then
      local parent_id = GuiPaste.node_parent(node) or ""
      child_ids[parent_id] = child_ids[parent_id] or {}
      table.insert(child_ids[parent_id], id)
    end
  end
  return child_ids
end

--- Checks whether two lists have the same items.
---@param first string[]
---@param second string[]
---@return boolean
local function is_list_equal(first, second)
  return table.concat(first, "\n") == table.concat(second, "\n")
end

--- Puts siblings into the design's drawing order. The list is rebuilt, parents first, only if an order changes.
---@param nodes PrototextMessage[]
---@param design_ids string[] Ids in the fragment's order.
---@param first_new_index integer Index of the first node that was not in the scene.
---@return PrototextMessage[]
local function order_nodes(nodes, design_ids, first_new_index)
  local is_order_changed = first_new_index <= #nodes
  local ordered_child_ids = {}
  for parent_id, child_ids in pairs(group_child_ids(nodes)) do
    local ordered_ids = Hierarchy.merge_sibling_order(child_ids, design_ids)
    ordered_child_ids[parent_id] = ordered_ids
    is_order_changed = is_order_changed or not is_list_equal(child_ids, ordered_ids)
  end
  if not is_order_changed then
    return nodes
  end

  local nodes_by_id = index_nodes(nodes)
  local is_added = {}
  local result = {}

  --- Adds the children of a parent, each followed by its own children.
  ---@param parent_id string
  local function add_children(parent_id)
    for _, id in ipairs(ordered_child_ids[parent_id] or {}) do
      local node = nodes_by_id[id]
      if not is_added[node] then
        is_added[node] = true
        result[#result + 1] = node
        add_children(id)
      end
    end
  end

  add_children("")
  for _, node in ipairs(nodes) do
    if not is_added[node] then
      result[#result + 1] = node
    end
  end
  return result
end

--- Works out which node each incoming node goes to, and the ids of the new ones.
---@param scene_nodes PrototextMessage[]
---@param incoming_nodes PrototextMessage[]
---@param match HierarchyMatch
---@return UpdateContext
local function create_update_context(scene_nodes, incoming_nodes, match)
  local new_nodes = {}
  local incoming_by_scene_id = {}
  for _, node in ipairs(incoming_nodes) do
    local id = GuiPaste.node_id(node)
    local scene_id = id and match.existing_ids[id]
    if scene_id then
      incoming_by_scene_id[scene_id] = node
    elseif id then
      new_nodes[#new_nodes + 1] = node
    end
  end

  local existing_ids = collect_node_ids(scene_nodes)
  local renames = GuiPaste.build_id_renames(new_nodes, existing_ids)
  local scene_ids = {}
  for id in pairs(collect_node_ids(incoming_nodes)) do
    scene_ids[id] = match.existing_ids[id] or GuiPaste.rename_id(id, renames)
  end
  return {
    new_nodes = new_nodes,
    incoming_by_scene_id = incoming_by_scene_id,
    scene_ids = scene_ids,
    root_ids = match.root_ids,
    renames = renames,
  }
end

--- Updates one node from its incoming counterpart.
---@param node PrototextMessage
---@param incoming PrototextMessage
---@param context UpdateContext
---@return PrototextMessage
local function update_node(node, incoming, context)
  local incoming_id = GuiPaste.node_id(incoming)
  if context.root_ids[incoming_id] then
    return update_root_node(node, incoming)
  end
  local incoming_parent_id = GuiPaste.node_parent(incoming)
  local design_parent_id = context.scene_ids[incoming_parent_id]
  local existing_parent_id = GuiPaste.node_parent(node)
  local is_parent_from_design = existing_parent_id ~= nil and context.incoming_by_scene_id[existing_parent_id] ~= nil
  return update_child_node(node, incoming, design_parent_id, is_parent_from_design)
end

--- Updates the scene's nodes that have an incoming counterpart.
---@param scene_nodes PrototextMessage[]
---@param context UpdateContext
---@return PrototextMessage[] nodes
---@return NodeUpdateReport report
local function update_scene_nodes(scene_nodes, context)
  local report = { updated_nodes = {}, unchanged_count = 0, warnings = {} }
  local result_nodes = map(scene_nodes, function(node)
    local id = GuiPaste.node_id(node)
    local incoming = id and context.incoming_by_scene_id[id]
    local result = node
    if incoming then
      result = update_node(node, incoming, context)
      if not has_compatible_type(node, incoming) then
        table.insert(report.warnings, "Node '" .. id .. "' has another type in Defold, so only its place and size were updated.")
      end
      if result == node then
        report.unchanged_count = report.unchanged_count + 1
      else
        table.insert(report.updated_nodes, result)
      end
    end
    return result
  end)
  return result_nodes, report
end

--- Updates the nodes that a fragment was pasted to before: takes the design's changes, adds new nodes and keeps the rest.
---@param scene PrototextMessage
---@param fragment PrototextMessage
---@param selected_id string? Node to update; nil looks for it in the whole scene.
---@return PrototextMessage? scene
---@return UpdateReport|string report_or_error
function GuiPaste.update(scene, fragment, selected_id)
  local scene_nodes = Prototext.messages(scene, "nodes")
  local incoming_nodes = Prototext.messages(fragment, "nodes")
  local scene_items = describe_nodes(scene_nodes)
  local incoming_items = describe_nodes(incoming_nodes)
  if #incoming_items == 0 then
    return nil, "The clipboard does not contain any GUI nodes."
  end
  local scene_ids = collect_node_ids(scene_nodes)
  if selected_id and not scene_ids[selected_id] then
    return nil, "The selected node '" .. selected_id .. "' is not in the target GUI file."
  end
  local match = Hierarchy.match(scene_items, incoming_items, selected_id)
  if not match then
    return nil, NO_MATCH_MESSAGE:format(incoming_items[1].id)
  end

  local context = create_update_context(scene_nodes, incoming_nodes, match)
  local result_nodes, node_report = update_scene_nodes(scene_nodes, context)
  local relocation = { renames = context.scene_ids, incoming_ids = collect_node_ids(incoming_nodes), parent_id = selected_id }
  local added_nodes = map(context.new_nodes, function(node)
    return relocate_node(node, relocation, false)
  end)

  local design_ids = map(incoming_items, function(item)
    return context.scene_ids[item.id]
  end)
  local all_nodes = concatenate(result_nodes, added_nodes)
  local ordered_nodes = order_nodes(all_nodes, design_ids, #scene_nodes + 1)
  local problem = describe_introduced_problems(ordered_nodes, scene_nodes)
  if problem then
    return nil, problem
  end

  local scene_with_nodes = Prototext.with_values(scene, "nodes", ordered_nodes, GUI_FIELD_ORDER)
  local result, resource_warnings = merge_resources(scene_with_nodes, fragment)
  local changed_nodes = concatenate(node_report.updated_nodes, added_nodes)
  local reference_warnings = find_missing_references(result, changed_nodes)
  local layout_warnings = {}
  if #Prototext.messages(fragment, "layouts") > 0 then
    layout_warnings[1] = "Layouts in the clipboard were ignored."
  end

  local warnings = node_report.warnings
  for _, other_warnings in ipairs({ resource_warnings, reference_warnings, layout_warnings }) do
    warnings = concatenate(warnings, other_warnings)
  end
  return result, {
    updated_ids = map(node_report.updated_nodes, GuiPaste.node_id),
    added_ids = map(added_nodes, GuiPaste.node_id),
    unmatched_ids = Hierarchy.find_unmatched_ids(scene_items, match),
    unchanged_count = node_report.unchanged_count,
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

--- Returns `<base_name><extension>`, or the first free `<base_name>_N<extension>`.
---@param base_name string
---@param extension string
---@param exists fun(file_name: string): boolean
---@return string
function GuiPaste.unique_file_name(base_name, extension, exists)
  local file_name = base_name .. extension
  local suffix = 1
  while exists(file_name) do
    file_name = base_name .. "_" .. suffix .. extension
    suffix = suffix + 1
  end
  return file_name
end

return GuiPaste
