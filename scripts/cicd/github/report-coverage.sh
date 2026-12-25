#!/usr/bin/env bash
#
# Coverage report stage for GitHub Actions: turn the coverage data from build.sh into reports a
# person can read, and show the summary on the workflow run page.
#
# This lives under scripts/cicd/github/ because it is built around what GitHub can show: GitHub
# has no coverage view of its own, so the job summary and the HTML artifact are the only places
# coverage appears. Other hosts get the formats they read from build.sh -c and -t, and any
# scripts of their own go beside this one (for example scripts/cicd/gitlab/).
#
# This script lives three levels below the repository root (scripts/cicd/github/).
#
# Run after build.sh. Reads artifacts/ci/coverage.xml (dotnet-coverage XML format) and writes
# artifacts/ci/coverage-report/. On GitHub Actions (GITHUB_STEP_SUMMARY set), it also appends a
# Markdown summary to the job summary, so coverage shows on the workflow run page.
#
# The report applies no filters of its own. build.sh already limits the coverage data, through
# scripts/cicd/dotnet-coverage.settings.xml, to the repository's own assemblies, without test
# assemblies, third-party packages, or source-generated files (*.g.cs).
#
# Tools:
#   * ReportGenerator, as "reportgenerator" on PATH, or in ~/.dotnet/tools.
#     To install: dotnet tool install --global dotnet-reportgenerator-globaltool
#
# Output (artifacts/ci/coverage-report/):
#   * index.html: browsable HTML report, with per-class pages showing covered source lines.
#   * Cobertura.xml: the same data in Cobertura format, for other coverage tools.
#   * SummaryGithub.md: Markdown summary, the one appended to the GitHub job summary.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$repo_root"

coverage_file="artifacts/ci/coverage.xml"
report_dir="artifacts/ci/coverage-report"

if [[ ! -s "$coverage_file" ]]; then
  echo "ERROR: $coverage_file is missing or empty. Run build.sh first." >&2
  exit 1
fi

if command -v reportgenerator >/dev/null 2>&1; then
  reportgenerator_cmd="reportgenerator"
elif [[ -x "${HOME}/.dotnet/tools/reportgenerator" ]]; then
  reportgenerator_cmd="${HOME}/.dotnet/tools/reportgenerator"
else
  echo "ERROR: reportgenerator is not installed." >&2
  exit 1
fi

# Start clean, so that pages for classes that no longer exist do not linger in the report.
rm -rf "$report_dir"

echo "==> reportgenerator $coverage_file -> $report_dir"
"$reportgenerator_cmd" \
  "-reports:$coverage_file" \
  "-targetdir:$report_dir" \
  "-reporttypes:Html;Cobertura;MarkdownSummaryGithub" \
  "-verbosity:Warning"

# The free ReportGenerator fills sponsor-only rows, such as method coverage, with a link to
# https://reportgenerator.io/pro instead of a value. Remove those rows from the summary.
# grep exits 1 when it selects no lines, so only exit codes above 1 are errors.
summary_file="$report_dir/SummaryGithub.md"
grep -v -F "reportgenerator.io/pro" "$summary_file" > "$summary_file.tmp" || [[ $? -eq 1 ]]
mv "$summary_file.tmp" "$summary_file"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  echo "==> appending coverage summary to the GitHub job summary"
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

echo "==> coverage report clean"
