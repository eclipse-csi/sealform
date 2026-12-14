#!/usr/bin/env bash
# Refresh the vendored SignPath OpenAPI document and artifact-configuration XSD.
#
# Usage: scripts/update-spec.sh [--check] [--help]
#   (no option)  download both files and overwrite the vendored copies that differ
#   --check      only compare; exit 1 if upstream differs (used by the scheduled
#                spec-drift workflow, .github/workflows/spec-drift.yml)
#
# Exit status:
#   0  vendored copies match upstream (or were updated)
#   1  --check: at least one vendored copy differs from upstream
#   2  the script could not do its job (bad option, download failed, upstream
#      returned something that is not a valid JSON/XML document, ...)
#
# Environment:
#   SPEC_DIFF_LINES  lines of diff to print per changed file in --check mode
#                    (default 200, 0 disables the diff)
set -euo pipefail

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; }

check=false
case "${1:-}" in
  "") ;;
  --check) check=true ;;
  -h | --help) usage; exit 0 ;;
  *) echo "error: unknown option '$1'" >&2; echo >&2; usage >&2; exit 2 ;;
esac
if (($# > 1)); then
  echo "error: too many arguments" >&2; usage >&2; exit 2
fi

cd "$(dirname "$0")/.."
RES=src/sealform/resources
DIFF_LINES=${SPEC_DIFF_LINES:-200}

# name|url|kind|what sealform does with it
FILES=(
  "signpath-openapi.json|https://app.signpath.io/Api/swagger/v1/swagger.json|json|reference for the hand-written API models and client in src/sealform/api/ (ADR-0010)"
  "artifact-configuration-v1.xsd|https://app.signpath.io/Web/artifact-configuration/v1.xsd|xml|validates artifact configurations at runtime (src/sealform/config/xml.py)"
)

in_gha=false
[[ "${GITHUB_ACTIONS:-}" == "true" ]] && in_gha=true

# Log helpers: plain text locally, workflow annotations/groups on GitHub Actions.
err() {
  if $in_gha; then echo "::error title=update-spec::$*"; else echo "error: $*" >&2; fi
}
group() { if $in_gha; then echo "::group::$*"; else echo "=== $*"; fi; }
endgroup() { if $in_gha; then echo "::endgroup::"; fi; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Check that a downloaded file is what we expect, so that an HTML error page or
# a truncated response served with HTTP 200 is never vendored.
validate() {
  local file=$1 kind=$2
  if [[ ! -s "$file" ]]; then
    echo "the response body is empty"
    return 1
  fi
  if ! command -v python3 >/dev/null; then
    echo "warning: python3 not found, skipping the $kind well-formedness check" >&2
    return 0
  fi
  python3 -I - "$file" "$kind" <<'PY'
import json, sys, xml.etree.ElementTree as ET
path, kind = sys.argv[1], sys.argv[2]
try:
    if kind == "json":
        doc = json.load(open(path, encoding="utf-8-sig"))
        if not isinstance(doc, dict) or "openapi" not in doc or "paths" not in doc:
            sys.exit("the JSON document has no 'openapi'/'paths' keys: not an OpenAPI document")
    else:
        root = ET.parse(path).getroot()
        if root.tag != "{http://www.w3.org/2001/XMLSchema}schema":
            sys.exit(f"the root element is {root.tag}, not xs:schema: not an XSD")
except (ValueError, ET.ParseError) as e:
    sys.exit(f"not well-formed {kind.upper()}: {e}")
PY
}

download_errors=0
for entry in "${FILES[@]}"; do
  IFS='|' read -r name url kind _ <<<"$entry"
  echo "Downloading $name from $url"
  if ! curl_out=$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
    -o "$tmp/$name" "$url" 2>&1); then
    err "could not download $name from $url: ${curl_out:-curl failed}." \
      "Check the network connection, or whether SignPath moved or removed the file" \
      "(the URLs are set in scripts/update-spec.sh)."
    download_errors=$((download_errors + 1))
    continue
  fi
  if ! problem=$(validate "$tmp/$name" "$kind" 2>&1); then
    err "the file downloaded from $url is not usable: $problem." \
      "SignPath may be serving an error or maintenance page; try again later." \
      "Vendored copy left untouched."
    download_errors=$((download_errors + 1))
    rm -f "$tmp/$name"
  elif [[ -n "$problem" ]]; then
    echo "$problem" >&2
  fi
done

changed=()
for entry in "${FILES[@]}"; do
  IFS='|' read -r name url _ role <<<"$entry"
  [[ -f "$tmp/$name" ]] || continue
  local_file="$RES/$name"

  if [[ ! -f "$local_file" ]]; then
    echo "MISSING  $name: no vendored copy at $local_file"
    changed+=("$name")
  elif cmp -s "$tmp/$name" "$local_file"; then
    echo "OK       $name: up to date"
    continue
  else
    stat=$(diff -U0 "$local_file" "$tmp/$name" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' \
      | awk '/^\+/{a++} /^-/{d++} END{printf "+%d/-%d lines", a, d}' || true)
    echo "CHANGED  $name: upstream differs from the vendored copy ($stat)"
    echo "         used to: $role"
    changed+=("$name")
  fi

  if $check; then
    if [[ -f "$local_file" ]] && ((DIFF_LINES > 0)); then
      group "diff of $name (vendored -> upstream)"
      diff -u --label "vendored/$name" --label "upstream/$name" "$local_file" "$tmp/$name" \
        >"$tmp/$name.diff" || true
      head -n "$DIFF_LINES" "$tmp/$name.diff"
      total=$(wc -l <"$tmp/$name.diff" | tr -d ' ')
      if ((total > DIFF_LINES)); then
        echo "... diff truncated: $total lines, $DIFF_LINES shown (set SPEC_DIFF_LINES to see more)"
      fi
      endgroup
    fi
  else
    cp "$tmp/$name" "$local_file"
    echo "         updated $local_file"
  fi
done

echo
if ((download_errors > 0)); then
  err "$download_errors of ${#FILES[@]} file(s) could not be fetched or validated; see the messages above." \
    "This is a problem reaching SignPath, not a spec change."
  exit 2
fi

if ((${#changed[@]} == 0)); then
  echo "All vendored SignPath specs match upstream."
  exit 0
fi

if $check; then
  err "SignPath changed ${changed[*]} upstream. To fix: run scripts/update-spec.sh," \
    "review 'git diff $RES', adapt sealform where needed (new fields or elements" \
    "may need support in the API models, the config model or the importer), run" \
    "the tests, then commit the refreshed files."
  exit 1
fi

cat <<EOF
Updated: ${changed[*]}
Next steps:
  1. review the upstream changes:   git diff $RES
  2. adapt sealform where needed (new or newly required API fields, new XSD
     elements or attributes)
  3. run the tests:                 uv run pytest
  4. commit the refreshed files
EOF
