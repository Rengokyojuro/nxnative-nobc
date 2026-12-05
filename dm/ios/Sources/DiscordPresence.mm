// fork: discord. Discord activity ("Playing <the Discord application> · <the game> · on iPhone") through the Discord Social SDK. Fork-only: docs/fork-discord.md.
// The SDK is not in the repository: dm/ios/tools/fork_discord.sh adds its headers, links its framework and sets DMDiscordAppID when DM_DISCORD_SDK and DM_DISCORD_APP_ID are set at
// build time. Without them this file compiles to the empty hook below, and the app is the same as upstream's.
// The launcher's "Discord activity" toggle sets DM_DISCORD (1 on, 0 off) before Play; front_ios.m startGame calls dm_discord_game_started().
#import <Foundation/Foundation.h>

extern "C" void dm_discord_game_started(void);

#if defined(DM_DISCORD_SDK_BUILD) && __has_include("discordpp.h")   // fork_discord.sh defines it with the SDK's header path
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#define DISCORDPP_IMPLEMENTATION
#include "discordpp.h"
#include <memory>
#include <string>

extern "C" __attribute__((format(printf, 1, 2))) void dm_log(const char *fmt, ...);
#define DLOG(...) dm_log("[dm] [discord] " __VA_ARGS__)

// The login (an access token, which expires, and a refresh token, which does not) is kept in the app's Keychain, so it survives reinstalls of the same build and stays out of
// the Documents folder the Files app shows. Turning the toggle off deletes it: turning it on again links the account again
static NSString *const kService = @"nxnative.discord";
static NSString *const kDeclined = @"discord.declined";   // UserDefaults key of an earlier build (a cancelled login was not asked again); removed at start

static NSDictionary *kc_query(void) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword, (__bridge id)kSecAttrService: kService, (__bridge id)kSecAttrAccount: @"token"};
}
static NSDictionary *kc_load(void) {
    NSMutableDictionary *q = [kc_query() mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES; q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:(__bridge_transfer NSData *)data options:0 error:nil];
    return [d isKindOfClass:NSDictionary.class] ? d : nil;
}
static void kc_delete(void) { SecItemDelete((__bridge CFDictionaryRef)kc_query()); }
static void kc_save(const std::string &access, const std::string &refresh, int32_t expires_in) {
    NSDictionary *d = @{@"access": @(access.c_str()), @"refresh": @(refresh.c_str()), @"expires": @(NSDate.date.timeIntervalSince1970 + expires_in)};
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    kc_delete();
    NSMutableDictionary *q = [kc_query() mutableCopy];
    q[(__bridge id)kSecValueData] = data; q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    if (st != errSecSuccess) DLOG("[RED] the login could not be saved in the Keychain (OSStatus %d): Discord will ask again next time", (int)st);
}

static std::shared_ptr<discordpp::Client> g_client;
static uint64_t g_app, g_start_ms;
static NSString *g_game, *g_image;
static NSTimer *g_pump;
static bool g_ready, g_background;

static void set_activity(void) {
    if (!g_client || !g_ready || g_background) return;
    discordpp::Activity a;
    a.SetType(discordpp::ActivityTypes::Playing);
    a.SetDetails(std::string(g_game.UTF8String));
    a.SetState(std::string("on iPhone"));
    discordpp::ActivityTimestamps t; t.SetStart(g_start_ms); a.SetTimestamps(t);
    discordpp::ActivityAssets as; as.SetLargeImage(std::string(g_image.UTF8String)); as.SetLargeText(std::string(g_game.UTF8String)); a.SetAssets(as);
    g_client->UpdateRichPresence(std::move(a), [](discordpp::ClientResult r) {
        if (r.Successful()) DLOG("activity set: %s", g_game.UTF8String);
        else DLOG("[RED] the activity was not set: %s", r.ToString().c_str());
    });
}

// A token in hand: give it to the client and connect; the activity is set once the client is ready
static void connect_with(const std::string &access) {
    g_client->UpdateToken(discordpp::AuthorizationTokenType::Bearer, access, [](discordpp::ClientResult r) {
        if (!r.Successful()) { DLOG("[RED] the saved login was refused: %s", r.ToString().c_str()); return; }
        g_client->Connect();
    });
}

static void token_result(discordpp::ClientResult r, std::string access, std::string refresh, discordpp::AuthorizationTokenType, int32_t expires_in, std::string) {
    if (!r.Successful()) { DLOG("[RED] the Discord login failed: %s", r.ToString().c_str()); kc_delete(); return; }
    kc_save(access, refresh, expires_in);
    DLOG("linked; the login expires in %d s and is refreshed before that", (int)expires_in);
    connect_with(access);
}

// No saved login: Discord's login page (the Discord app when it is installed, else a browser sheet), then the code is exchanged for a token on the phone (a Public Client app)
static void link_account(void) {
    auto verifier = g_client->CreateAuthorizationCodeVerifier();
    discordpp::AuthorizationArgs args;
    args.SetClientId(g_app);
    args.SetScopes(discordpp::Client::GetDefaultPresenceScopes());
    args.SetCodeChallenge(verifier.Challenge());
    DLOG("asking Discord to link this game (once)");
    g_client->Authorize(args, [verifier](discordpp::ClientResult r, std::string code, std::string redirect) {
        if (!r.Successful()) { DLOG("not linked: %s (asked again at the next start while the toggle is on)", r.ToString().c_str()); return; }
        g_client->GetToken(g_app, code, verifier.Verifier(), redirect, token_result);
    });
}

static void on_background(BOOL bg) {
    if (!g_client) return;
    g_background = bg;
    if (!bg) { set_activity(); return; }
    // The activity goes when the game leaves the screen. iOS suspends the app soon after, so the clear gets a few seconds of background time to reach Discord
    g_client->ClearRichPresence();
    __block UIBackgroundTaskIdentifier task = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"discord" expirationHandler:^{
        [UIApplication.sharedApplication endBackgroundTask:task]; task = UIBackgroundTaskInvalid;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        discordpp::RunCallbacks();
        if (task != UIBackgroundTaskInvalid) { [UIApplication.sharedApplication endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
    });
}

extern "C" void dm_discord_game_started(void) {
    const char *on = getenv("DM_DISCORD");
    if (!on || strcmp(on, "1")) {   // off: forget the login, so turning it on again links afresh
        if (kc_load()) DLOG("off: the Discord login is forgotten");
        kc_delete();
        return;
    }
    if (g_client) return;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kDeclined];   // the toggle is the player's choice: with it on, an unlinked game asks at every start
    NSString *app = [NSBundle.mainBundle objectForInfoDictionaryKey:@"DMDiscordAppID"];
    g_app = strtoull(app.UTF8String ?: "", NULL, 10);
    if (!g_app) { DLOG("[RED] on, but this build has no Discord application ID (DMDiscordAppID)"); return; }
    g_game = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"a game";
    g_start_ms = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000);
    // The picture: the art asset whose key is the game's title ID in lower case (Rich Presence → Art Assets, uploaded once per game); a game without one shows no picture
    g_image = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"DMTitleID"] lowercaseString] ?: @"logo";

    g_client = std::make_shared<discordpp::Client>();
    g_client->SetApplicationId(g_app);
    g_client->AddLogCallback([](std::string msg, discordpp::LoggingSeverity) { DLOG("sdk: %s", msg.c_str()); }, discordpp::LoggingSeverity::Warning);
    g_client->SetStatusChangedCallback([](discordpp::Client::Status s, discordpp::Client::Error e, int32_t detail) {
        DLOG("status %s%s%s (%d)", discordpp::Client::StatusToString(s).c_str(), e != discordpp::Client::Error::None ? ", error " : "",
             e != discordpp::Client::Error::None ? discordpp::Client::ErrorToString(e).c_str() : "", (int)detail);
        g_ready = s == discordpp::Client::Status::Ready;
        if (g_ready) set_activity();
    });
    // The SDK's callbacks run on the thread that calls RunCallbacks: the main thread, where everything here runs
    g_pump = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) { discordpp::RunCallbacks(); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { if ([n.object isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)n.object).session.role == UIWindowSceneSessionRoleApplication) on_background(YES); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { if ([n.object isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)n.object).session.role == UIWindowSceneSessionRoleApplication) on_background(NO); }];

    NSDictionary *saved = kc_load();
    if (!saved) { link_account(); return; }
    std::string access = [saved[@"access"] UTF8String] ?: "", refresh = [saved[@"refresh"] UTF8String] ?: "";
    if ([saved[@"expires"] doubleValue] - NSDate.date.timeIntervalSince1970 > 24 * 3600) { DLOG("using the saved login"); connect_with(access); return; }
    DLOG("refreshing the saved login");   // within a day of expiry, or past it: the SDK's advice is to refresh then
    g_client->RefreshToken(g_app, refresh, [](discordpp::ClientResult r, std::string a, std::string rf, discordpp::AuthorizationTokenType t, int32_t e, std::string sc) {
        if (r.Successful()) { token_result(r, a, rf, t, e, sc); return; }
        DLOG("the saved login could not be refreshed (%s): linking again", r.ToString().c_str());
        kc_delete(); link_account();
    });
}

#else
extern "C" void dm_discord_game_started(void) {}   // built without the Discord Social SDK (no DM_DISCORD_SDK / DM_DISCORD_APP_ID): nothing to do
#endif
