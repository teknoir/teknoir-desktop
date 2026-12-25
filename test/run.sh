#!/usr/bin/env bash
#
# teknoir-desktop test suite.
#
# Needs no docker and no root: it checks the scripts, the Dockerfile, the
# config files, the manifests, the entrypoint's dry-run output and the health
# probe against stand-in servers. Run it with:
#
#   bash test/run.sh
#
# Prints "PASS <name>" / "FAIL <name>" per test and a summary; exits non-zero
# if anything failed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

# Under a coding agent (CLAUDECODE, AI_AGENT unless 0/false/no/off, Codex) the
# suite prints only failures, skips and the totals; the full output goes to the
# git-ignored .test-logs/. Humans and CI keep the full output.
is_agent() {
  case "${AI_AGENT:-}" in 0 | false | no | off) return 1 ;; "") ;; *) return 0 ;; esac
  [ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_SANDBOX:-}" ]
}
if [ -z "${TEST_RUN_FULL:-}" ] && is_agent; then
  mkdir -p .test-logs
  log=".test-logs/test-$(date +%Y%m%d-%H%M%S).log"
  TEST_RUN_FULL=1 NO_COLOR=1 bash "$ROOT/test/run.sh" "$@" >"$log" 2>&1
  rc=$?
  grep -v -e '^PASS ' -e '^$' "$log"
  echo "exit=$rc full log: $log"
  exit "$rc"
fi

ENTRYPOINT="rootfs/usr/local/bin/desktop-entrypoint"
BROWSER="rootfs/usr/local/bin/desktop-browser"
HEALTHCHECK="rootfs/usr/local/bin/desktop-healthcheck"
MIGRATE="rootfs/usr/local/bin/desktop-theme-migrate"
INDEX="rootfs/opt/novnc-extra/index.html"
NOTICE_JS="rootfs/opt/novnc-extra/teknoir-notice.js"
NOVNC_CSS="rootfs/opt/novnc-extra/teknoir.css"
GTK_THEME_DIR="rootfs/usr/share/themes/Teknoir"
GTK_CSS="$GTK_THEME_DIR/gtk-3.0/gtk.css"
GTK3_INI="rootfs/etc/gtk-3.0/settings.ini"
XS_SETTINGS="rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml"
FONTS_CONF="rootfs/etc/fonts/local.conf"
TEKNOIR_MARK="rootfs/usr/share/teknoir/teknoir-mark.svg"
XFWM4_DIR="$GTK_THEME_DIR/xfwm4"
XFWM4_XML="rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml"
PANEL_DEFAULT="rootfs/etc/xdg/xfce4/panel/default.xml"
TERMINAL_XML="rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-terminal.xml"
DESKTOP_XML="rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/teknoir-desktop-test.XXXXXX")"
# Background servers the health-probe tests start.
HTTP_PID=""
RFB_PID=""
BAD_HTTP_PID=""
BAD_RFB_PID=""
REFUSE_PID=""
REFUSE_HTTP_PID=""

cleanup() {
  local pid
  for pid in "$HTTP_PID" "$RFB_PID" "$BAD_HTTP_PID" "$BAD_RFB_PID" \
    "$REFUSE_PID" "$REFUSE_HTTP_PID"; do
    if [ -n "$pid" ]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

# The browser wrapper asks df how big /dev/shm is and only then passes
# --disable-dev-shm-usage. Stubbing df keeps the dry-run vectors the same on
# every machine (a container often has a 64 MiB /dev/shm); a second, small
# stub tests the flag itself.
mkdir -p "$TMP/bin" "$TMP/bin-smallshm"
printf '#!/bin/sh\necho " 1K-blocks"\necho " 2097152"\n' >"$TMP/bin/df"
printf '#!/bin/sh\necho " 1K-blocks"\necho " 65536"\n' >"$TMP/bin-smallshm/df"
chmod 0755 "$TMP/bin/df" "$TMP/bin-smallshm/df"
TEST_PATH="$TMP/bin:/usr/local/bin:/usr/bin:/bin"
SMALLSHM_PATH="$TMP/bin-smallshm:$TEST_PATH"

passed=0
failed=0
skipped=0

pass() {
  printf 'PASS %s\n' "$1"
  passed=$((passed + 1))
}

fail() {
  printf 'FAIL %s\n' "$1"
  if [ $# -gt 1 ]; then
    printf '     %s\n' "$2"
  fi
  failed=$((failed + 1))
}

skip() {
  printf 'SKIP %s: %s\n' "$1" "$2"
  skipped=$((skipped + 1))
}

# --- shellcheck -------------------------------------------------------------

test_shellcheck() {
  if ! command -v shellcheck >/dev/null 2>&1; then
    skip shellcheck "shellcheck is not on PATH"
    return
  fi

  # The same set the brief's command names, globs included: host/ also holds a
  # systemd unit, which carries a "shellcheck disable=all" comment of its own.
  local scripts=() f
  for f in rootfs/usr/local/bin/* rootfs-council/usr/local/bin/* rootfs-council/etc/profile.d/*.sh host/* test/*.sh; do
    [ -f "$f" ] && scripts+=("$f")
  done

  if shellcheck -x "${scripts[@]}" >"$TMP/shellcheck.out" 2>&1; then
    pass shellcheck
  else
    fail shellcheck "$(head -40 "$TMP/shellcheck.out" | tr '\n' '|')"
  fi
}

# --- hadolint ---------------------------------------------------------------

test_hadolint() {
  if ! command -v hadolint >/dev/null 2>&1; then
    skip hadolint "hadolint is not on PATH"
    return
  fi

  if hadolint Dockerfile >"$TMP/hadolint.out" 2>&1; then
    pass hadolint
  else
    fail hadolint "$(head -20 "$TMP/hadolint.out" | tr '\n' '|')"
  fi
}

# --- config file syntax -----------------------------------------------------

test_chromium_policy_json() {
  if python3 -I -c '
import json, sys
with open("rootfs/etc/chromium/policies/managed/teknoir.json", encoding="utf-8") as fh:
    data = json.load(fh)
if not isinstance(data, dict) or not data:
    sys.exit("the policy is not a non-empty JSON object")
if data.get("CommandLineFlagSecurityWarningsEnabled") is not False:
    sys.exit("CommandLineFlagSecurityWarningsEnabled is not false")
' >"$TMP/json.out" 2>&1; then
    pass chromium-policy-json
  else
    fail chromium-policy-json "$(tr '\n' '|' <"$TMP/json.out")"
  fi
}

test_xfconf_xml() {
  if python3 -I -c '
import glob, sys
from xml.dom import minidom

files = sorted(glob.glob("rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/*.xml")
               + glob.glob("rootfs/etc/xdg/xfce4/panel/*.xml"))
if not files:
    sys.exit("no xfconf files found")
for path in files:
    try:
        minidom.parse(path)
    except Exception as exc:  # noqa: BLE001 - report any parse failure
        sys.exit("%s: %s" % (path, exc))
' >"$TMP/xml.out" 2>&1; then
    pass xfconf-xml
  else
    fail xfconf-xml "$(tr '\n' '|' <"$TMP/xml.out")"
  fi
}

# --- the theme ---------------------------------------------------------------
#
# Steps 1 and 2 of the Teknoir theme: the GTK3 theme, the GTK settings files,
# the xsettings channel, the fonts and the logo, then the generated xfwm4
# theme, the panel layout, the terminal palette, the backdrop and the window
# manager's channel. The browser side (the noVNC CSS and the notice banner)
# comes in step 3; the palette test already carries the colours those steps
# need, and gathers the files they paint by appending their paths to its list.

# The only colours a Teknoir desktop may paint, from the dark tokens of
# Backstage nextgen (plugins/backstage-plugin-teknoir-fleet/src/theme/tokens.css
# in github.com/teknoir/backstage), the brand and layer colours, and what the
# desktop derives from them. theme_palette_scan FILE... reads CSS and SVG
# files (comments included, and stripped: a comment may quote another
# program's colours) and exits non-zero on any #hex or rgba() outside the set.
# Hex is compared case-insensitively, and #ABC counts as #AABBCC.
theme_palette_scan() {
  python3 -I - "$@" >"$TMP/theme-palette.out" 2>&1 <<'PY'
import re
import sys

TOKENS = [
    "#000000",  # bg
    "#141414",  # surface
    "#1C1C1C",  # surface-2
    "#171717",  # pop
    "#2A2A2A",  # line
    "#3D3D3D",  # line-2
    "#F2F1EE",  # text
    "#C7C5BF",  # text-2
    "#8C8C8C",  # muted
    "#3B61BF",  # accent
    "#8CA7F2",  # accent-ink
    "#9DB4F7",  # focus
    "#2BC966",  # ok
    "#F5B02E",  # warn
    "#FA5A5A",  # crit
    "#FFFFFF",  # on-accent
    "#0D0D0D",  # dim-fill
    "#E0DED9",  # wordmark
    "#E0AD1B", "#ED6D36", "#3B61BF", "#9B357D",  # brand
    "#C25BA6", "#6F90EA", "#2BB8C4",  # layer: type, fleet, override
    "#426DD6",  # accent hover, accent at brightness 1.12
    # The terminal's brights (step 2): each base colour mixed 30% toward
    # white. They are allowed from here so that step need not touch this list.
    "#FC8C8C", "#6BD994", "#F8C86D", "#9AB1F0", "#D48CC1", "#6BCDD6",
]
ALLOWED = {c.upper() for c in TOKENS}

# rgba() may only mix the accent (selection fills) and black (shadows), with
# any alpha.
RGBA = {(59, 97, 191), (0, 0, 0)}


def full(value):
    """#ABC and #AABBCC compare as #AABBCC; an 8-digit value keeps its alpha."""
    digits = value[1:]
    if len(digits) == 3:
        digits = "".join(ch * 2 for ch in digits)
    return "#" + digits.upper()


problems = []
hex_re = re.compile(
    r"(?<![0-9A-Za-z_#])#([0-9A-Fa-f]{8}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{3})(?![0-9A-Za-z_])")
rgba_re = re.compile(r"rgba\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*([0-9.]+)\s*\)")

for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    for value in hex_re.findall(text):
        if full("#" + value) not in ALLOWED:
            problems.append("%s: #%s" % (path, value))
    for r, g, b, _alpha in rgba_re.findall(text):
        if (int(r), int(g), int(b)) not in RGBA:
            problems.append("%s: rgba(%s,%s,%s,...)" % (path, r, g, b))
    # An rgba() the expression above does not read (odd spacing, a different
    # form) would otherwise pass unseen.
    if "rgba(" in rgba_re.sub("", text):
        problems.append("%s: an rgba() this test cannot read" % path)

if problems:
    sys.exit("; ".join(problems[:10]))
PY
}

# local.conf and the logo parse; the logo is the four brand paths in a 20x20
# box, so the panel, the noVNC page (step 3) and any rasteriser agree.
test_theme_xml() {
  if python3 -I - "$FONTS_CONF" "$TEKNOIR_MARK" >"$TMP/theme-xml.out" 2>&1 <<'PY'
import sys
import xml.etree.ElementTree as ET

BRAND = ["#E0AD1B", "#ED6D36", "#3B61BF", "#9B357D"]
SVG = "{http://www.w3.org/2000/svg}"

fonts_conf, mark = sys.argv[1], sys.argv[2]

# local.conf carries a DOCTYPE with a system identifier; ElementTree parses
# it and fetches nothing.
for path in (fonts_conf, mark):
    try:
        ET.parse(path)
    except ET.ParseError as exc:
        sys.exit("%s: not well-formed XML: %s" % (path, exc))

root = ET.parse(mark).getroot()
if root.tag != SVG + "svg":
    sys.exit("%s: root element is %r, not <svg>" % (mark, root.tag))
if root.get("viewBox") != "0 0 20 20":
    sys.exit("%s: viewBox is %r, not '0 0 20 20'" % (mark, root.get("viewBox")))

paths = [el for el in root.iter() if el.tag == SVG + "path"]
if len(paths) != 4:
    sys.exit("%s: %d <path> elements, want 4" % (mark, len(paths)))
fills = [(p.get("fill") or "").upper() for p in paths]
if fills != BRAND:
    sys.exit("%s: fills are %r, want %r" % (mark, fills, BRAND))
PY
  then
    pass theme-xml
  else
    fail theme-xml "$(tr '\n' '|' <"$TMP/theme-xml.out")"
  fi
}

# The GTK3 theme: index.theme names it, gtk.css imports Adwaita-dark first,
# keeps its braces, carries the rules the desktop needs, and paints nothing
# Adwaita's gradients, transitions or animations back on.
test_gtk_theme() {
  if python3 -I - "$GTK_THEME_DIR" "$GTK_CSS" >"$TMP/gtk-theme.out" 2>&1 <<'PY'
import re
import sys

IMPORT = '@import url("resource:///org/gtk/libgtk/theme/Adwaita/gtk-contained-dark.css");'
SELECTORS = [
    "window", ".background:backdrop", "headerbar", "menu", "menuitem:hover",
    "popover", "tooltip", "entry:focus", "button.suggested-action",
    "scrollbar slider", "selection", "treeview.view",
    "notebook > header > tabs > tab:checked", ".xfce4-panel.background",
]
INDEX = {
    "GtkTheme": "Teknoir",
    "MetacityTheme": "Teknoir",
    "IconTheme": "Adwaita",
    "CursorTheme": "Adwaita",
}

theme_dir, css_path = sys.argv[1], sys.argv[2]
problems = []

index = {}
with open(theme_dir + "/index.theme", encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if not line or line.startswith(("[", "#")):
            continue
        key, sep, value = line.partition("=")
        if sep:
            index[key.strip()] = value.strip()
for key, want in INDEX.items():
    if index.get(key) != want:
        problems.append("index.theme %s is %r, want %r" % (key, index.get(key), want))

with open(css_path, encoding="utf-8") as fh:
    source = fh.read()
# Comments explain other programs' colours and mention transitions; only what
# the theme itself contains counts.
css = re.sub(r"/\*.*?\*/", "", source, flags=re.S)

lines = [line.strip() for line in css.splitlines() if line.strip()]
if not lines or lines[0] != IMPORT:
    problems.append("the first statement is %r" % (lines[0] if lines else "nothing",))

if css.count("{") != css.count("}"):
    problems.append("braces do not balance (%d {, %d })" % (css.count("{"), css.count("}")))

for selector in SELECTORS:
    if selector not in css:
        problems.append("no rule for %r" % selector)
if "inset 0 -1px 0 0 #2A2A2A" not in css:
    problems.append("no 1px line under the panel")
for banned in ("gradient(", "transition", "animation"):
    if banned in css:
        problems.append("contains %r" % banned)

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass gtk-theme
  else
    fail gtk-theme "$(tr '\n' '|' <"$TMP/gtk-theme.out")"
    return
  fi

  # The real parser, when GTK3 and python3-gi are here (they are not on the
  # dev host, so this usually skips). The provider resolves Adwaita through
  # the library, but it is an X client, so it needs a display.
  if ! python3 -I -c 'import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
    skip gtk-theme-parse "python3-gi with Gtk 3 is not installed"
    return
  fi
  python3 -I - "$GTK_CSS" >"$TMP/gtk-parse.out" 2>&1 <<'PY'
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gio, Gtk

ok = Gtk.init_check()
if isinstance(ok, tuple):  # newer pygobject returns (ok, argv)
    ok = ok[0]
if not ok:
    sys.exit(77)

errors = []


def on_error(provider, section, error):
    line = "?"
    if section is not None:
        # GTK3's CssSection has get_start_line(), not GTK4's get_start_location().
        line = str(section.get_start_line() + 1)
    errors.append("line %s: %s" % (line, error.message))


provider = Gtk.CssProvider()
provider.connect("parsing-error", on_error)
try:
    provider.load_from_file(Gio.File.new_for_path(sys.argv[1]))
except Exception as exc:  # noqa: BLE001 - any load failure is a failure
    sys.exit("GTK could not load the file: %s" % exc)
if errors:
    sys.exit("GTK rejected %d rule(s): %s" % (len(errors), "; ".join(errors[:5])))
PY
  local rc=$?
  case "$rc" in
    0) pass gtk-theme-parse ;;
    77) skip gtk-theme-parse "no X display for Gtk.init_check" ;;
    *) fail gtk-theme-parse "$(tr '\n' '|' <"$TMP/gtk-parse.out")" ;;
  esac
}

# The fallback settings file, xsettings.xml and the Xft values name the same
# theme, icons, cursor and fonts, so a program gets the same look whichever
# of them answers. There is one fallback (GTK3): the image has no GTK2 and no
# GTK4 library, because Chromium is the only program that would use them and
# in trixie it links GTK3.
test_gtk_settings() {
  if python3 -I - "$GTK3_INI" "$XS_SETTINGS" "$GTK_THEME_DIR" >"$TMP/gtk-settings.out" 2>&1 <<'PY'
import sys
import xml.etree.ElementTree as ET

gtk3_ini, xsettings, theme_dir = sys.argv[1:]


def read_ini(path):
    values = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith(("#", "[")):
                continue
            key, sep, value = line.partition("=")
            if sep:
                values[key.strip()] = value.strip()
    return values


def read_channel(path):
    """Every xsettings property as {"/Group/Name": value}; empty groups are
    the groups themselves and are descended into."""
    values = {}

    def walk(node, prefix):
        for prop in node.findall("property"):
            name = prefix + "/" + prop.get("name", "")
            if prop.get("type") == "empty":
                walk(prop, name)
            else:
                values[name] = prop.get("value")

    walk(ET.parse(path).getroot(), "")
    return values


g3 = read_ini(gtk3_ini)
xs = read_channel(xsettings)
index = read_ini(theme_dir + "/index.theme")
problems = []


def want(values, key, expected, label):
    if values.get(key) != expected:
        problems.append("%s %s is %r, want %r" % (label, key, values.get(key), expected))


want(g3, "gtk-theme-name", "Teknoir", "gtk-3.0")
want(xs, "/Net/ThemeName", "Teknoir", "xsettings")
want(g3, "gtk-icon-theme-name", "Adwaita", "gtk-3.0")
want(xs, "/Net/IconThemeName", "Adwaita", "xsettings")
want(g3, "gtk-cursor-theme-name", "Adwaita", "gtk-3.0")
want(xs, "/Gtk/CursorThemeName", "Adwaita", "xsettings")
want(xs, "/Gtk/CursorThemeSize", "24", "xsettings")
want(g3, "gtk-font-name", "Hanken Grotesk 10", "gtk-3.0")
want(xs, "/Gtk/FontName", "Hanken Grotesk 10", "xsettings")
want(xs, "/Gtk/MonospaceFontName", "JetBrains Mono 10", "xsettings")
want(g3, "gtk-application-prefer-dark-theme", "true", "gtk-3.0")
want(g3, "gtk-enable-animations", "false", "gtk-3.0")
want(xs, "/Gtk/EnableAnimations", "false", "xsettings")
want(g3, "gtk-xft-antialias", "1", "gtk-3.0")
want(g3, "gtk-xft-hinting", "1", "gtk-3.0")
want(g3, "gtk-xft-hintstyle", "hintslight", "gtk-3.0")
want(g3, "gtk-xft-rgba", "none", "gtk-3.0")
want(xs, "/Xft/Antialias", "1", "xsettings")
want(xs, "/Xft/Hinting", "1", "xsettings")
want(xs, "/Xft/HintStyle", "hintslight", "xsettings")
want(xs, "/Xft/RGBA", "none", "xsettings")
want(xs, "/Xft/Lcdfilter", "lcddefault", "xsettings")
want(xs, "/Xft/DPI", "96", "xsettings")
want(xs, "/Gtk/DialogsUseHeader", "false", "xsettings")
want(g3, "gtk-cursor-theme-size", "24", "gtk-3.0")
# The decoration layout is the window buttons' order in a headerbar, so it is
# one fact with index.theme's ButtonLayout and xfwm4's |HMC: read one, read
# them all.
want(xs, "/Gtk/DecorationLayout", index.get("ButtonLayout"), "xsettings")
# Keys outside the theme keep Debian's stock values: the double-click window
# is still 400 ms (250 splits double-clicks over VNC jitter), and a title-bar
# middle click still lowers the window.
want(xs, "/Net/DoubleClickTime", "400", "xsettings")
want(xs, "/Gtk/TitlebarMiddleClick", "lower", "xsettings")

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass gtk-settings
  else
    fail gtk-settings "$(tr '\n' '|' <"$TMP/gtk-settings.out")"
  fi
}

# The fonts: fontconfig prefers them, and the Dockerfile pins and installs
# them inside the desktop stage, before rootfs/ lands on top.
test_fonts() {
  if python3 -I - "$FONTS_CONF" Dockerfile >"$TMP/fonts.out" 2>&1 <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

PREFER = {
    "sans-serif": "Hanken Grotesk",
    "system-ui": "Hanken Grotesk",
    "monospace": "JetBrains Mono",
}
FONT_FILES = [
    "/tmp/fonts/HankenGrotesk-VF.ttf",
    "/tmp/fonts/HankenGrotesk-OFL.txt",
    "/tmp/fonts/JetBrainsMono-VF.ttf",
    "/tmp/fonts/JetBrainsMono-OFL.txt",
]

conf_path, dockerfile = sys.argv[1:]
problems = []

root = ET.parse(conf_path).getroot()
found = {}
for alias in root.findall("alias"):
    family = alias.findtext("family")
    if family in PREFER:
        found[family] = [p.text for p in alias.findall("prefer/family")]
for family, font in PREFER.items():
    if font not in found.get(family, []):
        problems.append("%s: %s prefers %r, want %s" % (
            conf_path, family, found.get(family), font))

with open(dockerfile, encoding="utf-8") as fh:
    text = fh.read()


def at(pattern):
    match = re.search(pattern, text, re.M)
    return match.start() if match else -1


if at(r"^ARG GOOGLE_FONTS_COMMIT=[0-9a-f]{40}$") < 0:
    problems.append("no 40-hex ARG GOOGLE_FONTS_COMMIT")
for name in ("HANKEN_GROTESK_SHA256", "HANKEN_GROTESK_OFL_SHA256",
             "JETBRAINS_MONO_SHA256", "JETBRAINS_MONO_OFL_SHA256"):
    if at(r"^ARG %s=[0-9a-f]{64}$" % name) < 0:
        problems.append("no 64-hex ARG %s" % name)
for path in FONT_FILES:
    add = (r"^ADD https://raw\.githubusercontent\.com/google/fonts/"
           r"\$\{GOOGLE_FONTS_COMMIT\}/\S+ %s$" % re.escape(path))
    if at(add) < 0:
        problems.append("no ADD of google/fonts to %s" % path)

run = re.search(r"^RUN printf .*?(?=\n\n)", text, re.M | re.S)
if not run:
    problems.append("no font install RUN")
else:
    body = run.group(0)
    for path in FONT_FILES:
        if path not in body:
            problems.append("the font RUN does not name %s" % path)
    for needle in (
            "sha256sum -c",
            "install -d -m 0755 /usr/local/share/fonts/teknoir",
            "install -m 0644",
            "fc-cache -f /usr/local/share/fonts",
            "fc-list > /tmp/fc-list.txt",
            "grep -qF 'HankenGrotesk-VF.ttf: Hanken Grotesk' /tmp/fc-list.txt",
            "grep -qF 'JetBrainsMono-VF.ttf: JetBrains Mono' /tmp/fc-list.txt",
            "rm -f /tmp/fc-list.txt"):
        if needle not in body:
            problems.append("the font RUN lacks %r" % needle)
    # grep -q closes the pipe at its first match; under pipefail the writer's
    # SIGPIPE (141) then fails the build. That broke CI once.
    if re.search(r"\|\s*grep -q", body):
        problems.append("the font RUN pipes into grep -q (SIGPIPE under pipefail)")
    copy = at(r"^COPY rootfs/ /$")
    if copy < 0:
        problems.append("no COPY rootfs/ /")
    elif run.start() > copy:
        problems.append("the fonts are installed after COPY rootfs/ /")
    tnctl = at(r"^FROM .* AS tnctl$")
    if tnctl >= 0 and run.start() > tnctl:
        problems.append("the fonts are installed outside the desktop stage")

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass fonts
  else
    fail fonts "$(tr '\n' '|' <"$TMP/fonts.out")"
  fi
}

# The desktop image can draw SVG (for the panel logo) and carries no icon
# theme but Adwaita; rootfs/ lands after the packages, so xsettings.xml
# replaces Debian's.
test_dockerfile_theme_packages() {
  if python3 -I - Dockerfile >"$TMP/dockerfile-theme.out" 2>&1 <<'PY'
import re
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    text = fh.read()

problems = []

desktop = text.find(" AS desktop\n")
tnctl = text.find(" AS tnctl\n")
if desktop < 0 or tnctl < 0 or tnctl < desktop:
    sys.exit("the desktop stage, or its end, is not there")
stage = text[desktop:tnctl]

install = stage.find("apt-get install -y --no-install-recommends")
lists = stage.find("rm -rf /var/lib/apt/lists/*")
librsvg = re.search(r"^ +librsvg2-common \\$", stage, re.M)
if install < 0 or lists < 0:
    problems.append("no desktop apt-get RUN found")
elif not librsvg:
    problems.append("librsvg2-common is not in the desktop apt list")
elif not install < librsvg.start() < lists:
    problems.append("librsvg2-common is not in the apt-get install list")

if "grep -q 'image/svg' /usr/lib/*/gdk-pixbuf-2.0/2.10.0/loaders.cache" not in text:
    problems.append("no gdk-pixbuf svg loader guard")

lowered = text.lower()
for banned in ("papirus", "elementary", "gnome-themes"):
    if banned in lowered:
        problems.append("the Dockerfile names %s" % banned)

copy = text.find("COPY rootfs/ /")
lists_all = text.find("rm -rf /var/lib/apt/lists/*")
if copy < 0:
    problems.append("no COPY rootfs/ /")
elif copy < lists_all:
    problems.append("COPY rootfs/ / comes before the desktop packages, so "
                    "xsettings.xml cannot replace Debian's")

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass dockerfile-theme-packages
  else
    fail dockerfile-theme-packages "$(tr '\n' '|' <"$TMP/dockerfile-theme.out")"
  fi
}

# Every colour the theme paints is a Teknoir token. Step 3 appends its files
# (the noVNC CSS and the notice script) to this list.
test_theme_palette() {
  local files=("$GTK_CSS" "$TEKNOIR_MARK" "$XFWM4_DIR/themerc"
    "$PANEL_DEFAULT" "$TERMINAL_XML" "$DESKTOP_XML" "$NOVNC_CSS" "$NOTICE_JS"
    "$INDEX")
  local xpm
  for xpm in "$XFWM4_DIR"/*.xpm; do
    files+=("$xpm")
  done
  if theme_palette_scan "${files[@]}"; then
    pass theme-palette
  else
    fail theme-palette "$(tr '\n' '|' <"$TMP/theme-palette.out")"
  fi
}

# The window manager's theme. It is generated, so the first test compares the
# committed files with the generator byte for byte, and the second reads the
# files as xfwm4 would: a genuine XPM3 parse, every symbolic colour named
# among xfwm4's 24 keys with a literal that is its themerc value, and the
# xfconf channel agreeing with themerc on layout and type.
test_xfwm4_theme() {
  if python3 -I tools/gen-xfwm4-theme.py --check "$XFWM4_DIR" \
    >"$TMP/xfwm4-generated.out" 2>&1; then
    pass xfwm4-theme-generated
  else
    fail xfwm4-theme-generated "$(tr '\n' '|' <"$TMP/xfwm4-generated.out")"
  fi

  # --out must clear stale files. A file an earlier theme left in the output
  # directory would otherwise stay there for ever: --check reports it as
  # "extra", and `make theme` could never fix that. The generator removes it,
  # says which, and the result then checks clean.
  local gen_tmp gen_out
  gen_tmp="$(mktemp -d "${TMPDIR:-/var/tmp}/teknoir-xfwm4-out.XXXXXX")"
  gen_out="$gen_tmp/theme"
  mkdir -p "$gen_out"
  cp "$XFWM4_DIR"/* "$gen_out"/
  printf 'stale\n' >"$gen_out/old-title.xpm"
  local gen_problems=""
  if python3 -I tools/gen-xfwm4-theme.py --out "$gen_out" >"$TMP/xfwm4-out.out" 2>&1 &&
    [ ! -e "$gen_out/old-title.xpm" ] &&
    grep -qx "removed old-title.xpm" "$TMP/xfwm4-out.out" &&
    python3 -I tools/gen-xfwm4-theme.py --check "$gen_out" >>"$TMP/xfwm4-out.out" 2>&1; then
    :
  else
    gen_problems+="$(tr '\n' '|' <"$TMP/xfwm4-out.out"); "
  fi
  rm -rf "$gen_tmp"

  # And the other half: --out owns its directory, so it must refuse one that
  # holds somebody else's files instead of deleting them. `--out .` on the
  # repository root once removed the Dockerfile and the Makefile, because
  # anything outside the theme counted as stale. Exit 2, the names in the
  # message, and every file - the stranger's and the theme's - exactly as it
  # was.
  gen_tmp="$(mktemp -d "${TMPDIR:-/var/tmp}/teknoir-xfwm4-foreign.XXXXXX")"
  gen_out="$gen_tmp/theme"
  mkdir -p "$gen_out"
  cp "$XFWM4_DIR"/* "$gen_out"/
  printf 'my notes\n' >"$gen_out/notes.txt"
  printf 'stale\n' >"$gen_out/old-title.xpm"
  cp -a "$gen_out" "$gen_tmp/before"
  local rc
  python3 -I tools/gen-xfwm4-theme.py --out "$gen_out" >"$TMP/xfwm4-foreign.out" 2>&1
  rc=$?
  if [ "$rc" = 2 ] &&
    grep -qxF "refusing to write into $gen_out: it holds files the generator does not own: notes.txt" "$TMP/xfwm4-foreign.out" &&
    diff -r "$gen_tmp/before" "$gen_out" >>"$TMP/xfwm4-foreign.out" 2>&1; then
    :
  else
    gen_problems+="exit $rc: $(tr '\n' '|' <"$TMP/xfwm4-foreign.out"); "
  fi
  rm -rf "$gen_tmp"

  if [ -z "$gen_problems" ]; then
    pass xfwm4-theme-out
  else
    fail xfwm4-theme-out "$gen_problems"
  fi

  if python3 -I - "$XFWM4_DIR" "$XFWM4_XML" >"$TMP/xfwm4-theme.out" 2>&1 <<'PY'
import os
import re
import sys
import xml.etree.ElementTree as ET

theme_dir, xfwm_xml = sys.argv[1], sys.argv[2]

STATES = ("active", "inactive")
BUTTON_STATES = ("active", "inactive", "prelight", "pressed")
KINDS = ("close", "maximize", "hide", "maximize-toggled")
EDGES = ("left", "right", "bottom", "bottom-left", "bottom-right")

# Every generated file and the size it must have.
sizes = {}
for state in STATES:
    for n in range(1, 6):
        sizes["title-%d-%s.xpm" % (n, state)] = (1, 30)
    for corner in ("top-left", "top-right"):
        sizes["%s-%s.xpm" % (corner, state)] = (1, 30)
    for edge in EDGES:
        sizes["%s-%s.xpm" % (edge, state)] = (1, 1)
for kind in KINDS:
    for state in BUTTON_STATES:
        sizes["%s-%s.xpm" % (kind, state)] = (30, 30)
EXPECTED = sorted(list(sizes) + ["README", "themerc"])

# The spec's themerc, in its order.
THEMERC_KEYS = [
    ("button_layout", "|HMC"),
    ("button_offset", "0"),
    ("button_spacing", "0"),
    ("full_width_title", "true"),
    ("title_alignment", "left"),
    ("title_horizontal_offset", "10"),
    ("title_vertical_offset_active", "0"),
    ("title_vertical_offset_inactive", "0"),
    ("title_shadow_active", "false"),
    ("title_shadow_inactive", "false"),
    ("frame_border_top", "1"),
    ("maximized_offset", "1"),
    ("show_app_icon", "false"),
    ("shadow_opacity", "0"),
    ("shadow_delta_x", "0"),
    ("shadow_delta_y", "0"),
    ("shadow_delta_width", "0"),
    ("shadow_delta_height", "0"),
    ("active_text_color", "#F2F1EE"),
    ("inactive_text_color", "#8C8C8C"),
    ("active_text_color_2", "#C7C5BF"),
    ("inactive_text_color_2", "#8C8C8C"),
    ("active_color_1", "#141414"),
    ("inactive_color_1", "#000000"),
    ("active_border_color", "#3D3D3D"),
    ("inactive_border_color", "#2A2A2A"),
    ("active_hilight_1", "#1C1C1C"),
    ("inactive_hilight_1", "#1C1C1C"),
    ("active_mid_1", "#2A2A2A"),
    ("inactive_mid_1", "#2A2A2A"),
]

# xfwm4 honours exactly these 24 colour keys in a theme's XPMs.
SYMBOLS = set()
for state in STATES:
    SYMBOLS |= {state + "_text_color", state + "_text_shadow_color",
                state + "_border_color", state + "_text_color_2"}
    for area in ("color", "hilight", "shadow", "mid"):
        for n in ("1", "2"):
            SYMBOLS.add("%s_%s_%s" % (state, area, n))

problems = []
if len(EXPECTED) != 42:
    problems.append("the expected list has %d names, want 42" % len(EXPECTED))
if len(SYMBOLS) != 24:
    problems.append("the symbol set has %d keys, want 24" % len(SYMBOLS))

have = sorted(os.listdir(theme_dir))
if have != EXPECTED:
    missing = sorted(set(EXPECTED) - set(have))
    extra = sorted(set(have) - set(EXPECTED))
    problems.append("files: %d missing %r, %d extra %r"
                    % (len(missing), missing[:4], len(extra), extra[:4]))

values = {}
try:
    pairs = []
    with open(os.path.join(theme_dir, "themerc"), encoding="utf-8") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            key, sep, value = line.partition("=")
            if not sep:
                problems.append("themerc: no '=' in %r" % line)
                continue
            pairs.append((key.strip(), value.strip()))
    if pairs != THEMERC_KEYS:
        problems.append("themerc keys or values differ from the spec")
    values = dict(pairs)
except OSError as exc:
    problems.append("themerc: %s" % exc)


def parse(name, want_w, want_h):
    """Read one XPM as xfwm4's parser would, and report what is wrong."""
    path = os.path.join(theme_dir, name)
    with open(path, encoding="utf-8", newline="") as fh:
        text = fh.read()
    if "\r" in text:
        problems.append("%s: CRLF line endings" % name)
    lines = text.split("\n")
    if lines[-1] != "":
        problems.append("%s: does not end with a newline" % name)
        lines.append("")
    lines = lines[:-1]

    if len(lines) < 4:
        problems.append("%s: only %d lines" % (name, len(lines)))
        return
    if lines[0] != "/* XPM */":
        problems.append("%s: first line is %r" % (name, lines[0]))
    ident = name[:-4].replace("-", "_") + "_xpm"
    if lines[1] != "static char * %s[] = {" % ident:
        problems.append("%s: declaration is %r, want %r"
                        % (name, lines[1], "static char * %s[] = {" % ident))
    match = re.match(r'^"(\d+) (\d+) (\d+) (\d+)",$', lines[2])
    if not match:
        problems.append("%s: size line is %r" % (name, lines[2]))
        return
    width, height, ncolors, cpp = (int(v) for v in match.groups())
    if (width, height) != (want_w, want_h):
        problems.append("%s: is %dx%d, want %dx%d"
                        % (name, width, height, want_w, want_h))
    if cpp != 1:
        problems.append("%s: %d chars per pixel, want 1" % (name, cpp))

    colour_lines = lines[3:3 + ncolors]
    rows = lines[3 + ncolors:3 + ncolors + height]
    if lines[3 + ncolors + height:] != ["};"]:
        problems.append("%s: the file does not end in '};' after %d rows"
                        % (name, height))
    if len(colour_lines) != ncolors:
        problems.append("%s: %d colour lines, header says %d"
                        % (name, len(colour_lines), ncolors))

    palette = {}
    for line in colour_lines:
        entry = re.match(r'^"(.)\tc (#[0-9A-Fa-f]{6}) s (\w+)",$', line)
        if not entry:
            problems.append("%s: cannot read colour line %r" % (name, line))
            continue
        char, literal, symbol = entry.group(1), entry.group(2), entry.group(3)
        palette[char] = symbol
        if symbol not in SYMBOLS:
            problems.append("%s: %r is not an xfwm4 colour key" % (name, symbol))
        elif values.get(symbol, "").upper() != literal.upper():
            problems.append("%s: %s literal %s, themerc says %s"
                            % (name, symbol, literal, values.get(symbol)))
    if len(palette) != ncolors:
        problems.append("%s: %d pixel characters, header says %d colours"
                        % (name, len(palette), ncolors))

    if len(rows) != height:
        problems.append("%s: %d rows, header says %d" % (name, len(rows), height))
        return
    used = set()
    for index, row in enumerate(rows):
        match = re.match(r'^"([^"]*)",$', row)
        if not match:
            problems.append("%s: cannot read row %r" % (name, row))
            continue
        pixels = match.group(1)
        if len(pixels) != width:
            problems.append("%s: a row is %d wide, header says %d"
                            % (name, len(pixels), width))
        for char in pixels:
            if char not in palette:
                problems.append("%s: pixel %r is not in the palette" % (name, char))
                break
            used.add(palette[char])
        if index == 0:
            # Row 0 is the top border in every title, top, edge and button.
            first = {palette.get(char) for char in pixels}
            if None in first or not all(s.endswith("_border_color") for s in first):
                problems.append("%s: row 0 is not all border colour" % name)
    # The top corners sit against the title bar for its whole height. They
    # must be the side line, nothing else: a copy of the title bar there left
    # the window's edge missing beside the title.
    if name.startswith(("top-left-", "top-right-")):
        if len(used) != 1 or not next(iter(used)).endswith("_border_color"):
            problems.append("%s: paints %r, want only the border colour"
                            % (name, sorted(used)))


for name, (want_w, want_h) in sorted(sizes.items()):
    if os.path.isfile(os.path.join(theme_dir, name)):
        parse(name, want_w, want_h)

# The xfconf channel must ask for this theme and repeat its layout. themerc is
# what decides (xfwm4 reads the layout from it; a live test showed a disagreeing
# channel changed nothing), so the channel's job is to keep xfwm4-settings
# showing what is in effect. The two still have to say the same thing, or the
# settings dialog would lie about the title bar.
props = {}
nodes = {}


def walk(el):
    for child in el.findall("property"):
        if child.get("type") == "empty":
            walk(child)
        else:
            props[child.get("name")] = child.get("value")
            nodes[child.get("name")] = child


walk(ET.parse(xfwm_xml).getroot())
if props.get("theme") != "Teknoir":
    problems.append("xfwm4.xml theme is %r, want 'Teknoir'" % (props.get("theme"),))
for key in ("button_layout", "title_alignment"):
    if props.get(key) != values.get(key):
        problems.append("xfwm4.xml %s is %r, themerc says %r"
                        % (key, props.get(key), values.get(key)))
if not (props.get("title_font") or "").startswith("Hanken Grotesk"):
    problems.append("xfwm4.xml title_font is %r" % (props.get("title_font"),))
# Shadows are off as bool false, not a zero or a string: without a compositor
# xfwm4 can only paint a "shadow" as more border.
for key in ("show_dock_shadow", "show_frame_shadow", "show_popup_shadow"):
    node = nodes.get(key)
    if node is None or node.get("type") != "bool" or node.get("value") != "false":
        problems.append("xfwm4.xml %s is not bool false" % key)
# The names matter, not just their count: the pager draws them, and "1"/"2"
# are short where xfwm4's default "Workspace N" is long.
count_node = nodes.get("workspace_count")
count = int(count_node.get("value")) if count_node is not None else 0
names_node = nodes.get("workspace_names")
if names_node is None or names_node.get("type") != "array":
    problems.append("xfwm4.xml workspace_names is not an array")
else:
    names = [value.get("value") for value in names_node.findall("value")]
    want_names = [str(index + 1) for index in range(count)]
    if names != want_names:
        problems.append("xfwm4.xml workspace_names is %r, want %r"
                        % (names, want_names))

if problems:
    sys.exit("; ".join(problems[:10]))
PY
  then
    pass xfwm4-theme
  else
    fail xfwm4-theme "$(tr '\n' '|' <"$TMP/xfwm4-theme.out")"
  fi
}

# The panel layout: one top bar of six known plugins, no actions plugin (its
# log-out would end the bot's session), no tray, and a pager that tracks the
# number of workspaces xfwm4 actually has.
test_panel_config() {
  if python3 -I - "$PANEL_DEFAULT" "$XFWM4_XML" "$TEKNOIR_MARK" \
    >"$TMP/panel-config.out" 2>&1 <<'PY'
import os
import sys
import xml.etree.ElementTree as ET

panel_path, xfwm_path, mark = sys.argv[1], sys.argv[2], sys.argv[3]

# What each plugin id must be, and every property the spec gives it, as
# (name, xfconf type, value).
PLUGINS = {
    1: ("applicationsmenu", [
        ("button-icon", "string", "/usr/share/teknoir/teknoir-mark.svg"),
        ("show-button-title", "bool", "false"),
        ("show-generic-names", "bool", "false"),
        ("button-title", "string", "Applications"),
    ]),
    2: ("tasklist", [
        ("grouping", "uint", "0"),
        ("flat-buttons", "bool", "true"),
        ("show-handle", "bool", "false"),
        ("show-labels", "bool", "true"),
        ("include-all-workspaces", "bool", "false"),
        ("show-wireframes", "bool", "false"),
    ]),
    3: ("separator", [
        ("expand", "bool", "true"),
        ("style", "uint", "0"),
    ]),
    4: ("pager", [
        ("miniature-view", "bool", "false"),
        ("rows", "uint", "1"),
    ]),
    5: ("separator", [
        ("style", "uint", "0"),
    ]),
    6: ("clock", [
        ("mode", "uint", "2"),
        ("digital-layout", "uint", "3"),
        ("digital-time-format", "string", "%H:%M"),
        ("tooltip-format", "string", "%A %d %B %Y"),
    ]),
}

problems = []


def prop(el, name):
    return None if el is None else el.find("property[@name='%s']" % name)


def want(el, name, kind, value, where):
    node = prop(el, name)
    if node is None:
        problems.append("%s: no %s" % (where, name))
    elif node.get("type") != kind or node.get("value") != value:
        problems.append("%s: %s is %s %r, want %s %r"
                        % (where, name, node.get("type"), node.get("value"),
                           kind, value))


root = ET.parse(panel_path).getroot()
configver = prop(root, "configver")
if configver is None or configver.get("type") != "int" or configver.get("value") != "2":
    problems.append("configver is not int 2")

panels = prop(root, "panels")
if panels is None or panels.get("type") != "array":
    sys.exit("panels is not an array")
panel_ids = [v.get("value") for v in panels.findall("value")]
if panel_ids != ["1"]:
    problems.append("panels is %r, want ['1']" % (panel_ids,))

dark = prop(panels, "dark-mode")
if dark is None or dark.get("type") != "bool" or dark.get("value") != "true":
    problems.append("/panels/dark-mode is not bool true")

panel = prop(panels, "panel-1")
if panel is None:
    sys.exit("no panel-1")
position = prop(panel, "position")
if position is None or not (position.get("value") or "").startswith("p=6"):
    problems.append("panel-1 position does not start p=6")
want(panel, "length", "uint", "100", "panel-1")
want(panel, "position-locked", "bool", "true", "panel-1")
want(panel, "size", "uint", "40", "panel-1")
want(panel, "icon-size", "uint", "20", "panel-1")
want(panel, "nrows", "uint", "1", "panel-1")
want(panel, "mode", "uint", "0", "panel-1")
want(panel, "background-style", "uint", "0", "panel-1")

plugin_ids = prop(panel, "plugin-ids")
if plugin_ids is None:
    problems.append("panel-1 has no plugin-ids")
    ids = []
else:
    ids = [v.get("value") for v in plugin_ids.findall("value")]
    if ids != [str(i) for i in sorted(PLUGINS)]:
        problems.append("plugin-ids is %r, want 1..6" % (ids,))

plugins = prop(root, "plugins")
if plugins is None:
    sys.exit("no plugins")
for index, (kind, checks) in sorted(PLUGINS.items()):
    node = prop(plugins, "plugin-%d" % index)
    if node is None:
        problems.append("plugins: no plugin-%d" % index)
        continue
    if node.get("type") != "string" or node.get("value") != kind:
        problems.append("plugin-%d is %r, want %r"
                        % (index, node.get("value"), kind))
    for name, xtype, value in checks:
        want(node, name, xtype, value, "plugin-%d" % index)

# A plugin value must not be a tray owner or the session-ending actions menu.
for node in plugins.findall("property"):
    if node.get("value") in ("actions", "systray"):
        problems.append("plugins: %s is %s" % (node.get("name"), node.get("value")))

icon = "/usr/share/teknoir/teknoir-mark.svg"
if not os.path.isfile(os.path.join("rootfs", icon.lstrip("/"))):
    problems.append("the panel button icon %s is not in rootfs" % icon)

general = prop(ET.parse(xfwm_path).getroot(), "general")
count_node = prop(general, "workspace_count")
names_node = prop(general, "workspace_names")
if count_node is None or names_node is None:
    problems.append("xfwm4.xml has no workspace_count or workspace_names")
else:
    count = int(count_node.get("value"))
    names = [v.get("value") for v in names_node.findall("value")]
    if len(names) != count:
        problems.append("workspace_names has %d values, workspace_count is %d"
                        % (len(names), count))

if problems:
    sys.exit("; ".join(problems[:10]))
PY
  then
    pass panel-config
  else
    fail panel-config "$(tr '\n' '|' <"$TMP/panel-config.out")"
  fi
}

# The terminal channel: the tokens, the pinned monospace font, no scrollbar,
# and a 16-entry palette whose six brights are their bases mixed 30% toward
# white, every colour but the line readable on black.
test_terminal_config() {
  if python3 -I - "$TERMINAL_XML" >"$TMP/terminal-config.out" 2>&1 <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
props = {p.get("name"): p for p in root.findall("property")}

CHECKS = [
    ("color-foreground", "string", "#F2F1EE"),
    ("color-background", "string", "#000000"),
    ("color-cursor", "string", "#8CA7F2"),
    ("color-cursor-use-default", "bool", "false"),
    ("color-selection", "string", "#FFFFFF"),
    ("color-selection-background", "string", "#3B61BF"),
    ("color-selection-use-default", "bool", "false"),
    ("color-bold-is-bright", "bool", "false"),
    ("font-use-system", "bool", "false"),
    ("font-name", "string", "JetBrains Mono 10"),
    ("scrolling-bar", "string", "TERMINAL_SCROLLBAR_NONE"),
    ("misc-menubar-default", "bool", "false"),
    ("misc-default-geometry", "string", "100x30"),
]

problems = []
for name, kind, value in CHECKS:
    node = props.get(name)
    if node is None:
        problems.append("no %s" % name)
    elif node.get("type") != kind or node.get("value") != value:
        problems.append("%s is %s %r, want %s %r"
                        % (name, node.get("type"), node.get("value"), kind, value))

palette_node = props.get("color-palette")
if palette_node is None or palette_node.get("type") != "string":
    sys.exit("color-palette is missing or not a string")
palette = palette_node.get("value").split(";")
if len(palette) != 16:
    problems.append("the palette has %d entries, want 16" % len(palette))


def mix30(value):
    """The bright rule: each channel 30% of the way to #FFFFFF, rounded."""
    channels = [int(value[i:i + 2], 16) for i in (1, 3, 5)]
    return "#%02X%02X%02X" % tuple(
        round(c + (255 - c) * 0.3) for c in channels)


if len(palette) == 16:
    # The base order, not just the rules: line, crit, ok, warn, fleet, type,
    # override, text-2, muted, text. That is the token order a program's own
    # colour names expect (ANSI 0-8 and bright white), and the six brights in
    # between are derived from it.
    BASES = ["#2A2A2A", "#FA5A5A", "#2BC966", "#F5B02E", "#6F90EA", "#C25BA6",
             "#2BB8C4", "#C7C5BF", "#8C8C8C", "#F2F1EE"]
    got = palette[0:9] + palette[15:]
    if [value.upper() for value in got] != BASES:
        problems.append("the palette's base order is %r, want %r"
                        % (got, BASES))
    # Brights at 9..14 come from the bases at 1..6.
    for index in range(9, 15):
        want_bright = mix30(palette[index - 8])
        if palette[index].upper() != want_bright:
            problems.append("palette[%d] is %s, the rule gives %s"
                            % (index, palette[index], want_bright))


def luminance(value):
    def linear(channel):
        channel = channel / 255.0
        if channel <= 0.04045:
            return channel / 12.92
        return ((channel + 0.055) / 1.055) ** 2.4

    r, g, b = (int(value[i:i + 2], 16) for i in (1, 3, 5))
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)


def contrast(one, other):
    first, second = sorted((luminance(one), luminance(other)), reverse=True)
    return (first + 0.05) / (second + 0.05)


if len(palette) == 16:
    for index, value in enumerate(palette):
        # Index 0 is the line colour, a background by design; the rest are
        # text and must be readable.
        if index == 0:
            continue
        ratio = contrast(value, "#000000")
        if ratio < 4.5:
            problems.append("palette[%d] %s is %.2f:1 on black"
                            % (index, value, ratio))

if problems:
    sys.exit("; ".join(problems[:10]))
PY
  then
    pass terminal-config
  else
    fail terminal-config "$(tr '\n' '|' <"$TMP/terminal-config.out")"
  fi
}

# The backdrop: the monitor key is the connector name TigerVNC reports
# (VNC-0), one black backdrop for every workspace (single-workspace mode),
# no image.
test_desktop_backdrop() {
  if python3 -I - "$DESKTOP_XML" "$XFWM4_XML" >"$TMP/desktop-backdrop.out" 2>&1 <<'PY'
import sys
import xml.etree.ElementTree as ET

desktop_path, xfwm_path = sys.argv[1], sys.argv[2]

problems = []


def prop(el, name):
    return None if el is None else el.find("property[@name='%s']" % name)


def want(el, name, kind, value, where):
    node = prop(el, name)
    if node is None:
        problems.append("%s: no %s" % (where, name))
    elif node.get("type") != kind or node.get("value") != value:
        problems.append("%s: %s is %s %r, want %s %r"
                        % (where, name, node.get("type"), node.get("value"),
                           kind, value))


root = ET.parse(desktop_path).getroot()
backdrop = prop(root, "backdrop")
if backdrop is None:
    sys.exit("no backdrop")
# xfdesktop 4.20 runs in single-workspace mode and draws workspace0 for every
# workspace. A workspace1 entry would never be read, so it is not there.
want(backdrop, "single-workspace-mode", "bool", "true", "backdrop")
want(backdrop, "single-workspace-number", "int", "0", "backdrop")
screen0 = prop(backdrop, "screen0")
if screen0 is None:
    sys.exit("no backdrop/screen0")
monitors = [child.get("name") for child in screen0.findall("property")]
if "monitorVNC-0" not in monitors:
    problems.append("no monitorVNC-0 (has %r)" % (monitors,))
if "monitor0" in monitors:
    problems.append("monitor0 is still there; TigerVNC never uses that name")
monitor = prop(screen0, "monitorVNC-0")

general = prop(ET.parse(xfwm_path).getroot(), "general")
count_node = prop(general, "workspace_count")
count = int(count_node.get("value")) if count_node is not None else 0
if count <= 0:
    problems.append("xfwm4.xml has no usable workspace_count")

name = "workspace0"
workspace = prop(monitor, name)
if workspace is None:
    problems.append("no %s" % name)
else:
    for key, kind, value in (
            ("color-style", "int", "0"),
            ("image-style", "int", "0"),
            ("last-image", "string", ""),
            ("image-path", "string", "")):
        want(workspace, key, kind, value, name)
    for key in ("rgba1", "rgba2"):
        node = prop(workspace, key)
        if node is None:
            problems.append("%s: no %s" % (name, key))
            continue
        values = [float(v.get("value")) for v in node.findall("value")]
        if values != [0.0, 0.0, 0.0, 1.0]:
            problems.append("%s: %s is %r, want [0,0,0,1]" % (name, key, values))
if prop(monitor, "workspace1") is not None:
    problems.append("monitorVNC-0 still has workspace1; "
                    "xfdesktop 4.20 reads workspace0 for every workspace")

if problems:
    sys.exit("; ".join(problems[:10]))
PY
  then
    pass desktop-backdrop
  else
    fail desktop-backdrop "$(tr '\n' '|' <"$TMP/desktop-backdrop.out")"
  fi
}

# The pairs the desktop paints that must stay readable: WCAG AA at 4.5:1.
# Every pair is read from the file that paints it - the xfwm4 themerc, the
# notice script, the noVNC stylesheet, gtk.css and the terminal channel - so
# the test follows a colour change instead of repeating today's values: a
# literal here would pass on main and say nothing about the image. The only
# literals are the two selection fills, which are composited over black
# before they are measured, because no CSS in the image holds that result.
test_theme_contrast() {
  if python3 -I - "$XFWM4_DIR/themerc" "$NOTICE_JS" "$NOVNC_CSS" "$GTK_CSS" \
    "$TERMINAL_XML" >"$TMP/theme-contrast.out" 2>&1 <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

THEMERC, NOTICE_JS, NOVNC_CSS, GTK_CSS, TERMINAL_XML = sys.argv[1:]

problems = []


def read_text(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def read_key_values(path, comment):
    """themerc: `key=value` lines, `#` comments skipped."""
    values = {}
    for line in read_text(path).splitlines():
        line = line.strip()
        if not line or line.startswith(comment):
            continue
        key, sep, value = line.partition("=")
        if sep:
            values[key.strip()] = value.strip()
    return values


def declarations(css):
    values = {}
    for part in css.split(";"):
        key, sep, value = part.partition(":")
        if sep:
            values[key.strip()] = value.strip()
    return values


def css_block(path, selectors_wanted, label):
    """The declarations of the first rule whose selector list has an exact
    member of selectors_wanted. Exact, because `menu menuitem` also starts
    with `menu` and paints something else."""
    text = read_text(path)
    for match in re.finditer(r"([^{}]+)\{([^{}]*)\}", text):
        selectors = [s.strip() for s in match.group(1).split(",")]
        if any(wanted in selectors for wanted in selectors_wanted):
            return declarations(match.group(2))
    problems.append("%s: no rule for %s in %s"
                    % (label, "/".join(sorted(selectors_wanted)), path))
    return {}


def js_css(name, text):
    """One cssText assignment of teknoir-notice.js, its string literals
    joined: the value is written as several strings split by `+`."""
    match = re.search(r"%s\.style\.cssText\s*=(.*?);\n" % name, text, re.S)
    if not match:
        problems.append("%s.style.cssText is not in teknoir-notice.js" % name)
        return {}
    return declarations("".join(re.findall(r'"([^"]*)"', match.group(1))))


def channel(path):
    """A channel file's top-level properties by name."""
    return {prop.get("name"): prop.get("value")
            for prop in ET.parse(path).getroot().findall("property")}


themerc = read_key_values(THEMERC, "#")
notice = read_text(NOTICE_JS)
bar = js_css("bar", notice)
close = js_css("close", notice)
connect = css_block(NOVNC_CSS, {"#noVNC_connect_button"}, "the noVNC connect button")
suggested = css_block(GTK_CSS, {"button.suggested-action"}, "the suggested button")
menu = css_block(GTK_CSS, {"menu", ".menu"}, "the menu")
# gtk.css names the menu's colour itself; if a later edit leaves it to
# inherit, the window behind the menu is what the text would show, so that is
# where the colour then comes from.
menu_colour = menu.get("color") or css_block(
    GTK_CSS, {"window"}, "the window").get("color")
terminal = channel(TERMINAL_XML)

PAIRS = [
    ("the xfwm4 title text on the active title fill",
     themerc.get("active_text_color"), themerc.get("active_color_1")),
    ("the xfwm4 title text on the inactive title fill",
     themerc.get("inactive_text_color"), themerc.get("inactive_color_1")),
    ("the xfwm4 button glyph on the active title fill",
     themerc.get("active_text_color_2"), themerc.get("active_color_1")),
    ("the notice banner's text on its fill",
     bar.get("color"), bar.get("background")),
    ("the notice banner's close button on the banner fill",
     close.get("color"), bar.get("background")),
    ("the noVNC connect button's text on its fill",
     connect.get("color"), connect.get("background-color")),
    ("the suggested button's text on its fill",
     suggested.get("color"), suggested.get("background-color")),
    ("the menu's text on its fill", menu_colour, menu.get("background-color")),
    ("the terminal's foreground on its background",
     terminal.get("color-foreground"), terminal.get("color-background")),
    # The two selection fills: composited values, black behind the accent at
    # .35 (a list row) and .22 (a sidebar row), under the text colour.
    ("a selected list row's text on rgba(59,97,191,.35) over black",
     "#F2F1EE", "rgba(59,97,191,0.35)"),
    ("a selected sidebar row's text on rgba(59,97,191,.22) over black",
     "#F2F1EE", "rgba(59,97,191,0.22)"),
]


def channels(value):
    """A colour as (r, g, b); an rgba() is composited over black."""
    if value.startswith("#"):
        return tuple(int(value[i:i + 2], 16) for i in (1, 3, 5))
    match = re.match(r"rgba\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*([0-9.]+)\s*\)$",
                     value)
    if not match:
        raise ValueError("cannot read %r" % (value,))
    r, g, b, alpha_text = match.groups()
    alpha = float(alpha_text)
    return tuple(round(int(channel) * alpha) for channel in (r, g, b))


def luminance(value):
    def linear(channel):
        channel = channel / 255.0
        if channel <= 0.04045:
            return channel / 12.92
        return ((channel + 0.055) / 1.055) ** 2.4

    r, g, b = channels(value)
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)


def contrast(one, other):
    first, second = sorted((luminance(one), luminance(other)), reverse=True)
    return (first + 0.05) / (second + 0.05)


for label, foreground, background in PAIRS:
    # A pair whose colour moved out of its file is a failure, never a skip:
    # a silently dropped pair is how this test passed on main.
    if not foreground or not background:
        problems.append("%s: the pair is not in its file (%r on %r)"
                        % (label, foreground, background))
        continue
    try:
        ratio = contrast(foreground, background)
    except ValueError as exc:
        problems.append("%s: %s" % (label, exc))
        continue
    if ratio < 4.5:
        problems.append("%s: %s on %s is %.2f:1"
                        % (label, foreground, background, ratio))

if problems:
    sys.exit("; ".join(problems))

print("%d pairs at or above 4.5:1" % len(PAIRS))
PY
  then
    pass theme-contrast
  else
    fail theme-contrast "$(tr '\n' '|' <"$TMP/theme-contrast.out")"
  fi
}

# --- the theme migration of a persistent home -------------------------------
#
# A TeknoirBot's home sits on a PVC and outlives the image, while the user's
# xfconf copies win over the image's theme for ever after. The migration drops
# the listed properties once, leaves everything else alone and marks the home;
# the entrypoint runs it in virtual mode, before Xvnc, and only logs a failure.
# The fixtures are xfconf's own format, `<channel>` with nested `<property>`
# elements, so the test parses what xfconfd would write.
test_theme_migrate() {
  local work home xml rc problems
  work="$(mktemp -d "${TMPDIR:-/var/tmp}/teknoir-theme-migrate.XXXXXX")"

  # 1. An old image's home, with every property the theme replaces.
  home="$work/home-old"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml" "$home/.config/xfce4/panel/launcher-1" \
    "$home/.config/chromium-desktop/Default"
  cat >"$xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
    <property name="title_font" type="string" value="Sans Bold 9"/>
    <property name="button_layout" type="string" value="O|SHMC"/>
    <property name="title_alignment" type="string" value="center"/>
    <property name="workspace_names" type="array">
      <value type="string" value="Workspace 1"/>
      <value type="string" value="Workspace 2"/>
    </property>
    <property name="workspace_count" type="int" value="4"/>
    <property name="focus_delay" type="int" value="250"/>
    <property name="snap_width" type="string" value="10&#9;tab&#10;line&#13;cr"/>
    <property name="keys" type="array">
      <value type="string" value="x"/>
      <value type="int" value="7"/>
    </property>
  </property>
</channel>
EOF
  cat >"$xml/xsettings.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="Xfce"/>
    <property name="DoubleClickTime" type="int" value="400"/>
  </property>
</channel>
EOF
  cat >"$xml/xfce4-desktop.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty">
    <property name="single-workspace-mode" type="bool" value="true"/>
    <property name="workspace0" type="empty">
      <property name="image-style" type="int" value="5"/>
      <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-teal.jpg"/>
    </property>
  </property>
  <property name="desktop-icons" type="empty">
    <property name="style" type="int" value="2"/>
  </property>
</channel>
EOF
  cat >"$xml/xfce4-terminal.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-terminal" version="1.0">
  <property name="color-background" type="string" value="#DFDBC8"/>
  <property name="misc-confirm-close" type="bool" value="true"/>
</channel>
EOF
  printf '<channel name="xfce4-panel" version="1.0"/>\n' >"$xml/xfce4-panel.xml"
  printf '[Desktop Entry]\nName=xterm\n' \
    >"$home/.config/xfce4/panel/launcher-1/x.desktop"
  printf '{"browser":{"custom_chrome_frame":true,"save_session":"mine"},"profile":{"name":"mine"}}\n' \
    >"$home/.config/chromium-desktop/Default/Preferences"

  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/old.out" 2>"$work/old.err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ -s "$work/old.out" ]; then
    problems+="the log went to stdout: $(tr '\n' '|' <"$work/old.out"); "
  fi
  cat >"$work/old.expected" <<'EOF'
desktop-theme-migrate: removed 6 settings from xfwm4.xml
desktop-theme-migrate: removed 1 setting from xsettings.xml
desktop-theme-migrate: removed 1 setting from xfce4-desktop.xml
desktop-theme-migrate: removed 1 setting from xfce4-terminal.xml
desktop-theme-migrate: set Chromium's system title bar
desktop-theme-migrate: removed the panel configuration
EOF
  if ! cmp -s "$work/old.expected" "$work/old.err"; then
    problems+="stderr $(tr '\n' '|' <"$work/old.err"); "
  fi
  if ! python3 -I - "$home" >"$work/old-check.out" 2>&1 <<'PY'
import json
import os
import sys
import xml.etree.ElementTree as ET

home = sys.argv[1]
xml_dir = home + "/.config/xfce4/xfconf/xfce-perchannel-xml"
problems = []


def paths(path):
    """Every property path in a channel file, xfconf's own notation."""
    found = set()

    def walk(node, prefix):
        for prop in node.findall("property"):
            name = prefix + "/" + (prop.get("name") or "")
            found.add(name)
            walk(prop, name)

    walk(ET.parse(path).getroot(), "")
    return found


def expect(label, gone, kept):
    have = paths(xml_dir + "/" + label)
    for name in gone:
        if name in have:
            problems.append("%s: %s is still there" % (label, name))
    for name in kept:
        if name not in have:
            problems.append("%s: %s is gone" % (label, name))


expect("xfwm4.xml",
       ["/general/theme", "/general/title_font", "/general/button_layout",
        "/general/title_alignment", "/general/workspace_names",
        "/general/workspace_count"],
       ["/general/focus_delay"])
expect("xsettings.xml", ["/Net/ThemeName"], ["/Net/DoubleClickTime"])
expect("xfce4-desktop.xml",
       ["/backdrop", "/backdrop/workspace0", "/backdrop/workspace0/image-style",
        "/backdrop/workspace0/last-image"],
       ["/desktop-icons", "/desktop-icons/style"])
expect("xfce4-terminal.xml", ["/color-background"], ["/misc-confirm-close"])


def props(label):
    """Every property of a channel file by path, with its element."""
    found = {}

    def walk(node, prefix):
        for prop in node.findall("property"):
            name = prefix + "/" + (prop.get("name") or "")
            found[name] = prop
            walk(prop, name)

    walk(ET.parse(xml_dir + "/" + label).getroot(), "")
    return found


# The kept properties keep their values, not just their keys: a rewrite that
# dropped an attribute would still pass the path check above.
for label, name, want in [
        ("xfwm4.xml", "/general/focus_delay", "250"),
        ("xfwm4.xml", "/general/snap_width", "10\ttab\nline\rcr"),
        ("xsettings.xml", "/Net/DoubleClickTime", "400"),
        ("xfce4-desktop.xml", "/desktop-icons/style", "2"),
        ("xfce4-terminal.xml", "/misc-confirm-close", "true")]:
    prop = props(label).get(name)
    if prop is None:
        continue  # the kept-path check above already says it is gone
    if prop.get("value") != want:
        problems.append("%s: %s is %r, want %r"
                        % (label, name, prop.get("value"), want))

# A kept attribute value with a CR writes back as &#13; on every Python: 3.8
# would otherwise turn it into a newline (&#10;). The tab and the newline next
# to it are the references ElementTree always writes.
with open(xml_dir + "/xfwm4.xml", "rb") as fh:
    xfwm4_bytes = fh.read()
if b'value="10&#09;tab&#10;line&#13;cr"' not in xfwm4_bytes:
    problems.append("the CR in snap_width did not round-trip: %r"
                    % (xfwm4_bytes,))

keys = props("xfwm4.xml").get("/general/keys")
if keys is not None:
    got = [value.get("value") for value in keys.findall("value")]
    if got != ["x", "7"]:
        problems.append("xfwm4.xml: /general/keys is %r, want ['x', '7']"
                        % (got,))

# The other copies are gone with the file: a user file nothing was left to
# mention would still win over the image's.
if os.path.exists(xml_dir + "/xfce4-panel.xml"):
    problems.append("xfce4-panel.xml was not removed")
if os.path.exists(home + "/.config/xfce4/panel"):
    problems.append("the panel directory was not removed")

with open(home + "/.config/chromium-desktop/Default/Preferences",
          encoding="utf-8") as fh:
    prefs = json.load(fh)
if prefs.get("browser", {}).get("custom_chrome_frame") is not False:
    problems.append("Chromium's custom_chrome_frame is %r"
                    % (prefs.get("browser", {}).get("custom_chrome_frame"),))
if prefs.get("browser", {}).get("save_session") != "mine":
    problems.append("Chromium lost a browser preference: %r" % (prefs,))
if prefs.get("profile") != {"name": "mine"}:
    problems.append("Chromium lost a top-level preference: %r" % (prefs,))

marker = home + "/.config/teknoir/theme-v1"
if not os.path.isfile(marker):
    problems.append("no theme marker")
else:
    with open(marker, encoding="utf-8") as fh:
        text = fh.read()
    if text != ("theme-v1: the Teknoir theme migration ran; delete this file "
                "to run it again\n"):
        problems.append("the marker's content is %r" % (text,))

if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems+="$(tr '\n' '|' <"$work/old-check.out"); "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-old-home
  else
    fail theme-migrate-old-home "$problems"
  fi

  # 2. A marked home is skipped whatever it holds: a value written back after
  # the migration (a user changing the theme on purpose) stays, byte for byte,
  # and nothing is logged. Delete the marker to run it again.
  home="$work/home-marked"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" >/dev/null 2>&1
  cat >"$xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
  </property>
</channel>
EOF
  cp "$xml/xfwm4.xml" "$work/marked.before"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/marked.out" 2>"$work/marked.err"
  rc=$?
  if [ "$rc" = 0 ] && cmp -s "$work/marked.before" "$xml/xfwm4.xml" &&
    [ ! -s "$work/marked.out" ] && [ ! -s "$work/marked.err" ]; then
    pass theme-migrate-idempotent
  else
    fail theme-migrate-idempotent "exit $rc, stderr '$(tr '\n' '|' <"$work/marked.err")', file $(cmp "$work/marked.before" "$xml/xfwm4.xml" 2>&1)"
  fi

  # 3. A home with no .config at all: nothing to migrate, so nothing is said,
  # and the marker is written so the next start skips the stat too.
  home="$work/home-empty"
  mkdir "$home"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/empty.out" 2>"$work/empty.err"
  rc=$?
  if [ "$rc" = 0 ] && [ ! -s "$work/empty.err" ] && [ ! -s "$work/empty.out" ] &&
    [ -f "$home/.config/teknoir/theme-v1" ] &&
    [ "$(find "$home" -type f | wc -l)" = 1 ]; then
    pass theme-migrate-new-home
  else
    fail theme-migrate-new-home "exit $rc, stderr '$(tr '\n' '|' <"$work/empty.err")', files: $(find "$home" -type f | tr '\n' ' ')"
  fi

  # 4. A file with none of the listed paths is not rewritten: the migration
  # only touches what it names, so a rewrite of every user file would show up
  # here as changed bytes (a different XML serializer, a lost format).
  home="$work/home-untouched"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  cat >"$xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="focus_delay" type="int" value="250"/>
    <property name="double_click_distance" type="int" value="5"/>
  </property>
</channel>
EOF
  cp "$xml/xfwm4.xml" "$work/untouched.before"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/untouched.out" 2>"$work/untouched.err"
  rc=$?
  if [ "$rc" = 0 ] && cmp -s "$work/untouched.before" "$xml/xfwm4.xml" &&
    [ ! -s "$work/untouched.err" ]; then
    pass theme-migrate-untouched
  else
    fail theme-migrate-untouched "exit $rc, stderr '$(tr '\n' '|' <"$work/untouched.err")', file $(cmp "$work/untouched.before" "$xml/xfwm4.xml" 2>&1)"
  fi

  # 5. A malformed file: one warning, exit 1, and no marker, so the next start
  # tries again. The desktop still starts (the entrypoint logs the failure).
  home="$work/home-bad"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  printf '<channel name="xfwm4" version="1.0"><property name="general" type="empty"><property name="theme" type="string" value="Default"/></channel>\n' \
    >"$xml/xfwm4.xml"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/bad.out" 2>"$work/bad.err"
  rc=$?
  if [ "$rc" = 1 ] &&
    [ "$(wc -l <"$work/bad.err")" = 1 ] &&
    grep -qF "desktop-theme-migrate: warning: cannot update $xml/xfwm4.xml: " \
      "$work/bad.err" &&
    grep -qF "(the desktop starts anyway)" "$work/bad.err" &&
    [ ! -e "$home/.config/teknoir/theme-v1" ]; then
    pass theme-migrate-bad-xml
  else
    fail theme-migrate-bad-xml "exit $rc, stderr '$(tr '\n' '|' <"$work/bad.err")', marker $(test -e "$home/.config/teknoir/theme-v1" && echo yes || echo no)"
  fi

  # 6. The entrypoint wiring, read statically: the call exists, is only logged,
  # sits in the real run of virtual mode (after the dry run's exit 0, outside
  # its if) and comes before Xvnc, so xfconfd cannot read the old copies first.
  if python3 -I - "$ENTRYPOINT" >"$work/wiring.out" 2>&1 <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()

problems = []
calls = [i for i, line in enumerate(lines) if "desktop-theme-migrate" in line]
if len(calls) != 1:
    sys.exit("%d lines mention desktop-theme-migrate, want 1" % len(calls))
call = calls[0]
if "|| log" not in lines[call]:
    problems.append("the call is not logged: %s" % lines[call].strip())

dry = [i for i, line in enumerate(lines)
       if line.strip() == 'if [ "$DRY_RUN" = 1 ]; then']
if len(dry) != 1:
    sys.exit("%d dry-run blocks, want 1" % len(dry))
dry_exit = next((i for i in range(dry[0] + 1, len(lines))
                 if lines[i].strip() == "exit 0"), None)
if dry_exit is None:
    problems.append("the dry-run block has no exit 0")
elif call < dry_exit:
    problems.append("the call is before the dry run's exit 0")

xvnc = [i for i, line in enumerate(lines)
        if line.strip() == 'start_child "${xvnc_cmd[@]}"']
if len(xvnc) != 1:
    sys.exit("%d Xvnc starts, want 1" % len(xvnc))
if call > xvnc[0]:
    problems.append("the call is after Xvnc starts")

# Which if-blocks enclose the call: a small stack of the condition each `if`
# opened, popped by `fi`. The call must be inside the virtual-mode branch and
# outside the dry-run one.
stack = []
for index, line in enumerate(lines):
    stripped = line.strip()
    if index == call:
        if "virtual" not in stack:
            problems.append("the call is outside the virtual-mode branch")
        if "dry" in stack:
            problems.append("the call is inside the dry-run block")
        break
    if stripped.startswith("#"):
        continue
    if re.match(r"^if\b.*;\s*then\s*$", stripped):
        if stripped == 'if [ "$MODE" = virtual ]; then':
            stack.append("virtual")
        elif stripped == 'if [ "$DRY_RUN" = 1 ]; then':
            stack.append("dry")
        else:
            stack.append("other")
    elif stripped == "fi" and stack:
        stack.pop()

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass theme-migrate-wiring
  else
    fail theme-migrate-wiring "$(tr '\n' '|' <"$work/wiring.out")"
  fi

  # 7. Every file is planned before any is written: one malformed Preferences
  # fails the plan, so xfwm4 keeps its theme and the panel stays even though
  # both were fine. Fixing the file lets the next start migrate everything.
  home="$work/home-partial"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  prefs="$home/.config/chromium-desktop/Default/Preferences"
  mkdir -p "$xml" "$home/.config/chromium-desktop/Default"
  cat >"$xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
    <property name="focus_delay" type="int" value="250"/>
  </property>
</channel>
EOF
  printf '<channel name="xfce4-panel" version="1.0"/>\n' >"$xml/xfce4-panel.xml"
  printf '{bad' >"$prefs"
  cp "$xml/xfwm4.xml" "$work/partial.before"
  cp "$xml/xfce4-panel.xml" "$work/partial-panel.before"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/partial.out" 2>"$work/partial.err"
  rc=$?
  problems=""
  if [ "$rc" != 1 ]; then
    problems+="exit $rc, want 1; "
  fi
  if ! cmp -s "$work/partial.before" "$xml/xfwm4.xml"; then
    problems+="xfwm4.xml was rewritten; "
  fi
  if ! cmp -s "$work/partial-panel.before" "$xml/xfce4-panel.xml"; then
    problems+="the panel file changed; "
  fi
  if [ -e "$home/.config/teknoir/theme-v1" ]; then
    problems+="a marker was written; "
  fi
  if [ -s "$work/partial.out" ]; then
    problems+="stdout '$(tr '\n' '|' <"$work/partial.out")'; "
  fi
  if [ "$(wc -l <"$work/partial.err")" != 1 ] ||
    ! grep -qF "desktop-theme-migrate: warning: cannot update $prefs: " \
      "$work/partial.err" ||
    ! grep -qF "(the desktop starts anyway)" "$work/partial.err"; then
    problems+="stderr $(tr '\n' '|' <"$work/partial.err"); "
  fi
  # With the Preferences fixed, the next start does the whole migration.
  printf '{}' >"$prefs"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/partial2.out" 2>"$work/partial2.err"
  rc=$?
  if [ "$rc" != 0 ]; then
    problems+="second exit $rc, want 0; "
  fi
  if [ ! -f "$home/.config/teknoir/theme-v1" ]; then
    problems+="no marker after the second run; "
  fi
  if [ -e "$xml/xfce4-panel.xml" ] || [ -e "$home/.config/xfce4/panel" ]; then
    problems+="the panel survived the second run; "
  fi
  if grep -q 'name="theme"' "$xml/xfwm4.xml" ||
    ! grep -q 'name="focus_delay"' "$xml/xfwm4.xml"; then
    problems+="xfwm4.xml after the second run: $(tr '\n' '|' <"$xml/xfwm4.xml"); "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-partial
  else
    fail theme-migrate-partial "$problems"
  fi

  # 8. A lone surrogate in Preferences cannot be decoded: one warning line, no
  # traceback in the log, and nothing changed. An escaped surrogate in valid
  # utf-8 is fine and migrates (that is what ensure_ascii keeps working).
  home="$work/home-surrogate"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  prefs="$home/.config/chromium-desktop/Default/Preferences"
  mkdir -p "$xml" "$home/.config/chromium-desktop/Default"
  printf '<channel name="xfwm4" version="1.0"><property name="general" type="empty"><property name="theme" type="string" value="Default"/></property></channel>\n' \
    >"$xml/xfwm4.xml"
  python3 -I -c '
import sys
# A raw lone surrogate (ED A0 80), which utf-8 does not allow.
with open(sys.argv[1], "wb") as fh:
    fh.write(b"{\"profile\":{\"name\":\"\xed\xa0\x80\"}}\n")
' "$prefs"
  cp "$xml/xfwm4.xml" "$work/surrogate.before"
  cp "$prefs" "$work/surrogate-prefs.before"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/surrogate.out" 2>"$work/surrogate.err"
  rc=$?
  problems=""
  if [ "$rc" != 1 ]; then
    problems+="exit $rc, want 1; "
  fi
  if ! cmp -s "$work/surrogate.before" "$xml/xfwm4.xml"; then
    problems+="xfwm4.xml was rewritten; "
  fi
  if ! cmp -s "$work/surrogate-prefs.before" "$prefs"; then
    problems+="Preferences was rewritten; "
  fi
  if [ -e "$home/.config/teknoir/theme-v1" ]; then
    problems+="a marker was written; "
  fi
  if [ "$(wc -l <"$work/surrogate.err")" != 1 ] ||
    ! grep -qF "desktop-theme-migrate: warning: cannot update $prefs: " \
      "$work/surrogate.err" ||
    ! grep -qF "(the desktop starts anyway)" "$work/surrogate.err"; then
    problems+="stderr $(tr '\n' '|' <"$work/surrogate.err"); "
  fi
  if grep -q '^Traceback' "$work/surrogate.err" "$work/surrogate.out"; then
    problems+="a traceback was logged; "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-surrogate
  else
    fail theme-migrate-surrogate "$problems"
  fi

  # 9. A channel file that is a symlink stays a symlink: the link's target is
  # what xfconfd wrote and what has to lose the theme, so the write goes
  # through realpath rather than replacing the link with a regular file.
  home="$work/home-symlink"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  cat >"$work/symlink-target.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
    <property name="focus_delay" type="int" value="250"/>
  </property>
</channel>
EOF
  ln -s "$work/symlink-target.xml" "$xml/xfwm4.xml"
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/symlink.out" 2>"$work/symlink.err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ ! -L "$xml/xfwm4.xml" ]; then
    problems+="the symlink became a regular file; "
  fi
  if grep -q 'name="theme"' "$work/symlink-target.xml"; then
    problems+="the target kept /general/theme; "
  fi
  if ! grep -q 'name="focus_delay"' "$work/symlink-target.xml"; then
    problems+="the target lost /general/focus_delay; "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-symlink
  else
    fail theme-migrate-symlink "$problems"
  fi

  # 10. Modes under umask 077: a rewritten file keeps the mode xfconfd gave it
  # (0644), the marker's directory is 0700 and the marker itself 0600.
  home="$work/home-mode"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  printf '<channel name="xfwm4" version="1.0"><property name="general" type="empty"><property name="theme" type="string" value="Default"/></property></channel>\n' \
    >"$xml/xfwm4.xml"
  printf '<channel name="xfce4-terminal" version="1.0"><property name="color-background" type="string" value="#DFDBC8"/></channel>\n' \
    >"$xml/xfce4-terminal.xml"
  chmod 0644 "$xml/xfwm4.xml" "$xml/xfce4-terminal.xml"
  (
    umask 077
    env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
      >"$work/mode.out" 2>"$work/mode.err"
  )
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  for file in xfwm4.xml xfce4-terminal.xml; do
    mode="$(stat -c %a "$xml/$file")"
    if [ "$mode" != 644 ]; then
      problems+="$file is $mode, want 644; "
    fi
  done
  mode="$(stat -c %a "$home/.config/teknoir")"
  if [ "$mode" != 700 ]; then
    problems+="the marker directory is $mode, want 700; "
  fi
  mode="$(stat -c %a "$home/.config/teknoir/theme-v1")"
  if [ "$mode" != 600 ]; then
    problems+="the marker is $mode, want 600; "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-mode
  else
    fail theme-migrate-mode "$problems"
  fi

  # 11. A group left empty is kept, not dropped with its last property: an
  # xfconf group that vanishes is a different thing to the applications that
  # read it, and the file has to stay well-formed either way.
  home="$work/home-empty-group"
  xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$xml"
  cat >"$xml/xsettings.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="Xfce"/>
  </property>
</channel>
EOF
  env -i PATH="$TEST_PATH" HOME="$home" bash "$MIGRATE" \
    >"$work/empty-group.out" 2>"$work/empty-group.err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if ! python3 -I - "$xml/xsettings.xml" >"$work/empty-group-check.out" 2>&1 <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
groups = [p for p in root.findall("property") if p.get("name") == "Net"]
if not groups:
    sys.exit("the Net group is gone")
children = list(groups[0])
if children:
    sys.exit("Net still has %r" % [child.get("name") for child in children])
PY
  then
    problems+="$(tr '\n' '|' <"$work/empty-group-check.out"); "
  fi
  if [ -z "$problems" ]; then
    pass theme-migrate-empty-parent
  else
    fail theme-migrate-empty-parent "$problems"
  fi

  # 12. The CR fix, on Python 3.8's serialiser. A current Python already writes
  # a CR in an attribute as &#13;, so the fixture above passes even with the
  # sentinel code deleted; 3.8 writes it as &#10; (a newline) instead. The
  # program is taken from the script and run in-process with 3.8's
  # _escape_attrib in place, and its bytes must equal the ones the running
  # Python writes: the same bytes on every version, CR, CRLF, tab and LF in a
  # kept attribute. The program is also checked for ET.indent, which 3.8 lacks.
  if python3 -I - "$MIGRATE" "$work/cr" >"$work/cr.out" 2>&1 <<'PY'
import os
import sys
import xml.etree.ElementTree as ET

script_path, work = sys.argv[1], sys.argv[2]
with open(script_path, encoding="utf-8") as fh:
    script = fh.read()

# The inline program, taken from the script exactly as bash passes it to
# python3 -c: between the opening quote and the quote that closes it.
marker = "python3 -I -c '"
start = script.find(marker)
if start < 0:
    sys.exit("the migration runs no inline python3 -c program")
start += len(marker)
if script[start] != "\n":
    sys.exit("the inline program does not start on its own line")
start += 1
end = script.find("\n' \"", start)
if end < 0:
    sys.exit("the inline program has no closing quote line")
program = script[start:end]

problems = []
# A call, not a mention: the program's own comment names ET.indent() to say
# why it does not use it, so comment-only lines are skipped.
code_lines = [line for line in program.splitlines()
              if not line.lstrip().startswith("#")]
if any(".indent(" in line for line in code_lines):
    problems.append("the inline program calls .indent(, which Python 3.8 lacks")


def escape_attrib_38(text):
    """CPython 3.8's xml.etree.ElementTree._escape_attrib."""
    if "&" in text:
        text = text.replace("&", "&amp;")
    if "<" in text:
        text = text.replace("<", "&lt;")
    if ">" in text:
        text = text.replace(">", "&gt;")
    if "\"" in text:
        text = text.replace("\"", "&quot;")
    if "\r\n" in text:
        text = text.replace("\r\n", "\n")
    if "\r" in text:
        text = text.replace("\r", "\n")
    if "\n" in text:
        text = text.replace("\n", "&#10;")
    if "\t" in text:
        text = text.replace("\t", "&#09;")
    return text


# A channel file as xfconfd writes it: a property the theme drops, and kept
# properties whose values hold a CR, a CRLF, a tab and an LF.
FIXTURE = """<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
    <property name="snap_width" type="string" value="a&#13;b&#10;c&#9;d"/>
    <property name="mixed" type="string" value="x&#13;&#10;y"/>
    <property name="focus_delay" type="int" value="250"/>
  </property>
</channel>
"""


def run(label, escape):
    home = os.path.join(work, label)
    xml_dir = os.path.join(home, ".config", "xfce4", "xfconf",
                           "xfce-perchannel-xml")
    os.makedirs(xml_dir)
    path = os.path.join(xml_dir, "xfwm4.xml")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(FIXTURE)
    saved = ET._escape_attrib
    ET._escape_attrib = escape
    argv = sys.argv
    sys.argv = ["desktop-theme-migrate", home, xml_dir]
    try:
        exec(compile(program, script_path, "exec"), {"__name__": "__main__"})
    except SystemExit as exc:
        if exc.code not in (None, 0):
            problems.append("%s: the inline program exited %r"
                            % (label, exc.code))
    finally:
        sys.argv = argv
        ET._escape_attrib = saved
    with open(path, "rb") as fh:
        return fh.read()


data_38 = run("home-py38-escape", escape_attrib_38)
data_now = run("home-current", ET._escape_attrib)

# The bytes the running Python writes are the expected ones: a CR is &#13;
# next to the &#10; of an LF and the &#09; of a tab, never a newline.
if b'value="a&#13;b&#10;c&#09;d"' not in data_now:
    problems.append("the running Python wrote %r" % (data_now,))
if b'value="x&#13;&#10;y"' not in data_now:
    problems.append("the CRLF value is %r" % (data_now,))
# And 3.8's serialiser gives exactly the same bytes: this is what fails with
# the CR sentinel deleted, and what no other test catches.
if data_38 != data_now:
    problems.append("Python 3.8's serialiser writes different bytes: %r"
                    % (data_38,))
if b"\r" in data_38:
    problems.append("a raw CR is in the output")
root = ET.fromstring(data_38)
values = {prop.get("name"): prop.get("value") for prop in root.iter("property")}
if values.get("snap_width") != "a\rb\nc\td":
    problems.append("snap_width reads back %r" % (values.get("snap_width"),))
if values.get("mixed") != "x\r\ny":
    problems.append("mixed reads back %r" % (values.get("mixed"),))
if "theme" in values:
    problems.append("the theme property survived")
if values.get("focus_delay") != "250":
    problems.append("focus_delay reads back %r" % (values.get("focus_delay"),))

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass theme-migrate-cr-escaped
  else
    fail theme-migrate-cr-escaped "$(tr '\n' '|' <"$work/cr.out")"
  fi

  # 13. A real Python 3.8 (Ubuntu 20.04, JetPack 5) writes the same &#13; for
  # the whitespace fixture test 1 checks, run through the whole script.
  local py38
  py38="$(command -v python3.8 2>/dev/null || true)"
  if [ -z "$py38" ]; then
    skip theme-migrate-py38 "python3.8 is not on PATH"
  else
    home="$work/home-real-py38"
    xml="$home/.config/xfce4/xfconf/xfce-perchannel-xml"
    mkdir -p "$xml" "$work/py38-bin"
    ln -sf "$py38" "$work/py38-bin/python3"
    cat >"$xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme" type="string" value="Default"/>
    <property name="snap_width" type="string" value="10&#9;tab&#10;line&#13;cr"/>
    <property name="focus_delay" type="int" value="250"/>
  </property>
</channel>
EOF
    env -i PATH="$work/py38-bin:$TEST_PATH" HOME="$home" bash "$MIGRATE" \
      >"$work/py38.out" 2>"$work/py38.err"
    rc=$?
    problems=""
    if [ "$rc" != 0 ]; then
      problems+="exit $rc, stderr '$(tr '\n' '|' <"$work/py38.err")'; "
    fi
    if ! grep -qF 'value="10&#09;tab&#10;line&#13;cr"' "$xml/xfwm4.xml"; then
      problems+="the CR in snap_width did not round-trip: $(tr '\n' '|' <"$xml/xfwm4.xml"); "
    fi
    grep -q 'name="theme"' "$xml/xfwm4.xml" && problems+="the theme property survived; "
    grep -q 'name="focus_delay"' "$xml/xfwm4.xml" || problems+="focus_delay is gone; "
    if [ -z "$problems" ]; then
      pass theme-migrate-py38
    else
      fail theme-migrate-py38 "$problems"
    fi
  fi

  rm -rf "$work"
}

# --- the seccomp profile ----------------------------------------------------

test_seccomp_profile() {
  if python3 -I -c '
import json, sys

with open("deploy/seccomp/teknoir-desktop.json", encoding="utf-8") as fh:
    profile = json.load(fh)

problems = []

if profile.get("defaultAction") != "SCMP_ACT_ERRNO":
    problems.append("defaultAction is %r" % (profile.get("defaultAction"),))

arches = profile.get("architectures") or []
for want in ("SCMP_ARCH_X86_64", "SCMP_ARCH_AARCH64"):
    if want not in arches:
        problems.append("architecture %s missing" % want)

rules = profile.get("syscalls") or []
last = rules[-1] if rules else None
if last != {"names": ["chroot", "clone", "unshare"], "action": "SCMP_ACT_ALLOW"}:
    problems.append("last rule is not the sandbox rule: %r" % (last,))

forbidden = {"mount", "umount2", "setns", "bpf", "keyctl", "add_key",
             "kexec_load", "init_module"}
for rule in rules:
    if rule.get("action") != "SCMP_ACT_ALLOW" or rule.get("args"):
        continue
    bad = forbidden & set(rule.get("names") or [])
    if bad:
        problems.append("unconditional allow of %s" % ",".join(sorted(bad)))

clone3 = [r for r in rules if r.get("names") == ["clone3"]]
if (len(clone3) != 1 or clone3[0].get("action") != "SCMP_ACT_ERRNO"
        or clone3[0].get("errnoRet") != 38):
    problems.append("clone3 rule is not SCMP_ACT_ERRNO/38: %r" % (clone3,))

if problems:
    sys.exit("; ".join(problems))
' >"$TMP/seccomp.out" 2>&1; then
    pass seccomp-profile
  else
    fail seccomp-profile "$(tr '\n' '|' <"$TMP/seccomp.out")"
  fi
}

# --- the noVNC files --------------------------------------------------------

test_novnc_extra() {
  # mandatory.json pins the WebSocket target inside noVNC.
  if ! python3 -I -c '
import json, sys
with open("rootfs/opt/novnc-extra/mandatory.json", encoding="utf-8") as fh:
    data = json.load(fh)
if data.get("host") != "":
    sys.exit("host is %r, want the empty string" % (data.get("host"),))
if data.get("path") != "websockify":
    sys.exit("path is %r, want websockify" % (data.get("path"),))
' >"$TMP/mandatory.out" 2>&1; then
    fail novnc-mandatory-json "$(tr '\n' '|' <"$TMP/mandatory.out")"
    return
  fi
  pass novnc-mandatory-json

  # The image must copy it next to the client and drop the lite client, which
  # ignores mandatory.json.
  local problems="" want
  want='cp /opt/novnc-extra/mandatory.json /opt/novnc/mandatory.json'
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not '$want'; "
  want='/opt/novnc/vnc_lite.html'
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not remove $want; "
  if [ -z "$problems" ]; then
    pass dockerfile-novnc
  else
    fail dockerfile-novnc "$problems"
  fi

  # The notice banner script: it must exist and parse. Its behaviour is
  # test_notice_script below; this only catches a file that is not there.
  if [ ! -f "$NOTICE_JS" ]; then
    fail novnc-notice-script "$NOTICE_JS is missing"
  elif ! command -v node >/dev/null 2>&1; then
    skip novnc-notice-script "node is not on PATH"
  elif node --check "$NOTICE_JS" >"$TMP/notice-syntax.out" 2>&1; then
    pass novnc-notice-script
  else
    fail novnc-notice-script "$(tr '\n' '|' <"$TMP/notice-syntax.out")"
  fi

  # vnc.html declares no charset and websockify sends none, so Chrome decodes
  # this classic script as windows-1252: any non-ASCII byte is mojibake.
  if python3 -I -c 'import sys; open(sys.argv[1], "rb").read().decode("ascii")' "$NOTICE_JS" >"$TMP/notice-ascii.out" 2>&1; then
    pass novnc-notice-ascii
  else
    fail novnc-notice-ascii "$NOTICE_JS is not pure ASCII (use \\u escapes)"
  fi

  # The Dockerfile puts the script in the noVNC tree, loads it from vnc.html
  # before </head>, checks that the insert happened (the build fails when
  # </head> is not in the file), and symlinks the one notice file next to the
  # page. Exactly one file, never the directory: /run/desktop also holds
  # Xauthority and vnc.sock.
  problems=""
  want='cp /opt/novnc-extra/teknoir-notice.js /opt/novnc/teknoir-notice.js'
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not '$want'; "
  want='ln -s /run/desktop/notice.json /opt/novnc/teknoir-notice.json'
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not '$want'; "
  want='ln -s /run/desktop/agent.json /opt/novnc/teknoir-agent.json'
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not '$want'; "
  # Every ln in the Dockerfile, exactly: any other link (a /run/desktop
  # directory link however spelled, /run, a relative target, other flags)
  # fails here and has to be reviewed. COPY rootfs/ / keeps symlinks, so
  # rootfs/ must have none.
  local lns want_lns
  lns="$(grep -vE '^[[:space:]]*#' Dockerfile \
    | grep -E '(^|[[:space:];&|(/])ln([[:space:]]|$)' \
    | sed -E 's/^[[:space:]]*(&&[[:space:]]*)?//; s/[[:space:]]*\\$//')"
  want_lns=$'ln -s /run/desktop/notice.json /opt/novnc/teknoir-notice.json\nln -s /run/desktop/agent.json /opt/novnc/teknoir-agent.json\nln -s /usr/bin/Xtigervnc /usr/local/bin/Xvnc'
  # ... and the council stage's, the versioned OpenCode's /usr/local/bin entry.
  want_lns+=$'\nln -s /opt/opencode/${OPENCODE_VERSION}/opencode /usr/local/bin/opencode'
  # ... and the ansible commands, linked from the venv in a loop (the loop's
  # own semicolon stays on the line).
  want_lns+=$'\nln -s "/opt/ansible/bin/$t" "/usr/local/bin/$t";'
  # ... and teknoirbot-build, linked from the root-owned managed kit onto PATH.
  want_lns+=$'\nln -s /etc/teknoirbot/kit/skills/teknoir-k3s-apps/scripts/teknoirbot-build /usr/local/bin/teknoirbot-build'
  if [ "$lns" != "$want_lns" ]; then
    problems+="the Dockerfile's ln commands are not exactly the notice and Xvnc links: '$(printf '%s' "$lns" | tr '\n' ';')'; "
  fi
  if [ -n "$(find rootfs -type l -print -quit)" ]; then
    problems+="rootfs/ contains symlinks: $(find rootfs -type l | tr '\n' ' '); "
  fi
  # The script URL carries index.html's cache key "v": bumping v must also
  # change the script's URL, or a browser keeps running a cached old script
  # under a new vnc.html.
  local page_v
  page_v="$(sed -n 's/.*"v": "\([0-9][0-9]*\)".*/\1/p' rootfs/opt/novnc-extra/index.html)"
  [ -n "$page_v" ] || problems+="index.html has no \"v\" default; "
  # ... and both static URLs (the meta refresh and the Continue link) carry
  # the same number, so the page and the script tag cannot drift apart.
  local static_n static_v
  static_n="$(grep -o '&amp;v=[0-9][0-9]*' rootfs/opt/novnc-extra/index.html | wc -l)"
  static_v="$(grep -o '&amp;v=[0-9][0-9]*' rootfs/opt/novnc-extra/index.html | sort -u | tr '\n' ' ')"
  if [ "$static_n" != 2 ] || [ "$static_v" != "&amp;v=${page_v} " ]; then
    problems+="index.html's two static URLs do not both carry v=${page_v} (found '$static_v', $static_n of them); "
  fi
  want="s#</head>#<script src=\"teknoir-notice.js?v=${page_v}\" defer></script></head>#"
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not insert the script tag with v=${page_v} before </head>; "
  want="grep -qF '<script src=\"teknoir-notice.js?v=${page_v}\" defer></script>' /opt/novnc/vnc.html"
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not check the vnc.html insert; "
  local sed_line check_line
  sed_line="$(grep -nF 's#</head>#<script src="teknoir-notice.js?v=' Dockerfile | cut -d: -f1)"
  check_line="$(grep -nF "$want" Dockerfile | cut -d: -f1)"
  if [ -z "$sed_line" ] || [ -z "$check_line" ] || [ "$sed_line" -ge "$check_line" ]; then
    problems+="the vnc.html insert is not checked after the sed; "
  fi
  # The re-fetch on connect watches the noVNC_connected class, and three
  # comments rely on this build check: without it a noVNC upgrade that renames
  # the class silently kills the re-fetch.
  want="grep -qF 'classList.add(\"noVNC_connected\")' /opt/novnc/app/ui.js"
  grep -qF "$want" Dockerfile || problems+="Dockerfile does not check that noVNC still sets noVNC_connected; "
  if [ -z "$problems" ]; then
    pass dockerfile-notice
  else
    fail dockerfile-notice "$problems"
  fi
}

# --- the noVNC theme --------------------------------------------------------

# The page is styled by teknoir.css, which the Dockerfile links into vnc.html
# after noVNC's own input.css, and the build greps for every byte-exact string
# the seds anchor on. The CSS is read here as CSS (rules parsed, comments
# stripped), because a grep cannot tell a declaration inside a rule from one
# in a comment or in a neighbour's block.
test_novnc_theme() {
  if python3 -I - rootfs/opt/novnc-extra/teknoir.css >"$TMP/novnc-theme-css.out" 2>&1 <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, encoding="ascii") as fh:
    text = fh.read()

problems = []

# Comments first: a rule quoted in the header must not count as one.
stripped = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
if stripped.count("{") != stripped.count("}"):
    problems.append("%d braces open, %d close" % (
        stripped.count("{"), stripped.count("}")))

# The nine --novnc-* variables constants.css defines, remapped to tokens.
REMAPS = {
    "--novnc-grey": "#8C8C8C",
    "--novnc-lightgrey": "#3D3D3D",
    "--novnc-darkgrey": "#141414",
    "--novnc-buttongrey": "#1C1C1C",
    "--novnc-blue": "#3B61BF",
    "--novnc-lightblue": "#9DB4F7",
    "--novnc-darkblue": "#141414",
    "--novnc-green": "#2BC966",
    "--novnc-yellow": "#F5B02E",
}
for name, value in REMAPS.items():
    if not re.search(r"%s\s*:\s*%s\s*;" % (re.escape(name), re.escape(value)),
                     stripped):
        problems.append("%s is not remapped to %s" % (name, value))

# The font the page loads from app/styles/, and the mark it draws from
# app/images/: both are copied there by the Dockerfile.
if not re.search(r'font-family\s*:\s*"Hanken Grotesk"\s*;\s*'
                 r'src\s*:\s*url\("HankenGrotesk-VF\.ttf"\)', stripped):
    problems.append('no @font-face with src:url("HankenGrotesk-VF.ttf")')
if 'url("../images/teknoir-mark.svg")' not in stripped:
    problems.append('no url("../images/teknoir-mark.svg")')

# Rules as (selector list, body). A rule whose selector names
# #noVNC_container or #noVNC_status may paint them but never move them: the
# notice banner's room rule owns top, height and position, and a value here
# would compete with it. @font-face has no selectors and is skipped.
rule_re = re.compile(r"([^{}]+)\{([^{}]*)\}")
for selectors, body in rule_re.findall(stripped):
    selectors = selectors.strip()
    if selectors.startswith("@"):
        continue
    if "#noVNC_container" not in selectors and "#noVNC_status" not in selectors:
        continue
    for declaration in body.split(";"):
        name = declaration.split(":", 1)[0].strip().lower() if ":" in declaration else ""
        if name in ("top", "height", "position"):
            problems.append("%s sets %s, which the notice banner owns" % (
                selectors, name))

# The panel's unchecked toggles and boxes. input.css paints them #1C1C1C on
# the #171717 panel, where they are invisible; the theme's line-2 (#3D3D3D)
# is the fix, and the rule has to be scoped to .noVNC_panel so it cannot
# reach a control outside the panel.
toggle_rules = [(selectors.strip(), body) for selectors, body in
                rule_re.findall(stripped)
                if "input[type=checkbox]" in selectors and
                ":not(:checked)" in selectors]
if not toggle_rules:
    problems.append("no rule for the unchecked panel checkbox (fix 13)")
else:
    for selectors, body in toggle_rules:
        if ".noVNC_panel" not in selectors:
            problems.append("the unchecked checkbox rule is not scoped to "
                            ".noVNC_panel: %s" % selectors)
        if not re.search(r"background-color\s*:\s*#3D3D3D\s*;", body):
            problems.append("the unchecked checkbox is not line-2 (#3D3D3D): %s"
                            % body.strip())

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass novnc-theme-css
  else
    fail novnc-theme-css "$(tr '\n' '|' <"$TMP/novnc-theme-css.out")"
  fi

  # The build side: the copies, the link with the page's cache key, and a grep
  # for each sed. The greps are checked by line order: one that ran before its
  # sed would pass on stock markup and prove nothing, and one that is missing
  # lets a noVNC bump break the theme silently.
  if python3 -I - Dockerfile rootfs/opt/novnc-extra/index.html \
    >"$TMP/dockerfile-novnc-theme.out" 2>&1 <<'PY'
import re
import sys

dockerfile, index = sys.argv[1:]
with open(dockerfile, encoding="utf-8") as fh:
    text = fh.read()
with open(index, encoding="utf-8") as fh:
    page = fh.read()

problems = []

# The same cache key test_novnc_extra reads: one number for vnc.html, the
# notice script and the theme stylesheet.
match = re.search(r'"v":\s*"([0-9]+)"', page)
if not match:
    problems.append("index.html has no \"v\" default")
    page_v = None
else:
    page_v = match.group(1)

COPIES = [
    "cp /opt/novnc-extra/teknoir.css /opt/novnc/app/styles/teknoir.css",
    "cp /usr/local/share/fonts/teknoir/HankenGrotesk-VF.ttf "
    "/usr/local/share/fonts/teknoir/HankenGrotesk-OFL.txt /opt/novnc/app/styles/",
    "cp /usr/share/teknoir/teknoir-mark.svg "
    "/opt/novnc/app/images/teknoir-mark.svg",
]
for line in COPIES:
    if line not in text:
        problems.append("the Dockerfile does not '%s'" % line)

# Each sed and the grep that proves it wrote what it meant to. The greps are
# searched as whole lines, and the sed's line number has to stay below the
# grep's.
SEDS = [
    ("s#</head>#<script src=\"teknoir-notice.js?v=%s\" defer></script></head>#"
     % (page_v or "?",),
     "<script src=\"teknoir-notice.js?v=%s\" defer></script>"
     % (page_v or "?",)),
    ("s#<link rel=\"stylesheet\" href=\"app/styles/input.css\">"
     "#&<link rel=\"stylesheet\" href=\"app/styles/teknoir.css?v=%s\">#"
     % (page_v or "?",),
     "<link rel=\"stylesheet\" href=\"app/styles/teknoir.css?v=%s\">"
     % (page_v or "?",)),
    ("s#<link rel=\"icon\" type=\"image/x-icon\" "
     "href=\"app/images/icons/novnc.ico\">#"
     "<link rel=\"icon\" type=\"image/svg+xml\" "
     "href=\"app/images/teknoir-mark.svg\">#",
     "<link rel=\"icon\" type=\"image/svg+xml\" "
     "href=\"app/images/teknoir-mark.svg\">"),
    ('s|<meta name="theme-color" content="#313131">|'
     '<meta name="theme-color" content="#000000">|',
     '<meta name="theme-color" content="#000000">'),
    ('s|<title>noVNC</title>|<title>Teknoir desktop</title>|',
     '<title>Teknoir desktop</title>'),
    ('s|const PAGE_TITLE = "noVNC";|const PAGE_TITLE = "Teknoir desktop";|',
     'const PAGE_TITLE = "Teknoir desktop";'),
]
lines = text.splitlines()
for sed, grep_text in SEDS:
    sed_at = [n for n, line in enumerate(lines, 1) if "sed -i '" + sed + "'" in line]
    grep_at = [n for n, line in enumerate(lines, 1) if "grep -qF '" + grep_text + "'" in line]
    if not sed_at:
        problems.append("no sed for %r" % sed)
        continue
    if not grep_at:
        problems.append("no grep for %r after its sed" % grep_text)
        continue
    if min(grep_at) <= max(sed_at):
        problems.append("the grep for %r does not come after the sed" % grep_text)

# The markup teknoir.css and the page depend on: the six ids it styles, the
# two .noVNC_logo elements it turns into the mark, the status class it
# recolours and the variable set it remaps.
HOOKS = "for id in noVNC_control_bar noVNC_control_bar_handle noVNC_status " \
        "noVNC_connect_dlg noVNC_connect_button noVNC_transition; do " \
        'grep -qF "id=\\"$id\\"" /opt/novnc/vnc.html || exit 1; done'
if HOOKS not in text:
    problems.append("no build guard for the six noVNC ids teknoir.css styles")
if "[ \"$(grep -c 'class=\"noVNC_logo\"' /opt/novnc/vnc.html)\" = 2 ]" not in text:
    problems.append("no build guard that vnc.html has two .noVNC_logo elements")
for needle in ("grep -qF 'noVNC_status_warn' /opt/novnc/app/ui.js",
               "grep -qF -- '--novnc-blue' /opt/novnc/app/styles/constants.css"):
    if needle not in text:
        problems.append("no build guard %r" % needle)

# The font RUN copies /usr/local/share/fonts/teknoir/ into the page, so it has
# to come before this RUN.
font_run = re.search(r"^RUN printf .*?(?=\n\n)", text, re.M | re.S)
extra = text.find("cp /opt/novnc-extra/teknoir.css")
if not font_run:
    problems.append("no font install RUN")
elif extra < 0:
    problems.append("no noVNC theme RUN")
elif font_run.start() > extra:
    problems.append("the fonts are installed after the noVNC theme RUN")

if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass dockerfile-novnc-theme
  else
    fail dockerfile-novnc-theme "$(tr '\n' '|' <"$TMP/dockerfile-novnc-theme.out")"
  fi
}

# Debian's /etc/chromium.d/dev-shm adds --disable-dev-shm-usage whenever
# /dev/shm is under 3.8 GB, which would override the wrapper's 512 MiB rule
# and send Chromium's shared memory to the disk-backed /tmp.
test_dockerfile_dev_shm() {
  if grep -qF 'rm -f /etc/chromium.d/dev-shm' Dockerfile; then
    pass dockerfile-drops-debian-dev-shm
  else
    fail dockerfile-drops-debian-dev-shm \
      "the Dockerfile does not remove /etc/chromium.d/dev-shm"
  fi
}

# --- entrypoint dry-run vectors ---------------------------------------------

run_vector() {
  local file="$1"
  local name
  name="entrypoint-vector-$(basename "$file" .txt)"

  local env_spec="" want_exit="" want_stderr="" want_out="" line
  local first=1
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$first" = 1 ]; then
      first=0
      case "$line" in
        "ENV: "*)
          env_spec="${line#ENV: }"
          continue
          ;;
        *)
          fail "$name" "first line must be 'ENV: K=V ...', got '$line'"
          return
          ;;
      esac
    fi
    case "$line" in
      "EXIT: "*) want_exit="${line#EXIT: }" ;;
      "STDERR: "*) want_stderr="${line#STDERR: }" ;;
      *)
        if [ -n "$want_out" ]; then
          want_out+=$'\n'
        fi
        want_out+="$line"
        ;;
    esac
  done <"$file"

  local -a envs=()
  read -r -a envs <<<"$env_spec"

  # A clean environment: nothing from the caller's shell may leak in. The
  # stubbed df keeps the browser line's --disable-dev-shm-usage decision
  # deterministic.
  env -i PATH="$TEST_PATH" HOME=/home/desktop \
    "${envs[@]}" \
    bash "$ENTRYPOINT" >"$TMP/vector.out" 2>"$TMP/vector.err"
  local rc=$?

  local got_out got_err
  got_out="$(cat "$TMP/vector.out")"
  got_err="$(cat "$TMP/vector.err")"

  local problems=""

  if [ -n "$want_exit" ]; then
    if [ "$rc" != "$want_exit" ]; then
      problems+="exit $rc, want $want_exit; "
    fi
  elif [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi

  if [ -n "$want_stderr" ]; then
    if [ "$got_err" != "$want_stderr" ]; then
      problems+="stderr '$got_err', want '$want_stderr'; "
    fi
  elif [ -n "$got_err" ]; then
    problems+="unexpected stderr '$got_err'; "
  fi

  if [ -n "$want_out" ] && [ "$got_out" != "$want_out" ]; then
    problems+="stdout mismatch: got '$got_out'; "
  fi

  if [ -z "$problems" ]; then
    pass "$name"
  else
    fail "$name" "$problems"
  fi
}

test_entrypoint_vectors() {
  local file
  for file in test/vectors/*.txt; do
    [ -f "$file" ] || continue
    run_vector "$file"
  done
}

# --- the shared-desktop notice ----------------------------------------------

# The locale's name as locale -a prints it on this host: glibc says "C.utf8"
# and "en_US.utf8" for C.UTF-8 and en_US.UTF-8.
locale_available() {
  local want
  want="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '-')"
  locale -a 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -d '-' | grep -qx "$want"
}

# The notice (README "Notice banner") is one line in the dry-run output. The
# vector error-notice-control.txt carries a raw ESC byte; an "ENV: K=V ..."
# line is split with read -a on spaces, tabs and newlines, so those (and
# spaces inside a notice) are tested here instead.
test_notice() {
  local out err rc line dir="$TMP/notice-dry"
  mkdir -p "$dir"

  # Unset: nothing is added (the virtual-defaults vector already pins the rest
  # of the output byte for byte).
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    bash "$ENTRYPOINT" 2>/dev/null)"
  rc=$?
  local unset_out="$out"
  if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -q '^notice:'; then
    pass notice-unset
  else
    fail notice-unset "a notice line appeared without DESKTOP_NOTICE"
  fi

  # Trimmed, non-ASCII kept as characters, markup kept literally.
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE='  Hej då, scout <b>bot</b>  ' bash "$ENTRYPOINT" 2>/dev/null)"
  line="$(printf '%s\n' "$out" | sed -n 's/^notice: //p')"
  if [ "$(printf '%s\n' "$out" | grep -c '^notice: ')" = 1 ] &&
    [ "$line" = '{"text": "Hej då, scout <b>bot</b>"}' ] &&
    [ "$(printf '%s\n' "$out" | sed '$d')" = "$unset_out" ] &&
    [ "$(printf '%s\n' "$out" | tail -n 1)" = 'notice: {"text": "Hej då, scout <b>bot</b>"}' ]; then
    pass notice-dry-run-trimmed
  else
    fail notice-dry-run-trimmed "notice line '$line'"
  fi

  # 300 characters, each one two bytes in UTF-8: accepted, so the count is of
  # characters and not of bytes.
  local text300 text301
  text300="$(printf 'å%.0s' {1..300})"
  text301="${text300}å"
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE="$text300" bash "$ENTRYPOINT" 2>/dev/null)"
  line="$(printf '%s\n' "$out" | sed -n 's/^notice: //p')"
  if [ "$(printf '%s' "$text300" | wc -c)" -gt 300 ] &&
    python3 -I -c '
import json, sys
sys.exit(0 if json.loads(sys.argv[1])["text"] == sys.argv[2] else 1)
' "$line" "$text300" 2>/dev/null; then
    pass notice-length-300
  else
    fail notice-length-300 "the 300-character notice was not printed"
  fi

  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE="$text301" bash "$ENTRYPOINT" 2>"$dir/err")"
  rc=$?
  err="$(cat "$dir/err")"
  if [ "$rc" = 64 ] && [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (at most 300 characters)" ]; then
    pass notice-length-301
  else
    fail notice-length-301 "exit $rc, stderr '$err'"
  fi

  # Control characters inside are refused, not only the whitespace ones: the
  # rule is nothing below U+0020 and no U+007F, plus the C1 controls and
  # U+2028/U+2029. The stderr is compared exactly, as in the vectors.
  local name value
  local -a ctl_names=(tab newline cr soh esc del)
  local -a ctl_values=($'a\tb' $'a\nb' $'a\rb' $'a\x01b' $'a\x1bb' $'a\x7fb')
  local i
  for i in "${!ctl_names[@]}"; do
    name="${ctl_names[$i]}"
    value="${ctl_values[$i]}"
    out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
      DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$dir/err")"
    rc=$?
    err="$(cat "$dir/err")"
    if [ "$rc" = 64 ] &&
      [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (no control characters)" ]; then
      pass "notice-control-$name"
    else
      fail "notice-control-$name" "exit $rc, stderr '$err'"
    fi
  done

  # Values the C locale and a UTF-8 locale treat differently: C1 controls,
  # U+2028, invalid UTF-8 and a leading U+2028 (which a locale-sensitive trim
  # would remove). Each one must be refused the same way in both locales.
  local -a ref_names=(del soh c1 u2028 lead-u2028 not-utf8)
  local -a ref_values=($'a\x7fb' $'a\x01b' $'a\xc2\x85b' $'a\xe2\x80\xa8b' $'\xe2\x80\xa8ab' $'a\xffb')
  local -a ref_wants=(
    "no control characters" "no control characters" "no control characters"
    "no control characters" "no control characters" "not UTF-8"
  )
  local loc
  for loc in none C.UTF-8; do
    if [ "$loc" != none ] && ! locale_available "$loc"; then
      skip "notice-refused-all-$loc" "locale $loc is not installed on this host"
      continue
    fi
    for i in "${!ref_names[@]}"; do
      name="${ref_names[$i]}"
      value="${ref_values[$i]}"
      if [ "$loc" = none ]; then
        out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
          DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$dir/err")"
      else
        out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
          LC_ALL="$loc" DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$dir/err")"
      fi
      rc=$?
      err="$(cat "$dir/err")"
      if [ "$rc" = 64 ] &&
        [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (${ref_wants[$i]})" ]; then
        pass "notice-refused-$name-$loc"
      else
        fail "notice-refused-$name-$loc" "exit $rc, stderr '$err'"
      fi
    done
  done

  # A very long value is refused at once: bash's pattern trim is quadratic,
  # and 100000 trailing spaces would hold the start for over a minute.
  local long
  long="a$(printf '%*s' 100000 '')"
  out="$(timeout 10 env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE="$long" bash "$ENTRYPOINT" 2>"$dir/err")"
  rc=$?
  err="$(cat "$dir/err")"
  if [ "$rc" = 64 ] && [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (at most 300 characters)" ]; then
    pass notice-long-refused-fast
  else
    fail notice-long-refused-fast "exit $rc (124 = timed out), stderr '$err'"
  fi

  # The bound is exact, as the README says: 4096 bytes are still trimmed,
  # 4097 bytes are refused untrimmed.
  local at_bound
  at_bound="a$(printf '%*s' 4095 '')"
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE="$at_bound" bash "$ENTRYPOINT" 2>"$dir/err")"
  rc=$?
  if [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | grep '^notice:')" = 'notice: {"text": "a"}' ]; then
    pass notice-bound-4096-trimmed
  else
    fail notice-bound-4096-trimmed "exit $rc, stderr '$(cat "$dir/err")'"
  fi
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE="$at_bound " bash "$ENTRYPOINT" 2>"$dir/err")"
  rc=$?
  err="$(cat "$dir/err")"
  if [ "$rc" = 64 ] && [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (at most 300 characters)" ]; then
    pass notice-bound-4097-refused
  else
    fail notice-bound-4097-refused "exit $rc, stderr '$err'"
  fi

  # Whitespace only counts as unset, not as a one-space notice.
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_NOTICE='    ' bash "$ENTRYPOINT" 2>/dev/null)"
  rc=$?
  if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -q '^notice:'; then
    pass notice-whitespace-unset
  else
    fail notice-whitespace-unset "exit $rc, output '$out'"
  fi

  # Host mode has no notice file; it says so once and carries on.
  out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
    DESKTOP_MODE=host DESKTOP_NOTICE='shared desktop' bash "$ENTRYPOINT" 2>"$dir/err")"
  rc=$?
  err="$(cat "$dir/err")"
  if [ "$rc" = 0 ] && [ "$(printf '%s\n' "$err" | grep -c 'DESKTOP_NOTICE is ignored in host mode')" = 1 ] &&
    ! printf '%s\n' "$out" | grep -q '^notice:'; then
    pass notice-host-ignored
  else
    fail notice-host-ignored "exit $rc, stderr '$err', stdout '$out'"
  fi

  # Host mode does not validate what it ignores: a tab or 301 characters are
  # not an error there.
  for name in tab long; do
    if [ "$name" = tab ]; then value=$'a\tb'; else value="$text301"; fi
    out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
      DESKTOP_MODE=host DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$dir/err")"
    rc=$?
    err="$(cat "$dir/err")"
    if [ "$rc" = 0 ] && [ "$err" = "desktop-entrypoint: DESKTOP_NOTICE is ignored in host mode" ] &&
      ! printf '%s\n' "$out" | grep -q '^notice:'; then
      pass "notice-host-invalid-ignored-$name"
    else
      fail "notice-host-invalid-ignored-$name" "exit $rc, stderr '$err', stdout '$out'"
    fi
  done
}

# One notice dry run under one locale. NAME is the test name, WANT is
# "unset", "json:<text>" (one notice line holding that text) or
# "refused:<message>" (exit 64 and that reason on stderr).
notice_locale_case() {
  local name="$1" want="$2" value="$3" loc="$4" out rc err line
  if [ "$loc" = none ]; then
    out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
      DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$TMP/notice-locale.err")"
  else
    out="$(env -i PATH="$TEST_PATH" HOME=/home/desktop DESKTOP_DRY_RUN=1 \
      LC_ALL="$loc" DESKTOP_NOTICE="$value" bash "$ENTRYPOINT" 2>"$TMP/notice-locale.err")"
  fi
  rc=$?
  err="$(cat "$TMP/notice-locale.err")"
  case "$want" in
    unset)
      if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -q '^notice:'; then
        pass "$name"
      else
        fail "$name" "exit $rc, a notice line appeared: '$out'"
      fi
      ;;
    json:*)
      line="$(printf '%s\n' "$out" | sed -n 's/^notice: //p')"
      if [ "$(printf '%s\n' "$out" | grep -c '^notice: ')" = 1 ] &&
        python3 -I -c '
import json, sys
sys.exit(0 if json.loads(sys.argv[1])["text"] == sys.argv[2] else 1)
' "$line" "${want#json:}" 2>/dev/null; then
        pass "$name"
      else
        fail "$name" "exit $rc, notice line '$line'"
      fi
      ;;
    refused:*)
      if [ "$rc" = 64 ] &&
        [ "$err" = "desktop-entrypoint: invalid DESKTOP_NOTICE (${want#refused:})" ]; then
        pass "$name"
      else
        fail "$name" "exit $rc, stderr '$err'"
      fi
      ;;
  esac
}

# The notice rules are the same in every locale, and that is not automatic: a
# bash [[:space:]]/[[:cntrl:]] test follows the locale, and the image runs
# en_US.UTF-8 while the suite runs under env -i (C). C.UTF-8 has the same
# character classes as the image's en_US.UTF-8. A locale this host does not
# have is skipped, not failed.
test_notice_locale() {
  local loc text300 text301
  text300="$(printf 'å%.0s' {1..300})"
  text301="${text300}å"
  for loc in none C.UTF-8 en_US.UTF-8; do
    if [ "$loc" != none ] && ! locale_available "$loc"; then
      skip "notice-locale-$loc" "locale $loc is not installed on this host"
      continue
    fi
    notice_locale_case "notice-locale-trim-$loc" "json:Hej då" '  Hej då  ' "$loc"
    notice_locale_case "notice-locale-length-300-$loc" "json:$text300" "$text300" "$loc"
    notice_locale_case "notice-locale-length-301-$loc" "refused:at most 300 characters" "$text301" "$loc"
    notice_locale_case "notice-locale-tab-$loc" "refused:no control characters" $'a\tb' "$loc"
    notice_locale_case "notice-locale-del-$loc" "refused:no control characters" $'a\x7fb' "$loc"
    notice_locale_case "notice-locale-nel-$loc" "refused:no control characters" $'a\xc2\x85b' "$loc"
    notice_locale_case "notice-locale-u0080-$loc" "refused:no control characters" $'a\xc2\x80b' "$loc"
    notice_locale_case "notice-locale-u2028-$loc" "refused:no control characters" $'a\xe2\x80\xa8b' "$loc"
    notice_locale_case "notice-locale-u2029-$loc" "refused:no control characters" $'a\xe2\x80\xa9b' "$loc"
    notice_locale_case "notice-locale-not-utf8-$loc" "refused:not UTF-8" $'a\xffb' "$loc"
    # The trim is ASCII only: U+3000 is not whitespace here, so it stays.
    notice_locale_case "notice-locale-lead-u3000-$loc" "json:"$'\xe3\x80\x80'"hello" $'\xe3\x80\x80hello' "$loc"
    notice_locale_case "notice-locale-only-u3000-$loc" "json:"$'\xe3\x80\x80\xe3\x80\x80' $'\xe3\x80\x80\xe3\x80\x80' "$loc"
    notice_locale_case "notice-locale-blank-unset-$loc" unset $' \t ' "$loc"
  done
}

# The real write path, without a dry run. The entrypoint writes the notice at
# the head of the virtual start section, then runs mkdir -p /tmp/.X11-unix and
# reads the X cookie with od. Stubs stop it there: od exits 97, mkdir only
# records its arguments in $stop/calls, and rm records its arguments and
# deletes only paths inside $dir, so the run creates, changes or deletes
# nothing outside $dir (not the host's /tmp/.X11-unix, an X lock or socket).
# The first three runs must end with exit 97 and exactly the one mkdir call. A
# host with /run/desktop is skipped anyway: the shell's own redirections (the
# Xauthority write) cannot be stubbed if a change ever moves them before od.
test_notice_file() {
  local dir="$TMP/notice-run" file="$TMP/notice-run/notice.json" rc inode
  local stop="$TMP/bin-stop"
  local stop_path="$stop:$TEST_PATH"
  if [ -e /run/desktop ]; then
    skip notice-file "/run/desktop exists here, and a run that got past the od stub would write its Xauthority"
    return
  fi
  mkdir -p "$dir" "$stop"
  printf '#!/bin/sh\nexit 97\n' >"$stop/od"
  cat >"$stop/mkdir" <<'SH'
#!/bin/sh
printf 'mkdir %s\n' "$*" >>"$(dirname "$0")/calls"
SH
  cat >"$stop/rm" <<SH
#!/bin/sh
printf 'rm %s\n' "\$*" >>"\$(dirname "\$0")/calls"
# Record only, except a path inside this test's own notice dir: write_notice
# removes its temp file there when the move fails, and the result must be
# visible. Nothing outside that dir (the host's X lock or socket) is ever
# removed by this stub: only one path component directly inside $dir.
for arg in "\$@"; do
  case "\$arg" in
    "$dir"/*/* | "$dir"/. | "$dir"/..) ;;
    "$dir"/?*) /bin/rm -f -- "\$arg" ;;
  esac
done
SH
  chmod 0755 "$stop/od" "$stop/mkdir" "$stop/rm"
  local want_calls="mkdir -p /tmp/.X11-unix"

  : >"$stop/calls"
  : >"$TMP/notice-run.out"

  env -i PATH="$stop_path" HOME=/home/desktop DESKTOP_NOTICE='Hej då, "scout"' \
    DESKTOP_NOTICE_FILE="$file" bash "$ENTRYPOINT" >/dev/null 2>"$TMP/notice-run.err"
  rc=$?
  if [ "$rc" = 97 ] && [ "$(cat "$stop/calls")" = "$want_calls" ] && python3 -I -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
if data != {"text": "Hej då, \"scout\""}:
    sys.exit("content is %r" % (data,))
' "$file" >"$TMP/notice-run.out" 2>&1 &&
    [ "$(cat "$file")" = '{"text": "Hej då, \"scout\""}' ] &&
    [ "$(stat -c %a "$file")" = 644 ]; then
    pass notice-file-written
  else
    fail notice-file-written "exit $rc, calls '$(tr '\n' ';' <"$stop/calls")': $(tr '\n' '|' <"$TMP/notice-run.out") $(tr '\n' '|' <"$TMP/notice-run.err")"
  fi

  # A start with another notice replaces the file by a rename (a new inode),
  # never by rewriting it in place, and leaves no temp file next to it: the
  # temp file exists before the rename unlinks the old one, so the inode
  # always changes.
  inode="$(stat -c %i "$file" 2>/dev/null)"
  : >"$stop/calls"
  env -i PATH="$stop_path" HOME=/home/desktop DESKTOP_NOTICE='second' \
    DESKTOP_NOTICE_FILE="$file" bash "$ENTRYPOINT" >/dev/null 2>&1
  rc=$?
  if [ "$rc" = 97 ] && [ "$(cat "$stop/calls")" = "$want_calls" ] && [ -n "$inode" ] && [ "$(stat -c %i "$file" 2>/dev/null)" != "$inode" ] &&
    [ "$(cat "$file" 2>/dev/null)" = '{"text": "second"}' ] &&
    [ "$(find "$dir" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ]; then
    pass notice-file-replaced
  else
    fail notice-file-replaced "exit $rc, calls '$(tr '\n' ';' <"$stop/calls")', inode $inode -> $(stat -c %i "$file" 2>/dev/null), content '$(cat "$file" 2>/dev/null)', files: $(find "$dir" -mindepth 1 | tr '\n' ' ')"
  fi

  # Unset on the next start (the emptyDir survives a container restart): the
  # file is written as {"text": ""} instead, so the page never gets a 404, and
  # no temp file is left behind.
  : >"$stop/calls"
  env -i PATH="$stop_path" HOME=/home/desktop \
    DESKTOP_NOTICE_FILE="$file" bash "$ENTRYPOINT" >/dev/null 2>"$TMP/notice-unset.err"
  rc=$?
  if [ "$rc" = 97 ] && [ "$(cat "$stop/calls")" = "$want_calls" ] && [ -f "$file" ] && [ "$(cat "$file")" = '{"text": ""}' ] &&
    [ "$(stat -c %a "$file")" = 644 ] &&
    [ "$(find "$dir" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ]; then
    pass notice-file-cleared
  else
    fail notice-file-cleared "exit $rc, calls '$(tr '\n' ';' <"$stop/calls")', content '$(cat "$file" 2>/dev/null)', files: $(find "$dir" -mindepth 1 -maxdepth 1 -print | tr '\n' ' ')"
  fi

  # The emptyDir survives a restart, so the notice path may hold anything a
  # desktop user left there. A symlink to a directory is replaced, never
  # followed (plain mv -f would move the file into that directory and the page
  # would get a 404); a directory is refused loudly instead of swallowing the
  # file.
  local elsewhere="$TMP/notice-elsewhere"
  rm -f "$file"
  mkdir -p "$elsewhere"
  ln -s "$elsewhere" "$file"
  env -i PATH="$stop_path" HOME=/home/desktop DESKTOP_NOTICE='third' \
    DESKTOP_NOTICE_FILE="$file" bash "$ENTRYPOINT" >/dev/null 2>&1
  rc=$?
  if [ "$rc" = 97 ] && [ -f "$file" ] && [ ! -L "$file" ] &&
    [ "$(cat "$file")" = '{"text": "third"}' ] &&
    [ -z "$(find "$elsewhere" -mindepth 1 -print -quit)" ]; then
    pass notice-file-symlink-replaced
  else
    fail notice-file-symlink-replaced "exit $rc, $(find "$dir" "$elsewhere" -printf '%p %y; ')"
  fi
  rm -f "$file"
  mkdir "$file"
  env -i PATH="$stop_path" HOME=/home/desktop DESKTOP_NOTICE='fourth' \
    DESKTOP_NOTICE_FILE="$file" bash "$ENTRYPOINT" >/dev/null 2>"$TMP/notice-dir.err"
  rc=$?
  if [ "$rc" = 1 ] && grep -qF "cannot move the notice into $file" "$TMP/notice-dir.err" &&
    [ -z "$(find "$file" -mindepth 1 -print -quit)" ] &&
    [ "$(find "$dir" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ]; then
    pass notice-file-dir-refused
  else
    fail notice-file-dir-refused "exit $rc, $(tr '\n' '|' <"$TMP/notice-dir.err") $(find "$dir" | tr '\n' ' ')"
  fi
  rm -rf "$file"

  # Host mode writes no file, even with a notice set. A stand-in socket ends
  # the wait for the host desktop at once, and a stub websockify that exits 97
  # ends the run there. The timeout turns a bypassed stub (a noexec $TMP on a
  # host that has websockify) into a failure instead of a hang.
  local hdir="$TMP/notice-host" hsock="$TMP/notice-host.sock"
  mkdir -p "$hdir"
  printf '#!/bin/sh\nexit 97\n' >"$stop/websockify"
  chmod 0755 "$stop/websockify"
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$hsock"
  timeout 30 env -i PATH="$stop_path" HOME=/home/desktop DESKTOP_MODE=host DESKTOP_SOCKET="$hsock" \
    DESKTOP_NOTICE='shared desktop' DESKTOP_NOTICE_FILE="$hdir/notice.json" \
    bash "$ENTRYPOINT" >/dev/null 2>"$TMP/notice-host.err"
  rc=$?
  if [ "$rc" = 97 ] && [ -z "$(find "$hdir" -mindepth 1 -print -quit)" ]; then
    pass notice-file-host-none
  else
    fail notice-file-host-none "exit $rc, files: $(find "$hdir" -mindepth 1 | tr '\n' ' ')"
  fi
}

# --- browser wrapper --------------------------------------------------------

test_browser_wrapper() {
  local home="$TMP/wrapper-home" out rc err
  mkdir -p "$home"

  # auto (the default): the sandbox stays on, so no --no-sandbox, and nothing
  # is probed or started in a dry run.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    bash "$BROWSER" --autostart 2>"$TMP/wrapper.err")"
  rc=$?
  err="$(cat "$TMP/wrapper.err")"
  if [ "$rc" = 0 ] &&
    [[ "$out" == "RUN: chromium "* ]] &&
    [[ "$out" != *"--no-sandbox"* ]] &&
    [[ "$out" == *"--user-data-dir=$home/.config/chromium-desktop"* ]] &&
    [[ "$out" == *" about:blank" ]]; then
    pass browser-wrapper-auto
  else
    fail browser-wrapper-auto "exit $rc, stdout '$out', stderr '$err'"
  fi

  # on: required, and the probe is skipped in a dry run, so also no
  # --no-sandbox.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_SANDBOX=on bash "$BROWSER" --autostart 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == "RUN: chromium "* ]] && [[ "$out" != *"--no-sandbox"* ]]; then
    pass browser-wrapper-on
  else
    fail browser-wrapper-on "exit $rc, output '$out'"
  fi

  # off: the renderer sandbox is turned off explicitly.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_SANDBOX=off bash "$BROWSER" --autostart 2>/dev/null)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == *"--no-sandbox"* ]]; then
    pass browser-wrapper-off
  else
    fail browser-wrapper-off "exit $rc, output '$out'"
  fi

  # DESKTOP_BROWSER=false from the autostart: exit 0 and say nothing.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER=false bash "$BROWSER" --autostart 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [ -z "$out" ]; then
    pass browser-wrapper-disabled
  else
    fail browser-wrapper-disabled "exit $rc, output '$out'"
  fi

  # ... but from the application menu the user asked for a browser.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER=false bash "$BROWSER" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == "RUN: chromium "* ]]; then
    pass browser-wrapper-disabled-manual
  else
    fail browser-wrapper-disabled-manual "exit $rc, output '$out'"
  fi

  # An invalid sandbox value is a configuration error.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_SANDBOX=bogus bash "$BROWSER" 2>&1)"
  rc=$?
  if [ "$rc" = 64 ] && [[ "$out" == *"invalid DESKTOP_BROWSER_SANDBOX 'bogus'"* ]]; then
    pass browser-wrapper-invalid-sandbox
  else
    fail browser-wrapper-invalid-sandbox "exit $rc, output '$out'"
  fi

  # DESKTOP_BROWSER_FLAGS go in before the URL.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_FLAGS="--kiosk --lang=sv" DESKTOP_BROWSER_URL=https://example.com \
    bash "$BROWSER" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == *"--kiosk --lang=sv https://example.com" ]]; then
    pass browser-wrapper-flags
  else
    fail browser-wrapper-flags "exit $rc, output '$out'"
  fi

  # --disable-dev-shm-usage only when /dev/shm is under 512 MiB.
  out="$(env -i PATH="$SMALLSHM_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    bash "$BROWSER" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == *"--disable-dev-shm-usage"* ]]; then
    pass browser-wrapper-small-shm
  else
    fail browser-wrapper-small-shm "exit $rc, output '$out'"
  fi
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    bash "$BROWSER" 2>&1)"
  if [[ "$out" == *"--disable-dev-shm-usage"* ]]; then
    fail browser-wrapper-big-shm "the flag is passed with a 2 GiB /dev/shm"
  else
    pass browser-wrapper-big-shm
  fi

  # A positional http(s) URL (passed by xdg-open / XFCE WebBrowser helper) overrides DESKTOP_BROWSER_URL.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_URL=about:blank bash "$BROWSER" -- https://teknoir.github.io/docs 2>&1)"
  rc=$?
  local out_upper rc_upper
  out_upper="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_URL=about:blank bash "$BROWSER" -- HTTPS://teknoir.github.io/docs 2>&1)"
  rc_upper=$?
  if [ "$rc" = 0 ] && [[ "$out" == *" https://teknoir.github.io/docs" ]] &&
    [ "$rc_upper" = 0 ] && [[ "$out_upper" == *" HTTPS://teknoir.github.io/docs" ]]; then
    pass browser-wrapper-url-arg
  else
    fail browser-wrapper-url-arg "lower rc=$rc '$out'; upper rc=$rc_upper '$out_upper'"
  fi

  # Menu launch (`desktop-browser --` with no URL) still opens the default URL.
  out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
    DESKTOP_BROWSER_URL=about:blank bash "$BROWSER" -- 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == *" about:blank" ]]; then
    pass browser-wrapper-menu-dashdash
  else
    fail browser-wrapper-menu-dashdash "exit $rc, output '$out'"
  fi

  # Non-http(s) URLs, unknown flags, post-separator flags and extra URLs are refused with exit 64.
  local bad_rc=0 bad_ok=1
  for bad_case in "file:///etc/passwd" "javascript:alert(1)" "--bogus"; do
    out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
      bash "$BROWSER" "$bad_case" 2>&1)"
    bad_rc=$?
    if [ "$bad_rc" != 64 ]; then
      bad_ok=0
      fail browser-wrapper-bad-arg "arg '$bad_case': exit $bad_rc, output '$out'"
      break
    fi
  done
  if [ "$bad_ok" = 1 ]; then
    out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
      bash "$BROWSER" -- --autostart 2>&1)"
    bad_rc=$?
    if [ "$bad_rc" != 64 ]; then
      bad_ok=0
      fail browser-wrapper-bad-arg "-- --autostart: exit $bad_rc, output '$out'"
    fi
  fi
  if [ "$bad_ok" = 1 ]; then
    out="$(env -i PATH="$TEST_PATH" HOME="$home" DESKTOP_DRY_RUN=1 \
      bash "$BROWSER" https://a.example https://b.example 2>&1)"
    bad_rc=$?
    if [ "$bad_rc" = 64 ]; then
      pass browser-wrapper-bad-arg
    else
      fail browser-wrapper-bad-arg "two URLs: exit $bad_rc, output '$out'"
    fi
  fi
}

# The path that really starts Chromium: stub chromium/unshare/df/pgrep record
# what the wrapper does, so the argv Chromium gets (not just the dry-run line)
# is checked.
test_browser_live() {
  local livebin="$TMP/live-bin" home="$TMP/live-home"
  local chromium_args="$TMP/chromium.args" profile="$TMP/live-home/.config/chromium-desktop"
  mkdir -p "$livebin" "$home"
  printf '#!/bin/sh\necho " 1K-blocks"\necho " 2097152"\n' >"$livebin/df"
  printf '#!/bin/sh\nexit 1\n' >"$livebin/pgrep"
  chmod 0755 "$livebin/df" "$livebin/pgrep"
  # shellcheck disable=SC2016 # the stub expands "$@" at run time, not now
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s"\n' "$chromium_args" >"$livebin/chromium"
  printf '#!/bin/sh\nexit 0\n' >"$livebin/unshare"
  chmod 0755 "$livebin/chromium" "$livebin/unshare"
  local live_path="$livebin:$TEST_PATH"

  # 1. The sandbox probe succeeds: Chromium gets the flags and the URL, and
  #    never the word "chromium" (which it would open as a URL in a tab).
  rm -f "$chromium_args"
  env -i PATH="$live_path" HOME="$home" DESKTOP_BROWSER_URL=https://example.com \
    bash "$BROWSER" >"$TMP/live.out" 2>"$TMP/live.err"
  local rc=$? problems=""
  local -a got=()
  if [ -f "$chromium_args" ]; then
    mapfile -t got <"$chromium_args"
  fi
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ "${#got[@]}" -eq 0 ]; then
    problems+="Chromium was not started (no argv recorded); "
  else
    if [ "${got[0]}" != --no-first-run ]; then
      problems+="first argument '${got[0]}', want --no-first-run; "
    fi
    if [ "${got[${#got[@]} - 1]}" != "https://example.com" ]; then
      problems+="last argument '${got[${#got[@]} - 1]}', want the URL; "
    fi
    if printf '%s\n' "${got[@]}" | grep -qx "chromium"; then
      problems+="a bare 'chromium' argument was passed (Chromium opens it as a URL); "
    fi
  fi
  if [ -z "$problems" ]; then
    pass browser-live-argv
  else
    fail browser-live-argv "$problems argv '$(tr '\n' ' ' <"$chromium_args" 2>/dev/null)'"
  fi

  # 2. The probe fails (auto): exit 78, a message, and no Chromium at all.
  rm -f "$chromium_args"
  printf '#!/bin/sh\nexit 1\n' >"$livebin/unshare"
  env -i PATH="$live_path" HOME="$home" DESKTOP_BROWSER_URL=https://example.com \
    bash "$BROWSER" >"$TMP/live.out" 2>"$TMP/live.err"
  rc=$?
  local err
  err="$(cat "$TMP/live.err")"
  if [ "$rc" = 78 ] && [ ! -e "$chromium_args" ] &&
    [[ "$err" == *"Chromium not started"* ]]; then
    pass browser-live-sandbox-blocked
  else
    fail browser-live-sandbox-blocked "exit $rc, chromium.args present: $([ -e "$chromium_args" ] && echo yes || echo no), stderr '$err'"
  fi

  # 3. off: the probe is skipped, --no-sandbox is passed and the warning goes
  #    to stderr (the unshare stub still exits 1).
  rm -f "$chromium_args"
  env -i PATH="$live_path" HOME="$home" DESKTOP_BROWSER_SANDBOX=off \
    DESKTOP_BROWSER_URL=https://example.com bash "$BROWSER" \
    >"$TMP/live.out" 2>"$TMP/live.err"
  rc=$?
  err="$(cat "$TMP/live.err")"
  if [ "$rc" = 0 ] && [[ "$err" == *"warning: the Chromium renderer sandbox is off"* ]] &&
    grep -qx -- "--no-sandbox" "$chromium_args" 2>/dev/null; then
    pass browser-live-sandbox-off
  else
    fail browser-live-sandbox-off "exit $rc, stderr '$err', argv '$(tr '\n' ' ' <"$chromium_args" 2>/dev/null)'"
  fi

  # 4. Chromium's Singleton files are removed only when no Chromium of this
  #    user is running. A running one must keep them (and hand the new request
  #    to itself), or a second browser would write the same profile.
  printf '#!/bin/sh\nexit 0\n' >"$livebin/unshare"
  chmod 0755 "$livebin/unshare"
  local f
  local -a files=("$profile/SingletonLock" "$profile/SingletonSocket" "$profile/SingletonCookie")
  mkdir -p "$profile"
  for f in "${files[@]}"; do
    printf 'oldpod-1\n' >"$f"
  done
  printf '#!/bin/sh\nexit 0\n' >"$livebin/pgrep"
  chmod 0755 "$livebin/pgrep"
  env -i PATH="$live_path" HOME="$home" bash "$BROWSER" \
    >"$TMP/live.out" 2>"$TMP/live.err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  for f in "${files[@]}"; do
    [ -e "$f" ] || problems+="$(basename "$f") was removed while a Chromium was running; "
  done
  if [ -z "$problems" ]; then
    pass browser-singleton-kept
  else
    fail browser-singleton-kept "$problems"
  fi

  printf '#!/bin/sh\nexit 1\n' >"$livebin/pgrep"
  chmod 0755 "$livebin/pgrep"
  for f in "${files[@]}"; do
    printf 'oldpod-1\n' >"$f"
  done
  env -i PATH="$live_path" HOME="$home" bash "$BROWSER" \
    >"$TMP/live.out" 2>"$TMP/live.err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  for f in "${files[@]}"; do
    [ -e "$f" ] && problems+="$(basename "$f") was not removed with no Chromium running; "
  done
  if [ -z "$problems" ]; then
    pass browser-singleton-stale-removed
  else
    fail browser-singleton-stale-removed "$problems"
  fi
}

# The wrapper seeds a new Chromium profile with
# browser.custom_chrome_frame=false, so xfwm4 frames the window with the
# Teknoir title bar instead of Chromium's own opaque grey client-side frame.
# master_preferences never reaches a profile started with --no-first-run, so
# this is the only way in; only a new profile is seeded.
test_browser_profile_seed() {
  local bin="$TMP/seed-bin" work chromium_args profile prefs mode rc problems
  work="$(mktemp -d "${TMPDIR:-/var/tmp}/teknoir-browser-seed.XXXXXX")"
  chromium_args="$work/chromium.args"
  mkdir -p "$bin"
  # shellcheck disable=SC2016 # the stub expands "$@" at run time, not now
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s"\nexit 0\n' "$chromium_args" \
    >"$bin/chromium"
  printf '#!/bin/sh\nexit 0\n' >"$bin/unshare"
  printf '#!/bin/sh\nexit 1\n' >"$bin/pgrep"
  chmod 0755 "$bin/chromium" "$bin/unshare" "$bin/pgrep"
  local seed_path="$bin:$TEST_PATH" home

  # 1. A new profile: the seed is written, valid JSON, and Chromium starts.
  home="$work/home-new"
  profile="$home/.config/chromium-desktop"
  prefs="$profile/Default/Preferences"
  mkdir -p "$home"
  rm -f "$chromium_args"
  env -i PATH="$seed_path" HOME="$home" bash "$BROWSER" \
    >"$work/out" 2>"$work/err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ ! -e "$chromium_args" ]; then
    problems+="Chromium was not started; "
  fi
  if [ -f "$prefs" ]; then
    if ! python3 -I -c '
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    prefs = json.load(fh)
if prefs.get("browser", {}).get("custom_chrome_frame") is not False:
    sys.exit("custom_chrome_frame is not false")
' "$prefs" >"$work/seed-json.out" 2>&1; then
      problems+="$(tr '\n' '|' <"$work/seed-json.out"); "
    fi
  else
    problems+="no $prefs; "
  fi
  mode="$(stat -c '%a' "$profile/Default" 2>/dev/null || true)"
  if [ "$mode" != 700 ]; then
    problems+="the Default dir is mode '$mode', want 700; "
  fi
  if [ -z "$problems" ]; then
    pass browser-profile-seed
  else
    fail browser-profile-seed "$problems"
  fi

  # 2. An existing profile is the user's: byte for byte unchanged.
  home="$work/home-existing"
  profile="$home/.config/chromium-desktop"
  prefs="$profile/Default/Preferences"
  mkdir -p "$profile/Default"
  printf '{"profile":{"name":"mine"},"browser":{"custom_chrome_frame":true}}\n' \
    >"$prefs"
  cp "$prefs" "$work/prefs.before"
  rm -f "$chromium_args"
  env -i PATH="$seed_path" HOME="$home" bash "$BROWSER" \
    >"$work/out" 2>"$work/err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ ! -e "$chromium_args" ]; then
    problems+="Chromium was not started; "
  fi
  if ! cmp -s "$work/prefs.before" "$prefs"; then
    problems+="the existing Preferences changed; "
  fi
  if [ -z "$problems" ]; then
    pass browser-profile-seed-existing
  else
    fail browser-profile-seed-existing "$problems"
  fi

  # 3. A dry run writes nothing.
  home="$work/home-dry"
  rm -f "$chromium_args"
  env -i PATH="$seed_path" HOME="$home" DESKTOP_DRY_RUN=1 bash "$BROWSER" \
    >"$work/out" 2>"$work/err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ -e "$home/.config/chromium-desktop" ]; then
    problems+="a dry run wrote $home/.config/chromium-desktop; "
  fi
  if [ -z "$problems" ]; then
    pass browser-profile-seed-dry-run
  else
    fail browser-profile-seed-dry-run "$problems"
  fi

  # 4. A start refused for the sandbox (exit 78) writes nothing.
  home="$work/home-refused"
  printf '#!/bin/sh\nexit 1\n' >"$bin/unshare"
  chmod 0755 "$bin/unshare"
  rm -f "$chromium_args"
  env -i PATH="$seed_path" HOME="$home" bash "$BROWSER" \
    >"$work/out" 2>"$work/err"
  rc=$?
  problems=""
  if [ "$rc" != 78 ]; then
    problems+="exit $rc, want 78; "
  fi
  if [ -e "$home/.config/chromium-desktop" ]; then
    problems+="a refused start wrote $home/.config/chromium-desktop; "
  fi
  if [ -e "$chromium_args" ]; then
    problems+="Chromium was started; "
  fi
  if [ -z "$problems" ]; then
    pass browser-profile-seed-refused
  else
    fail browser-profile-seed-refused "$problems"
  fi
  printf '#!/bin/sh\nexit 0\n' >"$bin/unshare"
  chmod 0755 "$bin/unshare"

  # 5. A home the profile cannot be created under: one warning on stderr and
  #    Chromium still starts.
  home="$work/notadir/home"
  printf 'not a directory\n' >"$work/notadir"
  rm -f "$chromium_args"
  env -i PATH="$seed_path" HOME="$home" bash "$BROWSER" \
    >"$work/out" 2>"$work/err"
  rc=$?
  problems=""
  if [ "$rc" != 0 ]; then
    problems+="exit $rc, want 0; "
  fi
  if [ ! -e "$chromium_args" ]; then
    problems+="Chromium was not started; "
  fi
  if ! grep -qxF "desktop-browser: warning: could not seed the Chromium profile: $home/.config/chromium-desktop" \
    "$work/err"; then
    problems+="stderr '$(tr '\n' '|' <"$work/err")', want the seed warning; "
  fi
  if [ -z "$problems" ]; then
    pass browser-profile-seed-readonly
  else
    fail browser-profile-seed-readonly "$problems"
  fi

  rm -rf "$work"
}

# --- the desktop entries and the app menu -----------------------------------

test_desktop_entries() {
  local autostart="rootfs/etc/xdg/autostart/teknoir-browser.desktop"
  local menu="rootfs/usr/share/applications/teknoir-browser.desktop"
  local problems="" f

  for f in "$autostart" "$menu"; do
    if [ ! -f "$f" ]; then
      problems+="$f missing; "
      continue
    fi
    grep -q '^Type=Application$' "$f" || problems+="$f: no Type=Application; "
    grep -q '^Name=Web browser$' "$f" || problems+="$f: no Name=Web browser; "
    grep -qE '^Exec=/usr/local/bin/desktop-browser( |$)' "$f" ||
      problems+="$f: Exec does not run desktop-browser; "
  done
  grep -q '^Exec=/usr/local/bin/desktop-browser --autostart$' "$autostart" 2>/dev/null ||
    problems+="the autostart entry lacks --autostart; "
  grep -q '^X-GNOME-Autostart-enabled=true$' "$autostart" 2>/dev/null ||
    problems+="the autostart entry is not enabled; "
  grep -q '^NoDisplay=true$' "$autostart" 2>/dev/null ||
    problems+="the autostart entry is not hidden from the menu; "
  grep -q '^Categories=.*WebBrowser' "$menu" 2>/dev/null ||
    problems+="the menu entry is not in WebBrowser; "
  grep -q '^Icon=chromium$' "$menu" 2>/dev/null ||
    problems+="the menu entry has no chromium icon; "
  grep -q '^Exec=/usr/local/bin/desktop-browser -- %u$' "$menu" 2>/dev/null ||
    problems+="the menu entry does not forward %u; "
  grep -q '^MimeType=x-scheme-handler/http;x-scheme-handler/https;$' "$menu" 2>/dev/null ||
    problems+="the menu entry lacks http/https MimeType; "

  local helpers_rc="rootfs/etc/xdg/xfce4/helpers.rc"
  local helper="rootfs/usr/share/xfce4/helpers/teknoir-browser.desktop"
  local mimeapps="rootfs/etc/xdg/mimeapps.list"
  if [ -e "$helpers_rc" ]; then
    problems+="$helpers_rc must not overwrite Debian's xfce4-helpers file (patch WebBrowser in Dockerfile instead); "
  fi
  grep -qF "sed -i 's|^WebBrowser=.*|WebBrowser=teknoir-browser|' /etc/xdg/xfce4/helpers.rc" Dockerfile ||
    problems+="Dockerfile does not patch WebBrowser in /etc/xdg/xfce4/helpers.rc; "
  grep -qF "grep -q '^TerminalEmulator=' /etc/xdg/xfce4/helpers.rc" Dockerfile ||
    problems+="Dockerfile does not guard TerminalEmulator in /etc/xdg/xfce4/helpers.rc; "
  grep -qF "grep -q '^FileManager=' /etc/xdg/xfce4/helpers.rc" Dockerfile ||
    problems+="Dockerfile does not guard FileManager in /etc/xdg/xfce4/helpers.rc; "
  grep -q '^Type=X-XFCE-Helper$' "$helper" 2>/dev/null ||
    problems+="$helper lacks Type=X-XFCE-Helper; "
  grep -q '^X-XFCE-Category=WebBrowser$' "$helper" 2>/dev/null ||
    problems+="$helper lacks X-XFCE-Category=WebBrowser; "
  grep -q '^X-XFCE-Binaries=desktop-browser;$' "$helper" 2>/dev/null ||
    problems+="$helper lacks X-XFCE-Binaries=desktop-browser;; "
  grep -q '^X-XFCE-CommandsWithParameter=%B -- "%s";$' "$helper" 2>/dev/null ||
    problems+="$helper lacks X-XFCE-CommandsWithParameter; "
  grep -q '^x-scheme-handler/https=teknoir-browser\.desktop$' "$mimeapps" 2>/dev/null ||
    problems+="$mimeapps does not map https to teknoir-browser.desktop; "

  if [ -z "$problems" ]; then
    pass desktop-entries
  else
    fail desktop-entries "$problems"
  fi
}

# --- the manifests ----------------------------------------------------------

test_manifests() {
  if python3 -I -c '
import sys
import yaml


def load(path):
    with open(path, encoding="utf-8") as fh:
        return [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]


def only(docs, kind, path, problems):
    found = [d for d in docs if d.get("kind") == kind]
    if len(found) != 1:
        problems.append("%s: %d %s objects" % (path, len(found), kind))
        return None
    return found[0]


problems = []

for path, want in (("deploy/examples/virtual.yaml", "Localhost"),
                   ("deploy/examples/host.yaml", "RuntimeDefault")):
    docs = load(path)
    deployment = only(docs, "Deployment", path, problems)
    if deployment is not None:
        pod = deployment["spec"]["template"]["spec"]
        # No API token and no Service links in either mode: a page that
        # escapes the renderer, or a user in the terminal, must find no
        # credential in the pod. "is not False" makes a missing key fail too.
        for key in ("automountServiceAccountToken", "enableServiceLinks"):
            if pod.get(key) is not False:
                problems.append("%s: %s is %r, want false"
                                % (path, key, pod.get(key)))
        security = pod.get("securityContext") or {}
        profile = security.get("seccompProfile") or {}
        if profile.get("type") != want:
            problems.append("%s: seccompProfile type %r, want %r"
                            % (path, profile.get("type"), want))
        if want == "Localhost":
            if profile.get("localhostProfile") != "profiles/teknoir-desktop.json":
                problems.append("%s: localhostProfile %r"
                                % (path, profile.get("localhostProfile")))
        container = (pod.get("containers") or [{}])[0]
        caps = (container.get("securityContext") or {}).get("capabilities") or {}
        if caps.get("drop") != ["ALL"]:
            problems.append("%s: capabilities.drop is %r" % (path, caps.get("drop")))
        if security.get("runAsNonRoot") is not True:
            problems.append("%s: runAsNonRoot is not true" % path)

    policy = only(docs, "NetworkPolicy", path, problems)
    if policy is not None:
        spec = policy.get("spec") or {}
        if spec.get("policyTypes") != ["Ingress"]:
            problems.append("%s: NetworkPolicy policyTypes %r" % (path, spec.get("policyTypes")))
        if spec.get("ingress"):
            problems.append("%s: NetworkPolicy admits ingress rules" % path)
        if "podSelector" not in spec:
            problems.append("%s: NetworkPolicy has no podSelector" % path)

# Host mode: the pod only reads the host directory.
docs = load("deploy/examples/host.yaml")
deployment = only(docs, "Deployment", "deploy/examples/host.yaml", problems)
if deployment is not None:
    pod = deployment["spec"]["template"]["spec"]
    mounts = (pod.get("containers") or [{}])[0].get("volumeMounts") or []
    vnc = [m for m in mounts if m.get("name") == "vnc"]
    if len(vnc) != 1 or vnc[0].get("readOnly") is not True:
        problems.append("host.yaml: the vnc mount is not readOnly")
    volumes = [v for v in (pod.get("volumes") or []) if v.get("name") == "vnc"]
    if len(volumes) != 1 or (volumes[0].get("hostPath") or {}).get("path") != "/run/teknoir-desktop":
        problems.append("host.yaml: the vnc volume is not the hostPath /run/teknoir-desktop")

if problems:
    sys.exit("; ".join(problems))
' >"$TMP/manifests.out" 2>&1; then
    pass manifests
  else
    fail manifests "$(tr '\n' '|' <"$TMP/manifests.out")"
  fi
}

# --- the host unit ----------------------------------------------------------

test_host_unit() {
  local unit="host/teknoir-desktop.service" problems="" want
  for want in \
    'RuntimeDirectoryPreserve=yes' \
    'Restart=always' \
    'RestartPreventExitStatus=78' \
    'PrivateTmp=yes' \
    'RuntimeDirectory=teknoir-desktop' \
    'RuntimeDirectoryMode=0750' \
    'Group=teknoir-desktop'; do
    grep -qx "$want" "$unit" || problems+="missing $want; "
  done
  grep -qx 'Restart=on-failure' "$unit" && problems+="still Restart=on-failure; "
  grep -q '64080' "$unit" || problems+="the gid 64080 note is gone; "

  if [ -z "$problems" ]; then
    pass host-unit
  else
    fail host-unit "$problems"
  fi
}

# --- the host session script ------------------------------------------------

test_host_session() {
  local bindir="$TMP/session-bin" home="$TMP/session-home" rundir="$TMP/session-run"
  local out rc
  local bash_bin
  bash_bin="$(command -v bash)"
  mkdir -p "$bindir" "$home" "$rundir"
  # mkdir is the only command the script needs before it looks for a session;
  # a PATH with nothing else on it means no real session can start.
  ln -sf "$(command -v mkdir)" "$bindir/mkdir"

  # No desktop session: exit 78 (EX_CONFIG), and say what to install.
  out="$(env -i PATH="$bindir" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 78 ] && [[ "$out" == *"no desktop session found"*"install"* ]]; then
    pass host-session-no-session
  else
    fail host-session-no-session "exit $rc, output '$out'"
  fi

  # A session but no TigerVNC: also exit 78.
  printf '#!/bin/sh\nexit 0\n' >"$bindir/startxfce4"
  chmod 0755 "$bindir/startxfce4"
  out="$(env -i PATH="$bindir" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 78 ] && [[ "$out" == *"tigervnc-standalone-server"* ]]; then
    pass host-session-no-tigervnc
  else
    fail host-session-no-tigervnc "exit $rc, output '$out'"
  fi

  # Xtigervnc is preferred. The VNC stub never creates the socket, so the
  # script must notice that it died instead of waiting out the 15 s.
  #
  # The stubs behave like the real binaries: TigerVNC 1.15 (Debian 13) prints
  # nothing for -version, and -help carries the banner and the parameter list.
  # dbus-launch only runs once the socket is up; the stub just has to exist.
  local vncbin="$TMP/session-vnc-bin"
  mkdir -p "$vncbin"
  printf '#!/bin/sh\nexit 0\n' >"$vncbin/startxfce4"
  printf '#!/bin/sh\nexit 0\n' >"$vncbin/dbus-launch"
  cat >"$vncbin/Xtigervnc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -version) exit 0 ;;
  -help)
    echo "use: X [:<display>] [option]"
    echo "Xvnc TigerVNC 1.15.0 - built 2026-07-03"
    echo "  rfbunixpath      - Unix socket to listen for RFB protocol"
    exit 0
    ;;
esac
printf '%s\n' "$@" >"${XVNC_ARGS:-/dev/null}"
exit 1
SH
  cat >"$vncbin/Xvnc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -version) exit 0 ;;
  -help)
    echo "Xvnc RealVNC Enterprise Edition"
    echo "  -rfbport          - TCP port for RFB protocol"
    exit 0
    ;;
esac
exit 1
SH
  chmod 0755 "$vncbin/startxfce4" "$vncbin/Xtigervnc" "$vncbin/Xvnc" "$vncbin/dbus-launch"

  # The stub records its argv: the hardening flags must reach the X server.
  local xvnc_args="$TMP/xvnc.args"
  local want_log
  want_log="$(sed -n "s/^  -Log '\\(.*\\)'\$/\\1/p" host/teknoir-desktop-session)"
  rm -f "$xvnc_args"
  out="$(env -i PATH="$vncbin:/usr/bin:/bin" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    XVNC_ARGS="$xvnc_args" "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 1 ] && [[ "$out" == *"starting Xtigervnc on display :7"* ]] &&
    [[ "$out" == *"exited before creating"* ]] &&
    [ "$(grep -A1 -x -- -BlacklistTimeout "$xvnc_args" | tail -n1)" = 0 ] &&
    grep -qx -- -rfbunixpath "$xvnc_args" &&
    [ "$(grep -A1 -x -- -SecurityTypes "$xvnc_args" | tail -n1)" = None ] &&
    [ -n "$want_log" ] &&
    [ "$(grep -A1 -x -- -Log "$xvnc_args" | tail -n1)" = "$want_log" ] &&
    [[ "$want_log" == *"SConnection:stderr:0"* ]]; then
    pass host-session-prefers-xtigervnc
  else
    fail host-session-prefers-xtigervnc "exit $rc, output '$out', argv '$(tr '\n' ' ' <"$xvnc_args" 2>/dev/null)'"
  fi

  # An Xvnc that is not TigerVNC (RealVNC, TightVNC) is ignored: its binary
  # lacks -rfbunixpath.
  local realvncbin="$TMP/session-realvnc-bin"
  mkdir -p "$realvncbin"
  printf '#!/bin/sh\nexit 0\n' >"$realvncbin/startxfce4"
  printf '#!/bin/sh\nexit 0\n' >"$realvncbin/dbus-launch"
  cat >"$realvncbin/Xvnc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -version) exit 0 ;;
  -help)
    echo "Xvnc RealVNC Enterprise Edition"
    echo "  -rfbport          - TCP port for RFB protocol"
    exit 0
    ;;
esac
exit 1
SH
  chmod 0755 "$realvncbin/startxfce4" "$realvncbin/Xvnc" "$realvncbin/dbus-launch"

  out="$(env -i PATH="$realvncbin:/usr/bin:/bin" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 78 ] && [[ "$out" == *"ignoring Xvnc: not a TigerVNC server"* ]] &&
    [[ "$out" == *"tigervnc-standalone-server"* ]]; then
    pass host-session-ignores-realvnc
  else
    fail host-session-ignores-realvnc "exit $rc, output '$out'"
  fi

  # Fedora/RHEL ship TigerVNC as Xvnc only. Its -version is silent (as on
  # 1.15) and -help carries the banner and rfbunixpath, so it must be taken.
  local xvnconlybin="$TMP/session-xvnc-bin"
  mkdir -p "$xvnconlybin"
  printf '#!/bin/sh\nexit 0\n' >"$xvnconlybin/startxfce4"
  printf '#!/bin/sh\nexit 0\n' >"$xvnconlybin/dbus-launch"
  cat >"$xvnconlybin/Xvnc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -version) exit 0 ;;
  -help)
    echo "use: X [:<display>] [option]"
    echo "Xvnc TigerVNC 1.15.0 - built 2026-07-03"
    echo "  rfbunixpath      - Unix socket to listen for RFB protocol"
    exit 0
    ;;
esac
exit 1
SH
  chmod 0755 "$xvnconlybin/startxfce4" "$xvnconlybin/Xvnc" "$xvnconlybin/dbus-launch"

  out="$(env -i PATH="$xvnconlybin:/usr/bin:/bin" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 1 ] && [[ "$out" == *"starting Xvnc on display :7"* ]]; then
    pass host-session-tigervnc-xvnc-only
  else
    fail host-session-tigervnc-xvnc-only "exit $rc, output '$out'"
  fi

  # A session and TigerVNC but no xauth: exit 78 (not the 127 that
  # Restart=always would retry every 5 s) and name the package.
  local noxauthbin="$TMP/session-noxauth-bin"
  mkdir -p "$noxauthbin"
  ln -sf "$(command -v mkdir)" "$noxauthbin/mkdir"
  cp "$vncbin/startxfce4" "$vncbin/Xtigervnc" "$vncbin/dbus-launch" "$noxauthbin/"
  out="$(env -i PATH="$noxauthbin" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 78 ] && [[ "$out" == *"install xauth"* ]]; then
    pass host-session-no-xauth
  else
    fail host-session-no-xauth "exit $rc, output '$out'"
  fi

  # The same without dbus-launch (xauth stubbed): exit 78, install dbus-x11.
  rm -f "$noxauthbin/dbus-launch"
  printf '#!/bin/sh\nexit 0\n' >"$noxauthbin/xauth"
  chmod 0755 "$noxauthbin/xauth"
  out="$(env -i PATH="$noxauthbin" HOME="$home" RUNTIME_DIRECTORY="$rundir" \
    "$bash_bin" host/teknoir-desktop-session 2>&1)"
  rc=$?
  if [ "$rc" = 78 ] && [[ "$out" == *"install dbus-x11"* ]]; then
    pass host-session-no-dbus-launch
  else
    fail host-session-no-dbus-launch "exit $rc, output '$out'"
  fi

  # The X display's cookie is created before Xvnc starts, mode 0600 and out of
  # RUNDIR.
  local xauth="$home/.teknoir-desktop.Xauthority"
  if [ -f "$xauth" ] && [ -s "$xauth" ] && [ "$(stat -c %a "$xauth")" = 600 ] &&
    [ ! -e "$rundir/.teknoir-desktop.Xauthority" ]; then
    pass host-session-xauthority
  else
    fail host-session-xauthority "no 0600 cookie at $xauth"
  fi
}

# --- the host session theme switch -------------------------------------------

# One run of the session script under a private PATH. The stubs go one step
# further than the ones above: the fake Xvnc publishes the socket, so the
# script gets past it; dbus-launch runs the session in place; and the session
# stub writes its environment to $SESSION_ENV, which is what the assertions
# read. $THEME_ORDER records the order the migration and the session ran in.
theme_session_run() {
  local bindir=$1 home=$2 rundir=$3
  shift 3
  env -i PATH="$bindir" HOME="$home" RUNTIME_DIRECTORY="$rundir" "$@" \
    "$(command -v bash)" host/teknoir-desktop-session
}

# The session's value of one variable, from the env dump the stub wrote.
theme_session_env() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null
}

test_host_session_theme() {
  local base="$TMP/session-theme"
  local tools_dir="$base/tools"
  local xfce_bin="$base/xfce-bin" mate_bin="$base/mate-bin"
  local xdg="$base/xdg" migrate_ok="$base/migrate-ok" migrate_fail="$base/migrate-fail"
  local pgrep_running="$base/pgrep-running" pgrep_idle="$base/pgrep-idle"
  local out rc problems f home rundir envfile order

  rm -rf "$base"
  mkdir -p "$tools_dir" "$xfce_bin" "$mate_bin" "$xdg" "$pgrep_running" "$pgrep_idle"
  # python3 makes the fake Xvnc's socket a real AF_UNIX socket: the script
  # waits for -S, and a plain file never satisfies it. id is what the running-
  # session check passes to pgrep; without a pgrep on the private PATH (every
  # test below but the two pgrep ones) that check is skipped before id runs.
  for f in mkdir od tr rm chgrp chmod hostname sleep env python3 id; do
    ln -sf "$(command -v "$f")" "$tools_dir/$f"
  done
  # The two pgrep outcomes the theme switch has to tell apart; each records
  # its arguments in $PGREP_LOG, so the test can assert the exact query.
  cat >"$pgrep_running/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$PGREP_LOG"
exit 0
SH
  cat >"$pgrep_idle/pgrep" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$PGREP_LOG"
exit 1
SH
  chmod 0755 "$pgrep_running/pgrep" "$pgrep_idle/pgrep"
  printf '#!/bin/sh\nexit 0\n' >"$tools_dir/xauth"
  cat >"$tools_dir/dbus-launch" <<'SH'
#!/bin/sh
# The stub session: drop the option the real dbus-launch consumes.
case "${1:-}" in --exit-with-session) shift ;; esac
exec "$@"
SH
  cat >"$tools_dir/Xtigervnc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -version) exit 0 ;;
  -help)
    echo "use: X [:<display>] [option]"
    echo "Xvnc TigerVNC 1.15.0 - built 2026-07-03"
    echo "  rfbunixpath      - Unix socket to listen for RFB protocol"
    exit 0
    ;;
esac
sock=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-rfbunixpath" ] && sock="$arg"
  prev="$arg"
done
[ -n "$sock" ] || exit 1
exec python3 -c '
import socket
import sys
import time
server = socket.socket(socket.AF_UNIX)
server.bind(sys.argv[1])
time.sleep(60)
' "$sock"
SH
  cat >"$xfce_bin/startxfce4" <<'SH'
#!/bin/sh
env >"$SESSION_ENV"
printf 'session\n' >>"$THEME_ORDER"
exit 0
SH
  cat >"$mate_bin/mate-session" <<'SH'
#!/bin/sh
env >"$SESSION_ENV"
printf 'session\n' >>"$THEME_ORDER"
exit 0
SH
  cat >"$migrate_ok" <<'SH'
#!/bin/sh
printf 'migrate\n' >>"$THEME_ORDER"
exit 0
SH
  printf '#!/bin/sh\nexit 1\n' >"$migrate_fail"
  chmod 0755 "$tools_dir/xauth" "$tools_dir/dbus-launch" "$tools_dir/Xtigervnc" \
    "$xfce_bin/startxfce4" "$mate_bin/mate-session" "$migrate_ok" "$migrate_fail"

  # 1. No TEKNOIR_DESKTOP_THEME: exactly today's behaviour. The migration
  # override is set on purpose; nothing must run or be logged.
  home="$base/home-none" rundir="$base/run-none" envfile="$base/env-none" order="$base/order-none"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  if [ -f "$envfile" ]; then
    grep -q '^GTK_THEME=' "$envfile" && problems+="the session got GTK_THEME; "
    grep -q '^XDG_CONFIG_DIRS=' "$envfile" && problems+="the session got XDG_CONFIG_DIRS; "
  else
    problems+="the session did not run; "
  fi
  grep -qx migrate "$order" 2>/dev/null && problems+="the migration ran; "
  if [[ "$out" == *"theme teknoir"* || "$out" == *"ignoring TEKNOIR_DESKTOP_THEME"* ]]; then
    problems+="logged about the theme: $(printf '%s' "$out" | tr '\n' '|')"
  fi
  # And a value that was given reaches the session untouched.
  home="$base/home-none-given" rundir="$base/run-none-given" envfile="$base/env-none-given"
  mkdir -p "$home" "$rundir"
  theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$base/order-none-given" \
    XDG_CONFIG_DIRS=/a:/b \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" >/dev/null 2>&1
  if [ "$(theme_session_env "$envfile" XDG_CONFIG_DIRS)" != "/a:/b" ]; then
    problems+="given XDG_CONFIG_DIRS became '$(theme_session_env "$envfile" XDG_CONFIG_DIRS)'; "
  fi
  if [ -z "$problems" ]; then
    pass host-session-theme-none
  else
    fail host-session-theme-none "$problems"
  fi

  # 2. teknoir + XFCE: the xdg directory goes in front of XDG_CONFIG_DIRS
  # (keeping a value that was already there), the migration runs once before
  # the session, and GTK_THEME is not set.
  home="$base/home-xfce" rundir="$base/run-xfce" envfile="$base/env-xfce" order="$base/order-xfce"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  if [ "$(theme_session_env "$envfile" XDG_CONFIG_DIRS)" != "$xdg:/etc/xdg" ]; then
    problems+="session XDG_CONFIG_DIRS '$(theme_session_env "$envfile" XDG_CONFIG_DIRS)', want '$xdg:/etc/xdg'; "
  fi
  grep -q '^GTK_THEME=' "$envfile" 2>/dev/null && problems+="the session got GTK_THEME; "
  if [ "$(tr '\n' ' ' <"$order" 2>/dev/null)" != "migrate session " ]; then
    problems+="order '$(tr '\n' ' ' <"$order" 2>/dev/null)', want migrate before session; "
  fi
  [[ "$out" == *"theme teknoir: XFCE defaults from $xdg"* ]] || problems+="no 'XFCE defaults from' line; "
  if [ -z "$problems" ]; then
    pass host-session-theme-xfce
  else
    fail host-session-theme-xfce "$problems"
  fi

  # 2b. The same with a value that was already there: it is kept behind ours.
  home="$base/home-xfce-given" rundir="$base/run-xfce-given" envfile="$base/env-xfce-given"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$base/order-xfce-given" \
    XDG_CONFIG_DIRS=/a:/b \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  if [ "$(theme_session_env "$envfile" XDG_CONFIG_DIRS)" != "$xdg:/a:/b" ]; then
    problems+="session XDG_CONFIG_DIRS '$(theme_session_env "$envfile" XDG_CONFIG_DIRS)', want '$xdg:/a:/b'; "
  fi
  if [ -z "$problems" ]; then
    pass host-session-theme-xdg-given
  else
    fail host-session-theme-xdg-given "$problems"
  fi

  # 2c. A local XFCE session of this user is running (pgrep finds xfconfd): the
  # migration is not run - its xfconfd would write the old values back - the
  # wait is logged, and the session still gets the theme's config dirs.
  home="$base/home-xfce-running" rundir="$base/run-xfce-running"
  envfile="$base/env-xfce-running" order="$base/order-xfce-running"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$pgrep_running:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    PGREP_LOG="$base/pgrep-running.log" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  [ "$(cat "$base/pgrep-running.log" 2>/dev/null)" = "-u $(id -u) -x xfconfd" ] ||
    problems+="pgrep got '$(tr '\n' '|' <"$base/pgrep-running.log" 2>/dev/null)', want '-u $(id -u) -x xfconfd'; "
  if [ "$(tr '\n' ' ' <"$order" 2>/dev/null)" = "migrate session " ]; then
    problems+="the migration ran under a running XFCE session; "
  fi
  [ -f "$envfile" ] || problems+="the session did not run; "
  [[ "$out" == *"theme teknoir: an XFCE session of this user is already running (xfconfd); the migration waits for a start without one"* ]] ||
    problems+="no 'already running' line: $(printf '%s' "$out" | tr '\n' '|'); "
  if [ "$(theme_session_env "$envfile" XDG_CONFIG_DIRS)" != "$xdg:/etc/xdg" ]; then
    problems+="session XDG_CONFIG_DIRS '$(theme_session_env "$envfile" XDG_CONFIG_DIRS)', want '$xdg:/etc/xdg'; "
  fi
  if [ -z "$problems" ]; then
    pass host-session-theme-xfconfd-running
  else
    fail host-session-theme-xfconfd-running "$problems"
  fi

  # 2d. pgrep present but finding no xfconfd: the migration runs as before.
  home="$base/home-xfce-idle" rundir="$base/run-xfce-idle"
  envfile="$base/env-xfce-idle" order="$base/order-xfce-idle"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$pgrep_idle:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    PGREP_LOG="$base/pgrep-idle.log" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  [ "$(cat "$base/pgrep-idle.log" 2>/dev/null)" = "-u $(id -u) -x xfconfd" ] ||
    problems+="pgrep got '$(tr '\n' '|' <"$base/pgrep-idle.log" 2>/dev/null)', want '-u $(id -u) -x xfconfd'; "
  if [ "$(tr '\n' ' ' <"$order" 2>/dev/null)" != "migrate session " ]; then
    problems+="order '$(tr '\n' ' ' <"$order" 2>/dev/null)', want migrate before session; "
  fi
  [[ "$out" == *"already running"* ]] && problems+="logged a running session with no xfconfd; "
  if [ -z "$problems" ]; then
    pass host-session-theme-xfconfd-idle
  else
    fail host-session-theme-xfconfd-idle "$problems"
  fi

  # 3. A failed migration only logs: the desktop still starts.
  home="$base/home-migrate-fail" rundir="$base/run-migrate-fail" envfile="$base/env-migrate-fail"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$base/order-migrate-fail" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_fail" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  [[ "$out" == *"theme migration failed"* ]] || problems+="no 'theme migration failed' line; "
  [ -f "$envfile" ] || problems+="the session did not run; "
  if [ -z "$problems" ]; then
    pass host-session-theme-migrate-failed
  else
    fail host-session-theme-migrate-failed "$problems"
  fi

  # 4. No xdg directory on the device: unthemed, and the migration is not run.
  home="$base/home-xdg-missing" rundir="$base/run-xdg-missing" envfile="$base/env-xdg-missing"
  order="$base/order-xdg-missing"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$base/no-such-xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  [[ "$out" == *"is missing; the desktop starts unthemed"* ]] || problems+="no 'starts unthemed' line; "
  grep -q '^XDG_CONFIG_DIRS=' "$envfile" 2>/dev/null && problems+="the session got XDG_CONFIG_DIRS; "
  grep -qx migrate "$order" 2>/dev/null && problems+="the migration ran; "
  [ -f "$envfile" ] || problems+="the session did not run; "
  if [ -z "$problems" ]; then
    pass host-session-theme-xdg-missing
  else
    fail host-session-theme-xdg-missing "$problems"
  fi

  # 5. A session that is not XFCE gets the GTK colours only.
  home="$base/home-mate" rundir="$base/run-mate" envfile="$base/env-mate" order="$base/order-mate"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$mate_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    TEKNOIR_DESKTOP_THEME=teknoir \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0; "
  [ "$(theme_session_env "$envfile" GTK_THEME)" = Teknoir ] || problems+="session GTK_THEME '$(theme_session_env "$envfile" GTK_THEME)', want Teknoir; "
  grep -q '^XDG_CONFIG_DIRS=' "$envfile" 2>/dev/null && problems+="the session got XDG_CONFIG_DIRS; "
  grep -qx migrate "$order" 2>/dev/null && problems+="the migration ran; "
  [[ "$out" == *"GTK colours only for mate-session"* ]] || problems+="no 'GTK colours only' line; "
  if [ -z "$problems" ]; then
    pass host-session-theme-gtk-only
  else
    fail host-session-theme-gtk-only "$problems"
  fi

  # 6. An unknown value is logged and ignored, and is never exit 78.
  home="$base/home-bogus" rundir="$base/run-bogus" envfile="$base/env-bogus" order="$base/order-bogus"
  mkdir -p "$home" "$rundir"
  out="$(theme_session_run "$xfce_bin:$tools_dir" "$home" "$rundir" \
    SESSION_ENV="$envfile" THEME_ORDER="$order" \
    TEKNOIR_DESKTOP_THEME=bogus \
    TEKNOIR_DESKTOP_THEME_XDG="$xdg" \
    TEKNOIR_DESKTOP_THEME_MIGRATE="$migrate_ok" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc, want 0 (never 78); "
  [[ "$out" == *"ignoring TEKNOIR_DESKTOP_THEME=bogus"* ]] || problems+="no 'ignoring' line; "
  grep -q '^GTK_THEME=' "$envfile" 2>/dev/null && problems+="the session got GTK_THEME; "
  grep -q '^XDG_CONFIG_DIRS=' "$envfile" 2>/dev/null && problems+="the session got XDG_CONFIG_DIRS; "
  grep -qx migrate "$order" 2>/dev/null && problems+="the migration ran; "
  if [ -z "$problems" ]; then
    pass host-session-theme-bogus
  else
    fail host-session-theme-bogus "$problems"
  fi

  rm -rf "$base"
}

# --- the host-mode bundle ----------------------------------------------------

# A Dockerfile with the fake fonts' real hashes: the tool reads the font pins
# from it and the bytes from --fonts-from, so the test needs no network.
host_bundle_dockerfile() {
  local fonts=$1 dest=$2
  local hanken hanken_ofl jetbrains jetbrains_ofl
  hanken="$(sha256sum "$fonts/HankenGrotesk-VF.ttf" | cut -d' ' -f1)"
  hanken_ofl="$(sha256sum "$fonts/HankenGrotesk-OFL.txt" | cut -d' ' -f1)"
  jetbrains="$(sha256sum "$fonts/JetBrainsMono-VF.ttf" | cut -d' ' -f1)"
  jetbrains_ofl="$(sha256sum "$fonts/JetBrainsMono-OFL.txt" | cut -d' ' -f1)"
  cat >"$dest" <<EOF
ARG GOOGLE_FONTS_COMMIT=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
ARG HANKEN_GROTESK_SHA256=$hanken
ARG HANKEN_GROTESK_OFL_SHA256=$hanken_ofl
ARG JETBRAINS_MONO_SHA256=$jetbrains
ARG JETBRAINS_MONO_OFL_SHA256=$jetbrains_ofl

ADD https://raw.githubusercontent.com/google/fonts/\${GOOGLE_FONTS_COMMIT}/ofl/hankengrotesk/HankenGrotesk%5Bwght%5D.ttf /tmp/fonts/HankenGrotesk-VF.ttf
ADD https://raw.githubusercontent.com/google/fonts/\${GOOGLE_FONTS_COMMIT}/ofl/hankengrotesk/OFL.txt /tmp/fonts/HankenGrotesk-OFL.txt
ADD https://raw.githubusercontent.com/google/fonts/\${GOOGLE_FONTS_COMMIT}/ofl/jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf /tmp/fonts/JetBrainsMono-VF.ttf
ADD https://raw.githubusercontent.com/google/fonts/\${GOOGLE_FONTS_COMMIT}/ofl/jetbrainsmono/OFL.txt /tmp/fonts/JetBrainsMono-OFL.txt
EOF
}

# The tool, always offline and always allowed a dirty tree (this suite may run
# in one); the extra arguments are --out and the error cases' variants.
host_bundle_run() {
  local fonts=$1 dockerfile=$2
  shift 2
  python3 -I tools/host-bundle.py --fonts-from "$fonts" --dockerfile "$dockerfile" \
    --allow-dirty "$@"
}

test_host_bundle() {
  local work="$TMP/host-bundle"
  local fonts="$work/fonts" df="$work/Dockerfile"
  local out="$work/out" out2="$work/out2" rc f problems summary commit
  rm -rf "$work"
  mkdir -p "$fonts"
  for f in HankenGrotesk-VF.ttf HankenGrotesk-OFL.txt JetBrainsMono-VF.ttf \
    JetBrainsMono-OFL.txt; do
    printf 'fake font %s\n' "$f" >"$fonts/$f"
  done
  host_bundle_dockerfile "$fonts" "$df"

  # 1. The happy path: the exact file list, the modes, a checksum file that
  # checks, the commit, byte-identical xdg sources, and nothing image-only.
  summary="$(host_bundle_run "$fonts" "$df" --out "$out" 2>&1)"
  rc=$?
  problems=""
  [ "$rc" = 0 ] || problems+="exit $rc '$summary'; "
  {
    printf '%s\n' \
      SOURCE SHA256SUMS \
      teknoir-desktop-session teknoir-desktop.service \
      theme/desktop-theme-migrate theme/teknoir-mark.svg \
      theme/fonts/HankenGrotesk-OFL.txt theme/fonts/HankenGrotesk-VF.ttf \
      theme/fonts/JetBrainsMono-OFL.txt theme/fonts/JetBrainsMono-VF.ttf \
      theme/xdg/xfce4/panel/default.xml \
      theme/xdg/xfce4/terminal/terminalrc \
      theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml \
      theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-terminal.xml \
      theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml \
      theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml
    # The theme tree is what git publishes, not what the checkout holds: the
    # tool copies git ls-files, so an ignored editor file must not count.
    git ls-files --cached --others --exclude-standard -- \
      rootfs/usr/share/themes/Teknoir |
      sed 's#^rootfs/usr/share/themes/Teknoir/#theme/themes/Teknoir/#'
  } | sort >"$work/expected"
  if [ -d "$out" ]; then
    (cd "$out" && find . -type f -printf '%P\n' | sort) >"$work/actual"
  else
    : >"$work/actual"
  fi
  cmp -s "$work/expected" "$work/actual" ||
    problems+="file list differs: $(diff "$work/expected" "$work/actual" | head -5 | tr '\n' '|'); "
  for f in teknoir-desktop-session theme/desktop-theme-migrate; do
    [ "$(stat -c %a "$out/$f" 2>/dev/null)" = 755 ] || problems+="$f is $(stat -c %a "$out/$f" 2>/dev/null), want 755; "
  done
  while IFS= read -r f; do
    case $f in teknoir-desktop-session | theme/desktop-theme-migrate) continue ;; esac
    [ "$(stat -c %a "$out/$f" 2>/dev/null)" = 644 ] || problems+="$f is $(stat -c %a "$out/$f" 2>/dev/null), want 644; "
  done < <(cd "$out" 2>/dev/null && find . -type f -printf '%P\n')
  find "$out" -type d -exec stat -c %a {} + 2>/dev/null >"$work/dir-modes"
  grep -qvx 755 "$work/dir-modes" && problems+="a directory is not 0755; "
  if ! (cd "$out" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
    problems+="sha256sum -c SHA256SUMS failed; "
  fi
  grep -qx 'repo: teknoir/teknoir-desktop' "$out/SOURCE" 2>/dev/null ||
    problems+="SOURCE has no repo line; "
  commit="$(git rev-parse HEAD)"
  grep -qx "commit: $commit" "$out/SOURCE" 2>/dev/null ||
    problems+="SOURCE has no commit: $commit; "
  for f in xsettings xfwm4 xfce4-terminal xfce4-desktop; do
    cmp -s "$out/theme/xdg/xfce4/xfconf/xfce-perchannel-xml/$f.xml" \
      "rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/$f.xml" ||
      problems+="$f.xml is not the image's; "
  done
  # The panel file is the image's with exactly one line added: the clock's
  # pre-4.18 digital-format key (and nothing else moves).
  diff -u "$PANEL_DEFAULT" "$out/theme/xdg/xfce4/panel/default.xml" \
    >"$work/panel.diff" 2>&1
  if [ $? -ne 1 ]; then
    problems+="default.xml does not differ from the image's: $(tr '\n' '|' <"$work/panel.diff"); "
  else
    [ "$(grep -c '^+[^+]' "$work/panel.diff")" = 1 ] ||
      problems+="default.xml has $(grep -c '^+[^+]' "$work/panel.diff") added lines, want 1; "
    [ "$(grep -c '^-[^-]' "$work/panel.diff")" = 0 ] ||
      problems+="default.xml lost lines; "
    grep -qxF '+      <property name="digital-format" type="string" value="%H:%M"/>' \
      "$work/panel.diff" || problems+="the added line is not the clock's digital-format; "
  fi
  python3 -I -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' \
    "$out/theme/xdg/xfce4/panel/default.xml" 2>"$work/panel-parse.err" ||
    problems+="default.xml does not parse: $(tr '\n' '|' <"$work/panel-parse.err"); "
  # xfce4-terminal 0.8's terminalrc: the channel's settings, keyed the other
  # way, in file order - every line asserted.
  cat >"$work/terminalrc.expected" <<'EOF'
[Configuration]
ColorForeground=#F2F1EE
ColorBackground=#000000
ColorCursor=#8CA7F2
ColorCursorUseDefault=FALSE
ColorSelection=#FFFFFF
ColorSelectionBackground=#3B61BF
ColorSelectionUseDefault=FALSE
ColorBoldIsBright=FALSE
ColorPalette=#2A2A2A;#FA5A5A;#2BC966;#F5B02E;#6F90EA;#C25BA6;#2BB8C4;#C7C5BF;#8C8C8C;#FC8C8C;#6BD994;#F8C86D;#9AB1F0;#D48CC1;#6BCDD6;#F2F1EE
FontUseSystem=FALSE
FontName=JetBrains Mono 10
ScrollingBar=TERMINAL_SCROLLBAR_NONE
MiscMenubarDefault=FALSE
MiscDefaultGeometry=100x30
EOF
  cmp -s "$work/terminalrc.expected" "$out/theme/xdg/xfce4/terminal/terminalrc" ||
    problems+="terminalrc differs: $(diff "$work/terminalrc.expected" "$out/theme/xdg/xfce4/terminal/terminalrc" 2>&1 | tr '\n' '|'); "
  for f in \
    theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml \
    theme/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml \
    theme/fonts/local.conf theme/gtk-3.0/settings.ini; do
    [ -e "$out/$f" ] && problems+="$f must not be in the bundle; "
  done
  [[ "$summary" == *"commit ${commit:0:8}"* ]] ||
    problems+="summary names no commit: '$summary'; "
  if [ -z "$problems" ]; then
    pass host-bundle
  else
    fail host-bundle "$problems"
  fi

  # 2. Determinism: two runs, the same bytes.
  host_bundle_run "$fonts" "$df" --out "$out2" >/dev/null 2>&1
  if cmp -s "$out/SHA256SUMS" "$out2/SHA256SUMS"; then
    pass host-bundle-deterministic
  else
    fail host-bundle-deterministic "SHA256SUMS differs between two runs"
  fi

  # 3. A re-run into the same directory replaces the theme tree.
  printf 'stray\n' >"$out/theme/stray"
  summary="$(host_bundle_run "$fonts" "$df" --out "$out" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] && [ ! -e "$out/theme/stray" ] &&
    (cd "$out" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1); then
    pass host-bundle-rerun
  else
    fail host-bundle-rerun "exit $rc '$summary', stray '$( [ -e "$out/theme/stray" ] && echo still there)'"
  fi

  # 4. A directory holding anything else is refused, untouched.
  local foreign="$work/foreign"
  mkdir -p "$foreign"
  printf 'mine\n' >"$foreign/README"
  summary="$(host_bundle_run "$fonts" "$df" --out "$foreign" 2>&1)"
  rc=$?
  if [ "$rc" = 2 ] && [[ "$summary" == *README* ]] &&
    [ "$(ls -A "$foreign")" = README ]; then
    pass host-bundle-foreign-entry
  else
    fail host-bundle-foreign-entry "exit $rc '$summary', entries '$(ls -A "$foreign")'"
  fi

  # 5. A font whose bytes do not match the pin: exit 1 and nothing changes.
  local good_sum
  good_sum="$(sha256sum "$out/SHA256SUMS")"
  cp "$fonts/JetBrainsMono-VF.ttf" "$work/jetbrains-mono.bak"
  printf 'tampered\n' >"$fonts/JetBrainsMono-VF.ttf"
  summary="$(host_bundle_run "$fonts" "$df" --out "$out" 2>&1)"
  rc=$?
  mv "$work/jetbrains-mono.bak" "$fonts/JetBrainsMono-VF.ttf"
  if [ "$rc" = 1 ] && [[ "$summary" == *JetBrainsMono-VF.ttf*sha256* ]] &&
    [ "$(sha256sum "$out/SHA256SUMS")" = "$good_sum" ]; then
    pass host-bundle-font-mismatch
  else
    fail host-bundle-font-mismatch "exit $rc '$summary'"
  fi

  # 6. A Dockerfile without one ADD line, and one without one ARG: exit 2.
  problems=""
  grep -v 'JetBrainsMono%5Bwght%5D' "$df" >"$work/Dockerfile.noadd"
  summary="$(host_bundle_run "$fonts" "$work/Dockerfile.noadd" --out "$work/out-noadd" 2>&1)"
  rc=$?
  [ "$rc" = 2 ] || problems+="no ADD line: exit $rc '$summary'; "
  [ -e "$work/out-noadd" ] && problems+="no ADD line wrote $work/out-noadd; "
  grep -v '^ARG JETBRAINS_MONO_SHA256=' "$df" >"$work/Dockerfile.noarg"
  summary="$(host_bundle_run "$fonts" "$work/Dockerfile.noarg" --out "$work/out-noarg" 2>&1)"
  rc=$?
  [ "$rc" = 2 ] || problems+="no ARG: exit $rc '$summary'; "
  [ -e "$work/out-noarg" ] && problems+="no ARG wrote $work/out-noarg; "
  if [ -z "$problems" ]; then
    pass host-bundle-dockerfile-errors
  else
    fail host-bundle-dockerfile-errors "$problems"
  fi

  # 7. The dirty-tree decision, in a temporary git repo made of copies: this
  # suite may itself run in a dirty tree, so the check cannot be observed here.
  local repo="$work/repo" repo_out="$work/repo-out" repo_out2="$work/repo-out2"
  mkdir -p "$repo/tools" "$repo/host" "$repo/rootfs/usr/share/teknoir" \
    "$repo/rootfs/usr/local/bin" "$repo/rootfs/usr/share/themes" \
    "$repo/rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml" \
    "$repo/rootfs/etc/xdg/xfce4/panel"
  cp tools/host-bundle.py "$repo/tools/"
  cp host/teknoir-desktop-session host/teknoir-desktop.service "$repo/host/"
  cp -R rootfs/usr/share/themes/Teknoir "$repo/rootfs/usr/share/themes/"
  cp rootfs/usr/share/teknoir/teknoir-mark.svg "$repo/rootfs/usr/share/teknoir/"
  cp rootfs/usr/local/bin/desktop-theme-migrate "$repo/rootfs/usr/local/bin/"
  cp rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/*.xml \
    "$repo/rootfs/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/"
  cp rootfs/etc/xdg/xfce4/panel/default.xml "$repo/rootfs/etc/xdg/xfce4/panel/"
  cp "$df" "$repo/Dockerfile"
  # The throwaway repo must not depend on anyone's global config: no signing,
  # no hooks, an identity of its own.
  (cd "$repo" && git init -q && git add -A &&
    git -c commit.gpgsign=false -c core.hooksPath=/dev/null \
      -c user.name=test -c user.email=test@example.invalid commit -qm init)
  problems=""
  summary="$(python3 -I "$repo/tools/host-bundle.py" --fonts-from "$fonts" \
    --out "$repo_out" 2>&1)"
  rc=$?
  [ "$rc" = 0 ] || problems+="clean tree: exit $rc '$summary'; "
  grep -qx 'dirty: true' "$repo_out/SOURCE" 2>/dev/null &&
    problems+="clean tree: SOURCE says dirty; "
  printf '# a local change\n' >>"$repo/host/teknoir-desktop-session"
  summary="$(python3 -I "$repo/tools/host-bundle.py" --fonts-from "$fonts" \
    --out "$repo_out2" 2>&1)"
  rc=$?
  [ "$rc" = 2 ] || problems+="dirty tree without --allow-dirty: exit $rc, want 2; "
  [[ "$summary" == *host/teknoir-desktop-session* ]] ||
    problems+="dirty refusal names no path: '$summary'; "
  [ -e "$repo_out2" ] && problems+="dirty tree wrote $repo_out2; "
  summary="$(python3 -I "$repo/tools/host-bundle.py" --fonts-from "$fonts" \
    --allow-dirty --out "$repo_out2" 2>&1)"
  rc=$?
  [ "$rc" = 0 ] || problems+="dirty tree with --allow-dirty: exit $rc '$summary'; "
  grep -qx 'dirty: true' "$repo_out2/SOURCE" 2>/dev/null ||
    problems+="dirty tree: SOURCE does not say dirty; "
  if [ -z "$problems" ]; then
    pass host-bundle-dirty
  else
    fail host-bundle-dirty "$problems"
  fi

  # 8. A replace that fails part way leaves the old bundle whole: a read-only
  # theme directory makes the first move-aside fail, and the rollback has to
  # restore the two entries it had already parked, not empty --out.
  # Root ignores the directory's mode, so the move-aside would not fail; the
  # interrupt cases below cover the same rollback there.
  local out4="$work/out-readonly" leftovers
  if [ "$(id -u)" = 0 ]; then
    skip host-bundle-failed-replace "running as root: a 0555 directory does not stop root"
  else
  host_bundle_run "$fonts" "$df" --out "$out4" >/dev/null 2>&1
  (cd "$out4" && find . -type f -printf '%P\n' | sort) >"$work/ro-before"
  chmod 0555 "$out4/theme"
  summary="$(host_bundle_run "$fonts" "$df" --out "$out4" 2>&1)"
  rc=$?
  chmod 0755 "$out4/theme"
  problems=""
  [ "$rc" = 2 ] || problems+="exit $rc '$summary', want 2; "
  if ! (cd "$out4" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1); then
    problems+="the old bundle's SHA256SUMS no longer check; "
  fi
  (cd "$out4" && find . -type f -printf '%P\n' | sort) >"$work/ro-after"
  cmp -s "$work/ro-before" "$work/ro-after" ||
    problems+="the file list changed: $(diff "$work/ro-before" "$work/ro-after" | head -5 | tr '\n' '|'); "
  leftovers="$(find "$work" -maxdepth 1 -name '.host-bundle*')"
  [ -z "$leftovers" ] || problems+="left a temporary directory behind: $leftovers; "
  if [ -z "$problems" ]; then
    pass host-bundle-failed-replace
  else
    fail host-bundle-failed-replace "$problems"
  fi
  fi

  # 9. Ctrl-C in the middle of the replace: the test-only fault hook raises
  # KeyboardInterrupt before the n-th rename. Five entries are moved aside
  # first, so n=1 is before any move, n=2 after one move-aside, n=6 the first
  # move-in and n=10 the last one (the fifth entry moved in). A marker file in
  # the old theme shows that the rollback puts the parked entries back whole:
  # it must survive every case, with the old file list unchanged and no backup
  # directory left behind.
  local out5="$work/out-interrupt"
  host_bundle_run "$fonts" "$df" --out "$out5" >/dev/null 2>&1
  problems=""
  for n in 1 2 6 7 10; do
    printf 'old marker\n' >"$out5/theme/old-marker"
    (cd "$out5" && find . -type f -printf '%P\n' | sort) >"$work/interrupt-before"
    summary="$(env HOST_BUNDLE_TEST_FAIL_AT="$n" python3 -I tools/host-bundle.py \
      --fonts-from "$fonts" --dockerfile "$df" --allow-dirty --out "$out5" 2>&1)"
    rc=$?
    [ "$rc" -ne 0 ] || problems+="n=$n: exit 0 '$summary', want non-zero; "
    [ -f "$out5/theme/old-marker" ] || problems+="n=$n: theme/old-marker is gone; "
    (cd "$out5" && find . -type f -printf '%P\n' | sort) >"$work/interrupt-after"
    cmp -s "$work/interrupt-before" "$work/interrupt-after" ||
      problems+="n=$n: the file list changed: $(diff "$work/interrupt-before" "$work/interrupt-after" | head -5 | tr '\n' '|'); "
    if ! (cd "$out5" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1); then
      problems+="n=$n: the old bundle's SHA256SUMS no longer check; "
    fi
    leftovers="$(find "$work" -maxdepth 1 -name '.host-bundle*')"
    [ -z "$leftovers" ] || problems+="n=$n: left a temporary directory behind: $leftovers; "
  done
  if [ -z "$problems" ]; then
    pass host-bundle-interrupt
  else
    fail host-bundle-interrupt "$problems"
  fi

  # 10. An --out that is a symlink, or that sits inside rootfs/ or host/, is
  # refused before anything is written.
  problems=""
  ln -s "$work/out-link-target" "$work/out-link"
  summary="$(host_bundle_run "$fonts" "$df" --out "$work/out-link" 2>&1)"
  rc=$?
  [ "$rc" = 2 ] || problems+="symlink --out: exit $rc '$summary', want 2; "
  [ -e "$work/out-link-target" ] && problems+="symlink --out wrote its target; "
  for f in rootfs/usr/share/teknoir/bundle-test host/bundle-test; do
    summary="$(host_bundle_run "$fonts" "$df" --out "$f" 2>&1)"
    rc=$?
    [ "$rc" = 2 ] || problems+="--out $f: exit $rc '$summary', want 2; "
    if [ -e "$f" ]; then
      problems+="--out $f was written; "
      rm -rf "$f"
    fi
  done
  if [ -z "$problems" ]; then
    pass host-bundle-refused-out
  else
    fail host-bundle-refused-out "$problems"
  fi

  # 10b. A parent the tool cannot write into makes the temporary directory
  # fail: a configuration error like the rest - exit 2, one message, no
  # traceback (which would be exit 1, the font mismatch's), nothing written.
  # Root ignores the mode, so the case is skipped there.
  local roparent="$work/ro-parent"
  if [ "$(id -u)" = 0 ]; then
    skip host-bundle-unwritable-parent "running as root: a 0555 directory does not stop root"
  else
    mkdir -p "$roparent"
    chmod 0555 "$roparent"
    summary="$(host_bundle_run "$fonts" "$df" --out "$roparent/out" 2>&1)"
    rc=$?
    chmod 0755 "$roparent"
    problems=""
    [ "$rc" = 2 ] || problems+="exit $rc '$summary', want 2; "
    [[ "$summary" == *"cannot create a temporary directory in $roparent"* ]] ||
      problems+="the message does not name the parent: '$summary'; "
    [[ "$summary" != *Traceback* ]] || problems+="a traceback was printed: '$summary'; "
    [ -e "$roparent/out" ] && problems+="it wrote $roparent/out; "
    [ -z "$(find "$roparent" -mindepth 1)" ] ||
      problems+="it left entries in $roparent: $(find "$roparent" -mindepth 1 | tr '\n' ' '); "
    if [ -z "$problems" ]; then
      pass host-bundle-unwritable-parent
    else
      fail host-bundle-unwritable-parent "$problems"
    fi
  fi

  # 11. A file git ignores is not part of the tree the bundle copies: an
  # editor's *~ under the theme is skipped, and --out still builds.
  local zz="rootfs/usr/share/themes/Teknoir/gtk-3.0/zz-test.css~"
  problems=""
  if ! git check-ignore -q -- "$zz"; then
    problems+="the repository does not ignore $zz, so the test cannot run; "
  else
    printf 'ignored\n' >"$zz"
    summary="$(host_bundle_run "$fonts" "$df" --out "$work/out-ignored" 2>&1)"
    rc=$?
    [ "$rc" = 0 ] || problems+="exit $rc '$summary'; "
    [ -e "$work/out-ignored/theme/themes/Teknoir/gtk-3.0/zz-test.css~" ] &&
      problems+="the ignored file was bundled; "
    rm -f "$zz"
  fi
  if [ -z "$problems" ]; then
    pass host-bundle-ignored-file
  else
    fail host-bundle-ignored-file "$problems"
  fi

  # 12. A source file git does not publish is a configuration error: in the
  # temporary repository of test 7, ignore the migration and drop it from the
  # index, and the build refuses with exit 2 instead of bundling a missing or
  # stale file.
  problems=""
  if ! (
    cd "$repo" &&
      printf 'desktop-theme-migrate\n' >>.gitignore &&
      git add .gitignore &&
      git rm -q --cached rootfs/usr/local/bin/desktop-theme-migrate &&
      git -c commit.gpgsign=false -c core.hooksPath=/dev/null \
        -c user.name=test -c user.email=test@example.invalid commit -qm ignore
  ) >"$work/ignored-repo.log" 2>&1; then
    problems+="could not prepare the ignored-source repository: $(tr '\n' '|' <"$work/ignored-repo.log"); "
  fi
  summary="$(python3 -I "$repo/tools/host-bundle.py" --fonts-from "$fonts" \
    --allow-dirty --out "$work/repo-out-ignored" 2>&1)"
  rc=$?
  [ "$rc" = 2 ] || problems+="exit $rc '$summary', want 2; "
  [[ "$summary" == *rootfs/usr/local/bin/desktop-theme-migrate* ]] ||
    problems+="the refusal names no source file: '$summary'; "
  [ -e "$work/repo-out-ignored" ] && problems+="an ignored source still wrote $work/repo-out-ignored; "
  if [ -z "$problems" ]; then
    pass host-bundle-ignored-source
  else
    fail host-bundle-ignored-source "$problems"
  fi

  rm -rf "$work"
}

# No Python lint in this repository (make lint is shellcheck and hadolint);
# compiling the tool and asking it for its help is the check it gets.
test_host_bundle_python() {
  local problems=""
  if ! python3 -I -c 'compile(open("tools/host-bundle.py", encoding="utf-8").read(),
"tools/host-bundle.py", "exec")' 2>"$TMP/bundle-compile.err"; then
    problems+="does not compile: $(tr '\n' '|' <"$TMP/bundle-compile.err"); "
  fi
  if ! python3 -I tools/host-bundle.py --help >"$TMP/bundle-help.out" 2>&1; then
    problems+="--help failed: $(tr '\n' '|' <"$TMP/bundle-help.out"); "
  else
    for f in --out --fonts-from --allow-dirty --dockerfile; do
      grep -q -- "$f" "$TMP/bundle-help.out" || problems+="--help does not name $f; "
    done
  fi
  if [ -z "$problems" ]; then
    pass host-bundle-python
  else
    fail host-bundle-python "$problems"
  fi
}

# --- index.html redirect ----------------------------------------------------

test_index_redirect() {
  if ! command -v node >/dev/null 2>&1; then
    skip index-redirect "node is not on PATH"
    return
  fi

  # Pull the inline script out of the page.
  if ! python3 -I - "$INDEX" "$TMP/index.js" <<'PY'
import re
import sys

source, dest = sys.argv[1], sys.argv[2]
with open(source, encoding="utf-8") as fh:
    html = fh.read()
match = re.search(r"<script>(.*?)</script>", html, re.S)
if not match:
    sys.exit("no inline <script> in %s" % source)
with open(dest, "w", encoding="utf-8") as fh:
    fh.write(match.group(1))
PY
  then
    fail index-redirect "could not extract the inline script"
    return
  fi

  if node - "$TMP/index.js" >"$TMP/index.out" 2>&1 <<'JS'
const fs = require("fs");
const vm = require("vm");

const code = fs.readFileSync(process.argv[2], "utf8");

function runTarget(search) {
  let target = null;
  const window = {
    location: {
      search: search,
      replace(value) {
        target = value;
      },
    },
  };
  const context = vm.createContext({ window, URLSearchParams });
  vm.runInContext(code, context, { timeout: 2000 });
  return target;
}

function assert(condition, message) {
  if (!condition) {
    throw new Error(message);
  }
}

// The defaults fill in what the user did not pass.
const plain = new URL(runTarget(""), "http://desktop/").searchParams;
assert(plain.get("autoconnect") === "1", "autoconnect default missing");
assert(plain.get("reconnect") === "1", "reconnect default missing");
assert(plain.get("resize") === "remote", "resize default missing");
assert(plain.get("path") === "websockify", "path default missing");
// The cache key: websockify sends no Cache-Control, so a browser may hold an
// older vnc.html for a while. It has to be in the URL noVNC loads.
// Which number is test_novnc_extra's job: it checks that the defaults, the
// two static URLs and the Dockerfile script tag carry the same one.
assert(/^[0-9]+$/.test(plain.get("v") || ""), "cache key missing: " + plain.get("v"));

// A parameter the user came with is kept.
const viewOnly = new URL(runTarget("?view_only=1"), "http://desktop/").searchParams;
assert(viewOnly.get("view_only") === "1", "view_only was dropped");

// ... and the user can override a default.
const scaled = new URL(runTarget("?resize=scale"), "http://desktop/").searchParams;
assert(scaled.get("resize") === "scale", "resize=scale was overwritten");
assert(scaled.get("autoconnect") === "1", "defaults lost when a param is given");

// The connection target cannot come from the URL: a link to the real desktop
// must not be able to point the client at another server.
const evil = new URL(
  runTarget("?host=evil.example&path=//evil.example/x&view_only=1"),
  "http://desktop/").searchParams;
assert(evil.get("path") === "websockify", "path from the URL was kept: " + evil.get("path"));
assert(!evil.has("host"), "host from the URL was kept");
assert(evil.get("view_only") === "1", "view_only was dropped");

console.log("ok");
JS
  then
    pass index-redirect
  else
    fail index-redirect "$(head -20 "$TMP/index.out" | tr '\n' '|')"
  fi
}

# --- the notice banner script -----------------------------------------------

# teknoir-notice.js runs in the real vnc.html, so it is checked here against a
# minimal fake document and fetch: the notice becomes a banner of text (never
# elements), nothing is logged, nothing leaks into the global scope, no HTML is
# parsed and focus never moves, and any odd file means no banner at all.
test_notice_script() {
  # The banner's colours are the Teknoir tokens, not noVNC's own: a surface
  # fill with the warn colour as an edge, and a muted close button. A solid
  # amber bar was rejected (it shouts on every page load); #7a5a00 was the
  # pre-theme fill and must not come back.
  if python3 -I - "$NOTICE_JS" >"$TMP/notice-theme.out" 2>&1 <<'PY'
import re
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    text = fh.read()


def block(name):
    match = re.search(r"%s\.style\.cssText\s*=(.*?);\n" % name, text, re.S)
    return match.group(1) if match else ""


problems = []
bar = block("bar")
for needle in ("background:#141414", "color:#F2F1EE",
               "inset 3px 0 0 #F5B02E", "font-family:'Hanken Grotesk'"):
    if needle not in bar:
        problems.append("the banner cssText lacks %r" % needle)
close = block("close")
if "color:#C7C5BF" not in close:
    problems.append("the close button cssText lacks 'color:#C7C5BF'")
if "#7a5a00" in text:
    problems.append("the old #7a5a00 fill is still in the script")
if problems:
    sys.exit("; ".join(problems))
PY
  then
    pass notice-theme
  else
    fail notice-theme "$(tr '\n' '|' <"$TMP/notice-theme.out")"
  fi

  if ! command -v node >/dev/null 2>&1; then
    skip notice-script "node is not on PATH"
    return
  fi

  if node - "$NOTICE_JS" >"$TMP/notice-script.out" 2>&1 <<'JS'
const fs = require("fs");
const vm = require("vm");

const code = fs.readFileSync(process.argv[2], "utf8");

function assert(condition, message) {
  if (!condition) {
    throw new Error(message);
  }
}

const failures = [];
process.on("unhandledRejection", (reason) => {
  failures.push("unhandled rejection: " + reason);
});

// Just enough DOM for the script: elements with children, attributes, style
// and listeners, a head, and a body with the page's own elements already in
// it. HTML writes are recorded and not performed, so an innerHTML call cannot
// hide as a silent no-op, and focus() is recorded so a focus grab is visible.
function makeDocument() {
  const created = [];
  const htmlWrites = [];
  const focused = [];
  function makeEl(tag) {
    return {
      set innerHTML(value) { htmlWrites.push(["innerHTML", value]); },
      get innerHTML() { return ""; },
      set outerHTML(value) { htmlWrites.push(["outerHTML", value]); },
      insertAdjacentHTML(where, value) { htmlWrites.push(["insertAdjacentHTML", where, value]); },
      focus() { focused.push(this); },
      get firstChild() { return this.children[0] || null; },
      get lastChild() { return this.children[this.children.length - 1] || null; },
      tagName: tag.toUpperCase(),
      children: [],
      style: { cssText: "" },
      attributes: {},
      id: "",
      title: "",
      textContent: "",
      parentNode: null,
      listeners: {},
      setAttribute(name, value) {
        this.attributes[name] = String(value);
      },
      getAttribute(name) {
        return this.attributes[name];
      },
      appendChild(child) {
        child.parentNode = this;
        this.children.push(child);
        return child;
      },
      insertBefore(child, ref) {
        child.parentNode = this;
        const at = this.children.indexOf(ref);
        if (at < 0) {
          this.children.push(child);
        } else {
          this.children.splice(at, 0, child);
        }
        return child;
      },
      removeChild(child) {
        const at = this.children.indexOf(child);
        if (at >= 0) {
          this.children.splice(at, 1);
        }
        child.parentNode = null;
        return child;
      },
      addEventListener(type, fn) {
        (this.listeners[type] = this.listeners[type] || []).push(fn);
      },
      dispatch(type, event) {
        (this.listeners[type] || []).forEach((fn) => fn(event));
      },
      click() {
        (this.listeners.click || []).forEach((fn) => fn({}));
      },
    };
  }

  const head = makeEl("head");
  const body = makeEl("body");
  body.appendChild(makeEl("div")); // the page's own UI

  function find(el, id) {
    if (el.id === id) {
      return el;
    }
    for (const child of el.children) {
      const hit = find(child, id);
      if (hit) {
        return hit;
      }
    }
    return null;
  }

  return {
    head,
    body,
    created,
    htmlWrites,
    focused,
    write(value) { htmlWrites.push(["write", value]); },
    writeln(value) { htmlWrites.push(["writeln", value]); },
    createElement(tag) {
      const el = makeEl(tag);
      created.push(el);
      return el;
    },
    getElementById(id) {
      return find(body, id);
    },
  };
}

// The script must not need anything beyond document, fetch and console: a
// missing global would show up as an error, not as a passed test.
function run(fetchImpl) {
  const doc = makeDocument();
  const logs = [];
  const spy = {
    log(...args) { logs.push(["log", ...args]); },
    info(...args) { logs.push(["info", ...args]); },
    warn(...args) { logs.push(["warn", ...args]); },
    error(...args) { logs.push(["error", ...args]); },
    debug(...args) { logs.push(["debug", ...args]); },
  };
  // The page runs the banner insert inside an animation frame (see below);
  // there is no frame loop here, so the callback runs as soon as it is
  // queued.
  const context = vm.createContext({
    document: doc,
    fetch: fetchImpl,
    console: spy,
    requestAnimationFrame: (fn) => {
      fn();
      return 0;
    },
  });
  const before = Object.keys(context).sort().join(",");
  vm.runInContext(code, context, { timeout: 2000 });
  const after = Object.keys(context).sort().join(",");
  assert(before === after, "the script leaked a global: " + after);
  return { doc, logs };
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 20));
const json = (value) => () => Promise.resolve(value);

(async function () {
  // A 200 with text: one banner, the text as text, at the top of the body,
  // with a style that makes room for it and a close button that is an ASCII
  // escape.
  {
    let seen = null;
    const { doc, logs } = run((url, options) => {
      seen = { url, options };
      return Promise.resolve({
        ok: true,
        status: 200,
        json: json({ text: "<img src=x onerror=alert(1)>" }),
      });
    });
    await tick();

    assert(seen, "fetch was not called");
    assert(seen.url === "teknoir-notice.json", "fetched '" + seen.url + "'");
    assert(seen.options.cache === "no-store", "cache is not no-store");
    assert(seen.options.credentials === "same-origin", "credentials is not same-origin");

    const banner = doc.getElementById("teknoir_notice");
    assert(banner, "no banner for a 200 with text");
    assert(doc.body.children[0] === banner, "the banner is not the first child of body");
    assert(banner.getAttribute("role") === "status", "role is not status");
    assert(banner.title === "<img src=x onerror=alert(1)>", "title is not the notice");

    const label = doc.getElementById("teknoir_notice_text");
    assert(label, "the banner has no text element");
    assert(label.textContent === "<img src=x onerror=alert(1)>",
      "textContent is '" + label.textContent + "'");
    assert(!doc.created.some((el) => el.tagName === "IMG"),
      "an element was created from the markup");
    assert(doc.created.length === 4, doc.created.length + " elements created, want 4");

    // The banner is fixed and 24px high, so the page has to make room for it:
    // one <style> in <head> moves noVNC's container and status line down 24px
    // and shortens the container by the same 24px.
    const rooms = doc.head.children.filter((el) => el.tagName === "STYLE");
    assert(rooms.length === 1, rooms.length + " styles in head, want 1");
    // Compared exactly, spaces included: calc() needs the spaces around "-"
    // (the browser drops calc(100%-24px) as invalid, and the container keeps
    // its full height under the banner), and a later rule could undo a move.
    const room = rooms[0].textContent;
    assert(room === "#noVNC_container{position:relative;top:24px;height:calc(100% - 24px)}" +
      "#noVNC_status{top:24px}" +
      ".noVNC_center:not(.noVNC_connect_layer){z-index:1}",
      "the style that makes room for the banner is '" + room + "'");
    assert(/(^|;)height:24px;/.test(banner.style.cssText) &&
      /(^|;)line-height:24px(;|$)/.test(banner.style.cssText),
      "the banner is not 24px high, the room the style makes: " + banner.style.cssText);
    // The bar and the room the style makes must be the same number, or the
    // banner covers the remote screen (taller bar) or leaves a gap (taller
    // room).
    const barRoom = /(^|;)height:([0-9]+)px;/.exec(banner.style.cssText);
    const pageRoom = /top:([0-9]+)px;height:calc\(100% - ([0-9]+)px\)/.exec(room);
    assert(barRoom && pageRoom && barRoom[2] === pageRoom[1] &&
      pageRoom[1] === pageRoom[2],
      "the banner height and the room the style makes differ: " +
        banner.style.cssText + " / " + rooms[0].textContent);

    // Below noVNC's status line (100) and fatal-error box (1000): the status
    // slides in over the banner, and a fatal error covers the whole page.
    assert(banner.style.cssText.includes("z-index:99;"),
      "the banner z-index is not 99: " + banner.style.cssText);
    assert(!banner.style.cssText.includes("2147483647"),
      "the banner uses the maximum z-index");

    const close = doc.created.find((el) => el.tagName === "BUTTON");
    assert(close, "no close button");
    assert(close.getAttribute("aria-label") === "Hide notice", "the close button has no label");
    assert(close.getAttribute("tabindex") === "-1", "the close button is in the tab order");
    // noVNC's input.css gives every <button> min-width:8em (128 px), bold
    // text and a 6 px radius: without the reset the x is a 128 px invisible
    // hit area that also cuts the text. It is a 24x24 target, like the bar.
    assert(/(^|;)min-width:0;/.test(close.style.cssText),
      "the close button keeps noVNC's button min-width: " + close.style.cssText);
    assert(/(^|;)width:24px;/.test(close.style.cssText) &&
      /(^|;)height:24px;/.test(close.style.cssText) &&
      /(^|;)font-weight:normal(;|$)/.test(close.style.cssText) &&
      /(^|;)border-radius:0(;|$)/.test(close.style.cssText),
      "the close button is not a 24x24 plain target: " + close.style.cssText);
    // The escape, not the literal: the page and the script are served without
    // a charset, so a raw byte would be mojibake. novnc-notice-ascii pins it.
    assert(close.textContent === "\u00d7",
      "the close button text is '" + close.textContent + "'");
    assert(logs.length === 0, "the script logged: " + JSON.stringify(logs));
    assert(doc.htmlWrites.length === 0, "HTML was written: " + JSON.stringify(doc.htmlWrites));
    assert(doc.focused.length === 0, "the script moved the focus");

    // A press anywhere on the banner (the x included) is cancelled, so the
    // click never moves keyboard focus off the VNC canvas.
    let prevented = 0;
    const event = { preventDefault() { prevented += 1; } };
    assert((banner.listeners.mousedown || []).length === 1,
      (banner.listeners.mousedown || []).length + " mousedown listeners on the banner, want 1");
    banner.dispatch("mousedown", event);
    assert((close.listeners.mousedown || []).length === 1,
      (close.listeners.mousedown || []).length + " mousedown listeners on the close button, want 1");
    close.dispatch("mousedown", event);
    assert(prevented === 2, "a mousedown on the banner would take focus from the VNC canvas");

    close.click();
    assert(!doc.getElementById("teknoir_notice"), "the close button did not hide the banner");
    assert(!doc.body.children.includes(banner), "the banner is still in the page");
    assert(doc.head.children.length === 0, "the room style is still in the page");
    // Closing is a click on the page: it must not move keyboard focus off the
    // canvas either, and nothing may take focus by itself.
    assert(doc.focused.length === 0, "closing the banner moved the focus");
    assert(!doc.created.some((el) => el.autofocus || "autofocus" in el.attributes),
      "an element has autofocus");
  }

  // With requestAnimationFrame the banner is inserted inside a frame
  // callback, not straight from the fetch: noVNC records its expected screen
  // size in a frame callback queued earlier, which must run first. The room
  // style is what shrinks noVNC's container, so it must wait for the frame
  // too. A connect while the frame is still pending (a background tab runs
  // no frames) must neither fetch again nor queue a second banner.
  {
    const frames = [];
    const doc = makeDocument();
    const classes = new Set();
    let observer = null;
    doc.documentElement = { classList: { contains: (c) => classes.has(c) } };
    class FakeObserver {
      constructor(fn) { this.fn = fn; observer = this; }
      observe() {}
    }
    let fetches = 0;
    const context = vm.createContext({
      document: doc,
      fetch: () => {
        fetches += 1;
        return Promise.resolve({ ok: true, status: 200, json: json({ text: "shared" }) });
      },
      console: {},
      MutationObserver: FakeObserver,
      requestAnimationFrame: (fn) => { frames.push(fn); return frames.length; },
    });
    vm.runInContext(code, context, { timeout: 2000 });
    await tick();
    assert(!doc.getElementById("teknoir_notice"), "the banner was inserted outside an animation frame");
    assert(doc.head.children.length === 0 && doc.created.length === 0,
      "the banner or its room style was built outside an animation frame");
    assert(frames.length === 1, frames.length + " frame callbacks queued, want 1");
    classes.add("noVNC_connected");
    observer.fn([]);
    await tick();
    assert(fetches === 1 && frames.length === 1,
      "a connect while the frame was pending fetched " + fetches + " times and queued " +
        frames.length + " frames, want 1 and 1");
    frames.shift()();
    assert(doc.body.children.filter((el) => el.id === "teknoir_notice").length === 1 &&
      doc.head.children.length === 1,
      "the frame callback did not insert exactly one banner and one style");
  }

  // A browser without requestAnimationFrame gets the banner straight away: the
  // fallback must insert it, not drop it.
  {
    const doc = makeDocument();
    const context = vm.createContext({
      document: doc,
      fetch: () => Promise.resolve({ ok: true, status: 200, json: json({ text: "shared" }) }),
      console: {},
    });
    vm.runInContext(code, context, { timeout: 2000 });
    await tick();
    assert(doc.getElementById("teknoir_notice"), "no banner without requestAnimationFrame");
  }

  // Two fetches can answer before the frame that inserts the banner (the
  // first one is still pending when noVNC connects). The banner is decided
  // before that frame, so there is still one banner and one style.
  {
    const frames = [];
    const doc = makeDocument();
    const classes = new Set();
    doc.documentElement = { classList: { contains: (c) => classes.has(c) } };
    let observer = null;
    class FakeObserver {
      constructor(fn) { this.fn = fn; observer = this; }
      observe() {}
    }
    const answers = [];
    const context = vm.createContext({
      document: doc,
      fetch: () => new Promise((resolve) => answers.push(resolve)),
      console: {},
      MutationObserver: FakeObserver,
      requestAnimationFrame: (fn) => { frames.push(fn); return frames.length; },
    });
    vm.runInContext(code, context, { timeout: 2000 });
    classes.add("noVNC_connected");
    observer.fn([]);
    assert(answers.length === 2, answers.length + " fetches before the first answer, want 2");
    answers.forEach((resolve) => resolve({ ok: true, status: 200, json: json({ text: "shared" }) }));
    await tick();
    frames.splice(0).forEach((fn) => fn());
    const banners = doc.body.children.filter((el) => el.id === "teknoir_notice");
    assert(banners.length === 1 && doc.head.children.length === 1,
      banners.length + " banners and " + doc.head.children.length +
        " styles for two answers in one frame, want 1 and 1");
  }

  // Anything wrong means no banner, no elements and nothing logged.
  const broken = [
    ["404", () => Promise.resolve({ ok: false, status: 404, json: json({ text: "not for a 404" }) })],
    ["500", () => Promise.resolve({ ok: false, status: 500, json: json({ text: "not for a 500" }) })],
    ["a network error", () => Promise.reject(new Error("offline"))],
    ["invalid JSON", () => Promise.resolve({ ok: true, status: 200, json: () => Promise.reject(new SyntaxError("bad")) })],
    ["a number as text", () => Promise.resolve({ ok: true, status: 200, json: json({ text: 5 }) })],
    ["blank text", () => Promise.resolve({ ok: true, status: 200, json: json({ text: "   " }) })],
    ["no text", () => Promise.resolve({ ok: true, status: 200, json: json({}) })],
    ["JSON null", () => Promise.resolve({ ok: true, status: 200, json: json(null) })],
  ];
  for (const [name, impl] of broken) {
    const { doc, logs } = run(impl);
    await tick();
    assert(!doc.getElementById("teknoir_notice"), "a banner appeared for " + name);
    assert(doc.created.length === 0, "an element was created for " + name);
    assert(logs.length === 0, "the script logged for " + name + ": " + JSON.stringify(logs));
    assert(doc.htmlWrites.length === 0, "HTML was written for " + name);
  }

  // A failed fetch is tried again whenever noVNC connects (the class
  // noVNC_connected appears on <html>), until a banner has been shown.
  function runObserved(responses) {
    const doc = makeDocument();
    const classes = new Set();
    let observer = null;
    doc.documentElement = {
      classList: { contains: (c) => classes.has(c) },
    };
    class FakeObserver {
      constructor(fn) { this.fn = fn; observer = this; }
      observe(target, options) { this.target = target; this.options = options; }
    }
    const calls = [];
    const fetchImpl = (url) => {
      calls.push(url);
      return responses.length ? responses.shift()() : Promise.reject(new Error("no more"));
    };
    const logs = [];
    const spy = {
      log(...args) { logs.push(["log", ...args]); },
      info(...args) { logs.push(["info", ...args]); },
      warn(...args) { logs.push(["warn", ...args]); },
      error(...args) { logs.push(["error", ...args]); },
      debug(...args) { logs.push(["debug", ...args]); },
    };
    const context = vm.createContext({
      document: doc,
      fetch: fetchImpl,
      console: spy,
      MutationObserver: FakeObserver,
    });
    vm.runInContext(code, context, { timeout: 2000 });
    const set = (on) => {
      if (on) {
        classes.add("noVNC_connected");
      } else {
        classes.delete("noVNC_connected");
      }
      observer.fn([]);
    };
    return { doc, calls, logs, set, observer: () => observer };
  }
  const okText = (text) => () => Promise.resolve({ ok: true, status: 200, json: json({ text }) });
  const status = (code) => () => Promise.resolve({ ok: false, status: code, json: json({}) });
  {
    const r = runObserved([status(503), okText("shared"), okText("again")]);
    await tick();
    assert(r.observer(), "no class observer");
    // noVNC 1.7.0 sets noVNC_connected on <html> (app/ui.js updateVisualState):
    // an observer on any other node would never fire.
    assert(r.observer().target === r.doc.documentElement,
      "the observer does not watch <html>, where noVNC sets noVNC_connected");
    assert(r.observer().options.attributeFilter[0] === "class", "the observer watches something else");
    assert(!r.doc.getElementById("teknoir_notice"), "a banner appeared for a 503");
    r.set(true);
    await tick();
    assert(r.calls.length === 2, "connect after a 503 fetched " + r.calls.length + " times, want 2");
    assert(r.doc.getElementById("teknoir_notice"), "no banner after the connect");
    r.doc.created.find((el) => el.tagName === "BUTTON").click();
    r.set(false);
    r.set(true);
    await tick();
    assert(r.calls.length === 2, "a reconnect after a shown banner fetched again");
    assert(!r.doc.getElementById("teknoir_notice"), "a closed banner came back on reconnect");
    assert(r.logs.length === 0, "logged: " + JSON.stringify(r.logs));
  }
  {
    // Class changes that are not a new connect do not fetch.
    const r = runObserved([status(404), status(404), status(404)]);
    await tick();
    r.set(true);
    await tick();
    r.observer().fn([]);
    await tick();
    assert(r.calls.length === 2, "class churn while connected fetched " + r.calls.length + " times, want 2");
    assert(!r.doc.getElementById("teknoir_notice"), "a banner appeared for a 404");
    assert(r.logs.length === 0, "logged: " + JSON.stringify(r.logs));
  }

  // Top-level let/const/class are global names too, but not properties of the
  // global object: a second run in the same context throws on them.
  {
    const context = vm.createContext({
      document: makeDocument(),
      fetch: () => new Promise(() => {}),
      console: {},
    });
    vm.runInContext(code, context, { timeout: 2000 });
    try {
      vm.runInContext(code, context, { timeout: 2000 });
    } catch (err) {
      throw new Error("the script declares a top-level name: " + err.message);
    }
  }

  // Live shared-desktop status (teknoir-agent.json): polls only while
  // connected, stacks cleanly beneath the static notice, shows acting and
  // privacy-pause banners with textContent only, clears on idle/disconnect,
  // and stops polling on 404 (host mode / plain desktop).
  {
    const doc = makeDocument();
    const classes = new Set();
    doc.documentElement = { classList: { contains: (c) => classes.has(c) } };
    let observer = null;
    class FakeObserver {
      constructor(fn) { this.fn = fn; observer = this; }
      observe() {}
    }
    const timers = new Map();
    let nextTimer = 1;
    let agentResponse = { ok: true, status: 200, json: json({ acting: true, label: "clicking button", paused: false }) };
    let agentFetches = 0;
    const context = vm.createContext({
      document: doc,
      fetch: (url) => {
        if (url === "teknoir-notice.json") {
          return Promise.resolve({ ok: true, status: 200, json: json({ text: "Shared desktop notice" }) });
        }
        if (url === "teknoir-agent.json") {
          agentFetches += 1;
          return Promise.resolve(agentResponse);
        }
        throw new Error("unexpected fetch " + url);
      },
      console: {},
      MutationObserver: FakeObserver,
      requestAnimationFrame: (fn) => { fn(); return 0; },
      setInterval: (fn) => { const id = nextTimer++; timers.set(id, fn); return id; },
      clearInterval: (id) => { timers.delete(id); },
    });
    vm.runInContext(code, context, { timeout: 2000 });
    await tick();
    assert(agentFetches === 0, "polled teknoir-agent.json before connect");
    assert(doc.getElementById("teknoir_notice"), "static notice missing");

    classes.add("noVNC_connected");
    observer.fn([]);
    await tick();
    assert(agentFetches === 1, "expected 1 agent fetch on connect, got " + agentFetches);
    const agentBar = doc.getElementById("teknoir_agent_status");
    assert(agentBar, "agent acting banner missing");
    assert(doc.getElementById("teknoir_agent_status_text").textContent.includes("clicking button"),
      "acting banner missing label");
    assert(agentBar.style.top === "24px", "agent banner did not stack below notice: " + agentBar.style.top);
    assert(doc.head.children[0].textContent.includes("top:48px;height:calc(100% - 48px)"),
      "room style did not reserve 48px for both banners: " + doc.head.children[0].textContent);

    // Closing the static notice slides the agent banner to top:0 and 24px room.
    doc.created.find((el) => el.tagName === "BUTTON").click();
    assert(agentBar.style.top === "0px", "agent banner did not move to top 0px: " + agentBar.style.top);
    assert(doc.head.children[0].textContent.includes("top:24px;height:calc(100% - 24px)"),
      "room style did not shrink back to 24px");

    // Privacy pause updates the banner text.
    agentResponse = { ok: true, status: 200, json: json({ acting: false, label: "", paused: true }) };
    for (const fn of timers.values()) fn();
    await tick();
    assert(doc.getElementById("teknoir_agent_status_text").textContent.includes("Privacy pause"),
      "privacy pause text missing");

    // Idle hides the banner and removes the room style.
    agentResponse = { ok: true, status: 200, json: json({ acting: false, label: "", paused: false }) };
    for (const fn of timers.values()) fn();
    await tick();
    assert(!doc.getElementById("teknoir_agent_status"), "agent banner stayed visible when idle");
    assert(doc.head.children.length === 0, "room style stayed when both banners hidden");

    // Unchanged status polls must not rewrite textContent or room style.
    agentResponse = { ok: true, status: 200, json: json({ acting: true, label: "reading screen", paused: false }) };
    for (const fn of timers.values()) fn();
    await tick();
    const labelEl = doc.getElementById("teknoir_agent_status_text");
    const roomEl = doc.head.children[0];
    let labelWrites = 0;
    let roomWrites = 0;
    let labelVal = labelEl.textContent;
    let roomVal = roomEl.textContent;
    Object.defineProperty(labelEl, "textContent", {
      get() { return labelVal; },
      set(v) { labelWrites += 1; labelVal = v; },
      configurable: true,
    });
    Object.defineProperty(roomEl, "textContent", {
      get() { return roomVal; },
      set(v) { roomWrites += 1; roomVal = v; },
      configurable: true,
    });
    for (const fn of timers.values()) fn();
    await tick();
    assert(labelWrites === 0 && roomWrites === 0,
      "unchanged poll rewrote DOM: label=" + labelWrites + " room=" + roomWrites);

    // An in-flight poll that resolves AFTER disconnect must not re-show the banner.
    let resolveLate = null;
    const origFetch = context.fetch;
    context.fetch = (url) => {
      if (url === "teknoir-agent.json") {
        return new Promise((res) => { resolveLate = res; });
      }
      return origFetch(url);
    };
    for (const fn of timers.values()) fn();
    classes.delete("noVNC_connected");
    observer.fn([]);
    assert(!doc.getElementById("teknoir_agent_status"), "disconnect did not clear agent banner");
    resolveLate({ ok: true, status: 200, json: json({ acting: true, label: "late", paused: false }) });
    await tick();
    assert(!doc.getElementById("teknoir_agent_status"), "late in-flight poll re-showed banner after disconnect");

    // Reconnect and verify a 404 stops polling permanently until next reconnect.
    context.fetch = origFetch;
    agentResponse = { ok: false, status: 404, json: json({}) };
    classes.add("noVNC_connected");
    observer.fn([]);
    await tick();
    assert(timers.size === 0, "404 did not stop agent polling");
    assert(doc.htmlWrites.length === 0, "agent banner wrote HTML");
    assert(doc.focused.length === 0, "agent banner moved focus");
  }

  assert(failures.length === 0, failures.join("; "));
  console.log("ok");
})().catch((err) => {
  console.error(err.message);
  process.exit(1);
});
JS
  then
    pass notice-script
  else
    fail notice-script "$(head -20 "$TMP/notice-script.out" | tr '\n' '|')"
  fi
}

# --- healthcheck against stand-in servers -----------------------------------

free_port() {
  python3 -I -c '
import socket
sock = socket.socket()
sock.bind(("127.0.0.1", 0))
print(sock.getsockname()[1])
sock.close()
'
}

wait_for_socket() {
  local sock="$1" waited=0
  while [ ! -S "$sock" ] && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
}

# A stand-in VNC server that speaks the RFB 3.8 None handshake the way Xvnc
# does with -SecurityTypes None: server version, client version, one security
# type (None), the client's pick, SecurityResult 0. The probe completes this,
# so the stand-in must accept it instead of blasting at a closed socket.
make_rfb_standin() {
  cat >"$TMP/rfb-standin.py" <<'PY'
import os
import socket
import sys


def recv_exact(conn, count):
    data = b""
    while len(data) < count:
        chunk = conn.recv(count - len(data))
        if not chunk:
            raise EOFError("connection closed")
        data += chunk
    return data


path = sys.argv[1]
if os.path.exists(path):
    os.unlink(path)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(8)
while True:
    conn, _ = server.accept()
    try:
        conn.sendall(b"RFB 003.008\n")
        recv_exact(conn, 12)
        conn.sendall(b"\x01\x01")
        recv_exact(conn, 1)
        conn.sendall(b"\x00\x00\x00\x00")
    except Exception:  # noqa: BLE001 - a probe may close early
        pass
    finally:
        conn.close()
PY
}

test_healthcheck() {
  local sock="$TMP/vnc.sock"
  local webroot="$TMP/web"
  mkdir -p "$webroot"
  echo "<html>fake noVNC</html>" >"$webroot/vnc.html"

  local port
  port="$(free_port)"
  if [ -z "$port" ]; then
    fail healthcheck-ok "could not find a free port"
    return
  fi

  # A VNC stand-in that completes the RFB 3.8 None handshake.
  make_rfb_standin
  python3 -I "$TMP/rfb-standin.py" "$sock" >"$TMP/rfb.out" 2>&1 &
  RFB_PID=$!

  python3 -I -m http.server "$port" --bind 127.0.0.1 --directory "$webroot" \
    >"$TMP/http.out" 2>&1 &
  HTTP_PID=$!

  # Wait for both stand-ins (up to 10 s each).
  wait_for_socket "$sock"
  local waited=0
  while ! python3 -I -c '
import http.client
import sys
try:
    conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=1)
    conn.request("GET", "/vnc.html")
    ok = conn.getresponse().status == 200
except OSError:
    ok = False
sys.exit(0 if ok else 1)
' "$port" 2>/dev/null && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done

  if DESKTOP_MODE=virtual DESKTOP_SOCKET="$sock" DESKTOP_PORT="$port" \
    bash "$HEALTHCHECK" >"$TMP/health.out" 2>&1; then
    pass healthcheck-ok
  else
    fail healthcheck-ok "$(tr '\n' '|' <"$TMP/health.out")"
    test_healthcheck_fail "$sock" "$port"
    return
  fi

  test_healthcheck_fail "$sock" "$port"
}

# With the VNC stand-in gone the probe must fail and name the socket.
test_healthcheck_fail() {
  local sock="$1" port="$2"

  kill "$RFB_PID" 2>/dev/null || true
  wait "$RFB_PID" 2>/dev/null || true
  RFB_PID=""

  local waited=0
  while [ -S "$sock" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  # The stand-in unlinks nothing on SIGTERM; remove the stale socket so the
  # probe sees a connection failure rather than a dropped greeting.
  rm -f "$sock"

  local out rc
  out="$(DESKTOP_MODE=virtual DESKTOP_SOCKET="$sock" DESKTOP_PORT="$port" \
    bash "$HEALTHCHECK" 2>&1)"
  rc=$?

  if [ "$rc" = 0 ]; then
    fail healthcheck-fail "exit 0, want 1"
    return
  fi
  if [ "$rc" != 1 ]; then
    fail healthcheck-fail "exit $rc, want 1"
    return
  fi
  case "$out" in
    *"$sock"*)
      pass healthcheck-fail
      ;;
    *)
      fail healthcheck-fail "message does not name the socket: '$out'"
      ;;
  esac
}

# A web server that answers garbage: the probe must fail with one line naming
# the URL (an http.client.HTTPException, not a traceback).
test_healthcheck_bad_http() {
  local sock="$TMP/bad-vnc.sock" port out rc lines
  port="$(free_port)"
  if [ -z "$port" ]; then
    fail healthcheck-bad-http "could not find a free port"
    return
  fi

  make_rfb_standin
  python3 -I "$TMP/rfb-standin.py" "$sock" >/dev/null 2>&1 &
  BAD_RFB_PID=$!

  python3 -I - "$port" >/dev/null 2>&1 <<'PY' &
import socket
import sys

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", int(sys.argv[1])))
server.listen(8)
while True:
    conn, _ = server.accept()
    try:
        conn.recv(1024)
        conn.sendall(b"garbage\r\n\r\n")
    finally:
        conn.close()
PY
  BAD_HTTP_PID=$!

  wait_for_socket "$sock"

  out="$(DESKTOP_MODE=virtual DESKTOP_SOCKET="$sock" DESKTOP_PORT="$port" \
    bash "$HEALTHCHECK" 2>&1)"
  rc=$?
  lines="$(printf '%s\n' "$out" | wc -l)"

  if [ "$rc" = 1 ] && [ "$lines" = 1 ] &&
    [[ "$out" == *"http://127.0.0.1:$port/vnc.html"* ]] &&
    [[ "$out" != *Traceback* ]]; then
    pass healthcheck-bad-http
  else
    fail healthcheck-bad-http "exit $rc, $lines lines, output '$out'"
  fi
}

# A blacklisted Xvnc refuses clients with "Too many security failures" instead
# of the normal greeting. The probe must fail (a failed readiness check) and
# name the socket, in one line -- not report ok on an unusable desktop.
test_healthcheck_blacklisted() {
  cat >"$TMP/rfb-refuse.py" <<'PY'
import os
import socket
import struct
import sys
import time

mode, path = sys.argv[1], sys.argv[2]
if os.path.exists(path):
    os.unlink(path)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(8)
reason = b"Too many security failures"
while True:
    conn, _ = server.accept()
    try:
        if mode == "3.3":
            conn.sendall(b"RFB 003.003\n")
            conn.sendall(b"\x00\x00\x00\x00")
        else:
            conn.sendall(b"RFB 003.008\n")
            conn.recv(12)
            conn.sendall(b"\x00")  # no security types: refused
        conn.sendall(struct.pack(">I", len(reason)) + reason)
        time.sleep(0.2)
    except OSError:
        pass
    finally:
        conn.close()
PY

  local mode sock out rc lines port webroot="$TMP/refuse-web"
  mkdir -p "$webroot"
  echo "<html>fake noVNC</html>" >"$webroot/vnc.html"
  port="$(free_port)"
  if [ -z "$port" ]; then
    fail healthcheck-refused-3.3 "could not find a free port"
    return
  fi
  # The web side is up, so a failure below can only come from the VNC side.
  python3 -I -m http.server "$port" --bind 127.0.0.1 --directory "$webroot" \
    >"$TMP/refuse-http.out" 2>&1 &
  REFUSE_HTTP_PID=$!

  for mode in 3.3 3.8; do
    sock="$TMP/refuse-$mode.sock"
    python3 -I "$TMP/rfb-refuse.py" "$mode" "$sock" >/dev/null 2>&1 &
    REFUSE_PID=$!
    wait_for_socket "$sock"

    out="$(DESKTOP_MODE=virtual DESKTOP_SOCKET="$sock" DESKTOP_PORT="$port" \
      bash "$HEALTHCHECK" 2>&1)"
    rc=$?
    lines="$(printf '%s\n' "$out" | wc -l)"

    kill "$REFUSE_PID" 2>/dev/null || true
    wait "$REFUSE_PID" 2>/dev/null || true
    REFUSE_PID=""
    rm -f "$sock"

    # 3.3: Xvnc refuses before the greeting is negotiated. 3.8: it offers no
    # security type and sends "Too many security failures" as the reason; the
    # probe must surface that reason, not just fail.
    local name="healthcheck-refused-$mode" want=""
    [ "$mode" = 3.8 ] && want="Too many security failures"
    if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"$sock"* ]] &&
      [[ "$out" == *"$want"* ]] && [[ "$out" != *Traceback* ]]; then
      pass "$name"
    else
      fail "$name" "exit $rc, $lines lines, output '$out'"
    fi
  done

  kill "$REFUSE_HTTP_PID" 2>/dev/null || true
  wait "$REFUSE_HTTP_PID" 2>/dev/null || true
  REFUSE_HTTP_PID=""
}

# --- the council image ------------------------------------------------------

# The TeknoirBot council: a headless image, with no desktop, that runs
# `tnctl council serve`, which drives OpenCode as the Coder. A bot's desktop is
# the plain desktop image, and there is no Claude Code anywhere.
COUNCIL_CONFIG="rootfs-council/etc/teknoirbot/opencode.json"

# The text of the Dockerfile's council stage: from its FROM line to the end of
# the file. council is the last stage, which test_council_stage proves, so this
# is the whole of it.
council_stage() {
  awk '/^FROM .* AS council$/{seen=1} seen' Dockerfile
}

# Claude Code is gone from every file this repository ships. The one exception
# is the model ids in the config, which name the platform's models.
test_council_no_claude() {
  local f bad=""
  for f in Dockerfile Makefile; do
    if grep -qiF claude "$f"; then
      bad+="$f; "
    fi
  done
  while IFS= read -r f; do
    grep -qiF claude "$f" || continue
    if [ "$f" != "$COUNCIL_CONFIG" ] && [[ "$f" != rootfs-council/etc/teknoirbot/opencode-*.json ]]; then
      bad+="$f; "
    elif grep -oiE 'claude[a-z0-9.-]*' "$f" | grep -qvxE 'claude-(opus-5-6|sonnet-5-6|sonnet-5-5|haiku-5-5)'; then
      bad+="$f outside the model ids; "
    fi
  done < <(find rootfs-council -type f -print)
  if [ -z "$bad" ]; then
    pass council-no-claude
  else
    fail council-no-claude "Claude is still in: $bad"
  fi
}

# The launcher, the managed settings and the kit tree went with the stage.
test_council_no_rootfs_agent() {
  if [ -e rootfs-agent ]; then
    fail council-no-rootfs-agent "rootfs-agent/ still exists: $(find rootfs-agent -type f | tr '\n' ' ')"
  else
    pass council-no-rootfs-agent
  fi
}

test_council_stage() {
  local problems="" want='FROM desktop AS council' last
  # Shared-desktop mode pulls one image for both containers: council builds on
  # top of the desktop stage.
  grep -qxF "$want" Dockerfile ||
    problems+="the council stage is not '$want'; "
  if grep -qE '^FROM .* AS agent$' Dockerfile; then
    problems+="an agent stage still exists; "
  fi
  last="$(grep -E '^FROM ' Dockerfile | tail -n 1)"
  [ "$last" = "$want" ] ||
    problems+="the last stage is '$last', not the council; "
  if [ -z "$problems" ]; then
    pass council-stage
  else
    fail council-stage "$problems"
  fi
}

# The Coder is pinned by version and by the digest of the asset it comes from.
test_council_opencode_pin() {
  local problems="" stage
  stage="$(council_stage)"
  grep -qxF 'ARG OPENCODE_VERSION=2.2.7' <<<"$stage" ||
    problems+="OPENCODE_VERSION is not 2.2.7; "
  grep -qxF 'ARG OPENCODE_SHA256=89a6cee227b54bc011179c528a5e63176032462b1a5e21723b616801cddc2ca7' <<<"$stage" ||
    problems+="OPENCODE_SHA256 is not the v2.2.7 baseline digest; "
  # shellcheck disable=SC2016 # these are the Dockerfile's variables
  grep -qF 'https://github.com/anomalyco/opencode/releases/download/v${OPENCODE_VERSION}/opencode-linux-x64-baseline.tar.gz' <<<"$stage" ||
    problems+="the download is not the versioned linux-x64-baseline tarball; "
  # shellcheck disable=SC2016 # these are the Dockerfile's variables
  grep -qF 'echo "${OPENCODE_SHA256}  /tmp/opencode.tgz" | sha256sum -c -' <<<"$stage" ||
    problems+="the tarball is not checked with sha256sum -c; "
  # shellcheck disable=SC2016 # ${OPENCODE_VERSION} is the Dockerfile's, not ours
  grep -qF '/opt/opencode/${OPENCODE_VERSION}/opencode' <<<"$stage" ||
    problems+="the binary is not unpacked under /opt/opencode/\${OPENCODE_VERSION}; "
  # shellcheck disable=SC2016 # ${OPENCODE_VERSION} is the Dockerfile's, not ours
  grep -qF 'ln -s /opt/opencode/${OPENCODE_VERSION}/opencode /usr/local/bin/opencode' <<<"$stage" ||
    problems+="there is no /usr/local/bin/opencode link to it; "
  grep -qF 'opencode --version' <<<"$stage" ||
    problems+="the build does not run opencode --version; "
  if [ -z "$problems" ]; then
    pass council-opencode-pin
  else
    fail council-opencode-pin "$problems"
  fi
}

# tnctl releases are built with Go 1.27.4 or later, so the toolchain that
# builds tnctl may not be older.
test_council_go_image() {
  local problems="" image version
  image="$(sed -n 's/^ARG GO_IMAGE=//p' Dockerfile)"
  case "$image" in
    docker.io/library/golang:*-alpine@sha256:*) ;;
    *) problems+="GO_IMAGE is '${image:-unset}', not a golang:*-alpine image pinned by digest; " ;;
  esac
  version="${image#docker.io/library/golang:}"
  version="${version%%-alpine*}"
  if ! [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    problems+="GO_IMAGE's version '${version}' is not X.Y.Z; "
  elif [ "$((BASH_REMATCH[1] * 10000 + BASH_REMATCH[2] * 100 + BASH_REMATCH[3]))" -lt 12704 ]; then
    problems+="GO_IMAGE is Go $version, older than 1.27.4; "
  fi
  if [ -z "$problems" ]; then
    pass council-go-image
  else
    fail council-go-image "$problems"
  fi
}

# What the container starts as and with: the entrypoint, the user, and the
# environment OpenCode reads its state directories from.
test_council_runtime() {
  local problems="" stage envs want_envs user
  stage="$(council_stage)"
  grep -qxF 'ENTRYPOINT ["/usr/bin/tini", "--", "tnctl", "council", "serve", "--work-dir", "/work"]' <<<"$stage" ||
    problems+="the entrypoint is not tini -- tnctl council serve --work-dir /work; "
  user="$(grep -E '^USER ' <<<"$stage" | tail -n 1)"
  [ "$user" = 'USER 1000:1000' ] ||
    problems+="the last USER of the stage is '${user:-none}'; "
  # The ENV block, exactly: one added, dropped or pointed elsewhere would
  # change where OpenCode keeps its sessions, state and cache.
  envs="$(awk '/^ENV /{f=1} f{print} f && !/\\$/{exit}' <<<"$stage" |
    tr -d "\\\\" | tr -s ' ' '\n' | grep -E '^[A-Z_]+=' | sort)"
  want_envs="$(printf '%s\n' \
    OPENCODE_CONFIG=/etc/teknoirbot/opencode.json \
    OPENCODE_DISABLE_PROJECT_CONFIG=1 \
    HOME=/work/home \
    XDG_DATA_HOME=/work/home/.local/share \
    XDG_STATE_HOME=/work/home/.local/state \
    XDG_CACHE_HOME=/work/home/.cache \
    XDG_CONFIG_HOME=/etc/teknoirbot/xdg | sort)"
  [ "$envs" = "$want_envs" ] ||
    problems+="the ENV block is '$(printf '%s' "$envs" | tr '\n' ' ')'; "
  if [ -z "$problems" ]; then
    pass council-runtime
  else
    fail council-runtime "$problems"
  fi
}

# The Coder's tools, the same list the image documents.
test_council_packages() {
  local problems="" stage p
  stage="$(council_stage)"
  for p in tini git curl jq ripgrep ca-certificates python3 python3-venv \
    python3-pip python3-paho-mqtt mosquitto-clients openssh-client less procps \
    wmctrl xclip x11-utils file xz-utils bzip2 unzip patch; do
    grep -qE "^[[:space:]]+${p}[[:space:]]+\\\\$" <<<"$stage" || problems+="$p is not installed; "
  done
  grep -qF -- 'apt-get install -y --no-install-recommends' <<<"$stage" ||
    problems+="the apt install does not use --no-install-recommends; "
  grep -qF 'rm -rf /var/lib/apt/lists/*' <<<"$stage" ||
    problems+="the apt lists are left in the image; "
  if [ -z "$problems" ]; then
    pass council-packages
  else
    fail council-packages "$problems"
  fi
}

# OpenCode's own configuration: it parses, and the shape the council's Coder
# needs (one provider, no sharing, no updates).
test_council_config_json() {
  local problems=""
  if ! python3 -I - "$COUNCIL_CONFIG" >"$TMP/council-config-json.out" 2>&1 <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    cfg = json.load(fh)

problems = []
if cfg.get("enabled_providers") != ["teknoir"]:
    problems.append("enabled_providers is %r" % (cfg.get("enabled_providers"),))
if cfg.get("share") != "disabled":
    problems.append("share is %r" % (cfg.get("share"),))
if cfg.get("update") != "disable":
    problems.append("update is %r" % (cfg.get("update"),))
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems="$(tr '\n' '|' <"$TMP/council-config-json.out")"
  fi
  if [ -z "$problems" ]; then
    pass council-config-json
  else
    fail council-config-json "$problems"
  fi
}

# The model proxy and the bot's key, as the council's pod provides them.
test_council_config_provider() {
  local problems=""
  if ! python3 -I - "$COUNCIL_CONFIG" >"$TMP/council-config-provider.out" 2>&1 <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    cfg = json.load(fh)

provider = (cfg.get("providers") or {}).get("teknoir") or {}
settings = provider.get("settings") or {}

problems = []
if settings.get("baseURL") != "{env:TEKNOIRBOT_API}/model/v1":
    problems.append("baseURL is %r" % (settings.get("baseURL"),))
if settings.get("apiKey") != "{file:/run/teknoirbot/key}":
    problems.append("apiKey is %r" % (settings.get("apiKey"),))
# The proxy labels each request's AUDIT line with the turn the Coder runs for.
# OpenCode reads headers from settings.headers; options.headers is ignored.
if settings.get("headers") != {"x-teknoir-turn": "{env:TEKNOIRBOT_TURN}", "x-teknoir-role": "{env:TEKNOIRBOT_MEMBER}"}:
    problems.append("headers are %r" % (settings.get("headers"),))
# With project configs off, a work directory's .agents/skills is not read: the
# kit's skills are named here.
if cfg.get("skills") != {"paths": ["/etc/teknoirbot/kit-read/skills"]}:
    problems.append("skills is %r" % (cfg.get("skills"),))
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems="$(tr '\n' '|' <"$TMP/council-config-provider.out")"
  fi
  if [ -z "$problems" ]; then
    pass council-config-provider
  else
    fail council-config-provider "$problems"
  fi
}

# The permissions are last-match-wins: the allow-all rule first, then the
# denies that the Coder must not be able to reach past. The effort variants
# stop at high, the proxy's cap.
test_council_config_permissions() {
  local problems=""
  if ! python3 -I - "$COUNCIL_CONFIG" >"$TMP/council-config-perms.out" 2>&1 <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    text = fh.read()
cfg = json.loads(text)

permissions = cfg.get("permissions") or []
allow_all = {"action": "*", "resource": "*", "effect": "allow"}
denied = [
    {"action": "subagent", "resource": "*", "effect": "deny"},
    {"action": "websearch", "resource": "*", "effect": "deny"},
    {"action": "skill", "resource": "report", "effect": "deny"},
    {"action": "skill", "resource": "opencode", "effect": "deny"},
]
models = ((cfg.get("providers") or {}).get("teknoir") or {}).get("models") or {}
thinking = ["claude-opus-5-6", "claude-sonnet-5-6", "claude-sonnet-5-5"]
haiku = "claude-haiku-5-5"

problems = []
if not permissions or permissions[0] != allow_all:
    problems.append("the first permission is %r, not allow-all"
                    % (permissions[0] if permissions else None,))
for rule in denied:
    if rule in permissions[1:]:
        continue
    if rule in permissions:
        problems.append("the %s %s deny rule is before the allow-all rule"
                        % (rule["action"], rule["resource"]))
    else:
        problems.append("no deny rule for %s %s"
                        % (rule["action"], rule["resource"]))
if sorted(models) != sorted(thinking + [haiku]):
    problems.append("the model ids are %r" % (sorted(models),))
if cfg.get("model") != "teknoir/claude-opus-5-6":
    problems.append("model is %r" % (cfg.get("model"),))
if cfg.get("small_model") != "teknoir/" + haiku:
    problems.append("small_model is %r" % (cfg.get("small_model"),))
for name in thinking:
    model = models.get(name) or {}
    reasoning = (model.get("capabilities") or {}).get("reasoning") or {}
    effort = reasoning.get("effort")
    if effort != ["low", "medium", "high"]:
        problems.append("the %s effort list is %r" % (name, effort))
    if (model.get("settings") or {}).get("effort") != "high":
        problems.append("the %s default effort is not high" % name)
    if reasoning.get("supported") is not True:
        problems.append("%s reasoning is not supported" % name)
haiku_reasoning = (((models.get(haiku) or {}).get("capabilities") or {})
                   .get("reasoning") or {})
if haiku_reasoning.get("supported") is not False:
    problems.append("haiku reasoning is not off")
for name in thinking + [haiku]:
    flag = ((models.get(name) or {}).get("compatibility") or {}).get(
        "supportsThinkingBlockBinding")
    if flag is not (name != haiku):
        problems.append("%s supportsThinkingBlockBinding is %r" % (name, flag))
for key in ("model", "small_model"):
    ref = cfg.get(key) or ""
    if not ref.startswith("teknoir/") or ref[len("teknoir/"):] not in models:
        problems.append("%s %r is not a declared model" % (key, ref))
# The proxy caps effort at high: neither name may appear anywhere in the file.
if re.search(r"\b(max|xhigh)\b", text):
    problems.append("the file names max or xhigh")
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems="$(tr '\n' '|' <"$TMP/council-config-perms.out")"
  fi
  if [ -z "$problems" ]; then
    pass council-config-permissions
  else
    fail council-config-permissions "$problems"
  fi
}

# The platform's MCP server, with Code Mode off: its tools go in the request as
# teknoir_<tool>, not behind a search() inside JavaScript.
test_council_config_mcp() {
  local problems=""
  if ! python3 -I - "$COUNCIL_CONFIG" >"$TMP/council-config-mcp.out" 2>&1 <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    cfg = json.load(fh)

mcp = ((cfg.get("mcp") or {}).get("servers") or {}).get("teknoir") or {}

problems = []
if mcp.get("command") != ["tnctl", "mcp"]:
    problems.append("the MCP command is %r" % (mcp.get("command"),))
if mcp.get("codemode") is not False:
    problems.append("codemode is %r, want false" % (mcp.get("codemode"),))
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems="$(tr '\n' '|' <"$TMP/council-config-mcp.out")"
  fi
  if [ -z "$problems" ]; then
    pass council-config-mcp
  else
    fail council-config-mcp "$problems"
  fi
}

# The kit and the config are root-owned in the image, so uid 1000 can neither
# change the provider nor the permissions, and the config is 0644.
test_council_dockerfile_managed() {
  local problems="" stage
  stage="$(council_stage)"
  grep -qF 'tnctl agent install --agent opencode --managed /etc/teknoirbot/kit --audience raw' <<<"$stage" ||
    problems+="the raw kit is not installed with --managed /etc/teknoirbot/kit --audience raw; "
  grep -qF 'tnctl agent list --agent opencode --managed /etc/teknoirbot/kit --audience raw --check' <<<"$stage" ||
    problems+="the raw kit is not checked with --audience raw --check; "
  grep -qF 'COPY rootfs-council/ /' <<<"$stage" ||
    problems+="rootfs-council is not copied into the image; "
  grep -qF 'chown -R root:root /etc/teknoirbot' <<<"$stage" ||
    problems+="/etc/teknoirbot is not root-owned; "
  grep -qF 'chmod -R go-w /etc/teknoirbot' <<<"$stage" ||
    problems+="/etc/teknoirbot is group-writable; "
  grep -qF 'chmod 0644 /etc/teknoirbot/opencode.json' <<<"$stage" ||
    problems+="opencode.json is not 0644; "
  for v in none read creator creator-device; do
    grep -qF "/etc/teknoirbot/opencode-$v.json" <<<"$stage" ||
      problems+="opencode-$v.json is not in the 0644 chmod; "
    grep -qF "/etc/teknoirbot/opencode-$v-shared.json" <<<"$stage" ||
      problems+="opencode-$v-shared.json is not in the 0644 chmod; "
  done
  grep -qF 'install -d -o root -g root -m 0755 /etc/teknoirbot/xdg/opencode' <<<"$stage" ||
    problems+="the read-only config home /etc/teknoirbot/xdg/opencode is not made root-owned; "
  if [ -z "$problems" ]; then
    pass council-dockerfile-managed
  else
    fail council-dockerfile-managed "$problems"
  fi
}

# The kit in two forms: raw for the daemon, which renders it per reader, and one
# rendered kit per level for the Coder, each installed and checked with its
# audience; and each level's OpenCode config names its own kit.
test_council_kit_variants() {
  local problems="" stage v
  stage="$(council_stage)"
  grep -qF 'for v in none read creator creator-device; do' <<<"$stage" ||
    problems+="the per-level kits are not installed in a loop over none read creator creator-device; "
  # shellcheck disable=SC2016 # $v is the Dockerfile's loop variable
  grep -qF 'tnctl agent install --agent opencode --managed "/etc/teknoirbot/kit-$v" --audience "bot-$v"' <<<"$stage" ||
    problems+="a level's kit is not installed with --audience bot-<level>; "
  # shellcheck disable=SC2016 # $v is the Dockerfile's loop variable
  grep -qF 'tnctl agent list --agent opencode --managed "/etc/teknoirbot/kit-$v" --audience "bot-$v" --check' <<<"$stage" ||
    problems+="a level's kit is not checked with --audience bot-<level> --check; "
  for v in none read creator creator-device; do
    [ -f "rootfs-council/etc/teknoirbot/opencode-$v.json" ] ||
      problems+="opencode-$v.json is missing; "
  done
  if ! python3 -I - rootfs-council/etc/teknoirbot >"$TMP/council-kit-variants.out" 2>&1 <<'PY'
import copy
import json
import sys

d = sys.argv[1]
with open(d + "/opencode.json", encoding="utf-8") as fh:
    base = json.load(fh)
problems = []
if base["skills"] != {"paths": ["/etc/teknoirbot/kit-read/skills"]}:
    problems.append("the fallback opencode.json skills is %r, not kit-read" % (base["skills"],))
for v in ("none", "read", "creator", "creator-device"):
    with open("%s/opencode-%s.json" % (d, v), encoding="utf-8") as fh:
        cfg = json.load(fh)
    want = {"paths": ["/etc/teknoirbot/kit-%s/skills" % v]}
    if cfg.get("skills") != want:
        problems.append("opencode-%s.json skills is %r, want %r" % (v, cfg.get("skills"), want))
    a, b = copy.deepcopy(cfg), copy.deepcopy(base)
    a.pop("skills", None)
    b.pop("skills", None)
    if a != b:
        problems.append("opencode-%s.json differs from opencode.json outside skills.paths" % v)
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems+="$(tr '\n' '|' <"$TMP/council-kit-variants.out")"
  fi
  if [ -z "$problems" ]; then
    pass council-kit-variants
  else
    fail council-kit-variants "$problems"
  fi
}

# Ansible: ansible-core in a venv of its own, from a hashed requirements file
# with no dependency resolution, its commands linked into /usr/local/bin and
# its state directed to the work volume.
test_council_ansible() {
  local problems="" stage req t line
  stage="$(council_stage)"
  req="build/ansible-requirements.txt"
  grep -qF 'python3 -m venv /opt/ansible' <<<"$stage" ||
    problems+="there is no /opt/ansible venv; "
  grep -qF -- '--require-hashes --no-deps -r /tmp/ansible-requirements.txt' <<<"$stage" ||
    problems+="pip does not install with --require-hashes --no-deps -r /tmp/ansible-requirements.txt; "
  for t in ansible ansible-playbook ansible-inventory ansible-config ansible-galaxy; do
    grep -qE "(^|[[:space:]])${t}([[:space:];]|$)" <<<"$(grep -F 'for t in ansible' <<<"$stage")" ||
      problems+="$t is not linked into /usr/local/bin; "
  done
  # shellcheck disable=SC2016 # $t is the Dockerfile's loop variable
  grep -qF 'ln -s "/opt/ansible/bin/$t" "/usr/local/bin/$t"' <<<"$stage" ||
    problems+="the links do not point into /opt/ansible/bin; "
  grep -qF 'ANSIBLE_HOME=/work/home/.ansible' <<<"$stage" &&
    grep -qF 'ANSIBLE_LOCAL_TEMP=/tmp/.ansible-local' <<<"$stage" &&
    grep -qF 'ANSIBLE_HOST_KEY_CHECKING=True' <<<"$stage" &&
    grep -qF 'ANSIBLE_RETRY_FILES_ENABLED=False' <<<"$stage" ||
    problems+="the ANSIBLE_* environment is not set; "
  if grep -qE '(^|[^[:alnum:]_-])(ncat|nmap)([^[:alnum:]_-]|$)' <<<"$(grep -vE '^[[:space:]]*#' <<<"$stage")"; then
    problems+="ncat or nmap is installed; "
  fi
  if [ ! -f "$req" ]; then
    problems+="$req is missing; "
  else
    grep -qE '^ansible-core==2\.18\.[0-9]+' "$req" ||
      problems+="$req does not pin ansible-core 2.18.x; "
    # Every requirement carries a hash, and only ==pins.
    while IFS= read -r line; do
      [[ "$line" == *'=='* ]] || {
        problems+="'$line' is not a == pin; "
        continue
      }
    done < <(grep -E '^[A-Za-z]' "$req")
    [ "$(grep -cE '^[A-Za-z]' "$req")" = "$(grep -c -- '--hash=sha256:[0-9a-f]\{64\}' "$req")" ] ||
      problems+="not every requirement has exactly one sha256 hash; "
    if [ "$(grep -oE '^ansible-core==[0-9.]+' "$req" | cut -d= -f3)" != \
      "$(grep -oE '^ARG ANSIBLE_CORE_VERSION=[0-9.]+' <<<"$stage" | cut -d= -f2)" ]; then
      problems+="ANSIBLE_CORE_VERSION differs from the requirements file; "
    fi
  fi
  if [ -z "$problems" ]; then
    pass council-ansible
  else
    fail council-ansible "$problems"
  fi
}

# Each pinned binary is checked and installed in one layer, mode set by the
# ADD/COPY itself: a separate chmod RUN would keep a second copy of the 259 MB
# OpenCode binary in the image. The buildkit tarball stays in its own stage.
test_council_dockerfile_layers() {
  local problems="" stage path chmod_lines
  stage="$(council_stage)"
  # shellcheck disable=SC2016 # ${KUBECTL_VERSION} is the Dockerfile's, not ours
  grep -qF 'ADD --chmod=0755 https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl' <<<"$stage" ||
    problems+="the kubectl ADD does not carry --chmod=0755; "
  grep -qF 'COPY --from=tnctl --chmod=0755 /out/tnctl /usr/local/bin/tnctl' <<<"$stage" ||
    problems+="the tnctl COPY does not carry --chmod=0755; "
  grep -qF 'COPY --from=buildctl --chmod=0755 /out/bin/buildctl /usr/local/bin/buildctl' <<<"$stage" ||
    problems+="buildctl is not copied from its own stage; "
  if grep -qE '^[[:space:]]*ADD[[:space:]].*buildkit' <<<"$stage"; then
    problems+="the council stage adds the buildkit tarball itself; "
  fi
  # The chmod command, not the --chmod= option of an ADD or COPY. The chmod of
  # the unpacked OpenCode binary is inside its RUN, where tar cannot set it.
  chmod_lines="$(grep -vE '^[[:space:]]*#' <<<"$stage" |
    grep -E '(^|[[:space:];&|(])chmod[[:space:]]')"
  for path in /usr/local/bin/kubectl /usr/local/bin/tnctl /usr/local/bin/buildctl; do
    if grep -qF "$path" <<<"$chmod_lines"; then
      problems+="a RUN still chmods $path; "
    fi
  done
  if [ -z "$problems" ]; then
    pass council-dockerfile-layers
  else
    fail council-dockerfile-layers "$problems"
  fi
}

# A FROM can only see the ARGs declared before the first FROM: an ARG inside a
# stage is that stage's, and the base name of a later FROM using it is blank
# (buildkit's --check fails with "base name (${GO_IMAGE}) should not be
# blank"). Every $VAR a FROM uses must therefore be one of BuildKit's
# predefined platform arguments or declared before the first FROM.
test_council_dockerfile_from_args() {
  local problems="" line n=0 var in_stage=0
  local -A declared=(
    [BUILDPLATFORM]=1 [TARGETPLATFORM]=1 [TARGETARCH]=1 [TARGETOS]=1
    [BUILDARCH]=1 [BUILDOS]=1
  )
  while IFS= read -r line; do
    n=$((n + 1))
    case "$line" in
      FROM\ *)
        in_stage=1
        # One line of output per variable: mapfile, not read -a (one line).
        # shellcheck disable=SC2016 # these are the Dockerfile's variables
        mapfile -t vars < <(grep -oE '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' <<<"$line" |
          tr -d '${}')
        for var in "${vars[@]}"; do
          [ -n "${declared[$var]:-}" ] ||
            problems+="line $n: FROM uses \$$var, which no ARG before the first FROM declares; "
        done
        ;;
      ARG\ *)
        if [ "$in_stage" = 0 ]; then
          var="${line#ARG }"
          var="${var%%=*}"
          var="${var%% *}"
          declared[$var]=1
        fi
        ;;
    esac
  done <Dockerfile
  if [ -z "$problems" ]; then
    pass council-dockerfile-from-args
  else
    fail council-dockerfile-from-args "$problems"
  fi
}

# The council image's tnctl ref: a branch or a tag would be fetched as it is,
# and BuildKit's cache would keep the first commit it ever fetched. The
# Makefile refuses anything but the full commit, before docker runs.
test_council_makefile() {
  local bindir="$TMP/council-make-bin" docker_log="$TMP/council-make-docker.log" rc out
  local full=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$bindir"
  printf '#!/bin/sh\nprintf "docker %%s\\n" "$*" >>"%s"\n' "$docker_log" >"$bindir/docker"
  chmod 0755 "$bindir/docker"
  : >"$docker_log"

  # 1. No TNCTL_REF at all: the message names the commit the image needs, and
  #    docker is never called.
  out="$(env -i PATH="$bindir:$TEST_PATH" make image-council 2>&1)"
  rc=$?
  if [ "$rc" != 0 ] && [ ! -s "$docker_log" ] &&
    [[ "$out" == *"set TNCTL_REF to the teknoir/cli commit with 'tnctl council serve'"* ]]; then
    pass council-makefile-no-ref
  else
    fail council-makefile-no-ref "exit $rc, docker called: $([ -s "$docker_log" ] && echo yes || echo no), output '$(tr '\n' '|' <<<"$out")'"
  fi

  # 2. A branch name is not the commit: fetch would take whatever it points at
  #    now, and BuildKit's cache would keep the first one.
  : >"$docker_log"
  out="$(env -i PATH="$bindir:$TEST_PATH" make image-council TNCTL_REF=main 2>&1)"
  rc=$?
  if [ "$rc" != 0 ] && [ ! -s "$docker_log" ] &&
    [[ "$out" == *"TNCTL_REF must be a full 40-character teknoir/cli commit"* ]]; then
    pass council-makefile-ref-not-a-commit
  else
    fail council-makefile-ref-not-a-commit "exit $rc, docker called: $([ -s "$docker_log" ] && echo yes || echo no), output '$(tr '\n' '|' <<<"$out")'"
  fi

  # 3. The full commit: the build is the council target, amd64 only, with both
  #    build args and the dev-council tag.
  out="$(env -i PATH="$TEST_PATH" make -n image-council TNCTL_REF="$full" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ] &&
    grep -qF 'docker buildx build --target council --platform linux/amd64' <<<"$out" &&
    grep -qF -- "--build-arg TNCTL_REF=$full" <<<"$out" &&
    grep -qF -- '--build-arg TNCTL_VERSION=dev' <<<"$out" &&
    grep -qF -- '-t ghcr.io/teknoir/teknoir-desktop:dev-council' <<<"$out"; then
    pass council-makefile-build
  else
    fail council-makefile-build "exit $rc, output '$(tr '\n' '|' <<<"$out")'"
  fi

  # 4. The old target is gone, not an alias for this one.
  out="$(env -i PATH="$TEST_PATH" make image-agent 2>&1)"
  rc=$?
  if [ "$rc" != 0 ] && [[ "$out" == *"No rule to make target"* ]]; then
    pass council-makefile-no-image-agent
  else
    fail council-makefile-no-image-agent "exit $rc, output '$(tr '\n' '|' <<<"$out")'"
  fi
}

# Shared-desktop artifacts in the council stage: relay-backed OpenCode configs,
# unified PATH profile, in-cluster kubeconfig, Homebrew bootstrap, Chromium
# RestoreOnStartup policy, login-shell terminal patch, and uid 1001 user.
test_council_shared_desktop() {
  local problems="" stage v
  stage="$(council_stage)"

  for v in none read creator creator-device; do
    [ -f "rootfs-council/etc/teknoirbot/opencode-$v-shared.json" ] ||
      problems+="opencode-$v-shared.json is missing; "
  done
  if ! python3 -I - rootfs-council/etc/teknoirbot >"$TMP/council-shared.out" 2>&1 <<'PY'
import copy, json, sys
d = sys.argv[1]
problems = []
for v in ("none", "read", "creator", "creator-device"):
    with open(f"{d}/opencode-{v}.json", encoding="utf-8") as fh:
        base = json.load(fh)
    with open(f"{d}/opencode-{v}-shared.json", encoding="utf-8") as fh:
        shared = json.load(fh)
    settings = shared["providers"]["teknoir"]["settings"]
    if settings.get("baseURL") != "{env:TEKNOIRBOT_RELAY}/v1/model/v1":
        problems.append(f"opencode-{v}-shared.json baseURL is {settings.get('baseURL')!r}")
    if settings.get("apiKey") != "{env:TEKNOIRBOT_TASK_TOKEN}":
        problems.append(f"opencode-{v}-shared.json apiKey is {settings.get('apiKey')!r}")
    a, b = copy.deepcopy(shared), copy.deepcopy(base)
    a["providers"]["teknoir"]["settings"].pop("baseURL", None)
    a["providers"]["teknoir"]["settings"].pop("apiKey", None)
    b["providers"]["teknoir"]["settings"].pop("baseURL", None)
    b["providers"]["teknoir"]["settings"].pop("apiKey", None)
    if a != b:
        problems.append(f"opencode-{v}-shared.json differs from opencode-{v}.json outside baseURL/apiKey")
if problems:
    sys.exit("; ".join(problems))
PY
  then
    problems+="$(tr '\n' '|' <"$TMP/council-shared.out"); "
  fi

  if ! python3 -I -c '
import json, sys
with open("rootfs-council/etc/chromium/policies/managed/teknoir-shared.json", encoding="utf-8") as fh:
    data = json.load(fh)
if data != {"RestoreOnStartup": 1}:
    sys.exit("unexpected shared chromium policy: %r" % (data,))
' >"$TMP/shared-policy.out" 2>&1; then
    problems+="$(tr '\n' '|' <"$TMP/shared-policy.out"); "
  fi

  [ -f rootfs-council/etc/profile.d/teknoir.sh ] || problems+="etc/profile.d/teknoir.sh missing; "
  [ -f rootfs-council/etc/teknoir/kubeconfig ] || problems+="etc/teknoir/kubeconfig missing; "
  [ -f rootfs-council/etc/ssh/ssh_config.d/50-teknoir-home.conf ] || problems+="50-teknoir-home.conf missing; "
  [ -x rootfs-council/usr/local/bin/teknoir-brew-setup ] || problems+="teknoir-brew-setup missing or not executable; "
  # shellcheck disable=SC2016 # literal ${HOME} in ssh_config
  grep -qF 'UserKnownHostsFile ${HOME}/.ssh/known_hosts' rootfs-council/etc/ssh/ssh_config.d/50-teknoir-home.conf ||
    problems+="50-teknoir-home.conf missing UserKnownHostsFile; "
  grep -qF 'tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token' rootfs-council/etc/teknoir/kubeconfig ||
    problems+="kubeconfig missing projected SA tokenFile; "
  grep -qF 'namespace: apps' rootfs-council/etc/teknoir/kubeconfig ||
    problems+="kubeconfig missing default namespace apps; "
  grep -qF 'useradd -u 1001 -g 1000' <<<"$stage" ||
    problems+="council stage missing uid 1001 user; "
  grep -qF '/home/linuxbrew' <<<"$stage" ||
    problems+="council stage missing /home/linuxbrew directory; "
  grep -qF 'command-login-shell' <<<"$stage" ||
    problems+="council stage missing command-login-shell terminal patch; "

  # Verify profile.d script prepends the expected directories cleanly.
  local got_path
  # shellcheck disable=SC2016 # $PATH expands inside the child sh after sourcing teknoir.sh
  got_path="$(env -i HOME=/home/desktop PATH=/usr/local/bin:/usr/bin:/bin \
    sh -c '. rootfs-council/etc/profile.d/teknoir.sh && printf "%s" "$PATH"')"
  case "$got_path" in
    /home/desktop/.local/bin:/home/desktop/bin:/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:/home/desktop/.cargo/bin:/home/desktop/go/bin:/home/desktop/.npm-global/bin:/usr/local/bin:/usr/bin:/bin) ;;
    *) problems+="profile.d PATH is '$got_path'; " ;;
  esac

  if [ -z "$problems" ]; then
    pass council-shared-desktop
  else
    fail council-shared-desktop "$problems"
  fi
}

# Runtime test of shared-desktop entrypoint supervision using stand-in programs:
# env reset, /etc/skel seeding, cd "$HOME", initial agent.json mode 0644,
# crashing desk agent restart with exponential backoff and idle reset, and clean
# shutdown when the session exits.
test_desk_agent_runtime() {
  local work="$TMP/desk-agent-rt" stub="$TMP/desk-agent-rt/bin"
  local home="$work/home" run="$work/run" rc problems=""
  mkdir -p "$stub" "$home" "$run"

  # Stand-in Xvnc: creates the unix socket and waits for TERM.
  cat >"$stub/Xvnc" <<'SH'
#!/bin/sh
sock=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-rfbunixpath" ]; then
    sock="$2"
    shift 2
  else
    shift
  fi
done
python3 -I -c '
import os, signal, socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(1)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
while True:
    time.sleep(10)
' "$sock"
SH

  # Stand-in xauth: no-op.
  cat >"$stub/xauth" <<'SH'
#!/bin/sh
exit 0
SH

  # Stand-in dbus-launch: records env + cwd, waits for 3 tnctl starts, then exits 5.
  cat >"$stub/dbus-launch" <<SH
#!/bin/sh
pwd >"$work/session.cwd"
env | sort >"$work/session.env"
i=0
while [ "\$i" -lt 100 ]; do
  if [ -f "$work/tnctl.count" ] && [ "\$(wc -l <"$work/tnctl.count")" -ge 3 ]; then
    exit 5
  fi
  /bin/sleep 0.05
  i=\$((i + 1))
done
exit 9
SH

  # Stand-in websockify: sleeps until TERM.
  cat >"$stub/websockify" <<'SH'
#!/bin/sh
trap 'exit 0' TERM INT
while true; do /bin/sleep 10; done
SH

  # Stand-in tnctl: simulates a crash while acting so the supervisor must reset
  # agent.json to idle and back off exponentially.
  cat >"$stub/tnctl" <<SH
#!/bin/sh
printf 'run\n' >>"$work/tnctl.count"
status=""
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--status-file" ]; then
    status="\$2"
    shift 2
  else
    shift
  fi
done
if [ -n "\$status" ]; then
  printf '{"acting":true,"label":"stuck","paused":false}\n' >"\$status"
fi
exit 1
SH

  # Stand-in sleep: records backoff seconds and finishes quickly.
  cat >"$stub/sleep" <<SH
#!/bin/sh
case "\$1" in
  0.*) exec /bin/sleep "\$1" ;;
  *) printf '%s\n' "\$1" >>"$work/sleep.log"; exec /bin/sleep 0.05 ;;
esac
SH

  # Stand-in rm: never touches host /tmp/.X* locks outside $work.
  cat >"$stub/rm" <<SH
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    "$work"/*) /bin/rm -rf -- "\$arg" ;;
  esac
done
SH

  chmod 0755 "$stub/Xvnc" "$stub/xauth" "$stub/dbus-launch" "$stub/websockify" "$stub/tnctl" "$stub/sleep" "$stub/rm"

  # Pre-populate a custom ~/.bashrc to confirm seeding does not clobber it.
  printf '# custom bashrc\n' >"$home/.bashrc"

  local ep_abs="$PWD/$ENTRYPOINT"
  (
    cd /tmp || exit 1
    env -i PATH="$stub:$TEST_PATH" \
      HOME="$home" \
      XDG_CONFIG_HOME=/etc/teknoirbot/xdg \
      XDG_DATA_HOME=/work/home/.local/share \
      XDG_STATE_HOME=/work/home/.local/state \
      XDG_CACHE_HOME=/work/home/.cache \
      OPENCODE_CONFIG=/etc/teknoirbot/opencode.json \
      OPENCODE_DISABLE_PROJECT_CONFIG=1 \
      ANSIBLE_HOME=/work/home/.ansible \
      DESKTOP_DISPLAY=:99 \
      DESKTOP_SOCKET="$run/vnc.sock" \
      DESKTOP_XAUTH_FILE="$run/Xauthority" \
      DESKTOP_NOTICE_FILE="$run/notice.json" \
      DESKTOP_AGENT_FILE="$run/agent.json" \
      DESKTOP_DESK_SOCKET="$run/desk.sock" \
      DESKTOP_DESK_AGENT=1 \
      bash "$ep_abs" >"$work/out" 2>"$work/err"
  )
  rc=$?

  [ "$rc" = 5 ] || problems+="exit $rc, want 5; "
  [ "$(cat "$work/session.cwd" 2>/dev/null)" = "$home" ] ||
    problems+="session cwd '$(cat "$work/session.cwd" 2>/dev/null)', want '$home'; "
  if grep -qE '^(XDG_CONFIG_HOME|XDG_DATA_HOME|XDG_STATE_HOME|XDG_CACHE_HOME|OPENCODE_CONFIG|OPENCODE_DISABLE_PROJECT_CONFIG|ANSIBLE_HOME)=' "$work/session.env"; then
    problems+="council env leaked to session; "
  fi
  [ "$(stat -c %a "$run/agent.json" 2>/dev/null)" = 644 ] ||
    problems+="agent.json mode $(stat -c %a "$run/agent.json" 2>/dev/null), want 644; "
  [ "$(cat "$run/agent.json" 2>/dev/null)" = '{"acting":false,"label":"","paused":false}' ] ||
    problems+="agent.json after crash not reset to idle: '$(cat "$run/agent.json" 2>/dev/null)'; "
  local sleeps
  sleeps="$(tr '\n' ',' <"$work/sleep.log" 2>/dev/null)"
  case "$sleeps" in
    2,4,*) ;;
    *) problems+="expected backoff sequence 2,4,..., got '$sleeps'; " ;;
  esac
  if [ -r /etc/skel/.profile ] && [ ! -f "$home/.profile" ]; then
    problems+="did not seed ~/.profile from /etc/skel; "
  fi
  [ "$(cat "$home/.bashrc")" = "# custom bashrc" ] ||
    problems+="clobbered existing ~/.bashrc; "

  # Also verify HOME=/work/home resets to /home/desktop, migrated 0700 /work
  # gains 2770 + group access on chat-*/.coder (skipping symlinks), and
  # write_agent_status_idle preserves paused=true when privacy marker exists.
  local mwork="$work/migrated-work"
  mkdir -p "$mwork/chat-12345678/inbox" "$mwork/chat-12345678/outbox" "$mwork/.coder/opencode"
  printf 'thr_1\n' >"$mwork/chat-12345678/.thread"
  printf 'hi\n' >"$mwork/chat-12345678/outbox/report.txt"
  chmod 0700 "$mwork" "$mwork/chat-12345678" "$mwork/chat-12345678/inbox" "$mwork/chat-12345678/outbox" "$mwork/.coder" "$mwork/.coder/opencode"
  chmod 0600 "$mwork/chat-12345678/.thread" "$mwork/chat-12345678/outbox/report.txt"
  # Symlink outside mwork must never have its target chmodded.
  local outside="$work/outside-secret"
  printf 'secret\n' >"$outside"
  chmod 0600 "$outside"
  ln -s "$outside" "$mwork/chat-12345678/outbox/escape"
  : >"$run/privacy"

  cat >"$stub/dbus-launch" <<SH
#!/bin/sh
printf '%s\n' "\$HOME" >"$work/reset.home"
# Let the stub desk agent crash once and the supervisor reset agent2.json to idle.
/bin/sleep 0.15
exit 0
SH
  chmod 0755 "$stub/dbus-launch"
  env -i PATH="$stub:$TEST_PATH" \
    HOME=/work/home \
    DESKTOP_DISPLAY=:99 \
    DESKTOP_SOCKET="$run/vnc2.sock" \
    DESKTOP_XAUTH_FILE="$run/Xauthority2" \
    DESKTOP_NOTICE_FILE="$run/notice2.json" \
    DESKTOP_AGENT_FILE="$run/agent2.json" \
    DESKTOP_PRIVACY_FILE="$run/privacy" \
    DESKTOP_WORK_DIR="$mwork" \
    DESKTOP_DESK_SOCKET="$run/desk2.sock" \
    DESKTOP_DESK_AGENT=1 \
    bash "$ENTRYPOINT" >"$work/out2" 2>"$work/err2"
  rc=$?
  [ "$rc" = 0 ] || problems+="home-reset exit $rc, want 0; "
  [ "$(cat "$work/reset.home" 2>/dev/null)" = "/home/desktop" ] ||
    problems+="HOME=/work/home became '$(cat "$work/reset.home" 2>/dev/null)', want /home/desktop; "
  [ "$(stat -c %a "$mwork" 2>/dev/null)" = 2770 ] ||
    problems+="migrated /work mode $(stat -c %a "$mwork" 2>/dev/null), want 2770; "
  [ "$(stat -c %a "$mwork/chat-12345678" 2>/dev/null)" = 2770 ] ||
    problems+="migrated chat dir mode $(stat -c %a "$mwork/chat-12345678" 2>/dev/null), want 2770; "
  [ "$(stat -c %a "$mwork/chat-12345678/.thread" 2>/dev/null)" = 660 ] ||
    problems+="migrated .thread mode $(stat -c %a "$mwork/chat-12345678/.thread" 2>/dev/null), want 660; "
  [ "$(stat -c %a "$mwork/.coder/opencode" 2>/dev/null)" = 2770 ] ||
    problems+="migrated .coder/opencode mode $(stat -c %a "$mwork/.coder/opencode" 2>/dev/null), want 2770; "
  [ "$(stat -c %a "$outside" 2>/dev/null)" = 600 ] ||
    problems+="symlink target outside /work had mode changed to $(stat -c %a "$outside" 2>/dev/null); "
  [ "$(cat "$run/agent2.json" 2>/dev/null)" = '{"acting":false,"label":"","paused":true}' ] ||
    problems+="agent2.json with privacy marker was '$(cat "$run/agent2.json" 2>/dev/null)', want paused:true; "

  if [ -z "$problems" ]; then
    pass desk-agent-runtime
  else
    fail desk-agent-runtime "$problems (stderr: $(tail -5 "$work/err" | tr '\n' '|'))"
  fi
}

# --- run --------------------------------------------------------------------

test_shellcheck
test_hadolint
test_chromium_policy_json
test_xfconf_xml
test_theme_xml
test_gtk_theme
test_gtk_settings
test_fonts
test_dockerfile_theme_packages
test_theme_palette
test_xfwm4_theme
test_panel_config
test_terminal_config
test_desktop_backdrop
test_theme_contrast
test_theme_migrate
test_seccomp_profile
test_novnc_extra
test_novnc_theme
test_dockerfile_dev_shm
test_entrypoint_vectors
test_notice
test_notice_locale
test_notice_file
test_browser_wrapper
test_browser_live
test_browser_profile_seed
test_desktop_entries
test_manifests
test_host_unit
test_host_session
test_host_session_theme
test_host_bundle
test_host_bundle_python
test_index_redirect
test_notice_script
test_healthcheck
test_healthcheck_bad_http
test_healthcheck_blacklisted
test_council_no_claude
test_council_no_rootfs_agent
test_council_stage
test_council_opencode_pin
test_council_go_image
test_council_runtime
test_council_packages
test_council_config_json
test_council_config_provider
test_council_config_permissions
test_council_config_mcp
test_council_dockerfile_managed
test_council_kit_variants
test_council_ansible
test_council_dockerfile_layers
test_council_dockerfile_from_args
test_council_makefile
test_council_shared_desktop
test_desk_agent_runtime

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
