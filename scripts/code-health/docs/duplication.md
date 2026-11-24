# Duplicate code check

`duplication` compares code blocks across the whole checked tree. Any hit is `introduced`, regardless of base. The default threshold is `min-lines = 6`; see [configuration.md](configuration.md) for the config.

## Normalization

Each line is trimmed, repeated whitespace is collapsed, and lines with no comparison value are removed:

- blank lines, line comments, and block comments;
- `import`/`from`/`export` declarations;
- declaration lines such as `def`/`class`/`fn`/`interface`/`type`;
- closing lines made only of brackets, semicolons, or commas.

Removed lines do not split a block: the lines before and after them are adjacent in the comparison sequence.

## Matching

For each file, a hash is computed for every `min-lines` window. Equal windows are grouped. Adjacent or overlapping windows in the same file are merged into intervals; at least two intervals are needed to report. In range mode only groups that touch a changed file are kept, so historical duplication does not make `--base` fail.

Each group produces one candidate: the first interval by path order is the primary location, `unit` is the source line range, and `detail` lists up to four other locations. `value` is the window line count and `limit` is `min-lines`.

## Range exemptions

Wrap code that should not be compared:

```python
# code-health-duplication-start: generated table
ROWS = [...]
# code-health-duplication-end
```

Lines inside the range are not compared. The markers may appear in any line comment; no reason or pairing check is required. An unclosed `start` exempts through the end of the file.

## Limits

The current implementation matches normalized line windows. It does not rename tokens, model scope boundaries, or expand across windows, so it pairs structurally similar but semantically different blocks more readily than the old TS implementation. Confirm hits manually before merging.
