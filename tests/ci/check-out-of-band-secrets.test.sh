#!/usr/bin/env bash
# Tests for scripts/ci/check-out-of-band-secrets.sh, Secrets Manager mode (#213).
# A stub `aws` on PATH stands in for the CLI. Run: tests/ci/check-out-of-band-secrets.test.sh
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
script=$root/scripts/ci/check-out-of-band-secrets.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

cat > "$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
# STUB_VALUE: secret value to return; STUB_ERROR: stderr text, exit 254.
if [ -n "${STUB_ERROR:-}" ]; then echo "$STUB_ERROR" >&2; exit 254; fi
printf '%s\n' "$STUB_VALUE"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/aws" "$tmp/bin/sleep"

fail=0
check() {
  local name=$1 want_rc=$2 want_re=$3; shift 3
  local out rc
  out=$(env PATH="$tmp/bin:$PATH" OOB_SM_LIST=/nonexistent "$@" 2>&1); rc=$?
  if [ "$rc" -ne "$want_rc" ] || ! grep -Eq "$want_re" <<<"$out"; then
    echo "FAIL: $name (rc=$rc, want $want_rc)"; printf '%s\n' "$out" | cat -A | cut -c1-200; fail=1
  elif grep -q "s3cr3t-token" <<<"$out"; then
    echo "FAIL: $name leaked the value"; fail=1
  else
    echo "ok: $name"
  fi
}

check "placeholder fails" 1 "still holds its placeholder" \
  STUB_VALUE=PLACEHOLDER-set-out-of-band "$script" --secretsmanager s1
check "empty fails" 1 "still holds its placeholder" \
  STUB_VALUE= "$script" --secretsmanager s1
check "real value passes, not printed" 0 "ok: s1 is set" \
  STUB_VALUE=s3cr3t-token "$script" --secretsmanager s1
check "API error fails" 1 "could not read it" \
  STUB_ERROR="An error occurred (ThrottlingException) when calling GetSecretValue" \
  "$script" --secretsmanager s1
check "missing secret fails" 1 "does not exist" \
  STUB_ERROR="An error occurred (ResourceNotFoundException) when calling GetSecretValue" \
  "$script" --secretsmanager s1
check "no args is a usage error" 2 "usage:" "$script"

# List file: picked up with no args; env-gated entries are skipped when unset.
printf '# c\nfrom-list GATE_VAR\nalways-on\n' > "$tmp/list"
check "list entry checked without args" 1 "from-list still holds" \
  OOB_SM_LIST="$tmp/list" GATE_VAR=1 STUB_VALUE=PLACEHOLDER-x "$script"
check "gated list entry skipped when var unset" 1 "always-on still holds" \
  OOB_SM_LIST="$tmp/list" STUB_VALUE=PLACEHOLDER-x "$script"
if env PATH="$tmp/bin:$PATH" OOB_SM_LIST="$tmp/list" STUB_VALUE=PLACEHOLDER-x "$script" 2>&1 | grep -q "from-list"; then
  echo "FAIL: gated entry was checked"; fail=1
fi

exit "$fail"
