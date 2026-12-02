//
//  ScrollUtils.swift
//  Mos
//  滚动事件截取与判断核心工具方法
//  Created by Caldis on 2018/2/19.
//  Copyright © 2018年 Caldis. All rights reserved.
//

import Cocoa
import Darwin
import IOKit
import IOKit.hid

class ScrollUtils {
    
    // 单例
    static let shared = ScrollUtils()
    init() { NSLog("Module initialized: ScrollUtils") }
    private let syntheticSmoothEventMarker: Int64 = 0x4D4F53534D4F4F54
    
    // 判断事件目标是否变化
    var previousScrollTargetProcessID = 0.0 // 用于在鼠标移动到不同窗口时停止滚动
    var currentScrollTargetProcessID = 0.0
    func isTargetChanged(_ event: CGEvent) -> Bool {
        // 更新当前 ProcessID
        previousScrollTargetProcessID = currentScrollTargetProcessID
        currentScrollTargetProcessID = event.getDoubleValueField(.eventTargetUnixProcessID)
        // 判断是否变化
        return previousScrollTargetProcessID != currentScrollTargetProcessID && previousScrollTargetProcessID != 0.0
    }
    
    func markSyntheticSmoothEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticSmoothEventMarker)
    }

    func isSyntheticSmoothEvent(_ event: CGEvent) -> Bool {
        return event.getIntegerValueField(.eventSourceUserData) == syntheticSmoothEventMarker
    }
    
    // 从 CGEvent 中携带的 PID 获取应用信息
    private var lastEventTargetPID: pid_t = 1  // 事件的目标进程 PID (先前)
    private var currEventTargetPID: pid_t = 1  // 事件的目标进程 PID (当前)
    private var cachedRunningApplication: NSRunningApplication?
    func getRunningApplication(from event: CGEvent) -> NSRunningApplication? {
        // Guard
        let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        if pid == pid_t(1) { return nil }
        // 保存上次 PID
        lastEventTargetPID = currEventTargetPID
        // 更新当前 PID
        currEventTargetPID = pid
        // 使用 PID 获取 BID
        // 如果目标 PID 变化, 则重新获取一次窗口 BID
        if lastEventTargetPID != currEventTargetPID {
            cachedRunningApplication = NSRunningApplication.init(processIdentifier: pid)
        }
        return cachedRunningApplication
    }
    
    // 判断目标是否为 Chrome
    func isEventTargetingChrome(_ event: CGEvent?) -> Bool {
        guard let validEvent = event else {
            return false
        }
        guard let targetRunningApplication = getRunningApplication(from: validEvent) else {
            return false
        }
        if let targetBundleIdentifier = targetRunningApplication.bundleIdentifier, targetBundleIdentifier == "com.google.Chrome" {
            return true
        }
        return false
    }
    
    // 判断 LaunchPad 是否激活
    var launchpadActiveCache = false
    var launchpadLastDetectTime = 0.0
    func getLaunchpadActivity(withRunningApplication runningApplication: NSRunningApplication?) -> Bool {
        guard let validRunningApplication = runningApplication else {
            return false
        }
        // macOS 26+ LaunchPad 已无分页功能, 平滑滚动是预期行为, 无需特殊处理
        if #available(macOS 26.0, *) {
            return false
        }
        // 10.15 - 26 以下判断是否为 Dock (LaunchPad 依附于 Dock 进程)
        // FIXME: 当 Dock 的目录设置为 "叠放" 时, 应用对 Dock 的目录预览无法平滑, 且发送平滑后的滚动事件无法被识别, 需要找别的方式
        if #available(OSX 10.15, *) {
            if validRunningApplication.executableURL?.path == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock" {
                launchpadActiveCache = true
                return launchpadActiveCache
            }
        }
        // 如果距离上次检测时间大于 1s, 则重新检测一遍, 否则直接返回上次的结果
        let nowTime = NSDate().timeIntervalSince1970
        if nowTime - launchpadLastDetectTime > 1.0 {
            // 10.15以下需要根据 windowList 判断
            let windowInfoList = CGWindowListCopyWindowInfo(CGWindowListOption.optionOnScreenOnly, CGWindowID(0)) as [AnyObject]?
            for windowInfo in windowInfoList! {
                let windowName = windowInfo[kCGWindowName]!
                if windowName != nil && windowName as! String == "LPSpringboard" {
                    launchpadActiveCache = true
                    return true
                }
            }
            launchpadActiveCache = false
            launchpadLastDetectTime = nowTime
        }
        return launchpadActiveCache
    }

    // 从 Applications 中取回符合传入的 key 的 Application 对象
    // Key 在 applications 初始化时指定于 Application 中
    func getTargetApplication(from runningApplication: NSRunningApplication?) -> Application? {
        if let applicationByBundlePath = Options.shared.application.applications.get(by: runningApplication?.bundleURL?.path) {
            return applicationByBundlePath
        }
        if let applicationByExecutablePath = Options.shared.application.applications.get(by: runningApplication?.executableURL?.path) {
            return applicationByExecutablePath
        }
        return nil
    }

    // MARK: - 远程桌面事件检测
    // 远程桌面事件检测缓存
    private var lastSourcePID: pid_t = 0
    private var lastSourceIsRemoteControl: Bool = false

    /// 检测事件来源是否为远程桌面应用
    func isFromRemoteApplication(_ event: CGEvent) -> Bool {
        let sourcePID = pid_t(event.getIntegerValueField(.eventSourceUnixProcessID))
        if sourcePID == 0 { return false }

        if sourcePID != lastSourcePID {
            lastSourcePID = sourcePID
            lastSourceIsRemoteControl = false

            if let app = NSRunningApplication(processIdentifier: sourcePID) {
                // 检查可执行文件路径（系统守护进程）
                if let path = app.executableURL?.path {
                    for keyword in REMOTE_CONTROL_APPLICATION.executableKeywords {
                        if path.contains(keyword) {
                            lastSourceIsRemoteControl = true
                            break
                        }
                    }
                }
                // 检查 Bundle Identifier（第三方应用）
                if !lastSourceIsRemoteControl, let bundleId = app.bundleIdentifier {
                    lastSourceIsRemoteControl = REMOTE_CONTROL_APPLICATION.bundleIdentifiers.contains(bundleId)
                }
            }
        }
        return lastSourceIsRemoteControl
    }

    /// 检测事件是否来自已被平滑的远程源
    /// 返回 true 表示应跳过平滑处理
    func isRemoteSmoothedEvent(_ event: CGEvent) -> Bool {
        if !isFromRemoteApplication(event) { return false }
        // 检查 isContinuous 字段判断是否为连续的
        let isContinuous = event.getDoubleValueField(.scrollWheelEventIsContinuous)
        return isContinuous == 1.0  // 1.0 表示主控端已平滑
    }

    // MARK: - 物理鼠标设备过滤（屏蔽远控合成事件 + 按 VendorID/ProductID 精准匹配）

    private struct DeviceFilterRule: Equatable {
        let vendorID: Int
        let productID: Int
    }

    private struct DeviceFilterConfig {
        let enabled: Bool
        let blockSyntheticEvents: Bool
        let devices: [DeviceFilterRule]
    }

    private typealias CGEventCopyIOHIDEventFn = @convention(c) (CGEvent) -> UnsafeMutableRawPointer?
    private typealias IOHIDEventGetSenderIDFn = @convention(c) (UnsafeMutableRawPointer) -> UInt64

    private lazy var copyIOHIDEventFn: CGEventCopyIOHIDEventFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventCopyIOHIDEvent") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGEventCopyIOHIDEventFn.self)
    }()

    private lazy var getSenderIDFn: IOHIDEventGetSenderIDFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOHIDEventGetSenderID") else {
            return nil
        }
        return unsafeBitCast(sym, to: IOHIDEventGetSenderIDFn.self)
    }()

    private var senderDeviceCache: [UInt64: (vendorID: Int, productID: Int)?] = [:]
    private var deviceFilterConfigCache = DeviceFilterConfig(enabled: true, blockSyntheticEvents: true, devices: [])
    private var deviceFilterLastCheckTime: TimeInterval = 0
    private var deviceFilterLastModDate: Date?

    private static let deviceFilterConfigPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.config/mos-device-filter.json"
    }()

    private func parseDeviceInt(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("0x") {
                return Int(trimmed.dropFirst(2), radix: 16)
            }
            return Int(trimmed)
        }
        return nil
    }

    private func loadDeviceFilterConfigIfNeeded() -> DeviceFilterConfig {
        let now = Date().timeIntervalSinceReferenceDate
        if now - deviceFilterLastCheckTime < 2.0 {
            return deviceFilterConfigCache
        }
        deviceFilterLastCheckTime = now

        let path = Self.deviceFilterConfigPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modDate = attrs[.modificationDate] as? Date else {
            if deviceFilterLastModDate != nil {
                deviceFilterLastModDate = nil
                deviceFilterConfigCache = DeviceFilterConfig(enabled: true, blockSyntheticEvents: true, devices: [])
            }
            return deviceFilterConfigCache
        }

        if deviceFilterLastModDate == modDate {
            return deviceFilterConfigCache
        }
        deviceFilterLastModDate = modDate

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return deviceFilterConfigCache
        }

        let enabled = (json["enabled"] as? Bool) ?? true
        let blockSynthetic = (json["blockSyntheticEvents"] as? Bool) ?? true
        var rules: [DeviceFilterRule] = []
        if let arr = json["devices"] as? [[String: Any]] {
            for item in arr {
                if let vid = parseDeviceInt(item["vendorID"]),
                   let pid = parseDeviceInt(item["productID"]) {
                    rules.append(DeviceFilterRule(vendorID: vid, productID: pid))
                }
            }
        }
        deviceFilterConfigCache = DeviceFilterConfig(
            enabled: enabled,
            blockSyntheticEvents: blockSynthetic,
            devices: rules
        )
        NSLog("[MosDeviceFilter] Loaded config: enabled=\(enabled), blockSynthetic=\(blockSynthetic), devices=\(rules.count)")
        return deviceFilterConfigCache
    }

    private func hardwareIDs(for event: CGEvent) -> (vendorID: Int, productID: Int)? {
        guard let copyFn = copyIOHIDEventFn, let senderFn = getSenderIDFn else {
            return nil
        }
        guard let hidEventPtr = copyFn(event) else {
            return nil
        }
        let senderID = senderFn(hidEventPtr)
        Unmanaged<AnyObject>.fromOpaque(hidEventPtr).release()
        guard senderID != 0 else {
            return nil
        }
        if let cached = senderDeviceCache[senderID] {
            return cached
        }

        let matching = IORegistryEntryIDMatching(senderID)
        let service = IOServiceGetMatchingService(0, matching)
        guard service != 0 else {
            senderDeviceCache[senderID] = nil
            return nil
        }
        defer { IOObjectRelease(service) }

        let opts = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let vidProp = IORegistryEntrySearchCFProperty(service, kIOServicePlane, kIOHIDVendorIDKey as CFString, kCFAllocatorDefault, opts)
        let pidProp = IORegistryEntrySearchCFProperty(service, kIOServicePlane, kIOHIDProductIDKey as CFString, kCFAllocatorDefault, opts)

        if let vid = (vidProp as? NSNumber)?.intValue,
           let pid = (pidProp as? NSNumber)?.intValue {
            let result = (vendorID: vid, productID: pid)
            senderDeviceCache[senderID] = result
            return result
        }
        senderDeviceCache[senderID] = nil
        return nil
    }

    /// 返回 true 表示允许 Mos 处理该滚轮事件；返回 false 表示跳过（原样放行）
    func shouldProcessPhysicalScrollEvent(_ event: CGEvent) -> Bool {
        let cfg = loadDeviceFilterConfigIfNeeded()
        if !cfg.enabled {
            return true
        }
        // 1. 屏蔽所有由其他用户态进程注入的合成滚轮事件（如 CrossDesk / RustDesk / UU远程）
        if cfg.blockSyntheticEvents {
            let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
            if sourcePID != 0 {
                return false
            }
        }
        // 2. 若配置了物理鼠标 VendorID/ProductID 白名单，则只处理白名单内的物理硬件
        if !cfg.devices.isEmpty {
            guard let hw = hardwareIDs(for: event) else {
                return false
            }
            return cfg.devices.contains { $0.vendorID == hw.vendorID && $0.productID == hw.productID }
        }
        return true
    }

    // MARK: - 滚动参数: 热键
    // 返回 ScrollHotkey? 供 ScrollCore 使用
    func optionsDashKey(application: Application?) -> ScrollHotkey? {
        if let targetApplication = application {
            return targetApplication.inherit ? Options.shared.scroll.dash : targetApplication.scroll.dash
        } else {
            return Options.shared.scroll.dash
        }
    }
    func optionsToggleKey(application: Application?) -> ScrollHotkey? {
        if let targetApplication = application {
            return targetApplication.inherit ? Options.shared.scroll.toggle : targetApplication.scroll.toggle
        } else {
            return Options.shared.scroll.toggle
        }
    }
    func optionsBlockKey(application: Application?) -> ScrollHotkey? {
        if let targetApplication = application {
            return targetApplication.inherit ? Options.shared.scroll.block : targetApplication.scroll.block
        } else {
            return Options.shared.scroll.block
        }
    }
}
