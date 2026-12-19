import Foundation

/// 语义化固件版本号（major.minor.patch），按数值比较
struct FirmwareVersion: Comparable, Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(_ string: String?) {
        guard let raw = string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]),
              a >= 0, b >= 0, c >= 0 else { return nil }
        self.init(major: a, minor: b, patch: c)
    }

    static func < (lhs: FirmwareVersion, rhs: FirmwareVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var description: String { "\(major).\(minor).\(patch)" }
}

/// 随 AirTray.app 一起打包的最新固件（Contents/Resources/t3pro_adv.bin + .version）
struct BundledFirmware: Equatable {
    static let resourceName = "t3pro_adv"

    let url: URL
    let version: FirmwareVersion
    let size: Int

    enum UpdateAction: Equatable {
        case upgrade        // 设备版本低于内置版本：一键直接升级
        case reinstall      // 版本相同或设备版本未知：确认后重新刷入
        case newerOnDevice  // 设备版本高于内置版本：不提供降级
    }

    func action(forDeviceVersion deviceVersion: String?) -> UpdateAction {
        guard let device = FirmwareVersion(deviceVersion) else { return .reinstall }
        if device < version { return .upgrade }
        if device == version { return .reinstall }
        return .newerOnDevice
    }

    static func load(from bundle: Bundle = .main) -> BundledFirmware? {
        let binURL = bundle.url(forResource: resourceName, withExtension: "bin")
        let versionText = bundle.url(forResource: resourceName, withExtension: "version")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return load(binaryURL: binURL, versionText: versionText)
    }

    /// 校验镜像大小（1KB~1.5MB）、ESP 镜像头 0xE9 与版本号，规则与 OTAManager 保持一致
    static func load(binaryURL: URL?, versionText: String?) -> BundledFirmware? {
        guard let binaryURL, let version = FirmwareVersion(versionText),
              let data = try? Data(contentsOf: binaryURL),
              data.count > 1024, data.count <= 0x180000, data.first == 0xE9 else { return nil }
        return BundledFirmware(url: binaryURL, version: version, size: data.count)
    }
}
