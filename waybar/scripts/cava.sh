#!/usr/bin/env bash
# Cava-based Waybar audio visualizer widget
# Original concept not my own work; hardened for robustness.
# repo-owner note: I do not remember where I got this config from, If this is yours,
# feel free to add credit.
set -uo pipefail

# ---------- config ----------
BARS=14
FRAMERATE=30
TOOLTIP_INTERVAL=3         # seconds between playerctl polls (was: every frame)
MAX_RESTARTS=5
RESTART_WINDOW=30          # seconds; if cava dies this often this fast, back off hard

# bar="▁▂▃▄▅▆▇█"
# bar="🞡🞡🞢🞣🞤🞥🞦🞦"
# bar="🞄🞅🞆🞇🞈🞉🞊🞋"
bar="🞌🞄🞇🞣🞤🞥🞦🞦"
# bar="🞎🞔🞏🞐🞑🞒🞓🞕"        # worst so far, looks like font error.
# bar="◴◷◶◵◰◳◲◱"    # wont work well even with terminal fornts
# bar="🞯🞯🞰🞰🞱🞲🞳🞴"

# NOTE: Find more UTF-8 symbols here: https://www.w3schools.com/charsets/ref_utf_symbols_intro.asp

bar_length=${#bar}          # must match ascii_max_range+1 below

# ${#bar} only counts 8 glyphs (not raw bytes) under a UTF-8 locale.
# Under C/POSIX locale bash counts bytes instead and this whole script
# silently breaks (dict built with garbage indices). Fail loud instead.
if (( bar_length != 8 )); then
    printf '{"text": "!", "tooltip": "locale not UTF-8 (LANG=%s), bar glyph count wrong"}\n' "${LANG:-unset}"
    exit 1
fi

# ---------- dependency checks ----------
for dep in cava sed; do
    command -v "$dep" >/dev/null 2>&1 || {
        printf '{"text": "cava: missing %s", "tooltip": "install %s"}\n' "$dep" "$dep"
        exit 1
    }
done
HAVE_PLAYERCTL=1
command -v playerctl >/dev/null 2>&1 || HAVE_PLAYERCTL=0

# ---------- unique, race-free temp files ----------
config_file=$(mktemp /tmp/cava_waybar_config.XXXXXX) || exit 1
tooltip_file=$(mktemp /tmp/cava_waybar_tooltip.XXXXXX) || exit 1
printf 'Nothing playing' > "$tooltip_file"

fifo=$(mktemp -u /tmp/cava_waybar_fifo.XXXXXX)
mkfifo "$fifo" || exit 1

cleanup() {
    trap - EXIT INT TERM
    [[ -n "${tooltip_pid:-}" ]] && kill "$tooltip_pid" 2>/dev/null
    [[ -n "${cava_pid:-}" ]] && kill "$cava_pid" 2>/dev/null
    rm -f "$config_file" "$tooltip_file" "${tooltip_file}.new" "$fifo"
    exit 0
}
trap cleanup EXIT INT TERM

# ---------- kill any stale instance of *this* script's cava, give it time to release the audio device ----------
pkill -f "cava -p /tmp/cava_waybar_config\." 2>/dev/null || true
sleep 0.2

# ---------- write cava config ----------
cat > "$config_file" <<EOF
[general]
framerate = ${FRAMERATE}
bars = ${BARS}

[input]
method = pulse
source = auto

[output]
method = raw
raw_target = /dev/stdout
data_format = ascii
ascii_max_range = $((bar_length - 1))
EOF

# ---------- sed dict to map digits -> bar glyphs ----------
dict="s/;//g"
for ((i = 0; i < bar_length; i++)); do
    dict+=";s/$i/${bar:$i:1}/g"
done

# ---------- pure-bash escaping (no subshell per call) ----------
escape_json() {
    local s=$1
    s=${s//\\/\\\\}     # backslash first
    s=${s//\"/\\\"}      # then quotes (safe: new backslashes won't be re-escaped)
    s=${s//&/\&amp;}
    s=${s//</\&lt;}
    s=${s//>/\&gt;}
    s=${s//$'\n'/ }      # strip newlines - would break the JSON-per-line protocol
    s=${s//$'\r'/}
    printf '%s' "$s"
}

# ---------- background tooltip updater (polls playerctl at low frequency, not per-frame) ----------
tooltip_updater() {
    local tmp
    while true; do
        if [[ "$HAVE_PLAYERCTL" -eq 1 ]]; then
 	   tmp=$(
    playerctl -a metadata -f '{{status}}|{{artist}} - {{title}}' 2>/dev/null |
    awk -F'|' '
        $1=="Playing" { print $2; exit }
        !seen { fallback=$2; seen=1 }
        END { if (!printed) print fallback }
    '
)
	fi
        tmp=${tmp:-"Nothing playing"}
        # atomic-ish write so the reader never sees a half-written file
        printf '%s' "$tmp" > "${tooltip_file}.new" && mv -f "${tooltip_file}.new" "$tooltip_file"
        sleep "$TOOLTIP_INTERVAL"
    done
}
tooltip_updater &
tooltip_pid=$!

# ---------- main loop with crash recovery + backoff ----------
restart_count=0
window_start=$(date +%s)

while true; do
    now=$(date +%s)
    if (( now - window_start > RESTART_WINDOW )); then
        restart_count=0
        window_start=$now
    fi
    if (( restart_count >= MAX_RESTARTS )); then
        tooltip=$(cat "$tooltip_file" 2>/dev/null || echo "cava crash-looping")
        printf '{"text": "!", "tooltip": "cava crash-looping, giving up"}\n'
        sleep 5
        continue
    fi

    cava -p "$config_file" > "$fifo" 2>/dev/null &
    cava_pid=$!

    # if this loop exits, cava either died or the fifo/pipe broke
    sed -u "$dict" < "$fifo" | \
    while IFS= read -r line; do
        tooltip=$(cat "$tooltip_file" 2>/dev/null)
        tooltip=${tooltip:-"Nothing playing"}
        esc_text=$(escape_json "$line")
        esc_tooltip=$(escape_json "$tooltip")
        printf '{"text": "%s", "tooltip": "%s"}\n' "$esc_text" "$esc_tooltip"
    done

    kill "$cava_pid" 2>/dev/null
    wait "$cava_pid" 2>/dev/null
    restart_count=$((restart_count + 1))
    sleep 0.5
done
