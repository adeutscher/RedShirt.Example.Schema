#!/usr/bin/env bash
#
# Build stage: restore, build, and test the solution, with code coverage.
#
# Nothing in this script names a specific schema, but it assumes the repository follows
# the same layout and tooling as the other schema repos:
#
# Repository layout:
#   * This script lives two levels below the repository root (scripts/cicd/build.sh).
#   * Exactly one .sln or .slnx in the repository root, unless SLN_FILE is set.
#   * A dotnet-coverage settings file at scripts/cicd/dotnet-coverage.settings.xml, unless
#     COVERAGE_SETTINGS is set. It decides which assemblies and source files the coverage data covers.
#
# .NET and test projects:
#   * .NET 11 SDK or later, with global.json setting
#     "test": { "runner": "Microsoft.Testing.Platform" }. Older SDKs or the VSTest
#     runner reject the "dotnet test" options used here.
#   * Every test project in the solution uses xunit.v3 4.x or later. Earlier versions
#     do not have --report-xunit-xml, and any test app that rejects an option exits
#     with code 5 and runs zero tests.
#
# Tools:
#   * dotnet-coverage, as "dotnet coverage", on PATH, or in ~/.dotnet/tools.
#     To install: dotnet tool install --global dotnet-coverage
#   * bash and find.
#   * /proc/sys/kernel/random/uuid or uuidgen, for the coverage session ID.
#   * TMPDIR left unset. dotnet-coverage writes its data files to /tmp regardless, and
#     with TMPDIR pointing elsewhere the coverage report comes out empty.
#
# Settings (environment variables):
#   * SLN_FILE: solution to build. Default: the single .sln or .slnx in the root.
#   * BUILD_CONFIGURATION: build configuration. Default: Release.
#   * COVERAGE_SETTINGS: dotnet-coverage settings file. Default: scripts/cicd/dotnet-coverage.settings.xml.
#
# Options:
#   * -p: run test apps in parallel. See the note above test_inner below.
#   * -c FORMAT: coverage format to write. Repeat for more than one. Default: xml.
#   * -t FORMAT: test report format to write. Repeat for more than one. Default: xml.
#   * -h: print usage and exit.
#
# Coverage formats (-c), each one file for the whole test run, limited to what the coverage
# settings file includes:
#   * xml: artifacts/ci/coverage.xml, the dotnet-coverage XML format.
#   * cobertura: artifacts/ci/coverage.cobertura.xml, Cobertura XML (GitLab, most coverage tools).
#   * coverage: artifacts/ci/coverage.coverage, the binary Visual Studio format (Azure DevOps
#     pull request coverage).
# The test run is collected once, in the binary format, and converted to each format asked for.
#
# Test report formats (-t), one file per test project in artifacts/ci/, written by xunit.v3
# (--report-xunit-FORMAT):
#   * xml: xUnit.net v2+ XML.
#   * junit: JUnit XML (GitLab).
#   * trx: Visual Studio TRX.
#   * nunit: NUnit v3 XML.
#   * ctrf: CTRF JSON.
#   * html: HTML.
#   * markdown: Markdown.
set -euo pipefail

usage() {
  cat <<EOF
Usage: $(basename "$0") [-p] [-c FORMAT]... [-t FORMAT]... [-h]

Restore, build, and test the solution.

Options:
  -p         Run test apps in parallel. Use only where the coverage profiler crash
             (https://github.com/microsoft/codecoverage/issues/253) has not been
             observed.
  -c FORMAT  Coverage format: xml, cobertura, or coverage. Repeat for more than
             one. Default: xml.
  -t FORMAT  Test report format: xml, junit, trx, nunit, ctrf, html, or markdown.
             Repeat for more than one. Default: xml.
  -h         Show this help and exit.

Environment:
  SLN_FILE             Solution to build. Default: the single .sln or .slnx in the root.
  BUILD_CONFIGURATION  Build configuration. Default: Release.
  COVERAGE_SETTINGS    dotnet-coverage settings file.
                       Default: scripts/cicd/dotnet-coverage.settings.xml.
EOF
}

# Supported values for -c and -t.
coverage_format_choices=( xml cobertura coverage )
test_format_choices=( xml junit trx nunit ctrf html markdown )

# Succeed when the first argument equals any of the others.
contains() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

parallel_tests=false
coverage_formats=()
test_formats=()
while getopts ":pc:t:h" opt; do
  case "$opt" in
    p) parallel_tests=true ;;
    c)
      if ! contains "$OPTARG" "${coverage_format_choices[@]}"; then
        echo "ERROR: unknown coverage format: $OPTARG (expected one of: ${coverage_format_choices[*]})" >&2
        exit 2
      fi
      if [[ ${#coverage_formats[@]} -eq 0 ]] || ! contains "$OPTARG" "${coverage_formats[@]}"; then
        coverage_formats+=( "$OPTARG" )
      fi
      ;;
    t)
      if ! contains "$OPTARG" "${test_format_choices[@]}"; then
        echo "ERROR: unknown test report format: $OPTARG (expected one of: ${test_format_choices[*]})" >&2
        exit 2
      fi
      if [[ ${#test_formats[@]} -eq 0 ]] || ! contains "$OPTARG" "${test_formats[@]}"; then
        test_formats+=( "$OPTARG" )
      fi
      ;;
    h) usage; exit 0 ;;
    :) echo "ERROR: option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
    \?) echo "ERROR: unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
if [[ ${#coverage_formats[@]} -eq 0 ]]; then
  coverage_formats=( xml )
fi
if [[ ${#test_formats[@]} -eq 0 ]]; then
  test_formats=( xml )
fi
shift $((OPTIND - 1))
if [[ $# -gt 0 ]]; then
  echo "ERROR: unexpected argument: $1" >&2
  usage >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

# Use SLN_FILE when set. Otherwise require exactly one root .sln or .slnx.
resolve_sln_file() {
  if [[ -n "${SLN_FILE:-}" ]]; then
    printf '%s\n' "$SLN_FILE"
    return
  fi

  local matches=()
  shopt -s nullglob
  matches=( *.sln *.slnx )
  shopt -u nullglob

  if [[ ${#matches[@]} -eq 0 ]]; then
    echo "ERROR: no .sln or .slnx file in the repository root. Set SLN_FILE." >&2
    exit 1
  fi
  if [[ ${#matches[@]} -gt 1 ]]; then
    echo "ERROR: multiple solution files in the repository root. Set SLN_FILE." >&2
    printf '  %s\n' "${matches[@]}" >&2
    exit 1
  fi
  printf '%s\n' "${matches[0]}"
}

sln="$(resolve_sln_file)" || exit 1
configuration="${BUILD_CONFIGURATION:-Release}"
coverage_settings="${COVERAGE_SETTINGS:-scripts/cicd/dotnet-coverage.settings.xml}"

# Check before the build, so a missing file fails fast. Without it, coverage would quietly include test
# assemblies and third-party packages.
if [[ ! -f "$coverage_settings" ]]; then
  echo "ERROR: coverage settings file not found: $coverage_settings" >&2
  exit 1
fi

echo "==> dotnet restore $sln"
dotnet restore "$sln"

echo "==> dotnet build $sln (--no-restore, -c $configuration)"
dotnet build "$sln" --no-restore --configuration "$configuration"

mkdir -p artifacts/ci
# By default, run test apps one at a time. Test apps starting in parallel under one dotnet-coverage
# session race in the coverage profiler and crash with SIGBUS (exit 135), usually hidden by a restart.
# Workaround for https://github.com/microsoft/codecoverage/issues/253. Remove once that is fixed.
# -p skips the workaround, for environments where that issue does not seem to have been observed.
test_parallel_args=" --max-parallel-test-modules 1"
if [[ "$parallel_tests" == true ]]; then
  test_parallel_args=""
fi
test_report_args=""
for format in "${test_formats[@]}"; do
  test_report_args+=" --report-xunit-$format"
done
test_inner="dotnet test $sln --no-build --configuration $configuration${test_parallel_args}${test_report_args} --results-directory artifacts/ci"

echo "==> $test_inner"
coverage_cmd=""
if dotnet coverage --help >/dev/null 2>&1; then
  coverage_cmd="dotnet coverage"
elif command -v dotnet-coverage >/dev/null 2>&1; then
  coverage_cmd="dotnet-coverage"
elif [[ -x "${HOME}/.dotnet/tools/dotnet-coverage" ]]; then
  coverage_cmd="${HOME}/.dotnet/tools/dotnet-coverage"
else
  echo "ERROR: dotnet coverage is not installed." >&2
  exit 1
fi

# dotnet-coverage leaves CodeCoverage.<session-id>.* files in /tmp. Use a known session ID so
# this run's files can be removed. Clean up on any exit, including test failures and crashes.
if [[ -r /proc/sys/kernel/random/uuid ]]; then
  coverage_session="$(cat /proc/sys/kernel/random/uuid)"
else
  coverage_session="$(uuidgen | tr '[:upper:]' '[:lower:]')"
fi

cleanup_coverage_tmp() {
  find /tmp -maxdepth 1 -name "CodeCoverage.${coverage_session}.*" -delete 2>/dev/null || true
}
trap cleanup_coverage_tmp EXIT

# Output file for each coverage format.
coverage_output() {
  case "$1" in
    xml) printf '%s\n' artifacts/ci/coverage.xml ;;
    cobertura) printf '%s\n' artifacts/ci/coverage.cobertura.xml ;;
    coverage) printf '%s\n' artifacts/ci/coverage.coverage ;;
  esac
}

# Remove coverage files from earlier runs, so a format not asked for this time is not left looking current.
for format in "${coverage_format_choices[@]}"; do
  rm -f "$(coverage_output "$format")"
done

# Collect once in the binary format, which holds the most detail, then convert it to each format asked for.
coverage_binary="$(coverage_output coverage)"
$coverage_cmd collect --session-id "$coverage_session" --settings "$coverage_settings" "$test_inner" -f coverage -o "$coverage_binary"

for format in "${coverage_formats[@]}"; do
  [[ "$format" == coverage ]] && continue
  output="$(coverage_output "$format")"
  echo "==> coverage: $coverage_binary -> $output ($format)"
  $coverage_cmd merge --nologo "$coverage_binary" -f "$format" -o "$output"
done
if ! contains coverage "${coverage_formats[@]}"; then
  rm -f "$coverage_binary"
fi

echo "==> build clean"
