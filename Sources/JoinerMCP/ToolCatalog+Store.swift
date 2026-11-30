import Foundation
import JoinerProtocol

// Store files, pre-flight, uploads and the TestFlight pipeline.
extension ToolCatalog {
    private static let storeProject = str("project", "Project root folder. Omit to use the session's project.")
    private static let appPath = str("appPath", "The built .app (the App path xcode_build reports). Turns on the privacy manifest check.")
    private static let storeApp = str("appId", "App Store Connect app id from asc_apps. Remembered in .joiner/store/config.json.")

    static let storeStudio: [ToolDefinition] = [
        makeTool("store_captions_write", "Save captions", .appStore,
             "Saves the marketing captions for one locale, in shot order, to .joiner/store/captions.json. The Store screen shows them. Pass an empty list to remove the locale. Local file only.",
             [strs("captions", "One caption per screenshot, in order.", req: true), str("locale", "Locale such as en-US. Default is the project's primary locale."), storeProject],
             .idempotentMutating, timeout: 30),
        makeTool("store_listing_write", "Save listing draft", .appStore,
             "Saves listing text for one locale to .joiner/store/listing.json (a local draft, not the live listing) and lints it. Fields you leave out keep their value. Upload it with store_upload.",
             [str("locale", "Locale such as en-US. Default is the project's primary locale."), str("name", "App name (30)."), str("subtitle", "Subtitle (30)."),
              str("keywords", "Comma-separated keywords (100 bytes)."), str("promotionalText", "Promotional text (170)."),
              str("description", "Description (4000)."), str("whatsNew", "What's new (4000)."), storeProject],
             .idempotentMutating, timeout: 30),
        makeTool("store_import", "Import live listing", .appStore,
             "Downloads what is live on the App Store into .joiner/store: listing text for every locale into listing.json and every screenshot set into <locale>/<class>/NN.png, replacing those folders' PNGs. Reads App Store Connect; writes local files only. Finds the app from config.json, the plan's bundle id or the Xcode project's bundle id, or pass appId.",
             [storeApp, storeProject],
             .idempotentMutating, timeout: 600),
        makeTool("store_preflight", "Pre-flight store upload", .appStore,
             "Checks .joiner/store before an upload: screenshot sizes and alpha, counts per display type (max 10), required iPhone and iPad sets per locale, and listing lint errors. With appPath it also checks the built app's privacy manifests. Local only; store_upload runs it again.",
             [bool("ipad", "True when the app runs on iPad, so an iPad 13\" set is required. Default: only if iPad shots exist."), storeProject, appPath],
             .readOnlyTool, timeout: 60),
        makeTool("store_upload", "Upload store listing", .appStore,
             "Uploads .joiner/store listing text and screenshots to the editable App Store version (platform ios) or to Google Play (platform android, needs a service account in Settings). Replaces existing screenshots in each set. Runs store_preflight first and stops on errors. Requires confirm true.",
             [str("platform", "ios (default) or android.", oneOf: ["ios", "android"]), storeApp, str("package", "Android application id (Play)."),
              strs("locales", "Only these locales. Default: all."), bool("metadata", "Upload text. Default true."), bool("screenshots", "Upload screenshots. Default true."),
              bool("ipad", "See store_preflight."), appPath, bool("confirm", "Must be true.", req: true), storeProject],
             .destructiveTool, timeout: 1200),
        makeTool("testflight_ship", "Ship to TestFlight", .appStore,
             "Archives the scheme (Release), exports an app-store-connect .ipa, uploads it through the App Store Connect API, waits for processing, sets What to Test, answers export compliance and adds the build to the beta groups. Archive and export run under the build lock. Takes 15 to 60 minutes. With wait false it returns after the upload; continue with testflight_wait. Requires confirm true. If the lock is busy it returns queued with a waitId and keeps your place; when you get the slot message, call again with the same arguments and that waitId. Don't call again or check system_status before then.",
             [str("scheme", "Scheme from xcode_schemes. Remembered in config.json."), storeApp, strs("groups", "Beta group names. Default: config.json betaGroups."),
              str("whatToTest", "What to Test text."), str("configuration", "Default Release."), str("teamID", "Apple team id for signing."),
              bool("internalOnly", "TestFlight internal testing only."), bool("wait", "Wait for processing and distribute. Default true."),
              int("timeoutMinutes", "Longest wait for processing. Default 90."),
              str("ipaPath", "Upload this .ipa instead of archiving (then pass shortVersion and buildVersion)."),
              str("shortVersion", "With ipaPath: marketing version."), str("buildVersion", "With ipaPath: build number."),
              str("project", "Path to the .xcodeproj or .xcworkspace. Omit to auto-detect."), str("root", "Project root folder. Omit to use the session's project."),
              bool("confirm", "Must be true.", req: true), ToolCatalog.waitId],
             .mutating, timeout: 7200),
        makeTool("testflight_wait", "Wait for build processing", .appStore,
             "Waits for an uploaded build to finish processing (checks every 20 s up to 5 min, never faster), then distributes it like testflight_ship. Use after testflight_ship with wait false, or after any upload.",
             [storeApp, str("buildVersion", "Build number (CFBundleVersion).", req: true), str("shortVersion", "Marketing version.", req: true),
              str("uploadId", "Upload id returned by testflight_ship."), strs("groups", "Beta group names. Default: config.json betaGroups."),
              str("whatToTest", "What to Test text."), int("timeoutMinutes", "Default 90."), str("root", "Project root folder. Omit to use the session's project.")],
             .idempotentMutating, timeout: 7200),
    ]
}
