# Releasing Sensen

The whole release is four commands, but the order matters.

```bash
make test                 # unit tests
make selftest             # transcribes fixtures through the real model
make dmg                  # builds, signs, packages dist/Sensen.dmg
shasum -a 256 dist/Sensen.dmg
```

Then:

1. Bump `MARKETING_VERSION` in `project.yml` (it stamps the app and the DMG).
2. `git tag vX.Y.Z && git push --tags`
3. Create the GitHub release for the tag. Upload **two** copies of the DMG:
   `Sensen.dmg` (the stable name — the website's download button points at
   `releases/latest/download/Sensen.dmg`) and `Sensen-X.Y.Z.dmg`. Paste the
   SHA-256 into the notes.
4. A version with a suffix (`2.0.0-beta.1`) is a beta: tick **Set as a
   pre-release** on GitHub. "Check for Updates…" offers pre-releases only to
   people already running one, and `releases/latest` skips them, so the
   website button keeps pointing at the last final release.

The update check reads `https://api.github.com/repos/<slug>/releases`, with
the slug in one constant, `UpdateCheck.repositorySlug`
(`Sources/Core/UpdateCheck.swift`). It is `alexandrespitz/sensen`; until the
GitHub repo is renamed from `blurt`, the check reports "No releases found".

## When the upstream speech model changes

Sensen refuses to load model files whose hashes do not match the ones this
build was tested with, so adopting a new upstream model is a deliberate act:

```bash
rm -rf ~/Library/Application\ Support/FluidAudio   # fetch it fresh
make selftest                                      # downloads + transcribes
Scripts/pin_model_hashes.sh                        # re-pin the new hashes
make selftest                                      # confirm, now verified
```

Commit the regenerated `Sources/Core/ModelIntegrity.swift` with a note about
which upstream revision it came from, and treat it as a release-worthy change:
until users update, their app will keep using the model it already trusts.

## Signing rules (the part that bites)

The signing identity is still called **"Blurt Dev"**, in a keychain at
`~/.blurt-signing/`, and the build scripts still read `BLURT_*` variables.
That is on purpose: renaming the certificate would mean minting a new one,
and every user would have to grant Microphone and Accessibility again.
Keep the legacy names.

- Releases are signed with the **"Blurt Dev"** identity from the dedicated
  keychain at `~/.blurt-signing/` (created once by `make cert`). The signature
  carries an explicit designated requirement pinned to that certificate,
  which is why users' Accessibility and microphone grants survive updates.
- **Never ship an ad-hoc build.** Ad-hoc signatures change identity every
  build, so every update would silently reset users' permission grants — and
  worse, a stale grant *looks* enabled in System Settings while evaluating to
  false. `Scripts/build.sh` falls back to ad-hoc for local development (so
  forks build out of the box), but **`make dmg` refuses to package anything
  without a certificate-pinned requirement** unless you explicitly set
  `BLURT_ALLOW_ADHOC_DMG=1` — and that DMG must never be published.
- The signing keychain must never be committed or shared; a leaked key would
  let someone else's binary inherit users' permission grants. Releasing from
  a new machine means running `make cert` there — that mints a *different*
  certificate, so users will re-grant once on their next update. Prefer
  copying `~/.blurt-signing/` between your own machines over minting twice.
- `codesign -d -r- dist/Sensen.app` must print a `certificate leaf`
  requirement, never `cdhash`.
- The `sensen` reader at `Contents/Helpers/sensen` is signed separately with
  its own identifier (`com.alexspitz.sensen.reader`) before the app, and the
  app is signed without `--deep`. `Scripts/build.sh` ends with
  `codesign --verify --strict --deep` over the whole bundle.
