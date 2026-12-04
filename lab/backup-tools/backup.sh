#!/usr/bin/env sh
# Argo CD backup per reference doc 4.5:
#   export -> age encrypt -> upload to S3 -> prune to the last $KEEP backups.
# FIXES vs the doc snippet (recorded):
#  - `argocd admin export` logs INFO to stderr; stdout alone is the archive.
#  - The doc does not specify the object name; we use backup-<UTC ts>.tar.age
#    so restore can pick "the most recent" deterministically.
#  - Pruning uses mc ls/find semantics; a listing failure must NOT delete
#    anything (never prune on an empty list).
# Secrets arrive only via environment (mounted Secret); nothing sensitive is
# logged — the log line the plan waits for is `backup_ok`.
set -eu

: "${AGE_PUBLIC_KEY:?AGE_PUBLIC_KEY required}"
: "${S3_ENDPOINT:?S3_ENDPOINT required}"
: "${S3_BUCKET:?S3_BUCKET required}"
: "${S3_ACCESS_KEY:?S3_ACCESS_KEY required}"
: "${S3_SECRET_KEY:?S3_SECRET_KEY required}"
KEEP="${KEEP:-12}"
PREFIX="${PREFIX:-}"   # optional folder inside the bucket for scenario S4

TS=$(date -u +%Y%m%dT%H%M%SZ)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ARCHIVE="$WORK/backup-$TS.tar"
ENC="$ARCHIVE.age"

echo "exporting at $TS"
argocd admin export > "$ARCHIVE" 2>"$WORK/export.err" || {
  echo "backup_failed export"; cat "$WORK/export.err"; exit 1; }
test -s "$ARCHIVE" || { echo "backup_failed empty export"; exit 1; }

# FIX: -i is the IDENTITY (private) flag; the public key is a RECIPIENT (-r)
age --encrypt -r "$AGE_PUBLIC_KEY" -o "$ENC" "$ARCHIVE"

mc alias set s3backup "$S3_ENDPOINT" "$S3_ACCESS_KEY" "$S3_SECRET_KEY" >/dev/null
TARGET="s3backup/$S3_BUCKET${PREFIX:+/$PREFIX}"
mc cp "$ENC" "$TARGET/backup-$TS.tar.age" >/dev/null

# prune: keep the newest $KEEP objects named backup-*.tar.age
COUNT=$(mc ls "$TARGET/" | grep -c 'backup-.*\.tar\.age' || true)
if [ "$COUNT" -gt "$KEEP" ]; then
  mc ls "$TARGET/" | grep 'backup-.*\.tar\.age' | awk '{print $NF}' \
    | sort | head -n $((COUNT - KEEP)) \
    | while read -r OLD; do
        echo "pruning $OLD"
        mc rm "$TARGET/$OLD" >/dev/null
      done
fi
echo "backup_ok $TS"
