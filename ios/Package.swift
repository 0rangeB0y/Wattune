// swift-tools-version: 5.9
import PackageDescription

// Pure protocol tests can run on a Mac independently of app signing.
let package = Package(
    name: "WattuneWire",
    platforms: [.macOS(.v12), .iOS(.v16)],
    products: [.library(name: "WattuneWire", targets: ["WattuneWire"])],
    targets: [
        .target(name: "WattuneWire", path: "Wattune",
                exclude: ["PhoneJournal.swift", "PhoneLogger.swift", "WattuneApp.swift", "Info.plist", "DriveSync.swift", "DashboardView.swift", "RecordingLibraryView.swift", "FaultsView.swift"], sources: ["BLEPacket.swift", "DriveUploadRules.swift", "RecordingCatalog.swift", "FaultReport.swift"]),
        .testTarget(name: "WattuneWireTests", dependencies: ["WattuneWire"], path: "WireTests")
    ]
)
