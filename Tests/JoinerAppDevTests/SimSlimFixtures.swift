import Foundation

// Real `simslim --json` output captured on this Mac (simslim 0.14.0, iOS 27.1 iPhone Duo, Nov 14 2026).
// Long label lists are trimmed; field names and shapes are as printed.
enum SimSlimFixtures {
    /// `simslim profiles --json`, six of the sixteen categories.
    static let profiles = #"""
[
  {
    "id": "widgets",
    "name": "Widgets & Wallpaper",
    "description": "Home and lock screen posters, widgets, and Live Activities.",
    "downside": "Home and Lock Screen widgets, wallpaper posters, and Live Activities stop updating.",
    "approxMemoryMB": 675,
    "labels": [
      "com.apple.PosterBoard",
      "com.apple.chronod",
      "com.apple.liveactivitiesd",
      "com.apple.navd"
    ],
    "serviceDescriptions": {
      "com.apple.PosterBoard": "Renders Home and Lock Screen wallpaper scenes.",
      "com.apple.chronod": "Refreshes widgets and complications on schedule.",
      "com.apple.liveactivitiesd": "Updates Live Activities and Dynamic Island content.",
      "com.apple.navd": "Coordinates background navigation state."
    }
  },
  {
    "id": "icloud",
    "name": "iCloud & Apple Account",
    "description": "iCloud sync, Apple Account, keychain, and backup services.",
    "downside": "iCloud sync, Apple Account, Keychain, and backup workflows will not work.",
    "approxMemoryMB": 100,
    "labels": [
      "com.apple.appleaccountd",
      "com.apple.appleaccounttransparencyd",
      "com.apple.appleidsetupd",
      "com.apple.akd",
      "com.apple.amsaccountsd",
      "com.apple.amsengagementd",
      "com.apple.amsondevicestoraged",
      "com.apple.cloudd",
      "com.apple.cloudphotod",
      "com.apple.ckdiscretionaryd",
      "com.apple.cloudsettingssyncagent",
      "com.apple.bird",
      "com.apple.syncdefaultsd",
      "com.apple.cdpd",
      "com.apple.sosd",
      "com.apple.SecureBackupDaemon",
      "com.apple.TrustedPeersHelper",
      "com.apple.protectedcloudstorage.protectedcloudkeysyncing",
      "com.apple.icloudmailagent",
      "com.apple.icloudsubscriptionoptimizerd",
      "com.apple.communicationtrustd"
    ]
  },
  {
    "id": "store",
    "name": "App Store, Push & Media",
    "description": "App Store, push notification, StoreKit, and media services.",
    "downside": "Remote push notifications and StoreKit or App Store testing will not work.",
    "approxMemoryMB": 80,
    "labels": [
      "com.apple.appstored",
      "com.apple.appstorecomponentsd",
      "com.apple.apsd",
      "com.apple.itunescloudd",
      "com.apple.itunesstored",
      "com.apple.storekitd",
      "com.apple.amsaccountsd",
      "com.apple.amsengagementd",
      "com.apple.amsondevicestoraged",
      "com.apple.passd",
      "com.apple.financed",
      "com.apple.videosubscriptionsd",
      "com.apple.assetsubscriptiond",
      "com.apple.musicd"
    ]
  },
  {
    "id": "web",
    "name": "Safari Sync & Web Services",
    "description": "Safari sync, web push, privacy, and universal-link services.",
    "downside": "Universal links and Safari sync or background web services will not work.",
    "approxMemoryMB": 50,
    "labels": [
      "com.apple.SafariBookmarksSyncAgent",
      "com.apple.Safari.History",
      "com.apple.Safari.passwordbreachd",
      "com.apple.Safari.SafeBrowsing.Service",
      "com.apple.safarifetcherd",
      "com.apple.WebBookmarks.webbookmarksd",
      "com.apple.webkit.adattributiond",
      "com.apple.webkit.webpushd",
      "com.apple.webprivacyd",
      "com.apple.swcd"
    ]
  },
  {
    "id": "health",
    "name": "Health, Home & Fitness",
    "description": "HealthKit, HomeKit, and Fitness services.",
    "downside": "HealthKit, HomeKit, and Fitness integrations will not work.",
    "approxMemoryMB": 135,
    "labels": [
      "com.apple.healthd",
      "com.apple.healthappd",
      "com.apple.healthcontentd",
      "com.apple.healtheventsd",
      "com.apple.healthrecordsd",
      "com.apple.finhealthd",
      "com.apple.homed",
      "com.apple.homeeventsd",
      "com.apple.fitcore",
      "com.apple.fitcore.session",
      "com.apple.fitnesscoachingd",
      "com.apple.fitnessintelligenced",
      "com.apple.activityawardsd",
      "com.apple.activitysharingd"
    ]
  },
  {
    "id": "other",
    "name": "Other Background Services",
    "description": "Wallet, App Clips, business services, assets, and miscellaneous background daemons.",
    "downside": "Wallet, App Clips, accessibility asset downloads, merchant, business, and miscellaneous background services are unavailable.",
    "approxMemoryMB": 225,
    "labels": [
      "com.apple.financed",
      "com.apple.passd",
      "com.apple.merchantd",
      "com.apple.coreidvd",
      "com.apple.businessservicesd",
      "com.apple.deviceaccessd",
      "com.apple.replicatord",
      "com.apple.linkd",
      "com.apple.ind",
      "com.apple.storagedatad",
      "com.apple.StatusKitAgent",
      "com.apple.countryd",
      "com.apple.mobileassetd",
      "com.apple.managedconfiguration.passcodenagd",
      "com.apple.accessibility.axassetsd",
      "com.apple.ClipServices.clipserviced"
    ]
  }
]
"""#

    /// `simslim doctor --list --json`, eight of the 27 features.
    static let doctorList = #"""
[
  {
    "id": "push",
    "name": "Push notifications",
    "labels": [
      "com.apple.apsd"
    ]
  },
  {
    "id": "storekit",
    "name": "StoreKit / in-app purchase",
    "labels": [
      "com.apple.storekitd",
      "com.apple.itunesstored",
      "com.apple.amsaccountsd",
      "com.apple.amsengagementd",
      "com.apple.amsondevicestoraged",
      "com.apple.passd",
      "com.apple.financed"
    ]
  },
  {
    "id": "universal-links",
    "name": "Universal links / associated domains",
    "labels": [
      "com.apple.swcd"
    ]
  },
  {
    "id": "icloud",
    "name": "iCloud sync",
    "labels": [
      "com.apple.cloudd"
    ]
  },
  {
    "id": "health",
    "name": "HealthKit",
    "labels": [
      "com.apple.healthd"
    ]
  },
  {
    "id": "homekit",
    "name": "HomeKit",
    "labels": [
      "com.apple.homed"
    ]
  },
  {
    "id": "widgets",
    "name": "Widgets & Live Activities",
    "labels": [
      "com.apple.chronod",
      "com.apple.liveactivitiesd",
      "com.apple.navd"
    ]
  },
  {
    "id": "wallet",
    "name": "Wallet & passes",
    "labels": [
      "com.apple.passd"
    ]
  }
]
"""#

    /// `simslim list --booted --json` with the spare slim and an agent's stock simulator booted.
    static let listBooted = #"""
[
  {
    "udid": "132E0000-0000-4000-8000-000000000002",
    "name": "iPhone Duo",
    "state": "Booted",
    "platform": "iOS",
    "osVersion": "27.1",
    "set": "default",
    "managedDisabled": 173,
    "managedTotal": 173,
    "memory": {
      "processes": 77,
      "bytes": 791698432,
      "cpu": 0.4
    }
  },
  {
    "udid": "14AA0000-0000-4000-8000-000000000003",
    "name": "iPhone 18 Pro",
    "state": "Booted",
    "platform": "iOS",
    "osVersion": "27.0",
    "set": "default",
    "managedDisabled": 0,
    "managedTotal": 173,
    "memory": {
      "processes": 210,
      "bytes": 2475783168,
      "cpu": 0.5
    }
  }
]
"""#

    /// `simslim status <udid> --json` on the slim spare.
    static let statusSlim = #"""
{
  "managedDisabled": 173,
  "managedTotal": 173,
  "booted": true,
  "persistent": true,
  "verdict": "slim"
}
"""#

    /// `simslim status <udid> --json` on the stock spare.
    static let statusStock = #"""
{
  "managedDisabled": 0,
  "managedTotal": 173,
  "booted": true,
  "persistent": true,
  "verdict": "stock"
}
"""#

    /// `simslim status <udid> --json --dropped` after `enable store` (label lists trimmed to two).
    static let statusPartial = #"""
{
  "managedDisabled": 159,
  "managedTotal": 173,
  "booted": true,
  "persistent": true,
  "verdict": "partially slim",
  "dropped": [
    {
      "id": "widgets",
      "name": "Widgets & Wallpaper",
      "downside": "Home and Lock Screen widgets, wallpaper ",
      "labels": [
        "com.apple.PosterBoard",
        "com.apple.chronod"
      ]
    },
    {
      "id": "siri",
      "name": "Siri & Intelligence",
      "downside": "Siri, speech features, and Apple Intelli",
      "labels": [
        "com.apple.assistant_cdmd",
        "com.apple.assistant_service"
      ]
    },
    {
      "id": "search",
      "name": "Spotlight & Search",
      "downside": "Spotlight and Settings search return no ",
      "labels": [
        "com.apple.corespotlightservice",
        "com.apple.searchd"
      ]
    },
    {
      "id": "icloud",
      "name": "iCloud & Apple Account",
      "downside": "iCloud sync, Apple Account, Keychain, an",
      "labels": [
        "com.apple.SecureBackupDaemon",
        "com.apple.TrustedPeersHelper"
      ]
    },
    {
      "id": "pim",
      "name": "Mail, Calendar & Contacts",
      "downside": "Contacts, Calendar, Reminders, and Mail-",
      "labels": [
        "com.apple.calaccessd",
        "com.apple.contacts.postersyncd"
      ]
    },
    {
      "id": "web",
      "name": "Safari Sync & Web Services",
      "downside": "Universal links and Safari sync or backg",
      "labels": [
        "com.apple.Safari.History",
        "com.apple.Safari.SafeBrowsing.Service"
      ]
    },
    {
      "id": "family",
      "name": "Family & Screen Time",
      "downside": "Family Sharing, Screen Time, and usage t",
      "labels": [
        "com.apple.FamilyControlsAgent",
        "com.apple.ScreenTimeAgent"
      ]
    },
    {
      "id": "health",
      "name": "Health, Home & Fitness",
      "downside": "HealthKit, HomeKit, and Fitness integrat",
      "labels": [
        "com.apple.activityawardsd",
        "com.apple.activitysharingd"
      ]
    },
    {
      "id": "photos",
      "name": "Photos & Media Analysis",
      "downside": "Photo picker, Photos-library workflows, ",
      "labels": [
        "com.apple.assetsd",
        "com.apple.assetsd.nebulad"
      ]
    },
    {
      "id": "apps",
      "name": "News, Weather, Maps & Games",
      "downside": "News, Weather, Maps background data, and",
      "labels": [
        "com.apple.GameController.gamecontrollerd",
        "com.apple.MapKit.SnapshotService"
      ]
    },
    {
      "id": "messaging",
      "name": "Messaging & FaceTime",
      "downside": "iMessage, FaceTime, and related identity",
      "labels": [
        "com.apple.facetimemessagestored",
        "com.apple.identityservicesd"
      ]
    },
    {
      "id": "connectivity",
      "name": "Sharing & Device Connectivity",
      "downside": "AirDrop, Continuity, CarPlay, Watch, and",
      "labels": [
        "com.apple.announced",
        "com.apple.avatarsd"
      ]
    },
    {
      "id": "telemetry",
      "name": "Ads, Diagnostics & Telemetry",
      "downside": "DeviceCheck plus analytics, diagnostics,",
      "labels": [
        "com.apple.ap.adprivacyd",
        "com.apple.ap.promotedcontentd"
      ]
    },
    {
      "id": "mdm",
      "name": "Device Management",
      "downside": "Declarative device management, and MDM o",
      "labels": [
        "com.apple.RemoteManagementAgent",
        "com.apple.managedassetsd"
      ]
    },
    {
      "id": "other",
      "name": "Other Background Services",
      "downside": "Wallet, App Clips, accessibility asset d",
      "labels": [
        "com.apple.ClipServices.clipserviced",
        "com.apple.StatusKitAgent"
      ]
    }
  ]
}
"""#

    /// `simslim measure <udid> --json`, slim.
    static let measureSlim = #"""
{
  "processes": 77,
  "bytes": 791911424,
  "cpu": 0.9
}
"""#

    /// `simslim measure <udid> --json`, stock 90 s after boot.
    static let measureStock = #"""
{
  "processes": 268,
  "bytes": 3372196864,
  "cpu": 227.79999999999995
}
"""#

    /// `simslim doctor <udid> --requires push,storekit,universal-links,widgets --json` on the slim spare (exit 1).
    static let doctorSlim = #"""
{
  "udid": "132E0000-0000-4000-8000-000000000002",
  "ok": false,
  "features": [
    {
      "id": "push",
      "name": "Push notifications",
      "ok": false,
      "disabled": [
        "com.apple.apsd"
      ]
    },
    {
      "id": "storekit",
      "name": "StoreKit / in-app purchase",
      "ok": false,
      "disabled": [
        "com.apple.storekitd",
        "com.apple.itunesstored",
        "com.apple.amsaccountsd",
        "com.apple.amsengagementd",
        "com.apple.amsondevicestoraged",
        "com.apple.passd",
        "com.apple.financed"
      ]
    },
    {
      "id": "universal-links",
      "name": "Universal links / associated domains",
      "ok": false,
      "disabled": [
        "com.apple.swcd"
      ]
    },
    {
      "id": "widgets",
      "name": "Widgets \u0026 Live Activities",
      "ok": false,
      "disabled": [
        "com.apple.chronod",
        "com.apple.liveactivitiesd",
        "com.apple.navd"
      ]
    }
  ]
}
"""#

    /// `simslim enable <udid> store --json`.
    static let enableStore = #"""
{
  "action": "enable",
  "udid": "132E0000-0000-4000-8000-000000000002",
  "live": true,
  "labels": [
    "com.apple.amsaccountsd",
    "com.apple.amsengagementd",
    "com.apple.amsondevicestoraged",
    "com.apple.appstorecomponentsd",
    "com.apple.appstored",
    "com.apple.apsd",
    "com.apple.assetsubscriptiond",
    "com.apple.financed",
    "com.apple.itunescloudd",
    "com.apple.itunesstored",
    "com.apple.musicd",
    "com.apple.passd",
    "com.apple.storekitd",
    "com.apple.videosubscriptionsd"
  ]
}
"""#

}
