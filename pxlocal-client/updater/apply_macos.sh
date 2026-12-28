#!/bin/sh
# The application has already copied and validated the new bundle on the target volume.
set -eu
old_pid="$1"
work="$2"
target="$3"
stage="$4"
case "$work" in
  "$(dirname "$target")"/.flyx-install-*) ;;
  *) exit 1 ;;
esac
[ -d "$work/next.app" ] && [ -d "$target" ] && [ ! -e "$work/previous.app" ] || exit 1
[ "$stage/apply-update.sh" = "$0" ] || exit 1
case "$(basename "$stage")" in
  flyxmesh-update-*) ;;
  *) exit 1 ;;
esac

cleanup() {
  # Never delete a previous installation that could not be restored.
  if [ ! -e "$work/previous.app" ]; then
    rm -rf "$work"
  fi
  rm -rf "$stage"
}
trap cleanup EXIT

i=0
while kill -0 "$old_pid" 2>/dev/null; do
  [ "$i" -lt 120 ] || exit 1
  sleep 0.25
  i=$((i + 1))
done

if ! mv "$target" "$work/previous.app"; then
  /usr/bin/open -n "$target" || true
  exit 1
fi
if mv "$work/next.app" "$target"; then
  if /usr/bin/open -n "$target"; then
    rm -rf "$work/previous.app"
    exit 0
  fi
  mv "$target" "$work/next.app"
fi
mv "$work/previous.app" "$target"
/usr/bin/open -n "$target" || true
exit 1
