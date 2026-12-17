-- Unit tests for prototext.lua and gui_paste.lua.
-- Run `lua tests/run_tests.lua` from the project root.

package.path = "./?.lua;" .. package.path

local Prototext = require("defold_handoff_paste_prototext.prototext")
local GuiPaste = require("defold_handoff_paste_prototext.gui_paste")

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
  assert_equal(GuiPaste.unique_file_name("card", function(name) return existing[name] end), "card_2.gui")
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

print(string.format("%d tests, %d failed", test_count, failures))
if failures > 0 then
  os.exit(1)
end
