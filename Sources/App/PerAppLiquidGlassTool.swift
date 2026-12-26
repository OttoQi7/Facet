// SPDX-License-Identifier: GPL-3.0-only
//
//  PerAppLiquidGlassTool.swift
//  EXPERIMENTAL per-app Liquid Glass control.
//
//  The global switches in LiquidGlassTool.swift write
//  `com.apple.SwiftUI.IgnoreSolariumOptOut` /
//  `com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck` into
//  `.GlobalPreferences.plist`, which forces Liquid Glass on every app.
//  This tool instead writes the same keys into one app's own preferences
//  domain (`<container>/Library/Preferences/<BundleID>.plist`), so in
//  principle only that app is affected.
//
//  Whether UIKit/SwiftUI actually consult the per-app domain for these
//  keys is NOT verified on a real device: if the frameworks read them
//  with `kCFPreferencesAnyApplication` only the global domain counts and
//  these writes are inert. CFPreferences' documented search order does
//  put the app domain ahead of the global domain, which is why this is
//  worth testing. Every write is backed up and can be reverted with
//  "Follow System" or the one-tap restore below.
//

import SwiftUI
import Darwin

enum PerAppGlassMode: String, CaseIterable, Identifiable {
    case system
    case forceOn
    case forceOff

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .system: return "Follow System"
        case .forceOn: return "Force On"
        case .forceOff: return "Force Off"
        }
    }
}

struct PerAppGlassItem: Identifiable, Hashable {
    let bundleID: String
    let displayName: String
    /// Absolute path of the app's data container, when located.
    let containerPath: String?
    var mode: PerAppGlassMode

    var id: String { bundleID }
}

enum PerAppGlassError: LocalizedError {
    case io(String)
    var errorDescription: String? {
        switch self {
        case .io(let s): return L("Read/write failed: ") + s
        }
    }
}

final class PerAppGlassStore {
    static let shared = PerAppGlassStore()

    static let optOutKey = "com.apple.SwiftUI.IgnoreSolariumOptOut"
    static let linkedOnKey = "com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"
    static let disableKey = "com.apple.SwiftUI.DisableSolarium"
    static let allKeys = [optOutKey, linkedOnKey, disableKey]

    private let containersRoot = "/private/var/mobile/Containers/Data/Application"
    private let backupDir = "/private/var/mobile/Library/SpringBoard/.facet-prefs"

    private typealias CFPreferencesFlushFn = @convention(c) (CFString, CFString) -> Void

    private static let cfPrefsFlushFn: CFPreferencesFlushFn? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "_CFPreferencesFlushCachesForIdentifier") else {
            return nil
        }
        return unsafeBitCast(sym, to: CFPreferencesFlushFn.self)
    }()

    /// Same cfprefsd flush PlistStore uses, but for an arbitrary app domain,
    /// so the target app reloads its preferences from disk on next launch.
    private func flushPreferencesDaemon(forBundleID bundleID: String) {
        Self.cfPrefsFlushFn?(bundleID as CFString, kCFPreferencesCurrentUser)
    }

    // MARK: - App discovery

    /// Maps Bundle ID -> data container path by scanning
    /// `/private/var/mobile/Containers/Data/Application/<UUID>/` and reading
    /// each container's `.com.apple.mobile_container_manager.metadata.plist`
    /// (`MCMMetadataIdentifier`). Requires the hotd0g grant for the
    /// containers root (one of Hotd0g.helperRoots).
    func containerMap(log: (String) -> Void) -> [String: String] {
        do {
            try Hotd0g.grant(containersRoot)
        } catch {
            log("containers grant failed: \(error.localizedDescription)")
            return [:]
        }
        var map: [String: String] = [:]
        for uuid in Hotd0g.listDirectory(containersRoot) {
            let container = containersRoot + "/" + uuid
            let metaPath = container + "/.com.apple.mobile_container_manager.metadata.plist"
            guard let data = (try? Hotd0g.readOptional(metaPath)) ?? nil,
                  let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let dict = obj as? [String: Any],
                  let bundleID = dict["MCMMetadataIdentifier"] as? String,
                  !bundleID.isEmpty else { continue }
            map[bundleID] = container
        }
        log("located \(map.count) app container(s)")
        return map
    }

    func loadItems(log: (String) -> Void) -> [PerAppGlassItem] {
        let containers = containerMap(log: log)

        // Friendly names + Home Screen membership, same source BadgeTool uses.
        var names: [String: String] = [:]
        var knownIDs = Set(containers.keys)
        if let hsApps = try? IconThemeStore.shared.scanHomeScreenApps() {
            for app in hsApps {
                names[app.bundleID] = app.displayName
                knownIDs.insert(app.bundleID)
            }
        }

        let items = knownIDs.map { bundleID -> PerAppGlassItem in
            let container = containers[bundleID]
            return PerAppGlassItem(
                bundleID: bundleID,
                displayName: names[bundleID] ?? IconThemeStore.friendlyName(for: bundleID),
                containerPath: container,
                mode: container.map { currentMode(containerPath: $0, bundleID: bundleID) } ?? .system
            )
        }
        // Apps with a non-default mode first, then alphabetical.
        return items.sorted { a, b in
            if (a.mode != .system) != (b.mode != .system) { return a.mode != .system }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    // MARK: - Preference file I/O

    private func preferencesPath(containerPath: String, bundleID: String) -> String {
        containerPath + "/Library/Preferences/" + bundleID + ".plist"
    }

    private func readPreferences(containerPath: String, bundleID: String) -> [String: Any] {
        let path = preferencesPath(containerPath: containerPath, bundleID: bundleID)
        flushPreferencesDaemon(forBundleID: bundleID)
        guard let data = (try? Hotd0g.readOptional(path)) ?? nil,
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else { return [:] }
        return dict
    }

    func currentMode(containerPath: String, bundleID: String) -> PerAppGlassMode {
        let dict = readPreferences(containerPath: containerPath, bundleID: bundleID)
        func flag(_ key: String) -> Bool {
            (dict[key] as? NSNumber)?.boolValue == true
        }
        if flag(Self.disableKey) { return .forceOff }
        if flag(Self.optOutKey) || flag(Self.linkedOnKey) { return .forceOn }
        return .system
    }

    private func snapshotPath(bundleID: String) -> String {
        backupDir + "/perapp-glass-" + bundleID + ".snapshot.plist"
    }

    var hasAnyBackup: Bool {
        Hotd0g.listDirectory(backupDir).contains { $0.hasPrefix("perapp-glass-") }
    }

    /// Records the pre-edit values of the three keys once (empty array =
    /// originally absent), mirroring PlistStore's per-key snapshot scheme.
    private func snapshotIfNeeded(bundleID: String, current: [String: Any]) throws {
        let path = snapshotPath(bundleID: bundleID)
        guard !Hotd0g.fileExists(path) else { return }
        var saved: [String: [Any]] = [:]
        for key in Self.allKeys {
            saved[key] = current[key].map { [$0] } ?? []
        }
        try Hotd0g.ensureDirectory(backupDir)
        let bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
        try Hotd0g.writeCreating(path, bytes)
    }

    func setMode(_ mode: PerAppGlassMode, for item: PerAppGlassItem,
                 log: (String) -> Void) throws {
        guard let container = item.containerPath else {
            throw PerAppGlassError.io(L("App container not found. Open the app once, then refresh."))
        }
        try Hotd0g.grant(containersRoot)
        let path = preferencesPath(containerPath: container, bundleID: item.bundleID)
        let url = URL(fileURLWithPath: path)
        flushPreferencesDaemon(forBundleID: item.bundleID)
        let existing = try Hotd0g.readOptional(path)
        var dict = try existing.map { try StoredFile.dictionary($0, at: url) } ?? [:]
        try snapshotIfNeeded(bundleID: item.bundleID, current: dict)

        switch mode {
        case .forceOn:
            dict[Self.optOutKey] = true
            dict[Self.linkedOnKey] = true
            dict.removeValue(forKey: Self.disableKey)
        case .forceOff:
            dict[Self.disableKey] = true
            dict.removeValue(forKey: Self.optOutKey)
            dict.removeValue(forKey: Self.linkedOnKey)
        case .system:
            for key in Self.allKeys { dict.removeValue(forKey: key) }
        }

        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0),
              data.starts(with: Data("bplist00".utf8)),
              (try? StoredFile.dictionary(data, at: url)) != nil else {
            throw PerAppGlassError.io("could not encode valid binary plist for \(item.bundleID)")
        }
        try Hotd0g.ensureDirectory((path as NSString).deletingLastPathComponent)
        do {
            try Hotd0g.writeVerified(path, data, creating: true)
        } catch {
            throw PerAppGlassError.io("\(item.bundleID) write/verify failed: \(error.localizedDescription)")
        }
        flushPreferencesDaemon(forBundleID: item.bundleID)
        FacetLog.shared.append("[perapp-glass] \(item.bundleID) -> \(mode.rawValue)")
        log("wrote per-app Liquid Glass mode \(mode.rawValue) for \(item.bundleID)")
    }

    /// Removes the three keys from every app Facet has a snapshot for and
    /// restores any values that existed before the first edit.
    func restoreAll(log: (String) -> Void) throws {
        let containers = containerMap(log: log)
        let snapshots = Hotd0g.listDirectory(backupDir)
            .filter { $0.hasPrefix("perapp-glass-") && $0.hasSuffix(".snapshot.plist") }
        for name in snapshots {
            let bundleID = String(name.dropFirst("perapp-glass-".count).dropLast(".snapshot.plist".count))
            guard let container = containers[bundleID] else {
                log("skip \(bundleID): container not found")
                continue
            }
            let snapPath = backupDir + "/" + name
            var originals: [String: [Any]] = [:]
            if let data = (try? Hotd0g.readOptional(snapPath)) ?? nil,
               let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
               let dict = obj as? [String: [Any]] {
                originals = dict
            }
            let path = preferencesPath(containerPath: container, bundleID: bundleID)
            let url = URL(fileURLWithPath: path)
            flushPreferencesDaemon(forBundleID: bundleID)
            let existing = try Hotd0g.readOptional(path)
            var dict = try existing.map { try StoredFile.dictionary($0, at: url) } ?? [:]
            for key in Self.allKeys {
                if let value = originals[key]?.first {
                    dict[key] = value
                } else {
                    dict.removeValue(forKey: key)
                }
            }
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try Hotd0g.writeVerified(path, data, creating: true)
            flushPreferencesDaemon(forBundleID: bundleID)
            try? Hotd0g.remove(snapPath)
            log("restored \(bundleID)")
        }
    }
}

@MainActor
final class PerAppGlassModel: ObservableObject {
    @Published var items: [PerAppGlassItem] = []
    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var loaded = false

    var hasBackup: Bool { PerAppGlassStore.shared.hasAnyBackup }
    var modifiedCount: Int { items.filter { $0.mode != .system }.count }

    func load(force: Bool = false) async {
        guard force || !loaded else { return }
        busy = true
        busyTitle = L("Loading apps…")
        let collector = LineCollector(tag: "perapp-glass")
        let list = await Task.detached(priority: .userInitiated) {
            PerAppGlassStore.shared.loadItems { collector.add($0) }
        }.value
        busy = false
        log = collector.snapshot
        items = list
        loaded = true
    }

    func setMode(_ mode: PerAppGlassMode, for item: PerAppGlassItem) async {
        guard !busy, item.mode != mode else { return }
        busy = true
        busyTitle = L("Applying changes…")
        let collector = LineCollector(tag: "perapp-glass")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try PerAppGlassStore.shared.setMode(mode, for: item) { collector.add($0) }
                return .success(())
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        switch result {
        case .success:
            if let idx = items.firstIndex(where: { $0.bundleID == item.bundleID }) {
                items[idx].mode = mode
            }
            alertMessage = L("Written. Force-quit and reopen the app to see whether it takes effect.")
        case .failure(let error):
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }

    func restoreAll() async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        let collector = LineCollector(tag: "perapp-glass")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try PerAppGlassStore.shared.restoreAll { collector.add($0) }
                return .success(())
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        loaded = false
        await load(force: true)
        switch result {
        case .success:
            alertMessage = L("All per-app Liquid Glass overrides restored. Force-quit and reopen affected apps.")
        case .failure(let error):
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }
}

struct PerAppLiquidGlassTool: View {
    @StateObject private var model = PerAppGlassModel()
    @State private var query = ""
    @State private var confirmRestore = false

    private var filtered: [PerAppGlassItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return model.items }
        return model.items.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) ||
            $0.bundleID.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Experimental"))
                            .font(.subheadline.weight(.semibold))
                        Text(L("Writes the Liquid Glass override keys into a single app's own preferences instead of globally. Whether UIKit/SwiftUI read the per-app domain for these keys is not yet verified on a real device — if nothing changes after reopening the app, use the global switches in Liquid Glass instead."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "flask")
                        .foregroundStyle(.orange)
                }
            }

            if model.modifiedCount > 0 || model.hasBackup {
                Section {
                    Button(role: .destructive) {
                        confirmRestore = true
                    } label: {
                        Label(L("Restore all per-app overrides"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(model.busy)
                    .confirmationDialog(L("Remove per-app Liquid Glass overrides from every app?"),
                                        isPresented: $confirmRestore,
                                        titleVisibility: .visible) {
                        Button(L("Restore"), role: .destructive) {
                            Task { await model.restoreAll() }
                        }
                        Button(L("Cancel"), role: .cancel) {}
                    }
                }
            }

            Section(L("Apps")) {
                ForEach(filtered) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.displayName)
                            Text(item.bundleID)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if item.containerPath == nil {
                                Text(L("Container not found — open the app once, then refresh."))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Picker(L("Liquid Glass"), selection: Binding(
                            get: { item.mode },
                            set: { newMode in
                                Task { await model.setMode(newMode, for: item) }
                            }
                        )) {
                            ForEach(PerAppGlassMode.allCases) { mode in
                                Text(L(mode.titleKey)).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(model.busy || item.containerPath == nil)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .searchable(text: $query, prompt: L("Search apps or Bundle ID"))
        .navigationTitle(L("Per-App Liquid Glass"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.load(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.busy)
            }
        }
        .task { await model.load() }
        .overlay { if model.busy { BusyOverlay(title: model.busyTitle, log: model.log) } }
        .animation(.easeInOut(duration: 0.18), value: model.busy)
        .alert(Brand.name, isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button(L("OK")) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}
