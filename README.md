# Alt-Tab Live Previews for Omarchy

An Alt+Tab window switcher for the Omarchy shell, the way it works on Windows:
hold `Alt`, press `Tab`, see a live preview of every window, let go to switch.

![The switcher open over a desktop](preview.png)

![Moving the selection along the row](screenshot-2.png)

- Live previews of the windows themselves, not just icons
- Most recently used order, left to right; a quick tap flips between your last two windows
- Follows your Omarchy theme: colors, font and corners, live
- Windows from every workspace and monitor, minimized ones included

## Install

```bash
omarchy plugin add https://github.com/Y1-Bit/omarchy-switcher.git --enable
```

The plugin does not touch your keybindings. Add these to
`~/.config/hypr/bindings.lua` yourself; they replace Omarchy's default
`Alt+Tab` ("Focus on next window"):

```lua
-- Alt+Tab window switcher. The pick happens when Alt is released, and only
-- after a Tab press opened the switcher.
local switching = false
local function switcher(method)
  return function()
    switching = true
    hl.exec_cmd("omarchy-shell -q io.github.y1-bit.window-switcher " .. method)
  end
end
o.rebind("ALT + TAB", "Next window (switcher)", switcher("next"))
o.rebind("ALT + SHIFT + TAB", "Previous window (switcher)", switcher("prev"))
for _, key in ipairs({ "ALT + code:64", "ALT + code:108" }) do
  o.bind(key, "Pick the switcher's window", function()
    if switching then
      switching = false
      hl.exec_cmd("omarchy-shell -q io.github.y1-bit.window-switcher commit")
    end
  end, { release = true, transparent = true, ignore_mods = true, non_consuming = true })
end
```

Hyprland reloads the file when you save it. The last two binds name left and
right `Alt` by keycode because a release bind on `Alt_L` or `Alt_R` does not
fire while `Tab` is still held.

## Use

| Key | Action |
| --- | --- |
| `Alt` + `Tab` | Open, then move to the next window |
| `Alt` + `Shift` + `Tab` | Move to the previous window |
| Release `Alt` | Switch to the selected window |
| `Left` / `Right` | Move the selection |
| `Enter` or a click | Switch to that window |
| `Escape` or a click outside | Close without switching |

Minimized windows sit in the same most-recently-used order, dimmed under a round
badge with a minimize sign. Picking one brings it back to the workspace you are on and focuses it.
Windows on other special workspaces (scratchpads) are left out of the list.

## Good to know

- While the switcher is open it shows live previews of all your windows,
  including ones on other workspaces. Keep that in mind when sharing your screen.
- The card stays within 80% of the screen's width and 60% of its height. With
  more windows the previews shrink first, then wrap into two rows; past that the
  rows scroll with the selection, and a bar on the right shows there are more.
- The 12 most recent windows get a live preview, the rest show their icon.
- If you reload the Hyprland config while holding `Alt`, the switcher stays
  open until you press `Enter` or `Escape`.
- `Alt` + `Shift` + `Tab` conflicts with the `grp:alt_shift_toggle` keyboard layout shortcut.

## Requirements

Omarchy 4.6 or later with Hyprland. No other dependencies.

The switcher asks Omarchy's own lock screen whether the session is locked,
and stays closed whenever the answer is anything but "unlocked". With a
different lock screen it will not open.

## Remove

```bash
omarchy plugin remove io.github.y1-bit.window-switcher
```

Then delete the block you added to `~/.config/hypr/bindings.lua`; the default
`Alt+Tab` comes back on its own.

## License

MIT
