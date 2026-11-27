#!/usr/bin/env bash
# scripts/fetch-medium-dwca.sh: the cached archive belongs to one URL.
#
# The cache used to be a single medium-dwca.zip, reused whenever it still validated. Changing
# the dataset (TASK-122: a bird-only collection made the dashboard 500) would then keep
# ingesting the old archive on any host that had it cached, and every check would pass. So:
#   - a second URL downloads its own archive instead of reusing the first one;
#   - the same URL is reused without downloading again;
#   - something that is not a DwCA is refused and nothing is left in the cache.
# Offline (file:// URLs), ~1s. ONLINE=1 also checks that the default dataset still spans at
# least 7 classes, a proxy for the 7 species groups the dashboard's life-form panel reads.
set -u
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/fetch-medium-dwca.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fail=0
pass_() { echo "[PASS] $*"; }
bad() { echo "[FAIL] $*" >&2; fail=1; }

python3 -I - "$work" <<'PY'
import sys, zipfile, os
d = sys.argv[1]
meta = '<archive xmlns="http://rs.tdwg.org/dwc/text/"><core rowType="http://rs.tdwg.org/dwc/terms/Occurrence"><files><location>occurrence.txt</location></files></core></archive>'
for name, cls in (("a", "Aves"), ("b", "Insecta")):
    with zipfile.ZipFile(os.path.join(d, f"{name}.zip"), "w") as z:
        z.writestr("meta.xml", meta)
        z.writestr("occurrence.txt", "occurrenceID\tclass\n" + "".join(f"{name}{i}\t{cls}\n" for i in range(5)))
open(os.path.join(d, "not-a-zip.zip"), "w").write("<html>login</html>")
PY

fetch() { MEDIUM_DWCA_URL="file://$work/$1" MEDIUM_DWCA_CACHE="$work/cache" MEDIUM_DWCA_MIN_RECORDS=2 \
  bash "$SCRIPT" 2>"$work/err"; }
has() { python3 -I -c 'import sys, zipfile; sys.exit(sys.argv[2] not in zipfile.ZipFile(sys.argv[1]).read("occurrence.txt").decode())' "$1" "$2" 2>/dev/null; }

pa="$(fetch a.zip)" || bad "first fetch failed: $(cat "$work/err")"
pb="$(fetch b.zip)" || bad "second fetch failed: $(cat "$work/err")"
if [[ -n "${pa:-}" && "$pa" == "${pb:-}" ]]; then
  bad "two URLs share one cache file ($pa): a changed dataset would reuse the old archive"
elif [[ -f "${pb:-}" ]] && has "$pb" Insecta; then
  pass_ "a second URL gets its own archive ($(basename "$pb"))"
else
  bad "the second URL did not yield its own archive"
fi

pa2="$(fetch a.zip)"
if [[ "$pa2" == "$pa" ]] && grep -q "reusing cached" "$work/err" && has "$pa2" Aves; then
  pass_ "the same URL reuses its cached archive"
else
  bad "the same URL was not served from its cache: $(cat "$work/err")"
fi

before="$(ls "$work/cache" | wc -l)"
if fetch not-a-zip.zip >/dev/null; then
  bad "a non-DwCA body was accepted"
elif [[ "$(ls "$work/cache" | wc -l)" != "$before" ]]; then
  bad "a refused download left a file in the cache: $(ls "$work/cache")"
else
  pass_ "a non-DwCA body is refused and leaves the cache as it was"
fi

if [[ "${ONLINE:-0}" == 1 ]]; then
  if p="$(MEDIUM_DWCA_CACHE="$work/online" bash "$SCRIPT" 2>"$work/err")"; then
    n="$(python3 -I - "$p" <<'PY'
import sys, zipfile, csv, io, re
z = zipfile.ZipFile(sys.argv[1])
loc = re.search(r"<core.*?<location>([^<]+)</location>", z.read("meta.xml").decode(), re.S).group(1)
rows = csv.reader(io.TextIOWrapper(z.open(loc), encoding="utf-8"), delimiter="\t")
h = next(rows); i = h.index("class")
print(len({r[i] for r in rows if len(r) > i and r[i]}))
PY
)"
    if (( n >= 7 )); then pass_ "the default dataset spans $n classes"
    else bad "the default dataset spans only $n classes: the dashboard's life-form panel needs 7 species groups"; fi
  else
    bad "the default dataset did not download: $(cat "$work/err")"
  fi
fi

exit $fail
