-- Collection paste: merges a clipboard collection into a collection, as new game objects or as an update of existing ones.
-- Pure: takes Prototext messages and returns new ones.

local Prototext = require("defold_handoff_paste_prototext.prototext")
local Hierarchy = require("defold_handoff_paste_prototext.hierarchy")

--- Collection as a list of instances with resolved parents.
---@class CollectionInstance
---@field key string Field that holds the instance.
---@field id string
---@field parent string?
---@field message PrototextMessage

--- Result of taking the design's components into a game object.
---@class ComponentUpdate
---@field data PrototextScalar
---@field unmatched_ids string[] Sprites and labels that are not in the clipboard.
---@field warnings string[]

--- Where each incoming instance goes in an update.
---@class CollectionUpdateContext
---@field new_instances CollectionInstance[] Incoming instances without a counterpart.
---@field incoming_by_target_id table<string, CollectionInstance>
---@field target_ids table<string, string> Id in the updated collection by incoming id.
---@field design_ids string[] Ids in the updated collection, in the fragment's order.
---@field root_ids table<string, boolean> Incoming ids of the fragment's roots.
---@field renames table<string, string> New id of each colliding new instance.

local CollectionPaste = {}

--- Fields that hold instances, in Defold's order.
local INSTANCE_KEYS = { "instances", "collection_instances", "embedded_instances" }

--- Field of game objects stored inside the collection, the kind that Handoff writes.
local EMBEDDED_KEY = "embedded_instances"

--- Field of instances that cannot have children.
local COLLECTION_KEY = "collection_instances"

--- Leading field order of an instance.
local INSTANCE_FIELD_ORDER = { "id", "prototype", "collection", "children", "data", "position", "rotation", "scale3" }

--- Field order of a component.
local COMPONENT_FIELD_ORDER = { "id", "type", "data", "position", "rotation", "scale" }

--- Default components of the vector fields.
local VECTOR_DEFAULTS = {
  position = { x = 0, y = 0, z = 0 },
  scale = { x = 1, y = 1, z = 1 },
  scale3 = { x = 1, y = 1, z = 1 },
  size = { x = 0, y = 0 },
  slice9 = { x = 0, y = 0, z = 0, w = 0 },
  color = { x = 1, y = 1, z = 1, w = 1 },
  outline = { x = 0, y = 0, z = 0, w = 1 },
  shadow = { x = 0, y = 0, z = 0, w = 1 },
}

--- Defaults of the other component fields; the rest default to an empty string.
local SCALAR_DEFAULTS = {
  size_mode = "SIZE_MODE_AUTO",
  leading = 1,
  tracking = 0,
  pivot = "PIVOT_CENTER",
  line_break = false,
}

--- Component fields that an update takes from the design, by component type. Material, blend mode, font and the rest stay as they are in Defold.
local DESIGN_FIELDS = {
  sprite = { "default_animation", "slice9", "size", "size_mode" },
  label = { "size", "color", "outline", "shadow", "leading", "tracking", "pivot", "line_break", "text" },
}

--- Component placement fields that an update takes from the design.
local PLACEMENT_FIELDS = { "position", "scale" }

--- Shown when no game object corresponds to the clipboard's root.
local NO_MATCH_MESSAGE = "Found no game object to update with '%s'. Select the one that was pasted from this layer (its id must be the same, "
    .. "or the same with a number or a prefix), or use Paste from Defold Handoff to add it."

--- New file name when the collection's name is not usable.
local DEFAULT_FILE_NAME = "game_collection"

--- Returns a new list with the items of both lists.
---@param list any[]
---@param other_list any[]
---@return any[]
local function concatenate(list, other_list)
  local result = {}
  for _, source in ipairs({ list, other_list }) do
    for _, item in ipairs(source) do
      result[#result + 1] = item
    end
  end
  return result
end

--- Returns the string values of a field.
---@param message PrototextMessage
---@param key string
---@return string[]
local function string_values(message, key)
  local strings = {}
  for _, value in ipairs(Prototext.values(message, key)) do
    strings[#strings + 1] = value.value
  end
  return strings
end

--- Returns a collection's instances with their parents. When several list the same child, the one listed last is its parent, as in the Defold editor.
---@param collection PrototextMessage
---@return CollectionInstance[]
local function collect_instances(collection)
  local instances = {}
  local parent_by_id = {}
  for _, key in ipairs(INSTANCE_KEYS) do
    for _, message in ipairs(Prototext.messages(collection, key)) do
      local id = Prototext.scalar_value(message, "id")
      if type(id) == "string" and id ~= "" then
        instances[#instances + 1] = { key = key, id = id, message = message }
        for _, child_id in ipairs(string_values(message, "children")) do
          parent_by_id[child_id] = id
        end
      end
    end
  end
  for _, instance in ipairs(instances) do
    instance.parent = parent_by_id[instance.id]
  end
  return instances
end

--- Indexes instances by id; the first occurrence wins.
---@param instances CollectionInstance[]
---@return table<string, CollectionInstance>
local function index_instances(instances)
  local instances_by_id = {}
  for _, instance in ipairs(instances) do
    instances_by_id[instance.id] = instances_by_id[instance.id] or instance
  end
  return instances_by_id
end

--- Returns the ids of instances.
---@param instances CollectionInstance[]
---@return string[]
local function collect_ids(instances)
  local ids = {}
  for _, instance in ipairs(instances) do
    ids[#ids + 1] = instance.id
  end
  return ids
end

--- Lists duplicate ids and parent cycles.
---@param instances CollectionInstance[]
---@return string[]
local function find_problems(instances)
  local problems = {}
  local instances_by_id = {}
  for _, instance in ipairs(instances) do
    if instances_by_id[instance.id] then
      problems[#problems + 1] = "Duplicate game object id '" .. instance.id .. "'."
    end
    instances_by_id[instance.id] = instance
  end
  for _, instance in ipairs(instances) do
    local visited = {}
    local current = instance
    while current and not visited[current.id] do
      visited[current.id] = true
      current = current.parent and instances_by_id[current.parent]
    end
    if current then
      problems[#problems + 1] = "Game object '" .. instance.id .. "' is part of a parent cycle."
    end
  end
  return problems
end

--- Checks whether a message is a collection fragment with game objects.
---@param fragment PrototextMessage
---@return boolean
function CollectionPaste.is_collection(fragment)
  return #collect_instances(fragment) > 0
end

--- Groups instance ids by parent id, in list order; roots are under an empty string.
---@param instances CollectionInstance[]
---@return table<string, string[]>
local function group_child_ids(instances)
  local child_ids = {}
  for _, instance in ipairs(instances) do
    local parent_id = instance.parent or ""
    child_ids[parent_id] = child_ids[parent_id] or {}
    table.insert(child_ids[parent_id], instance.id)
  end
  return child_ids
end

--- Creates a `children` field's values.
---@param ids string[]
---@return PrototextScalar[]
local function create_children(ids)
  local children = {}
  for index, id in ipairs(ids) do
    children[index] = Prototext.string_scalar(id)
  end
  return children
end

--- Returns the children an instance had, in its own order, followed by its new ones.
---@param current_ids string[] Children in the message.
---@param child_ids string[] Children it has now, in any order.
---@return string[]
local function keep_child_order(current_ids, child_ids)
  local is_child = {}
  for _, id in ipairs(child_ids) do
    is_child[id] = true
  end
  local result = {}
  for _, ids in ipairs({ current_ids, child_ids }) do
    for _, id in ipairs(ids) do
      if is_child[id] then
        is_child[id] = nil
        result[#result + 1] = id
      end
    end
  end
  return result
end

--- Writes the children of every instance to match the instances' parents.
---@param instances CollectionInstance[]
---@param design_ids string[] Ids in the fragment's order.
---@return CollectionInstance[]
local function write_children(instances, design_ids)
  local child_ids_by_parent = group_child_ids(instances)
  local result = {}
  for _, instance in ipairs(instances) do
    local current_ids = string_values(instance.message, "children")
    local kept_ids = keep_child_order(current_ids, child_ids_by_parent[instance.id] or {})
    local child_ids = Hierarchy.merge_sibling_order(kept_ids, design_ids)
    local message = instance.message
    if table.concat(child_ids, "\n") ~= table.concat(current_ids, "\n") then
      local children = create_children(child_ids)
      message = Prototext.with_values(message, "children", children, INSTANCE_FIELD_ORDER)
    end
    result[#result + 1] = { key = instance.key, id = instance.id, parent = instance.parent, message = message }
  end
  return result
end

--- Writes instances back into a collection.
---@param collection PrototextMessage
---@param instances CollectionInstance[]
---@return PrototextMessage
local function write_instances(collection, instances)
  local messages_by_key = {}
  for _, instance in ipairs(instances) do
    messages_by_key[instance.key] = messages_by_key[instance.key] or {}
    table.insert(messages_by_key[instance.key], instance.message)
  end
  local result = collection
  for _, key in ipairs(INSTANCE_KEYS) do
    if messages_by_key[key] then
      result = Prototext.with_values(result, key, messages_by_key[key])
    end
  end
  return result
end

--- Assigns new ids to incoming instances whose ids are taken.
---@param incoming_instances CollectionInstance[]
---@param existing_instances CollectionInstance[]
---@return table<string, string>
local function build_id_renames(incoming_instances, existing_instances)
  local existing_ids = {}
  local taken_ids = {}
  for _, instance in ipairs(existing_instances) do
    existing_ids[instance.id] = true
    taken_ids[instance.id] = true
  end
  for _, instance in ipairs(incoming_instances) do
    taken_ids[instance.id] = true
  end
  local renames = {}
  for _, instance in ipairs(incoming_instances) do
    if existing_ids[instance.id] then
      local new_id = Hierarchy.resolve_unique_id(instance.id, function(candidate)
        return taken_ids[candidate] == true
      end)
      taken_ids[new_id] = true
      renames[instance.id] = new_id
    end
  end
  return renames
end

--- Returns an incoming instance with its ids and parent in the target collection.
---@param instance CollectionInstance
---@param target_ids table<string, string> Id in the target by incoming id.
---@param root_parent_id string? Parent of instances that have none in the fragment.
---@return CollectionInstance
local function relocate_instance(instance, target_ids, root_parent_id)
  local id = target_ids[instance.id]
  local message = instance.message
  if id ~= instance.id then
    message = Prototext.with_value(message, "id", Prototext.string_scalar(id), INSTANCE_FIELD_ORDER)
  end
  local child_ids = {}
  for _, child_id in ipairs(string_values(message, "children")) do
    child_ids[#child_ids + 1] = target_ids[child_id]
  end
  message = Prototext.with_values(message, "children", create_children(child_ids), INSTANCE_FIELD_ORDER)
  local parent = root_parent_id
  if instance.parent then
    parent = target_ids[instance.parent]
  end
  return { key = instance.key, id = id, parent = parent, message = message }
end

--- Explains why children cannot be added to an instance, or returns nil.
---@param instances_by_id table<string, CollectionInstance>
---@param id string?
---@return string?
local function find_parent_problem(instances_by_id, id)
  local problem = nil
  if id and not instances_by_id[id] then
    problem = "The selected game object '" .. id .. "' is not in the target collection."
  elseif id and instances_by_id[id].key == COLLECTION_KEY then
    problem = "'" .. id .. "' is a collection file, so nothing can be added to it here. Open the file, or select a game object."
  end
  return problem
end

--- Pastes a fragment's game objects under a game object, or at the collection's root when nil.
---@param collection PrototextMessage
---@param fragment PrototextMessage
---@param parent_id string?
---@return PrototextMessage? collection
---@return PasteReport|string report_or_error
function CollectionPaste.paste(collection, fragment, parent_id)
  local existing_instances = collect_instances(collection)
  local incoming_instances = collect_instances(fragment)
  local existing_by_id = index_instances(existing_instances)
  local problem = find_parent_problem(existing_by_id, parent_id) or find_problems(incoming_instances)[1]
  if problem then
    return nil, problem
  end

  local renames = build_id_renames(incoming_instances, existing_instances)
  local target_ids = {}
  for _, instance in ipairs(incoming_instances) do
    target_ids[instance.id] = renames[instance.id] or instance.id
  end
  local pasted_instances = {}
  for _, instance in ipairs(incoming_instances) do
    pasted_instances[#pasted_instances + 1] = relocate_instance(instance, target_ids, parent_id)
  end

  local all_instances = concatenate(existing_instances, pasted_instances)
  local written_instances = write_children(all_instances, {})
  return write_instances(collection, written_instances), {
    pasted_count = #pasted_instances,
    renames = renames,
    warnings = {},
  }
end

--- Checks whether a vector field has the same value in both messages.
---@param first PrototextMessage
---@param second PrototextMessage
---@param field string
---@return boolean
local function is_vector_equal(first, second, field)
  local first_vector = Prototext.messages(first, field)[1] or Prototext.message()
  local second_vector = Prototext.messages(second, field)[1] or Prototext.message()
  local is_equal = true
  for component, default in pairs(VECTOR_DEFAULTS[field]) do
    local first_value = Prototext.scalar_value(first_vector, component) or default
    local second_value = Prototext.scalar_value(second_vector, component) or default
    is_equal = is_equal and Prototext.is_value_equal(first_value, second_value)
  end
  return is_equal
end

--- Checks whether both messages have the same rotation; a quaternion and its negative are the same rotation.
---@param first PrototextMessage
---@param second PrototextMessage
---@return boolean
local function is_rotation_equal(first, second)
  local first_rotation = Prototext.messages(first, "rotation")[1] or Prototext.message()
  local second_rotation = Prototext.messages(second, "rotation")[1] or Prototext.message()
  local difference = 0
  local opposite_difference = 0
  for component, default in pairs({ x = 0, y = 0, z = 0, w = 1 }) do
    local first_value = Prototext.scalar_value(first_rotation, component) or default
    local second_value = Prototext.scalar_value(second_rotation, component) or default
    difference = math.max(difference, math.abs(first_value - second_value))
    opposite_difference = math.max(opposite_difference, math.abs(first_value + second_value))
  end
  return Prototext.is_value_equal(math.min(difference, opposite_difference), 0)
end

--- Checks whether a component field has the same value in both messages, up to rounding and written-out defaults.
---@param first PrototextMessage
---@param second PrototextMessage
---@param field string
---@return boolean
local function is_field_equal(first, second, field)
  if VECTOR_DEFAULTS[field] then
    return is_vector_equal(first, second, field)
  end
  local values = {}
  for index, message in ipairs({ first, second }) do
    local value = Prototext.scalar_value(message, field)
    if value == nil then
      value = SCALAR_DEFAULTS[field]
    end
    values[index] = value == nil and "" or value
  end
  return Prototext.is_value_equal(values[1], values[2])
end

--- Copies fields from the incoming message where they differ; a missing field has its default value.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@param fields string[]
---@param field_order string[]?
---@return PrototextMessage
local function take_fields(existing, incoming, fields, field_order)
  local result = existing
  for _, field in ipairs(fields) do
    if not is_field_equal(existing, incoming, field) then
      local values = Prototext.values(incoming, field)
      result = Prototext.with_values(result, field, values, field_order)
    end
  end
  return result
end

--- Copies the rotation from the incoming message if it differs.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@param field_order string[]
---@return PrototextMessage
local function take_rotation(existing, incoming, field_order)
  local result = existing
  if not is_rotation_equal(existing, incoming) then
    local rotations = Prototext.values(incoming, "rotation")
    result = Prototext.with_values(existing, "rotation", rotations, field_order)
  end
  return result
end

--- Sets a sprite's texture, keeping its sampler: a custom material can name it differently.
---@param existing PrototextMessage Sprite data.
---@param incoming PrototextMessage Sprite data.
---@return PrototextMessage
local function take_sprite_texture(existing, incoming)
  local existing_textures = Prototext.messages(existing, "textures")
  local incoming_texture = Prototext.messages(incoming, "textures")[1]
  local old_path = existing_textures[1] and Prototext.scalar_value(existing_textures[1], "texture")
      or Prototext.scalar_value(existing, "tile_set")
  local new_path = incoming_texture and Prototext.scalar_value(incoming_texture, "texture")
  local result = existing
  if new_path and new_path ~= old_path then
    local textures = concatenate(existing_textures, {})
    textures[1] = textures[1] and Prototext.with_value(textures[1], "texture", Prototext.string_scalar(new_path)) or incoming_texture
    local without_tile_set = Prototext.without_key(existing, "tile_set")
    result = Prototext.with_values(without_tile_set, "textures", textures)
  end
  return result
end

--- Updates a sprite or label from its incoming counterpart.
---@param existing PrototextMessage
---@param incoming PrototextMessage
---@return PrototextMessage? component Nil when its data cannot be read.
local function update_component(existing, incoming)
  local component_type = Prototext.scalar_value(incoming, "type")
  local existing_data = Prototext.parse(Prototext.scalar_value(existing, "data"))
  local incoming_data = Prototext.parse(Prototext.scalar_value(incoming, "data"))
  if not existing_data or not incoming_data then
    return nil
  end
  local updated_data = take_fields(existing_data, incoming_data, DESIGN_FIELDS[component_type])
  if component_type == "sprite" then
    updated_data = take_sprite_texture(updated_data, incoming_data)
  end
  local placed = take_fields(existing, incoming, PLACEMENT_FIELDS, COMPONENT_FIELD_ORDER)
  local result = take_rotation(placed, incoming, COMPONENT_FIELD_ORDER)
  if updated_data ~= existing_data then
    local data_text = Prototext.serialize(updated_data)
    local data = Prototext.embedded_text_scalar(data_text)
    result = Prototext.with_value(result, "data", data, COMPONENT_FIELD_ORDER)
  end
  return result
end

--- Collects the ids of all components of a game object, embedded or files.
---@param game_object PrototextMessage
---@return table<string, PrototextMessage>
local function index_components(game_object)
  local components_by_id = {}
  for _, key in ipairs({ "components", "embedded_components" }) do
    for _, component in ipairs(Prototext.messages(game_object, key)) do
      components_by_id[Prototext.scalar_value(component, "id") or ""] = component
    end
  end
  return components_by_id
end

--- Takes the design's sprites and labels into a game object's data and keeps its other components.
---@param existing_scalar PrototextScalar
---@param incoming_text string
---@param instance_id string For messages.
---@return ComponentUpdate? update
---@return string? error
local function update_components(existing_scalar, incoming_text, instance_id)
  local game_object = Prototext.parse(existing_scalar.value)
  local incoming_game_object = Prototext.parse(incoming_text)
  if not game_object or not incoming_game_object then
    return nil, "Could not read the components of '" .. instance_id .. "'."
  end

  local components_by_id = index_components(game_object)
  local incoming_by_id = {}
  local added_components = {}
  local warnings = {}
  for _, incoming in ipairs(Prototext.messages(incoming_game_object, "embedded_components")) do
    local id = Prototext.scalar_value(incoming, "id") or ""
    local existing = components_by_id[id]
    if not existing then
      added_components[#added_components + 1] = incoming
    elseif Prototext.scalar_value(existing, "type") == Prototext.scalar_value(incoming, "type") then
      incoming_by_id[id] = incoming
    else
      warnings[#warnings + 1] = "Component '" .. id .. "' of '" .. instance_id .. "' has another type in Defold and was left as it is."
    end
  end

  local unmatched_ids = {}
  local components = {}
  local is_changed = #added_components > 0
  for _, component in ipairs(Prototext.messages(game_object, "embedded_components")) do
    local id = Prototext.scalar_value(component, "id") or ""
    local incoming = incoming_by_id[id]
    local updated = incoming and update_component(component, incoming)
    if updated and updated ~= component then
      is_changed = true
    elseif not incoming and DESIGN_FIELDS[Prototext.scalar_value(component, "type")] then
      unmatched_ids[#unmatched_ids + 1] = instance_id .. "#" .. id
    end
    components[#components + 1] = updated or component
  end

  local data = existing_scalar
  if is_changed then
    local all_components = concatenate(components, added_components)
    local updated_game_object = Prototext.with_values(game_object, "embedded_components", all_components)
    local game_object_text = Prototext.serialize(updated_game_object)
    data = Prototext.embedded_text_scalar(game_object_text)
  end
  return { data = data, unmatched_ids = unmatched_ids, warnings = warnings }
end

--- Updates an instance's position, rotation and scale. The old uniform `scale` is replaced when the scale changes.
---@param message PrototextMessage
---@param incoming PrototextMessage
---@return PrototextMessage
local function update_placement(message, incoming)
  local uniform_scale = Prototext.scalar_value(message, "scale")
  local comparable = message
  if uniform_scale and not Prototext.has_key(message, "scale3") then
    local scale = Prototext.number_scalar(uniform_scale)
    local vector = Prototext.message({ { key = "x", value = scale }, { key = "y", value = scale }, { key = "z", value = scale } })
    comparable = Prototext.with_value(message, "scale3", vector, INSTANCE_FIELD_ORDER)
  end
  local result = take_fields(message, incoming, { "position" }, INSTANCE_FIELD_ORDER)
  if not is_vector_equal(comparable, incoming, "scale3") then
    local scales = Prototext.values(incoming, "scale3")
    local without_uniform_scale = Prototext.without_key(result, "scale")
    result = Prototext.with_values(without_uniform_scale, "scale3", scales, INSTANCE_FIELD_ORDER)
  end
  return take_rotation(result, incoming, INSTANCE_FIELD_ORDER)
end

--- Works out which instance each incoming one goes to, and the ids of the new ones.
---@param existing_instances CollectionInstance[]
---@param incoming_instances CollectionInstance[]
---@param match HierarchyMatch
---@return CollectionUpdateContext
local function create_update_context(existing_instances, incoming_instances, match)
  local new_instances = {}
  local incoming_by_target_id = {}
  for _, instance in ipairs(incoming_instances) do
    local existing_id = match.existing_ids[instance.id]
    if existing_id then
      incoming_by_target_id[existing_id] = instance
    else
      new_instances[#new_instances + 1] = instance
    end
  end

  local renames = build_id_renames(new_instances, existing_instances)
  local target_ids = {}
  local design_ids = {}
  for index, instance in ipairs(incoming_instances) do
    local target_id = match.existing_ids[instance.id] or renames[instance.id] or instance.id
    target_ids[instance.id] = target_id
    design_ids[index] = target_id
  end
  return {
    new_instances = new_instances,
    incoming_by_target_id = incoming_by_target_id,
    target_ids = target_ids,
    design_ids = design_ids,
    root_ids = match.root_ids,
    renames = renames,
  }
end

--- Updates the content of an instance: sprites and labels of an embedded game object; a file's content is left alone.
---@param key string
---@param message PrototextMessage
---@param incoming PrototextMessage
---@param id string For messages.
---@return PrototextMessage message
---@return ComponentUpdate update
local function update_content(key, message, incoming, id)
  local incoming_text = Prototext.scalar_value(incoming, "data") or ""
  local existing_data = Prototext.values(message, "data")[1] or Prototext.string_scalar("")
  local update = { data = existing_data, unmatched_ids = {}, warnings = {} }
  if key == EMBEDDED_KEY then
    local component_update, update_error = update_components(existing_data, incoming_text, id)
    update = component_update or { data = existing_data, unmatched_ids = {}, warnings = { update_error } }
  elseif incoming_text ~= "" then
    update.warnings[1] = "'" .. id .. "' is a separate file in Defold, so only its place was updated."
  end

  local result = message
  if update.data ~= existing_data then
    result = Prototext.with_value(message, "data", update.data, INSTANCE_FIELD_ORDER)
  end
  return result, update
end

--- Updates one instance from its incoming counterpart. The fragment's root keeps its place, and so does an instance that was put under a parent made in Defold.
---@param instance CollectionInstance
---@param incoming CollectionInstance
---@param context CollectionUpdateContext
---@return CollectionInstance instance
---@return ComponentUpdate update
local function update_instance(instance, incoming, context)
  local is_root = context.root_ids[incoming.id] == true
  local design_parent_id = instance.parent
  if not is_root then
    design_parent_id = context.target_ids[incoming.parent]
  end
  local is_parent_from_design = instance.parent ~= nil and context.incoming_by_target_id[instance.parent] ~= nil
  local is_moved_in_defold = instance.parent ~= design_parent_id and not is_parent_from_design

  local message = instance.message
  if not is_root and not is_moved_in_defold then
    message = update_placement(message, incoming.message)
  end
  local updated_message, update = update_content(instance.key, message, incoming.message, instance.id)
  local parent = is_moved_in_defold and instance.parent or design_parent_id
  return { key = instance.key, id = instance.id, parent = parent, message = updated_message }, update
end

--- Updates the collection's instances that have an incoming counterpart.
---@param instances CollectionInstance[]
---@param context CollectionUpdateContext
---@return CollectionInstance[] instances
---@return string[] unmatched_component_ids
---@return string[] warnings
local function update_instances(instances, context)
  local result = {}
  local unmatched_component_ids = {}
  local warnings = {}
  for index, instance in ipairs(instances) do
    local incoming = context.incoming_by_target_id[instance.id]
    if incoming then
      local updated, update = update_instance(instance, incoming, context)
      result[index] = updated
      unmatched_component_ids = concatenate(unmatched_component_ids, update.unmatched_ids)
      warnings = concatenate(warnings, update.warnings)
    else
      result[index] = instance
    end
  end
  return result, unmatched_component_ids, warnings
end

--- Explains why an update's result is not a valid collection, or returns nil.
---@param instances CollectionInstance[]
---@param original_instances CollectionInstance[]
---@return string?
local function find_update_problem(instances, original_instances)
  local instances_by_id = index_instances(instances)
  local original_by_id = index_instances(original_instances)
  local problem = nil
  for _, instance in ipairs(instances) do
    if not original_by_id[instance.id] then
      problem = problem or find_parent_problem(instances_by_id, instance.parent)
    end
  end
  local problems = find_problems(instances)
  local original_problems = find_problems(original_instances)
  if #problems > #original_problems then
    problem = problem or ("Updating would break the collection:\n" .. table.concat(problems, "\n"))
  end
  return problem
end

--- Updates the collection's game objects that a fragment was pasted to before: takes the design's changes, adds new game objects and keeps the rest.
---@param collection PrototextMessage
---@param fragment PrototextMessage
---@param selected_id string? Game object to update; nil looks for it in the whole collection.
---@return PrototextMessage? collection
---@return UpdateReport|string report_or_error
function CollectionPaste.update(collection, fragment, selected_id)
  local existing_instances = collect_instances(collection)
  local incoming_instances = collect_instances(fragment)
  local existing_by_id = index_instances(existing_instances)
  local problem = find_problems(incoming_instances)[1]
  if selected_id and not existing_by_id[selected_id] then
    problem = "The selected game object '" .. selected_id .. "' is not in the target collection."
  end
  if problem then
    return nil, problem
  end
  local match = Hierarchy.match(existing_instances, incoming_instances, selected_id)
  if not match then
    return nil, NO_MATCH_MESSAGE:format(incoming_instances[1].id)
  end

  local context = create_update_context(existing_instances, incoming_instances, match)
  local updated_instances, unmatched_component_ids, warnings = update_instances(existing_instances, context)
  local added_instances = {}
  for index, instance in ipairs(context.new_instances) do
    added_instances[index] = relocate_instance(instance, context.target_ids, selected_id)
  end
  local all_instances = concatenate(updated_instances, added_instances)
  local update_problem = find_update_problem(all_instances, existing_instances)
  if update_problem then
    return nil, update_problem
  end

  local written_instances = write_children(all_instances, context.design_ids)
  local updated_ids = {}
  local unchanged_count = 0
  for index, instance in ipairs(existing_instances) do
    if written_instances[index].message ~= instance.message then
      updated_ids[#updated_ids + 1] = instance.id
    elseif context.incoming_by_target_id[instance.id] then
      unchanged_count = unchanged_count + 1
    end
  end
  local unmatched_ids = Hierarchy.find_unmatched_ids(existing_instances, match)
  return write_instances(collection, written_instances), {
    updated_ids = updated_ids,
    added_ids = collect_ids(added_instances),
    unmatched_ids = concatenate(unmatched_ids, unmatched_component_ids),
    unchanged_count = unchanged_count,
    renames = context.renames,
    warnings = warnings,
  }
end

--- Derives a safe file name from the collection's name.
---@param fragment PrototextMessage
---@return string
function CollectionPaste.suggest_file_name(fragment)
  local name = Prototext.scalar_value(fragment, "name")
  local safe_name = type(name) == "string" and name:gsub("[^%w_%-%.]", "_"):gsub("^%.+", "") or ""
  return safe_name ~= "" and safe_name or DEFAULT_FILE_NAME
end

return CollectionPaste
