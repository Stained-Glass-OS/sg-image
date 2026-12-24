#!/bin/bash
# Voice typing's speech model for this build: sg-speech-model-parakeet as our
# apt repository publishes it, unchanged.
#
#   speech-model/from-repo.sh SG_SESSION_DIR CACHE_DIR OUT_DIR
#
# The model's files are nowhere else any more: the Hugging Face revision they
# came from is gone (404, 2026-12). sg-session's sgspeech.py names the package
# file (PACKAGE_URL, size, SHA-256) and the files in it (FILES), one definition
# with sg-speechd, which takes the model from the same file. It is downloaded
# once into CACHE_DIR, going on where an interrupted download stopped, checked,
# every file in it checked too, and copied to OUT_DIR with its source id. The
# very file that is published: its version and contents stay as they are.
#
# A new model is built by hand with build-deb.sh; its file, put into CACHE_DIR,
# is used once sgspeech.py names it.
#
# Mutants (test/speech-model-deb-test.sh): SG_MUTANT_SPEECH_DEB_UNCHECKED,
# SG_MUTANT_SPEECH_FILES_UNCHECKED.
# SPDX-License-Identifier: AGPL-3.0-or-later
set -euo pipefail
SESSION=${1:?usage: from-repo.sh SG_SESSION_DIR CACHE_DIR OUT_DIR}
CACHE=${2:?usage}
OUT=${3:?usage}
log() { echo "[speech-model] $*"; }
mkdir -p "$CACHE" "$OUT"
{ read -r PKG; read -r FILE; read -r URL; read -r SUM; } < <(python3 -c '
import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
import sgspeech as s
print(s.PACKAGE_NAME, s.PACKAGE_FILE, s.PACKAGE_URL, s.PACKAGE_SHA256, sep="\n")' "$SESSION/speech")
[[ -n "${SUM:-}" ]] || { echo "from-repo: no PACKAGE_... in $SESSION/speech/sgspeech.py" >&2; exit 1; }
DEB=$CACHE/$FILE
is_it() { [[ -f "$1" ]] && { [[ "${SG_MUTANT_SPEECH_DEB_UNCHECKED:-0}" == 1 ]] || echo "$SUM  $1" | sha256sum -c - >/dev/null 2>&1; }; }

if is_it "$DEB"; then
    log "$FILE (cached)"
else
    rm -f "$DEB"
    log "downloading $URL"
    # what is there is gone on from; a complete file that is not the pinned
    # one (a damaged piece from an earlier run) is started over, once
    spoilt=0 have=
    for try in 1 2 3 4 5; do
        rc=0; curl -fsSL --connect-timeout 20 --speed-time 60 --speed-limit 1000 -C - -o "$DEB.part" "$URL" || rc=$?
        if is_it "$DEB.part"; then have=1; break; fi
        case $rc in
            0|33) rm -f "$DEB.part"; spoilt=$((spoilt + 1)); [[ $spoilt == 2 ]] && break ;;
            22|37) break ;;   # the server, or the file system, says no
            *) sleep $((try * 5)) ;;
        esac
    done
    [[ -n "$have" ]] || { echo "from-repo: $URL could not be had, or is not the pinned file (SHA-256 $SUM; curl: $rc)" >&2; exit 1; }
    mv "$DEB.part" "$DEB"
    rm -f "$DEB.src"
fi

# every file of the model, as sgspeech.FILES has it
[[ "${SG_MUTANT_SPEECH_FILES_UNCHECKED:-0}" == 1 ]] || dpkg-deb --fsys-tarfile "$DEB" | python3 -c '
import hashlib, sys, tarfile
sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
import sgspeech
base = "./usr/share/stained-glass-speech/%s/" % sgspeech.MODEL_NAME
want = {base + f[0]: f[-2:] for f in sgspeech.FILES}
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tar:
    for m in tar:
        if m.name not in want or not m.isreg():
            continue
        size, sha = want.pop(m.name)
        h, src = hashlib.sha256(), tar.extractfile(m)
        for block in iter(lambda: src.read(1 << 20), b""):
            h.update(block)
        if m.size != size or h.hexdigest() != sha:
            sys.exit("from-repo: %s is not the file sgspeech.FILES has" % m.name)
if want:
    sys.exit("from-repo: the package lacks %s" % ", ".join(sorted(want)))
' "$SESSION/speech"

# its source id, as published beside it (repo/build-repo.sh)
[[ -s "$DEB.src" ]] || curl -fsSL --retry 3 -o "$DEB.src" "$URL.src" 2>/dev/null || rm -f "$DEB.src"
rm -f "$OUT/${PKG}_"*.deb
cp "$DEB" "$OUT/"
if [[ -s "$DEB.src" ]]; then echo "$PKG $(head -n1 "$DEB.src")" >> "$OUT/SOURCES"
else log "WARNING: no source id published for $FILE"; fi
log "staged $FILE as published, every file checked"
