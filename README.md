# teknoir-desktop

A browser remote desktop for the Teknoir platform, as the container image
`ghcr.io/teknoir/teknoir-desktop`.

The browser client is stock [noVNC](https://github.com/novnc/noVNC) 1.7.0. It is
served, together with the WebSocket bridge, by
[websockify](https://github.com/novnc/websockify) on **one port, 6080**: plain
HTTP for the noVNC page, a WebSocket on path `/websockify`. The VNC server sits
behind that on a unix socket, so nothing else listens on TCP.

## The two modes

| Mode | What the container is | VNC socket |
|---|---|---|
| `virtual` | the whole desktop: TigerVNC `Xvnc` as the X server (unix socket only), an XFCE session and Chromium | `/run/desktop/vnc.sock`, created by the container |
| `host` | only noVNC + websockify, bridging to a desktop that already runs on the **host** | `/run/teknoir-desktop/vnc.sock`, created by a systemd unit on the host, mounted in with a `hostPath` volume |

`virtual` is a desktop of its own in the container: the computer of a
TeknoirBot, or a desktop on any device; a user watches it and takes it over in
the browser. `host` is for edge devices: the container adds
a browser view to the device's own desktop instead of running a second one.

## Ports and paths

| Path / port | What |
|---|---|
| `6080/tcp` | websockify: the noVNC client and the WebSocket, on one port |
| `/` | landing page, redirects to `vnc.html` with autoconnect on |
| `/vnc.html` | the noVNC client |
| `/websockify` | the WebSocket the client connects to |
| `/healthz` | static text `ok`, for a liveness probe (it does not check the VNC side) |
| `/teknoir-notice.json` | the notice banner text (see [Notice banner](#notice-banner)); a symlink to `/run/desktop/notice.json`, `{"text": ""}` without a notice in virtual mode; 404 in host mode |
| `/teknoir-notice.js` | the notice banner script, loaded by `vnc.html` (see [Notice banner](#notice-banner)) |
| `desktop-healthcheck` | the readiness probe: completes an RFB 3.8 handshake on the VNC socket and checks `/vnc.html` |
| `desktop-theme-migrate` | the one-time theme migration of a persistent home, run by the entrypoint before the session (see [Theme](#theme)) |

## Environment variables

Everything is configured by environment variables. The entrypoint validates
them at startup and exits with status 64 (and a message on stderr) on a bad
value.

| Variable | Default | Modes | Meaning |
|---|---|---|---|
| `DESKTOP_MODE` | `virtual` | both | `virtual` or `host` |
| `DESKTOP_PORT` | `6080` | both | web port, 1024–65535 |
| `DESKTOP_LISTEN` | `0.0.0.0` | both | address websockify binds to |
| `DESKTOP_SOCKET` | `virtual`: `/run/desktop/vnc.sock`<br>`host`: `/run/teknoir-desktop/vnc.sock` | both | the VNC unix socket |
| `DESKTOP_IDLE_TIMEOUT` | `0` | both | websockify `--idle-timeout` in seconds; 0 = never exit when idle |
| `DESKTOP_DRY_RUN` | `0` | both | `1` prints the commands it would run (`RUN: …`), starts nothing, exits 0; in virtual mode with a notice it also prints one `notice: <JSON>` line after the `RUN:` lines |
| `DESKTOP_GEOMETRY` | `1280x800` | virtual | screen size, `WIDTHxHEIGHT` |
| `DESKTOP_DEPTH` | `24` | virtual | colour depth: 16, 24 or 32 |
| `DESKTOP_DISPLAY` | `:1` | virtual | X display number |
| `DESKTOP_CLIPBOARD` | `both` | virtual | `both`, `to-desktop`, `from-desktop` or `off` |
| `DESKTOP_NOTICE` | *(empty)* | virtual | the shared-desktop banner: at most 300 characters, no control characters, valid UTF-8, leading and trailing whitespace (spaces, tabs, newlines) trimmed before the checks (a value over 4096 bytes is refused untrimmed); empty = no banner (see [Notice banner](#notice-banner)) |
| `DESKTOP_NOTICE_FILE` | `/run/desktop/notice.json` | virtual | where the entrypoint writes the banner text. **Test only**: the page always reads `/run/desktop/notice.json` through a fixed symlink, so any other value hides the notice from the page (a 404, or a stale file from an earlier start) |
| `DESKTOP_BROWSER` | `true` | virtual | start Chromium from the XFCE autostart; `false` leaves the desktop without a browser (the user can still open one from the application menu) |
| `DESKTOP_BROWSER_URL` | `about:blank` | virtual | the page Chromium opens |
| `DESKTOP_BROWSER_FLAGS` | *(empty)* | virtual | extra Chromium flags, split on spaces; never add `--no-sandbox` here (see [Browser sandbox](#browser-sandbox)) |
| `DESKTOP_BROWSER_SANDBOX` | `auto` | virtual | `auto`, `on` or `off`: whether Chromium may run with, must run with, or runs without its renderer sandbox (see [Browser sandbox](#browser-sandbox)) |
| `DESKTOP_BROWSER_CDP` | `0` | virtual | `1` adds `--remote-debugging-port=0` (loopback only, never `--remote-allow-origins`) so local tools such as `tnctl desktop browser` can attach via `DevToolsActivePort` |
| `DESKTOP_DESK_AGENT` | `0` | virtual | `1` enables shared-desktop workstation mode: resets council `HOME`/`XDG_*`/`OPENCODE_*`/`ANSIBLE_HOME` back to the desktop user, seeds `/etc/skel` profile files if absent, starts XFCE in `$HOME`, links `~/work -> /work`, writes the live status file and supervises `tnctl desktop serve` outside the fatal child set |
| `DESKTOP_DESK_SOCKET` | `/run/teknoir-council/desk.sock` | virtual | Unix socket passed to `tnctl desktop serve --socket` when `DESKTOP_DESK_AGENT=1` |
| `DESKTOP_AGENT_FILE` | `/run/desktop/agent.json` | virtual | where the entrypoint and desk agent write live status (`acting`/`paused`) for `teknoir-notice.js`. **Test only**: the page always reads `/run/desktop/agent.json` through a fixed symlink |

Rebuilding the desktop (virtual mode) needs a pod restart: the geometry, depth
and display are set when `Xvnc` starts.

## Browser sandbox

Virtual mode runs Chromium from the XFCE autostart
(`/usr/local/bin/desktop-browser`), so closing the browser window is harmless:
the desktop stays up and the user can open a new browser from the application
menu. Before the first start the wrapper also seeds a new profile's title-bar
preference (see [Theme](#theme)); a start refused below writes nothing.

Chromium runs with its **renderer sandbox**, which needs an unprivileged user
namespace (`unshare`/`clone` with `CLONE_NEWUSER`). `RuntimeDefault` seccomp
refuses those calls without `CAP_SYS_ADMIN`, so a virtual-mode pod runs with the
`teknoir-desktop` **Localhost** seccomp profile instead:
`deploy/seccomp/teknoir-desktop.json`, which is RuntimeDefault plus
`chroot`/`clone`/`unshare`. The node must hold the file at
`/var/lib/kubelet/seccomp/profiles/teknoir-desktop.json` (see
[docs](deploy/seccomp/README.md)).

Before starting Chromium the wrapper probes the sandbox with
`unshare --user --map-root-user --pid --net --fork --root=/ true`:

| `DESKTOP_BROWSER_SANDBOX` | Probe succeeds | Probe fails |
|---|---|---|
| `auto` (default) | Chromium starts, sandboxed | Chromium is **not** started; the log names the seccomp profile; exit 78 |
| `on` | Chromium starts, sandboxed | Chromium is **not** started (the sandbox is required); exit 78 |
| `off` | probe skipped | `--no-sandbox`: **the renderer sandbox is off**; a warning is logged |

`off` is for trusted pages only and is never the default: an unsandboxed
renderer runs a hostile page with the privileges of the desktop user. Prefer
the seccomp profile.

Node requirements: unprivileged user namespaces enabled
(`kernel.unprivileged_userns_clone=1` on Debian, the default;
`user.max_user_namespaces` > 0), and on Ubuntu 23.10+/24.04 nodes either
`kernel.apparmor_restrict_unprivileged_userns=0` or an AppArmor rule that
allows the user namespace.

## Clipboard

`DESKTOP_CLIPBOARD` decides which clipboard directions the VNC server allows:
browser to desktop (`to-desktop`, Xvnc `-AcceptCutText`) and desktop to
browser (`from-desktop`, `-SendCutText`); `both` allows both, `off` neither.
The browser never reads the local clipboard by itself: text reaches the desktop
only when the user puts it in noVNC's clipboard panel, and text copied inside
the desktop appears in that panel rather than on the local clipboard (noVNC
1.7.0 `app/ui.js`). Nothing is pasted by a page or by a window becoming
active, so a bot desktop should normally run with `DESKTOP_CLIPBOARD=both`:
pasting is already an explicit action in the panel, and there is nothing to
protect by turning either direction off.

## Notice banner

A TeknoirBot's desktop (virtual mode) is shared with its whole teamspace, so
whoever opens it must see that it is not their own computer.
`DESKTOP_NOTICE` puts a 24 px dark banner with an amber left edge at the top of
the noVNC page, above the remote screen and noVNC's controls (README "Theme"
says why it is an edge and not a solid amber bar), and the banner is what
device-controller passes for a TeknoirBot's computer:

```yaml
env:
  - name: DESKTOP_NOTICE
    value: "This is the computer of TeknoirBot scout, shared with teamspace teknoir-demo. Don't sign in to Teknoir or personal accounts here, and don't run tnctl login."
```

- One line of at most 300 characters, counted as characters (`å`, `ä` and `ö`
  cost one each). Text that is not valid UTF-8 is refused with exit 64, and so
  is a control character inside it (a tab, a newline, C1 controls such as
  U+0085, and U+2028/U+2029); only ASCII whitespace at either end is trimmed
  first, such as the newline a YAML block scalar adds, and a notice that is
  empty after trimming counts as unset. A value longer than 4096 bytes is not
  trimmed and is refused (exit 64), even when it is only whitespace: trimming
  in bash takes quadratic time. The rules are the same in every locale.
- The text is shown literally (`<b>` is text, not markup), the full text is in
  the tooltip when it does not fit, and the `×` closes the banner for that page
  load only.
- The banner takes its space from the page rather than covering it: noVNC's
  container and status line move down 24 px and the remote desktop is 24 px
  shorter while the banner shows, and it gets its full height back after `×`.
  A click anywhere on the banner (the `×` included) does not move keyboard
  focus, which stays on the VNC canvas. The moved container is positioned and
  comes later in the DOM than noVNC's centred dialogs, so the same room rule
  lifts the connect dialog above it, with
  `.noVNC_center:not(.noVNC_connect_layer){z-index:1}`: it stays visible
  instead of being painted over by black. The `:not()` is what keeps the
  credentials and verify-server dialogs readable: they share noVNC's
  `.noVNC_connect_layer` z-index 60, which a plain `.noVNC_center` rule would
  tie with, come later and win, dropping them under the connecting scrim.
- noVNC's status line (Connecting, Disconnected, connection errors) moves down
  with the page and opens just below the banner, so the banner and the
  connection feedback are both readable. The banner's z-index is 99, below
  noVNC's status line (100) and its fatal-error box (1000): the status slides
  in over it, and only the fatal-error box covers it.
- The entrypoint writes it to `/run/desktop/notice.json` before websockify
  starts, and writes `{"text": ""}` when the variable is unset or empty after
  trimming, which also replaces a notice from an earlier start: `/run/desktop`
  is an `emptyDir` that survives a container restart, and the page fetches the
  file on every load, so a missing file would be a 404 in the browser console.
  Only host mode has no file, so only there does the page get a 404. A desktop
  user can leave something at that path in the `emptyDir`: a symlink (to a
  file or a directory) is replaced by the notice file without being followed,
  and a directory stops the start (exit 1, `cannot move the notice into
  /run/desktop/notice.json`) instead of starting without a banner.
- Opening the desktop again while the pod is down (a link, the Backstage
  button or a new tab; a reload revalidates the page and shows the error) can
  serve `vnc.html` from the browser cache, because websockify sends no
  `Cache-Control`, and once the desktop is back noVNC connects without a page
  load (its own reconnect, or the Connect button). The script therefore
  fetches the notice again on each new connect, until one has been shown, so
  a desktop that came back gets its banner.
- Host mode ignores it and logs one line saying so: the host desktop is the
  device's own session, not a shared bot desktop.
- At build time the Dockerfile copies `rootfs/opt/novnc-extra/teknoir-notice.js`
  into the noVNC tree as `/opt/novnc/teknoir-notice.js`, adds its `<script>`
  tag to `vnc.html`, and symlinks `/opt/novnc/teknoir-notice.json` to
  `/run/desktop/notice.json` for websockify to serve. Only that one file is
  linked: the rest of `/run/desktop` (Xauthority, `vnc.sock`) stays unreachable
  from the page.

## Theme

The desktop wears the Teknoir look: the dark Backstage "nextgen" theme, so that
a bot's computer and the Backstage page it is opened from read as one product.
The colours are the dark tokens of
`plugins/backstage-plugin-teknoir-fleet/src/theme/tokens.css` in
[teknoir/backstage](https://github.com/teknoir/backstage):

| Token | Value | Token | Value |
|---|---|---|---|
| bg | `#000000` | text | `#F2F1EE` |
| surface | `#141414` | text-2 | `#C7C5BF` |
| surface-2 | `#1C1C1C` | muted | `#8C8C8C` |
| pop | `#171717` | accent | `#3B61BF` |
| line | `#2A2A2A` | accent-ink | `#8CA7F2` |
| line-2 | `#3D3D3D` | focus | `#9DB4F7` |
| ok | `#2BC966` | warn | `#F5B02E` |
| crit | `#FA5A5A` | on-accent | `#FFFFFF` |
| dim-fill | `#0D0D0D` | wordmark | `#E0DED9` |

The brand colours are `#E0AD1B`, `#ED6D36`, `#3B61BF` and `#9B357D`, and the
layer colours `#C25BA6` (type), `#6F90EA` (fleet) and `#2BB8C4` (override). Two
values are derived: accent hover `#426DD6` (accent at brightness 1.12), and the
list selection `rgba(59,97,191,0.35)`, stronger than nextgen's 0.22 because a
GTK row cannot carry its inset bar. The `theme-palette` test fails on any
colour outside this set.

**Dark only.** A desktop has one shared framebuffer: every viewer sees the same
image and nothing in the image can follow one viewer's preference, so there is
no light mode. Light could follow later by switching the token values; nothing
in the theme's structure is dark-specific.

**No compositing, no gradients, no animation.** Compositing stays off (a remote
desktop pays for every pixel it moves), so X cannot mask a toplevel window's
corners: menus and tooltips are square, widgets keep their 6px. Everything is a
flat fill, `background-image: none` overrides Adwaita's gradients, and
animations are off, because each extra frame is one more rectangle to damage,
compress and send over the WebSocket.

**GTK.** `rootfs/usr/share/themes/Teknoir/` is the theme `Teknoir`:

- `index.theme` names it, with Adwaita's icons and cursor (Adwaita icons are
  already installed as a dependency of GTK and take the theme's foreground
  colour; they add nothing to the image).
- `gtk-3.0/gtk.css` imports Adwaita's compiled dark theme
  (`resource:///org/gtk/libgtk/theme/Adwaita/gtk-contained-dark.css`, inside
  `libgtk-3`) and then replaces every colour it paints. Plain `@define-color`
  would do nothing: Adwaita's CSS hard-codes its hex values and never refers to
  them, so each colour needs a selector. The `@define-color` list is still
  there for whatever looks colours up by name, xfwm4 included.
- A `:backdrop` block repeats the key rules. Without it, Adwaita paints a
  window that does not have focus with its own greys (`#353535`, `#303030`):
  an unfocused Thunar would go grey in its menubar, toolbar, sidebar and views,
  and most windows on a watched desktop are unfocused.
- There is no GTK2 or GTK4 theme, and no GTK2 or GTK4 library is installed:
  Chromium, the only program in the image that is not XFCE, uses GTK3 in
  trixie. The theme covers the one toolkit the image actually runs.

**Settings.** One fallback and one channel:

- `rootfs/etc/gtk-3.0/settings.ini` is what a GTK program reads itself when it
  starts before xfsettingsd has exported the settings.
- `rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml` replaces
  Debian's: the theme, Adwaita's icons and cursor (24 px), fonts and Xft values
  in one place, so the whole session gets them. Antialiasing is greyscale
  (`/Xft/RGBA none`): subpixel rendering triples the colours of every glyph
  edge, and this screen is compressed and often viewed scaled down.

**Fonts.** Hanken Grotesk is the UI font and JetBrains Mono the monospace one,
in the session and in every web page Chromium shows. Both are variable fonts,
vendored from google/fonts rather than installed from Debian: Hanken Grotesk is
not packaged in trixie at all, and `fonts-jetbrains-mono` is 7.5 MB against
187 KB for the one file. They are installed in
`/usr/local/share/fonts/teknoir/` together with their OFL-1.1 licence files,
and `rootfs/etc/fonts/local.conf` prefers them for `sans-serif`, `system-ui`
and `monospace`. DejaVu and Liberation stay behind them for the glyphs Hanken
Grotesk lacks and for Chromium's layout metrics.

The Dockerfile pins them the way it pins noVNC: `GOOGLE_FONTS_COMMIT` names the
google/fonts commit, and four `*_SHA256` arguments name the bytes;
`sha256sum -c` fails the build on either drift, and `fc-list` proves they
reached the font cache. To bump them, take a newer commit, run `sha256sum` on
the four files, and update the five arguments together.

**Logo.** `rootfs/usr/share/teknoir/teknoir-mark.svg` is the Teknoir mark: the
four brand paths in a 20×20 box, with no clip path, so any program can draw
it. The panel uses it as its menu button. It needs `librsvg2-common` in the
image (the gdk-pixbuf SVG loader, 400 KB; `librsvg2-2` alone cannot read SVG),
and the build fails if that loader ever leaves the loader cache.

**Window manager.** `rootfs/usr/share/themes/Teknoir/xfwm4/` is the xfwm4
theme, generated by `tools/gen-xfwm4-theme.py` from the same tokens.
`make theme` writes its 42 files and `make theme-check` fails when the
committed ones drift. Generating instead of hand-painting the XPMs means the
literal in every colour line is the value of the symbolic key it stands for,
and the `xfwm4-theme` test proves the two never diverge.

- The title bar is flat: a 1 px border row over a solid fill, `#141414` when
  the window has focus and `#000000` when it does not. Focus is a change of
  surface, not of hue, and no colour is spent on chrome; an inactive window
  keeps its content colours, and only the title bar says who has focus.
- There is no menu button (`button_layout=|HMC` is hide, maximize, close):
  right-click the title bar or press Alt+Space for the window menu.
- The frame is a 1 px line (`#3D3D3D` active, `#2A2A2A` inactive). The two
  top corners are border colour for the title bar's full height, so the line
  is unbroken beside the title instead of merging into the black. A 1 px line
  is hard to grab by mouse, so resize with Alt+right-drag.
- Buttons are 1 px glyphs at a neutral brightness; even close on hover stays
  neutral, because colour is reserved for status. Shadows and compositing are
  off.

**Chromium's frame.** Without a compositor Chromium draws its own client-side
frame, an opaque `#353535`/`#1B1B1B` band that is Adwaita grey, with no
Teknoir title bar and no focus cue. `desktop-browser` therefore seeds a new
profile's `Default/Preferences` with `"custom_chrome_frame": false`, so xfwm4
frames Chromium like every other window. `/etc/chromium/master_preferences`
cannot do it: Chromium never imports initial (master) preferences for a
profile started with `--no-first-run`, which the wrapper always passes. The
seed writes the file only when it does not exist yet, so an existing profile
(a persistent home, or a user who changed the setting) is left alone. It costs
the 30 px of height the title bar takes.

**Panel.** `rootfs/etc/xdg/xfce4/panel/default.xml` replaces Debian's;
xfce4-panel's `migrate` applies it silently to a home with no panel config of
its own. One 40 px top bar: the applications menu (showing the Teknoir mark),
a tasklist, an expanding separator, the workspace pager (two buttons, "1" and
"2"), a separator and a clock. Forty and not forty-eight fits nextgen's 30 px
controls and gives back 8 px on a screen that is often viewed scaled down.
The panel has no colour of its own (`background-style 0`): `gtk.css` paints it
black with the 1 px hairline. There is no actions plugin (its log-out would
end the bot's session), no tray and no launchers.

**Terminal.** The `xfce4-terminal` channel puts `#F2F1EE` on black, with an
`#8CA7F2` cursor and an accent selection, JetBrains Mono 10, no scrollbar and
no menu bar. The 16-entry palette is derived from the tokens: the line, crit,
ok, warn, the
fleet blue (not the accent, which is only 3.6:1 on black), type, override,
text-2, muted and text, with the six brights mixed 30% toward white. Every
entry but the line reaches 4.5:1 on black; `terminal-config` recomputes both
rules.

**Backdrop.** `xfce4-desktop.xml` is plain `#000000`, one backdrop for every
workspace, under `monitorVNC-0`: xfdesktop keys the backdrop by the X connector
name, and TigerVNC reports it as `VNC-0`. xfdesktop 4.20 runs in
single-workspace mode and draws `workspace0` on every workspace, so the file
sets that mode explicitly instead of carrying one entry per workspace (a
`workspace1` entry is never read). The file this replaced used `monitor0`,
which never matched, so the colour it named never applied. There is no desktop
logo: a solid frame costs almost nothing to move, a clean desktop keeps bot
screenshots clean, and nextgen keeps the brand in its chrome, as the panel's
menu button does.

`xfwm4.xml` sets the theme, the title font, two workspaces and their names, and
turns shadows off. `theme-contrast` reads each foreground/background pair from
the file that paints it - `themerc`'s title colours, the notice banner and its
close button, the noVNC connect button, GTK's suggested button and menus, and
the terminal's two colours - and requires every one to reach WCAG AA (4.5:1).
Its only literals are the two selection fills, which are composited over black:
`rgba(59,97,191,.35)` and `.22` under `#F2F1EE`.

**The noVNC page.** `rootfs/opt/novnc-extra/teknoir.css` brings the same tokens
to the browser. The desktop side stops at the remote screen, and the page
around it would otherwise be noVNC's own blue and grey, so a bot's computer
and its frame still read as one product.

- It remaps noVNC 1.7.0's `--novnc-*` variables in `app/styles/constants.css`,
  which `input.css` draws almost every control from (focus outline, checkbox,
  radio, toggle and range accents, field fills), and then overrides the
  hard-coded colours in `base.css`: the page and the remote screen's frame, the
  control bar and its handle, the pop-out panels and their form controls, the
  status line, the connect dialog, the transition scrim and the logo.
- The Dockerfile links it into `vnc.html` right after `app/styles/input.css`,
  the last of noVNC's three stylesheets, so it wins the cascade without a single
  `!important`. It never sets `top`, `height` or `position` on
  `#noVNC_container` or `#noVNC_status`: the notice banner's room rule owns
  those, and a value in the stylesheet would compete with it.
- Hanken Grotesk is served from `app/styles/` with an `@font-face` (variable,
  `font-weight:100 900`, `font-display:swap`), so the page needs no font from a
  CDN and no fontconfig: the browser loads the vendored file the desktop uses.
  Its OFL-1.1 licence is copied next to it.
- The noVNC logo is replaced by the Teknoir mark with CSS only
  (`font-size:0` plus the SVG as a `background-image`), in the control bar at
  24×24 and in the connect dialog at 64×64, so `vnc.html`'s markup stays
  stock. The same mark becomes the favicon, the `theme-color` turns black, and
  the tab reads "Teknoir desktop" (`PAGE_TITLE` in `app/ui.js`; ui.js
  overwrites `document.title` at runtime, so the `<title>` alone would not
  stick).
- Every `sed` is followed by a `grep -qF` for exactly what it wrote, and the
  build also checks the six ids the stylesheet styles, that `vnc.html` still has
  two `.noVNC_logo` elements, and that `noVNC_status_warn` and `--novnc-blue`
  are still there. Each anchor is byte-exact markup in a noVNC file, so the
  greps are what turns a noVNC bump into a failed build instead of a
  half-applied theme.
- The page's cache key is `v` in `rootfs/opt/novnc-extra/index.html` (now 3).
  A bump changes the URL a browser caches the page under, so it has to move
  together with the notice script's `?v=`, the theme stylesheet's `?v=` and the
  Dockerfile's sed lines; `test_novnc_extra` and `test_novnc_theme` check that
  all of them carry the same number.

**Notice banner.** The banner is no longer a solid amber bar: it is a dark
surface bar with the warn colour as a 3px left edge and a hairline along the
bottom, nextgen's toast warn pattern, so the message is calm and the status
colour marks it. A solid `#F5B02E` bar was rejected because a permanent amber
bar on every page load fatigues and stops being read, and nextgen keeps colour
for status. The text is `#F2F1EE` on `#141414` (16.31:1), the `×` is
`#C7C5BF` (10.67:1), and both are box-shadows rather than borders, so the
24 px height the page makes room for stays exact. The script is
`rootfs/opt/novnc-extra/teknoir-notice.js`; `theme-palette` holds its colours
to the tokens, `notice-theme` checks the values it assigns, and `theme-contrast`
reads its two pairs back out of the `cssText` strings.

**A persistent home.** The theme is a system-wide setting in `/etc`, but
xfconfd, xfsettingsd, xfwm4, xfce4-panel and xfdesktop write a copy of what
they are given into `~/.config/` on first run, and those user copies win over
the image's for ever after. A TeknoirBot's home sits on a PVC, so without help
an existing bot would keep the title bars, workspace names and panel of the
image that created it while a new bot gets the full theme.

`rootfs/usr/local/bin/desktop-theme-migrate` runs once per home, from the
entrypoint in virtual mode, before Xvnc and the session start and therefore
before xfconfd reads the user's copies:

- It removes the theme properties from the user's `xfwm4.xml`,
  `xsettings.xml`, `xfce4-desktop.xml` and `xfce4-terminal.xml` (the theme,
  title, font, workspace names and count, shadows, icons, cursor, Xft values,
  the backdrop subtree and the terminal's colours, palette, font and scrolling
  settings).
  The workspace count goes with the names: the theme names two workspaces "1"
  and "2", and Ubuntu's stock user copy has a count of 4, so keeping it would
  leave the pager showing "1 2 Workspace 3 Workspace 4".
  Every other property - a window position, the double-click time - stays,
  and a file with none of the listed paths is not rewritten at all.
- It sets Chromium's `browser.custom_chrome_frame` to false in an existing
  default profile, so Chromium gets the xfwm4 frame like a new profile does.
- Last, it deletes `xfce4-panel.xml` and `~/.config/xfce4/panel/`, so
  xfce4-panel runs its own migrate again from the image's `default.xml`.

It works in two phases, because this is the user's data. First it plans every
change without writing: it parses each channel file and Chromium's Preferences
and computes their new bytes, so a malformed file anywhere in the home (or a
Preferences that is not a JSON object) ends the run with the home exactly as it
was. Then it writes the files it planned, and only after that removes the
panel, which is the one step that destroys rather than rewrites, and writes the
marker. A failure after the writes leaves the marker unwritten and the next
start repeats the migration; by then the rewritten files hold none of the old
settings, so the repeat only removes what is still old.

What is lost, once, on that desktop: any manual window-manager or panel
change, and any terminal colours the user picked. The panel goes back to the
image's layout.

When everything succeeded it writes `~/.config/teknoir/theme-v1`, and later
starts do nothing. To run the migration again - after a theme change that the
user copies would still mask - delete that file and restart the pod:

```sh
kubectl exec <pod> -- rm ~/.config/teknoir/theme-v1
kubectl delete pod <pod>
```

In host mode the same file lives in the device user's home; delete it and
restart the unit:

```sh
sudo rm /home/<device user>/.config/teknoir/theme-v1
sudo systemctl restart teknoir-desktop
```

It never stops the desktop: on any failure (a malformed file, a read-only
home) it logs one warning, leaves the marker unwritten so the next start
retries, and the entrypoint carries on and logs the failure too.

**Host mode.** The ansible desktop playbook (`desktop_theme: teknoir`, its
default) installs the bundle from `make host-bundle` on the device, and the
session script's `TEKNOIR_DESKTOP_THEME=teknoir` themes the remote session
only. For XFCE it puts `/usr/local/share/teknoir-desktop/xdg` first in
`XDG_CONFIG_DIRS` for that session and runs the one-time migration
(`~/.config/teknoir/theme-v1` in the device user's home). XFCE gets the full
theme; another session gets only `GTK_THEME=Teknoir`. Nothing in `/etc/xdg`
or the system fontconfig changes, but the device user's own XFCE settings
under `~/.config/xfce4` are shared with any local XFCE session of the same
user, so the migration resets the listed theme keys (and the panel layout) for
that user once; that reset view of the panel also means a local XFCE session
of the user gets the Teknoir panel - no systray, no log-out button, no
launchers - once the migration has run. The fonts are installed system-wide
but are not the default for anything.

Devices run XFCE 4.14 (Ubuntu 20.04) and 4.16 (22.04) where the image runs
4.20, so the bundle carries two compatibility files of its own:
`xfce4/terminal/terminalrc`, generated from the xfce4-terminal channel because
xfce4-terminal 0.8 reads that file, not the channel (a user's own
`~/.config/xfce4/terminal/terminalrc` still wins - the migration does not
touch it); and a copy of the panel's `default.xml` with the clock's pre-4.18
`digital-format` key added next to the image's `digital-time-format`. The
migration is skipped while a local XFCE session of the user is running
(`xfconfd` in the process list): that session would write its in-memory values
back over the migrated files, so the migration waits for a start without one.

## Security model

There is **no VNC password** (`-SecurityTypes None`): a password in front of an
unauthenticated desktop that only one user can reach adds nothing, and it would
have to come from the environment of a pod that anyone with `pods/exec` in the
namespace can read.

`Xvnc` listens on a unix socket only (`-rfbport -1 -rfbunixpath …`), and the X
display itself has an MIT-MAGIC-COOKIE: reaching the X socket is not enough to
read the screen or type into the session.

- In `virtual` mode the socket is `/run/desktop/vnc.sock`, mode **0600**, owned
  by the container user.
- In `host` mode the host `Xvnc` publishes `/run/teknoir-desktop/vnc.sock`, mode
  **0660**, owned by the group `teknoir-desktop` (gid **64080** on every Teknoir
  device): a pod can only connect if its `supplementalGroups` contain 64080.
- The cookie is `/run/desktop/Xauthority` in virtual mode and
  `~teknoir/.teknoir-desktop.Xauthority` in host mode; host mode needs `xauth`
  and `dbus-x11` (see [Host mode](#host-mode-the-systemd-unit)).
- `Xvnc` runs with `-BlacklistTimeout 0`: every client of the unix socket has
  the same peer address, so TigerVNC's per-address blacklist would lock out
  every client, noVNC included. The readiness probe also completes the RFB
  handshake instead of only reading the greeting, so it never leaves a
  half-authenticated connection behind.

The only intended way in is the platform's **authenticated Tunneling proxy**
(the `wgs-` host: login and access check at the hub), plus a **NetworkPolicy**
that refuses ingress from every other pod (see `deploy/examples/`). The Service
has no authentication of its own, so without that policy any pod on the device
could open the desktop without logging in. The policy does not stop the device's
own host network: every local user and every hostNetwork pod on that node
reaches 6080 as well.

The container listens on `6080` **inside the pod network only**: the Service is
`ClusterIP`, and there is no `NodePort`, no `LoadBalancer`, no `Ingress`.
**Never expose 6080 on a node or on the LAN.** There is no authentication behind
that port beyond the unix socket's permissions and the cookie; a forwarded port
is a full remote desktop for anyone who can reach it.

**Host mode hands the browser the device's own desktop session** of the unit's
user (`teknoir` by default; the ansible playbook's `desktop_user`), with
everything that user can do on the device, including reading the device's own
key in its home folder.
**Virtual mode** is a restricted pod: non-root (uid/gid 1000 `desktop`, no sudo,
no password), all capabilities dropped, no privilege escalation, the
`teknoir-desktop` Localhost seccomp profile, and Chromium with its renderer
sandbox. Its `/dev/shm` is a 1Gi memory `emptyDir`. Current Chromium allocates
its shared memory with `memfd_create` and leaves `/dev/shm` mostly unused; the
browser wrapper still adds `--disable-dev-shm-usage` when `/dev/shm` is under
512 MiB, for builds and code paths that fall back to it (the flag moves that
fallback to the `/tmp` `emptyDir`).

## Host mode: the systemd unit

`host/` holds the **host side** of host mode. It is installed on a Teknoir
device by the `desktop` playbook of teknoir/ansible (`playbooks/desktop.yml`,
which vendors these two files); this repository only documents it and installs
nothing.

- `host/teknoir-desktop.service` — a systemd **system** unit, `User=teknoir`,
  `Group=teknoir-desktop`, `RuntimeDirectory=teknoir-desktop` (mode 0750,
  `RuntimeDirectoryPreserve=yes`, so the directory the pod's `hostPath` mount
  pins survives unit restarts), `Restart=always`, `RestartSec=5`,
  `RestartPreventExitStatus=78`, `PrivateTmp=yes`. The user and group are
  configurable through a drop-in.
- `host/teknoir-desktop-session` — installed to
  `/usr/local/libexec/teknoir-desktop-session`, it starts
  `Xvnc :7 -geometry 1600x900 -depth 24 …` on
  `/run/teknoir-desktop/vnc.sock` (mode 0660; it prefers `Xtigervnc` and uses
  an `Xvnc` only if that binary is TigerVNC — RealVNC and TightVNC ship an
  `Xvnc` without `-rfbunixpath`), waits for the socket, `chgrp`s it to
  `TEKNOIR_DESKTOP_GROUP` (default `teknoir-desktop`), and runs the first
  desktop session it finds: `startxfce4`, `startlxqt`, `mate-session`, then
  `gnome-session --session=gnome-flashback-metacity`. It supervises `Xvnc` and
  the session and exits when either does (including a user logging out), and
  systemd starts the unit again. Missing packages make it exit 78 (EX_CONFIG)
  instead, so the unit stays failed rather than restarting every 5 s; it also
  needs the `xauth` package for the display's cookie and `dbus-x11` for the
  `dbus-launch` the session runs under. `TEKNOIR_DESKTOP_THEME` (default
  `none`, set by the playbook's drop-in) themes the remote session as
  [Theme](#theme) describes.

Both files, and the theme files they need, come from `make host-bundle`: it
writes this bundle for the ansible repository's
`playbooks/files/teknoir-desktop`, with a `SOURCE` naming the commit and a
`SHA256SUMS` the role can check.

The socket group must match the pod's `supplementalGroups`. Every Teknoir
device has the system group `teknoir-desktop` with the fixed gid **64080** (the
Ansible desktop playbook creates it), the unit runs with it as its primary group
(the `teknoir` user keeps its own groups as supplementary groups), and the pod
runs with `supplementalGroups: [64080]` (device-controller's DESKTOP config
`hostGroupID`). Mounting the *directory* needs the same group:
`RuntimeDirectory=teknoir-desktop` with mode 0750 belongs to the unit's `Group=`.

The pod mounts `/run/teknoir-desktop` with `hostPath` type `Directory`,
read-only. The container waits up to 30 s for the socket at startup, logs once
per 10 s while it is missing, and then serves anyway: a browser gets a connect
error until the unit is up, and the readiness probe stays false.

The host needs both `xauth` (Debian/Ubuntu package `xauth`) for the display's
cookie and `dbus-x11` (the `dbus-launch` the session starts under): the session
gives the X display its own MIT-MAGIC-COOKIE in
`~teknoir/.teknoir-desktop.Xauthority`, so reaching the X socket is not enough
to read the screen. Without either package the script exits 78 and names the
missing package, instead of failing with 127 and being restarted every 5 s.

## Examples

`deploy/examples/virtual.yaml` and `deploy/examples/host.yaml` are complete,
working examples: Namespace `teknoir-desktop`, a one-replica Deployment with
`strategy: Recreate`, and a `ClusterIP` Service on port 6080 named `http`.

Virtual mode mounts `emptyDir`s at `/run/desktop`, `/dev/shm` (memory-backed,
1Gi, for desktop programs that use POSIX shared memory; Chromium runs with
`--disable-dev-shm-usage` only when `/dev/shm` is under 512 MiB), `/home/desktop`
and `/tmp`; replacing the `/home/desktop` `emptyDir` with a PersistentVolumeClaim
makes the desktop's files survive a pod restart. Only one pod may mount that
volume at a time (`ReadWriteOnce`, `strategy: Recreate`): the wrapper removes
Chromium's `Singleton{Lock,Socket,Cookie}` from the profile when no Chromium of
the pod's user is running (a pod that stopped uncleanly leaves a lock naming
its old hostname). While a browser is running the files are kept, and Chromium
hands a new launch to that instance instead of starting a second browser on the
same profile.

Both examples also create a `NetworkPolicy` that refuses ingress from other
pods; virtual mode's pod runs with the Localhost seccomp profile (see
[Browser sandbox](#browser-sandbox)), and both run non-root with all
capabilities dropped, without a Service-account token (`automountServiceAccountToken:
false`) and without Service links.

These manifests are **documentation**. Another component (device-controller's
Desktop feature) renders the real ones, and deployments pin the image by digest
rather than the `:main` tag used in the examples.

## The council image

`make image-council` builds a second image from the same Dockerfile,
`ghcr.io/teknoir/teknoir-desktop:dev-council`, extending the `desktop` stage
(`FROM desktop AS council`) with the TeknoirBot **council** tools. Its default
entrypoint is `tnctl council serve` (which drives **OpenCode** as its Coder) for
the legacy two-pod layout, and in shared-desktop workstation mode the same image
runs both containers of one pod: the desktop container runs `desktop-entrypoint`
as uid 1000 (`DESKTOP_DESK_AGENT=1`) and the council container runs `tnctl
council serve` as uid 1001. Plain `desktop` (`make image`) stays multi-arch
(amd64 and arm64) and unchanged; `council` is **amd64 only**, because the
OpenCode, `kubectl` and `buildctl` binaries it carries are.

It contains no Claude Code. The council stage adds checksum-pinned: OpenCode
2.2.7 (the `linux-x64-baseline` build, which the bots' VMs need for their lack
of AVX2), `kubectl` 1.34.13 and `buildctl` 0.25.1 (the bot's own `buildkitd`
version). `tnctl` is built from the `teknoir/cli` commit `TNCTL_REF`, with
Go 1.27.4. In addition to the desktop stage's Xvnc/XFCE/Chromium stack, it adds
`git`, `curl`, `jq`, `ripgrep`, `ca-certificates`, `python3`, `python3-venv`,
`python3-pip`, `python3-paho-mqtt`, `mosquitto-clients`, `openssh-client`,
`less`, `procps`, `wmctrl`, `xclip`, `x11-utils`, `file`, `xz-utils`, `bzip2`,
`unzip`, and `patch` (plus the pinned Ansible venv below).

- **Shared-desktop workstation support** adds uid 1001 (`council`, group 1000),
  `/home/linuxbrew` and `/run/teknoir-council`, `/etc/profile.d/teknoir.sh`
  (unified user/Homebrew/language-tool `PATH`), `/etc/teknoir/kubeconfig`
  (in-cluster kubeconfig targeting the `apps` namespace),
  `/usr/local/bin/teknoir-brew-setup` (rootless Homebrew bootstrap),
  `/etc/chromium/policies/managed/teknoir-shared.json` (`RestoreOnStartup: 1`),
  login-shell `xfce4-terminal`, `/etc/ssh/ssh_config.d/50-teknoir-home.conf`
  (so legacy uid 1000 `HOME=/work/home` keeps using `${HOME}/.ssh`), and
  relay-backed `opencode-<level>-shared.json` configs pointing at
  `{env:TEKNOIRBOT_RELAY}/v1/model/v1` with `{env:TEKNOIRBOT_TASK_TOKEN}`.

- **OpenCode's configuration** is `/etc/teknoirbot/opencode.json`, root-owned
  and mode 0644, so the container user can read it but not change the provider
  it points at or the permissions: the provider is the platform's model proxy
  (`{env:TEKNOIRBOT_API}/model/v1`, the key read from
  `{file:/run/teknoirbot/key}`), sharing and updates are off, and the model's
  effort variants are `low`, `medium` and `high`. There is one more file per
  level of the bot's rights, `opencode-none.json`, `-read.json`, `-creator.json`
  and `-creator-device.json`, identical except for `skills.paths` (the kit of
  that level, below). The daemon picks one with
  `OPENCODE_CONFIG=/etc/teknoirbot/opencode-<level>.json`; `opencode.json`
  itself, the fallback when a level's file is missing, names the `read` kit, the
  safest level that still has guides.
- **The kit** is installed in two forms, all root-owned, with `tnctl agent
  install --agent opencode --managed DIR --audience A`, and each checked with
  `tnctl agent list ... --check`. `/etc/teknoirbot/kit` is **raw**
  (`--audience raw`), every audience block still in the guides: the council
  daemon renders the guides itself for the person it talks to in that turn, so
  it needs them all. The Coder reads the skills from disk and cannot render, so
  it gets one kit already rendered per level, `/etc/teknoirbot/kit-none`,
  `kit-read`, `kit-creator` and `kit-creator-device` (audiences `bot-none`,
  `bot-read`, `bot-creator`, `bot-creator-device`), and each level's config
  names its own. The build checks that the rendered kits hold no `<!-- for:`
  audience tag and the raw one does.
- **Ansible** (`ansible-core` 2.18.20) is in the venv `/opt/ansible`, installed
  from `build/ansible-requirements.txt` with `--require-hashes --no-deps`, so
  every package is pinned by sha256 and pip resolves nothing; `ansible`,
  `ansible-playbook`, `ansible-inventory`, `ansible-config` and
  `ansible-galaxy` are linked into `/usr/local/bin`. It is there for a bot that
  acts as its creator: `tnctl ansible` and `ansible-playbook` run against the
  creator's devices over ssh (`openssh-client`; `tnctl exec` and `logs` use the
  same ssh). Ansible's state goes to the work volume (`ANSIBLE_HOME=
  /work/home/.ansible`) and `/tmp`, never under `/opt/ansible`, and host keys
  are checked. To bump it, regenerate the requirements file (the recipe is at
  its top) and `ANSIBLE_CORE_VERSION` in the Dockerfile.
- **The entrypoint** is `/usr/bin/tini -- tnctl council serve --work-dir
  /work`, as uid/gid 1000 with `HOME` and the XDG directories under `/work`
  (`/work/home`), the volume the pod mounts.

`TNCTL_REF` has no default in the Makefile and must name a `teknoir/cli` commit
with `tnctl council serve`; the Dockerfile's default ref predates it, so a
plain `docker buildx build --target council` fails at the kit step by design.

```sh
make image-council TNCTL_REF=<40-hex commit>
```

## Build and test

```sh
make test          # bash test/run.sh: the whole suite
make lint          # shellcheck + hadolint
make theme         # regenerate the xfwm4 theme from tools/gen-xfwm4-theme.py
make theme-check   # verify the committed xfwm4 theme matches the generator
make host-bundle   # host-mode bundle for ansible: make host-bundle OUT=<ansible>/playbooks/files/teknoir-desktop
make image         # docker buildx build --target desktop --platform linux/amd64,linux/arm64
make image-council # the council image, amd64: make image-council TNCTL_REF=<commit>
```

The test suite needs no docker and no root. It runs `shellcheck -x` over every
script, `hadolint` over the Dockerfile, validates the Chromium policy JSON and
the xfconf XML, compares the entrypoint's
`DESKTOP_DRY_RUN=1` output against the
vectors in `test/vectors/` (the defaults of both modes, overrides, and the
validation errors with their exit codes), checks the `DESKTOP_NOTICE` rules and
the `notice.json` file it writes, runs `desktop-browser` with stub
`chromium`/`unshare`/`pgrep` binaries to check the argv it gets, when its
Singleton files are removed and that it seeds only a new profile, checks the
`index.html` redirect logic and
`teknoir-notice.js` against a stand-in page with `node`, and runs
`desktop-healthcheck` against a stand-in RFB server and a
stand-in web server, including a server that refuses the connection the way a
blacklisted Xvnc does. The theme has its own checks: the theme XML, the GTK
theme (with the optional GTK parse when GTK3 and python-gi are installed), the
GTK settings, the fonts, the Dockerfile's theme packages, the palette and the
contrast pairs; the generated xfwm4 theme and its generator, the panel, the
terminal and the backdrop, and the migration of a persistent home (fixture
homes, and that the entrypoint calls it before Xvnc in virtual mode only); and
the noVNC stylesheet and the notice theme. The host side has its own: the
session script runs with stub tools to check the `TEKNOIR_DESKTOP_THEME`
switch (the session's environment, the migration's order, and every refusal),
and `make host-bundle`'s tool builds offline from fake fonts (layout, modes,
checksums, determinism, and that it refuses a wrong pin or a foreign
directory). It
checks the council image the same way, without
docker: that the old agent image is gone, the stage and its parent, the
OpenCode pin, the entrypoint, user and environment, every rule of
`opencode.json`, and that `make image-council` refuses anything but a full
`teknoir/cli` commit.

The image is multi-arch (`linux/amd64`, `linux/arm64`). It is built only from
Debian packages plus noarch, checksum-pinned downloads (the noVNC tarball and
the two fonts), so there is no per-architecture download.

## Licences

| Component | Licence |
|---|---|
| noVNC 1.7.0 | MPL-2.0 |
| TigerVNC (Xvnc) | GPL-2.0 |
| websockify | LGPL-3.0 |
| Hanken Grotesk | OFL-1.1 (licence in `/usr/local/share/fonts/teknoir/HankenGrotesk-OFL.txt` and `/opt/novnc/app/styles/HankenGrotesk-OFL.txt`) |
| JetBrains Mono | OFL-1.1 (licence in `/usr/local/share/fonts/teknoir/JetBrainsMono-OFL.txt`) |
| Teknoir mark (`teknoir-mark.svg`) | Teknoir trademark |
| this repository | Apache-2.0 (see `LICENSE`) |
