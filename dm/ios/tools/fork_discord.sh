# fork: discord. Sourced by build_ipa.sh (two lines marked "fork: discord"), with the phase as its argument; docs/fork-discord.md.
# Does nothing unless both are set (the build is then upstream's):
#   DM_DISCORD_SDK     the unpacked Discord Social SDK (include/, lib/release/discord_partner_sdk.xcframework), outside the repository
#   DM_DISCORD_APP_ID  the Discord application's ID (developer portal), the same for every game
# prepare (after Gen/Info.plist and Gen/dm.xcconfig are made): the app ID and Discord's login return scheme in Info.plist, the SDK's header and framework in the build settings,
#   and the launcher's "Discord activity" toggle (DM_DISCORD) appended to this build's launcher.json, so upstream's dm/games/settings.tsv is not edited
# embed (after xcodebuild): the SDK's framework copied into the app's Frameworks/ (a dynamic framework; the sideloading tool signs it with the app)
# Runs inside build_ipa.sh (set -u, cwd dm/ios; t, die, DM, LJ, APP from there)

fd_phase=${1:-}
if [ -z "${DM_DISCORD_SDK:-}" ] || [ -z "${DM_DISCORD_APP_ID:-}" ]; then
  [ "$fd_phase" != prepare ] || { [ -z "${DM_DISCORD_SDK:-}${DM_DISCORD_APP_ID:-}" ] || t "Discord activity: off (set both DM_DISCORD_SDK and DM_DISCORD_APP_ID)"; }
else
  fd_fw=$DM_DISCORD_SDK/lib/release/discord_partner_sdk.xcframework/ios-arm64/discord_partner_sdk.framework
  case "$fd_phase" in
    prepare)
      case "$DM_DISCORD_APP_ID" in '' | *[!0-9]*) die "DM_DISCORD_APP_ID is not a Discord application ID (digits only): $DM_DISCORD_APP_ID";; esac
      [ -f "$DM_DISCORD_SDK/include/discordpp.h" ] || die "no include/discordpp.h in DM_DISCORD_SDK=$DM_DISCORD_SDK"
      [ -d "$fd_fw" ] || die "no iOS framework at $fd_fw"
      plutil -replace DMDiscordAppID -string "$DM_DISCORD_APP_ID" -- Gen/Info.plist || die "DMDiscordAppID"
      # The SDK's login (AuthenticationServices) returns to discord-<ID>:/authorize/callback, the redirect registered on the application's OAuth2 page.
      # Upstream's Info.plist has no URL types; if it gets some, they are merged here rather than replaced
      fd_types=$(plutil -extract CFBundleURLTypes json -o - Gen/Info.plist 2> /dev/null || echo '[]')
      fd_types=$(FD_T="$fd_types" FD_ID="$DM_DISCORD_APP_ID" "${DM_PYTHON:-python3}" -c 'import json, os
t = [x for x in json.loads(os.environ["FD_T"]) if x.get("CFBundleURLName") != "discord"]
t.append({"CFBundleURLName": "discord", "CFBundleURLSchemes": ["discord-" + os.environ["FD_ID"]]})
print(json.dumps(t))') || die "Discord URL type"
      plutil -replace CFBundleURLTypes -json "$fd_types" -- Gen/Info.plist || die "CFBundleURLTypes"
      # The module is Objective-C++ and the SDK's header needs C++20; only DiscordPresence.mm includes it (DM_DISCORD_SDK_BUILD)
      {
        # -std in the flags, not CLANG_CXX_LANGUAGE_STANDARD: xcodegen's project-level gnu++14 overrides this file's value; a later -std on the command line wins
        echo "OTHER_CPLUSPLUSFLAGS = \$(OTHER_CFLAGS) -std=gnu++20 -DDM_DISCORD_SDK_BUILD=1 -I\"$DM_DISCORD_SDK/include\""
        echo "FRAMEWORK_SEARCH_PATHS = \$(inherited) \"$(dirname "$fd_fw")\""
        echo "LD_RUNPATH_SEARCH_PATHS = /usr/lib/swift \$(inherited) @executable_path/Frameworks"   # the framework loads @rpath/libswiftCoreMedia.dylib, which iOS has in /usr/lib/swift
      } >> Gen/dm.xcconfig || die "Discord build settings"
      # Gen/dm.xcconfig has one OTHER_LDFLAGS line (build_ipa.sh); a second assignment would replace it, so the framework goes on the end of that one
      grep -q '^OTHER_LDFLAGS = ' Gen/dm.xcconfig || die "no OTHER_LDFLAGS line in Gen/dm.xcconfig"
      sed -i '' '/^OTHER_LDFLAGS = /s/$/ -framework discord_partner_sdk/' Gen/dm.xcconfig || die "Discord link flag"
      [ -n "${LJ:-}" ] && [ -f "$LJ" ] || die "no launcher.json to add the Discord toggle to"
      FD_LJ="$LJ" "${DM_PYTHON:-python3}" -c 'import json, os
p = os.environ["FD_LJ"]; d = json.load(open(p, encoding="utf-8"))
d["settings"] = [s for s in d["settings"] if s.get("env") != "DM_DISCORD"]
d["settings"].append({"env": "DM_DISCORD", "kind": "toggle", "section": "Game", "label": "Discord activity",
  "note": "Shows the game you are playing on your Discord profile. The first time, Discord asks you to allow it. Off forgets the link.",
  "default": "0", "on": "1", "off": "0"})
open(p, "w", encoding="utf-8").write(json.dumps(d, indent=1, ensure_ascii=False) + "\n")' || die "Discord toggle in launcher.json"
      t "Discord activity: application $DM_DISCORD_APP_ID, SDK $DM_DISCORD_SDK (toggle on the launch page, off by default)"
      ;;
    embed)
      [ -n "${APP:-}" ] && [ -d "$APP" ] || die "no built app to embed the Discord framework in"
      mkdir -p "$APP/Frameworks" && rm -rf "$APP/Frameworks/discord_partner_sdk.framework" && cp -R "$fd_fw" "$APP/Frameworks/" || die "copy the Discord framework"
      rm -rf "$APP/Frameworks/discord_partner_sdk.framework/Headers" "$APP/Frameworks/discord_partner_sdk.framework/Modules"   # build-time only
      t "Discord framework: $APP/Frameworks/discord_partner_sdk.framework"
      ;;
    *) die "fork_discord.sh: unknown phase '$fd_phase' (prepare or embed)";;
  esac
fi
