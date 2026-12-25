-- Unit tests for prototext.lua, gui_paste.lua and collection_paste.lua.
-- Run `lua tests/run_tests.lua` from the project root.

package.path = "./?.lua;" .. package.path

local Prototext = require("defold_handoff_paste_prototext.prototext")
local GuiPaste = require("defold_handoff_paste_prototext.gui_paste")
local CollectionPaste = require("defold_handoff_paste_prototext.collection_paste")

--- Failed and total test counts.
local failures = 0
local test_count = 0

--- Runs a test body and records a failure instead of stopping.
---@param name string
---@param body fun()
local function test(name, body)
  test_count = test_count + 1
  local succeeded, test_error = pcall(body)
  if not succeeded then
    failures = failures + 1
    print("FAIL " .. name .. "\n  " .. tostring(test_error))
  end
end

--- Fails when two values differ, showing both.
---@param actual any
---@param expected any
---@param message string?
local function assert_equal(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. "\n--- expected:\n" .. tostring(expected) .. "\n--- actual:\n" .. tostring(actual), 2)
  end
end

--- Fails when text does not contain a plain fragment.
---@param text any
---@param fragment string
local function assert_contains(text, fragment)
  if not tostring(text):find(fragment, 1, true) then
    error("expected to contain: " .. fragment .. "\nin:\n" .. tostring(text), 2)
  end
end

--- Parses text, failing the test on error.
---@param text string
---@return PrototextMessage
local function parse(text)
  local message, parse_error = Prototext.parse(text)
  assert(message, parse_error)
  return message
end

--- Pastes clipboard text into file text, failing the test on error.
---@param file_text string
---@param clipboard_text string
---@param parent_id string?
---@return string result_text
---@return PasteReport report
local function paste(file_text, clipboard_text, parent_id)
  local scene, report = GuiPaste.paste(parse(file_text), parse(clipboard_text), parent_id)
  assert(scene, report)
  return Prototext.serialize(scene), report
end

--- Maps node ids to parent ids, with `<root>` for root nodes.
---@param text string
---@return table<string, string>
local function node_parent_by_id(text)
  local parents = {}
  for _, node in ipairs(Prototext.messages(parse(text), "nodes")) do
    parents[GuiPaste.node_id(node)] = GuiPaste.node_parent(node) or "<root>"
  end
  return parents
end

--- Updates file text from clipboard text, failing the test on error.
---@param module table GuiPaste or CollectionPaste.
---@param file_text string
---@param clipboard_text string
---@param selected_id string?
---@return string result_text
---@return UpdateReport report
local function update(module, file_text, clipboard_text, selected_id)
  local result, report = module.update(parse(file_text), parse(clipboard_text), selected_id)
  assert(result, report)
  return Prototext.serialize(result), report
end

--- Returns the text of the entry with an id.
---@param text string
---@param key string
---@param id string
---@return string
local function entry_text(text, key, id)
  for _, message in ipairs(Prototext.messages(parse(text), key)) do
    if Prototext.scalar_value(message, "id") == id then
      return Prototext.serialize(message)
    end
  end
  error("no " .. key .. " with id " .. id, 2)
end

--- Returns the ids of a file's nodes, in order.
---@param text string
---@return string
local function node_order(text)
  local ids = {}
  for _, node in ipairs(Prototext.messages(parse(text), "nodes")) do
    ids[#ids + 1] = GuiPaste.node_id(node)
  end
  return table.concat(ids, " ")
end

test("round trip keeps text, order and octal escapes unchanged", function()
  local text = 'script: "/main/a.gui_script"\n'
      .. 'fonts {\n  name: "main"\n  font: "/main/main.font"\n}\n'
      .. 'nodes {\n  position {\n    x: 1.0\n    y: -2.5e-3\n  }\n'
      .. '  text: "\\320\\237\\321\\200\\320\\270 \\"quoted\\" it\\\'s"\n'
      .. '  type: TYPE_TEXT\n  id: "title"\n  inherit_alpha: true\n}\n'
      .. 'material: "/builtins/materials/gui.material"\n'
  assert_equal(Prototext.serialize(parse(text)), text)
end)

test("octal escapes decode to bytes and encode back", function()
  local message = parse('text: "\\320\\237\\x41\\n"')
  assert_equal(Prototext.scalar_value(message, "text"), "\208\159A\n")
  assert_equal(Prototext.escape_string("\208\159A\n'"), "\\320\\237A\\n\\'")
end)

test("special floats, suffixes, lists and separators", function()
  local message = parse("a: -inf; b: 1.5f, c: [1, 2] d: nan e < f: 3 >")
  assert_equal(Prototext.scalar_value(message, "a"), -math.huge)
  assert_equal(Prototext.scalar_value(message, "b"), 1.5)
  assert_equal(#Prototext.values(message, "c"), 2)
  assert_equal(Prototext.scalar_value(Prototext.messages(message, "e")[1], "f"), 3)
end)

test("malformed text reports an error with a line number", function()
  local cases = {
    { 'nodes {\n  id: "a"\n  position {\n    x: 1', "missing '}'" },
    { 'nodes {\n  id: "a\n}', "unterminated string" },
    { "a: 1\n}\n", "expected a field name" },
    { "a: @", "unexpected character" },
    { 'a: "\\q"', "unsupported escape" },
    { "a b", "expected ':' or '{'" },
  }
  for _, case in ipairs(cases) do
    local message, parse_error = Prototext.parse(case[1])
    assert_equal(message, nil, "should fail: " .. case[1])
    assert_contains(parse_error, case[2])
    assert_contains(parse_error, "line ")
  end
end)

test("raw line breaks in strings are read as newlines and serialized escaped", function()
  local message = parse('text: "Complete 7 orders to win\nyour share!"\nother: "a\r\nb"\n')
  assert_equal(Prototext.scalar_value(message, "text"), "Complete 7 orders to win\nyour share!")
  assert_equal(Prototext.scalar_value(message, "other"), "a\nb")
  assert_equal(Prototext.serialize(message), 'text: "Complete 7 orders to win\\nyour share!"\nother: "a\\nb"\n')
end)

test("apostrophes in text survive parsing and serialization", function()
  local message = parse('text: "Don\'t stop"\nbroken: "it\'s a\nline"\n')
  assert_equal(Prototext.scalar_value(message, "text"), "Don't stop")
  assert_equal(Prototext.serialize(message), 'text: "Don\'t stop"\nbroken: "it\\\'s a\\nline"\n')
end)

test("updates are pure", function()
  local message = parse('id: "a"\nother: 1\n')
  local updated = Prototext.with_value(message, "parent", Prototext.string_scalar("p"), { "id", "parent" })
  assert_equal(Prototext.serialize(message), 'id: "a"\nother: 1\n')
  assert_equal(Prototext.serialize(updated), 'id: "a"\nparent: "p"\nother: 1\n')
end)

test("pasting a root with the selected node's id does not self-parent", function()
  local result = paste('nodes {\n  id: "button"\n}\n',
    'nodes {\n  id: "button"\n}\nnodes {\n  id: "label"\n  parent: "button"\n}\n', "button")
  local parents = node_parent_by_id(result)
  assert_equal(parents["button"], "<root>")
  assert_equal(parents["button_1"], "button")
  assert_equal(parents["label"], "button_1")
end)

test("template children follow their renamed template", function()
  local result = paste('nodes {\n  id: "card"\n}\n',
    'nodes {\n  id: "card"\n  type: TYPE_TEMPLATE\n}\n'
    .. 'nodes {\n  id: "card/icon"\n  parent: "card"\n  template_node_child: true\n}\n'
    .. 'nodes {\n  id: "card/icon/glow"\n  parent: "card/icon"\n  template_node_child: true\n}\n')
  local parents = node_parent_by_id(result)
  assert_equal(parents["card_1"], "<root>")
  assert_equal(parents["card_1/icon"], "card_1")
  assert_equal(parents["card_1/icon/glow"], "card_1/icon")
end)

test("new ids never collide with other pasted ids or template prefixes", function()
  local result, report = paste('nodes {\n  id: "a"\n}\nnodes {\n  id: "a_2/x"\n  parent: "a"\n}\n',
    'nodes {\n  id: "a"\n}\nnodes {\n  id: "a_1"\n}\n')
  assert_equal(report.renames["a"], "a_3")
  assert_equal(#GuiPaste.find_hierarchy_problems(Prototext.messages(parse(result), "nodes")), 0)
end)

test("dangling parents become roots of the paste target", function()
  local result = paste('nodes {\n  id: "panel"\n}\n', 'nodes {\n  id: "box"\n  parent: "gone"\n}\n', "panel")
  assert_equal(node_parent_by_id(result)["box"], "panel")
  result = paste('nodes {\n  id: "panel"\n}\n', 'nodes {\n  id: "box"\n  parent: "gone"\n}\n', nil)
  assert_equal(node_parent_by_id(result)["box"], "<root>")
end)

test("pasting under a node that is not in the file fails", function()
  local scene, paste_error = GuiPaste.paste(parse('nodes {\n  id: "a"\n}\n'), parse('nodes {\n  id: "b"\n}\n'), "other")
  assert_equal(scene, nil)
  assert_contains(paste_error, "not in the target GUI file")
end)

test("clipboard without nodes fails", function()
  local scene, paste_error = GuiPaste.paste(parse('nodes {\n  id: "a"\n}\n'), parse('fonts {\n  name: "f"\n}\n'), nil)
  assert_equal(scene, nil)
  assert_contains(paste_error, "does not contain any GUI nodes")
end)

test("named resources are merged, placed in Defold order and conflicts reported", function()
  local result, report = paste(
    'fonts {\n  name: "main"\n  font: "/a.font"\n}\nnodes {\n  id: "a"\n}\nmaterial: "/m.material"\n',
    'fonts {\n  name: "main"\n  font: "/b.font"\n}\n'
    .. 'layers {\n  name: "ui"\n}\n'
    .. 'resources {\n  name: "hero"\n  path: "/hero.spinescene"\n}\n'
    .. 'nodes {\n  id: "b"\n  layer: "ui"\n  font: "main"\n  type: TYPE_CUSTOM\n  spine_scene: "hero"\n}\n')
  assert_contains(result, 'layers {\n  name: "ui"\n}\nmaterial: "/m.material"\nresources {')
  assert_contains(result, 'font: "/a.font"')
  assert_equal(select(2, result:gsub("fonts {", "")), 1)
  assert_equal(#report.warnings, 1)
  assert_contains(report.warnings[1], "Font 'main' already exists")
end)

test("missing references are reported", function()
  local _, report = paste('nodes {\n  id: "a"\n}\n', 'nodes {\n  id: "b"\n  texture: "atlas/icon"\n  layer: "top"\n}\n')
  assert_equal(#report.warnings, 2)
end)

test("layout overrides follow renamed ids", function()
  local result = paste(
    'nodes {\n  id: "a"\n}\nlayouts {\n  name: "Landscape"\n  nodes {\n    id: "a"\n  }\n}\n',
    'nodes {\n  id: "a"\n}\nnodes {\n  id: "c"\n  parent: "a"\n}\n'
    .. 'layouts {\n  name: "Landscape"\n  nodes {\n    id: "a"\n    position {\n      x: 5.0\n    }\n  }\n'
    .. '  nodes {\n    id: "c"\n    parent: "a"\n  }\n}\n')
  assert_contains(result,
    'layouts {\n  name: "Landscape"\n  nodes {\n    id: "a"\n  }\n'
    .. '  nodes {\n    id: "a_1"\n    position {\n      x: 5.0\n    }\n  }\n'
    .. '  nodes {\n    id: "c"\n    parent: "a_1"\n  }\n}\n')
end)

test("hierarchy problems are detected", function()
  local problems = GuiPaste.find_hierarchy_problems(Prototext.messages(parse(
    'nodes {\n  id: "a"\n  parent: "b"\n}\nnodes {\n  id: "b"\n  parent: "a"\n}\n'
    .. 'nodes {\n  id: "c"\n  parent: "x"\n}\nnodes {\n  id: "c"\n}\n'), "nodes"))
  assert_equal(#problems, 4)
end)

test("new file names are safe and unique", function()
  assert_equal(GuiPaste.suggest_file_name(parse('nodes {\n  id: "my/card:1"\n}\n')), "my_card_1")
  assert_equal(GuiPaste.suggest_file_name(parse('nodes {\n  id: "x"\n  parent: "y"\n}\n')), "gui_component")
  local existing = { ["card.gui"] = true, ["card_1.gui"] = true }
  assert_equal(GuiPaste.unique_file_name("card", ".gui", function(name) return existing[name] end), "card_2.gui")
end)

test("original offset is read from the clipboard comment", function()
  local offset = GuiPaste.read_original_offset('# defold_handoff_original_offset: 120 -40.5\nnodes {\n  id: "a"\n}\n')
  assert_equal(offset.x, 120)
  assert_equal(offset.y, -40.5)
  assert_equal(GuiPaste.read_original_offset('nodes {\n  id: "a"\n}\n'), nil)
  assert_equal(GuiPaste.read_original_offset('# defold_handoff_original_offset: x 1\n'), nil)
end)

test("the original offset comment does not break parsing", function()
  local fragment = parse('# defold_handoff_original_offset: 1 2\nnodes {\n  id: "a"\n}\n')
  assert_equal(#Prototext.messages(fragment, "nodes"), 1)
end)

test("shifting moves only fragment roots and keeps other components", function()
  local fragment = parse('nodes {\n  position {\n    x: 10.0\n    y: 20.0\n    z: 3.0\n    w: 1.0\n  }\n  id: "a"\n}\n'
    .. 'nodes {\n  position {\n    x: 1.0\n  }\n  id: "b"\n  parent: "a"\n}\n'
    .. 'nodes {\n  position {\n    x: 5.0\n  }\n  id: "c"\n  parent: "outside"\n}\n')
  local shifted = Prototext.serialize(GuiPaste.shift_fragment_roots(fragment, { x = 100, y = -50 }))
  assert_contains(shifted, 'position {\n    x: 110\n    y: -30\n    z: 3.0\n    w: 1.0\n  }\n  id: "a"')
  assert_contains(shifted, 'position {\n    x: 1.0\n  }\n  id: "b"')
  assert_contains(shifted, 'position {\n    x: 105\n    y: -50\n  }\n  id: "c"')
end)

test("shifting adds a position to a root without one", function()
  local shifted = Prototext.serialize(GuiPaste.shift_fragment_roots(parse('nodes {\n  id: "a"\n}\n'), { x = 2.5, y = 4 }))
  assert_contains(shifted, 'position {\n    x: 2.5\n    y: 4\n  }')
  assert(Prototext.parse(shifted))
end)

test("placing at the original position needs an offset and a parent", function()
  local fragment = parse('nodes {\n  id: "a"\n}\n')
  local placed, note = GuiPaste.place_at_original_position(fragment, { x = 1, y = 2 }, "parent")
  assert_equal(note, nil)
  assert_contains(Prototext.serialize(placed), "x: 1")
  local unplaced, no_offset_note = GuiPaste.place_at_original_position(fragment, nil, "parent")
  assert_equal(unplaced, fragment)
  assert_contains(no_offset_note, "no original position")
  local at_root, root_note = GuiPaste.place_at_original_position(fragment, { x = 1, y = 2 }, nil)
  assert_equal(at_root, fragment)
  assert_contains(root_note, "scene root")
end)

test("pasting a shifted fragment under a node keeps the shifted position", function()
  local fragment = GuiPaste.shift_fragment_roots(parse('nodes {\n  position {\n    x: 0.0\n    y: 0.0\n  }\n  id: "b"\n}\n'), { x = 7, y = 8 })
  local scene = GuiPaste.paste(parse('nodes {\n  id: "a"\n}\n'), fragment, "a")
  local result = Prototext.serialize(scene)
  assert_contains(result, 'id: "b"\n  parent: "a"')
  assert_contains(result, "x: 7\n    y: 8")
end)

--- A pasted card that was edited in Defold: moved, put on a layer, given a glow and a container for its icon.
local EDITED_CARD = [[
nodes {
  id: "hud"
}
nodes {
  position {
    x: 300.0
    y: 40.0
  }
  size {
    x: 100.0
    y: 50.0
  }
  type: TYPE_BOX
  id: "card"
  parent: "hud"
  layer: "back"
  xanchor: XANCHOR_LEFT
}
nodes {
  position {
    x: 5.0
  }
  type: TYPE_TEXT
  text: "Old"
  font: "main"
  id: "title"
  parent: "card"
  layer: "text"
}
nodes {
  type: TYPE_BOX
  id: "glow"
  parent: "card"
}
nodes {
  type: TYPE_BOX
  id: "holder"
  parent: "card"
}
nodes {
  position {
    x: 1.0
  }
  size {
    x: 10.0
    y: 10.0
  }
  type: TYPE_BOX
  id: "icon"
  parent: "holder"
}
fonts {
  name: "main"
  font: "/main.font"
}
]]

--- The same card copied again from Figma after a redesign.
local REDESIGNED_CARD = [[
nodes {
  position {
    x: 0
  }
  size {
    x: 120
    y: 50
  }
  type: TYPE_BOX
  id: "card"
  layer: "front"
}
nodes {
  size {
    x: 12
    y: 12
  }
  position {
    x: 9
  }
  type: TYPE_BOX
  id: "icon"
  parent: "card"
}
nodes {
  position {
    x: 5
    y: 0
    z: 0
    w: 0
  }
  scale {
    x: 1
    y: 1
    z: 1
    w: 1
  }
  type: TYPE_TEXT
  text: "New"
  font: "main"
  id: "title"
  parent: "card"
}
nodes {
  type: TYPE_TEXT
  text: "5"
  font: "main"
  id: "price"
  parent: "card"
}
]]

test("a GUI update takes the design and keeps what was set in Defold", function()
  local result, report = update(GuiPaste, EDITED_CARD, REDESIGNED_CARD, "card")
  local card = entry_text(result, "nodes", "card")
  assert_contains(card, "x: 300.0")
  assert_contains(card, "x: 120")
  assert_contains(card, 'layer: "back"')
  assert_contains(card, "XANCHOR_LEFT")
  assert_contains(card, 'parent: "hud"')
  local title = entry_text(result, "nodes", "title")
  assert_contains(title, 'text: "New"')
  assert_contains(title, 'layer: "text"')
  assert_contains(title, "x: 5.0")
  assert_equal(table.concat(report.updated_ids, " "), "card title icon")
  assert_equal(table.concat(report.added_ids, " "), "price")
  assert_equal(table.concat(report.unmatched_ids, " "), "glow holder")
end)

test("a node moved into a Defold container stays there, in place, but takes its size", function()
  local result = update(GuiPaste, EDITED_CARD, REDESIGNED_CARD, "card")
  local icon = entry_text(result, "nodes", "icon")
  assert_contains(icon, 'parent: "holder"')
  assert_contains(icon, "position {\n  x: 1.0\n}")
  assert_contains(icon, "x: 12")
end)

test("updating twice changes nothing the second time", function()
  local first_result = update(GuiPaste, EDITED_CARD, REDESIGNED_CARD, "card")
  local second_result, report = update(GuiPaste, first_result, REDESIGNED_CARD, "card")
  assert_equal(second_result, first_result)
  assert_equal(#report.updated_ids + #report.added_ids, 0)
  assert_equal(report.unchanged_count, 4)
end)

test("an update finds the node without a selection", function()
  local _, report = update(GuiPaste, EDITED_CARD, REDESIGNED_CARD, nil)
  assert_equal(report.updated_ids[1], "card")
end)

test("an update finds ids numbered by an earlier paste, only under the selected node", function()
  local second_card = EDITED_CARD:gsub('"(card)"', '"%1_1"'):gsub('"(title)"', '"%1_1"'):gsub('"(glow)"', '"%1_1"')
      :gsub('"(holder)"', '"%1_1"'):gsub('"(icon)"', '"%1_1"'):gsub('nodes {\n  id: "hud"\n}\n', ""):gsub("fonts .*", "")
  local result, report = update(GuiPaste, EDITED_CARD .. second_card, REDESIGNED_CARD, "card_1")
  assert_contains(entry_text(result, "nodes", "title"), 'text: "Old"')
  assert_contains(entry_text(result, "nodes", "title_1"), 'text: "New"')
  assert_equal(table.concat(report.added_ids, " "), "icon_2 price")
end)

test("an update finds ids with the prefix of a whole screen export", function()
  local file_text = 'nodes {\n  id: "shop"\n}\nnodes {\n  id: "shop_card"\n  parent: "shop"\n}\nnodes {\n  id: "shop_title"\n  parent: "shop_card"\n}\n'
  local _, report = update(GuiPaste, file_text,
    'nodes {\n  id: "card"\n}\nnodes {\n  id: "title"\n  parent: "card"\n  alpha: 0.5\n}\n', "shop_card")
  assert_equal(table.concat(report.updated_ids, " "), "shop_title")
  assert_equal(#report.added_ids, 0)
end)

test("an update without a matching node fails", function()
  local result, update_error = GuiPaste.update(parse(EDITED_CARD), parse('nodes {\n  id: "popup"\n}\n'), "card")
  assert_equal(result, nil)
  assert_contains(update_error, "Found no node to update with 'popup'")
end)

test("an update puts siblings in the design's order and keeps Defold's behind the one they followed", function()
  local file_text = 'nodes {\n  id: "p"\n}\nnodes {\n  id: "a"\n  parent: "p"\n}\nnodes {\n  id: "own"\n  parent: "a"\n}\n'
      .. 'nodes {\n  id: "extra"\n  parent: "p"\n}\nnodes {\n  id: "b"\n  parent: "p"\n}\nnodes {\n  id: "other"\n}\n'
  local result = update(GuiPaste, file_text,
    'nodes {\n  id: "p"\n}\nnodes {\n  id: "b"\n  parent: "p"\n}\nnodes {\n  id: "c"\n  parent: "p"\n}\nnodes {\n  id: "a"\n  parent: "p"\n}\n', "p")
  assert_equal(node_order(result), "p b c a own extra other")
end)

test("a removed design value goes back to its default", function()
  local result = update(GuiPaste, 'nodes {\n  id: "a"\n  alpha: 0.5\n  texture: "ui/x"\n  blend_mode: BLEND_MODE_ADD\n}\n', 'nodes {\n  id: "a"\n}\n', "a")
  assert_equal(result, 'nodes {\n  id: "a"\n  blend_mode: BLEND_MODE_ADD\n}\n')
end)

test("a node whose type was changed in Defold only gets its place and size", function()
  local result, report = update(GuiPaste, 'nodes {\n  id: "a"\n}\nnodes {\n  id: "pie"\n  parent: "a"\n  type: TYPE_PIE\n}\n',
    'nodes {\n  id: "a"\n}\nnodes {\n  id: "pie"\n  parent: "a"\n  type: TYPE_BOX\n  alpha: 0.5\n  size {\n    x: 7\n  }\n}\n', "a")
  local pie = entry_text(result, "nodes", "pie")
  assert_contains(pie, "TYPE_PIE")
  assert_contains(pie, "x: 7")
  assert_equal(pie:find("alpha", 1, true), nil)
  assert_contains(report.warnings[1], "another type")
end)

test("a root keeps its place when its pivot changes, and its flip", function()
  local result = update(GuiPaste, 'nodes {\n  id: "a"\n  position {\n    x: 100\n    y: 100\n  }\n  scale {\n    x: -1\n  }\n  size {\n    x: 40\n    y: 20\n  }\n}\n',
    'nodes {\n  id: "a"\n  size {\n    x: 40\n    y: 20\n  }\n  pivot: PIVOT_NW\n}\n', "a")
  local node = parse(entry_text(result, "nodes", "a"))
  local position = Prototext.messages(node, "position")[1]
  assert_equal(Prototext.scalar_value(position, "x"), 120)
  assert_equal(Prototext.scalar_value(position, "y"), 110)
  assert_equal(Prototext.scalar_value(Prototext.messages(node, "scale")[1], "x"), -1)
end)

--- Builds an embedded game object.
---@param id string
---@param children string[]
---@param fields string
---@param data string
---@return string
local function game_object(id, children, fields, data)
  local lines = { "embedded_instances {", '  id: "' .. id .. '"' }
  for _, child_id in ipairs(children) do
    lines[#lines + 1] = '  children: "' .. child_id .. '"'
  end
  lines[#lines + 1] = fields .. '  data: "' .. Prototext.escape_string(data) .. '"\n}\n'
  return table.concat(lines, "\n")
end

--- Builds an embedded component.
---@param id string
---@param component_type string
---@param data string
---@return string
local function component(id, component_type, data)
  return 'embedded_components {\n  id: "' .. id .. '"\n  type: "' .. component_type .. '"\n  data: "' .. Prototext.escape_string(data) .. '"\n}\n'
end

--- A level that was edited in Defold: a script on the hero, a custom material, a label font.
local EDITED_LEVEL = 'name: "main"\n'
    .. 'instances {\n  id: "camera"\n  prototype: "/camera.go"\n}\n'
    .. game_object("level", { "hero" }, "  position {\n    x: 50.0\n  }\n", "")
    .. game_object("hero", {}, "  position {\n    x: 1.0\n  }\n", 'components {\n  id: "script"\n  component: "/hero.script"\n}\n'
      .. component("body", "sprite", 'default_animation: "idle"\nmaterial: "/glow.material"\ntextures {\n  sampler: "tex0"\n  texture: "/old.atlas"\n}\n')
      .. component("name", "label", 'size {\n  x: 10.0\n}\ntext: "Bob"\nfont: "/my.font"\nmaterial: "/label.material"\n')
      .. component("hitbox", "collisionobject", 'type: COLLISION_OBJECT_TYPE_KINEMATIC\n'))

--- The same level copied again from Figma after changes.
local REDESIGNED_LEVEL = 'name: "level"\n'
    .. game_object("level", { "hero", "tree" }, "", "")
    .. game_object("hero", {}, "  position {\n    x: 2\n  }\n",
      component("body", "sprite", 'default_animation: "idle"\ntextures {\n  sampler: "texture_sampler"\n  texture: "/new.atlas"\n}\n')
      .. component("name", "label", 'size {\n  x: 10\n}\ntext: "Rob"\nfont: "/builtins/fonts/default.font"\nmaterial: "/builtins/fonts/label-df.material"\n'))
    .. game_object("tree", {}, "", component("crown", "sprite", 'default_animation: "tree"\n'))

test("a collection is pasted under a game object with new ids", function()
  local collection, report = CollectionPaste.paste(parse(EDITED_LEVEL), parse(REDESIGNED_LEVEL), "level")
  assert(collection, report)
  local result = Prototext.serialize(collection)
  assert_contains(entry_text(result, "embedded_instances", "level"), 'children: "hero"\nchildren: "level_1"')
  assert_contains(entry_text(result, "embedded_instances", "level_1"), 'children: "hero_1"\nchildren: "tree"')
  assert_equal(report.pasted_count, 3)
  assert_equal(report.renames["hero"], "hero_1")
end)

test("a collection is not pasted into a collection file", function()
  local file_text = 'name: "a"\ncollection_instances {\n  id: "sub"\n  collection: "/sub.collection"\n}\n'
  local result, paste_error = CollectionPaste.paste(parse(file_text), parse(REDESIGNED_LEVEL), "sub")
  assert_equal(result, nil)
  assert_contains(paste_error, "is a collection file")
end)

test("a collection update takes the design and keeps scripts, materials and fonts", function()
  local result, report = update(CollectionPaste, EDITED_LEVEL, REDESIGNED_LEVEL, "level")
  assert_contains(entry_text(result, "embedded_instances", "level"), "x: 50.0")
  local hero = parse(entry_text(result, "embedded_instances", "hero"))
  assert_equal(Prototext.scalar_value(Prototext.messages(hero, "position")[1], "x"), 2)
  local data = Prototext.scalar_value(hero, "data")
  assert_contains(data, "/hero.script")
  assert_contains(data, "collisionobject")
  local components = Prototext.messages(parse(data), "embedded_components")
  local body = Prototext.scalar_value(components[1], "data")
  assert_contains(body, "/glow.material")
  assert_contains(body, 'sampler: "tex0"\n  texture: "/new.atlas"')
  local name = Prototext.scalar_value(components[2], "data")
  assert_contains(name, 'text: "Rob"')
  assert_contains(name, "/my.font")
  assert_equal(table.concat(report.updated_ids, " "), "level hero")
  assert_equal(table.concat(report.added_ids, " "), "tree")
  assert_equal(#report.unmatched_ids, 0)
end)

test("updating a collection twice changes nothing the second time", function()
  local first_result = update(CollectionPaste, EDITED_LEVEL, REDESIGNED_LEVEL, "level")
  local second_result, report = update(CollectionPaste, first_result, REDESIGNED_LEVEL, "level")
  assert_equal(second_result, first_result)
  assert_equal(report.unchanged_count, 3)
end)

test("a collection update lists sprites that left the design and leaves files alone", function()
  local file_text = 'name: "a"\ninstances {\n  id: "tree"\n  prototype: "/tree.go"\n}\n'
      .. game_object("level", { "hero", "tree" }, "", "") .. game_object("hero", {}, "", component("shadow", "sprite", 'default_animation: "s"\n'))
  local result, report = update(CollectionPaste, file_text, REDESIGNED_LEVEL, "level")
  assert_equal(table.concat(report.unmatched_ids, " "), "hero#shadow")
  assert_contains(report.warnings[1], "'tree' is a separate file")
  assert_contains(entry_text(result, "instances", "tree"), "/tree.go")
end)

test("children listed by several ancestors belong to the closest one", function()
  local clipboard_text = 'name: "a"\n' .. game_object("a", { "b", "c" }, "", "") .. game_object("b", { "c" }, "", "") .. game_object("c", {}, "", "")
  local collection = CollectionPaste.paste(parse('name: "x"\n'), parse(clipboard_text), nil)
  assert_equal(entry_text(Prototext.serialize(collection), "embedded_instances", "a"), 'id: "a"\nchildren: "b"\ndata: ""\n')
end)

test("strings split over lines keep their lines", function()
  local text = 'embedded_instances {\n  id: "a"\n  data: "one\\n"\n  "two\\n"\n  ""\n}\n'
  assert_equal(Prototext.serialize(parse(text)), text)
  local scalar = Prototext.embedded_text_scalar('a: "x"\nb: 1\n')
  assert_equal(Prototext.serialize(Prototext.message({ { key = "data", value = scalar } })), 'data: "a: \\"x\\"\\n"\n"b: 1\\n"\n')
end)

print(string.format("%d tests, %d failed", test_count, failures))
if failures > 0 then
  os.exit(1)
end
