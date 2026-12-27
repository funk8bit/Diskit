# User actions

What every pointer, menu and keyboard action does on the overview and on the
four surfaces people act on once a scan shows: Sunburst, Treemap, the Results
list and the Gathered list. Each row gives the expected behaviour once, then
says how each client (Windows, macOS, GTK, KDE) behaves today. Comments in the
source cite this document's codes: D14, M12, F3.7.

## How to read the tables

Columns are Target, Input, Mode, Stage, Expected, then one column per client.

**Stage** groups the rows by user flow, or is `ext` for a toolkit-native edge
input. It is a label and does not mean a test exists or is needed.

| Stage | Flow | Parts |
|---|---|---|
| F1 | Starting a scan | F1.1 the overview; F1.2 the folder chooser, scan options and MFT scan; F1.3 dropping a folder |
| F2 | While a scan runs | F2.1 input and rows on partial results, and in a Gather run; F2.2 Rescan and cancelling |
| F3 | The charts | F3.1 how gathered items look; F3.2 click and double-click; F3.3 right-click and the item menu; F3.4 Smaller Objects; F3.5 file-type groups; F3.6 Gather and modifier clicks; F3.7 keyboard; F3.8 hover |
| F4 | The Treemap's tree | F4.1 clicks; F4.2 menu, buttons and reveal; F4.3 pager rows, disclosure arrows and headers; F4.4 hover and keyboard |
| F5 | The Results list and file types | F5.1 clicks and hover; F5.2 Gather and modifier clicks; F5.3 row menu; F5.4 keyboard; F5.5 Smaller Objects pages; F5.6 file types; F5.7 selectors, panes and how rows look |
| F6 | Gathering | F6.1 the toggle and the list; F6.2 choosing and running an action, and its prompts; F6.3 Trash, Delete and the keys that cancel a prompt; F6.4 when Run is unavailable, cancelling and closing |
| F7 | Anywhere in the window | F7.1 history and parent; F7.2 chart and Gather Items keys; F7.3 Open and Reveal |

Words used in the tables:

- **same**: does what Expected says.
- **decided**: a decision covers this behaviour; see
  [Decided behaviour](#decided-behaviour).
- **assumed**: a detail filled in where no decision covers it.
- **not yet**: differs from decided behaviour.
- **Dn**: a decision. One still open is listed under
  [Divergences to decide](#divergences-to-decide), and its row's Expected says
  "Decide".
- **Mn**: an intended platform divergence, explained under
  [Platform mappings](#platform-mappings).
- **n/a**: the target or input does not exist on that client; the reason
  follows.
- **?**: not recorded.
- `unverified`: left to the toolkit or to timing; reading the source cannot
  settle it.

Words used for behaviour:

- **click**: a primary click (left button; a tap on Windows).
- **select**: make the item the selection, never clearing it
  (`du_frontend_select(node, false)` or its equivalent, including the Treemap
  workspace's shared click, `NavigationState.click`).
- **open**: the shared activation (`du_frontend_select(node, true)`,
  `NavigationState.activate`): a folder becomes the view; a file makes its
  parent the view with the file selected; a Smaller Objects group opens its
  member page; a file-type group opens its group page; nothing changes but the
  selection when the target is already the view.
- **Gather click**: Ctrl-click (Cmd-click on macOS), or a click while Gather
  Items mode is on. It toggles the item in or out of the Gathered list. On
  the Sunburst and the Treemap map, one that adds the item also gathers a
  gatherable, ungathered selection, and one that removes the item deselects it.
  In the tree, one that adds the row also gathers such a selection, and one
  that removes the row keeps it selected (D34).
  **Gatherable** means a file or folder, not the scan root, not inside a
  gathered folder, while no Gather run is in progress
  (`ActionEligibility.gather`); groups are never gatherable.
- **item menu**: the right-click menu for a file or folder: Open View, Open,
  Reveal, a separator, and the Gather entry, labelled by state from the
  catalog (`gathered.add` Gather Item, `gathered.remove` Remove Gathered Item,
  or a disabled `gathered.included` Included by Gathered Directory) (D4).
  macOS adds Quick Look after Open (M4). A Smaller Objects group's menu starts
  with Expand, or Collapse when its member page is open (D6).

Modes: **normal**; **Gather** (Gather Items mode on, or the Gather modifier
held); **grouping** (file-type grouping on); **scan** (a scan is running);
**run** (a Gather run is in progress); **any** (the mode does not change the
result).

## Decided behaviour

These are settled; the tables apply them and mark clients that do not yet
follow them.

| ID | Decision |
|---|---|
| D1 | A Gather click selects the item at once and toggles its gathered state after the double-click interval; a double-click cancels the toggle and opens instead. |
| D2 | A repeat click on the selected item keeps the selection, with two exceptions. On the Sunburst and the Treemap map, a plain repeat click deselects the item, the view folder and Smaller Objects groups included. In the Treemap tree and the Results list, a plain click on the selected row unselects it once the double-click time has passed without another press, so that opening a selected row never shows it unselected first. Escape on a focused chart, tree or Results list also deselects when it has no member page or callout to close and no scan is running, which it still does first. A click on empty space keeps the selection, and Ctrl-click (Cmd-click on macOS) still toggles one item in or out of the Gathered list. Assumed: Space on a selected row keeps it, and so does a Gather click on a row that cannot be gathered; the File Types lists keep their selected type. |
| D3 | A right-click on an item in the Sunburst, the Treemap, the tree or the Results list selects it, never clearing the selection, and opens its menu, which acts on it; the Menu key and Shift+F10 do the same where the surface opens a menu from the keyboard. |
| D4 | Every item menu (Sunburst, Treemap, tree, Results list) offers the same entries for a folder or file, the double-click action first: Open View, Open, Reveal, a separator, the Gather entry; macOS adds Quick Look after Open (M4); a Smaller Objects group's menu puts Expand, or Collapse when its page is open, first. An entry that cannot apply is shown disabled, never hidden. The Gather entry takes one shared catalog label by state, Gather, Remove, or a disabled Included inside a gathered folder, and choosing any entry closes the menu. |
| D5 | A Gather click on the folder in view, below the scan root, gathers it like any folder; a Gather click on a Smaller Objects or file-type group only selects it. |
| D6 | A right-click or the Menu key on a Smaller Objects group, as a chart piece or a Results row, selects the group, never clearing the selection, and opens a menu whose entry opens its member page, or closes it when that page is open, Expand or Collapse. A double-click on a group whose member page is open leaves it open. Escape in a chart or the Results list closes an open member page before any other Escape meaning. Paging and closing the member page keep the selection; a selected member that is no longer listed gives way to its group. |
| D7 | A right-click on a file-type group in a chart selects it and opens a menu whose first entry opens its group page, or closes it when that page is open. |
| D8 | The Sunburst groups by file type on every client. |
| D9 | History and parent keys run Back, Forward and Parent anywhere in the window, each only when its toolbar button is enabled, with each desktop's keys (M3): Alt+Left, Alt+Right and Alt+Up on Windows, GTK and KDE, as Explorer does, and on Windows the Browser Back and Forward keys and the mouse buttons as well; Backspace is not added. |
| D10 | Window-wide keys and drops: Ctrl+1 shows Sunburst, Ctrl+2 Treemap, Ctrl+R rescans and F6 focuses the chart, with Cmd for Ctrl on macOS (M1); Escape, with no member page open, cancels a running scan; dropping a folder on the window scans it. |
| D11 | On a focused Sunburst or Treemap chart, which every client lets take keyboard focus, the arrow keys move to the next item and select it, wrapping, and Home and End select the first and last item; Enter runs the double-click action on the current item; Space acts as a click, so in Gather it is a Gather click, except on macOS, where Space stays Quick Look (M4); Ctrl+Space is a Gather click on the current item on Windows, GTK and KDE, and Shift+Space does not gather. Assumed: macOS has no keyboard Gather key (Cmd+Space is Spotlight) and gathers from the item menu. Escape keeps the member page rule (D6), then cancels a running scan (D10). |
| D12 | In the Results File Types view a click selects the type and emphasises it in the chart; a double-click or Enter opens its group page where the chart has one. |
| D13 | A click anywhere on a tree pager row, or Enter on it, loads its page; a double-click loads it once. macOS loads on arrival (M14). |
| D14 | Chart and tree hover show a callout with name, kind, size and full path after a short delay, closing on scroll or leave; hovering a Results row highlights its item in whichever chart is shown and shows name and path; File Types rows show the type's description; styling stays native. |
| D15 | The Results list and the tree take the chart keyboard: arrows, Home, End, Page Up and Page Down move and select and never gather; Enter runs the double-click action; Space acts as a click; Ctrl+Space is a Gather click; the Menu key opens the row menu; macOS keeps Return for Open Selection and Space for Quick Look (M4). |
| D16 | The Treemap workspace layout is an intended platform difference (M12): each client arranges its panes natively as long as the tree, the map, member and group pages and the Gathered list are all reachable. |
| D17 | Gathered list rows take a selection: a click or the arrows make a row current, and Delete removes the current row when no Gather run is in progress; each row's Remove button stays. |
| D18 | Gather Delete and Replace prompts: Cancel is the explicit default button, so Enter or Return cancels and Escape cancels, and a destructive answer needs a click or a focus move. Apply to all reuses any answer but Cancel. A prompt closed without a button answers Cancel, unless the shared core already resolved it. |
| D19 | The Gather Items toggle is enabled once a scan shows results, and disabled on the overview and while a Gather run is in progress. |
| D20 | The tree has no action buttons, Open View included: Open View, Reveal and the other actions come from the item menu and the toolbar. |
| D21 | On the overview, a location's scan starts from its card's Scan button; a click elsewhere on the card starts none. Where the toolkit shows the cards as a list, a click makes the card current and the list keys may move among the cards, with Enter or Space scanning the current one. |
| D22 | Scan Folder… takes keyboard focus on the overview, at launch and on each return through Volumes. macOS sets none, since its buttons take focus only with Keyboard navigation on, and neither does a Windows administrator window. |
| D23 | Volumes is hidden on the overview and otherwise always shown, an empty result included; it is disabled while a scan or a Gather run is in progress. |
| D24 | Home is scanned from its own card; no client has a Home toolbar button or menu command. |
| D25 | Each return to the overview lists the volumes again, and a notice that some volumes could not be listed offers Try Again. |
| D26 | The overview offers no chart choice, by selector or key: there is no chart yet, and it can be switched once results show. |
| D27 | Scan Folder… stays available with results, also while a scan runs, whose place the chosen folder's scan takes; not in a Gather run. |
| D28 | The scan options show on the overview only. Rescan repeats the options its scan started with, since it reads only the open folder again: other options there would mix two kinds of totals in one result. |
| D29 | A single click selects; a double-click acts. A double-click on a ranked folder opens it, on a ranked file opens its parent, on a Smaller Objects row or piece opens its member page. |
| D30 | Ctrl-click gathers (Cmd-click on macOS); Shift-click does not. Gather Items mode makes a plain click a Gather click. |
| D31 | While a scan runs, the tree reports no failure for a result the scan has moved past ("The result changed before it could be read"): a page, the view folder's row or the selection's reveal that fails so shows no "Some folders could not be loaded" notice and no Try Again, and the tree loads when the scan's next result arrives. Assumed: other tree failures keep their notice and Try Again. `unverified` on Windows. |
| D32 | While a scan runs, including with the live view paused, the tree reads the scan's newest state rather than the shown result's: the view folder's row, its expanded folders' pages and the selection's reveal load while the scan goes on, and may run ahead of the charts; a folder's later pages may repeat or skip rows as sizes change, until the final result reloads the tree. Once the scan has ended past the shown result, D31 applies. Assumed: on macOS, the view folder while its row is read and an expanded folder while its first page is show a "Loading folder…" row, never an expanded, empty folder, as GTK, KDE and Windows show the page's loading row. `unverified` on Windows. |
| D33 | The tree shows a row's details only while the pointer is over it, not for focus or the keyboard selection. |
| D34 | A Gather click that adds an item also gathers the current selection when that is gatherable and not gathered, so both join at once, on the Sunburst, the Treemap map and the tree. On the two charts, one that removes an item deselects it when the toggle runs, so it keeps neither the gathered nor the selection look. Assumed: the selection joins only a click that adds, and never a selection the latest Gather click made, so a removed item is not gathered again. A keyboard Gather click (Ctrl+Space, or Space in Gather Items mode) only adds or removes the current item: it takes no selection with it and leaves the item selected, as Ctrl+Space toggles the focused item and leaves focus in Windows, GTK and Qt list views. |
| D35 | A double-click with Gather input still acts and leaves membership unchanged. |
| D36 | The mouse Back and Forward buttons run history Back and Forward, as browsers do, not Parent. |
| D37 | Gathered items keep their colour with an accent outline and are not dimmed by the selection. Everything drawn under a gathered folder in the Sunburst and the Treemap is shaded, since Gather actions apply to the whole subtree; the folder keeps its colour and accent outline, and its shaded descendants are not dimmed by the selection either. Shaded descendants also carry a pattern, so they read where every file shares one colour, as on a file-type page: every client shades them at 40% opacity and hatches them with thin diagonal lines, each edged in a contrasting colour, leaving the accent outline to gathered items. |
| D38 | While a scan runs, Results rows already shown keep their places as their values update, and new rows follow them; the final order applies when the scan completes. |
| D39 | The map's selection note shows its full text in a tooltip on hover wherever it can be cut short or covered, on every client. |
| D40 | On macOS in right to left, Control-Option-Left and Right move the Treemap workspace's side-by-side divider the arrow's way on screen, and the Resize menu's arrows match. Assumed: the pane resize keys row applies the same to every client's splitter arrows. |
| D41 | On the Sunburst, a double-click on the center goes up one level, not two. Assumed: clicks that keep coming go up once per pair. |

## Platform mappings

Intended platform divergences. Rows cite these as M1 to M14.

| ID | Divergence | Reason |
|---|---|---|
| M1 | macOS uses Cmd where Windows and Linux use Ctrl: Cmd-click gathers, Cmd-Shift-G toggles Gather Items mode, Cmd-1 and Cmd-2 switch charts, Cmd-R rescans. | macOS modifier convention. |
| M2 | On macOS, Control-click is a right-click. | macOS secondary-click convention. |
| M3 | History and parent keys follow each desktop: macOS Cmd-[, Cmd-], Cmd-Up; Windows, GTK and KDE Alt+Left, Alt+Right, Alt+Up; Windows also the Browser Back and Forward keys. | Desktop conventions (Finder; Explorer and Windows browser keys; GNOME and Plasma file managers). |
| M4 | Quick Look (Space, and a Quick Look menu entry) exists only on macOS. | macOS system feature. |
| M5 | macOS has no Menu key or Shift+F10 menu binding. | Mac keyboards have no Menu key. |
| M6 | Touch and pen: Windows treats a tap as a click and press-and-hold may open the menu (`unverified`, WinUI ContextRequested); GTK and KDE have no long-press menu (taps `unverified`); macOS has no touch screen. | Toolkit defaults. |
| M7 | On Linux, Alt-click and Meta-click may be taken by the window manager for moving windows. | Window-manager settings outside the app. |
| M8 | Platform names: Reveal in Explorer, Finder, or Files; Recycle Bin or Trash. | Each desktop's own names. |
| M9 | Only Windows has an elevated (administrator) mode; it changes no input result. | Windows-only elevation. |
| M10 | Native list and tree details follow the toolkit: focus movement, row hover colour, scrolling, native selection toggles, tree expander keys. Rows mark them `unverified`. | Toolkit defaults. |
| M11 | macOS sorts the Results list by clicking the Size column header; the others use a sort selector or toggle. The behaviour (largest or smallest first, selection kept) is the same. | macOS table convention. |
| M12 | The Treemap workspace layout follows each client: Windows hides Ranked Items and shows only an open member page and the Gathered list beside the map; macOS opens the Results list as a sheet from a toggle, shows a members pane above the map while a type is chosen, shows Results when a Smaller Objects member page opens, and gives the Gathered pane its own toggle; GTK shows Results only for a member or group page, with Tree and Types tabs where the tree and the types do not both fit side by side; KDE shows Results with grouping or a member page, with Results and Gathered sharing a tab in a window too short to stack them at their own needs. Every layout keeps the tree, the map, member and group pages and the Gathered list reachable. Every client's window is at least the size that fits all its elements in their smallest presentation without scrolling, taken from its layout's own needs, and grows to fit what it must display. KDE's window takes its minimum and default from its layout: each pane states what it needs, a list one row of its own, a chart its own label with one ring or tile (the Sunburst's centre shows its size whole; the name may elide), the path row its buttons whole in height, scrolling sideways, with their names elided inside them, a row that wraps its widest control, and a text that wraps its widest word, so it breaks between words, never inside one (Ranked Items' row details count theirs); Results and Gathered stack wherever the sidebar has room for both, the Treemap's tree and types sit side by side wherever both fit, and the Overview's heading, drop target, access help and scan options stay in view while only its volume cards scroll, in two columns where two cards fit at their narrowest; the page header keeps the actions marked to stay visible, icon only, elides its title and, when it changes between labelled and icon-only buttons, moves keyboard focus on a button to its action's shown one; Results' All Types and Gathered's Clear show their labels where they fit beside their headings. GTK's window takes its minimum from its content's measured needs and opens at its content's natural size, capped at the screen's work area: each list keeps one row of its own (Ranked Items, File Types, Gathered and the Treemap's Types), the chart its own label with one ring or tile (the Sunburst's centre shows the widest size text whole), the path row its current crumb, with the crumbs' names elided in the middle, and a text that wraps its widest word; the status row's texts elide; the Sunburst stays beside the lists at every width; the Treemap's tree and types sit side by side wherever both fit at their own minimum widths (at the window's minimum at 10 pt they do; at 24 pt they share the tabs); and the Overview's heading, drop target, access help and scan options stay in view while only its volume cards scroll. macOS's window takes its minimum from its content's own needs (SwiftUI's content minimum) and opens at its content's ideal size, which AppKit keeps on the screen: each list keeps one row of its own (Ranked Items, File Types, Gathered, the Treemap's Types and tree, a type's members), its columns keeping their headings and widest values whole; the Sunburst its centre with the widest size text the size format gives whole and the capacity ring around it, the map one tile with its size label; a text that wraps its widest word; the status row's texts elide; the split views keep each pane's own minimum; the Treemap's tree and types sit side by side wherever both fit at their own minimum widths, else share tabs; and the Overview's heading, drop target, access help and scan options stay in view while only its volume cards scroll, in two columns where two cards fit at their narrowest. Windows's window takes its minimum from its controls' measured needs and opens at the size Windows gives a new window, grown to that need: each list keeps one row of its own (Ranked Items, File Types, Gathered, the Treemap's tree and types), the chart its own label with one ring or tile (the Sunburst's centre shows the widest size text the size format gives whole) beside the right column's selectors, buttons and one row, the commands wrap until each has a row, the path row keeps its buttons and the crumb's ellipsis, each File Types row in the Treemap the first five characters of its type (a usual extension whole) beside its values, a type page its page number (the type, which the selector beside it names, goes first), any other trimmed text its ellipsis and a wrapping text its widest word, the map's labels and the File Types columns follow the Windows text size, also when it changes while the window is open, a tile too small for its label showing none; the Sunburst stays beside the lists at every width; the Treemap's tree and types sit side by side wherever both fit at their own minimum widths, else share tabs; and the Overview's heading, cards and first volume card stay in view while only its volume cards scroll, in two columns where two cards fit at their narrowest; no page scrolls the window's content. The Windows File Types pane puts its Clear button below its title when the two do not fit side by side, and Clear's label wraps when it is wider than the pane, breaking inside a word wider than the pane rather than cutting it. The Windows member page bar puts its page text on a row of its own below its close and page buttons, wrapped, when it does not fit between them, as in a narrow Treemap column. The wheel over a list or the tree scrolls it natively (M10), and the chart area keeps the wheel and Page Up and Page Down, so the chart rows still do nothing. | Each client arranges its panes natively (D16). |
| M13 | macOS offers Open and Reveal in its menu bar (Cmd-O, Cmd-Option-R) in place of toolbar buttons; this satisfies "actions come from the toolbar and the item menu". | macOS menu-bar convention. |
| M14 | On macOS, reaching a tree pager row with the arrows or VoiceOver loads its page, so the row never becomes current and Return stays Open Selection; arrival is macOS's form of Enter on a pager row. | macOS assistive paging and the Return convention (M4). |

## Overview

The overview is the window's starting page: Home and the mounted volumes, each
with a Scan button, Scan Folder… and the scan options. A scan replaces it with
the results, and Volumes returns to it. F1.1 covers launching to it, its
location entries and the way back; F1.2 the folder chooser, the scan options
and the Windows MFT scan. Dropping a folder (F1.3) is a
[window-wide input](#window-wide-inputs). Modes: **overview** (the overview
shows); **results shown** (a scan's progress or results show); **after a
scan** (results show and no scan runs).

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| window | launch | any | F1.1 | Show the overview: Home first, then the mounted volumes, each with a Scan button, beside Scan Folder… and the scan options, both off; no scan starts | same; a local NTFS volume adds MFT Scan, and a volume whose file system it does not support shows a disabled Unsupported button | same; the toolbar has Scan Folder… | same; System Filesystem follows Home, whose Scan button is disabled until Home's links resolve | same; while the volume list is pending, Home shows alone with a notice |
| location entry Scan button | click | overview | F1.1 | Scan that location with the current scan options; the results replace the overview | same; Home's button is disabled when Home cannot be found | same | same; Home scans the folder its links resolve to | same |
| location card | click, double-click | overview | F1.1 | Start no scan: only the card's buttons act (decided, D21) | same | same | same | same: a click makes the card current and focuses it, for Enter and Space |
| location entry | Enter, Space | focused | F1.1 | Scan the location whose Scan button has focus | same (native button keys) | same: Return scans, and Space presses the button (native, `unverified`); the buttons take Tab focus only with Keyboard navigation on in System Settings | same (native button keys); a card that has focus itself takes neither key (`unverified`) | same; also on the current card (D21) |
| location list | arrows, Home, End, Page Up, Page Down | focused | F1.1 | Per toolkit: the cards may take its list keys, and need not (decided, D21) | same: nothing (`unverified`: no arrow focus movement between the buttons) | same: nothing (`unverified`) | same: the flow box's own keys may move focus among the cards, where Enter scans nothing (`unverified`) | same: move the current card, stopping at the ends, without scanning |
| overview | Tab, Shift+Tab | overview | F1.1 | Move keyboard focus through the overview's controls in order | same (native) | same with Keyboard navigation on in System Settings; otherwise Tab skips the buttons (`unverified`) | same (native); in the scan options only the switches take focus, not their rows | same (native focus chain) |
| overview | shown | any | F1.1 | Scan Folder… takes keyboard focus at launch and on each return through Volumes (decided, D22), except on macOS and in a Windows administrator window, which set none | same: at launch and on each return; an administrator window sets none | same: none is set, at launch or on return | same: at launch and on each return | same, on the drop card, which opens the folder chooser |
| Volumes button | click | after a scan | F1.1 | Return to the overview, releasing the scan: nothing stays monitored and Rescan has no target; the volumes are listed again (decided, D25) | same; focuses Scan Folder… | same | same; focuses Scan Folder… | same |
| Volumes button | (availability) | any | F1.1 | Hidden on the overview; shown but disabled while a scan runs and in a Gather run; an empty result offers it (decided, D23) | same: disabled also while a scan cancels | same: disabled also while a scan cancels | same: disabled also while a scan cancels; an empty result's page has its own Volumes button | same |
| Home toolbar button, File menu Home | click, choose | overview | F1.1 | None: Home's own Scan button scans it (decided, D24) | same | same | same | same |
| volume list Try Again | click | volumes incomplete | F1.1 | List the volumes again, from the notice that says they could not all be listed (decided, D25) | same | same | n/a: no such notice | same |
| Open Full Disk Access Settings… | click | overview | F1.1 | macOS only: open the Full Disk Access settings, the macOS permission to read protected folders | n/a: no such permission; the access card is text | same | n/a: no such permission; the access card is text | n/a: no such permission; the access card is text |
| chart selector | click | overview | F1.1 | None: the overview offers no chart choice, by selector or key (decided, D26) | same: the selector shows only with results, and Ctrl+1 and Ctrl+2 do nothing on the overview | same: the selector shows only with results, and Cmd-1 and Cmd-2 are disabled on the overview | same: the selector shows only with results, and Ctrl+1 and Ctrl+2 do nothing on the overview | same: the selector shows only with a scan, and Ctrl+1 and Ctrl+2 do nothing on the overview |
| Scan Folder… | click | overview | F1.2 | Open the folder chooser | same: the folder card's Scan Folder…, with MFT Scan Folder… beside it | same: the toolbar's Scan Folder… | same: the drop card's Scan Folder…, also by its mnemonic, Alt+S | same: the drop card, a click anywhere on it, and the toolbar's Scan Folder… |
| Scan Folder… | click | results shown | F1.2 | Open the folder chooser, also while a scan runs; the chosen folder's scan replaces the current one; not in a Gather run (decided, D27) | same: the results bar's Scan Folder…; Cancel or Escape while the new scan waits for the running one to end cancels it too; disabled in a Gather run | same: the toolbar's Scan Folder…; a running scan is cancelled first, and the chosen folder's starts once it has ended; disabled in a Gather run | same: the navigation bar's Scan Folder…, and an empty result's Scan Another Folder… and a failed scan's Choose Another Folder…; in a Gather run the chosen folder is refused | same: the toolbar's Scan Folder…, and an empty result's Scan Another Folder… and a failed scan's Choose Another Folder…; disabled in a Gather run |
| folder chooser | choose a folder | any | F1.2 | Scan the chosen folder with the current scan options; its results replace what was shown | same: the system folder picker, file-system folders only | same: the system open panel, folders only, its button Scan | same: the desktop's folder chooser, opening at the current scan's folder; a folder without a local path is refused with a message | same: the desktop's folder chooser, opening at the current scan's folder once a result shows |
| folder chooser | cancel | any | F1.2 | Nothing changes | same; a picker that fails to open says why, on the overview in its notice | same | same; a chooser failure other than a dismissal shows its message | same |
| scan options | click, Space | overview | F1.2 | Turn Follow symbolic links or Cross volume boundaries on or off; the next scan, and its rescans, use them as set | same: toggle switches; an MFT scan turns both off | same: Follow symbolic links and Cross volume boundaries toggles | same: switches in the rows Follow symbolic links and Cross mounted-volume boundaries, each with its help; a click on a row's text does not toggle it | same: checkboxes Follow symbolic links and Cross mounted-volume boundaries, with their help in a tooltip on hover or focus |
| scan options | (availability) | results shown | F1.2 | None with results: Rescan repeats the options its scan started with, and Scan Folder… uses them as last set on the overview (decided, D28) | same; a rescan after an MFT scan has both off | same | same | same |
| MFT Scan, MFT Scan Folder… | click | overview | F1.2 | Windows only: scan from the volume's NTFS master file table, at once in an administrator window, otherwise in a new administrator window once Windows approves; the overview's notice reports a declined or failed request, or a folder not on NTFS | same | n/a: the NTFS master file table is read on Windows only | n/a: the NTFS master file table is read on Windows only | n/a: the NTFS master file table is read on Windows only |
| Running elevated indicator | shown | results shown | F1.2 | Windows only (M9): an administrator window says Running elevated, left of the metric in the results bar, and its tooltip, on hover and on keyboard focus, and its help text say what that risks; a standard window shows no indicator | same | n/a: no elevated mode (M9) | n/a: no elevated mode (M9) | n/a: no elevated mode (M9) |

## Window-wide inputs

These act whichever surface has focus.

| Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|
| mouse Back button | any | F7.1 | History Back, when Back is enabled (decided) | same; also cancels a pending Gather click | same; also cancels a pending Gather click | same; also cancels a pending Gather click | same; also cancels a pending Gather click |
| mouse Forward button | any | F7.1 | History Forward, when enabled (decided) | same | same; also cancels a pending Gather click | same; also cancels a pending Gather click | same; also cancels a pending Gather click |
| history keys | any | F7.1 | History Back and Forward, each only when its button is enabled, from any focused control (decided; keys per M3) | same: Alt+Left and Alt+Right, and the Browser Back and Forward keys; also cancels a pending Gather click | same: Cmd-[ and Cmd-] (M3) | same: Alt+Left and Alt+Right (M3) | same: Alt+Left and Alt+Right (M3) |
| parent key | any | F7.1 | Parent, only when Parent is enabled, from any focused control (decided; keys per M3) | same: Alt+Up; also cancels a pending Gather click | same: Cmd-Up (M3) | same: Alt+Up (M3) | same: Alt+Up (M3) |
| Ctrl+Shift+G | any | F7.2 | Toggle Gather Items mode (Cmd-Shift-G on macOS, M1), while the Gather Items toggle is enabled (decided; availability is tracked on the toggle row) | same | same | same | same |
| Ctrl+1, Ctrl+2 | any | F7.2 | Show Sunburst or Treemap once a scan shows, and nothing on the overview (D26); Cmd-1, Cmd-2 on macOS (M1) (decided) | same; focus in a pane the shown chart hides moves to the chart, as F6 | same: Cmd-1, Cmd-2 (M1), also in the View menu | same | same |
| Ctrl+R | any | F2.2 | Rescan; Cmd-R on macOS (M1) (decided). It reads the open folder again and puts what is there now in the results: the view stays there, the folders above get their new totals, and Parent, Back and Forward go on without another scan. The results stay shown while it runs; cancelled or failed, they are as before, and a failure is shown. At the top of the scan it scans anew (decided) | same: while Rescan is enabled; a failure shows in a notice under the status line; focus in the tree stays in the tree, on the selected row, else its root row; focus in another list that the rescan empties goes to the shown chart's button | same: Cmd-R (M1), from the File menu while Rescan is enabled; a failure shows in an alert | same: while Rescan is enabled; a failure shows in the status line | same: while Rescan is enabled; a failure shows in a message under the status line |
| F6 | any | F7.2 | Focus the chart (decided) | same | same: the Sunburst, or in the Treemap the map | same | same |
| Escape | scan | F2.2 | In a chart or the Results list, close an open member page first; otherwise, from any focused control, cancel the scan (decided) | same | same: the window takes Escape before the focused control, after a shown details popup closes, except that with the map focused an open member page closes before the popup; the File menu's Cancel shows the key | same; elsewhere a shown details card closes before the scan is cancelled | same |
| Open, Reveal, open-as-view keys | any | F7.3 | No window-wide key; Enter runs the double-click action on a focused chart, list or tree (decided); macOS keeps Return for Open Selection and Space for Quick Look (decided, M4) and its menu-bar keys Cmd-O and Cmd-Option-R (assumed: kept with the menu bar) | same: none | same: Cmd-O open, Cmd-Option-R reveal, Return Open Selection, Space Quick Look (M4) | same: none | same: none |
| Open and Reveal buttons | any | F7.3 | Open and Reveal come from the toolbar and the item menu (decided, with the tree buttons row) | same: toolbar Open and Reveal | same: menu bar entries (M13) | same: Open and Reveal buttons | same: Open and Reveal buttons, plus an Actions button that opens the item menu |
| drop a folder on the window | not in a run | F1.3 | Scan it (decided) | same (one folder with a file-system path; files, several items and virtual folders do nothing) | same (one local folder, from the overview or wherever Rescan is enabled; files, several items and a drop during a scan do nothing) | same (one folder with a local path, including a share GVFS has mounted; an `smb://` share without one shows how to mount it; others rejected) | same (one local folder, or an `smb://` share at its kio-fuse folder; without kio-fuse the share shows how to mount it; others rejected) |
| pane resize keys | any | ext | Per client layout (M12; assumed: pane keys belong to the layout); in either text direction, Left and Right move a side-by-side divider the arrow's way on screen (decided on macOS; assumed for the other clients) | M12: arrows on a focused splitter; right to left, where the tree sits on the right, Left grows it | M12: Control-Option-arrows, and the Resize menu, whose tree items show the arrows they take; right to left, where the tree sits on the right, Left grows it | M12: none recorded | M12: arrows on a focused splitter; right to left, where the tree sits on the right, Left grows it |
| window close | run | F6.4 | Cancel the run, then close | same | same: closing the last window cancels the run, then it closes; the windows share one model, so closing one of several leaves the run going in the others, which show it and its Cancel | same | same |

## Sunburst

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| folder or file | click | normal | F3.2 | Select; a repeat click deselects it (decided); the Results row follows | same | same | same | same |
| folder | double-click | normal | F3.2 | Open: the folder becomes the view | same | same | same | same |
| file | double-click | normal | F3.2 | Open: its parent becomes the view, file selected | same | same | same | same |
| folder or file | double-click, second press on another item | normal | F3.2 | Act as a click on the second item | `unverified`: the double-click handler opens the item under the second press, so a pair WinUI counts as a double-click opens the second item, and a second press it does not count is a click on the second item; which pairs it counts is WinUI's | same | same | same |
| Smaller Objects | click | normal | F3.4 | Select the group (decided) | same; the Results list selects its Smaller Objects row when the group is in the folder in view; with that row selected, a click on the group it outlines is a repeat click and deselects it | same | same | same |
| Smaller Objects | double-click | normal | F3.4 | Open its member page; when that page is open, leave it open (decided) | same | same | same | same |
| Smaller Objects | right-click | any | F3.4 | Select the group, never clearing the selection, and show a menu whose entry opens its member page, or closes it when that page is open (Expand or Collapse), first, then the item menu's entries, disabled (decided) | same; the entry is disabled while Results shows file types | same; the entry is disabled while Results shows file types | same; the entry appears in Ranked mode only | same |
| file-type group | click | grouping | F3.5 | Select the group; every client groups the Sunburst by file type (decided) | same | same | same | same |
| file-type group | double-click | grouping | F3.5 | Open its group page, shown where the client's layout puts it (M12) | same: the chart and Results show the members (M12) | same: the chart and Results show the members (M12) | same: in Results (M12) | same: in Results (M12) |
| file-type group | right-click | grouping | F3.5 | Select the group and show a menu whose first entry opens its group page, or closes it when that page is open (decided) | same; on an open group page the centre is that group, and its menu's first entry, All types, closes the page | same; disabled for the Other types remainder | same; disabled for the Other types remainder | same; disabled for the Other types remainder |
| other grouped node (not a group or member) | click, right-click | grouping | F3.5 | As the center: a click goes to the parent folder above the scan root and does nothing at it; a right-click does nothing (decided) | same: the type overview's All types centre; on an open group page the centre is the open group (file-type group row) | n/a: no grouped piece is neither a group nor a member | n/a: no grouped piece is neither a group nor a member | n/a: no grouped piece is neither a group nor a member |
| folder or file | Ctrl-click (Cmd-click on macOS) | normal | F3.6 | Gather click (decided): one that adds the item gathers a gatherable, ungathered selection with it; one that removes it deselects it | same | same | same | same |
| folder or file | Shift-click | normal | F3.6 | Same as a click; Shift does not gather (decided) | same | same | same | same |
| folder or file | click | Gather | F3.6 | Gather click (decided): select now, toggle after the double-click interval, with the selection as Ctrl-click; a double-click cancels the toggle and opens | same | same | same | same |
| folder or file | double-click | Gather | F3.6 | Open; membership unchanged (decided) | same | same | same | same |
| Smaller Objects or file-type group | click | Gather | F3.5 | Not gatherable: select the group only (decided) | same | same | same | same |
| any item | click | run | F3.6 | Not gatherable: act as a click | same | same | same | same |
| any item | Alt-click (Option-click on macOS) | any | F3.6 | Same as a click | same (Ctrl+Alt counts as Ctrl) | same | same (M7) | same; Meta-click too (M7) |
| any item | Control-click | any | F3.6 | macOS: right-click (M2); elsewhere the Ctrl-click row | n/a | same | n/a | n/a |
| folder or file | right-click | any | F3.3 | Select the item and show its item menu at the pointer (decided) | same | same | same | same |
| folder or file | menu entries | any | F3.3 | Open View, Open, Reveal, a separator, the Gather entry; Quick Look after Open on macOS (M4); entries that cannot apply disabled, never hidden; any entry closes the menu (decided) | same | same | same | same |
| folder or file | menu: Reveal | inspectable | F3.3 | Revalidate, then show it in the file manager (M8) | same | same; selects first | same | same |
| folder or file | menu: Open | inspectable | F3.3 | Open with the default application | same | same | same | same |
| folder or file | menu: Open View | any | F3.3 | Open, as double-click; disabled when it would not change the view (decided) | same | same | same | same |
| folder or file | menu: Gather entry | gatherable | F3.3 | Toggle membership at once and select the item; labelled by state, Included disabled; the menu closes (decided) | same | same; cancels a Gather click still pending on the item, so the item ends in the state the entry named when the menu opened (decided) | same | same |
| folder or file | menu: Quick Look | any | F3.3 | macOS only, after Open (M4) | n/a | same; selects and shows Quick Look | n/a | n/a |
| center | click | above the scan root | F3.2 | Go to the parent folder | same; focuses the chart | same | same; Gather mode ignored | same |
| center | click | at the scan root | F3.2 | Nothing | same | same | same | same |
| center | double-click | any | F3.2 | Go up one level: the second click of each pair does nothing (decided) | same | same | same | same |
| center | modifier click | any | F3.2 | Same as a click | same | same | same | same |
| center | right-click | any | F3.3 | Nothing | same | same | same | same |
| center | Enter or Space, focused | any | F3.7 | Go to the parent folder | same; a tab stop only when a parent exists | same, with Keyboard navigation on; a tab stop only when a parent exists | n/a: the center takes no keyboard focus; the chart's keys move among its pieces, and Alt+Up goes to the parent (M3) | same |
| center | hover | any | F3.8 | The hover callout of any item for the folder in view: name, kind, size and full path (decided) | same | same | same: a native tooltip, after GTK's hover delay, with the folder's name, kind, size and full path | same: tooltip with the folder's name, kind, size and full path, then its metric |
| empty space | any click | any | F3.2 | Nothing; the selection is kept | same | same | same | same |
| any item | hover | any | F3.8 | Highlight it and, after a short delay, show a callout with its name, kind, size and full path, closing on scroll or leave; styling stays native (decided) | same; the Results row highlights too, in the accent colour with the text readable on it, the Smaller Objects group as the list's Smaller Objects row; the chart's item status, which a screen reader reads, names the hovered item whatever is selected, also when the chart does not draw the selection | same: darkens the item, a folder with its subtree (native styling); callout after 350 ms | same: highlights the item; a native tooltip, after GTK's hover delay, with name, kind, size and full path, closing on leave, a press or a wheel turn; a hovered Results row highlights the item too | same: lighter segment; a native tooltip, after the desktop tooltip delay, with name, kind, size and full path, closing on leave or a wheel turn; the Results row highlights too |
| any | middle click | any | ext | Nothing | same | same | same | same |
| any | scroll wheel | any | ext | Nothing | same | same | same | same |
| any | drag | any | ext | Nothing beyond the press | same | same | same; acts at the press point | same (`unverified`: acts at the release point) |
| any item | touch or pen | any | ext | Per toolkit (M6) | tap as click; hold may open the menu | n/a | tap as click (`unverified`) | tap as click (`unverified`) |
| any item | accessibility press | any | ext | Open, as double-click | `unverified`: the chart is one canvas, with no element or Invoke pattern per item; its name and item status give the current item, which Enter opens; what a screen reader's press does on it is the toolkit's | same (VoiceOver) | ? | same: the chart is one accessible element, whose press opens the current item |
| chart | arrows | focused | F3.7 | Move to the next item and select it, wrapping; the chart takes keyboard focus (decided) | same; a click focuses it | same; a click focuses it | same | same |
| chart | Home, End | focused | F3.7 | Select the first or last item (decided) | same | same | same | same |
| chart | Page Up, Page Down, Delete | focused | F3.7 | Nothing | same | same | same | same |
| current item | Enter | focused | F3.7 | Open, as double-click (decided) | same | same, through the menu's Open Selection | same | same; the first item when none is selected |
| current item | Space | focused | F3.7 | Act as a click: select; in Gather, a keyboard Gather click, as Ctrl+Space; macOS: Quick Look (M4) (decided) | same | same (M4) | same | same |
| current item | Ctrl+Space | focused | F3.7 | Keyboard Gather click (decided): add or remove the current item alone, taking no selection with it and leaving the item selected; macOS has no keyboard Gather key (Cmd+Space is Spotlight) and gathers from the item menu | same | same: no keyboard Gather key | same | same |
| current item | Shift+Space | focused | F3.7 | As Space; Shift does not gather (decided) | same | same: Quick Look, as Space (M4); Shift does not gather | same | same |
| current item | Menu key, Shift+F10 | focused | F3.7 | Item menu for the current item | same | n/a (M5) | same | same |
| chart | Escape | focused | F3.7 | Close an open member page first, else hide a shown callout; otherwise cancel a running scan; with none of these, deselect (decided) | same | not yet: a shown hover callout stays, so Escape deselects while it shows; otherwise same: closes an open member page, else cancels a running scan, else deselects | same: the callout is the Sunburst's native tooltip or the Treemap's details card, which stays closed until the pointer moves | same: closes an open member page, else hides a shown hover callout and its highlight until the pointer moves, else cancels a running scan, else deselects |
| chart | gains focus | any | F3.7 | Draw a focus ring | same: the current item takes an accent outline while the chart has focus; keyboard focus also draws the system focus visual round the canvas; the chart's help text gives the current item's kind, size, depth and place, and for an item the chart holds but does not draw, such as an empty file selected in Results, says it is not shown in the chart | same: the system focus ring around the chart (`unverified`) | same | same: a border in the theme's focus colour |
| any item | any input | scan | F2.1 | As above, on the partial results (`unverified`: shared activation on partial data) | same | same | same | same |
| gathered items | (look) | any | F3.1 | Bright with an accent outline; everything drawn under a gathered folder shaded and patterned (decided) | same: descendants take a 40% accent shade and a hatch of thin diagonal accent lines; a gathered view folder's outline runs inside the centre's edge; items a run changed are filled black | same: descendants take a 40% accent shade and a hatch of thin diagonal accent lines, each edged in the on-accent colour, a Smaller Objects group in a gathered folder included; items a run changed are filled black | same: descendants take a 40% shade of the theme's highlight colour and a hatch of thin diagonal accent lines, each edged in white, a Smaller Objects group in a gathered folder included; items a run changed are filled black | same: descendants take a 40% shade of the theme highlight colour and a hatch of thin diagonal highlight lines, each edged in the theme's highlighted-text colour, a Smaller Objects group in a gathered folder included; items a run changed are filled black |
| grouping controls | Hierarchy or File type, type picker, page arrows | any | F3.5 | Switch grouping, open a type, page through it (decided) | same: the grouping bar above the chart, as in Treemap, and the Results mode selector; a type picker opened before its types arrive opens again at its new size when they do | same | same, through the Results mode selector | same |

## Treemap

Treemap is a workspace: the map, the folder tree and the File Types pane, with
a grouping bar. Where the Results and Gathered lists appear beside it differs
by client (M12).

### Map

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| folder or file block | click | normal | F3.2 | Select; a repeat click deselects it (decided); the tree reveals and selects the row | same | same; also takes focus and shows details at once | same; shows a details card | same |
| view folder (its label or edge) | click | normal | F3.2 | Select the view folder; a repeat click deselects it (decided) | same | same | same | same |
| Smaller Objects block | click | normal | F3.4 | Select the group; a repeat click deselects it (decided) | same | same | same | same |
| file-type group block | click | grouping | F3.5 | Select the group; a repeat click deselects it (decided) | same | same | same | same |
| file-type member block | click, double-click, right-click | grouping | F3.5 | As a file block | same: a member is a file with its own identity, so it takes the file block's click, double-click and item menu | same | same | same |
| other grouped node | click, right-click | grouping | F3.5 | Nothing | same: a click, a Gather click, a repeat click or a right-click on the type overview's view block does nothing; on an open group page that block is the open group (file-type group block row) | n/a: no grouped piece is neither a group nor a member | n/a: no grouped piece is neither a group nor a member | same: a click, a Gather click, a repeat click or a right-click on the type overview's view block, All types, does nothing, nor does Space with it the current item; on an open group page that block is the open group (file-type group block row) |
| outside the map | any click | any | F3.2 | Nothing | same | same | same | same |
| folder block | double-click | normal | F3.2 | Open (the first click has already selected) | same | same | same | same |
| file block | double-click | normal | F3.2 | Open its parent, file selected | same | same | same | same |
| view folder | double-click | any | F3.2 | Nothing but the selection | same | same | same | same |
| Smaller Objects block | double-click | normal | F3.4 | Open its member page; when that page is open, leave it open (decided) | same | same; Results shows the page (M12) | same | same |
| file-type group block | double-click | grouping | F3.5 | Open its group page, shown where the client's layout puts it (M12) | same: in the map, through the grouping bar (M12) | same: in the map and Results (M12) | same: in Results (M12) | same: in Results (M12); on an open group page the view block is that group, whose page stays open |
| folder, file or view folder | Ctrl-click (Cmd-click on macOS) | normal | F3.6 | Gather click (decided), with the selection as on the Sunburst | same; selects, never clears | same | same | same |
| folder, file or view folder | Shift-click | normal | F3.6 | Same as a click (decided) | same | same | same | same |
| folder or file block | click | Gather | F3.6 | Gather click (decided): select now, toggle after the double-click interval, with the selection as on the Sunburst; a double-click cancels the toggle and opens | same | same | same | same |
| view folder | click | Gather | F3.6 | Below the scan root, a Gather click, as on a folder block (decided) | same; at the scan root it only selects | same: gathers it when below the scan root; timing as folder blocks | same: gathers it when below the scan root; timing as folder blocks | same |
| group block | click | Gather | F3.5 | Not gatherable: select the group only (decided) | same | same | same | same |
| any block | double-click | Gather | F3.6 | Open; membership unchanged (decided) | same | same | same | same |
| any block | Alt-, Option- or Meta-click | any | F3.6 | Same as a click | same | same | same (M7) | same (M7) |
| any block | Control-click | any | F3.6 | macOS: right-click (M2) | n/a | same | n/a | n/a |
| folder, file or view folder | right-click | any | F3.3 | Select the item and show its item menu at the pointer (decided) | same | same: the shared click no longer clears the selected item | same | same |
| folder, file or view folder | menu entries | any | F3.3 | As Sunburst (decided) | same | same | same | same |
| folder, file or view folder | menu: Reveal, Open | inspectable | F3.3 | As Sunburst | same; failures show in the tree status line | same | same | same |
| folder, file or view folder | menu: Open View | any | F3.3 | Open; disabled when it would not change the view, as for the view folder (decided) | same | same | same | same |
| folder, file or view folder | menu: Gather entry | gatherable | F3.3 | As Sunburst (decided) | same | same; as Sunburst | same | same; disabled for the scan root |
| folder, file or view folder | menu: Quick Look | any | F3.3 | macOS only, after Open (M4) | n/a | same | n/a | n/a |
| Smaller Objects block | right-click | any | F3.4 | Select the group, never clearing the selection, and show a menu whose entry opens its member page, or closes it when that page is open (Expand or Collapse), first, then the item menu's entries, disabled (decided) | same | same; the entry is disabled while Results shows file types | same; the entry appears in Ranked mode only | same |
| file-type group block | right-click | grouping | F3.5 | As the Sunburst file-type group (decided) | same; on an open group page the view block is that group | same | same | same; on an open group page the view block is that group, whose menu's first entry, All types, closes the page |
| any block | middle click | any | ext | Nothing | same | same | same | same |
| any block | hover | any | F3.8 | As the Sunburst hover: highlight, then after a short delay a callout with name, kind, size and full path, closing on scroll or leave (decided) | same: outline; the tree row highlights too, as the Results row does | same: darkens (native styling); popup after 350 ms, closing 250 ms after leaving or on scroll | same: dashed outline; the details card with name, kind and size, then the full path, once the pointer rests 500 ms (GTK's tooltip delay) and the details arrive; closes on leave or a wheel turn | same: lighter; a native-styled callout with name, kind and size, then the full path, once the details arrive (80 ms) and after the desktop tooltip delay; hides 180 ms after leaving or on a wheel turn |
| map | scroll wheel | any | ext | Nothing; a shown callout closes, as the hover row says (decided) | same | same: closes the popup | same | same |
| map | drag | any | ext | Nothing beyond the press | same | same | same | same |
| map | touch or pen | any | ext | Per toolkit (M6) | as Sunburst | n/a | as Sunburst | as Sunburst |
| label or block | accessibility press | any | ext | ? | `unverified`: as the Sunburst accessibility press | select; a Smaller Objects block opens its member page | ? | ? |
| map | arrows | focused | F3.7 | Move to the next item and select it, wrapping (decided) | same; never toggles; a click focuses the map | same; never toggles | same | same: in the item order, as on Windows, the view folder first, then each folder or group before its own files and the next one; on the type overview All types is no keyboard stop, as on Windows, so the arrows never select it, wrapping included; on an open group page the open group is the first item |
| map | Home, End | focused | F3.7 | Select the first or last item (decided) | same | same | same | same, in the item order; on the type overview the first item is the first type group, the one after All types, which is no keyboard stop; on an open group page it is the open group |
| current item | Enter | focused | F3.7 | Open, as double-click (decided) | same; on an open group page the view folder is that group, and Enter on it selects it and leaves the page open | same, through the menu's Open Selection; with nothing selected, the item its focus ring marks | same | same; the view folder when none is selected, but on the type overview, where All types is no keyboard stop, the first keyboard stop, the first type group, as on Windows; on an open group page the view folder is that group, and Enter on it selects it and leaves the page open |
| current item | Space | focused | F3.7 | As Sunburst (decided) | same | same (M4) | same | same |
| current item | Ctrl+Space | focused | F3.7 | As Sunburst (decided) | same | same: no keyboard Gather key | same | same |
| current item | Shift+Space | focused | F3.7 | As Sunburst (decided) | same | same: Quick Look, as Space (M4); Shift does not gather | same | same |
| current item | Menu key, Shift+F10 | focused | F3.7 | Item menu for the current item | same | n/a (M5) | same | same |
| map | Escape | focused | F3.7 | As the Sunburst chart Escape (decided) | same | same: closes an open member page, else the popup, else cancels a running scan, else deselects | same: closes the page, else the card, which stays closed until the pointer moves, else cancels a scan, else deselects | same: closes the page, else hides the shown callout until the pointer moves or a key shows it, else cancels a scan, else deselects |
| map | Tab | focused | F3.7 | Move focus on | same (native tab order); the keyboard callout closes as the map loses focus, unless the pointer is over a block | same; closes the popup | same | same |
| map | Alt+Page Up, Alt+Page Down | focused | F3.7 | Scroll the details | nothing: no key scrolls the details (see Divergences to decide) | nothing: the map ignores Option-modified keys, so the details do not scroll | same | nothing: no key scrolls the details (see Divergences to decide) |
| map | Delete, Page Up, Page Down | focused | F3.7 | Nothing | same | same | same | same |
| map | gains focus | any | F3.7 | Show details for the current item | same; the current item takes an accent outline, which for the view folder runs round the whole map, whether a click or a key gave the focus; keyboard focus also draws the system focus visual round the map, which covers the view folder's outline | same (dashed focus ring) | same (focus ring and card) | same (callout under the block) |
| map selection note | hover | any | F3.8 | Tooltip with the note wherever the note can be cut short or covered (decided) | same: the note is the tree's status line, which an ellipsis cuts short; its tooltip gives the whole line, and an empty line has none | same: the note sits over the map's corner, where a short map can cut it short and the details popup can cover it; the input overlay above it still takes every press on a map item | same: the map's pane can shrink below the wrapped label's width, which clips it, and the details card can cover it | same |
| gathered items | (look) | any | F3.1 | As the Sunburst: bright with an accent outline; everything drawn under a gathered folder shaded, patterned and undimmed (decided) | same: the outermost shaded blocks, or the whole view inside a gathered folder, take a 40% accent shade and a hatch of thin diagonal accent lines, clear of block labels, and stay undimmed; a gathered view folder's outline runs round the map's edge | same: the outermost shaded blocks, or the whole view inside a gathered folder, take a 40% accent shade and a hatch of thin diagonal accent lines, each edged in the on-accent colour, clear of block labels, and stay undimmed; a Smaller Objects block in a gathered folder is shaded too | same: the outermost shaded blocks, or the whole view inside a gathered folder, take the Sunburst's shade and hatch, under the block labels, and stay undimmed; a Smaller Objects block in a gathered folder is shaded too | same: the outermost shaded blocks, or the whole view inside a gathered folder, take the Sunburst's shade and hatch, under the block labels, and stay undimmed; a Smaller Objects block in a gathered folder is shaded too |
| map, tree | any | run | F2.1 | Gather entries disabled; Gather clicks act as clicks | same | same | same | same |

### Tree

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| folder or file row | click | normal | F4.1 | Select; a repeat click unselects it after the double-click time (decided) | same | same | same | same |
| folder or file row | Ctrl-click (Cmd-click on macOS) | normal | F4.1 | Gather click (decided): one that adds the row gathers the selection with it; one that removes it keeps the row selected | same, anywhere on the row but its disclosure arrow | same; keeps the row selected | same | same |
| folder or file row | Shift-click | normal | F4.1 | Same as a click (decided) | same (`unverified`: native Shift) | same | same | same |
| folder or file row | click | Gather | F4.1 | Gather click (decided): select now, toggle after the double-click interval; a double-click cancels the toggle and opens | same | same | same | same |
| folder or file row | Alt-, Option- or Meta-click | any | F4.1 | Same as a click | same | same | same | same (M7) |
| folder or file row | Control-click | any | F4.1 | macOS: right-click (M2) | n/a | same | n/a | n/a |
| folder row | double-click | normal | F4.1 | Open, when it would change the view | same; focus stays in the tree, on the selected row, else the new view's root row | same | same | same |
| file row | double-click | normal | F4.1 | Open its parent, file selected (decided) | same | same | same | same |
| view folder row | double-click | any | F4.1 | Nothing | same | same | same | same |
| folder or file row | double-click | Gather | F4.1 | Open; membership unchanged (decided) | same | same | same | same |
| folder or file row | right-click | any | F4.2 | Select the row and show the tree menu at the pointer (decided) | same; the row takes focus, which it keeps after a choice | same | same; the row takes focus, which it keeps after the menu closes | same |
| folder or file row | menu entries | any | F4.2 | As the map menu (decided) | same; after Open View, focus stays in the tree, on the selected row, else the new view's root row | same; choosing an entry selects the row; the Gather entry cancels a Gather click still pending on the row, as on the Sunburst | same | same |
| pager row | click | any | F4.3 | Load that page, from a click anywhere on the row (decided) | same | same | same; each button loads its own page | same; each button loads its own page |
| pager row | double-click | any | F4.3 | Load the page once (decided) | same: within the double-click time after a pager row asks for its page, no press selects, gathers, opens or loads, also when the page has put another row under the pointer | same: the later clicks neither select nor open | same: the second press neither loads, selects nor opens | same: the second press neither loads nor opens, also on one of the pager's buttons or on a row the page has put under the pointer |
| pager row | Enter | focused | F4.3 | Load the page (decided) | same; focus stays on the pager row | M14: reaching the row loads its page | same | same |
| pager or placeholder row | right-click | any | F4.3 | Nothing | same | same | same | same |
| disclosure arrow | click | any | F4.3 | Expand or collapse; selection unchanged | same | same; Option-click `unverified` | same | same |
| disclosure arrow | double-click | any | F4.3 | ? | `unverified`: toggles twice | ? | ? | ? |
| column header | click | any | F4.3 | Sort by that column; again reverses; Name starts ascending | same | same | same, through sort buttons; the headers do nothing | same |
| empty area | click | any | F4.3 | Nothing | same: a press on no row reaches no handler (`unverified`: WinUI's own tree) | same; the selected row keeps its highlight | same | same |
| row | hover | any | F4.4 | As the chart hover: after a short delay, a callout with name, kind, size and full path, closing on scroll or leave (decided) | same, anywhere on the row, its disclosure arrow included | same: popup after 350 ms; a click closes it, and the row the pointer stays on shows it again after the delay | same: the details card with name, kind and size, then the full path, once the pointer rests 500 ms and the details arrive; closes on leaving the tree or scrolling | same: callout with name, kind and size, then the full path, after the desktop tooltip delay; a shown callout hides 180 ms after leaving, and one not yet shown never shows once the pointer leaves |
| row | middle click | any | ext | Nothing | same | same | same | same |
| tree | scroll wheel | any | ext | Scroll natively (M10); dismiss details | same | same; closes the popup | same; clears the card | same (`unverified`) |
| tree | drag | any | ext | Nothing | same | same | same; a header edge resizes the column | same (`unverified`) |
| row | touch or pen | any | ext | Per toolkit (M6) | tap as click; hold may open the menu | n/a | ? | tap as click (`unverified`); no touch menu |
| tree | Up, Down, Home, End, Page Up, Page Down | focused | F4.4 | Move and select the row; never gather (decided) | same: native single selection (M10; `unverified` for Home, End, Page Up and Page Down) | same; Home, End, Page Up and Page Down select explicitly, since AppKit only scrolls for them | same: native list keys (M10); no keyboard Gather | same |
| tree | Left, Right | focused | F4.4 | Collapse or expand (M10) | same | same | same: Right expands and Left collapses the focused folder row, mirrored in right-to-left text | same; also moves to the parent or first child |
| row | Enter | focused | F4.4 | Open the row, as double-click | same; opening a folder keeps focus in the tree, on the selected row, else the new view's root row | same (Open Selection) | same | same |
| row | Space | focused | F4.4 | Act as a click: select; in Gather, a Gather click; macOS: Quick Look (M4) (decided) | same; on a pager row, loads the page, focus staying on the pager row | same: Quick Look (M4), as on the charts; Shift+Space too | same; Shift+Space does not gather; on a pager row, loads the page; a focused pager button keeps Space | same; Shift+Space does not gather; on a pager row, loads the page |
| row | Ctrl+Space | focused | F4.4 | Gather click (decided); macOS has no keyboard Gather key, as on the charts | same | same: no keyboard Gather key | same | same |
| row | Menu key, Shift+F10 | focused | F4.4 | Tree menu for the row | same | n/a (M5) | same | same |
| tree | Escape | focused | F4.4 | Close a shown callout or details card first; otherwise cancel a running scan; otherwise unselect (decided) | same | same: closes the popup, else cancels a running scan, else unselects | same: close the card, which stays closed until the pointer moves, else cancel a scan, else unselect | same: hides a shown callout until the pointer shows it again, else cancels a scan, else unselects |
| tree | Delete | focused | F4.4 | Nothing | same | same | same | same |
| tree | gains or loses focus | any | F4.4 | Nothing: focus and the keyboard selection show no details; a row's show only while the pointer is over it, and losing focus leaves a hovered row's (decided) | same; a pager row the keyboard reached keeps the tree's selection only while the tree has focus; when focus leaves, the selected row is highlighted again | same | same | same |
| Open View button | click | enabled | F4.2 | None: the tree has no Open View button; Open View comes from the row menu, a double-click and Enter (decided) | n/a: no such button | n/a: no such button | n/a: no such button | n/a: no such button |
| tree buttons | Reveal, Actions | any | F4.2 | None: the tree has no action buttons; Open View, Reveal and other actions come from the item menu and the toolbar (decided) | same | same | same | same |
| reveal-failure Retry | click | after a failed reveal | F4.2 | Retry revealing the selection in the tree | same: a failed reveal shows its message with Retry below the tree until Retry, a selection change or a context change; a selected Smaller Objects or file-type group, or a selection outside the view's root, has no tree row, and its reveal is not a failure; nor is a reveal at a result the scan has moved past by ending, which waits for the scan's next result (decided); while the scan runs, the reveal reads its newest state (decided) | same | same | same |

### File Types pane and grouping controls

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| type row | click | any | F5.6 | Emphasise that type on the map; a repeat keeps it | same | same | same | same |
| emphasised row | Ctrl-click (Cmd-click on macOS) | any | F5.6 | Keep the emphasis | same | clears it: the native table's selection toggle (M10) | same: GTK's Ctrl-click unselects the native row and the emphasis stays (M10) | same |
| type row | double-click, Enter | any | F5.6 | Emphasise that type | same | same | same | same |
| type row | right-click, middle click | any | F5.6 | Nothing | same | same | same | same |
| type row | hover | any | F5.6 | Tooltip with the type's description (decided) | same; dismisses the map callout | same | same: tooltip with the type, its description (the system's, or a generic one) and share; clears the details card | same: type, description and share |
| type list | arrows | focused | F5.6 | Move and select the type, emphasising it on the map, as in the Results list (decided) | same: emphasise each type | same: native table selection (M10) | same: Up and Down move, select and emphasise the type (native list keys, M10) | same: Up and Down move and emphasise the type |
| type list | Escape | focused | F5.6 | Clear the emphasis | same | nothing: the pane has no Escape handling; the window's Escape closes a member page or cancels a scan | same | same |
| Clear emphasis button | click | emphasis set | F5.6 | Clear the emphasis | same | same | same; focuses the list | same |
| Retry button | click | type summary failed | F5.6 | Retry the summary | same | same | same: re-enables the workspace, the shared route that retries a failed summary, as Windows does | ? |
| Tree and Types tabs | click | narrow window | F5.7 | Per client layout (M12) | n/a (M12) | n/a (M12) | M12: show tree or types | n/a (M12) |
| Hierarchy or File type | click | any | F5.7 | Switch grouping | same | same | same; clears the details card | same |
| type picker | choose | grouping | F5.7 | Show that type's page, or all types | same | same | same, through Results | same, through Results |
| page arrows | click | a type is shown | F5.7 | Previous or next page | same | same | same | same |
| splitters | drag | any | F5.7 | Resize the panes and save | same | same | same | same |
| members pane (macOS) | any | grouping | F5.7 | Per client layout (M12) | n/a (M12) | M12: rows select; Gather click; double-click opens the parent; right-click selects then shows the item menu | n/a (M12) | n/a (M12) |

## Results list

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| folder or file row | click | normal | F5.1 | Select; the charts follow | same | same | same | same |
| selected row | click | normal | F5.1 | Unselect it after the double-click time (decided) | same | same | same | same |
| folder row | double-click | normal | F5.1 | Open (decided) | same | same | same | same |
| file row | double-click | normal | F5.1 | Open its parent, file selected (decided) | same | same | same | same |
| row | triple-click, or a second press on another row | normal | F5.1 | ? | `unverified`: each row opens on its own double-click, so the result depends on how WinUI counts a third press, or a second press on another row | ? | third press opens again (dropped within 100 ms); a press on another row selects it | ? |
| Smaller Objects row | click | normal | F5.5 | Select the group (decided) | same; the Sunburst outlines its Smaller Objects group in the same folder | same | same | same |
| Smaller Objects row | double-click | normal | F5.5 | Open its member page (decided) | same | same | same | same |
| folder or file row | Ctrl-click (Cmd-click on macOS) | normal | F5.2 | Gather click (decided) | same | same; keeps the row selected | same | same |
| folder or file row | Shift-click | normal | F5.2 | Same as a click (decided) | same | same (`unverified`: native range reduced to one row) | same (native range reduced to one row) | same |
| folder or file row | click | Gather | F5.2 | Gather click (decided): select now, toggle after the double-click interval; a double-click cancels the toggle and opens | same | same | same | same |
| folder or file row | double-click | Gather | F5.2 | Open; membership unchanged (decided) | same | same | same | same |
| Smaller Objects row | click | Gather | F5.2 | Not gatherable: select the group only (decided) | same | same | same | same |
| any row | Alt-, Option- or Meta-click | any | F5.2 | Same as a click | same | same (`unverified`) | same (M7) | same (M7) |
| any row | Control-click | any | F5.2 | macOS: right-click (M2) | n/a | same | n/a | n/a |
| folder or file row | right-click | any | F5.3 | Select the row and show its item menu at the pointer (decided) | same | same | same; the row takes focus, which it keeps after the menu closes | same; focuses the list |
| folder or file row | menu entries | any | F5.3 | As Sunburst (decided) | same | same | same | same |
| folder or file row | menu: Reveal, Open | inspectable | F5.3 | As Sunburst | same; selects first | same; Open does not select | same | same |
| folder or file row | menu: Open View | any | F5.3 | Open; disabled when it would not change the view (decided) | same | same | same | same |
| folder or file row | menu: Gather entry | gatherable | F5.3 | As Sunburst (decided) | same | same | same | same |
| folder or file row | menu: Quick Look | any | F5.3 | macOS only, after Open (M4) | n/a | same | n/a | n/a |
| Smaller Objects row | right-click | any | F5.3 | Select the group, never clearing the selection, and show a menu whose entry opens its member page, or closes it when that page is open (Expand or Collapse), first, then the item menu's entries, disabled (decided) | same | same | same; the entry appears in Ranked mode only | same |
| any row | Menu key, Shift+F10 | focused | F5.3 | The row's menu, selecting the row (decided) | same | n/a (M5) | same | same |
| any row | middle click | any | ext | Nothing | same | same | same | same |
| any row | hover | any | F5.1 | Highlight the row's item in whichever chart is shown and show its name and path; styling stays native (decided) | same: grey row hover; the chart outlines the item, a Smaller Objects row its Smaller Objects group in the same folder; a Smaller Objects row says it has no path; the tooltip, the row's help text and its folder label show a path with `\`, never `/` | same: row and chart highlight; tooltip with the name and full path | same: native row hover (M10; `unverified`); the chart shown highlights the item (Treemap with an outline); tooltip with the name and full path, or a Smaller Objects row's note that it has no path | same: row highlight, lighter than a selected row's; the chart shown highlights the item (Sunburst lighter, Treemap outline); tooltip with the name and full path |
| list | scroll wheel | any | ext | Scroll natively (M10) | same | same | same | same (`unverified`) |
| any row | drag | any | ext | Nothing | same | same | same | same |
| any row | touch or pen | any | ext | Per toolkit (M6) | tap as click; hold may open the menu | n/a | tap as click (`unverified`) | tap as click (`unverified`) |
| list | Up, Down | normal | F5.4 | Move and select (decided) | same; clamped; focus only with no selection; Tab and Shift+Tab into the list focus the selected row, also one selected in the chart, and the keys move from it | same | same | same |
| list | Home, End, Page Up, Page Down | normal | F5.4 | Move and select (decided) | same; Page Up and Page Down need a selection, as Up and Down do | same | same: native list keys (M10) | same |
| list | arrows | Gather Items mode | F5.4 | Move and select; never gather (decided) | same: no keyboard Gather | same | same: native movement only selects | same |
| current row | Enter | focused | F5.4 | Open, as double-click (decided) | same; the focus stays in the list's rows while they are rebuilt, stopping on no other control | same: Open Selection | same | same |
| current row | Space | focused | F5.4 | Act as a click: select; in Gather, a Gather click; macOS: Quick Look (M4) (decided) | same | same: Quick Look (M4), as on the charts; Shift+Space too | same: native selection, a selected row staying selected; in Gather, a Gather click; Shift+Space does not gather | same |
| current row | Ctrl+Space | focused | F5.4 | Gather click (decided); macOS has no keyboard Gather key, as on the charts | same | same: no keyboard Gather key | same | same |
| list | Escape | focused | F5.4 | Close an open member page first; otherwise cancel a running scan; otherwise unselect (decided) | same | same | same | same |
| list | Delete, Left, Right | focused | F5.4 | Nothing | same | same | same | same |
| list | Alt+Left, Alt+Right | focused | F5.4 | History (M3) | same | n/a: Cmd-[ and Cmd-] (M3) | same | same |
| empty space below rows | any click | any | F5.7 | Nothing | same (placeholder row) | same; the selected row keeps its highlight | same; the selected row stays selected | same |
| rows | (look) | scan | F2.1 | Rows already shown keep their places while their values update; new rows follow them; the final order applies when the scan completes (decided) | same | same; a new focus or sort reorders at once, and a row the scan no longer lists (past the page, or now among Smaller Objects) drops out | same; another scan, folder, sort, list or page reorders at once, and a row the scan no longer lists drops out | same; another view, page or sort reorders at once, and a row the scan no longer lists drops out |
| gathered or included rows | (look) | any | F5.7 | Mark them | same (a tint, also while selected or under the pointer, and a status, which also names the link to the chart while the row has one) | same: a green tint, with a checkmark on gathered rows; VoiceOver reads "Gathered" or "Included by Gathered Directory" after the row's name and size | same (accent row style, "Gathered" or "Included" after the kind) | same (positive colour, "Gathered" or "Included") |
| mode selector | Ranked or File types | Sunburst | F5.7 | Switch the list | same | same | same; hidden in Treemap | same |
| sort control | Largest or Smallest first | ranked list | F5.7 | Re-sort; keep the selection; hidden on pages | same | same, by the Size header (M11) | same | same |
| Name header, file-type list headers | click | any | F5.7 | Nothing | n/a | same | same | n/a |
| member page rows | any | member page | F5.5 | As ranked rows; opening closes the page when the view changes | same | same | same | same |
| member page Close | click | member page | F5.5 | Close the page, keeping the selection; a selected member gives way to its group (decided) | same | same | same | same |
| member page arrows | click | member page | F5.5 | Previous or next page, keeping the selection; a selected member no longer listed gives way to its group (decided) | same | same | same | same |
| member page | any | File types list | F5.5 | Not shown | same | same: choosing File types closes the member page | same: switching to File Types closes an open member page | same: switching to File Types closes an open member page |
| file-type row | click | File types list | F5.6 | Select the type and emphasise it in the chart; a repeat click keeps it (decided) | same: the chart darkens it | same: the Sunburst darkens it | same: the Sunburst darkens it | same: the chart darkens it |
| file-type row | double-click | File types list | F5.6 | Open its group page where the chart has one (decided) | same | same: while the charts group by file type; otherwise it only selects | same | same |
| file-type row | right-click, middle click, modifier clicks | File types list | F5.6 | As a click or nothing; types are not gatherable | same | same | nothing | same |
| file-type row | hover | File types list | F5.6 | Tooltip with the type's description (decided) | same | same | same: the type and its description (the system's, or a generic one) | same: the type and its description (the system's, or a generic one) |
| file-type list | scroll wheel | File types list | F5.6 | Scroll natively; the chart emphasises only the selected type, with no lightening of types scrolled away (decided) | same | same | same | same |
| file-type list | keys | File types list | F5.6 | Arrows, Home, End, Page Up and Page Down move and select the type; Enter opens its group page where the chart has one; Space acts as a click (decided) | same; Enter moves the focus straight to the page's rows, stopping on no other control; Tab and Shift+Tab into the list focus the selected type, if any, and the keys move from it; a click on a type's group in the chart selects no type here | same: a click or Tab focuses the list; Return's Open Selection opens the group page while the charts group by file type; Space acts as a click there, since a type has nothing to Quick Look (M4) | same: Up and Down move and select the type and Enter opens its group page; Home, End, Page Up, Page Down and Space are native list keys (M10) | same |
| computing row | click | File types computing | F5.6 | Nothing | same | same: a placeholder stands in for the list while the summary computes, and takes no click (`unverified`) | same: a placeholder stands in for the list while the summary computes, and takes no click | same: the computing message takes no click |
| group page rows, All types, page arrows | any | group page | F5.6 | As ranked rows; All types returns to the list | same: All types is in the grouping bar; the Treemap shows group pages in the map (M12) | same | same | same |

## Gathered list

| Target | Input | Mode | Stage | Expected | Windows | macOS | GTK | KDE |
|---|---|---|---|---|---|---|---|---|
| Gather Items toggle | click, Enter, Space | any | F6.1 | Turn Gather Items mode on or off; enabled once a scan shows results, disabled on the overview and while a Gather run is in progress (decided) | same | same; the menu command and Cmd-Shift-G too | same: disabled on the overview and in a run; Ctrl+Shift+G follows it | same: disabled on the overview and in a run |
| Gather Items toggle | hover | any | F6.1 | Tooltip with the mode's help | same | same, in the Sunburst and Treemap views | same | same |
| gathered row | click | any | F6.1 | Make it the current, selected row (decided) | same: native single selection | same: native single selection | same: native single selection | same |
| gathered row, empty space | double-click, right-click, middle click, modifier clicks | any | ext | Nothing (no menu) | same | same | same | same |
| gathered row | hover | any | ext | Tooltip with name, size, location and last outcome | same; the location, in the row's name and label too, is shown with `\`, never `/` | same | same | same |
| gathered row | Delete | not in a run | F6.1 | Remove the current row; its Remove button stays (decided) | same: removes the selected row; while another is left the focus goes to one, stopping on no other control | same: removes the selected row | same: removes the selected row | same |
| gathered list | arrows | focused | F6.1 | Move the current row (decided) | same: native single selection (M10) | same: native single selection (M10) | same: native single selection (M10) | same |
| gathered list | Enter, Space, Menu key | focused | F6.1 | Nothing | same | same: Open Selection and Quick Look are off while the list has focus; no Menu key (M5) | same (Enter and Space make the focused row current) | same (Space makes the row current) |
| gathered list | Escape | focused | ext | Cancel a running scan (decided); otherwise nothing | same | same | same | same |
| gathered list | scroll wheel | any | ext | Scroll natively | same | same | same | same |
| gathered row | drag | any | ext | Nothing | same | same | same | same |
| gathered row | touch or pen | any | ext | Per toolkit (M6) | tap selects the row, as a click (native list, `unverified`); hold opens no menu, as a right-click does not | n/a | `unverified` | `unverified` |
| Remove button | click | not in a run | F6.1 | Remove that item; disabled in a run; a Gather click still pending on that item toggles nothing | same | same | same | same |
| Clear button | click | not in a run | F6.1 | Empty the list, without confirmation; a Gather click still pending toggles nothing | same | same | same | same |
| action selector | choose | not in a run | F6.2 | Choose Move, Trash or Delete for Run (M8) | same | same; each pane keeps its own choice | same | same |
| Run | click | Move | F6.2 | Ask for a folder, then move; cancelling does nothing | same; a folder on a volume that holds no named streams (FAT32, exFAT, some shares) takes an item without its Windows metadata streams (`Zone.Identifier`, `encryptable`, `favicon`) and refuses one with any other named stream, keeping it | same | same; a non-local folder shows a message | same |
| Run | click | Trash, Delete | F6.3 | Run; Delete asks per item | same | same | same | same |
| Run | click | scan, or nothing runnable | F6.4 | Disabled; the status says why | same | same | same | same |
| Run | hover | any | F6.4 | Tooltip with Run help | same | same | same | same |
| Cancel | click | run | F6.4 | Cancel the run | same | same | same | same |
| prompt buttons | click | prompt | F6.2 | Answer it: Delete or Replace (when allowed), Keep Both, Skip, Cancel | same | same | same | same |
| prompt Apply to all | check | prompt | F6.2 | Reuse the answer for the rest of the run for any answer but Cancel (Delete, Replace, Keep Both, Skip); Cancel stops the run (decided) | same | same | same; the core ignores it with Cancel | same |
| prompt | Enter | prompt | F6.3 | Cancel: Cancel is the explicit default button, so a destructive answer needs a click or a focus move (decided) | same; focus starts on Apply to all, which leaves Enter to the default button | same; the destructive button takes no key | same; focus starts on Cancel, the window's default widget; after a focus move, the focused button or Apply to all takes Return itself (GTK's own keys) | same; Return and Enter cancel from any focus in the prompt, so a destructive answer needs a click, or a focus move and Space |
| prompt | Escape | prompt | F6.3 | Cancel the run | same | same; Cancel holds Return, so a key monitor gives it Escape | same; a capture key controller on the prompt answers Cancel from any focus | same |
| prompt | close, click outside, superseded | prompt | F6.4 | Answer Cancel when closed without a button (window close button, a click outside where the toolkit dismisses on it, a newer prompt replacing it), unless the shared core already resolved the prompt, which then gets no answer (decided) | same; closing the window cancels the run, a click outside does not dismiss, and a newer prompt or a snapshot without one means the core already resolved it | same; the alert has no close button, a click outside does not dismiss it, and a run waits on each prompt, so none is replaced; any other end of the modal session answers Cancel | same; the close button answers Cancel, a click outside does not dismiss the modal prompt, closing the main window cancels the run, and a newer prompt or a snapshot without one closes it unanswered | same; the header's Close button answers Cancel, a click outside does not dismiss it, closing the window cancels the run, a newer prompt or a snapshot without one means the core already resolved it, and a key or dismissal after an answer sends nothing more |
| Gathered pane | (visibility) | any | F6.1 | Shown while it has items, where the client's layout puts it (M12) | same | same: in Treemap, its own toggle button (M12) | same | same: shares a tab in a short window (M12) |

## Divergences to decide

A new entry gives each client's behaviour and the source files behind it.

- **Map Alt+Page Up and Alt+Page Down** (Treemap, Map, focused, F3.7): the
  table's Expected is to scroll the details, but it is not decided; macOS
  ignores Option-modified keys on the map and KDE and Windows bind no key, so
  none of them scrolls the details; GTK does. An accepted gap on macOS and KDE
  until a decision covers every client.

## Using this document

- Consult it before changing or adding a pointer, menu or keyboard action, and
  when adding a platform: find the surface, target, input and mode, and match
  Expected.
- Update it in the same change: the row, any client now matching (`same`),
  and any new divergence, classified as an intended platform divergence with
  its reason (a new M entry) or listed under Divergences to decide (a new D
  entry with each client's behaviour and sources). A new entry takes the next
  free number; numbers are never reused, since the source cites them.
- Give a new or changed row its stage, or `ext`. A row does not need a test.
- When a D entry is decided, write the chosen behaviour into Expected, mark
  clients that do not yet follow it `not yet`, and move the entry to Decided
  behaviour under the same number.
- A new platform adds a column, then a row-by-row pass against its source.
- Keep it to behaviour. It is published with the source, so who decided what
  and when stays out of it.
