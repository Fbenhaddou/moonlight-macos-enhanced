# Developing next to the installed app

Debug builds are **MoonlightDev** (`MoonlightDev.app`), a separate app from the Moonlight Enhanced you use every day:

| | Installed (Release) | Xcode Debug build |
|---|---|---|
| Bundle id | `std.skyhua.MoonlightMacEnhanced` | `std.skyhua.MoonlightMacEnhanced.dev` |
| App / name in Dock | MoonlightEnhanced.app | MoonlightDev.app |
| Hosts, pairing identity, icons | `~/Library/Application Support/Moonlight` | `~/Library/Application Support/Moonlight Dev` |
| Logs | `~/Library/Logs/Moonlight` | `~/Library/Logs/Moonlight Dev` |
| Settings (UserDefaults) | its own domain | its own domain |
| Sparkle updates | on | off (no public key) |
| AWDL helper label | `…MoonlightMacEnhanced.AwdlPrivilegedHelper` | `…MoonlightMacEnhanced.dev.AwdlPrivilegedHelper` |

Both can run at the same time. Pair MoonlightDev with your PC once; it has its own client certificate.
Neither app offers to remove the other's AWDL helper.

## Day to day

1. Keep the clone outside iCloud (for example `~/Developer/moonlight-macos-enhanced`).
2. Open `Moonlight.xcodeproj`, pick the **Moonlight for macOS** scheme and press **Cmd-R**.
3. After `git pull`, Cmd-R again; only changed files rebuild.

The data folder comes from the `ML_APP_DATA_FOLDER` build setting through the Info.plist key
`MLAppDataFolderName` (`MLAppDataFolderName()` in `Logger.h`). The privileged AWDL helper and the File Provider
extension need a real signing team (Xcode > Settings > Accounts); an ad-hoc build runs without them.
