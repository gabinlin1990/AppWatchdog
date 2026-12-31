import XCTest
@testable import AppWatchdog

/// 打包辅助：模板占位符、渲染脚本（按 bundle id / 可执行名生成 LaunchAgent plist）、
/// 渲染结果与 `WatchdogConfiguration` 常量一致性。
final class WatchdogPlistTemplateTests: WatchdogTestCase {
    private var templateURL: URL { packageRoot.appendingPathComponent("Templates/watchdog.plist.template") }
    private var scriptURL: URL { packageRoot.appendingPathComponent("Scripts/render-watchdog-plist.sh") }

    @discardableResult
    private func runScript(_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptURL.path] + arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }

    private func parsePlist(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
    }

    func testTemplateContainsExpectedPlaceholders() throws {
        let template = try String(contentsOf: templateURL, encoding: .utf8)
        for placeholder in ["@@LABEL@@", "@@BUNDLE_PROGRAM@@", "@@AGENT_ENV_KEY@@", "@@AGENT_ENV_VALUE@@", "@@THROTTLE_INTERVAL@@"] {
            XCTAssertTrue(template.contains(placeholder), "模板缺少占位符 \(placeholder)")
        }
    }

    func testRenderedPlistMatchesConfigurationConstants() throws {
        let outputDirectory = makeDirectory()
        let output = outputDirectory.appendingPathComponent("io.github.example.MyApp.watchdog.plist")
        let result = try runScript([
            "--bundle-id", "io.github.example.MyApp",
            "--executable", "MyApp",
            "--output", output.path,
        ])
        XCTAssertEqual(result.status, 0, "渲染失败：\(result.stderr)")
        XCTAssertTrue(result.stdout.contains(output.path))

        let plist = try parsePlist(output)
        let configuration = WatchdogConfiguration(bundleIdentifier: "io.github.example.MyApp", executableName: "MyApp")
        XCTAssertEqual(plist["Label"] as? String, configuration.label)
        XCTAssertEqual(plist["BundleProgram"] as? String, configuration.bundleProgramRelativePath)
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: Any])
        XCTAssertEqual(environment[configuration.agentEnvironmentKey] as? String, configuration.agentEnvironmentValue)
        XCTAssertEqual(environment.count, 1, "plist 只注入守护入口环境变量")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, WatchdogConfiguration.defaultThrottleInterval)
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(plist["ProcessType"] as? String, "Background")
        XCTAssertNil(plist["ProgramArguments"], "用 BundleProgram（bundle 相对路径）而不是固定绝对路径的 ProgramArguments")
        // plist 文件名 / bundle 内路径与配置一致。
        XCTAssertEqual(configuration.plistName, output.lastPathComponent)
        XCTAssertEqual(configuration.plistRelativePathInBundle, "Contents/Library/LaunchAgents/" + output.lastPathComponent)
        // 占位符全部替换完。
        let rendered = try String(contentsOf: output, encoding: .utf8)
        XCTAssertFalse(rendered.contains("@@"))
    }

    func testRenderScriptHonorsLabelEnvironmentAndThrottleOverrides() throws {
        let output = makeDirectory().appendingPathComponent("custom.plist")
        let result = try runScript([
            "--bundle-id", "com.example.my-app",
            "--executable", "My-Tool",
            "--label", "com.example.custom-watchdog",
            "--env-key", "CUSTOM_AGENT",
            "--env-value", "agent",
            "--throttle", "5",
            "--output", output.path,
        ])
        XCTAssertEqual(result.status, 0, "渲染失败：\(result.stderr)")
        let plist = try parsePlist(output)
        XCTAssertEqual(plist["Label"] as? String, "com.example.custom-watchdog")
        XCTAssertEqual(plist["BundleProgram"] as? String, "Contents/MacOS/My-Tool")
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: Any])
        XCTAssertEqual(environment["CUSTOM_AGENT"] as? String, "agent")
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, 5)
    }

    func testRenderScriptDerivesEnvironmentKeyLikeConfiguration() throws {
        let output = makeDirectory().appendingPathComponent("derived.plist")
        let bundleIdentifier = "com.example.my-tool"
        let result = try runScript([
            "--bundle-id", bundleIdentifier,
            "--executable", "Tool",
            "--output", output.path,
        ])
        XCTAssertEqual(result.status, 0, "渲染失败：\(result.stderr)")
        let environment = try XCTUnwrap(parsePlist(output)["EnvironmentVariables"] as? [String: Any])
        let expectedKey = WatchdogConfiguration.defaultAgentEnvironmentKey(bundleIdentifier: bundleIdentifier)
        XCTAssertEqual(expectedKey, "MY_TOOL_WATCHDOG_AGENT")
        XCTAssertEqual(Array(environment.keys), [expectedKey], "脚本推导的环境变量名与 Swift 配置一致")
    }

    func testRenderScriptRejectsMissingOrInvalidArguments() throws {
        let output = makeDirectory().appendingPathComponent("bad.plist")
        let missingExecutable = try runScript(["--bundle-id", "io.github.example.MyApp", "--output", output.path])
        XCTAssertNotEqual(missingExecutable.status, 0)
        XCTAssertTrue(missingExecutable.stderr.contains("--executable"), "缺参数要报清楚")

        let missingBundleID = try runScript(["--executable", "MyApp", "--output", output.path])
        XCTAssertNotEqual(missingBundleID.status, 0)
        XCTAssertTrue(missingBundleID.stderr.contains("--bundle-id"))

        let badThrottle = try runScript([
            "--bundle-id", "io.github.example.MyApp",
            "--executable", "MyApp",
            "--throttle", "ten",
            "--output", output.path,
        ])
        XCTAssertNotEqual(badThrottle.status, 0)
        XCTAssertTrue(badThrottle.stderr.contains("--throttle"))

        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "失败不产出半成品 plist")
    }
}
