#!/bin/bash
# Feast e2e test runner.
#
#   -testTier=Smoke
#   -testTier=Tier1
#   -testTier=FeatureStore
#
# Those tiers follow the FeatureStore robot tags in ods-ci
# tests/Tests/0700__feature_store:
#   Smoke  TestFeastOperator, TesDefaultFeastCR
#   Tier1  TestRemoteRegistryFeastCR, TestApplyAndMaterializeFeastDefinitions,
#          TestFeastMilvusNotebook, FeastWorkbenchIntegrationWithoutAuth,
#          FeastWorkbenchIntegrationWithAuth, TestFeastRayOfflineStoreNotebook,
#          OIDC (only when CLUSTER_AUTH=oidc).
#          Workbench With/Without Auth run as separate ginkgo processes (same as
#          Robot) so Ordered BeforeAll/AfterAll recreates test-ns-feast and avoids
#          feast-test-apply job name clashes.
#   FeatureStore  every image-backed test tagged FeatureStore (Smoke then Tier1)
#
# Robot still selects one binary with FEAST_TEST and forwards the remaining args:
#   FEAST_TEST=operator-e2e -test.v -ginkgo.focus=TesDefaultFeastCR
#
# FEAST_TEST / -suite (one binary, remaining args forwarded):
#   module-operator | operator-e2e | operator-e2e-rhoai
#   module-upgrade-pre | module-upgrade-post
# Upgrade is FeatureStoreUpgrade, not part of Smoke, Tier1, or FeatureStore.
#
# Each suite writes JUnit under RESULTS_DIR (default /home/odh/opendatahub-tests/results,
# the directory Jenkins mounts). File names match *unit*.xml, for example
# feast-e2e_xunit.xml. Ginkgo binaries use -ginkgo.junit-report. The module
# binary's go test -v output is converted in this script. Suite names are
# "Feast Modular Operator E2E" and "Feast Operator E2E".
set -uo pipefail

# Jenkins does not set RESULTS_DIR; it mounts this path. Konflux sets RESULTS_DIR.
RESULTS_DIR="${RESULTS_DIR:-/home/odh/opendatahub-tests/results}"
failures=()

usage() {
  echo "Usage: run-test.sh [-testTier=Smoke|Tier1|FeatureStore] [-suite=module-operator|operator-e2e|operator-e2e-rhoai|module-upgrade-pre|module-upgrade-post] [go test args...]" >&2
  echo "FEAST_TEST selects one binary when -testTier/-suite is not set." >&2
}

xml_escape() {
  local s="$1"
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  s=${s//\"/&quot;}
  printf '%s' "$s"
}

trim_left() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  printf '%s' "$s"
}

suite_title() {
  case "$(basename "$1")" in
    feast-e2e) printf '%s' "Feast Modular Operator E2E" ;;
    feast-e2e-upgrade-pre) printf '%s' "Feast Modular Operator E2E Upgrade Pre" ;;
    feast-e2e-upgrade-post) printf '%s' "Feast Modular Operator E2E Upgrade Post" ;;
    feast-operator-e2e|feast-operator-e2e-rhoai) printf '%s' "Feast Operator E2E" ;;
    *) printf '%s' "$1" ;;
  esac
}

failure_summary() {
  local file="$1"
  local line trimmed timed=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    trimmed="$(trim_left "$line")"
    [[ -z "$trimmed" ]] && continue
    if [[ "$trimmed" == *"Timed out"* || "$trimmed" == *"to match expression"* ]]; then
      timed="$trimmed"
      break
    fi
    if [[ -z "$timed" ]]; then
      timed="$trimmed"
    fi
  done < "$file"
  printf '%s' "$timed"
}

# Go prints subtest results indented, and the parent result before its children.
# Keep each test's own log from its === RUN until the next === RUN, and publish
# only tests that have no children so the failing leaf carries the assertion.
go_test_log_to_junit() {
  local log="$1"
  local suite="$2"
  local out="$3"
  local rc="${4:-1}"
  local tmp n=0 current=0 tests=0 failures=0 skipped=0
  tmp="$(mktemp -d)"
  : > "${tmp}/cases.xml"
  while IFS= read -r line || [[ -n "$line" ]]; do
    local trimmed
    trimmed="$(trim_left "$line")"
    if [[ "$trimmed" =~ ^===\ RUN[[:space:]]+(.+)$ ]]; then
      local started="${BASH_REMATCH[1]}"
      if [[ "$current" -ge 1 ]]; then
        local parent
        parent="$(cat "${tmp}/name.${current}")"
        if [[ "$started" == "$parent/"* ]]; then
          echo 1 > "${tmp}/child.${current}"
        fi
      fi
      n=$((n + 1))
      current=$n
      printf '%s' "${BASH_REMATCH[1]}" > "${tmp}/name.${n}"
      : > "${tmp}/log.${n}"
      echo 0 > "${tmp}/child.${n}"
      continue
    fi
    if [[ "$trimmed" =~ ^---\ (PASS|FAIL|SKIP):\ ([^[:space:]]+)\ \(([0-9.]+)s\) ]]; then
      local status="${BASH_REMATCH[1]}"
      local name="${BASH_REMATCH[2]}"
      local dur="${BASH_REMATCH[3]}"
      local i matched=0
      for ((i = n; i >= 1; i--)); do
        if [[ "$(cat "${tmp}/name.${i}")" == "$name" ]]; then
          matched=1
          break
        fi
      done
      [[ "$matched" -eq 0 ]] && continue
      if [[ "$(cat "${tmp}/child.${i}")" == "1" ]]; then
        continue
      fi
      tests=$((tests + 1))
      local ename body summary
      ename="$(xml_escape "$name")"
      body="$(xml_escape "$(cat "${tmp}/log.${i}")")"
      if [[ "$status" == "FAIL" ]]; then
        failures=$((failures + 1))
        summary="$(xml_escape "$(failure_summary "${tmp}/log.${i}")")"
        [[ -z "$summary" ]] && summary="failed"
        printf '  <testcase classname="%s" name="%s" time="%s"><failure message="%s">%s</failure></testcase>\n' \
          "$suite" "$ename" "$dur" "$summary" "$body" >> "${tmp}/cases.xml"
      elif [[ "$status" == "SKIP" ]]; then
        skipped=$((skipped + 1))
        printf '  <testcase classname="%s" name="%s" time="%s"><skipped/></testcase>\n' \
          "$suite" "$ename" "$dur" >> "${tmp}/cases.xml"
      else
        printf '  <testcase classname="%s" name="%s" time="%s"/>\n' \
          "$suite" "$ename" "$dur" >> "${tmp}/cases.xml"
      fi
      continue
    fi
    if [[ "$current" -ge 1 ]]; then
      printf '%s\n' "$line" >> "${tmp}/log.${current}"
    fi
  done < "$log"
  if [[ "$tests" -eq 0 && "$rc" -ne 0 ]]; then
    failures=1
    tests=1
    printf '  <testcase classname="%s" name="execution_failure"><failure message="exit %s">%s</failure></testcase>\n' \
      "$suite" "$rc" "$(xml_escape "$(cat "$log")")" >> "${tmp}/cases.xml"
  fi
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<testsuite name="%s" tests="%s" failures="%s" errors="0" skipped="%s">\n' \
      "$(xml_escape "$suite")" "$tests" "$failures" "$skipped"
    cat "${tmp}/cases.xml"
    printf '</testsuite>\n'
  } > "$out"
  rm -rf "$tmp"
}

# Ginkgo names the suite "e2e suite". Jenkins shows that as "E2e Suite".
rename_junit_suite() {
  local file="$1"
  local title="$2"
  local tmp
  tmp="$(mktemp)"
  sed \
    -e "s/<testsuite name=\"[^\"]*\"/<testsuite name=\"${title}\"/" \
    -e "s/ classname=\"[^\"]*\"/ classname=\"${title}\"/g" \
    -e "s/ package=\"[^\"]*\"//g" \
    "$file" > "$tmp"
  mv "$tmp" "$file"
}

write_execution_failure_junit() {
  local out="$1"
  local suite="$2"
  local rc="$3"
  local detail="$4"
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<testsuite name="%s" tests="1" failures="1" errors="0" skipped="0">\n' "$(xml_escape "$suite")"
    printf '  <testcase classname="%s" name="execution_failure"><failure message="exit %s">%s</failure></testcase>\n' \
      "$(xml_escape "$suite")" "$rc" "$(xml_escape "$detail")"
    printf '</testsuite>\n'
  } > "$out"
}

next_junit_path() {
  local name="$1"
  local path="${RESULTS_DIR}/${name}_xunit.xml"
  if [[ ! -e "$path" ]]; then
    printf '%s' "$path"
    return
  fi
  local n=2
  while [[ -e "${RESULTS_DIR}/${name}_${n}_xunit.xml" ]]; do
    n=$((n + 1))
  done
  printf '%s/%s_%s_xunit.xml' "$RESULTS_DIR" "$name" "$n"
}

is_ginkgo_bin() {
  case "$(basename "$1")" in
    feast-operator-e2e|feast-operator-e2e-rhoai) return 0 ;;
    *) return 1 ;;
  esac
}

run_bin() {
  local bin="$1"
  local workdir="$2"
  shift 2
  local name title junit log rc=0
  name="$(basename "$bin")"
  title="$(suite_title "$name")"
  mkdir -p "$RESULTS_DIR"
  junit="$(next_junit_path "$name")"
  log="$(mktemp)"
  echo "=== ${name} (cwd=${workdir}) $* ==="
  echo "=== junit ${junit} (${title}) ==="
  if is_ginkgo_bin "$bin"; then
    (
      cd "$workdir"
      "$bin" "$@" -ginkgo.junit-report="$junit"
    ) 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    if [[ ! -s "$junit" ]]; then
      write_execution_failure_junit "$junit" "$title" "$rc" "$(cat "$log")"
    else
      rename_junit_suite "$junit" "$title"
    fi
  else
    (
      cd "$workdir"
      "$bin" "$@"
    ) 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    go_test_log_to_junit "$log" "$title" "$junit" "$rc" || \
      write_execution_failure_junit "$junit" "$title" "$rc" "$(cat "$log")"
  fi
  rm -f "$log"
  if [[ "$rc" -ne 0 ]]; then
    failures+=("${name} rc=${rc}: $*")
  fi
  return 0
}

run_module() {
  run_bin /usr/local/bin/feast-e2e /feast-module-operator "$@"
}

run_module_upgrade_pre() {
  run_bin /usr/local/bin/feast-e2e-upgrade-pre /feast-module-operator "$@"
}

run_module_upgrade_post() {
  run_bin /usr/local/bin/feast-e2e-upgrade-post /feast-module-operator "$@"
}

run_operator() {
  run_bin /usr/local/bin/feast-operator-e2e /feast-operator "$@"
}

run_rhoai() {
  run_bin /usr/local/bin/feast-operator-e2e-rhoai /feast-operator "$@"
}

run_smoke() {
  echo "=== tier Smoke (FeatureStore) ==="
  run_module -test.v -test.run TestFeastOperator
  run_operator -test.v -ginkgo.focus=TesDefaultFeastCR -ginkgo.v
}

run_tier1() {
  echo "=== tier Tier1 (FeatureStore) ==="
  run_operator -test.v \
    -ginkgo.focus='TestRemoteRegistryFeastCR|TestApplyAndMaterializeFeastDefinitions' \
    -ginkgo.v
  # One focus per process (Robot-equivalent). WithAuth + WithoutAuth share an
  # Ordered describe and fixed job name feast-test-apply; combining them in one
  # ginkgo run reuses test-ns-feast and fails with "job already exists".
  run_rhoai -test.v -ginkgo.focus=TestFeastMilvusNotebook -ginkgo.v
  run_rhoai -test.v -ginkgo.focus=FeastWorkbenchIntegrationWithoutAuth -ginkgo.v
  run_rhoai -test.v -ginkgo.focus=FeastWorkbenchIntegrationWithAuth -ginkgo.v
  # Ray notebook + Kueue path is slower; allow 15m for this process.
  run_rhoai -test.v -test.timeout=15m -ginkgo.focus=TestFeastRayOfflineStoreNotebook -ginkgo.v
  if [[ "${CLUSTER_AUTH:-}" == "oidc" ]]; then
    run_rhoai -test.v -ginkgo.focus=OIDC -ginkgo.v
  else
    echo "=== skip OIDC (CLUSTER_AUTH is not oidc) ==="
  fi
}

run_featurestore() {
  run_smoke
  run_tier1
}

finish() {
  if [[ ${#failures[@]} -gt 0 ]]; then
    echo "=== FAILED ${#failures[@]} suite(s) ===" >&2
    printf '  %s\n' "${failures[@]}" >&2
    exit 1
  fi
  echo "=== feast tests passed ==="
  exit 0
}

tier=""
suite=""
passthrough=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -testTier=*|--testTier=*)
      tier="${1#*=}"
      shift
      ;;
    -testTier|--testTier)
      tier="${2:-}"
      shift 2
      ;;
    -suite=*|--suite=*)
      suite="${1#*=}"
      shift
      ;;
    -suite|--suite)
      suite="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      passthrough+=("$1")
      shift
      ;;
  esac
done

# Tier runs target an already-installed RHOAI operator. Robot sets this itself
# on the single-binary path, so leave FEAST_TEST passthrough unchanged.
if [[ -n "$tier" || -n "$suite" ]]; then
  export RUN_ON_OPENSHIFT_CI="${RUN_ON_OPENSHIFT_CI:-true}"
fi

normalize() {
  echo "$1" | tr '[:upper:]' '[:lower:]'
}

if [[ -n "$tier" ]]; then
  case "$(normalize "$tier")" in
    smoke) run_smoke ;;
    tier1) run_tier1 ;;
    featurestore) run_featurestore ;;
    *)
      echo "Unknown -testTier='${tier}'" >&2
      usage
      exit 1
      ;;
  esac
  finish
fi

if [[ -n "$suite" ]]; then
  case "$(normalize "$suite")" in
    smoke) run_smoke ;;
    tier1) run_tier1 ;;
    featurestore) run_featurestore ;;
    module-operator|module) run_module ${passthrough[@]+"${passthrough[@]}"} ;;
    operator-e2e|e2e) run_operator ${passthrough[@]+"${passthrough[@]}"} ;;
    operator-e2e-rhoai|e2e_rhoai) run_rhoai ${passthrough[@]+"${passthrough[@]}"} ;;
    module-upgrade-pre) run_module_upgrade_pre ${passthrough[@]+"${passthrough[@]}"} ;;
    module-upgrade-post) run_module_upgrade_post ${passthrough[@]+"${passthrough[@]}"} ;;
    *)
      echo "Unknown -suite='${suite}'" >&2
      usage
      exit 1
      ;;
  esac
  finish
fi

test="$(normalize "${FEAST_TEST:-module-operator}")"
case "$test" in
  module-operator|module)
    run_module ${passthrough[@]+"${passthrough[@]}"}
    finish
    ;;
  operator-e2e|e2e)
    run_operator ${passthrough[@]+"${passthrough[@]}"}
    finish
    ;;
  operator-e2e-rhoai|e2e_rhoai)
    run_rhoai ${passthrough[@]+"${passthrough[@]}"}
    finish
    ;;
  module-upgrade-pre)
    run_module_upgrade_pre ${passthrough[@]+"${passthrough[@]}"}
    finish
    ;;
  module-upgrade-post)
    run_module_upgrade_post ${passthrough[@]+"${passthrough[@]}"}
    finish
    ;;
  smoke)
    run_smoke
    finish
    ;;
  tier1)
    run_tier1
    finish
    ;;
  featurestore)
    run_featurestore
    finish
    ;;
  *)
    echo "Unknown FEAST_TEST='${FEAST_TEST:-}'" >&2
    usage
    exit 1
    ;;
esac
