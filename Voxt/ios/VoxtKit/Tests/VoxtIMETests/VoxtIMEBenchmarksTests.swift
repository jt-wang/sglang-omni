import Darwin
import Foundation
import Testing
import VoxtBridge
import VoxtIME
import VoxtKeyboard

/// Reproducible performance, memory footprint, and conversion-accuracy benchmarks for `VoxtIME`.
@Suite struct VoxtIMEBenchmarksTests {
    private static func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    @Test func coldMmapLoadLatencyAndMemoryFootprint() throws {
        let beforeMB = Self.currentPhysicalFootprintMB()
        let t0 = CFAbsoluteTimeGetCurrent()
        let lexicon = try #require(BinaryLexicon.bundled(), "voxt-ime-zh.dat must be generated before running benchmarks")
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        // Warm a couple of queries to include realistic page faults in resident footprint
        let engine = ChineseIMEEngine(lexicon: lexicon, scheme: .xiaohe)
        for ch in "womfjbtmquiifj" { _ = engine.type(ch) }
        _ = engine.candidates(limit: 24)
        let afterMB = Self.currentPhysicalFootprintMB()
        let deltaMB = max(0, afterMB - beforeMB)

        print(
            String(
                format: "[VoxtIME Benchmark] Cold mmap load: %.3f ms | keys=%d entries=%d assocKeys=%d | phys_footprint delta: %.2f MB (total: %.2f MB)",
                loadMs,
                lexicon.keyCount,
                lexicon.entryCount,
                lexicon.assocKeyCount,
                deltaMB,
                afterMB
            )
        )

        #if DEBUG
        let coldLoadLimitMs = 200.0
        #else
        let coldLoadLimitMs = 50.0
        #endif
        #expect(loadMs < coldLoadLimitMs, "Cold mmap load took \(loadMs) ms")
        #expect(deltaMB < 20.0, "Lexicon mmap footprint delta exceeded budget: \(deltaMB) MB")
    }

    @Test func xiaoheAndPinyinDecodeLatencyAndAccuracy() throws {
        let lexicon = try #require(BinaryLexicon.bundled())

        let xiaoheCorpus: [(String, String)] = [
            ("nihc", "你好"),
            ("womfjbtmquiifj", "我们今天去吃饭"),
            ("jbtmtmqivfhc", "今天天气真好"),
            ("bwjkuhhd", "北京上海"),
            ("ulpb", "双拼"),
            ("woxlgwvegexlmutige", "我想给这个项目提个"),
            ("wovgzduhbj", "我正在上班"),
            ("womfyiqiquxtxi", "我们一起去学习"),
            ("qkwfvegejmpjhcysma", "请问这个键盘好用吗"),
            ("yuybuuru", "语音输入"),
            ("uurufaybqk", "输入法引擎"),
            ("rfgsving", "人工智能"),
            ("lvyz", "旅游"),
            ("aihc", "爱好"),
            ("adhc", "爱好"),
            ("ahgv", "昂贵"),
            ("xpxp", "谢谢"),
            ("mktm", "明天"),
            ("uijm", "时间"),
            ("gszo", "工作"),
            ("uzji", "手机"),
            ("dmnc", "电脑"),
            ("kdfa", "开发"),
            ("ceui", "测试"),
            ("xits", "系统"),
        ]

        let xiaoheEngine = ChineseIMEEngine(lexicon: lexicon, scheme: .xiaohe)
        var xiaoheLatenciesMs: [Double] = []
        var xiaoheTop1Hits = 0
        var xiaoheTop3Hits = 0

        for (keys, expected) in xiaoheCorpus {
            xiaoheEngine.clear()
            for ch in keys {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = xiaoheEngine.type(ch)
                _ = xiaoheEngine.candidates(limit: 24)
                xiaoheLatenciesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
            let cands = xiaoheEngine.candidates(limit: 5).map(\.text)
            if xiaoheEngine.bestConversion == expected {
                xiaoheTop1Hits += 1
            }
            if cands.prefix(3).contains(expected) {
                xiaoheTop3Hits += 1
            }
        }

        let pinyinCorpus: [(String, String)] = [
            ("nihao", "你好"),
            ("shuangpin", "双拼"),
            ("zhongguo", "中国"),
            ("jintian", "今天"),
            ("xi'an", "西安"),
            ("beijing", "北京"),
            ("jianpan", "键盘"),
            ("shurufa", "输入法"),
            ("gongzuo", "工作"),
            ("xuexi", "学习"),
            ("ceshi", "测试"),
            ("kaifa", "开发"),
        ]

        let pinyinEngine = ChineseIMEEngine(lexicon: lexicon, scheme: .pinyin)
        var pinyinLatenciesMs: [Double] = []
        var pinyinTop1Hits = 0

        for (keys, expected) in pinyinCorpus {
            pinyinEngine.clear()
            for ch in keys {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = pinyinEngine.type(ch)
                _ = pinyinEngine.candidates(limit: 24)
                pinyinLatenciesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
            if pinyinEngine.bestConversion == expected {
                pinyinTop1Hits += 1
            }
        }

        let xSorted = xiaoheLatenciesMs.sorted()
        let pSorted = pinyinLatenciesMs.sorted()
        let xAcc = Double(xiaoheTop1Hits) / Double(xiaoheCorpus.count) * 100.0
        let xTop3 = Double(xiaoheTop3Hits) / Double(xiaoheCorpus.count) * 100.0
        let pAcc = Double(pinyinTop1Hits) / Double(pinyinCorpus.count) * 100.0

        print(
            String(
                format: "[VoxtIME Benchmark] Xiaohe (%d keys, %d phrases): P50=%.3f ms | P95=%.3f ms | P99=%.3f ms | Max=%.3f ms | Top-1=%.1f%% (%d/%d) | Top-3=%.1f%%",
                xSorted.count,
                xiaoheCorpus.count,
                Self.percentile(xSorted, 0.50),
                Self.percentile(xSorted, 0.95),
                Self.percentile(xSorted, 0.99),
                xSorted.last ?? 0,
                xAcc,
                xiaoheTop1Hits,
                xiaoheCorpus.count,
                xTop3
            )
        )
        print(
            String(
                format: "[VoxtIME Benchmark] Pinyin (%d keys, %d phrases): P50=%.3f ms | P95=%.3f ms | P99=%.3f ms | Max=%.3f ms | Top-1=%.1f%% (%d/%d)",
                pSorted.count,
                pinyinCorpus.count,
                Self.percentile(pSorted, 0.50),
                Self.percentile(pSorted, 0.95),
                Self.percentile(pSorted, 0.99),
                pSorted.last ?? 0,
                pAcc,
                pinyinTop1Hits,
                pinyinCorpus.count
            )
        )

        // In Release (-O), stay well within a 120 Hz ProMotion frame (8.33 ms);
        // keep a wider ceiling in unoptimized Debug builds on shared CI runners.
        #if DEBUG
        let p95LimitMs = 25.0
        #else
        let p95LimitMs = 8.0
        #endif
        #expect(Self.percentile(xSorted, 0.95) < p95LimitMs)
        #expect(Self.percentile(pSorted, 0.95) < p95LimitMs)
        #expect(xAcc >= 92.0)
        #expect(pAcc >= 90.0)
    }

    @Test @MainActor func rapidTypingBurstSmoothnessOnMainActor() throws {
        final class BenchInput: TextInput {
            var documentIdentifier: UUID? = UUID()
            var documentContextBeforeInput: String? { buffer.isEmpty ? nil : buffer }
            var documentContextAfterInput: String? { nil }
            var selectedText: String? { nil }
            var buffer = ""
            func insertText(_ text: String) { buffer += text }
            func deleteBackward() { if !buffer.isEmpty { buffer.removeLast() } }
            func adjustTextPosition(byCharacterOffset offset: Int) {}
        }

        let lexicon = try #require(BinaryLexicon.bundled())
        let input = BenchInput()
        let controller = TypingController(
            input: input,
            lexicon: lexicon,
            preference: KeyboardTypingPreference(defaultMode: .typing, chineseScheme: .xiaohe)
        )

        let sequence = Array("womfjbtmquiifj")
        var stepLatenciesMs: [Double] = []
        for _ in 0..<15 {
            for ch in sequence {
                let t0 = CFAbsoluteTimeGetCurrent()
                controller.tapLetter(String(ch))
                stepLatenciesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
            let tCommit = CFAbsoluteTimeGetCurrent()
            controller.tapSpace()
            stepLatenciesMs.append((CFAbsoluteTimeGetCurrent() - tCommit) * 1000.0)
        }

        let sorted = stepLatenciesMs.sorted()
        print(
            String(
                format: "[VoxtIME Benchmark] MainActor 225-event rapid burst: P50=%.3f ms | P95=%.3f ms | P99=%.3f ms | Max=%.3f ms",
                Self.percentile(sorted, 0.50),
                Self.percentile(sorted, 0.95),
                Self.percentile(sorted, 0.99),
                sorted.last ?? 0
            )
        )
        #if DEBUG
        let burstP95LimitMs = 25.0
        #else
        let burstP95LimitMs = 8.0
        #endif
        #expect(Self.percentile(sorted, 0.95) < burstP95LimitMs)
        #expect(input.buffer.contains("我们今天去吃饭"))
    }
}
