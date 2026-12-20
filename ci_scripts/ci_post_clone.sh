#!/bin/zsh
set -eu
# Xcode Cloud shows only the exit code: say where it stopped.
TRAPZERR() { echo "ci_post_clone.sh: command failed near line ${funcfiletrace[1]##*:}" >&2 }
cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing checkout path}"
# Each command in the build log, so a failure shows where it was.
set -x
echo "ci_post_clone.sh: in $PWD, zsh $ZSH_VERSION, $(sw_vers -productVersion 2>/dev/null || echo 'macOS ?')"
: "${CI_TEAM_ID:?Missing Xcode Cloud team}"
[[ "$CI_TEAM_ID" =~ ^[A-Za-z0-9]+$ ]] || {
  echo 'CI_TEAM_ID is not a team identifier' >&2
  exit 1
}
if [[ -e Secrets.xcconfig ]]; then
  echo 'Keeping existing Secrets.xcconfig'
else
  sed "s/your_team_id_here/$CI_TEAM_ID/" Secrets.xcconfig.example > Secrets.xcconfig
fi

# The local release script passes these values to xcodebuild. Cloud invokes
# xcodebuild itself, so mirror them in the disposable checkout for all targets.
[[ "${CI_XCODE_CLOUD:-}" == TRUE ]] || exit 0
echo 'ci_post_clone.sh: setting the version for Xcode Cloud'
version="$(cat VERSION)"
number="${CI_BUILD_NUMBER:?Missing Cloud build number}"
[[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ && "$number" =~ ^[1-9][0-9]*$ ]] || {
  echo 'Invalid VERSION or CI_BUILD_NUMBER' >&2
  exit 1
}
project=Metrix.xcodeproj/project.pbxproj
# Beside the project, not in TMPDIR, which the build machine may not have.
output="$project.cloud"
trap 'rm -f "$output"' EXIT
sed -E \
  -e "s/^([[:space:]]*)MARKETING_VERSION = [0-9.]+;/\\1MARKETING_VERSION = $version;/" \
  -e "s/^([[:space:]]*)CURRENT_PROJECT_VERSION = [0-9.]+;/\\1CURRENT_PROJECT_VERSION = $number;/" \
  "$project" > "$output"
[[ "$(grep -Fc "MARKETING_VERSION = $version;" "$output" || true)" -eq 2 &&
   "$(grep -Fc "CURRENT_PROJECT_VERSION = $number;" "$output" || true)" -eq 2 ]] || {
  echo 'Check Debug and Release version settings in the project' >&2
  exit 1
}
# Only the two version lines changed, as counted above: no plist check,
# which older plutil fails on the project's "//" header line.
cat "$output" > "$project"
echo "Metrix Cloud $version ($number)"
