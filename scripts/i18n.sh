#!/bin/sh
set -eu

root=$(dirname -- "$0")/..
cd -- "$root"

domain=dsh-adw
catalog_dir=po/native
template=$catalog_dir/$domain.pot
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

extract() {
  find src -type f \( -name '*.zig' -o -name '*.blp' \) -print0 |
    LC_ALL=C sort -z |
    xargs -0 -r xgettext --language=C --from-code=UTF-8 \
      --keyword=_ --keyword=N_ --keyword=C_:1c,2 \
      --add-comments=Translators --sort-by-file \
      --package-name=dsh-adw \
      -o "$tmp/$domain.pot"
  # Keep the template byte-stable when only the extraction time changed.
  sed -e '/^"POT-Creation-Date:/d' -e 's/charset=CHARSET/charset=UTF-8/' "$tmp/$domain.pot" >"$1"
}

case "${1:-}" in
  update)
    mkdir -p "$catalog_dir"
    extract "$template"
    for catalog in "$catalog_dir"/*.po; do
      [ -e "$catalog" ] || continue
      msgmerge --update --backup=none --quiet --no-fuzzy-matching "$catalog" "$template"
    done
    ;;
  check)
    extract "$tmp/expected.pot"
    diff -u "$template" "$tmp/expected.pot"
    for catalog in "$catalog_dir"/*.po; do
      msgfmt --check -o "$tmp/$(basename "$catalog" .po).mo" "$catalog"
      msgcmp --no-fuzzy-matching "$catalog" "$tmp/expected.pot"
    done
    ;;
  *)
    echo "usage: $0 update|check" >&2
    exit 2
    ;;
esac
