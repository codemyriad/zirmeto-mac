// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

// MARK: - Vendored Tier Catalog

public struct LocalLLMModelSpec: Codable, Equatable, Sendable {
    public let id: String
    public let idHighRam: String?
    public let family: String
    public let quant: String
    public let diskGiB: Double
    public let peakRssGiB: Double
    public let ctxSize: Int
    public let kvCache: String
    public let kvCacheHighRam: String?
    public let highRamThresholdGiB: Double?
    public let highVramThresholdGiB: Double?
    public let flashAttn: Bool
    public let thinkingBudget: Int
    public let temperature: Double

    enum CodingKeys: String, CodingKey {
        case id
        case idHighRam = "id_high_ram"
        case family
        case quant
        case diskGiB = "disk_gib"
        case peakRssGiB = "peak_rss_gib"
        case ctxSize = "ctx_size"
        case kvCache = "kv_cache"
        case kvCacheHighRam = "kv_cache_high_ram"
        case highRamThresholdGiB = "high_ram_threshold_gib"
        case highVramThresholdGiB = "high_vram_threshold_gib"
        case flashAttn = "flash_attn"
        case thinkingBudget = "thinking_budget"
        case temperature
    }
}

public struct LocalLLMAlternativeSpec: Codable, Equatable, Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

public struct LocalLLMTitleOnlyModelSpec: Codable, Equatable, Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

public struct LocalLLMTier: Codable, Equatable, Sendable {
    public let id: String
    public let rank: Int
    public let label: String
    public let minFreeRamGiB: Double
    public let minVramGiB: Double?
    public let minDiskGiB: Double
    public let defaultModel: LocalLLMModelSpec
    public let alternatives: [LocalLLMAlternativeSpec]?

    enum CodingKeys: String, CodingKey {
        case id
        case rank
        case label
        case minFreeRamGiB = "min_free_ram_gib"
        case minVramGiB = "min_vram_gib"
        case minDiskGiB = "min_disk_gib"
        case defaultModel = "default_model"
        case alternatives
    }
}

public enum LocalLLMTierCatalogError: Error, Equatable, Sendable {
    case missingBundledCatalog
    case pinMismatch(expected: String, actual: String)
    case unsupportedSchemaVersion(String)
}

public struct LocalLLMTierCatalog: Codable, Equatable, Sendable {
    public static let expectedSchemaVersion = "cassini-local-llm-tiers-v1"
    public static let pinnedUXCommit = "aa6a1aa4d63e3b8b57ec3a4fe08fdee4a312c5e7"
    public static let pinnedSHA256 = "9259ee07844e957da5d6e0223601401dd29fc2a573067d3d8d88d7ba89340fc2"

    public let schemaVersion: String
    public let updatedAt: String
    public let tiers: [LocalLLMTier]
    public let summaryPrompt: String?
    public let titleOnlyModel: LocalLLMTitleOnlyModelSpec?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
        case tiers
        case summaryPrompt = "summary_prompt"
        case titleOnlyModel = "title_only_model"
    }

    /// Returns `true` only for catalogued summary models, explicitly excluding
    /// the standalone `title_only_model` (e.g. `qwen3.5-0.8b-q4_k_m`).
    public func isEligibleSummaryModel(id: String) -> Bool {
        if let titleOnly = titleOnlyModel?.id, id == titleOnly {
            return false
        }
        return tiers.contains { tier in
            tier.defaultModel.id == id
                || tier.defaultModel.idHighRam == id
                || (tier.alternatives?.contains { $0.id == id } ?? false)
        }
    }

    /// Returns `true` only when `id` is an eligible summary model for `tierID`
    /// (excluding `title_only_model`).
    public func isEligibleSummaryModel(id: String, forTier tierID: String) -> Bool {
        if let titleOnly = titleOnlyModel?.id, id == titleOnly {
            return false
        }
        guard let tier = tiers.first(where: { $0.id == tierID }) else {
            return false
        }
        return tier.defaultModel.id == id
            || tier.defaultModel.idHighRam == id
            || (tier.alternatives?.contains { $0.id == id } ?? false)
    }

    public static func bundledData() throws -> Data {
        guard let url = Bundle.module.url(
            forResource: "local-llm-tiers",
            withExtension: "json",
            subdirectory: "Resources"
        ) ?? Bundle.module.url(forResource: "local-llm-tiers", withExtension: "json") else {
            throw LocalLLMTierCatalogError.missingBundledCatalog
        }
        return try Data(contentsOf: url)
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyBundledPin() throws -> String {
        let data = try bundledData()
        let actual = sha256Hex(of: data)
        guard actual == pinnedSHA256 else {
            throw LocalLLMTierCatalogError.pinMismatch(expected: pinnedSHA256, actual: actual)
        }
        return actual
    }

    public static func loadBundled(verifyPin: Bool = true) throws -> LocalLLMTierCatalog {
        let data = try bundledData()
        if verifyPin {
            let actual = sha256Hex(of: data)
            guard actual == pinnedSHA256 else {
                throw LocalLLMTierCatalogError.pinMismatch(expected: pinnedSHA256, actual: actual)
            }
        }
        let catalog = try JSONDecoder().decode(LocalLLMTierCatalog.self, from: data)
        guard catalog.schemaVersion == expectedSchemaVersion else {
            throw LocalLLMTierCatalogError.unsupportedSchemaVersion(catalog.schemaVersion)
        }
        return catalog
    }
}

// MARK: - Hardware Profile & macOS Probe

public struct HardwareProfile: Codable, Equatable, Sendable {
    public let osName: String
    public let arch: String
    public let cpuCores: Int
    public let totalRamGiB: Double
    public let freeRamGiB: Double?
    public let vramGiB: Double?
    public let freeDiskGiB: Double

    public init(
        osName: String = "Darwin",
        arch: String = HardwareProfile.currentArch,
        cpuCores: Int = max(1, ProcessInfo.processInfo.processorCount),
        totalRamGiB: Double,
        freeRamGiB: Double?,
        vramGiB: Double? = nil,
        freeDiskGiB: Double
    ) {
        self.osName = osName
        self.arch = arch
        self.cpuCores = max(1, cpuCores)
        self.totalRamGiB = totalRamGiB
        self.freeRamGiB = freeRamGiB
        self.vramGiB = vramGiB
        self.freeDiskGiB = freeDiskGiB
    }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

public enum MacOSHardwareProbe {
    private static let bytesPerGiB = Double(1024 * 1024 * 1024)

    /// Probe local macOS unified memory (physical + reclaimable VM pages) and disk headroom
    /// off the main actor so UI work is never blocked.
    public static func probe(
        diskPath: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> HardwareProfile {
        await Task.detached(priority: .utility) {
            probeSync(diskPath: diskPath)
        }.value
    }

    public static func probeSync(
        diskPath: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> HardwareProfile {
        let totalRamGiB = roundGiB(Double(ProcessInfo.processInfo.physicalMemory) / bytesPerGiB)
        let freeRamGiB = probeReclaimableMemoryGiB()
        let freeDiskGiB = probeFreeDiskGiB(at: diskPath)
        return HardwareProfile(
            osName: "Darwin",
            arch: HardwareProfile.currentArch,
            cpuCores: max(1, ProcessInfo.processInfo.processorCount),
            totalRamGiB: totalRamGiB,
            freeRamGiB: freeRamGiB,
            vramGiB: nil,
            freeDiskGiB: freeDiskGiB
        )
    }

    /// Compute available/reclaimable RAM in GiB from raw Mach `vm_statistics64`.
    /// Mach's `free_count` already includes `speculative_count` (per XNU `mach/vm_statistics.h`),
    /// so adding `speculative_count` would double-count speculative pages.
    public static func availableMemoryGiB(from stats: vm_statistics64, pageSize: vm_size_t) -> Double? {
        guard pageSize > 0 else { return nil }
        let reclaimablePages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        let bytes = Double(reclaimablePages) * Double(pageSize)
        return roundGiB(bytes / bytesPerGiB)
    }

    /// Query reclaimable/free RAM via Mach `HOST_VM_INFO64` (`free_count + inactive_count`,
    /// since Mach's `free_count` already includes `speculative_count`), matching `vm_stat`'s
    /// total reclaimable page count without spawning a subprocess.
    public static func probeReclaimableMemoryGiB() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return nil
        }

        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return nil
        }

        return availableMemoryGiB(from: stats, pageSize: pageSize)
    }

    /// Pure parser for `vm_stat` output (`Pages free` + `Pages inactive` + `Pages speculative`).
    /// `vm_stat` subtracts `speculative_count` from `free_count` before printing `Pages free`,
    /// so summing all three yields the same total as Mach's `free_count + inactive_count`.
    public static func parseVMStatFreeRamGiB(_ output: String) -> Double? {
        var pageSize: UInt64 = 4096
        if let match = output.firstMatch(of: /page size of (\d+) bytes/),
           let parsed = UInt64(match.1),
           parsed > 0 {
            pageSize = parsed
        }
        let keys = ["Pages free:", "Pages inactive:", "Pages speculative:"]
        var pages: UInt64 = 0
        var matched = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            for key in keys where line.hasPrefix(key) {
                if let match = line.firstMatch(of: /:\s*(\d+)/),
                   let count = UInt64(match.1) {
                    pages += count
                    matched = true
                }
            }
        }
        guard matched else { return nil }
        return roundGiB((Double(pages) * Double(pageSize)) / bytesPerGiB)
    }

    public static func probeFreeDiskGiB(at url: URL) -> Double {
        if let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important >= 0 {
                return roundGiB(Double(important) / bytesPerGiB)
            }
            if let available = values.volumeAvailableCapacity, available >= 0 {
                return roundGiB(Double(available) / bytesPerGiB)
            }
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return roundGiB(free.doubleValue / bytesPerGiB)
        }
        return 0.0
    }

    private static func roundGiB(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}

// MARK: - 3-Tier Hardware-Adaptive Selector

public enum LocalLLMTierSelectionStatus: Equatable, Sendable {
    case selected
    case insufficientResources
    case unknownRAM
}

public struct LocalLLMTierSelection: Equatable, Sendable {
    public let status: LocalLLMTierSelectionStatus
    public let tierID: String
    public let rank: Int
    public let label: String
    public let recommendedModel: String?
    public let quant: String?
    public let ctxSize: Int?
    public let kvCache: String?
    public let flashAttn: Bool
    public internal(set) var thinkingBudget: Int
    public let temperature: Double
    public let gpuBacked: Bool
    public let isUserOverride: Bool
    public let memoryWarning: Bool
    public let hardware: HardwareProfile
}

public enum LocalLLMTierSelector {
    public static func isEligible(_ tier: LocalLLMTier, for hardware: HardwareProfile) -> Bool {
        guard hardware.freeDiskGiB >= tier.minDiskGiB else {
            return false
        }
        let ramOK = hardware.freeRamGiB.map { $0 >= tier.minFreeRamGiB } ?? false
        let vramOK: Bool
        if let minVRAM = tier.minVramGiB, let vram = hardware.vramGiB {
            vramOK = vram >= minVRAM
        } else {
            vramOK = false
        }
        return ramOK || vramOK
    }

    /// Select the highest-ranked eligible tier, or apply an explicit user override
    /// (downward silently, upward with `memoryWarning = true`).
    public static func select(
        hardware: HardwareProfile,
        catalog: LocalLLMTierCatalog,
        overrideTierID: String? = nil
    ) -> LocalLLMTierSelection {
        let ranked = catalog.tiers.sorted { $0.rank > $1.rank }

        if let overrideTierID,
           let overridden = ranked.first(where: { $0.id == overrideTierID }) {
            let eligible = isEligible(overridden, for: hardware)
            return buildSelection(
                tier: overridden,
                hardware: hardware,
                isUserOverride: true,
                memoryWarning: !eligible
            )
        }

        if let chosen = ranked.first(where: { isEligible($0, for: hardware) }) {
            return buildSelection(
                tier: chosen,
                hardware: hardware,
                isUserOverride: false,
                memoryWarning: false
            )
        }

        let unknownRAM = hardware.freeRamGiB == nil && hardware.vramGiB == nil
        return LocalLLMTierSelection(
            status: unknownRAM ? .unknownRAM : .insufficientResources,
            tierID: unknownRAM ? "unknown-ram" : "cloud-or-too-constrained",
            rank: 0,
            label: unknownRAM
                ? "Available RAM unknown on this platform"
                : "Insufficient local RAM/disk for Tier 1",
            recommendedModel: nil,
            quant: nil,
            ctxSize: nil,
            kvCache: nil,
            flashAttn: false,
            thinkingBudget: 0,
            temperature: 0.0,
            gpuBacked: false,
            isUserOverride: false,
            memoryWarning: false,
            hardware: hardware
        )
    }

    private static func buildSelection(
        tier: LocalLLMTier,
        hardware: HardwareProfile,
        isUserOverride: Bool,
        memoryWarning: Bool
    ) -> LocalLLMTierSelection {
        let model = tier.defaultModel
        let gpuBacked: Bool
        if let minVRAM = tier.minVramGiB, let vram = hardware.vramGiB {
            gpuBacked = vram >= minVRAM
        } else {
            gpuBacked = false
        }

        // Check KV-cache precision against the memory actually backing inference:
        // discrete GPU VRAM when GPU-backed, host free RAM otherwise.
        let kvBackingGiB = gpuBacked ? hardware.vramGiB : hardware.freeRamGiB
        let kvThresholdGiB = gpuBacked
            ? (model.highVramThresholdGiB ?? model.highRamThresholdGiB)
            : model.highRamThresholdGiB

        var kvCache = model.kvCache
        var recommendedModel = model.id
        if let highKV = model.kvCacheHighRam,
           let threshold = kvThresholdGiB,
           let backing = kvBackingGiB,
           backing >= threshold {
            kvCache = highKV
            if let highID = model.idHighRam {
                recommendedModel = highID
            }
        }

        return LocalLLMTierSelection(
            status: .selected,
            tierID: tier.id,
            rank: tier.rank,
            label: tier.label,
            recommendedModel: recommendedModel,
            quant: model.quant,
            ctxSize: model.ctxSize,
            kvCache: kvCache,
            flashAttn: model.flashAttn,
            thinkingBudget: model.thinkingBudget,
            temperature: model.temperature,
            gpuBacked: gpuBacked,
            isUserOverride: isUserOverride,
            memoryWarning: memoryWarning,
            hardware: hardware
        )
    }
}

// MARK: - llama-server Command & Native Reasoning Control

public enum LlamaServerLaunchConfig {
    /// Build `llama-server` CLI arguments enforcing `-ctk`/`-ctv` KV-cache quantization,
    /// `-fa on`, and explicit `--reasoning` / `--reasoning-budget` / `--reasoning-format` flags.
    public static func buildArguments(
        binary: String = "llama-server",
        modelPath: String,
        port: Int,
        host: String = "127.0.0.1",
        ctxSize: Int = 24576,
        kvCache: String = "q8_0",
        flashAttn: Bool = true,
        gpuLayers: Int = -1,
        threads: Int? = nil,
        thinkingBudget: Int? = 0,
        extraArgs: [String] = []
    ) -> [String] {
        var cmd = [
            binary,
            "-m", modelPath,
            "--host", host,
            "--port", String(port),
            "-c", String(ctxSize),
            "-ngl", String(gpuLayers),
        ]
        if !kvCache.isEmpty && kvCache.lowercased() != "f16" {
            cmd.append(contentsOf: ["-ctk", kvCache, "-ctv", kvCache])
        }
        cmd.append(contentsOf: ["-fa", flashAttn ? "on" : "off"])
        if let threads, threads > 0 {
            cmd.append(contentsOf: ["-t", String(threads)])
        }

        let explicitFlags = Set(
            extraArgs
                .filter { $0.hasPrefix("-") }
                .map { String($0.split(separator: "=", maxSplits: 1)[0]) }
        )
        if let thinkingBudget {
            if thinkingBudget == 0 {
                if !explicitFlags.contains("--reasoning") && !explicitFlags.contains("-rea") {
                    cmd.append(contentsOf: ["--reasoning", "off"])
                }
                if !explicitFlags.contains("--reasoning-budget") {
                    cmd.append(contentsOf: ["--reasoning-budget", "0"])
                }
            } else {
                if !explicitFlags.contains("--reasoning") && !explicitFlags.contains("-rea") {
                    cmd.append(contentsOf: ["--reasoning", "on"])
                }
                if !explicitFlags.contains("--reasoning-budget") {
                    cmd.append(contentsOf: ["--reasoning-budget", String(thinkingBudget)])
                }
                if !explicitFlags.contains("--reasoning-format") {
                    cmd.append(contentsOf: ["--reasoning-format", "deepseek"])
                }
            }
        }
        cmd.append(contentsOf: extraArgs)
        return cmd
    }

    public static func buildArguments(
        binary: String = "llama-server",
        modelPath: String,
        port: Int,
        host: String = "127.0.0.1",
        selection: LocalLLMTierSelection,
        gpuLayers: Int = -1,
        threads: Int? = nil,
        extraArgs: [String] = []
    ) -> [String] {
        buildArguments(
            binary: binary,
            modelPath: modelPath,
            port: port,
            host: host,
            ctxSize: selection.ctxSize ?? 24576,
            kvCache: selection.kvCache ?? "q8_0",
            flashAttn: selection.flashAttn,
            gpuLayers: gpuLayers,
            threads: threads,
            thinkingBudget: selection.thinkingBudget,
            extraArgs: extraArgs
        )
    }

    /// Compute `effective_max_tokens = max_tokens + N` when `thinking_budget > 0`.
    public static func effectiveMaxTokens(baseMaxTokens: Int, thinkingBudget: Int?) -> Int {
        guard let thinkingBudget, thinkingBudget > 0 else {
            return baseMaxTokens
        }
        return baseMaxTokens + thinkingBudget
    }

    /// Compute `chat_template_kwargs` for OpenAI-compatible chat completion requests.
    public static func chatTemplateKwargs(thinkingBudget: Int?) -> [String: Bool]? {
        guard let thinkingBudget else { return nil }
        return ["enable_thinking": thinkingBudget != 0]
    }
}
