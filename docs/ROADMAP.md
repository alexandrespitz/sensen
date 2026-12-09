# Sensen roadmap

## Before sharing Sensen with friends

- **Join the Apple Developer Program ($99 a year).** Decided 2026-12-09:
  wait until Sensen is in a good place and ready to share, then pay. That
  unlocks:
  - Developer ID signing and notarization, so macOS no longer warns that
    Sensen is from an unidentified developer.
  - The data-protection Keychain (needs a Team ID), so the Google sign-in
    survives updates without asking for the Mac password. Until then each
    new version asks once ("Always Allow"), which is the accepted
    trade-off.
- **Google verification.** The OAuth consent screen is already "In
  production" but unverified: anyone can sign in, but Google shows an
  "unverified app" warning and caps it at 100 users. Verification removes
  both, and needs the privacy policy and homepage live on sensen.app.
- **Privacy policy on sensen.app**, for Google's verification and for
  people deciding whether to trust Sensen.
- **GridCARE's OK** before sharing.
- **Rename the GitHub repository to `sensen`.**
- **Download button → the direct DMG** for the first non-beta release.

## Later

- **Pin model downloads to a Hugging Face revision** (a commit, not `main`),
  by forking FluidAudio's downloader or sending it a pull request, so
  upstream edits can never break the model check on fresh installs again.
