#!/usr/bin/env bash
# Runs release.sh against a fake upstream and a fake distribution repository. Stand-ins replace
# gh, git, make, the keychain, Gatekeeper and Apple's notary service, and signing is ad hoc,
# so no real identity, network or repository is used.
set -euo pipefail

cd "$(dirname "$0")"

sandbox=$(mktemp -d "${TMPDIR:-/tmp}/mailbell-dist-test.XXXXXX")
mount="$sandbox/mount"
cleanup() {
  [[ ! -d $mount ]] || hdiutil detach "$mount" -quiet -force 2> /dev/null || true
  rm -rf "$sandbox"
}
trap cleanup EXIT

fail() {
  echo "$1" >&2
  [[ ! -s "$sandbox/log" ]] || cat "$sandbox/log" >&2
  exit 1
}

bin="$sandbox/bin"
github="$sandbox/github"
release="$github/releases/101"
calls="$sandbox/calls"
upstream_src="$sandbox/upstream-src"
identity="Developer ID Application: Test Signer (TEAM123456)"
commit=3d3c42e5aac5ba805825da76410c181273ba90b1
mkdir "$bin" "$sandbox/builds"

# What "git clone" of the upstream tag yields.
mkdir -p "$upstream_src/Resources/dmg"
plutil -create xml1 "$upstream_src/Resources/Info.plist"
plutil -insert CFBundleIdentifier -string com.samzong.mailbell "$upstream_src/Resources/Info.plist"
plutil -insert CFBundleShortVersionString -string 9.9.9 "$upstream_src/Resources/Info.plist"
echo background > "$upstream_src/Resources/dmg/background.tiff"
# hdiutil leaves out a .DS_Store that does not start like a real one.
printf '\000\000\000\001Bud1\000\000\020\000\000\000\010\000\000\000\020\000' > "$upstream_src/Resources/dmg/DS_Store"
head -c 4096 /dev/zero >> "$upstream_src/Resources/dmg/DS_Store"

# What "make dmg" yields, one DMG per kind of build. The arguments are the kind, the bundle
# identifier, the OAuth client ID, and "link" to make Mailbell.app a link to another app.
build_dmg() {
  local src="$sandbox/src" app
  rm -rf "$src"
  app="$src/Mailbell.app"
  [[ ${4:-} != link ]] || app="$src/Other.app"
  mkdir -p "$app/Contents/MacOS"
  cp /usr/bin/true "$app/Contents/MacOS/Mailbell"
  plutil -create xml1 "$app/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string "$2" "$app/Contents/Info.plist"
  plutil -insert CFBundleExecutable -string Mailbell "$app/Contents/Info.plist"
  plutil -insert CFBundleShortVersionString -string 9.9.9 "$app/Contents/Info.plist"
  plutil -insert MailbellGoogleClientID -string "$3" "$app/Contents/Info.plist"
  codesign --force --sign - "$app" 2> /dev/null
  [[ ${4:-} != link ]] || ln -s Other.app "$src/Mailbell.app"
  # Files that must not reach the signed DMG.
  printf '#!/bin/sh\n' > "$src/Install Helper.command"
  chmod +x "$src/Install Helper.command"
  ln -s /tmp "$src/Applications"
  hdiutil create -volname Mailbell -srcfolder "$src" -fs HFS+ -format UDZO -quiet "$sandbox/builds/$1.dmg"
}
build_dmg good com.samzong.mailbell dist-test-client
build_dmg other-bundle com.example.other dist-test-client
build_dmg other-client com.samzong.mailbell upstream-client
build_dmg linked-app com.samzong.mailbell dist-test-client link

# gh: the upstream is read-only files; releases of the distribution repository are folders
# under "releases", named by ID, with "tag", "draft", "body" and "assets".
cat > "$bin/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >> "$CALLS"
[[ ${GH_REPO:-} == test/dist ]] || { echo "gh ran without the distribution repository pinned" >&2; exit 2; }
digest() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
release="$GITHUB/releases/101"
case "$1 $2" in
  "api repos/test/upstream/releases/tags/"*) [[ "$3 $4" == "--jq .draft" ]] && cat "$GITHUB/upstream-release" ;;
  "api repos/test/upstream/git/ref/tags/"*) 
    # Like the real gh, a missing tag prints the error text and fails.
    [[ "$3 $4" == "--jq .object.sha" ]]
    [[ -e "$GITHUB/upstream-tag" ]] || { echo '{"message":"Not Found","status":"404"}'; exit 1; }
    cat "$GITHUB/upstream-tag"
    ;;
  "api repos/test/upstream/commits/"*) [[ "$3 $4" == "--jq .sha" ]] && cat "$GITHUB/commit" ;;
  "api repos/test/upstream/compare/main..."*) [[ "$3 $4" == "--jq .status" ]] && cat "$GITHUB/compare" ;;
  "api repos/test/dist") [[ "$3 $4" == "--jq .full_name" ]] && cat "$GITHUB/dist-repo" ;;
  "api repos/test/dist/releases?per_page=100")
    list=""
    for found in "$GITHUB"/releases/*; do
      [[ -e $found ]] || continue
      assets=""
      for file in "$found"/assets/*; do
        [[ -e $file ]] || continue
        assets+="${assets:+,}{\"name\":\"$(basename "$file")\",\"digest\":\"sha256:$(digest "$file")\"}"
      done
      list+="${list:+,}{\"id\":$(basename "$found"),\"tag_name\":\"$(cat "$found/tag")\","
      list+="\"draft\":$(cat "$found/draft"),\"assets\":[$assets]}"
    done
    [[ $3 == --jq ]] && jq -r "$4" <<< "[$list]"
    ;;
  "release create")
    [[ "$4 $5 $7" == "--draft --title --notes-file" && ! -e $release ]]
    mkdir -p "$release/assets"
    echo "$3" > "$release/tag"
    echo true > "$release/draft"
    cp "$8" "$release/body"
    ;;
  "release upload")
    target="$release/assets/$(basename "$4")"
    [[ ! -e $target || ${5:-} == --clobber ]] || { echo "asset exists" >&2; exit 1; }
    rm -f "$target"
    [[ -z ${FAIL_UPLOAD:-} ]] || exit 1
    cp "$4" "$target"
    [[ -z ${CORRUPT_UPLOAD:-} ]] || echo corrupt >> "$target"
    ;;
  "api --method")
    [[ "$3 $4" == "PATCH repos/test/dist/releases/101" ]]
    [[ "$*" != *"draft=false"* ]] || echo false > "$release/draft"
    all="$*"
    cp "${all##*body=@}" "$release/body"
    ;;
  *) exit 2 ;;
esac
EOF

cat > "$bin/git" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "git $*" >> "$CALLS"
case "$*" in
  *" clone "*) cp -R "$UPSTREAM_SRC" "${*: -1}" ;;
  *" rev-parse HEAD") cat "$GITHUB/cloned-commit" ;;
  *) exit 2 ;;
esac
EOF

# make: release.sh runs it with an emptied environment, so the paths are written into it.
# It records what it was given and copies the DMG of the kind named in "build-kind".
cat > "$bin/make" << EOF
#!/usr/bin/env bash
set -euo pipefail
echo "make \$* client=\${MAILBELL_GOOGLE_CLIENT_ID:-} secret=\${MAILBELL_GOOGLE_CLIENT_SECRET:-} sign=\${CODE_SIGN_IDENTITY:-} canary=\${CANARY:-} gh=\${GH_REPO:-}" >> "$calls"
[[ "\$1 \$3 \$4" == "-C dmg ARCH=arm64" ]]
kind=\$(cat "$sandbox/build-kind")
[[ \$kind != broken ]] || { echo "compile error" >&2; exit 1; }
mkdir -p "\$2/.build"
cp "$sandbox/builds/\$kind.dmg" "\$2/.build/Mailbell-9.9.9-arm64.dmg"
EOF

# codesign: signs ad hoc in place of the requested identity, which the sandbox does not have.
cat > "$bin/codesign" << 'EOF'
#!/usr/bin/env bash
echo "codesign $*" >> "$CALLS"
args=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --sign) args+=(--sign -) && shift ;;
    --timestamp) ;;
    *) args+=("$1") ;;
  esac
  shift
done
exec codesign "${args[@]}" 2> /dev/null
EOF

# notarytool: MID_RUN is a command that changes the fake GitHub while the first file is at the notary.
cat > "$bin/notarytool" << 'EOF'
#!/usr/bin/env bash
echo "notarytool $*" >> "$CALLS"
if [[ $1 == history ]]; then exit "${NOTARY_PROFILE_EXIT:-0}"; fi
if [[ -n ${MID_RUN:-} && $(grep -c "^notarytool submit " "$CALLS") -eq 1 ]]; then eval "$MID_RUN"; fi
printf '{"id":"test","status":"%s"}\n' "${NOTARY_STATUS:-Accepted}"
exit "${NOTARY_EXIT:-0}"
EOF

cat > "$bin/security" << 'EOF'
#!/usr/bin/env bash
[[ "$*" == "find-identity -v -p codesigning" ]] && cat "$IDENTITIES"
EOF

for tool in stapler spctl; do
  cat > "$bin/$tool" << EOF
#!/bin/sh
echo "$tool \$*" >> "\$CALLS"
EOF
done
chmod +x "$bin"/*

export CALLS="$calls" GITHUB="$github" IDENTITIES="$sandbox/identities" UPSTREAM_SRC="$upstream_src"
export GH="$bin/gh" GIT="$bin/git" MAKE="$bin/make" CODESIGN="$bin/codesign" NOTARYTOOL="$bin/notarytool"
export STAPLER="$bin/stapler" SPCTL="$bin/spctl" SECURITY="$bin/security"
export OUT_DIR="$sandbox/out" NOTARY_PROFILE=test-profile MAILBELL_DIST_CONFIG="$sandbox/config"
export UPSTREAM_REPO=test/upstream DIST_REPO=test/dist CANARY=must-not-reach-the-build
unset RELEASE_SIGN_IDENTITY CODE_SIGN_IDENTITY GH_REPO BUNDLE_ID MAILBELL_GOOGLE_CLIENT_ID MAILBELL_GOOGLE_CLIENT_SECRET

# The cask template names the real repository; the test uses a copy that names the fake one.
template="$sandbox/template"
sed 's|workshop144/mailbell-dist|test/dist|' cask/mailbell.rb.tmpl > "$template"

# Starts each case from an upstream that has published the tag and a distribution repository
# without a release for it.   start <tag> [<kind of build>]
start() {
  tag=$1
  dmg="Mailbell-${tag#v}-arm64.dmg"
  rm -rf "$github" "$sandbox/out"
  mkdir -p "$github/releases"
  echo false > "$github/upstream-release"
  echo "$commit" > "$github/commit"
  echo "$commit" > "$github/cloned-commit"
  echo behind > "$github/compare"
  echo test/dist > "$github/dist-repo"
  echo "${2:-good}" > "$sandbox/build-kind"
  printf 'MAILBELL_GOOGLE_CLIENT_ID=dist-test-client\nMAILBELL_GOOGLE_CLIENT_SECRET=dist-test-secret\n' > "$sandbox/config"
  : > "$calls"
  printf '  1) 0123456789ABCDEF "%s"\n  2) 0123456789ABCDEF "Apple Development: Someone (ABCDE12345)"\n' \
    "$identity" > "$IDENTITIES"
  printf '     2 valid identities found\n' >> "$IDENTITIES"
}

# Runs a copy of the script next to the test's cask template, with the shell and locale of a
# stock Mac, whatever bash runs this test.
mkdir -p "$sandbox/script/cask"
cp release.sh "$sandbox/script/release.sh"
cp "$template" "$sandbox/script/cask/mailbell.rb.tmpl"
run() {
  LC_ALL=en_US.UTF-8 /bin/bash "$sandbox/script/release.sh" "$@" > "$sandbox/log" 2>&1 < "${answer:-/dev/null}"
}

called() {
  grep -q -- "$1" "$calls"
}

# The line of the only call that matches, so that the order of the steps can be checked.
step() {
  local lines
  lines=$(grep -n -- "$1" "$calls" | cut -d : -f 1)
  [[ -n $lines && $(wc -l <<< "$lines") -eq 1 ]] || fail "Expected one call that matches: $1"
  echo "$lines"
}

published() {
  [[ -e "$release/draft" && $(cat "$release/draft") == false ]]
}

# Runs a release that must fail, name the reason, and publish nothing.
refuses() {
  local reason=$1 message=$2
  shift 2
  if run "$@"; then fail "release.sh passed although $reason."; fi
  grep -q "$message" "$sandbox/log" || fail "release.sh did not report that $reason."
  ! called "draft=false" || fail "A release was published although $reason."
  ! called "release upload" || fail "A DMG was uploaded although $reason."
  [[ ! -e "$OUT_DIR/$dmg" ]] || fail "A DMG was kept in OUT_DIR although $reason."
}

# The same, for a reason that must be found before anything is signed or sent to Apple.
refuses_unsigned() {
  refuses "$@"
  ! called "^codesign .*--sign " || fail "Something was signed although $1."
  ! called "^notarytool submit " || fail "Something was sent to Apple although $1."
  ! called "release create" || fail "A draft was created although $1."
}

# The same, for a reason that must be found before the source is even built.
refuses_unbuilt() {
  refuses_unsigned "$@"
  ! called "^make " || fail "The source was built although $1."
}

start v9.9.9
run v9.9.9 --yes || fail "Releasing a stable tag failed."
published || fail "The stable release was not published."
called "PATCH repos/test/dist/releases/101 -F draft=false -F prerelease=false -f make_latest=true -F body=@" ||
  fail "The stable release was not published as Latest."
called "^git .*clone --quiet --depth 1 --branch v9.9.9 https://github.com/test/upstream.git " ||
  fail "The upstream tag was not cloned."
called "^make -C .*/src dmg ARCH=arm64 client=dist-test-client secret=dist-test-secret sign=- canary= gh=$" ||
  fail "The build did not get the OAuth client and an otherwise empty environment."
called "release create v9.9.9 --draft --title Mailbell 9.9.9 --notes-file .* --prerelease=false$" ||
  fail "The draft release was not created."
called "release upload v9.9.9 $OUT_DIR/$dmg --clobber$" || fail "The signed DMG was not uploaded."
called "spctl --assess --type open --context context:primary-signature .*/$dmg$" || fail "Gatekeeper did not check the DMG."
writes=$(grep "^gh .*test/upstream" "$calls" | grep -vc "^gh api repos/test/upstream/[a-z/]*/[^ ]* --jq " || true)
if [[ $writes -ne 0 ]]; then
  fail "Something other than a read was sent to the upstream repository."
fi
order=(
  "$(step "^notarytool history --keychain-profile test-profile$")"
  "$(step "^git .*clone ")"
  "$(step "^make ")"
  "$(step "--sign $identity --timestamp --options runtime .*/staging/Mailbell.app$")"
  "$(step "notarytool submit .*/Mailbell.zip --keychain-profile test-profile --wait")"
  "$(step "stapler staple .*/staging/Mailbell.app$")"
  "$(step "--sign $identity --timestamp .*/$dmg$")"
  "$(step "notarytool submit .*/$dmg --keychain-profile test-profile --wait")"
  "$(step "stapler staple .*/$dmg$")"
  "$(step "stapler validate .*/$dmg$")"
  "$(step "^spctl ")"
  "$(step "release create")"
  "$(step "release upload")"
  "$(step "--method PATCH")"
)
sorted=$(printf '%s\n' "${order[@]}" | sort -n | tr '\n' ' ')
[[ "${order[*]} " == "$sorted" ]] || fail "The steps ran in the wrong order: ${order[*]}"
cmp -s "$OUT_DIR/$dmg" "$release/assets/$dmg" || fail "The uploaded DMG is not the signed one."
sha=$(shasum -a 256 "$OUT_DIR/$dmg" | cut -d ' ' -f 1)
if ! grep -q "$sha" "$release/body" || ! grep -q "test/upstream/tree/$commit" "$release/body" ||
  ! grep -q "dev.workshop144.mailbell" "$release/body"; then
  fail "The release notes do not name the source commit, the bundle identifier and the SHA-256."
fi
expected=$(sed -e "s/@VERSION@/9.9.9/" -e "s/@SHA256@/$sha/" "$template")
[[ $(cat "$OUT_DIR/mailbell.rb") == "$expected" ]] || fail "The cask was not written from the template."
ruby -c "$OUT_DIR/mailbell.rb" > /dev/null || fail "The cask is not valid Ruby."

# The signed DMG holds the app with the new bundle identifier and a hardened-runtime signature,
# the layout of "make dmg", and nothing else that the build put in its DMG.
codesign --verify "$release/assets/$dmg" || fail "The uploaded DMG has no valid signature."
mkdir "$mount"
hdiutil attach "$release/assets/$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
contents=$(find "$mount" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')
link=$(readlink "$mount/Applications" || true)
verified=true
codesign --verify --deep --strict "$mount/Mailbell.app" || verified=false
flags=$(codesign --display --verbose "$mount/Mailbell.app" 2>&1 | grep -c "flags=.*runtime" || true)
signed_as=$(codesign --display --verbose "$mount/Mailbell.app" 2>&1 | sed -n 's/^Identifier=//p')
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$mount/Mailbell.app/Contents/Info.plist")
client=$(/usr/libexec/PlistBuddy -c "Print :MailbellGoogleClientID" "$mount/Mailbell.app/Contents/Info.plist")
layout=true
cmp -s "$upstream_src/Resources/dmg/background.tiff" "$mount/.background/background.tiff" || layout=false
cmp -s "$upstream_src/Resources/dmg/DS_Store" "$mount/.DS_Store" || layout=false
hdiutil detach "$mount" -quiet
rmdir "$mount"
[[ $contents == ".DS_Store .background Applications Mailbell.app " ]] || fail "Unexpected files in the DMG: $contents"
[[ $link == /Applications ]] || fail "The Applications link in the DMG points to: $link"
[[ $verified == true ]] || fail "The signed app does not verify."
[[ $flags -eq 1 ]] || fail "The signed app does not use the hardened runtime."
[[ $bundle == dev.workshop144.mailbell && $signed_as == dev.workshop144.mailbell ]] ||
  fail "The app was not signed under the new bundle identifier: $bundle / $signed_as"
[[ $client == dist-test-client ]] || fail "The app does not carry the distribution's OAuth client."
[[ $layout == true ]] || fail "The DMG does not have the window layout from Resources/dmg."

# A release that is already published is never replaced.
: > "$calls"
cp "$release/assets/$dmg" "$sandbox/published.dmg"
if run v9.9.9 --yes; then fail "release.sh ran again over a published release."; fi
grep -q "has already published v9.9.9" "$sandbox/log" || fail "A published release was not reported."
cmp -s "$sandbox/published.dmg" "$release/assets/$dmg" || fail "The DMG of a published release changed."
if called "^make " || called "release upload"; then fail "A published release was built or uploaded again."; fi

# --keep-draft uploads without publishing. A later run publishes that same DMG without building again.
start v9.9.9
run v9.9.9 --keep-draft --yes || fail "Releasing with --keep-draft failed."
! published || fail "--keep-draft published the release."
cmp -s "$OUT_DIR/$dmg" "$release/assets/$dmg" || fail "--keep-draft did not upload the signed DMG."
cp "$release/assets/$dmg" "$sandbox/kept.dmg"
: > "$calls"
run v9.9.9 || fail "Publishing a draft that was signed earlier failed."
published || fail "The draft that was signed earlier was not published."
cmp -s "$sandbox/kept.dmg" "$release/assets/$dmg" || fail "Publishing replaced the DMG that was signed earlier."
if called "^make " || called "^codesign .*--sign " || called "^notarytool submit " || called "release upload"; then
  fail "Publishing a draft that was signed earlier built, signed or uploaded again."
fi

# A kept DMG is not used again once the tag points to another commit.
start v9.9.9
run v9.9.9 --keep-draft --yes || fail "Releasing with --keep-draft failed."
: > "$calls"
echo 1111111111111111111111111111111111111111 > "$github/commit"
echo 1111111111111111111111111111111111111111 > "$github/cloned-commit"
run v9.9.9 --keep-draft --yes || fail "Releasing a tag that moved since the last run failed."
called "^make " || fail "A DMG signed for another commit was used again."
grep -q "tree/1111111111111111111111111111111111111111" "$release/body" || fail "The notes of a rebuilt draft name the old commit."

start v9.9.9-rc.1
run v9.9.9-rc.1 --yes || fail "Releasing a prerelease failed."
called "PATCH repos/test/dist/releases/101 -F draft=false -F prerelease=true -f make_latest=false -F body=@" ||
  fail "The prerelease was not published as a prerelease that leaves Latest alone."
called "release create v9.9.9-rc.1 .* --prerelease=true$" || fail "The prerelease draft was not marked as one."
[[ ! -e "$OUT_DIR/mailbell.rb" ]] || fail "A prerelease wrote a cask."

# --from-main builds the head of main under a version that upstream has not tagged, writes that
# version into the app, and says so in the notes. A later run publishes the DMG it signed, even
# after main has moved.
start v10.0.0
rm "$github/upstream-release"
run v10.0.0 --yes --from-main --keep-draft || fail "Releasing main under a new version failed."
called "^git .*clone --quiet --depth 1 --branch main https://github.com/test/upstream.git " || fail "main was not cloned."
called "^gh api repos/test/upstream/commits/main --jq .sha$" || fail "The head of main was not read."
! called "releases/tags/v10.0.0" || fail "An upstream release was looked up for a build of main."
grep -q "has not released 10.0.0" "$release/body" || fail "The notes do not say that upstream has not released the version."
grep -q "test/upstream main" "$release/body" || fail "The notes do not name main as the source."
mkdir "$mount"
hdiutil attach "$OUT_DIR/$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$mount/Mailbell.app/Contents/Info.plist") == 10.0.0 ]] ||
  fail "The app built from main does not carry the new version."
codesign --verify --deep --strict "$mount/Mailbell.app" || fail "The app built from main does not verify."
hdiutil detach "$mount" -quiet
rmdir "$mount"
: > "$calls"
echo 2222222222222222222222222222222222222222 > "$github/commit"
run v10.0.0 --yes --from-main || fail "Publishing the kept build of main failed."
published || fail "The kept build of main was not published."
! called "^make " || fail "The build of main was built again after main moved."
grep -q "v10.0.0 $commit dev.workshop144.mailbell main" "$OUT_DIR/$dmg.source" || fail "The stamp of the build of main is wrong."

start v10.0.0
rm "$github/upstream-release"
echo "$commit" > "$github/upstream-tag"
refuses_unbuilt "upstream has the tag" "has the tag v10.0.0" v10.0.0 --yes --from-main

start v10.0.0
rm "$github/upstream-release"
echo 0000000000000000000000000000000000000000 > "$github/cloned-commit"
refuses_unsigned "main moved before the clone" "If main moved, run this again" v10.0.0 --yes --from-main

start v10.0.0
rm "$github/upstream-release"
if MID_RUN="echo $commit > '$github/upstream-tag'" run v10.0.0 --yes --from-main; then
  fail "release.sh passed although upstream tagged the version while it ran."
fi
grep -q "got the tag v10.0.0 while this ran" "$sandbox/log" || fail "release.sh did not report the new upstream tag."
! published || fail "A build of main was published although upstream tagged the version."

# A build of main does not stand in for a tag: without --from-main the upstream release is required.
start v10.0.0
rm "$github/upstream-release"
refuses_unbuilt "upstream has no release" "has not published a release" v10.0.0 --yes

# Without --yes the script asks, and signs only after "y".
start v9.9.9
echo n > "$sandbox/answer"
answer="$sandbox/answer" refuses_unsigned "the question was answered with no" "Nothing was signed" v9.9.9
start v9.9.9
refuses_unsigned "the question had no answer" "Nothing was signed" v9.9.9
echo y > "$sandbox/answer"
answer="$sandbox/answer" run v9.9.9 || fail "Answering y did not release."
if ! grep -q "Source:     test/upstream v9.9.9 at commit $commit" "$sandbox/log" ||
  ! grep -q "Bundle ID:  dev.workshop144.mailbell" "$sandbox/log" ||
  ! grep -q "Identity:   $identity" "$sandbox/log" || ! grep -q "Release to: test/dist" "$sandbox/log"; then
  fail "The question did not show the source, the bundle identifier, the identity and the destination."
fi

# Reasons found before the build.
start v9.9.9
rm "$github/upstream-release"
refuses_unbuilt "the upstream has no published release for the tag" "has not published a release" v9.9.9 --yes

start v9.9.9
echo true > "$github/upstream-release"
refuses_unbuilt "the upstream release is a draft" "has not published a release" v9.9.9 --yes

start v9.9.9
echo diverged > "$github/compare"
refuses_unbuilt "the tagged commit is not on main" "is not on main" v9.9.9 --yes

start v9.9.9
echo other/repo > "$github/dist-repo"
refuses_unbuilt "the distribution repository cannot be read" "Cannot read the repository" v9.9.9 --yes

start v9.9.9
: > "$sandbox/config"
refuses_unbuilt "no OAuth client is configured" "Set MAILBELL_GOOGLE_CLIENT_ID" v9.9.9 --yes
MAILBELL_GOOGLE_CLIENT_ID=dist-test-client run v9.9.9 --yes || fail "The OAuth client was not taken from the environment."
called "^make .* client=dist-test-client secret= sign=" || fail "A build without a client secret was given one."

start v9.9.9
BUNDLE_ID=com.samzong.mailbell refuses_unbuilt "the bundle identifier is the upstream one" "must differ" v9.9.9 --yes
BUNDLE_ID="bad id" refuses_unbuilt "the bundle identifier is invalid" "Invalid BUNDLE_ID" v9.9.9 --yes
BUNDLE_ID=dev.workshop144.other refuses_unbuilt "the cask template names another bundle identifier" \
  "does not name" v9.9.9 --yes
DIST_REPO=test/upstream refuses_unbuilt "the release would go to the upstream" "must not be the upstream" v9.9.9 --yes

start v9.9.9
NOTARY_PROFILE_EXIT=1 refuses_unbuilt "the notarization profile does not work" "does not work" v9.9.9 --yes

start v9.9.9
mkdir -p "$release/assets" "$github/releases/102"
echo v9.9.9 > "$release/tag"
echo true > "$release/draft"
cp -R "$release/." "$github/releases/102/"
refuses_unbuilt "the tag has two drafts" "More than one release" v9.9.9 --yes

start v9.9.9
mkdir -p "$release/assets"
echo v9.9.9 > "$release/tag"
echo true > "$release/draft"
touch "$release/assets/other.zip"
refuses_unbuilt "the draft holds another file" "and nothing else" v9.9.9 --yes

start v9.9.9
printf '     0 valid identities found\n' > "$IDENTITIES"
refuses_unbuilt "the keychain has no Developer ID identity" "No Developer ID Application identity" v9.9.9 --yes

start v9.9.9
printf '  3) 0123456789ABCDEF "Developer ID Application: Second Signer (TEAM654321)"\n' >> "$IDENTITIES"
refuses_unbuilt "the keychain has two Developer ID identities" "More than one" v9.9.9 --yes
RELEASE_SIGN_IDENTITY=$identity run v9.9.9 --yes || fail "RELEASE_SIGN_IDENTITY did not choose between two identities."

start v9.9.9
RELEASE_SIGN_IDENTITY="Apple Development: Someone (ABCDE12345)" \
  refuses_unbuilt "the identity is not a Developer ID" "must be a Developer ID Application identity" v9.9.9 --yes

start v9.9.9
if run 9.9.9 --yes || run v9.9.9 --publish || run; then fail "release.sh accepted invalid arguments."; fi
! called "^make " || fail "Invalid arguments started a build."

# Reasons found in the source or the build, before anything is signed.
start v9.9.9
echo 0000000000000000000000000000000000000000 > "$github/cloned-commit"
refuses_unbuilt "the clone is at another commit" "not at the commit" v9.9.9 --yes

start v9.9.9
touch "$upstream_src/.env"
refuses_unbuilt "the tag contains a .env file" "contains a .env file" v9.9.9 --yes
rm "$upstream_src/.env"

start v9.9.8
refuses_unbuilt "the app version differs from the tag" "does not match v9.9.8" v9.9.8 --yes

start v9.9.9 broken
refuses_unsigned "the build failed" "The build of v9.9.9 failed" v9.9.9 --yes
grep -q "compile error" "$sandbox/log" || fail "A failed build did not show its output."

start v9.9.9 other-bundle
refuses_unsigned "the built app has another bundle identifier" "unexpected bundle identifier" v9.9.9 --yes

start v9.9.9 other-client
refuses_unsigned "the built app carries another OAuth client" "does not carry this distribution's OAuth client" v9.9.9 --yes

start v9.9.9 linked-app
refuses_unsigned "Mailbell.app in the build is a link" "has no Mailbell.app" v9.9.9 --yes

# Reasons found while signing. OUT_DIR keeps nothing and nothing is uploaded.
start v9.9.9
NOTARY_STATUS=Invalid refuses "Apple rejected the app" "Apple did not accept Mailbell.zip" v9.9.9 --yes

start v9.9.9
NOTARY_EXIT=1 refuses "notarytool failed" "Notarization of Mailbell.zip did not finish" v9.9.9 --yes

start v9.9.9
SPCTL=false refuses "Gatekeeper rejected the DMG" "Gatekeeper rejects" v9.9.9 --yes

# Reasons found after signing. The signed DMG is kept, and nothing is published.
start v9.9.9
if MID_RUN="echo 0000000000000000000000000000000000000000 > '$github/commit'" run v9.9.9 --yes; then
  fail "release.sh passed although the tag moved while it ran."
fi
grep -q "moved in test/upstream" "$sandbox/log" || fail "A tag that moved was not reported."
! published || fail "A release whose tag moved was published."

start v9.9.9
if CORRUPT_UPLOAD=1 run v9.9.9 --yes; then fail "release.sh passed although the upload does not match."; fi
grep -q "does not hold the signed DMG" "$sandbox/log" || fail "A mismatched upload was not reported."
! published || fail "A release with a mismatched upload was published."

# A failed upload keeps the signed DMG. The next run uploads and publishes it without signing again.
start v9.9.9
if FAIL_UPLOAD=1 run v9.9.9 --yes; then fail "release.sh passed although the upload failed."; fi
grep -q "run this script again" "$sandbox/log" || fail "A failed upload did not say how to go on."
! published || fail "A release was published after its upload failed."
cp "$OUT_DIR/$dmg" "$sandbox/kept.dmg"
: > "$calls"
run v9.9.9 || fail "The run after a failed upload failed."
published || fail "The release was not published by the run after a failed upload."
cmp -s "$sandbox/kept.dmg" "$release/assets/$dmg" || fail "The run after a failed upload published another DMG."
if called "^make " || called "^codesign .*--sign "; then fail "The run after a failed upload built or signed again."; fi

echo "Building, signing, notarizing and publishing a distribution release passed."
