# Defold Handoff Paste Prototext

A Defold editor extension that pastes designs copied with the Defold Handoff plugin for Figma into your `.gui` and `.collection` files. When the design changes, it can update what you pasted earlier and keep the work you did in Defold.

It adds commands to the editor only. It adds no components or scripts to your game.

## Installation

1. Open `game.project` in your Defold project.
2. Add the library URL to **Project ▸ Dependencies**:

   ```
   https://github.com/uncleF/DefoldHandoffPastePrototext/archive/refs/tags/v1.0.0.zip
   ```

   Other versions are on the [releases page](https://github.com/uncleF/DefoldHandoffPastePrototext/releases).
3. Select **Project ▸ Fetch Libraries**.

If the commands do not appear, select **Project ▸ Reload Editor Scripts**.

### Requirements

- Defold 1.12.3 or newer is recommended. For older versions, see [Older Defold versions](#older-defold-versions).
- Windows and macOS need nothing else.
- Linux needs a clipboard tool: `xclip` (X11) or `wl-clipboard` (Wayland).

## Usage

Copy a layer in Figma with Defold Handoff (for example, with **Copy GUI**), then run a command in Defold.

> **These commands cannot be undone.** They save your open files and then write the target file on disk. Commit your project first.

| Command | Where | What it does |
| --- | --- | --- |
| **Paste from Defold Handoff** | Right-click in the Outline | Adds the copied nodes or game objects under the selected item. |
| **Paste from Defold Handoff at Original Position** | Right-click in the Outline | The same, but places GUI nodes where they were in Figma, relative to their parent. |
| **Update from Defold Handoff** | Right-click in the Outline | Applies design changes to the selected item and everything under it. |
| **Paste from Defold Handoff as a New File** | Right-click in Assets | Creates a `.gui` or `.collection` file in the selected folder. Existing files are never overwritten. |

GUI nodes go into `.gui` files and game objects into `.collection` files. To paste at the top level, select the root of the file in the Outline.

### Pasting

- An id that is already taken gets a number: `button` becomes `button_1`. The message after the paste lists the renamed ids.
- Fonts, textures, layers and materials used by GUI nodes are added to the file. If the file already has one with the same name, yours is kept.
- You get a warning if a pasted node uses something that the file does not define.
- **At Original Position** needs a parent node that matches the layer's parent in Figma. At the root of a file, and for game objects, it works like a regular paste.

### Updating

Select the item you pasted from the layer, copy the layer again in Figma, and run **Update from Defold Handoff**. Items are matched by id, including ids that got a number or a prefix.

| | Taken from Figma | Kept from Defold |
| --- | --- | --- |
| **GUI nodes** | Position, rotation, scale, size, pivot, colors, text, font, texture, slice 9, clipping, visibility | Layer, material, anchors, adjust mode, blend mode, enabled, inherit alpha |
| **Game objects** | Position, rotation, scale, sprite image and size, label text and colors | Scripts and other components, materials, blend modes, label font, sampler |

- The selected item stays where you put it.
- New layers are added. Items that are not in the Figma copy are kept and listed, never deleted.
- Nodes that you moved into a container made in Defold stay there.
- If you changed a node's type in Defold, only its place and size are updated.
- Game objects stored in their own `.go` files get only their place updated.

## Troubleshooting

**"No target file"**: right-click the root of the `.gui` or `.collection` file in the Outline and try again.

**"The clipboard does not contain anything from Defold Handoff"**: copy the layer in Figma again. Something else may have replaced it in the clipboard.

**"The selected game object belongs to another collection file"**: open that collection and run the command there.

**"Could not read the clipboard"** on Linux: install `xclip` or `wl-clipboard`.

### Older Defold versions

Before 1.12.3, the editor does not tell the extension which file the selected item belongs to. Select the root of the file in the Outline and run **Edit ▸ Defold Handoff** to set the target, then use the commands as usual. Set the target again when you switch to another file.

## Development

The parsing and merging code is plain Lua and is tested outside the editor. Run the tests from the project root with Lua 5.2 (in Lua 5.4, some tests fail because it formats numbers differently):

```
lua5.2 tests/run_tests.lua
```

## License

[GPL-3.0-or-later](LICENSE)
