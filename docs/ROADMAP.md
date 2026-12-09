# Sensen roadmap

## Before sharing Sensen with other people

- **Join the Apple Developer Program ($99 a year).** Decided 2026-12-09:
  wait until Sensen is in a good place and ready to share, then pay. That
  unlocks:
  - Developer ID signing and notarization, so macOS no longer warns that
    Sensen is from an unidentified developer.
  - The data-protection Keychain (needs a Team ID). The Google sign-in
    then survives updates without asking for the Mac password. Until
    then, each new version asks once ("Always Allow"), which is the
    accepted trade-off.
  - Moving the Google OAuth consent screen out of "Testing", where
    refresh tokens expire after 7 days and only listed test users can
    sign in. That also needs Google's verification of the app.
