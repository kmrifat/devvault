# Desktop design: native per OS (TablePlus style)

The approved desktop direction (owner review, 2026-10-08), following
[ADR-0005](../adr/0005-desktop-ui-kits.md). The frames are drawn on the
**Desktop · macOS** page of `design/DevVault.fig` (names start with `N`),
and exported here under `desktop/`.

- **Reference platform:** macOS. Windows and Linux use the same layout
  with their own kit's controls (see [Per OS](#per-os)).
- **Phones:** unchanged. They keep bc_ui and the B-frames.
- **Appearance:** every screen in light. The vault window, import and
  Settings are also drawn in dark to set the dark palette. The app follows
  the system setting.

## Frames

| Frame | Screen | Light | Dark |
|---|---|---|---|
| N00 | Unlock: compact window, password + Touch ID, recovery link | [png](desktop/N00-unlock-light.png) | |
| N01 | Create vault: password, strength, Argon2 note | [png](desktop/N01-create-light.png) | |
| N02 | Recovery kit: the key, Save PDF / Print / Copy, confirm | [png](desktop/N02-recovery-kit-light.png) | |
| N03 | Vault window: source list, toolbar, table, inspector, status bar | [png](desktop/N03-vault-light.png) | [png](desktop/N03-vault-dark.png) |
| N03u | Update strip under the toolbar: the one-time "Check GitHub…?" question, then a newer release (P6-02, ADR-0007). Drawn in code first, not yet in `DevVault.fig` | [png](../../screenshots/N03-update-ask-light.png), [available](../../screenshots/N03-update-available-light.png) | [png](../../screenshots/N03-update-ask.png), [available](../../screenshots/N03-update-available.png) |
| N03e | Item editor (sheet) | [png](desktop/N03e-item-editor-light.png) | |
| N04 | Import (sheet) | [png](desktop/N04-import-light.png) | [png](desktop/N04-import-dark.png) |
| N05 | Conflict (sheet): choose per field, Keep Both | [png](desktop/N05-conflict-light.png) | |
| N06 | Expiry: grouped table, where each date came from, no-expiry count | [png](desktop/N06-expiry-light.png) | |
| N07 | Settings window (⌘,): Security | [png](desktop/N07-settings-security-light.png) | [png](desktop/N07-settings-security-dark.png) |
| N07b | Settings window: Sync (storage form, Pair) | [png](desktop/N07b-settings-sync-light.png) | |
| N07c | Settings window: General (appearance, reminders, check for updates) | [png](desktop/N07c-settings-general-light.png) | |
| N07d | Settings window: AI Agents (allow, metadata, Claude Code setup, clients, activity; P5-06). Drawn in code first, not yet in `DevVault.fig` | [png](../../screenshots/N07d-settings-agents-light.png) | [png](../../screenshots/N07d-settings-agents.png) |
| N08 | Pair a device (sheet) | [png](desktop/N08-pair-device-light.png) | |
| N09 | AI agent asks for secrets (sheet): reason, items, where the values go (P5-05). Drawn in code first, not yet in `DevVault.fig` | [png](../../screenshots/N09-agent-reveal-light.png) | [png](../../screenshots/N09-agent-command.png) |
| N09b | AI agent asks to connect (sheet) | [png](../../screenshots/N09b-agent-pair-light.png) | |

### P8 team vaults

Drawn in code first, not yet in `DevVault.fig`. The frames of the team
screens themselves (T02 on) are in the private repository (ADR-0008 §12).

| Frame | Screen | Light | Dark |
|---|---|---|---|
| T01 | Vault switcher: the sidebar's header names the vault in front, with its members, and drops the list of vaults | [png](../../screenshots/T01-vault-switcher-light.png) | [png](../../screenshots/T01-vault-switcher.png) |
| T01b | A vault this person may only read: why, under the toolbar; nothing that edits | [png](../../screenshots/T01b-vault-viewer-light.png) | |

### P7 feedback round

The changes from developer feedback on 1.0.1 (docs/PLAN.md › P7) were
drawn first on the **Proposal · Sidebar & menus** page of
`design/DevVault.fig`, frames P1–P9, exported under
[`desktop/p7/`](desktop/p7/): the sidebar before and after (P1–P3), the
context menu (P4), icon sizes (P5), password dots (P6), clarity (P7),
consistency (P8) and Settings with the two owner decisions (P9). The
code's screenshots under `screenshots/` show the result.

## Structure

- **Main window:** source-list sidebar (220 pt), a unified toolbar
  (52 pt), then content.
  - The **content** is a resizable item table (about 400 pt) beside an
    inspector, with a 24 pt status bar along the bottom.
  - The **sidebar** holds:
    - the vault switcher;
    - the smart lists, with counts: All items, Expiring in 30 days,
      Expired, Conflicts;
    - the explorer, like a file explorer (P7-03, frame P2): each
      organization is a **section header** (small, bold, with its symbol)
      over its apps, which sit at the first level with their items one
      step in. Organizations are listed A–Z, then "Personal" for apps
      without one; "No app" sits in Personal, which shows for it even
      when every app has an organization. Without any organization there
      is one "Apps" section. On hover a header shows + (a new app there)
      and its fold chevron; a closed section always shows its chevron.
      Every app shows, with or without items; apps start closed unless
      they hold the selection, and a hovered app shows + (a new item in
      it) in place of its count. An item row shows the item's type icon
      and title; where two items in an app share a name, it also shows
      the environment, as a dot and its name. Clicking an organization or
      app lists its items; clicking an item selects it.
    - Every explorer row has a context menu, its commands in groups
      split by separators (shown here as |), as macOS groups a menu's:
      - organization: New app in *organization*…, New item…, New secure
        note… | New organization… | Edit organization… (its name and
        Markdown notes) | Delete organization… (its apps stay, under
        Personal);
      - app: New item…, New secure note… | Edit app…, Move to
        organization…, Remove from *organization* | Delete app…;
      - item (also on table rows): Edit item…, Move to app… | Delete
        item…;
      - the Apps label (without organizations): New organization…, New
        app…, New item…, New secure note….
    - On macOS these menus, and pull-down buttons, are AppKit's own
      `NSMenu` (P7-01), with an SF Symbol beside each command; Windows
      and Linux use their kit's menus.
    - An empty vault's explorer says what apps and organizations are for,
      with New app… and New organization… (frame P3).
    - A selected organization shows, over its items, how many apps it
      has, Edit organization… and its notes, folded to their first line
      like an app's.
    - A secure note (File › New Secure Note, ⇧⌘N) is an item whose body
      is Markdown. Its sheet swaps the fields, expiry and notes for the
      WYSIWYG note editor, with Preview / Markdown over it; the inspector
      shows the note rendered first, with Copy (through the clipboard
      guard).
    - An organization can be empty (SPEC §6.7): New organization… makes
      one to drag apps into.
    - Drag to rearrange. An item (from the explorer or the table) dropped
      on an app, "No app" or another item moves to that app. An app
      dropped on an organization (or Personal) moves into it. Both toasts
      offer Undo. Drags start from a mouse only, so touch still scrolls.
      Holding a drag over a closed organization or app for a moment
      opens it, so the drop can go onto a row inside.
    - The keyboard works it like a file explorer: ↑/↓, Home and End move
      a cursor (an accent focus ring, frame `N03-explorer-focus`); →
      opens a row or steps into it, ← closes it or steps out; Enter or
      Space opens what the row lists; F2 renames an organization or
      edits an app or item; Delete (⌘⌫ on macOS) deletes; Shift-F10 or
      the menu key opens the row's menu; typing jumps to a row by name.
      Clicking a row puts the cursor there.
    - Tags;
    - New app, always in view, above the footer;
    - a footer with Settings and the auto-lock time.
  - The **toolbar** has the title and path, the labelled Import and New
    buttons (New drops Item…, Secure note…, App…, Organization…), the
    search field (⌘F), sync status and Lock. On Settings it has only the
    title, sync status and Lock.
  - Above the **item table**, the All / Expiring / Files / Secrets scope
    bar, then Platform and Environment pop-ups when the listed items
    have more than one of either.
  - The **item table** has columns Name / Type / Expires and is sortable.
    - Rows are 40 pt and two lines: the name, then the file name in mono,
      or else the platform and environment in words, or else the type.
    - Rows alternate shades (zebra).
    - The selected row is filled with the accent colour.
    - Warning and conflict show as badges.
  - The **inspector**:
    - a header (type tile, name, path) with Export, Edit and Delete (a
      trash button);
    - an expiry box with where the date came from;
    - a Fields table (value, "From file" when read from the file, reveal,
      copy); secrets show eight drawn dots;
    - a File box (Save As…, Replace…);
    - Notes.
    - With nothing selected: Import a file… and New item…, and the
      shortcuts.
- **Sheets** (import, editor, conflict, pairing) slide down from the
  toolbar. They use a classic macOS form: labels right-aligned to a fixed
  column, then controls, with Cancel and the default action (blue) bottom
  right.
- **Settings** opens in the main window (owner decision, P7) with icon
  tabs: General, Security, Sync, AI Agents. Its toolbar drops the vault's
  tools; ⌘F from Settings goes back to the vault's search.
- **Lock screens** (unlock, create, recovery kit) are a compact centred
  window (560 pt) with the app mark.

## Controls (macOS sizes)

| Control | Size | macos_ui |
|---|---|---|
| Text field, secure field | 22 pt high, 5 pt radius | `MacosTextField` (`obscureText`) |
| Pop-up (fixed choices) | 22 pt, blue arrows | `MacosPopupButton` |
| Combo box (suggest + type your own) | 22 pt field, chevron inside its trailing edge | DevVault widget: `MacosTextField` + a menu in the macOS style (`MenuAnchor`) |
| Token field (tags) | 22 pt, pill tokens (Windows and Linux: as tall as their text fields) | DevVault widget |
| Push button / default | 22 pt (24 in the inspector) | `PushButton` (`secondary` for plain) |
| Segmented control | 22 pt | `MacosSegmentedControl` |
| Switch, checkbox, radio | system sizes | `MacosSwitch`, `MacosCheckbox`, `MacosRadioButton` |
| Search field | 28 pt in the toolbar | `MacosSearchField` |
| Sidebar rows | 28 pt, 16 pt icons, 18 pt app badges, 12 pt chevrons | DevVault rows (`vault_sidebar.dart`) |
| Toolbar symbols | 18 pt | `DesktopIconButton` |
| Inline actions (copy, reveal, remove, +) | 16 pt in a 24 × 24 pt target | `DesktopIconButton` |
| Table header / rows | 24 pt / 40 pt (32 pt in Expiry) | DevVault table over `ListView` |

Nothing clickable is smaller than 24 × 24 pt (WCAG 2.5.8), and a
clickable symbol is never in the tertiary text colour (P7-02;
`DesktopMetrics`). Secure fields type `●`, the system's dot.

Body text is 13 pt and secondary text 11–12 pt. Mono text (IDs,
fingerprints, file names, keys) is JetBrains Mono 11–12 pt. The frames use
Inter in place of SF Pro, but the app uses the system font on macOS.

## Colours

Light (dark):

| Token | Light | Dark |
|---|---|---|
| Window / content | `#FFFFFF` | `#1E1E1E` |
| Sidebar (vibrancy) | `#ECEAEF` | `#29272E` |
| Toolbar, status bar, table header | `#FAFAFA` | `#2B2B2D` / `#252527` |
| Separator | `#E3E3E6` | `#000000` (panes), `#3A3A3C` (inside) |
| Zebra row | `#F5F5F7` | `#242426` |
| Group box | `#F6F6F8` / `#FFFFFF`, stroke `#E3E3E6` | `#2A2A2C` / `#252527`, stroke `#3A3A3C` |
| Text / secondary / tertiary | `#1D1D1F` / `#66666B`¹ / `#8E8E93` | `#F5F5F7` / `#98989D` / `#8D8D93` |
| Accent, selection | `#0A64D8` | `#0A64D8` (icons `#4D9BFF`) |
| Success | `#1F9D55` | `#32D74B` |
| Warning | `#C77700`, badge `#FFF1D6` / `#A15C00` | `#FFB340`, badge `#3D2E12` |
| Danger | `#D70015`, badge `#FDE8EA` | `#FF6961`, badge `#3D1A1A` |
| Destructive button (white label) | `#D70015` | `#D70015`² |
| Conflict | `#8944AB`, badge `#F1E4F8` | `#D49BF5`, badge `#3A2846` |

¹ The frames use `#6E6E73`, which is 4.25:1 on the sidebar. The app uses
`#66666B`, the nearest shade that reaches WCAG AA (4.5:1) there. Tertiary
text is only for placeholders and disabled controls.

² White on `#FF6961` is 2.8:1, so a filled destructive button keeps the
light red in dark mode (5.4:1). Windows and Linux fill it; macOS draws a
plain button with a red label in light mode, and fills it in dark mode,
where that label would be 2.4:1 on the button.

### Linux (Yaru)

Linux follows Ubuntu: the accent is Ubuntu's orange, `#E95420`
(`YaruColors.orange`, the Yaru theme's primary), wherever the app uses
its accent, and the default button stays Yaru's green suggested action
(`#0E8420`). White on `#E95420` is only 3.6:1, so the bright orange
carries symbols, rings and washes, not text (the app mark, focus and
drop rings, tag pills, Yaru's own checkboxes and switches). What carries
text takes Yaru's darker orange, `#9D3E1C` (its dark theme's secondary:
Ubuntu orange 30% darker and 15% less saturated):

| Token | Light | Dark |
|---|---|---|
| Accent (rings, app mark, pill wash) | `#E95420` | `#E95420` |
| Selection (sidebar, item table, quick open), white text | `#9D3E1C` (6.7:1) | `#9D3E1C` (6.7:1) |
| Accent icons and links | `#9D3E1C` (6.7:1 on white) | `#ED764D`, Yaru's light secondary (5.8:1 on the window) |

Yaru draws its own selected list rows as a grey wash and its chips as the
accent at 40% under plain text. A selected row here keeps the shape it has
on the other kits, filled, with white text, in the darker orange: a pale
tint under dark text passes as colours, but the rendered contrast check
reads it against the sidebar around it and fails it. Everything else
(surfaces, text, status colours) is the table above.

In code these come from the kit's theme (`MacosTheme`, `MacosColors`) plus
DevVault's own tokens (`DesktopColors`, read with `context.desktopColors`)
for the surfaces, fields, badges and group boxes. `DesktopColors.of` takes
the kit, so Linux gets the orange palette. No colour is hard-coded in a
screen. `test/desktop_colors_test.dart` holds every kit's text pairs to AA.

## In code

The desktop layer is `lib/shared/desktop/`, and desktop screens import it
through `package:devvault/shared/desktop_ui.dart`:

- `DesktopTheme` goes in `MaterialApp.builder` and picks the kit for the
  OS (`DesktopKit`), so menus the kits push as routes are themed too.
- `DesktopColors` and `DesktopMetrics` hold the tokens and sizes above.
- Controls: `DesktopTextField` (also the secure field, and a text area;
  a multi-line field with `onSubmitted` wraps one value, like the recovery
  key, and Return submits it), `DesktopComboBox`,
  `DesktopPopup`, `DesktopTokenField`, `DesktopButton`, `DesktopSegmented`,
  `DesktopSwitch`, `DesktopCheckbox`, `DesktopIconButton`,
  `DesktopSearchField`, and `DesktopForm` / `DesktopFormRow` for sheet
  forms (on macOS, rows sit at a fixed 31 pt pitch, since a text field
  keeps room for its focus ring).
- `DesktopDateField`: a date field (medium format, "Mar 1, 2027") with a
  calendar to pick from and a Clear action; typing `YYYY-MM-DD` still
  works. macOS drops macos_ui's graphical `MacosDatePicker` in the menu
  style, Windows opens Fluent's `CalendarView` in a flyout, Linux drops
  Material's `CalendarDatePicker` in a popover.
- `showDesktopSheet` + `DesktopSheet` (title, optional icon tile and
  message or subtitle, content, buttons bottom right, Escape closes; on
  macOS it hangs from the toolbar) and `DesktopGroupBox` for the sheets
  and the inspector's boxes. `DesktopFormRow` takes an `error` that
  replaces its note in red. A sheet grows with its content up to the
  window's height; past that its title and buttons stay put and the
  content between them scrolls.
- `DesktopScrollView`: a scroll area that shows it scrolls. While the
  content is taller than the room, the kit's scroll bar stays visible
  (macOS would hide it until you scroll) and each cut edge gets a hairline
  (a sheet's content) or a fade into the box's colour (the import sheet's
  Details box, which holds about seven rows and scrolls the rest).
- `showDesktopPanel` + `DesktopPanel`: a floating panel near the top of the
  window, like Spotlight (quick open, ⌘K). `DesktopRadio` (the conflict
  sheet's choices) and `DesktopProgress` (a spinner).
- `showDesktopToast`: a short, passing message with an optional action
  (Undo). On macOS it's a banner like Notification Center's, at the
  bottom right just above the status bar (`DesktopMetrics.toastInset`,
  12 pt, from the right edge and above the status bar), so it never
  covers the toolbar or the inspector's Export / Edit / ⋯ (WALK-05). It
  slides in from the right and below: a status symbol, the title in
  bold, a push button for the action, and, on hover, a round × over its
  top-left corner. Hovering keeps it open. On Windows it's Fluent's
  `InfoBar`, bottom centre where `displayInfoBar` puts it (its 24 pt
  margin ends it at the status bar's top edge); on Linux, a Yaru
  snackbar, bottom centre, the same 12 pt above the status bar. One
  shows at a time. Screens call `showAppToast`, which picks this on
  desktop and bc_ui's toast on phones. Frames: `N03-toast`,
  `N03-toast-light`.
- `DesktopPullDownButton`: an icon push button (⋯) that drops a menu of
  commands, destructive ones in red (the inspector's Replace file… and
  Delete item…). `DesktopContextMenu` opens the same kind of menu where
  its child is right-clicked (long-pressed on touch), and exposes each
  command as a semantics action (the sidebar rows' menus). An open menu
  takes the keyboard (`DesktopMenuFocus`): opened from the keyboard its
  first command is highlighted, after a click nothing is until ↓ or ↑;
  Return or Space runs a command and Escape closes it, giving the
  keyboard back where it was. A `DesktopMenuAction` that `startsGroup`
  sits below a separator. On macOS both menus, like the pop-ups, combo
  boxes and date field (`MacosMenuStyle`), are drawn after the system's:
  a translucent panel that blurs the window behind it, 12 pt corners, a
  hairline border and soft shadow, 24 pt rows that fill with the accent,
  hairline separators. On Windows they are Fluent's own flyout menus. On
  Linux (`YaruMenuStyle`) they follow GNOME's popover menus in Yaru's
  colours: a 12 pt panel with a 6 pt inset, 32 pt rows that light up as
  rounded pills, separators inside the inset. `DesktopScopeBar`: recessed scope buttons that narrow a
  list (the table's All / Expiring / Files / Secrets); a segmented control
  is for settings.
- `DesktopLockWindow` for the lock screens (unlock, create, recovery kit,
  recover, join): a centred `lockWidth` column on the lock-window colour,
  with the app mark, and a footer row for a link and the default button.
  `DesktopLink` is a text link (Fluent `HyperlinkButton`, Yaru
  `TextButton`); `DesktopButton` can lead with a symbol.
- `DesktopSymbol` / `DesktopIcon`: icons by meaning, drawn from each OS's
  own set (Cupertino, Fluent, Yaru). CupertinoIcons has no Touch ID or
  Face ID glyph, so macOS uses the app's Lucide ones for those two.
- `DesktopTypeTile` (`lib/features/vault/desktop_item_type.dart`, beside
  each type's symbol and tint): the item-type tile of the inspector
  header, the import and editor sheets and quick open, the type's symbol
  on a light wash of its tint. Phones keep bc_ui's `TypeIconTile`.
- `DesktopWindow`: the main window's frame. In the app on macOS it is
  `MacosWindow` + `Sidebar`, so the sidebar runs under the traffic lights
  with the system's vibrancy and can be resized; `macos_window_utils` sets
  the window's look (transparent title bar, full-size content) and
  `window_manager` its size. Windows, Linux and tests draw the same layout
  in flat colours under the OS's own title bar.

The shell (`lib/app/desktop_shell.dart`) puts the source list
(`VaultSidebar`), toolbar (`ShellToolbar`) and status bar (`ShellStatusBar`)
in that frame. The vault branch is the item table
(`lib/features/vault/vault_list_pane.dart`) beside the inspector
(`desktop_inspector.dart`); the status bar shows the selected item's
created / updated line. On Expiry (N06) the status bar counts the items
with and without a date ("6 dated · 36 without a date", or "1 expired"
under Expired) and says whether reminders are on, from the Expiry
reminders setting.

Each control is drawn by the running OS's kit and behaves the same on all
three (`test/desktop_controls_test.dart`). A pop-up's long choice ends in
an ellipsis within the button; on macOS its menu shows it in full up to
`DesktopMetrics.menuMaxWidth` (400 pt), as a macOS menu does. The macOS
kit's goldens are `screenshots/desktop-controls-macos-{light,dark}.png`,
`desktop-combo-menu-macos-light.png` and
`desktop-popup-long-label-macos-light.png`; the same form in the other
kits is `desktop-controls-{fluent,yaru}-{light,dark}.png` (see
[Screenshots per OS](#screenshots-per-os)).

## Menu bar (macOS)

Built with `PlatformMenuBar`:

| Menu | Items |
|---|---|
| DevVault | About, Settings… ⌘,, Quit |
| File | New Item ⌘N, Import… ⌘I |
| Edit | Copy, Paste, Select All, Find ⌘F |
| View | Quick Open ⌘K |
| Vault | Sync Now ⌘R, Lock ⌘L, Expiry |
| Window | Window |
| Help | DevVault Help, Using DevVault with AI Agents, Report an Issue… |

Items are disabled while the vault is locked, except Help's. Help opens
pages on GitHub in the browser: the README, `docs/agent/USING.md` and a
new issue.

In code: `lib/app/app_menus.dart` (`AppMenus`) above the Navigator, so the
menu bar is there on the lock screens too. On macOS it's `PlatformMenuBar`,
which owns the shortcuts. Edit is rebuilt there (Undo, Redo, Cut, Copy,
Paste, Select All) because the menu bar replaces the default one. Windows
and Linux get a menu bar along the top of the window (File, Edit, View,
Vault, Help; Settings and Quit in File, About in Help) and keep their key
handlers. The vault window binds the commands only it can run (New Item,
Import, Find, Quick Open) through `DesktopCommands`. Help opens its pages
through `linkOpenerProvider`.

On macOS, Settings is its own window (⌘,, the sidebar's Settings, the
sync status when sync is off), like other Mac apps; on Windows and Linux
it is a page in the main window. The window is a second Flutter engine
(desktop_multi_window), so it has none of the main window's memory and
never opens the vault. The main window keeps the session, sync, updates and
the agent bridge, and talks to it over `lib/app/settings_bridge.dart`: it
sends a snapshot of what Settings shows whenever that changes, and runs
what the window asks (a setting, a password check or change, a new
recovery key, Touch ID, a storage test, Sync Now, revoking an agent). The
window runs the same Settings UI on providers that mirror the main
window's (`settingsWindowOverrides`). Input in it counts against
auto-lock, and it closes when the vault locks. `SettingsWindow.swift`
makes it a preferences window: 680 pt wide, its title (the pane's name)
over the pane tabs, where it was last left.

## Per OS

Same layout and regions on every OS; each OS draws them with its own kit:

| Region | macOS (`macos_ui`) | Windows (`fluent_ui`) | Linux (`yaru`) |
|---|---|---|---|
| Window and sidebar | `MacosWindow` + `Sidebar` | `NavigationView` + `NavigationPane` (expanded) | `YaruMasterTile` list in a side pane |
| Toolbar | `ToolBar` | `CommandBar` in the page header | `AppBar` actions + `YaruSearchField` |
| Menus | `PlatformMenuBar` | `MenuBar` in the window | `MenuBar` in the window |
| Fields | `MacosTextField` | `TextBox`, `PasswordBox` | `TextField` (Yaru theme) |
| Combo box | DevVault widget | `EditableComboBox` | `YaruAutocomplete` |
| Pop-up | `MacosPopupButton` | `ComboBox` | `DropdownButton`, outlined like a field |
| Sheets | `MacosSheet` | `ContentDialog` | `AlertDialog` (Yaru) |
| Settings | Separate window (⌘,) | Page in the window | Page in the window |

Spike screenshots of each kit are in [ADR-0005](../adr/0005-desktop-ui-kits.md).

### Screenshots per OS

The main screens are also shot with the Windows (Fluent) and Linux (Yaru)
kits, as goldens next to the macOS ones in `screenshots/`, named
`<frame>-<kit>-<brightness>.png`:

| Frame | Windows (Fluent) | Linux (Yaru) |
|---|---|---|
| N00 Unlock | [light](../../screenshots/N00-unlock-fluent-light.png) | [light](../../screenshots/N00-unlock-yaru-light.png) |
| N01 Create vault | [light](../../screenshots/N01-create-fluent-light.png) | [light](../../screenshots/N01-create-yaru-light.png) |
| N02 Recovery kit | [light](../../screenshots/N02-recovery-kit-fluent-light.png) | [light](../../screenshots/N02-recovery-kit-yaru-light.png) |
| N03 Vault window | [light](../../screenshots/N03-vault-fluent-light.png), [dark](../../screenshots/N03-vault-fluent-dark.png) | [light](../../screenshots/N03-vault-yaru-light.png), [dark](../../screenshots/N03-vault-yaru-dark.png) |
| N03e Item editor | [light](../../screenshots/N03e-item-editor-fluent-light.png) | [light](../../screenshots/N03e-item-editor-yaru-light.png) |
| N04 Import | [light](../../screenshots/N04-import-fluent-light.png) | [light](../../screenshots/N04-import-yaru-light.png) |
| N05 Conflict | [light](../../screenshots/N05-conflict-fluent-light.png) | [light](../../screenshots/N05-conflict-yaru-light.png) |
| N06 Expiry | [light](../../screenshots/N06-expiry-fluent-light.png) | [light](../../screenshots/N06-expiry-yaru-light.png) |
| N07 Settings: Security | [light](../../screenshots/N07-settings-security-fluent-light.png) | [light](../../screenshots/N07-settings-security-yaru-light.png) |
| N07c Settings: General | [light](../../screenshots/N07c-settings-general-fluent-light.png) | [light](../../screenshots/N07c-settings-general-yaru-light.png) |
| N09 Agent asks for secrets | [light](../../screenshots/N09-agent-reveal-fluent-light.png) | [light](../../screenshots/N09-agent-reveal-yaru-light.png) |
| Controls | [light](../../screenshots/desktop-controls-fluent-light.png), [dark](../../screenshots/desktop-controls-fluent-dark.png) | [light](../../screenshots/desktop-controls-yaru-light.png), [dark](../../screenshots/desktop-controls-yaru-dark.png) |

They render on the Mac like every other golden: the test passes `shot()`
a `kit:` (`test/screenshots/harness.dart`), which renders the app as
Windows or Linux so it picks that kit and that OS's conventions (Ctrl
shortcuts, Show in Explorer / Files). Fonts are bundled, so the images are
the same on any Mac and CI's "Goldens (macOS)" job checks them with the
rest. Inter stands in for Segoe UI, as it does for SF Pro; Yaru brings its
own Ubuntu font. Arrows and other symbols are icons from the kit's set,
not text, since the Ubuntu font lacks some of them. Regenerate them with
the others, on a Mac:

```sh
TZ=UTC flutter test --tags golden --update-goldens
# only these:
TZ=UTC flutter test --tags golden test/screenshots --name 'fluent|yaru' --update-goldens
```

When CI's golden job fails, the diffs are in its `golden-failures`
artifact.
