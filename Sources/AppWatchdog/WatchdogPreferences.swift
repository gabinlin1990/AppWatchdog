import Foundation

/// 设置开关（UserDefaults，**默认开启**：缺键 / 存的值不是 Bool 都按开）。
///
/// 默认键就是 `crashWatchdogEnabled`（与既有实现一致）；要按应用隔开时在 `WatchdogConfiguration.enabledDefaultsKey` 里自定义。
public enum WatchdogPreferences {
    /// 按配置的键读取开关（缺键 / 非布尔值 → 默认 `true`）。
    public static func isEnabled(configuration: WatchdogConfiguration, defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: configuration.enabledDefaultsKey) as? Bool) ?? true
    }

    public static func setEnabled(
        _ enabled: Bool,
        configuration: WatchdogConfiguration,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: configuration.enabledDefaultsKey)
    }

    /// 默认键（`crashWatchdogEnabled`）的便捷读取。
    public static func isEnabled(
        defaults: UserDefaults = .standard,
        key: String = WatchdogConfiguration.defaultEnabledDefaultsKey
    ) -> Bool {
        (defaults.object(forKey: key) as? Bool) ?? true
    }

    /// 默认键（`crashWatchdogEnabled`）的便捷写入。
    public static func setEnabled(
        _ enabled: Bool,
        defaults: UserDefaults = .standard,
        key: String = WatchdogConfiguration.defaultEnabledDefaultsKey
    ) {
        defaults.set(enabled, forKey: key)
    }
}
