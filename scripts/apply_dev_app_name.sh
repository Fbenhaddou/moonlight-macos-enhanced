#!/bin/zsh
# Debug builds ("MoonlightDev") must not look like the installed app. The localized InfoPlist.strings set
# CFBundleName/CFBundleDisplayName to "Moonlight Enhanced" and win over Info.plist, so in the built bundle
# replace them with ML_LOCALIZED_APP_NAME_OVERRIDE. Release leaves that setting empty and nothing changes.
set -euo pipefail

name="${ML_LOCALIZED_APP_NAME_OVERRIDE:-}"
if [[ -z "$name" ]]; then
  exit 0
fi

resources="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
for strings in "$resources"/*.lproj/InfoPlist.strings(N); do
  # The copied .strings are UTF-16 text (OpenStep), which plutil cannot write back; make them binary first.
  /usr/bin/plutil -convert binary1 "$strings"
  /usr/bin/plutil -replace CFBundleDisplayName -string "$name" "$strings"
  /usr/bin/plutil -replace CFBundleName -string "$name" "$strings"
done
