#!/usr/bin/env bash
# Builds Mailbell from a release tag of the upstream repository with this distribution's own
# OAuth client and bundle identifier, signs and notarizes it, and publishes the DMG as a release
# of the distribution repository. Nothing is ever written to the upstream repository.
#
#   ./release.sh v0.1.0               build, sign, notarize, upload and publish
#   ./release.sh v0.1.0 --keep-draft  the same, but leave the release as a draft
#   ./release.sh v0.1.0 --yes         do not ask before signing
#   ./release.sh v0.1.0 --from-main   build the head of upstream's main as 0.1.0, for a version
#                                     that upstream has not tagged; the version is this
#                                     distribution's own and is written into the app
#
# A DMG that an earlier run signed for the same tag, commit and bundle identifier is used again.
#
# Settings come from the environment, or else from ~/.config/mailbell-dist/config (KEY=value
# lines without quotes; MAILBELL_DIST_CONFIG names another file):
#
# MAILBELL_GOOGLE_CLIENT_ID      OAuth client of this distribution. Required.
# MAILBELL_GOOGLE_CLIENT_SECRET  Its secret, if the client has one.
# UPSTREAM_REPO          Source of the tags. Default: samzong/mailbell.
# DIST_REPO              Repository that gets the release. Default: workshop144/mailbell-dist.
# BUNDLE_ID              Bundle identifier of the build. Default: dev.workshop144.mailbell.
# RELEASE_SIGN_IDENTITY  Developer ID Application identity. Default: the only one in the keychain.
# NOTARY_PROFILE         Keychain profile from "xcrun notarytool store-credentials". Default: mailbell-notary.
# OUT_DIR                Folder that keeps the signed DMG and the cask. Default: .build/signed here.
#
# Needs Xcode, git, and a gh that is signed in with write access to DIST_REPO.
set -euo pipefail

fail() {
  echo "error: $1" >&2
  exit 1
}

here=$(cd "$(dirname "$0")" && pwd)
out_dir=${OUT_DIR:-$here/.build/signed}
[[ $out_dir == /* ]] || out_dir="$PWD/$out_dir"

usage="usage: $0 <tag> [--keep-draft] [--yes] [--from-main]"
[[ $# -ge 1 ]] || fail "$usage"
tag=$1
shift
publish=true
confirm=true
from_main=false
for option; do
  case $option in
    --keep-draft) publish=false ;;
    --yes) confirm=false ;;
    --from-main) from_main=true ;;
    *) fail "$usage" ;;
  esac
done

pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
[[ $tag =~ $pattern ]] || fail "Invalid release tag: $tag"
version=${tag#v}
dmg="Mailbell-$version-arm64.dmg"
prerelease=false
[[ $version != *-* ]] || prerelease=true

config=${MAILBELL_DIST_CONFIG:-$HOME/.config/mailbell-dist/config}
# Prints a setting: the environment wins, then the config file, then the default.
setting() {
  local value=${!1:-}
  if [[ -z $value && -f $config ]]; then
    value=$(sed -n "s/^$1=//p" "$config" | tail -n 1)
  fi
  echo "${value:-${2:-}}"
}

client_id=$(setting MAILBELL_GOOGLE_CLIENT_ID)
client_secret=$(setting MAILBELL_GOOGLE_CLIENT_SECRET)
upstream=$(setting UPSTREAM_REPO samzong/mailbell)
dist=$(setting DIST_REPO workshop144/mailbell-dist)
bundle_id=$(setting BUNDLE_ID dev.workshop144.mailbell)
identity=$(setting RELEASE_SIGN_IDENTITY)
notary_profile=$(setting NOTARY_PROFILE mailbell-notary)
upstream_bundle_id=com.samzong.mailbell
template="$here/cask/mailbell.rb.tmpl"

[[ -n $client_id ]] || fail "Set MAILBELL_GOOGLE_CLIENT_ID in the environment or in $config."
repo_name='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
[[ $upstream =~ $repo_name && $dist =~ $repo_name ]] || fail "UPSTREAM_REPO and DIST_REPO must look like owner/name."
[[ $dist != "$upstream" ]] || fail "DIST_REPO must not be the upstream repository."
[[ $bundle_id =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || fail "Invalid BUNDLE_ID: $bundle_id"
[[ $bundle_id != "$upstream_bundle_id" ]] || fail "BUNDLE_ID must differ from the upstream bundle identifier."
if [[ $prerelease == false ]]; then
  if ! grep -qF "github.com/$dist/releases/download/" "$template" || ! grep -qF "\"$bundle_id\"" "$template"; then
    fail "cask/mailbell.rb.tmpl does not name $dist and $bundle_id."
  fi
fi

GH=${GH:-gh}
GIT=${GIT:-git}
MAKE=${MAKE:-make}
CODESIGN=${CODESIGN:-codesign}
SPCTL=${SPCTL:-spctl}
SECURITY=${SECURITY:-security}
# Every gh command that takes its repository from the environment goes to DIST_REPO.
export GH_REPO="$dist"

notarytool() {
  if [[ -n ${NOTARYTOOL:-} ]]; then "$NOTARYTOOL" "$@"; else xcrun notarytool "$@"; fi
}

stapler() {
  if [[ -n ${STAPLER:-} ]]; then "$STAPLER" "$@"; else xcrun stapler "$@"; fi
}

read_plist() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1"
}

if [[ -z $identity ]]; then
  found=$("$SECURITY" find-identity -v -p codesigning |
    sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | sort -u)
  [[ -n $found ]] || fail "No Developer ID Application identity in the keychain. Set RELEASE_SIGN_IDENTITY."
  [[ $(wc -l <<< "$found") -eq 1 ]] || fail "More than one Developer ID Application identity. Set RELEASE_SIGN_IDENTITY."
  identity=$found
fi
[[ $identity == "Developer ID Application"* ]] ||
  fail "RELEASE_SIGN_IDENTITY must be a Developer ID Application identity."

tag_commit() {
  "$GH" api "repos/$upstream/commits/$tag" --jq .sha
}

# The state of this tag in DIST_REPO: "none", or the ID of its one draft and the digest of the
# DMG in it ("-" if the draft is empty). Fails for a published release, so a public download is
# never replaced, and for a draft that holds anything else.
dist_draft() {
  local found id state assets digest
  found=$("$GH" api "repos/$dist/releases?per_page=100" --jq '.[] | select(.tag_name == "'"$tag"'")
    | "\(.id) \(.draft) \([.assets[].name] | join(",") | if . == "" then "-" else . end) \([.assets[] | select(.name == "'"$dmg"'") | .digest] | first // "-")"')
  if [[ -z $found ]]; then
    echo none
    return
  fi
  [[ $(wc -l <<< "$found") -eq 1 ]] || fail "More than one release for $tag in $dist. Delete the extra drafts first."
  read -r id state assets digest <<< "$found"
  [[ $state == true ]] || fail "$dist has already published $tag."
  [[ $assets == "-" || $assets == "$dmg" ]] ||
    fail "The draft of $tag in $dist may hold $dmg and nothing else. It holds: $assets"
  echo "$id $digest"
}

# Succeeds if the upstream repository has the tag, released or not.
upstream_has_tag() {
  # For a missing tag gh prints GitHub's error text, so only a commit ID counts.
  [[ $("$GH" api "repos/$upstream/git/ref/tags/$tag" --jq .object.sha 2> /dev/null) =~ ^[0-9a-f]{40}$ ]]
}

signed="$out_dir/$dmg"
stamp="$signed.source"

# Everything that can be checked before the build.
if [[ $from_main == true ]]; then
  ! upstream_has_tag || fail "$upstream has the tag $tag. Release it without --from-main."
  # A DMG that was signed earlier for this version keeps its commit, wherever main is now.
  commit=""
  if [[ -f $stamp ]]; then
    read -r kept_tag kept_commit kept_bundle kept_mode < "$stamp" || true
    [[ "$kept_tag $kept_bundle ${kept_mode:-}" != "$tag $bundle_id main" ]] || commit=$kept_commit
  fi
  [[ -n $commit ]] || commit=$("$GH" api "repos/$upstream/commits/main" --jq .sha)
  source_name="$upstream main"
  source_line="$tag $commit $bundle_id main"
else
  [[ $("$GH" api "repos/$upstream/releases/tags/$tag" --jq .draft 2> /dev/null) == false ]] ||
    fail "$upstream has not published a release for $tag."
  commit=$(tag_commit)
  source_name="$upstream $tag"
  source_line="$tag $commit $bundle_id"
fi
[[ $commit =~ ^[0-9a-f]{40}$ ]] || fail "Could not read the commit of $source_name."
# "behind" or "identical" means that main contains the commit.
[[ $("$GH" api "repos/$upstream/compare/main...$commit" --jq .status) =~ ^(behind|identical)$ ]] ||
  fail "The commit of $source_name is not on main of $upstream."
[[ $("$GH" api "repos/$dist" --jq .full_name 2> /dev/null) == "$dist" ]] ||
  fail "Cannot read the repository $dist."
dist_draft > /dev/null
notarytool history --keychain-profile "$notary_profile" > /dev/null 2>&1 ||
  fail "The notarization profile \"$notary_profile\" does not work. Store it with: xcrun notarytool store-credentials $notary_profile"

work=$(mktemp -d "${TMPDIR:-/tmp}/mailbell-dist.XXXXXX")
mount="$work/mount"
cleanup() {
  [[ ! -d $mount ]] || hdiutil detach "$mount" -quiet -force 2> /dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'echo "Interrupted. Nothing was published." >&2; exit 1' HUP INT TERM

if [[ -f $signed && -f $stamp && $(cat "$stamp") == "$source_line" ]] && stapler validate "$signed" > /dev/null 2>&1; then
  echo "Using the DMG that was signed on this Mac earlier: $signed"
else
  rm -f "$signed" "$stamp"
  src="$work/src"
  ref=$tag
  [[ $from_main == false ]] || ref=main
  echo "Cloning $source_name..."
  "$GIT" -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ref" "https://github.com/$upstream.git" "$src"
  [[ $("$GIT" -C "$src" rev-parse HEAD) == "$commit" ]] ||
    fail "The clone is not at the commit that GitHub lists for $source_name. If main moved, run this again."
  [[ ! -e "$src/.env" ]] || fail "The source contains a .env file, which would change the build."
  # A tag must carry its own version. A build of main gets the version further down.
  [[ $from_main == true || $(read_plist "$src/Resources/Info.plist" CFBundleShortVersionString) == "${version%%-*}" ]] ||
    fail "The app version in the source does not match $tag."

  # The build sees the OAuth client and nothing else from this shell.
  echo "Building (this takes a few minutes)..."
  build_env=(HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" LANG=en_US.UTF-8 CODE_SIGN_IDENTITY=-
    MAILBELL_GOOGLE_CLIENT_ID="$client_id")
  [[ -z $client_secret ]] || build_env+=(MAILBELL_GOOGLE_CLIENT_SECRET="$client_secret")
  [[ -z ${DEVELOPER_DIR:-} ]] || build_env+=(DEVELOPER_DIR="$DEVELOPER_DIR")
  env -i "${build_env[@]}" "$MAKE" -C "$src" dmg ARCH=arm64 > "$work/build.log" 2>&1 || {
    tail -n 40 "$work/build.log" >&2
    fail "The build of $tag failed."
  }
  # Older tags name the DMG without the version, so take the one DMG that the build left.
  unsigned=$(find "$src/.build" -maxdepth 1 -type f -name '*.dmg')
  [[ -n $unsigned && $(wc -l <<< "$unsigned") -eq 1 ]] || fail "The build did not produce exactly one DMG."
  hdiutil verify -quiet "$unsigned"

  # Only the app is taken from the build. The rest is put together again as "make dmg" does.
  staging="$work/staging"
  app="$staging/Mailbell.app"
  plist="$app/Contents/Info.plist"
  mkdir "$mount" "$staging" "$staging/.background"
  hdiutil attach "$unsigned" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
  [[ -d "$mount/Mailbell.app" && ! -L "$mount/Mailbell.app" ]] || fail "The build has no Mailbell.app."
  ditto "$mount/Mailbell.app" "$app"
  hdiutil detach "$mount" -quiet
  rmdir "$mount"
  ln -s /Applications "$staging/Applications"
  # Tags before the DMG had a window layout have neither file.
  if [[ -f "$src/Resources/dmg/background.tiff" && -f "$src/Resources/dmg/DS_Store" ]]; then
    cp "$src/Resources/dmg/background.tiff" "$staging/.background/background.tiff"
    cp "$src/Resources/dmg/DS_Store" "$staging/.DS_Store"
  else
    rmdir "$staging/.background"
  fi

  [[ -f "$app/Contents/MacOS/Mailbell" && ! -L "$app/Contents/MacOS/Mailbell" ]] || fail "The app has no executable."
  [[ $(read_plist "$plist" CFBundleIdentifier) == "$upstream_bundle_id" ]] ||
    fail "The app has an unexpected bundle identifier."
  if [[ $from_main == true ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${version%%-*}" "$plist"
  else
    [[ $(read_plist "$plist" CFBundleShortVersionString) == "${version%%-*}" ]] ||
      fail "The app version does not match $tag."
  fi
  [[ $(read_plist "$plist" MailbellGoogleClientID) == "$client_id" ]] ||
    fail "The app does not carry this distribution's OAuth client ID."
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$plist"

  echo
  echo "Source:     $source_name at commit $commit, on main"
  [[ $from_main == false ]] || echo "Version:    $version, set by this distribution; $upstream has no tag $tag"
  echo "Bundle ID:  $bundle_id"
  echo "Identity:   $identity"
  echo "Release to: $dist"
  if [[ $confirm == true ]]; then
    read -r -p "Sign this build with that identity? [y/N] " answer || answer=""
    [[ $answer == [yY] ]] || fail "Nothing was signed."
  fi

  # Submits a file for notarization and fails unless Apple accepts it.
  notarize() {
    local result status
    result=$(notarytool submit "$1" --keychain-profile "$notary_profile" --wait --output-format json) || {
      echo "$result" >&2
      fail "Notarization of $(basename "$1") did not finish."
    }
    status=$(plutil -extract status raw -o - - <<< "$result" 2> /dev/null || true)
    if [[ $status != Accepted ]]; then
      echo "$result" >&2
      fail "Apple did not accept $(basename "$1"). Read the log with: xcrun notarytool log <id> --keychain-profile $notary_profile"
    fi
  }

  echo "Signing Mailbell.app..."
  "$CODESIGN" --force --sign "$identity" --timestamp --options runtime "$app"
  "$CODESIGN" --verify --deep --strict "$app" || fail "The signed app does not verify."

  # Staple the app as well as the DMG, so a copy in /Applications opens without a network check.
  echo "Notarizing Mailbell.app..."
  ditto -c -k --keepParent "$app" "$work/Mailbell.zip"
  notarize "$work/Mailbell.zip"
  stapler staple "$app"

  # The DMG reaches OUT_DIR only after the last check, so a file there is always fit to publish.
  echo "Building, signing and notarizing $dmg..."
  built="$work/$dmg"
  hdiutil create -volname Mailbell -srcfolder "$staging" -fs HFS+ -format UDZO -quiet "$built"
  "$CODESIGN" --force --sign "$identity" --timestamp "$built"
  notarize "$built"
  stapler staple "$built"
  stapler validate "$built"
  hdiutil verify -quiet "$built"
  "$SPCTL" --assess --type open --context context:primary-signature "$built" ||
    fail "Gatekeeper rejects the signed DMG."
  mkdir -p "$out_dir"
  mv -f "$built" "$signed"
  echo "$source_line" > "$stamp"
fi
sha=$(shasum -a 256 "$signed" | cut -d ' ' -f 1)

notes="$work/notes.md"
main_note=""
[[ $from_main == false ]] || main_note="
$upstream has not released $version. This build is the main branch at commit \`${commit:0:7}\`, and the version number is this distribution's own.
"
cat > "$notes" << EOF
Mailbell $version, built by Workshop 144 from [$source_name](https://github.com/$upstream/tree/$commit).
$main_note
This is not the official build. It differs from it in three ways:

- It is signed with a Developer ID and notarized by Apple, so it opens without a Gatekeeper warning.
- Its bundle identifier is \`$bundle_id\`, so it keeps its own settings and Keychain items.
- It signs in to Google with the OAuth client of this distribution.

The source is unchanged. The official releases are at https://github.com/$upstream/releases.

SHA-256 of \`$dmg\`: \`$sha\`
EOF

state=$(dist_draft)
if [[ $state == none ]]; then
  "$GH" release create "$tag" --draft --title "Mailbell $version" --notes-file "$notes" --prerelease="$prerelease" > /dev/null
  # GitHub can take a few seconds to list a draft it has just created.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    state=$(dist_draft)
    [[ $state == none ]] || break
    sleep "${DRAFT_POLL_SECONDS:-3}"
  done
  [[ $state != none ]] || fail "The draft release for $tag was not created in $dist."
fi
read -r release_id draft_digest <<< "$state"
if [[ $draft_digest != "sha256:$sha" ]]; then
  echo "Uploading the signed DMG to $dist..."
  "$GH" release upload "$tag" "$signed" --clobber ||
    fail "The upload failed. The signed DMG is kept; run this script again to upload and publish it."
fi

[[ $(dist_draft) == "$release_id sha256:$sha" ]] ||
  fail "The draft release in $dist does not hold the signed DMG. It was not published."
if [[ $from_main == true ]]; then
  ! upstream_has_tag || fail "$upstream got the tag $tag while this ran. The release was not published."
else
  [[ $(tag_commit) == "$commit" ]] || fail "Tag $tag moved in $upstream while this ran. The release was not published."
fi

if [[ $publish == false ]]; then
  "$GH" api --method PATCH "repos/$dist/releases/$release_id" -F "body=@$notes" > /dev/null
  echo "The draft of $tag in $dist holds the signed and notarized DMG."
elif [[ $prerelease == true ]]; then
  "$GH" api --method PATCH "repos/$dist/releases/$release_id" \
    -F draft=false -F prerelease=true -f make_latest=false -F "body=@$notes" > /dev/null
  echo "Published $tag in $dist as a prerelease."
else
  "$GH" api --method PATCH "repos/$dist/releases/$release_id" \
    -F draft=false -F prerelease=false -f make_latest=true -F "body=@$notes" > /dev/null
  echo "Published $tag in $dist."
fi
echo "SHA-256: $sha"
echo "Signed DMG: $signed"

# The cask follows stable releases only.
if [[ $prerelease == false ]]; then
  cask="$out_dir/mailbell.rb"
  sed -e "s/@VERSION@/$version/" -e "s/@SHA256@/$sha/" "$template" > "$cask"
  echo "Cask for the tap: $cask"
fi
