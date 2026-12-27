#!/bin/bash
# Re-interleave badly muxed [upscaled] files — no re-encoding, streams bit-identical.
#
# Some July-2026 outputs (ffmpeg concat+mux, then a single-input mkvmerge
# "rebuild seek index") have the audio/subtitles for the first N minutes stored
# *before* any video: e.g. Synecdoche's first 481 clusters were audio 0→2405 s,
# then video from 0. Players that start or seek via the video cues land where
# the audio is ~40 min ahead → no/wrong audio until it catches up. A single-input
# remux (fix-cues.sh) keeps that packet order; reading the file as two inputs
# (video from one, everything else from the other) lets mkvmerge re-interleave.
#
# Detection: seek with ffmpeg and check the first audio packet lands near the
# target (normal: within one video GOP, ~10 s).
#
# Usage: ./fix-interleave.sh [--dry-run] [file.mkv ...]
#        (no files: every *[upscaled].mkv in /mnt/jellyfin-movies and /mnt/jellyfin-shows)

DRY=0
[ "$1" = "--dry-run" ] && { DRY=1; shift; }
SEEK_TOLERANCE=20   # seconds
FIXED=0; OK=0; SKIPPED=0; FAILED=0

ts() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# worst_seek_error <file> — max |first audio pts after seek - target| in seconds
worst_seek_error() {
    local f="$1" t a worst=0 d
    for t in 0 300 600 900 1800 3600; do
        a=$(ffmpeg -nostdin -v error -ss "$t" -copyts -i "$f" -map 0:a:0 -c copy \
                -frames:a 1 -f framemd5 - 2>/dev/null | grep -v '^#' | awk -F', *' '{print $2/1000}')
        [ -z "$a" ] && continue
        d=$(awk -v a="$a" -v t="$t" 'BEGIN{d=a-t; if(d<0)d=-d; printf "%.0f", d}')
        [ "$d" -gt "$worst" ] && worst=$d
    done
    echo "$worst"
}

# stream_hash <file> <stream spec> — hash of every packet's timing + payload
stream_hash() {
    ffmpeg -nostdin -v error -i "$1" -map "0:$2" -c copy -f framemd5 - | grep -v '^#' | md5sum | cut -d' ' -f1
}

if [ $# -gt 0 ]; then
    FILES=("$@")
else
    mapfile -t FILES < <(find /mnt/jellyfin-movies /mnt/jellyfin-shows -name "*\[upscaled\].mkv" 2>/dev/null | sort)
fi

ts "=== Interleave check: ${#FILES[@]} file(s)$([ $DRY = 1 ] && echo ' (dry run)') ==="

for INPUT in "${FILES[@]}"; do
    NAME=$(basename "$INPUT")
    ERR=$(worst_seek_error "$INPUT")
    if [ "$ERR" -le "$SEEK_TOLERANCE" ]; then
        OK=$((OK + 1))
        continue
    fi
    ts "BAD (seek off by ${ERR}s): $NAME"
    [ $DRY = 1 ] && continue

    if fuser "$INPUT" &>/dev/null; then
        ts "  SKIP (file in use)"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    TMP="/tmp/fix_interleave_$$.mkv"
    START_T=$(date +%s)
    mkvmerge -o "$TMP" -A -S -B -M --no-chapters --no-global-tags "$INPUT" -D "$INPUT" \
        2>&1 | grep -E "Warning|Error" | tail -3
    RC=${PIPESTATUS[0]}
    if [ "$RC" -ge 2 ] || [ ! -s "$TMP" ]; then
        ts "  ERROR: mkvmerge failed (rc=$RC) — original untouched"
        rm -f "$TMP"; FAILED=$((FAILED + 1)); continue
    fi

    # Every stream must be packet-identical, and seeking must now work
    BAD_STREAMS=""
    for S in $(ffprobe -v error -show_entries stream=index -of csv=p=0 "$INPUT"); do
        [ "$(stream_hash "$INPUT" "$S")" = "$(stream_hash "$TMP" "$S")" ] || BAD_STREAMS+=" $S"
    done
    NEW_ERR=$(worst_seek_error "$TMP")
    if [ -n "$BAD_STREAMS" ] || [ "$NEW_ERR" -gt "$SEEK_TOLERANCE" ]; then
        ts "  ERROR: verification failed (streams differ:${BAD_STREAMS:- none}; seek off ${NEW_ERR}s) — original untouched"
        rm -f "$TMP"; FAILED=$((FAILED + 1)); continue
    fi

    if cp "$TMP" "$INPUT.part" && mv -f "$INPUT.part" "$INPUT"; then
        ts "  Fixed in $(( $(date +%s) - START_T ))s (seek now within ${NEW_ERR}s)"
        FIXED=$((FIXED + 1))
    else
        rm -f "$INPUT.part"
        ts "  ERROR: copy back failed — original untouched"
        FAILED=$((FAILED + 1))
    fi
    rm -f "$TMP"
done

echo ""
echo "=== Summary ==="
echo "  OK:      $OK"
echo "  Fixed:   $FIXED"
echo "  Skipped: $SKIPPED"
echo "  Failed:  $FAILED"
[ "$FAILED" -eq 0 ]
