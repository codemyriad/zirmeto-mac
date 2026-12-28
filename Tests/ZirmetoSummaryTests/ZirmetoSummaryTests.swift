// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
import ZirmetoLibrary
@testable import ZirmetoSummary

// MARK: - Deterministic Mock Backend

private actor MockLLMBackend: LocalLLMBackend {
    nonisolated let modelName: String
    private var responses: [LLMCompletionResponse]
    private(set) var recordedRequests: [LLMCompletionRequest] = []

    init(modelName: String = "mock-gemma-4", responses: [LLMCompletionResponse]) {
        self.modelName = modelName
        self.responses = responses
    }

    func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse {
        recordedRequests.append(request)
        guard !responses.isEmpty else {
            return LLMCompletionResponse(content: "", finishReason: "stop", model: modelName)
        }
        return responses.removeFirst()
    }
}

private let validEnglishSummary = """
# Meeting Summary

## Overview

Alice and Bob reviewed the Q3 billing migration and confirmed the rollout schedule for next Tuesday.

## Key Points

- Stripe webhook retries will be capped at five attempts before alerting on-call.
- The legacy invoice exporter stays read-only until August 15.

## Decisions

- Ship the Q3 billing migration on Tuesday morning instead of Friday afternoon.

## Action Items

- [ ] Alice - publish the webhook retry runbook by Monday.
- [ ] Bob - archive the legacy invoice job after August 15.

## Open Questions

None.

## Next Step

Alice will share the runbook link in the release channel before Tuesday's cutover.
"""

// MARK: - Tests

final class ZirmetoSummaryTests: XCTestCase {

    // MARK: 1. Vendored Tier Catalog & SHA-256 Pin

    func testVendoredTierCatalogMatchesPinnedSHA256() throws {
        let actual = try LocalLLMTierCatalog.verifyBundledPin()
        XCTAssertEqual(actual, LocalLLMTierCatalog.pinnedSHA256)

        let catalog = try LocalLLMTierCatalog.loadBundled(verifyPin: true)
        XCTAssertEqual(catalog.schemaVersion, LocalLLMTierCatalog.expectedSchemaVersion)
        XCTAssertEqual(catalog.tiers.map(\.id), ["quality", "balanced", "low-ram"])
    }

    // MARK: 2. 3-Tier Hardware-Adaptive Selector & macOS Probe

    func testTierSelectionAcrossHardwareProfiles() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled()

        // Tier 1: Low-RAM (8 GB laptop, 4.0 GiB free RAM)
        let lowRam = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 8.0, freeRamGiB: 4.0, freeDiskGiB: 10.0),
            catalog: catalog
        )
        XCTAssertEqual(lowRam.status, .selected)
        XCTAssertEqual(lowRam.tierID, "low-ram")
        XCTAssertEqual(lowRam.recommendedModel, "gemma-4-e2b-it-iq4_xs")
        XCTAssertEqual(lowRam.kvCache, "q8_0")
        XCTAssertTrue(lowRam.flashAttn)
        XCTAssertEqual(lowRam.thinkingBudget, 512)

        // Tier 2: Balanced (16 GB laptop, 8.5 GiB free RAM -> q4_0 KV)
        let balanced = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: 8.5, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(balanced.status, .selected)
        XCTAssertEqual(balanced.tierID, "balanced")
        XCTAssertEqual(balanced.recommendedModel, "gemma-4-e4b-it-q4_k_m")
        XCTAssertEqual(balanced.kvCache, "q4_0")

        // Tier 2: Balanced with high RAM
        let balancedHigh = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: 11.0, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(balancedHigh.status, .selected)
        XCTAssertEqual(balancedHigh.tierID, "balanced")
        XCTAssertEqual(balancedHigh.recommendedModel, "gemma-4-e4b-it-q4_k_m")
        XCTAssertEqual(balancedHigh.kvCache, "q4_0")

        // Tier 2: GPU-backed 8 GB VRAM with 12 GiB host RAM
        let gpuBacked = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 32.0, freeRamGiB: 12.0, vramGiB: 7.5, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(gpuBacked.status, .selected)
        XCTAssertEqual(gpuBacked.tierID, "balanced")
        XCTAssertTrue(gpuBacked.gpuBacked)
        XCTAssertEqual(gpuBacked.kvCache, "q4_0")
        XCTAssertEqual(gpuBacked.recommendedModel, "gemma-4-e4b-it-q4_k_m")

        // Tier 3: Workstation / >= 24 GB Mac (16.0 GiB free unified RAM, 25 GiB disk)
        let workstation = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 36.0, freeRamGiB: 16.0, freeDiskGiB: 25.0),
            catalog: catalog
        )
        XCTAssertEqual(workstation.status, .selected)
        XCTAssertEqual(workstation.tierID, "quality")
        XCTAssertEqual(workstation.recommendedModel, "gemma-4-26b-a4b-it-thinking-ud-iq2_m")
        XCTAssertEqual(workstation.kvCache, "q8_0")
        XCTAssertEqual(workstation.thinkingBudget, 1536)
    }

    func testSafeDowngradeOnLowDiskAndInsufficientResources() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled()

        // Plenty of RAM (18 GiB), but only 7.0 GiB disk -> downgrades from quality to balanced
        let diskToBalanced = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 32.0, freeRamGiB: 18.0, freeDiskGiB: 7.0),
            catalog: catalog
        )
        XCTAssertEqual(diskToBalanced.tierID, "balanced")

        // Plenty of RAM (18 GiB), only 4.0 GiB disk -> downgrades to low-ram
        let diskToLowRam = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 32.0, freeRamGiB: 18.0, freeDiskGiB: 4.0),
            catalog: catalog
        )
        XCTAssertEqual(diskToLowRam.tierID, "low-ram")

        // Below Tier 1 disk floor
        let tooLittleDisk = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 32.0, freeRamGiB: 18.0, freeDiskGiB: 2.0),
            catalog: catalog
        )
        XCTAssertEqual(tooLittleDisk.status, .insufficientResources)
        XCTAssertNil(tooLittleDisk.recommendedModel)

        // Below Tier 1 RAM floor
        let tooLittleRam = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 8.0, freeRamGiB: 2.5, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(tooLittleRam.status, .insufficientResources)
        XCTAssertNil(tooLittleRam.recommendedModel)

        // Unknown RAM
        let unknown = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 0.0, freeRamGiB: nil, vramGiB: nil, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(unknown.status, .unknownRAM)
        XCTAssertEqual(unknown.tierID, "unknown-ram")
    }

    func testUserTierOverrideSetsMemoryWarningOnlyOnUpwardOverride() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled()
        let mac16 = HardwareProfile(totalRamGiB: 16.0, freeRamGiB: 8.5, freeDiskGiB: 20.0)

        let downward = LocalLLMTierSelector.select(hardware: mac16, catalog: catalog, overrideTierID: "low-ram")
        XCTAssertEqual(downward.tierID, "low-ram")
        XCTAssertTrue(downward.isUserOverride)
        XCTAssertFalse(downward.memoryWarning)

        let upward = LocalLLMTierSelector.select(hardware: mac16, catalog: catalog, overrideTierID: "quality")
        XCTAssertEqual(upward.tierID, "quality")
        XCTAssertTrue(upward.isUserOverride)
        XCTAssertTrue(upward.memoryWarning)
    }

    func testVMStatParserAndOffMainActorProbe() async {
        let sampleVMStat = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                               131072.
        Pages active:                             524288.
        Pages inactive:                           262144.
        Pages speculative:                        131072.
        """
        // (131072 + 262144 + 131072) * 16384 = 524288 * 16384 = 8 GiB
        XCTAssertEqual(MacOSHardwareProbe.parseVMStatFreeRamGiB(sampleVMStat), 8.0)
        XCTAssertNil(MacOSHardwareProbe.parseVMStatFreeRamGiB("invalid output"))

        let probed = await MacOSHardwareProbe.probe()
        XCTAssertEqual(probed.osName, "Darwin")
        XCTAssertGreaterThan(probed.totalRamGiB, 0.0)
        XCTAssertGreaterThanOrEqual(probed.cpuCores, 1)
    }

    func testMachAndVMStatAvailableMemoryParityAcrossTierAndKVBoundaries() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled()
        let pageSize: vm_size_t = 16384 // 16 KiB Apple Silicon page size (65536 pages = 1 GiB)

        // Scenario 1: 6.80 GiB available with 1.00 GiB speculative.
        // Mach free_count (183501 = 2.80 GiB) ALREADY includes speculative_count (65536 = 1.00 GiB).
        // vm_stat displays Pages free = free_count - speculative_count (117965 = 1.80 GiB).
        // Double-counting speculative would yield 7.80 GiB and unsafely pick Balanced (7.3 GiB RSS).
        var statsLow = vm_statistics64()
        statsLow.free_count = 183_501
        statsLow.inactive_count = 262_144
        statsLow.speculative_count = 65_536

        let vmStatLow = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                               117965.
        Pages active:                             524288.
        Pages inactive:                           262144.
        Pages speculative:                         65536.
        """

        let machLowGiB = MacOSHardwareProbe.availableMemoryGiB(from: statsLow, pageSize: pageSize)
        let vmStatLowGiB = MacOSHardwareProbe.parseVMStatFreeRamGiB(vmStatLow)
        XCTAssertEqual(machLowGiB, 6.8)
        XCTAssertEqual(vmStatLowGiB, 6.8)

        let selMachLow = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: machLowGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        let selVMStatLow = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: vmStatLowGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(selMachLow, selVMStatLow)
        XCTAssertEqual(selMachLow.tierID, "low-ram")
        XCTAssertEqual(selMachLow.kvCache, "q8_0")

        // Scenario 2: 10.00 GiB available with 1.00 GiB speculative.
        // Balanced uses q4_0 at both memory levels.
        var statsMid = vm_statistics64()
        statsMid.free_count = 262_144       // 4.00 GiB (includes 1.00 GiB speculative)
        statsMid.inactive_count = 393_216   // 6.00 GiB
        statsMid.speculative_count = 65_536 // 1.00 GiB

        let vmStatMid = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                               196608.
        Pages active:                             327680.
        Pages inactive:                           393216.
        Pages speculative:                         65536.
        """

        let machMidGiB = MacOSHardwareProbe.availableMemoryGiB(from: statsMid, pageSize: pageSize)
        let vmStatMidGiB = MacOSHardwareProbe.parseVMStatFreeRamGiB(vmStatMid)
        XCTAssertEqual(machMidGiB, 10.0)
        XCTAssertEqual(vmStatMidGiB, 10.0)

        let selMachMid = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: machMidGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        let selVMStatMid = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 16.0, freeRamGiB: vmStatMidGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(selMachMid, selVMStatMid)
        XCTAssertEqual(selMachMid.tierID, "balanced")
        XCTAssertEqual(selMachMid.kvCache, "q4_0")
        XCTAssertEqual(selMachMid.recommendedModel, "gemma-4-e4b-it-q4_k_m")

        // Scenario 3: 11.00 GiB available with 1.00 GiB speculative.
        var statsHigh = vm_statistics64()
        statsHigh.free_count = 327_680       // 5.00 GiB (includes 1.00 GiB speculative)
        statsHigh.inactive_count = 393_216   // 6.00 GiB
        statsHigh.speculative_count = 65_536 // 1.00 GiB

        let vmStatHigh = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                               262144.
        Pages active:                             262144.
        Pages inactive:                           393216.
        Pages speculative:                         65536.
        """

        let machHighGiB = MacOSHardwareProbe.availableMemoryGiB(from: statsHigh, pageSize: pageSize)
        let vmStatHighGiB = MacOSHardwareProbe.parseVMStatFreeRamGiB(vmStatHigh)
        XCTAssertEqual(machHighGiB, 11.0)
        XCTAssertEqual(vmStatHighGiB, 11.0)

        let selMachHigh = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 24.0, freeRamGiB: machHighGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        let selVMStatHigh = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 24.0, freeRamGiB: vmStatHighGiB, freeDiskGiB: 20.0),
            catalog: catalog
        )
        XCTAssertEqual(selMachHigh, selVMStatHigh)
        XCTAssertEqual(selMachHigh.tierID, "balanced")
        XCTAssertEqual(selMachHigh.kvCache, "q4_0")
        XCTAssertEqual(selMachHigh.recommendedModel, "gemma-4-e4b-it-q4_k_m")
    }

    // MARK: 3. llama-server CLI Arguments & Native Reasoning Control

    func testLlamaServerArgumentsForNonThinkingAndThinkingTiers() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled()
        let lowRam = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 8.0, freeRamGiB: 4.0, freeDiskGiB: 10.0),
            catalog: catalog
        )
        let argsLow = LlamaServerLaunchConfig.buildArguments(
            modelPath: "/models/e2b.gguf",
            port: 8081,
            selection: lowRam
        )
        XCTAssertTrue(argsLow.contains("-ctk"))
        XCTAssertTrue(argsLow.contains("-ctv"))
        XCTAssertTrue(argsLow.contains("q8_0"))
        XCTAssertTrue(argsLow.contains("-fa"))
        XCTAssertTrue(argsLow.contains("on"))
        XCTAssertTrue(argsLow.contains("--reasoning"))
        XCTAssertTrue(argsLow.contains("--reasoning-format"))
        XCTAssertTrue(argsLow.contains("--reasoning-budget"))
        XCTAssertTrue(argsLow.contains("512"))
        XCTAssertEqual(LlamaServerLaunchConfig.chatTemplateKwargs(thinkingBudget: 0), ["enable_thinking": false])
        XCTAssertEqual(LlamaServerLaunchConfig.effectiveMaxTokens(baseMaxTokens: 1600, thinkingBudget: 0), 1600)

        let tier3 = LocalLLMTierSelector.select(
            hardware: HardwareProfile(totalRamGiB: 36.0, freeRamGiB: 18.0, freeDiskGiB: 30.0),
            catalog: catalog
        )
        let argsTier3 = LlamaServerLaunchConfig.buildArguments(
            modelPath: "/models/26b.gguf",
            port: 8082,
            selection: tier3
        )
        XCTAssertTrue(argsTier3.contains("-ctk"))
        XCTAssertTrue(argsTier3.contains("-ctv"))
        XCTAssertTrue(argsTier3.contains("q8_0"))
        XCTAssertTrue(argsTier3.contains("--reasoning"))
        XCTAssertTrue(argsTier3.contains("on"))
        XCTAssertTrue(argsTier3.contains("--reasoning-budget"))
        XCTAssertTrue(argsTier3.contains("1536"))
        XCTAssertTrue(argsTier3.contains("--reasoning-format"))
        XCTAssertTrue(argsTier3.contains("deepseek"))
        XCTAssertEqual(LlamaServerLaunchConfig.chatTemplateKwargs(thinkingBudget: 1024), ["enable_thinking": true])
        XCTAssertEqual(LlamaServerLaunchConfig.effectiveMaxTokens(baseMaxTokens: 1600, thinkingBudget: 1024), 2624)

        // A non-thinking launch with explicit f16 omits the cache precision flags.
        let argsF16 = LlamaServerLaunchConfig.buildArguments(
            modelPath: "/models/e4b.gguf", port: 8083, kvCache: "f16", thinkingBudget: 0
        )
        XCTAssertTrue(argsF16.contains("off"))
        XCTAssertTrue(argsF16.contains("0"))
        XCTAssertFalse(argsF16.contains("--reasoning-format"))
        XCTAssertFalse(argsF16.contains("-ctk"))
        XCTAssertFalse(argsF16.contains("-ctv"))
        XCTAssertTrue(argsF16.contains("-fa"))
    }

    // MARK: 4. strict-v3 Prompt, Verifier, Placeholder Echo Rejection & Conditional Repair

    func testStrictV3PromptStructureAndSpeakerRoster() throws {
        let transcript = """
        [00:00:05] Dr. O'Connor: Welcome everyone to the Q3 billing migration review.
        [00:00:18] Élodie: Let's cancel the Friday deploy and move it to Tuesday morning.
        """
        let compiled = try TranscriptCompiler.compile(transcript)
        XCTAssertEqual(compiled.speakers, ["Dr. O'Connor", "Élodie"])
        XCTAssertFalse(compiled.compressed)

        let messages = SummaryHarness.buildSummaryMessages(compiled: compiled)
        XCTAssertEqual(messages.count, 2)
        let system = messages[0].content
        XCTAssertTrue(system.contains("Template:"))
        for heading in SummaryContract.requiredHeadings {
            XCTAssertTrue(system.contains(heading), "Missing heading \(heading) in strict-v3 prompt")
        }
        XCTAssertTrue(system.contains("Dr. O'Connor, Élodie"))
        XCTAssertTrue(system.contains("cancelled, postponed, or reversed"))
        XCTAssertTrue(system.contains("NEVER infer or invent tasks"))
    }

    func testSanitizerStripsReasoningAndCodeFences() {
        let raw = """
        <think>
        # Meeting Summary
        Draft inside thought block that must never leak.
        </think>
        Here is your summary:
        ```markdown
        \(validEnglishSummary)
        ```
        """
        let cleaned = SummarySanitizer.sanitizeSummary(raw)
        XCTAssertTrue(cleaned.hasPrefix("# Meeting Summary"))
        XCTAssertFalse(cleaned.contains("Draft inside thought block"))
        XCTAssertFalse(cleaned.contains("```"))
        XCTAssertTrue(SummaryVerifier.verify(cleaned).ok)
    }

    func testVerifierRejectsPlaceholdersMissingHeadingsLoopsAndTruncation() {
        XCTAssertTrue(SummaryVerifier.verify(validEnglishSummary).ok)

        // Echoed template placeholders
        let echoedTemplate = SummaryContract.zirmetoTemplate.replacingOccurrences(of: "Template:\n\n", with: "")
        let placeholderVer = SummaryVerifier.verify(echoedTemplate)
        XCTAssertFalse(placeholderVer.ok)
        XCTAssertTrue(placeholderVer.echoedPlaceholders)

        // Truncation (finish_reason == "length")
        let truncatedVer = SummaryVerifier.verify(validEnglishSummary, finishReason: "length")
        XCTAssertFalse(truncatedVer.ok)
        XCTAssertTrue(truncatedVer.truncated)

        // Missing heading
        let missingNext = validEnglishSummary.replacingOccurrences(of: "## Next Step", with: "## Follow-up")
        let missingVer = SummaryVerifier.verify(missingNext)
        XCTAssertFalse(missingVer.ok)
        XCTAssertEqual(missingVer.missingHeadings, ["## Next Step"])

        // Repetition loop (4+ identical non-trivial lines)
        let loopLine = "- Alice will verify the Stripe webhook retry policy before Monday."
        let looped = validEnglishSummary.replacingOccurrences(
            of: "- Stripe webhook retries will be capped at five attempts before alerting on-call.",
            with: Array(repeating: loopLine, count: 4).joined(separator: "\n")
        )
        let loopVer = SummaryVerifier.verify(looped)
        XCTAssertFalse(loopVer.ok)
        XCTAssertNotNil(loopVer.degenerateLoop)

        // Consecutive 4-word span repetition 3x
        let spanLoop = validEnglishSummary.replacingOccurrences(
            of: "Alice will share the runbook link in the release channel before Tuesday's cutover.",
            with: "share the runbook link share the runbook link share the runbook link"
        )
        let spanVer = SummaryVerifier.verify(spanLoop)
        XCTAssertFalse(spanVer.ok)
        XCTAssertNotNil(spanVer.degenerateLoop)
    }

    func testSummaryHarnessHappyPathZeroOverheadAndSinglePassRepair() async throws {
        let compiled = try TranscriptCompiler.compile("Alice: We agreed to ship on Tuesday.\nBob: Agreed, I will publish the runbook.")

        // Happy path: 1 pass, temp=0.0, no repeat_penalty, explicit enable_thinking=false
        let happyBackend = MockLLMBackend(responses: [
            LLMCompletionResponse(content: validEnglishSummary, finishReason: "stop", promptTokens: 200, completionTokens: 120, elapsedMs: 45),
        ])
        let happy = try await SummaryHarness.summarize(backend: happyBackend, compiled: compiled, thinkingBudget: 0)
        XCTAssertTrue(happy.verification.ok)
        XCTAssertEqual(happy.passes, 1)
        XCTAssertFalse(happy.repaired)
        let happyReqs = await happyBackend.recordedRequests
        XCTAssertEqual(happyReqs.count, 1)
        XCTAssertEqual(happyReqs[0].temperature, 0.0)
        XCTAssertNil(happyReqs[0].repeatPenalty)
        XCTAssertEqual(happyReqs[0].thinkingBudget, 0)
        XCTAssertEqual(happyReqs[0].chatTemplateKwargs, ["enable_thinking": false])

        // Repair path: pass 1 echoes template placeholders -> pass 2 repairs and succeeds
        let echoed = SummaryContract.zirmetoTemplate.replacingOccurrences(of: "Template:\n\n", with: "")
        let repairBackend = MockLLMBackend(responses: [
            LLMCompletionResponse(content: echoed, finishReason: "stop", promptTokens: 200, completionTokens: 100, elapsedMs: 30),
            LLMCompletionResponse(content: validEnglishSummary, finishReason: "stop", promptTokens: 260, completionTokens: 120, elapsedMs: 40),
        ])
        let repaired = try await SummaryHarness.summarize(backend: repairBackend, compiled: compiled, thinkingBudget: 1024)
        XCTAssertTrue(repaired.verification.ok)
        XCTAssertEqual(repaired.passes, 2)
        XCTAssertTrue(repaired.repaired)
        let repairReqs = await repairBackend.recordedRequests
        XCTAssertEqual(repairReqs.count, 2)
        XCTAssertEqual(repairReqs[0].maxTokens, 2624) // 1600 + 1024 thinking budget
        XCTAssertEqual(repairReqs[0].chatTemplateKwargs, ["enable_thinking": true])
        XCTAssertNil(repairReqs[1].repeatPenalty) // no repetition loop -> nil

        // Repetition loop triggers repeatPenalty = 1.12 on repair pass
        let loopLine = "- Alice will verify the Stripe webhook retry policy before Monday."
        let looped = validEnglishSummary.replacingOccurrences(
            of: "- Stripe webhook retries will be capped at five attempts before alerting on-call.",
            with: Array(repeating: loopLine, count: 4).joined(separator: "\n")
        )
        let loopBackend = MockLLMBackend(responses: [
            LLMCompletionResponse(content: looped, finishReason: "stop"),
            LLMCompletionResponse(content: validEnglishSummary, finishReason: "stop"),
        ])
        let loopRepaired = try await SummaryHarness.summarize(backend: loopBackend, compiled: compiled, thinkingBudget: 0)
        XCTAssertTrue(loopRepaired.verification.ok)
        let loopReqs = await loopBackend.recordedRequests
        XCTAssertEqual(loopReqs.count, 2)
        XCTAssertEqual(loopReqs[1].repeatPenalty, 1.12)
    }

    // MARK: 5. 2-Stage Progressive Titles

    func testProgressiveTitleAntiGenericFilteringAndRanking() {
        // Generic fillers in EN/IT/FR/CJK are rejected
        XCTAssertFalse(TitleValidator.validate("Weekly Sync").valid)
        XCTAssertFalse(TitleValidator.validate("Meeting Summary").valid)
        XCTAssertFalse(TitleValidator.validate("Riunione settimanale").valid)
        XCTAssertFalse(TitleValidator.validate("Réunion d'équipe").valid)
        XCTAssertFalse(TitleValidator.validate("会議要約").valid)

        // Speaker-only title is rejected
        XCTAssertFalse(TitleValidator.validate("Alice and Bob Sync", speakers: ["Alice", "Bob"]).valid)

        // Specific multilingual titles pass and rank by specificity score
        let pickedEN = TitleValidator.pickBestTitle(
            candidates: [
                "Weekly Sync",
                "Billing Migration",
                "Q3 Stripe Billing Migration Rollout",
            ],
            speakers: ["Alice", "Bob"]
        )
        XCTAssertEqual(pickedEN, "Q3 Stripe Billing Migration Rollout")

        let pickedIT = TitleValidator.pickBestTitle(
            candidates: [
                "Riunione settimanale",
                "Migrazione fatturazione Stripe Q3",
            ],
            speakers: ["Marco", "Giulia"]
        )
        XCTAssertEqual(pickedIT, "Migrazione fatturazione Stripe Q3")

        let pickedCJK = TitleValidator.pickBestTitle(
            candidates: [
                "会議要約",
                "決済システム移行計画の承認",
            ]
        )
        XCTAssertEqual(pickedCJK, "決済システム移行計画の承認")
    }

    func testTwoStageProgressiveTitlePipeline() async throws {
        let transcript = """
        Alice: Let's finalize the Q3 Stripe billing migration and webhook retry policy.
        Bob: Agreed, we will cut over on Tuesday morning and archive the legacy invoice job.
        """
        let backend = MockLLMBackend(responses: [
            // Stage 1: instant draft title
            LLMCompletionResponse(
                content: #"{"title_candidates": ["Weekly Sync", "Stripe Billing Migration", "Q3 Billing Cutover"], "best_title": "Stripe Billing Migration"}"#,
                finishReason: "stop",
                elapsedMs: 12
            ),
            // Summary pass
            LLMCompletionResponse(
                content: validEnglishSummary,
                finishReason: "stop",
                elapsedMs: 55
            ),
            // Stage 2: refined 3-candidate JSON title
            LLMCompletionResponse(
                content: #"{"candidates": ["Team Update", "Billing Migration Plan", "Q3 Stripe Billing Migration Cutover"]}"#,
                finishReason: "stop",
                elapsedMs: 18
            ),
        ])

        actor CallbackRecorder {
            var titles: [String] = []
            func record(_ title: String) { titles.append(title) }
        }
        let recorder = CallbackRecorder()

        let result = try await SummaryPipeline.run(
            backend: backend,
            transcript: transcript,
            runInstantTitle: true,
            onInstantTitle: { title in await recorder.record(title) }
        )

        let instantDelivered = await recorder.titles
        XCTAssertEqual(instantDelivered, ["Stripe Billing Migration"])
        XCTAssertEqual(result.titles.instantTitle, "Stripe Billing Migration")
        XCTAssertEqual(result.titles.refinedTitle, "Q3 Stripe Billing Migration Cutover")
        XCTAssertTrue(result.summary.verification.ok)
        XCTAssertEqual(result.summary.passes, 1)
    }

    // MARK: 6. Thermal & Memory-Pressure Lifecycle + Long-Input Scaling (Bug Class #1)

    func testLifecycleYieldsOnMemoryAndThermalPressureAndResumesWhenBothClear() async {
        actor ReleaseCounter {
            var count = 0
            func increment() { count += 1 }
        }
        let releases = ReleaseCounter()
        let controller = LocalLLMLifecycleController(onReleaseMemory: {
            await releases.increment()
        })

        let initialCanRun = await controller.canRunInference
        XCTAssertTrue(initialCanRun)

        let dummyTask = Task<Void, Never> {
            await withTaskCancellationHandler {
                while !Task.isCancelled {
                    await Task.yield()
                }
            } onCancel: {}
        }
        await controller.registerActiveTask(dummyTask)

        // Memory pressure warning cancels active task and releases memory
        await controller.updateMemoryPressure(.warning)
        XCTAssertTrue(dummyTask.isCancelled)
        let canRunUnderMem = await controller.canRunInference
        XCTAssertFalse(canRunUnderMem)
        let releaseCount1 = await releases.count
        XCTAssertEqual(releaseCount1, 1)

        // Thermal state serious keeps it paused even if memory recovers
        await controller.updateThermalState(.serious)
        await controller.updateMemoryPressure(.normal)
        let canRunUnderThermal = await controller.canRunInference
        XCTAssertFalse(canRunUnderThermal)

        // Resumes only once both memory and thermal conditions recover
        await controller.updateThermalState(.fair)
        let canRunRecovered = await controller.canRunInference
        XCTAssertTrue(canRunRecovered)
    }

    func testLongTranscriptExtractionAndSketchStayLinear() {
        // 100k-word transcript (~11-hour meeting, Bug Class #1) without wall-clock sleeps (D88)
        let turn = "[00:12:34] Alice: We reviewed the quarterly deployment checklist and verified every service migration step in detail.\n"
        let transcript = String(repeating: turn, count: 6500) // ~104k words
        let speakers = TranscriptCompiler.extractSpeakers(transcript)
        XCTAssertEqual(speakers, ["Alice"])

        let sketch = ProgressiveTitleEngine.buildTitleSketch(transcript, maxTokens: 750)
        XCTAssertFalse(sketch.isEmpty)
        XCTAssertLessThanOrEqual(sketch.utf8.count, 3200)
    }

    // MARK: 7. Decision-Preserving Overflow Compression & Explicit Budget Failure

    private func makeFortyKTranscriptWithMiddleCancellation() -> String {
        var lines: [String] = []
        lines.append("Alice: Hello everyone.")
        lines.append("Alice: We agreed to ship the billing deployment this Friday.")
        // Pad first half with non-decision background chatter (~20 KB)
        for i in 0..<180 {
            lines.append("Bob: We walked through the dashboard styling and spacing notes for panel variant \(i) during the walkthrough.")
        }
        // Critical middle: cancellation + reply + accepted action item
        lines.append("Bob: Actually let's cancel the billing deployment and postpone the rollout until next Tuesday.")
        lines.append("Alice: Agreed.")
        lines.append("Carol: Can Dan take ownership of the rollback checklist before Monday?")
        lines.append("Dan: Yes.")
        // Pad second half with non-decision background chatter (~20 KB)
        for i in 180..<360 {
            lines.append("Alice: The icon alignment and typography spacing looked consistent across the staging preview screens in pass \(i).")
        }
        lines.append("Bob: Thanks everyone.")
        return lines.joined(separator: "\n")
    }

    func testOverflowCompilationPreservesMiddleCancellationsAndAcceptedActions() throws {
        let transcript = makeFortyKTranscriptWithMiddleCancellation()
        XCTAssertGreaterThan(transcript.utf8.count, 38_000)

        // Tight budget forces compression while leaving room for protected turns + salient context.
        let compiled = try TranscriptCompiler.compile(
            transcript,
            ctxSize: 8_000,
            maxOutputTokens: 1_600,
            thinkingBudget: 0
        )
        XCTAssertTrue(compiled.compressed)
        XCTAssertLessThan(compiled.estimatedTokens, compiled.originalEstimatedTokens)
        XCTAssertTrue(compiled.text.contains("ship the billing deployment this Friday"))
        XCTAssertTrue(compiled.text.contains("cancel the billing deployment and postpone the rollout until next Tuesday"))
        XCTAssertTrue(compiled.text.contains("Alice: Agreed."))
        XCTAssertTrue(compiled.text.contains("Can Dan take ownership of the rollback checklist before Monday?"))
        XCTAssertTrue(compiled.text.contains("Dan: Yes."))
        // Edge small-talk trimmed
        XCTAssertFalse(compiled.text.contains("Alice: Hello everyone."))
        XCTAssertFalse(compiled.text.contains("Bob: Thanks everyone."))
    }

    func testRepairPromptUsesDecisionPreservingCompressionOnOverflow() throws {
        let transcript = makeFortyKTranscriptWithMiddleCancellation()
        // Compile with a generous budget so compiled.text is still the full ~40 KB transcript.
        let uncompressed = try TranscriptCompiler.compile(
            transcript,
            ctxSize: 60_000,
            maxOutputTokens: 1_600,
            thinkingBudget: 0
        )
        XCTAssertFalse(uncompressed.compressed)

        let verification = SummaryVerifier.verify("# Meeting Summary\n\n## Overview\nIncomplete.", finishReason: "stop")
        XCTAssertFalse(verification.ok)

        // Build repair prompt under a tight ctxSize that forces source transcript compression.
        let messages = try SummaryHarness.buildRepairMessages(
            compiled: uncompressed,
            draft: "# Meeting Summary\n\n## Overview\nIncomplete.",
            verification: verification,
            ctxSize: 8_000,
            maxOutputTokens: 1_600
        )
        XCTAssertEqual(messages.count, 2)
        let repairUser = messages[1].content
        XCTAssertTrue(repairUser.contains("cancel the billing deployment and postpone the rollout until next Tuesday"))
        XCTAssertTrue(repairUser.contains("Can Dan take ownership of the rollback checklist before Monday?"))
        XCTAssertTrue(repairUser.contains("Dan: Yes."))
    }

    func testOverflowCompressionFailsExplicitlyWhenProtectedContentOrLanguageCannotFit() throws {
        // 1. Protected turns alone exceed budget -> throws compressionBudgetExceeded
        let protectedTurns = (0..<80)
            .map { "Alice: We decided to cancel release milestone \($0) and assign the deadline to Friday." }
            .joined(separator: "\n")
        XCTAssertThrowsError(
            try TranscriptCompiler.compile(
                protectedTurns,
                ctxSize: 5_000,
                maxOutputTokens: 1_600,
                thinkingBudget: 0
            )
        ) { error in
            guard case SummaryHarnessError.compressionBudgetExceeded(let estimated, let budget) = error else {
                return XCTFail("Expected compressionBudgetExceeded, got \(error)")
            }
            XCTAssertGreaterThan(estimated, budget)
        }

        // 2. Non-EN/IT overflowing transcript fails explicitly rather than silently dropping native decisions
        let frenchLines = (0..<120).map { i in
            "Marie: Nous avons les notes pour cette réunion et nous sommes dans la discussion avec les équipes pour le module \(i)."
        }
        let frenchTranscript = frenchLines.joined(separator: "\n")
        XCTAssertEqual(TranscriptCompiler.detectLanguage(frenchTranscript), "fr")
        XCTAssertThrowsError(
            try TranscriptCompiler.compile(
                frenchTranscript,
                ctxSize: 6_000,
                maxOutputTokens: 1_600,
                thinkingBudget: 0
            )
        ) { error in
            guard case SummaryHarnessError.compressionBudgetExceeded = error else {
                return XCTFail("Expected compressionBudgetExceeded for unsupported overflowing language, got \(error)")
            }
        }

        // 3. Italian overflowing transcript preserves middle cancellation
        var italianLines: [String] = [
            "Marco: Abbiamo deciso di avviare il rilascio questa settimana.",
        ]
        for i in 0..<80 {
            italianLines.append("Giulia: Anche questo aspetto della schermata grafica sembra coerente con il testo del modulo \(i) nella presentazione.")
        }
        italianLines.append("Marco: Abbiamo deciso di annullare il rilascio e rimandare tutto a martedì.")
        italianLines.append("Giulia: Sì.")
        for i in 80..<160 {
            italianLines.append("Giulia: Anche questo aspetto della schermata grafica sembra coerente con il testo del modulo \(i) nella presentazione.")
        }
        let italianTranscript = italianLines.joined(separator: "\n")
        XCTAssertEqual(TranscriptCompiler.detectLanguage(italianTranscript), "it")
        let compiledIT = try TranscriptCompiler.compile(
            italianTranscript,
            ctxSize: 7_500,
            maxOutputTokens: 1_600,
            thinkingBudget: 0
        )
        XCTAssertTrue(compiledIT.compressed)
        XCTAssertTrue(compiledIT.text.contains("annullare il rilascio e rimandare tutto a martedì"))
        XCTAssertTrue(compiledIT.text.contains("Giulia: Sì."))
    }
}

extension ZirmetoSummaryTests {
    func testHybridChoiceSanitizedBeforeLegacyRanking() async throws {
        let compiled = try TranscriptCompiler.compile("Alice: Stripe billing and invoice migration.")
        for (best, expected) in [
            (#", "best_title":"**Stripe Billing Rollout**""#, "Stripe Billing Rollout"),
            (#", "best_title":"Weekly Sync""#, "Stripe Invoice Migration Cutover"),
            (#", "best_title":123"#, "Stripe Invoice Migration Cutover"),
            (#", "best_title":"  ""#, "Stripe Invoice Migration Cutover"),
            ("", "Stripe Invoice Migration Cutover")
        ] {
            let response = #"{"candidates":["Weekly Sync","Stripe Billing Rollout","Stripe Invoice Migration Cutover"]"# + best + "}"
            let backend = MockLLMBackend(responses: [.init(content: response)])
            let result = try await ProgressiveTitleEngine.generateTitles(
                backend: backend, compiled: compiled, summaryMarkdown: validEnglishSummary)
            XCTAssertEqual(result.refinedTitle, expected)
            XCTAssertEqual(result.candidates.count, 3)
        }
    }

    func testHybridAnchorAndContextBudget() async throws {
        let transcript = "OPEN" + String(repeating: "夜", count: 5000) + "CLOSE"
        let anchor = ProgressiveTitleEngine.anchor(transcript)
        XCTAssertEqual(anchor.unicodeScalars.count, 1200)
        XCTAssertTrue(anchor.hasPrefix("OPEN"))
        XCTAssertTrue(anchor.hasSuffix("CLOSE"))
        XCTAssertEqual(ProgressiveTitleEngine.anchor("short"), "short")
        let backend = MockLLMBackend(responses: [.init(content: "1. Stripe invoice migration")])
        let compiled = try TranscriptCompiler.compile("Bob: Stripe invoice migration.")
        let result = try await ProgressiveTitleEngine.generateTitles(
            backend: backend, compiled: compiled, summaryMarkdown: String(repeating: "Billing ", count: 800),
            originalTranscript: transcript, thinkingBudget: 128, ctxSize: 2048)
        XCTAssertEqual(result.refinedTitle, "Stripe invoice migration")
        let requests = await backend.recordedRequests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.maxTokens, 288)
        XCTAssertLessThanOrEqual(request.messages.reduce(0) { $0 + $1.content.utf8.count } + request.maxTokens + 128, 2048)
        let prompt = try XCTUnwrap(request.messages.last?.content)
        XCTAssertTrue(prompt.contains("OPEN") && prompt.hasSuffix("CLOSE") && prompt.contains("Billing"))
        XCTAssertTrue(request.responseFormatJSON?.contains(#""required":["candidates","best_title"]"#) == true)
    }

    func testStandaloneRefinementMakesOnlyOneTitleRequest() async throws {
        let item = LibraryTranscriptItem(speaker: "a", startMs: 0, endMs: 10,
            text: "Alex: Stripe invoice rollout. Stripe invoice.")
        let topic = try XCTUnwrap(RecurringTopic.extract(items: [item], language: "en"))
        let backend = MockLLMBackend(responses: [.init(content: "Stripe Invoice Rollout")])
        let result = try await ProgressiveTitleEngine.refineTranscript(
            backend: backend, topic: topic, language: "en", ctxSize: 4096)
        XCTAssertEqual(result.refinedTitle, "Stripe Invoice Rollout")
        let requests = await backend.recordedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.thinkingBudget, 0)
        XCTAssertTrue(requests.first?.messages.last?.content.contains("Stripe invoice rollout") == true)
    }

    func testStandaloneRejectsUngroundedOrLeakedOutput() {
        for raw in ["Stripe imaginary rollout", "Invoice rollout\nReasoning", "<think>Stripe invoice",
                    "Thinking Process: Stripe invoice", "Billing rollout", "Stripe"] {
            XCTAssertNil(ProgressiveTitleEngine.standaloneTitle(raw, draft: "Stripe invoice",
                evidence: "Stripe invoice billing rollout", language: "en"), raw)
        }
    }

    func testUnverifiedSummaryCannotRefine() async throws {
        let backend = MockLLMBackend(responses: [.init(content: "bad"), .init(content: "bad")])
        let result = try await SummaryPipeline.run(backend: backend, transcript: "Bob: Solar panel installation.")
        XCTAssertNil(result.titles.refinedTitle)
        let requests = await backend.recordedRequests
        XCTAssertEqual(requests.count, 2)
    }

    func testRefinementNeedsEligibleGenerativeTier() throws {
        let hardware = HardwareProfile(totalRamGiB: 8, freeRamGiB: 5, freeDiskGiB: 8)
        XCTAssertNil(try DownloadedTitleRefiner.selection(for: "embeddinggemma-2-text-int8", hardware: hardware))
        XCTAssertNil(try DownloadedTitleRefiner.selection(for: "gemma-4-26b-a4b-it-thinking-ud-iq2_m", hardware: hardware))
        XCTAssertEqual(try DownloadedTitleRefiner.selection(for: "gemma-4-e2b-it-iq4_xs", hardware: hardware)?.thinkingBudget, 0)
    }

    func testCatalogEligibleSummaryModelForSpecificTierExcludesTitleOnlyAndOtherTiers() throws {
        let catalog = try LocalLLMTierCatalog.loadBundled(verifyPin: true)
        XCTAssertTrue(catalog.isEligibleSummaryModel(id: "gemma-4-e2b-it-iq4_xs", forTier: "low-ram"))
        XCTAssertFalse(catalog.isEligibleSummaryModel(id: "gemma-4-e2b-it-iq4_xs", forTier: "quality"))
        XCTAssertTrue(catalog.isEligibleSummaryModel(id: "gemma-4-e4b-it-q4_k_m", forTier: "balanced"))
        if let titleOnly = catalog.titleOnlyModel?.id {
            XCTAssertFalse(catalog.isEligibleSummaryModel(id: titleOnly, forTier: "low-ram"))
            XCTAssertFalse(catalog.isEligibleSummaryModel(id: titleOnly, forTier: "balanced"))
            XCTAssertFalse(catalog.isEligibleSummaryModel(id: titleOnly, forTier: "quality"))
        }
    }

    func testOrchestratorKeepsCommittedSummaryWhenTitleRefinementFails() async throws {
        actor FailingTitleBackend: LocalLLMBackend {
            nonisolated let modelName = "mock-gemma-4"
            private var callCount = 0
            func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse {
                callCount += 1
                if callCount == 1 {
                    return LLMCompletionResponse(content: validEnglishSummary, finishReason: "stop", model: modelName)
                }
                throw LocalLLMBackendError.invalidResponse("title refinement failed")
            }
        }

        actor PhaseRecorder {
            var phases: [MeetingSummaryPhase] = []
            func append(_ phase: MeetingSummaryPhase) { phases.append(phase) }
        }
        let recorder = PhaseRecorder()
        let backend = FailingTitleBackend()

        let result = try await MeetingSummaryOrchestrator.run(
            transcript: "Alice: We agreed to ship the Q3 billing migration on Tuesday.",
            titleSource: "meeting-window",
            canGenerateTitles: true,
            instantTitleDraft: nil,
            backend: backend,
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
            callbacks: MeetingSummaryRunCallbacks(
                onPhaseChange: { phase in await recorder.append(phase) },
                onAutoTitle: { _, _ in XCTFail("Failed title refinement must not write a title") },
                onPersistSummary: { _ in true }
            )
        )

        XCTAssertEqual(result.summary.markdown, validEnglishSummary.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertNil(result.refinedTitle)
        let recorded = await recorder.phases
        XCTAssertEqual(recorded.last, .ready(result.summary))
    }

    @MainActor
    func testRunControllerKeepsNewlyCommittedSummaryOnCancelAndDoesNotOverrideNewerPersistedSummary() async {
        let controller = MeetingSummaryRunController()
        let meetingID = UUID()
        let digest = String(repeating: "a", count: 64)
        let oldSummary = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nOld.",
            modelId: "m1",
            generatedAtUtc: "2026-12-16T08:00:00Z",
            transcriptDigest: digest
        )
        let newSummary = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nNew committed.",
            modelId: "m2",
            generatedAtUtc: "2026-12-16T09:00:00Z",
            transcriptDigest: digest
        )
        let externalNewer = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nExternal newer.",
            modelId: "m3",
            generatedAtUtc: "2026-12-16T10:00:00Z",
            transcriptDigest: digest
        )

        let (enteredRefining, refiningCont) = AsyncStream<Void>.makeStream()
        let task = controller.startRun(
            meetingID: meetingID,
            existingSummary: oldSummary,
            regenerate: true
        ) { runID in
            XCTAssertTrue(controller.isCurrentRunSync(meetingID: meetingID, runID: runID))
            controller.markCommittedSummary(newSummary, for: meetingID, runID: runID)
            controller.updatePhase(.refiningTitle, for: meetingID, runID: runID)
            refiningCont.yield(())
            refiningCont.finish()
            while !Task.isCancelled {
                await Task.yield()
            }
            controller.handleCancellation(meetingID: meetingID, runID: runID)
        }
        XCTAssertNotNil(task)

        var iter = enteredRefining.makeAsyncIterator()
        _ = await iter.next()

        // Cancelling during title refinement (even with stale pre-refresh `oldSummary`) MUST preserve `newSummary`.
        controller.cancel(meetingID: meetingID, restoreExisting: oldSummary)
        await task?.value
        XCTAssertEqual(controller.phases[meetingID], .ready(newSummary))

        // Before LibraryStore refreshes (persisted is still the replaced `oldSummary`), display keeps `newSummary`.
        XCTAssertEqual(
            controller.phase(for: meetingID, persisted: oldSummary, currentDigest: digest),
            .ready(newSummary)
        )

        // Once a newer persisted summary of the SAME transcript arrives on disk, the cache must NEVER override it.
        XCTAssertEqual(
            controller.phase(for: meetingID, persisted: externalNewer, currentDigest: digest),
            .ready(externalNewer)
        )
    }

    @MainActor
    func testRunControllerDirectReadyPropagationDigestGatingAndDeletion() async throws {
        let controller = MeetingSummaryRunController()
        let meetingID = UUID()
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        let existingSummary = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nExisting.",
            modelId: "m1",
            generatedAtUtc: "2026-12-16T08:00:00Z",
            transcriptDigest: digestA
        )
        let replacementSummary = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nReplacement.",
            modelId: "m2",
            generatedAtUtc: "2026-12-16T09:00:00Z",
            transcriptDigest: digestA
        )
        let externalNewer = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nExternal.",
            modelId: "m3",
            generatedAtUtc: "2026-12-16T10:00:00Z",
            transcriptDigest: digestA
        )
        let publicFallback = PersistedMeetingSummary(
            markdown: "# Public Summary\n\nPortable fallback.",
            modelId: "portable",
            generatedAtUtc: "",
            transcriptDigest: ""
        )

        // 1. Direct updatePhase(.ready(...)) without markCommittedSummary shows replacement while scanner lags.
        let staleRunID = UUID()
        let task1 = controller.startRun(
            meetingID: meetingID,
            existingSummary: existingSummary,
            regenerate: true
        ) { runID in
            controller.updatePhase(.ready(externalNewer), for: meetingID, runID: staleRunID)
            controller.updatePhase(.ready(replacementSummary), for: meetingID, runID: runID)
        }
        await task1?.value
        XCTAssertEqual(controller.phase(for: meetingID, persisted: existingSummary), .ready(replacementSummary))
        XCTAssertEqual(controller.phase(for: meetingID, persisted: existingSummary, currentDigest: digestA), .ready(replacementSummary))

        // 2. When a real mismatched currentDigest is provided, stale cached work loses immediately.
        XCTAssertEqual(controller.phase(for: meetingID, persisted: nil, currentDigest: digestB), .idle)
        XCTAssertEqual(controller.phase(for: meetingID, persisted: publicFallback, currentDigest: digestB), .ready(publicFallback))

        // 3. First-time summary (existingSummary == nil) propagates while persisted is nil, then yields after deletion.
        let meeting2 = UUID()
        let task2 = controller.startRun(
            meetingID: meeting2,
            existingSummary: nil,
            regenerate: false
        ) { runID in
            controller.markCommittedSummary(replacementSummary, for: meeting2, runID: runID)
            controller.updatePhase(.ready(replacementSummary), for: meeting2, runID: runID)
        }
        await task2?.value
        // Propagating before scanner sees it:
        XCTAssertEqual(controller.phase(for: meeting2, persisted: nil, currentDigest: digestA), .ready(replacementSummary))
        // Scanner catches up:
        XCTAssertEqual(controller.phase(for: meeting2, persisted: replacementSummary, currentDigest: digestA), .ready(replacementSummary))
        // Later deletion on disk must not resurrect cached summary:
        XCTAssertEqual(controller.phase(for: meeting2, persisted: nil, currentDigest: digestA), .idle)
        XCTAssertEqual(controller.phase(for: meeting2, persisted: publicFallback, currentDigest: digestA), .ready(publicFallback))

        // 4. Deleting a regenerated summary before scanner sees the replacement also clears the cache.
        let meeting3 = UUID()
        let task3 = controller.startRun(
            meetingID: meeting3,
            existingSummary: existingSummary,
            regenerate: true
        ) { runID in
            controller.updatePhase(.ready(replacementSummary), for: meeting3, runID: runID)
        }
        await task3?.value
        XCTAssertEqual(controller.phase(for: meeting3, persisted: existingSummary, currentDigest: digestA), .ready(replacementSummary))
        XCTAssertEqual(controller.phase(for: meeting3, persisted: nil, currentDigest: digestA), .idle)

        // 5. Later different persisted summary of the same transcript takes priority over obsolete cache.
        let meeting4 = UUID()
        let task4 = controller.startRun(
            meetingID: meeting4,
            existingSummary: existingSummary,
            regenerate: true
        ) { runID in
            controller.updatePhase(.ready(replacementSummary), for: meeting4, runID: runID)
        }
        await task4?.value
        XCTAssertEqual(controller.phase(for: meeting4, persisted: externalNewer, currentDigest: digestA), .ready(externalNewer))
        XCTAssertEqual(controller.phase(for: meeting4, persisted: nil, currentDigest: digestA), .idle)

        // 6. Explicit clear(meetingID:) cancels active run, invalidates ownership, and drops cached state.
        let meeting5 = UUID()
        let (entered, enteredCont) = AsyncStream<Void>.makeStream()
        var capturedRunID: UUID?
        let task5 = controller.startRun(
            meetingID: meeting5,
            existingSummary: nil,
            regenerate: false
        ) { runID in
            capturedRunID = runID
            enteredCont.yield(())
            enteredCont.finish()
            while !Task.isCancelled {
                await Task.yield()
            }
        }
        var iter = entered.makeAsyncIterator()
        _ = await iter.next()
        let run5ID = try XCTUnwrap(capturedRunID)
        XCTAssertTrue(controller.isCurrentRunSync(meetingID: meeting5, runID: run5ID))
        controller.clear(meetingID: meeting5)
        await task5?.value
        XCTAssertFalse(controller.isCurrentRunSync(meetingID: meeting5, runID: run5ID))
        XCTAssertFalse(controller.isRunning(for: meeting5))
        XCTAssertEqual(controller.phase(for: meeting5, persisted: nil, currentDigest: digestA), .idle)
    }

    @MainActor
    func testDigestCacheLongTranscriptOffMainPublicOnlyFastPathAndInvalidation() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            private var ranOffMain = true
            func record(isMainThread: Bool) {
                lock.lock()
                value += 1
                if isMainThread { ranOffMain = false }
                lock.unlock()
            }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
            var allOffMain: Bool { lock.lock(); defer { lock.unlock() }; return ranOffMain }
        }

        // Build a long meeting (> 4,000 words) via LibraryScanner so it is a real LibraryMeeting.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongTranscriptDigestCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        let folder = root.appendingPathComponent("Recording-\(id.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var rawItems: [[String: Any]] = []
        rawItems.reserveCapacity(4000)
        for i in 0..<4000 {
            let speaker = (i % 2 == 0) ? "spk-1" : "spk-2"
            let start = i * 250
            rawItems.append(["speaker": speaker, "startMs": start, "endMs": start + 200, "text": "word\(i)"])
        }
        try JSONSerialization.data(withJSONObject: ["language": "en", "items": rawItems])
            .write(to: folder.appendingPathComponent("transcript.json"))
        let metadata: [String: Any] = [
            "version": 1,
            "revision": 1,
            "id": id.uuidString.lowercased(),
            "title": "Long Sync",
            "titleSource": "user",
            "notes": [],
            "speakers": [
                ["id": "spk-1", "name": "Alice", "provenance": "user", "colourIndex": 0],
                ["id": "spk-2", "name": "Bob", "provenance": "user", "colourIndex": 1],
            ],
            "transcript": [
                "status": "done",
                "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"],
            ],
        ]
        try JSONSerialization.data(withJSONObject: metadata)
            .write(to: folder.appendingPathComponent("meeting.json"))

        var meeting = try XCTUnwrap(LibraryScanner(root: root).meeting(at: folder))
        meeting.publicSummaryMarkdown = "# Public Summary\n\nPortable text."

        let counter = Counter()
        let cache = MeetingTranscriptDigestCache { snapshot in
            counter.record(isMainThread: Thread.isMainThread)
            return MeetingSummaryStore.transcriptDigest(for: snapshot)
        }
        let runController = MeetingSummaryRunController()

        // 1. Public-only summary lookup NEVER hashes or schedules background work.
        let publicPhase = cache.resolvePhase(for: meeting, runController: runController)
        if case .ready(let shown) = publicPhase {
            XCTAssertEqual(shown.markdown, "# Public Summary\n\nPortable text.")
        } else {
            XCTFail("Expected public summary fallback, got \(publicPhase)")
        }
        XCTAssertEqual(counter.count, 0)

        // 2. Private summary lookup computes off-thread once and caches across repeated SwiftUI reads.
        let expectedDigest = try XCTUnwrap(MeetingSummaryStore.transcriptDigest(for: meeting))
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nCached.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T12:00:00Z",
            transcriptDigest: expectedDigest
        )
        meeting.summaryRecord = record
        // First lookup returns pending/fallback immediately without blocking main actor.
        _ = cache.resolvePhase(for: meeting, runController: runController)
        // Second simultaneous lookup deduplicates the in-flight task.
        _ = cache.resolvePhase(for: meeting, runController: runController)
        await cache.waitForPending(meetingID: meeting.id)
        XCTAssertEqual(counter.count, 1)
        XCTAssertTrue(counter.allOffMain)

        // Repeated header + body lookups hit the cache with zero additional hashing.
        let readyHeader = cache.resolvePhase(for: meeting, runController: runController)
        let readyBody = cache.resolvePhase(for: meeting, runController: runController)
        XCTAssertEqual(readyHeader, readyBody)
        if case .ready(let shown) = readyHeader {
            XCTAssertEqual(shown.markdown, record.markdown)
        } else {
            XCTFail("Expected ready private summary, got \(readyHeader)")
        }
        XCTAssertEqual(counter.count, 1)

        // 3. Invalidation on speaker rename.
        var renamed = meeting
        renamed.speakers[0].name = "Alicia"
        XCTAssertEqual(cache.digest(for: renamed), .pending)
        await cache.waitForPending(meetingID: renamed.id)
        XCTAssertEqual(counter.count, 2)
        if case .resolved(let digestAfterRename) = cache.cachedDigest(for: renamed) {
            XCTAssertNotEqual(digestAfterRename, expectedDigest)
        } else {
            XCTFail("Expected resolved digest after speaker rename")
        }

        // 4. Invalidation on speaker merge.
        var merged = meeting
        merged.mergedInto = ["spk-2": "spk-1"]
        XCTAssertEqual(cache.digest(for: merged), .pending)
        await cache.waitForPending(meetingID: merged.id)
        XCTAssertEqual(counter.count, 3)

        // 5. Invalidation on background flag change.
        var backgrounded = meeting
        backgrounded.speakers[1].background = true
        XCTAssertEqual(cache.digest(for: backgrounded), .pending)
        await cache.waitForPending(meetingID: backgrounded.id)
        XCTAssertEqual(counter.count, 4)

        // 6. Invalidation on audio track timing/gap change.
        var retimed = meeting
        retimed.audioTracks = [
            LibraryAudioTrack(
                url: folder.appendingPathComponent("spk-1.pcm"),
                startOffsetMs: 0,
                frameCount: 16000,
                sourceID: "spk-1",
                sourceKind: "microphone",
                sampleRate: 16000,
                gaps: [.init(atMs: 300, durationMs: 100, frames: 1600, kind: "pause")]
            ),
        ]
        XCTAssertEqual(cache.digest(for: retimed), .pending)
        await cache.waitForPending(meetingID: retimed.id)
        XCTAssertEqual(counter.count, 5)

        // 7. Invalidation on transcript item change.
        var editedTranscript = meeting
        editedTranscript.transcriptItems[0] = LibraryTranscriptItem(
            speaker: "spk-1", startMs: 0, endMs: 200, text: "changed"
        )
        XCTAssertEqual(cache.digest(for: editedTranscript), .pending)
        await cache.waitForPending(meetingID: editedTranscript.id)
        XCTAssertEqual(counter.count, 6)
        XCTAssertTrue(counter.allOffMain)
    }

    @MainActor
    func testRunControllerBalancesPowerActivityGuardAcrossCompleteCancelFailAndOverlap() async {
        let backend = FakeSummaryPowerBackend()
        let powerGuard = PowerActivityGuard(backend: backend)
        let controller = MeetingSummaryRunController(powerGuard: powerGuard)
        let digest = String(repeating: "b", count: 64)
        let existing = PersistedMeetingSummary(
            markdown: "# Summary\n\nExisting.",
            modelId: "m1",
            generatedAtUtc: "2026-12-28T09:00:00Z",
            transcriptDigest: digest
        )

        // 1. Rejected run (regenerate: false with existing summary) must not acquire a lease.
        let rejectedID = UUID()
        let rejected = controller.startRun(
            meetingID: rejectedID,
            existingSummary: existing,
            regenerate: false
        ) { _ in }
        XCTAssertNil(rejected)
        XCTAssertFalse(powerGuard.isHeld)
        XCTAssertEqual(backend.counts.begins, 0)
        XCTAssertEqual(backend.counts.ends, 0)

        // 2. Normal completion acquires and releases cleanly.
        let completedID = UUID()
        let (enteredComplete, enteredCompleteCont) = AsyncStream<Void>.makeStream()
        let (releaseComplete, releaseCompleteCont) = AsyncStream<Void>.makeStream()
        let completedTask = controller.startRun(
            meetingID: completedID,
            existingSummary: nil,
            regenerate: false
        ) { runID in
            enteredCompleteCont.yield(())
            enteredCompleteCont.finish()
            var waitIter = releaseComplete.makeAsyncIterator()
            _ = await waitIter.next()
            controller.updatePhase(.ready(existing), for: completedID, runID: runID)
        }
        XCTAssertNotNil(completedTask)
        var completeIter = enteredComplete.makeAsyncIterator()
        _ = await completeIter.next()
        XCTAssertTrue(powerGuard.isHeld)
        XCTAssertEqual(backend.counts.begins, 1)
        XCTAssertEqual(backend.counts.ends, 0)

        releaseCompleteCont.yield(())
        releaseCompleteCont.finish()
        await completedTask?.value
        XCTAssertFalse(powerGuard.isHeld)
        XCTAssertEqual(backend.counts.begins, 1)
        XCTAssertEqual(backend.counts.ends, 1)

        // 3. Cancellation releases the lease once the cancelled run unwinds.
        let cancelledID = UUID()
        let (enteredCancel, enteredCancelCont) = AsyncStream<Void>.makeStream()
        let cancelledTask = controller.startRun(
            meetingID: cancelledID,
            existingSummary: nil,
            regenerate: false
        ) { runID in
            enteredCancelCont.yield(())
            enteredCancelCont.finish()
            while !Task.isCancelled {
                await Task.yield()
            }
            controller.handleCancellation(meetingID: cancelledID, runID: runID)
        }
        var cancelIter = enteredCancel.makeAsyncIterator()
        _ = await cancelIter.next()
        XCTAssertTrue(powerGuard.isHeld)
        controller.cancel(meetingID: cancelledID)
        await cancelledTask?.value
        XCTAssertFalse(powerGuard.isHeld)
        XCTAssertEqual(backend.counts.begins, 2)
        XCTAssertEqual(backend.counts.ends, 2)

        // 4. Failure releases the lease cleanly.
        let failedID = UUID()
        let failedTask = controller.startRun(
            meetingID: failedID,
            existingSummary: nil,
            regenerate: false
        ) { runID in
            controller.handleFailure("synthetic failure", for: failedID, runID: runID)
        }
        await failedTask?.value
        XCTAssertFalse(powerGuard.isHeld)
        XCTAssertEqual(backend.counts.begins, 3)
        XCTAssertEqual(backend.counts.ends, 3)

        // 5. Two overlapping runs share one underlying system assertion until both complete.
        let firstID = UUID()
        let secondID = UUID()
        let (releaseFirst, releaseFirstCont) = AsyncStream<Void>.makeStream()
        let (releaseSecond, releaseSecondCont) = AsyncStream<Void>.makeStream()

        let firstTask = controller.startRun(
            meetingID: firstID,
            existingSummary: nil,
            regenerate: false
        ) { _ in
            var iter = releaseFirst.makeAsyncIterator()
            _ = await iter.next()
        }
        let secondTask = controller.startRun(
            meetingID: secondID,
            existingSummary: nil,
            regenerate: false
        ) { _ in
            var iter = releaseSecond.makeAsyncIterator()
            _ = await iter.next()
        }
        XCTAssertTrue(powerGuard.isHeld)
        XCTAssertEqual(powerGuard.activeCount, 2)
        XCTAssertEqual(backend.counts.begins, 4)
        XCTAssertEqual(backend.counts.ends, 3)

        releaseFirstCont.yield(())
        releaseFirstCont.finish()
        await firstTask?.value
        XCTAssertTrue(powerGuard.isHeld)
        XCTAssertEqual(powerGuard.activeCount, 1)
        XCTAssertEqual(backend.counts.ends, 3)

        releaseSecondCont.yield(())
        releaseSecondCont.finish()
        await secondTask?.value
        XCTAssertFalse(powerGuard.isHeld)
        XCTAssertEqual(powerGuard.activeCount, 0)
        XCTAssertEqual(backend.counts.begins, 4)
        XCTAssertEqual(backend.counts.ends, 4)
    }
}

private final class FakeSummaryPowerBackend: PowerActivityBackend, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var begins = 0
    private(set) var ends = 0

    var counts: (begins: Int, ends: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (begins, ends)
    }

    func begin(reason: String) -> PowerActivityToken? {
        lock.lock()
        begins += 1
        lock.unlock()
        return PowerActivityToken { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.ends += 1
            self.lock.unlock()
        }
    }
}
