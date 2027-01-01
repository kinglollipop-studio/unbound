#!/bin/sh
# Generate Unbound.xcodeproj from project.yml.
# Home Screen widgets and the Watch app are included by default. Leave them out
# with --without-companions or WITH_COMPANIONS=0, for example when signing with
# a free Apple account.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$here"
without=0
if [ "${WITH_COMPANIONS:-1}" = "0" ]; then without=1; fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --without-companions) without=1; shift ;;
    --with-companions) without=0; shift ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if [ "$without" -eq 0 ]; then
  exec xcodegen generate "$@"
fi
project=".unbound-without-companions.yml"
audience=".unbound-without-companions.json"
trap 'rm -f "$here/$project" "$here/$audience"' EXIT HUP INT TERM
grep -v '^  "include":' BuildAudience.json > "$audience"
sed "s|BuildAudience.json|$audience|" project.yml > "$project"
xcodegen generate --spec "$project" "$@"
