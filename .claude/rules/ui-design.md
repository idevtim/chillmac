# UI Design Rules

- Native macOS look: system popover material (`theme.background`), no custom gradients
- Grouped rounded boxes (`cardBackground`) with hover-highlighted rows; chevrons on rows that open something
- SF Symbols for icons, weight matched to adjacent text; use level variants for values that change
- Colour tiles (`IconTile`) lead vitals rows, detail panel headers and Settings rows
- Popover and detail panels are 360pt wide (`PopoverView.width`, `DetailPanelScaffold.width`)
- Buttons, links and switches use the system accent colour
- Temperature displays support both °F and °C via the global toggle
- Footer: resize handle, then "Settings…" and "Quit ChillMac" as menu items
- The menu bar icon is `fan.fill`, the same symbol as the Left Fan / Right Fan rows; the update badge is a download arrow in its bottom-right corner
