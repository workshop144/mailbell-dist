# mailbell-dist

Signed and notarized builds of [Mailbell](https://github.com/samzong/mailbell), a macOS menu bar notifier for Gmail, made by Workshop 144.

This is not the official build. The source is unchanged; a build from here differs in three ways:

- It is signed with a Developer ID and notarized by Apple, so it opens without a Gatekeeper warning.
- Its bundle identifier is `dev.workshop144.mailbell`, so it keeps its own settings. Upstream versions up to 0.0.4 use a fixed Keychain service name, so a 0.0.4 build from here shares `com.samzong.mailbell` in the Keychain with an official install; later versions name the service after the bundle identifier.
- It signs in to Google with this distribution's own OAuth client.

The official releases are at https://github.com/samzong/mailbell/releases. Mailbell is MIT licensed; see the upstream repository for the license and its authors.

## Making a release

Run on the Mac that holds the signing key, after upstream has published the tag:

```bash
./release.sh v0.1.0
```

The script:

1. Checks that upstream has published the tag and that its commit is on upstream's `main`.
2. Clones that tag and runs `make dmg` with this distribution's OAuth client and an otherwise empty environment.
3. Takes only `Mailbell.app` from the build, checks its bundle identifier, version and OAuth client, and sets the new bundle identifier.
4. Shows the source commit, bundle identifier, signing identity and destination, and asks before it signs.
5. Signs with the hardened runtime, notarizes and staples the app and a new DMG, and checks the DMG with Gatekeeper.
6. Creates a draft release here, uploads the DMG, checks its digest and that the upstream tag has not moved, and publishes.
7. For a stable tag, writes the cask for the Homebrew tap to `.build/signed/mailbell.rb`.

To ship what is on upstream's `main` before upstream tags it, pick the version yourself:

```bash
./release.sh v0.1.0 --from-main
```

This builds the head of `main`, writes the version into the app, and says in the release notes that upstream has not released it. It refuses a version that upstream has tagged. If upstream tags that version later, this repository already has a release of that name, so the tagged build needs the next version number here.

It never writes to the upstream repository and never replaces a published release. `--keep-draft` stops before publishing and `--yes` skips the question. A later run uses the DMG it already signed for the same tag and commit.

The build step runs the Makefile and scripts of the upstream tag on this Mac, so read what the tag changes before running it.

## Settings

`~/.config/mailbell-dist/config` holds `KEY=value` lines without quotes. The environment overrides it.

| Setting | Default |
| --- | --- |
| `MAILBELL_GOOGLE_CLIENT_ID` | required |
| `MAILBELL_GOOGLE_CLIENT_SECRET` | none |
| `UPSTREAM_REPO` | `samzong/mailbell` |
| `DIST_REPO` | `workshop144/mailbell-dist` |
| `BUNDLE_ID` | `dev.workshop144.mailbell` |
| `RELEASE_SIGN_IDENTITY` | the only Developer ID Application identity in the keychain |
| `NOTARY_PROFILE` | `mailbell-notary` |
| `OUT_DIR` | `.build/signed` |

`DIST_REPO` and `BUNDLE_ID` are also written into `cask/mailbell.rb.tmpl`; change both places together.

## Test

```bash
shellcheck release.sh test-release.sh && ./test-release.sh
```

The test uses stand-ins for GitHub, git, the build, the keychain, Gatekeeper and Apple's notary service. It takes about four minutes and needs no network or signing identity.
