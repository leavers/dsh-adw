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

# Print PO entries from stdin without the header entry or comment-only blocks.
# The header is the only empty msgid followed directly by msgstr; a multiline
# msgid that starts with msgid "" continues with a quoted line instead.
strip_header() {
  awk '
    BEGIN { RS = ""; ORS = "\n\n" }
    {
      n = split($0, lines, "\n")
      context = 0
      header = 0
      message = 0
      for (i = 1; i <= n; i++) {
        if (lines[i] ~ /^msgctxt /) context = 1
        if (lines[i] ~ /^msgid /) message = 1
      }
      for (i = 1; i < n; i++) {
        if (!context && lines[i] == "msgid \"\"" && lines[i + 1] ~ /^msgstr /) header = 1
      }
      if (message && !header) print $0
    }
  '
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
    status=0
    for catalog in "$catalog_dir"/*.po; do
      [ -e "$catalog" ] || continue
      name=$(basename "$catalog" .po)
      msgattrib --untranslated --no-obsolete "$catalog" >"$tmp/$name.untranslated.po"
      strip_header <"$tmp/$name.untranslated.po" >"$tmp/$name.untranslated.entries"
      if [ -s "$tmp/$name.untranslated.entries" ]; then
        {
          echo "$catalog: untranslated/empty msgstr entries:"
          cat "$tmp/$name.untranslated.entries"
        } >&2
        status=1
      fi
      msgattrib --only-fuzzy --no-obsolete "$catalog" >"$tmp/$name.fuzzy.po"
      strip_header <"$tmp/$name.fuzzy.po" >"$tmp/$name.fuzzy.entries"
      if [ -s "$tmp/$name.fuzzy.entries" ]; then
        {
          echo "$catalog: fuzzy entries:"
          cat "$tmp/$name.fuzzy.entries"
        } >&2
        status=1
      fi
    done
    if [ "$status" -ne 0 ]; then
      exit 1
    fi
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
