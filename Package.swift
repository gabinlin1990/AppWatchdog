// swift-tools-version: 6.0
import PackageDescription

// AppWatchdog：进程守护（主进程异常退出后自动恢复）的公共 SwiftPM 包。
// 零第三方依赖：只用系统框架（Foundation / Combine / ServiceManagement / Darwin / os）。
// 不含任何界面、本地化文案或应用特定常量——全部由宿主注入 WatchdogConfiguration。
let package = Package(
    name: "AppWatchdog",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AppWatchdog", targets: ["AppWatchdog"]),
    ],
    targets: [
        .target(
            name: "AppWatchdog",
            path: "Sources/AppWatchdog"
        ),
        .testTarget(
            name: "AppWatchdogTests",
            dependencies: ["AppWatchdog"],
            path: "Tests/AppWatchdogTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
