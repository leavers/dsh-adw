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
    # The English catalog exists only to satisfy gettext's LANGUAGE lookup, so
    # every entry must be an identity translation; a written one silently
    # replaces the source text at runtime.
    msgen --no-location --no-wrap --sort-output -o "$tmp/source.po" "$tmp/expected.pot"
    msgattrib --no-obsolete --no-location --no-wrap --sort-output -o "$tmp/english.po" "$catalog_dir/en.po"
    # Compare the entries only: the two headers carry different metadata.
    sed -e '1,/^$/d' "$tmp/source.po" >"$tmp/source.entries"
    sed -e '1,/^$/d' "$tmp/english.po" >"$tmp/english.entries"
    if ! cmp -s "$tmp/source.entries" "$tmp/english.entries"; then
      diff -u "$tmp/source.entries" "$tmp/english.entries" >&2
      echo "en.po must repeat every msgid as its msgstr" >&2
      exit 1
    fi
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
