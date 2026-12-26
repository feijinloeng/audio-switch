import Foundation
import os

private let appSettingsLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "AppSettings")

struct AppSettings: Codable, Equatable {
    var launchOnStartup: Bool = false
    var showDeviceDisconnectAlerts: Bool = true
    /// 蓝牙播放防暂停守卫（使用系统媒体状态接口避免其他应用暂停时静音蓝牙音箱）
    var enableBluetoothAVRCPGuard: Bool = true

    /// 日志级别（运行时过滤 Logger 输出）
    var logLevel: LogLevel = .info

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        launchOnStartup = try values.decodeIfPresent(Bool.self, forKey: .launchOnStartup)
            ?? values.decodeIfPresent(Bool.self, forKey: .launchAtLogin)
            ?? launchOnStartup
        showDeviceDisconnectAlerts = try values.decodeIfPresent(Bool.self, forKey: .showDeviceDisconnectAlerts) ?? showDeviceDisconnectAlerts
        enableBluetoothAVRCPGuard = try values.decodeIfPresent(Bool.self, forKey: .enableBluetoothAVRCPGuard) ?? enableBluetoothAVRCPGuard
        do {
            if let rawLogLevel = try values.decodeIfPresent(Int.self, forKey: .logLevel) {
                if let parsed = LogLevel(rawValue: rawLogLevel) {
                    logLevel = parsed
                } else {
                    appSettingsLogger.warning("Unknown AppSettings logLevel \(rawLogLevel); defaulting to .info")
                    logLevel = .info
                }
            }
        } catch {
            appSettingsLogger.warning("Malformed AppSettings logLevel; defaulting to .info")
            logLevel = .info
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(launchOnStartup, forKey: .launchOnStartup)
        try values.encode(showDeviceDisconnectAlerts, forKey: .showDeviceDisconnectAlerts)
        try values.encode(enableBluetoothAVRCPGuard, forKey: .enableBluetoothAVRCPGuard)
        try values.encode(logLevel, forKey: .logLevel)
    }

    private enum CodingKeys: String, CodingKey {
        case launchOnStartup
        case launchAtLogin
        case showDeviceDisconnectAlerts
        case enableBluetoothAVRCPGuard
        case logLevel
    }
}
