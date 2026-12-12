import XCTest
@testable import VowKy

/// 隔着远程桌面听写的回执约定：发送端只在远端 VowKy 回「已打字」时算成功。
/// - 远端脚本：本机经 /bin/sh 真跑（和远端 shell 拿到的命令一字不差），本测试进程扮演接收端（真的 `RemoteInsertReceiver`，
///   出字换成记账）。通知名、远端 VowKy 的路径、拉起命令都换成测试专用的：绝不发真名字的通知（本机开着接收的 VowKy
///   会把测试字打进前台程序），也不真的拉起任何 App。
/// - 接收端、发送端的判定：假时钟、假 ssh，不起进程。
@MainActor
final class RemoteInsertAckTests: XCTestCase {

    // MARK: - 本测试进程扮演接收端

    private final class Receiver: @unchecked Sendable {   // 只在主线程用；通知回调的闭包要求可跨线程
        let name = "com.vowky.test.remoteInsert.\(UUID().uuidString)"
        var ackName: String { name + ".ack" }
        var typed: [String] = []
        var posts = 0
        var enabled: () -> Bool = { true }
        var trusted = true
        var insertResult = true
        var core: RemoteInsertReceiver!
        var token: NSObjectProtocol?
    }

    private func makeReceiver() -> Receiver {
        let r = Receiver()
        r.core = RemoteInsertReceiver(
            isEnabled: { r.enabled() },
            isTrusted: { r.trusted },
            insert: { text, _ in r.typed.append(text); return r.insertResult ? nil : .notTyped },
            postAck: { id, ok, reason in
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(r.ackName), object: nil,
                    userInfo: ["id": id, "ok": ok ? "1" : "0", "reason": reason], deliverImmediately: true)
            })
        r.token = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(r.name), object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                r.posts += 1
                r.core.handle(note.userInfo)
            }
        }
        addTeardownBlock { if let t = r.token { DistributedNotificationCenter.default().removeObserver(t) } }
        return r
    }

    /// 本测试进程的可执行文件路径，和远端脚本里 ps 看到的写法一致：当「远端 VowKy 在」用。
    private func ownExecutable() throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", "\(ProcessInfo.processInfo.processIdentifier)", "-o", "comm="]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let path = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 测试用的远端脚本参数：present = 「远端 VowKy」在跑；otherCopy = 有别处的副本在跑。时间窗缩短，测试跑得快。
    private func config(_ r: Receiver, present: Bool, otherCopy: Bool = false,
                        launch: [String] = ["/usr/bin/false"]) throws -> RemoteInsert.ScriptConfig {
        let own = try ownExecutable()
        XCTAssertTrue(own.hasPrefix("/"), "取不到本进程路径：\(own)")
        var c = RemoteInsert.ScriptConfig()
        c.notification = r.name
        c.ack = r.ackName
        c.executable = present ? own : "/nonexistent-\(UUID().uuidString)/VowKy.app/Contents/MacOS/VowKy"
        c.otherCopySuffix = otherCopy ? String(own[own.lastIndex(of: "/")!...]) : "/NoSuchCopy-\(UUID().uuidString)"
        c.launch = launch
        c.presentWindow = 1
        c.typingGrace = 0.5
        c.repostInterval = 0.1
        return c
    }

    /// 用生产的 `runCommand` 跑 ssh 会交给远端 shell 的那条命令（换成本机 /bin/sh）：等就绪行、再送字和建连耗时，都和真 ssh 一样。
    /// `before`：远端命令前面先跑的 shell 片段（如 `sleep 1;` 模拟建连慢）。主线程在等的时候照常转，接收端才收得到。
    private func runRemote(_ script: String, text: String, before: String = "",
                           started: ((Date) -> Void)? = nil) throws -> (reply: RemoteInsert.Reply?, out: String, seconds: TimeInterval) {
        let command = before + RemoteInsert.sshArguments(host: "test", script: script).last!
        let done = expectation(description: "remote script exits")
        let start = Date()
        started?(start)
        var result: RemoteInsert.SSHResult?
        DispatchQueue.global(qos: .userInitiated).async {
            result = RemoteInsert.runCommand(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", command], text: text, timeout: 20)
            done.fulfill()
        }
        wait(for: [done], timeout: 25)
        let seconds = Date().timeIntervalSince(start)
        let out = result?.stdout ?? ""
        XCTAssertEqual(result?.status, 0, "osascript 出错：\(out) \(result?.stderr ?? "")")
        XCTAssertTrue(out.hasPrefix(RemoteInsert.readyLine + "\n"), "远端脚本没先打就绪行：\(out)")
        return (RemoteInsert.parseReply(out), out, seconds)
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - 远端脚本 + 接收端（本机真跑）

    /// 在且回执：只发一次，字原样到接收端（中文、引号、$、反引号、换行都不变），结论是 ok。
    func testScript_receiverPresent_acks_typedOnceVerbatim() throws {
        let r = makeReceiver()
        let text = "测试：引号' \" $HOME `x`\n第二行 🎤"
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 4,
                                               config: try config(r, present: true))
        let result = try runRemote(script, text: text)
        XCTAssertEqual(result.reply, .typed(relaunched: false), result.out)
        XCTAssertEqual(r.typed, [text])
        XCTAssertEqual(r.posts, 1)
    }

    /// 在、但送字路上卡得比「留给它开始打的时间」还久：这段时间从发出通知起算（总时限封顶），照常打出，不判过期。
    func testScript_receiverPresent_slowInput_stillTyped() throws {
        let r = makeReceiver()
        let c = try config(r, present: true)   // presentWindow = 1 秒
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 4, config: c)
        let result = try runRemote(script, text: "慢慢送到的字", before: "{ sleep 1.5; cat; } | ")
        XCTAssertEqual(result.reply, .typed(relaunched: false), result.out)
        XCTAssertEqual(r.typed, ["慢慢送到的字"])
    }

    /// 在却没确认（接收开关关着）：不补发、不打，结论是没应答；等满时间窗就停。
    func testScript_receiverPresentButSilent_noRepost_noAnswer() throws {
        let r = makeReceiver()
        r.enabled = { false }
        let c = try config(r, present: true)
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 4, config: c)
        let result = try runRemote(script, text: "字")
        XCTAssertEqual(result.reply, .noAnswer("present"), result.out)
        XCTAssertEqual(r.posts, 1, "接收端在却没确认时不能补发")
        XCTAssertEqual(r.typed, [])
        XCTAssertLessThan(result.seconds, c.presentWindow + c.typingGrace + 1)
    }

    /// 接收端回「打不了」（没辅助功能权限）：不打，结论是打不了。
    func testScript_receiverRefuses_noAccessibility() throws {
        let r = makeReceiver()
        r.trusted = false
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 4,
                                               config: try config(r, present: true))
        let result = try runRemote(script, text: "字")
        XCTAssertEqual(result.reply, .refused("noAccessibility"), result.out)
        XCTAssertEqual(r.typed, [])
    }

    /// 接收端不在：拉起一次，同一编号补发到它就绪（第三次才接得住），只打一遍，结论是拉起后打了。
    func testScript_receiverAbsent_relaunchesAndRepostsUntilReady_typedOnce() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: marker) }
        r.enabled = { FileManager.default.fileExists(atPath: marker) && r.posts >= 3 }
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3,
                                               config: try config(r, present: false, launch: ["/usr/bin/touch", marker]))
        let result = try runRemote(script, text: "补发的字")
        pump(0.3)   // 补发之后可能还有一两条在路上，接收端按编号去重
        XCTAssertEqual(result.reply, .typed(relaunched: true), result.out)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "没拉起")
        XCTAssertGreaterThanOrEqual(r.posts, 3)
        XCTAssertEqual(r.typed, ["补发的字"], "补发了多次，只能打一遍")
        XCTAssertLessThan(result.seconds, 3.5)
    }

    /// 拉起加补发的时间用完了：照样拉起（下一句能用），这一句不再发，结论是没应答。
    func testScript_receiverAbsent_noTimeLeft_launchesButDoesNotType() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: marker) }
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 0.3,
                                               config: try config(r, present: false, launch: ["/usr/bin/touch", marker]))
        let result = try runRemote(script, text: "字")
        XCTAssertEqual(result.reply, .noAnswer("launched-late"), result.out)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        XCTAssertEqual(r.posts, 0)
        XCTAssertEqual(r.typed, [])
    }

    func testScript_receiverAbsent_launchFails_noAnswer() throws {
        let r = makeReceiver()
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3,
                                               config: try config(r, present: false, launch: ["/usr/bin/false"]))
        XCTAssertEqual(try runRemote(script, text: "字").reply, .noAnswer("launch-failed"))
        XCTAssertEqual(r.posts, 0)
    }

    /// 正式版不在、别处的副本（调试版）在跑：它可能已经打了，不拉起、不发。
    func testScript_otherCopyRunning_noLaunchNoPost() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3,
                                               config: try config(r, present: false, otherCopy: true,
                                                                  launch: ["/usr/bin/touch", marker]))
        XCTAssertEqual(try runRemote(script, text: "字").reply, .noAnswer("other-copy"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        XCTAssertEqual(r.posts, 0)
    }

    /// 建连慢（远端脚本晚 1 秒才跑起来）：拉起加补发的时限仍按发送端起跑算，扣掉建连那 1 秒。
    /// 接收端在发送端起跑 3 秒后才就绪，已过「起跑后 3 − 0.5 秒内开始打」：不打，结论是拉起太晚
    /// （不扣建连耗时的话，远端会补发到起跑后约 3.6 秒，把这句迟到地打出来）。
    func testScript_slowConnect_relaunchWindowCountsFromSenderStart() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: marker) }
        var start = Date.distantFuture
        r.enabled = { FileManager.default.fileExists(atPath: marker) && Date().timeIntervalSince(start) >= 3.0 }
        var c = try config(r, present: false, launch: ["/usr/bin/touch", marker])
        c.typingGrace = 0.5
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3, config: c)
        let result = try runRemote(script, text: "迟到的字", before: "sleep 1;", started: { start = $0 })
        pump(0.5)
        XCTAssertEqual(result.reply, .noAnswer("launched-late"), result.out)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "照样拉起，下一句能用")
        XCTAssertEqual(r.typed, [], "过了发送端的时限就不能再打")
        if !UnattendedRun.isActive {
            XCTAssertLessThan(result.seconds, 3.5, "远端按发送端起跑算的时限收场")
        }
    }

    /// 就绪之后送字的路上卡了 2 秒（远端 2 秒后才读到字）：时限仍从远端打就绪行起算，不往后拖。
    /// 接收端在起跑 3 秒后才就绪，已过「起跑后 3 − 0.5 秒内开始打」：不打，结论是拉起太晚。
    func testScript_slowInputAfterReady_windowNotExtended() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: marker) }
        var start = Date.distantFuture
        r.enabled = { FileManager.default.fileExists(atPath: marker) && Date().timeIntervalSince(start) >= 3.0 }
        var c = try config(r, present: false, launch: ["/usr/bin/touch", marker])
        c.typingGrace = 0.5
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3, config: c)
        let result = try runRemote(script, text: "路上卡住的字", before: "{ sleep 2; cat; } | ", started: { start = $0 })
        pump(0.5)
        XCTAssertEqual(result.reply, .noAnswer("launched-late"), result.out)
        XCTAssertEqual(r.typed, [], "送字路上卡住的时间不能把时限往后拖")
    }

    /// 建连慢但接收端在时限内就绪：照常拉起补发打出（扣的只是建连耗时，没多扣）。
    func testScript_slowConnect_readyInTime_typed() throws {
        let r = makeReceiver()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("vowky-launch-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: marker) }
        var start = Date.distantFuture
        r.enabled = { FileManager.default.fileExists(atPath: marker) && Date().timeIntervalSince(start) >= 1.6 }
        var c = try config(r, present: false, launch: ["/usr/bin/touch", marker])
        c.typingGrace = 0.5
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: 7, relaunchBudget: 3, config: c)
        let result = try runRemote(script, text: "按时的字", before: "sleep 1;", started: { start = $0 })
        pump(0.3)
        XCTAssertEqual(result.reply, .typed(relaunched: true), result.out)
        XCTAssertEqual(r.typed, ["按时的字"])
    }

    /// 生产的时间窗：接收端在却一直不回，远端脚本也在一句话的上限内收场。
    func testScript_productionWindows_silentReceiver_staysWithinSentenceBudget() throws {
        let r = makeReceiver()
        r.enabled = { false }
        var c = try config(r, present: true)
        let production = RemoteInsert.ScriptConfig()
        c.presentWindow = production.presentWindow
        c.typingGrace = production.typingGrace
        let budget = RemoteInsert.sentenceBudget - RemoteInsert.sshMargin
        let script = RemoteInsert.remoteScript(id: UUID().uuidString, budget: budget,
                                               relaunchBudget: RemoteInsert.relaunchBudget - RemoteInsert.sshMargin, config: c)
        let result = try runRemote(script, text: "字")
        XCTAssertEqual(result.reply, .noAnswer("present"))
        XCTAssertLessThan(result.seconds, budget)
        XCTAssertEqual(r.posts, 1)
    }

    // MARK: - 接收端

    private func receiver(enabled: Bool = true, trusted: Bool = true, now: Date = Date(),
                          insertResult: RemoteInsertReceiver.Reason? = nil,
                          startBys: ((Date?) -> Void)? = nil) -> (RemoteInsertReceiver, typed: () -> [String], acks: () -> [String]) {
        var typed: [String] = []
        var acks: [String] = []
        let core = RemoteInsertReceiver(
            isEnabled: { enabled }, isTrusted: { trusted }, now: { now },
            insert: { text, startBy in typed.append(text); startBys?(startBy); return insertResult },
            postAck: { id, ok, reason in acks.append("\(id) \(ok ? 1 : 0) \(reason)") })
        return (core, { typed }, { acks })
    }

    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    func testReceiver_parse() {
        let d = Date(timeIntervalSince1970: 1_800_000_000.5)
        XCTAssertEqual(RemoteInsertReceiver.parse(["text": "字", "id": "abc", "deadline": NSNumber(value: d.timeIntervalSince1970)]),
                       .init(text: "字", id: "abc", deadline: d))
        XCTAssertEqual(RemoteInsertReceiver.parse(["text": "字"]), .init(text: "字", id: nil, deadline: nil))
        XCTAssertNil(RemoteInsertReceiver.parse(["text": ""]))
        XCTAssertNil(RemoteInsertReceiver.parse(nil))
    }

    /// 旧发送端不带编号：照旧打，不回执。
    func testReceiver_legacyWithoutId_typesWithoutAck() async {
        let (core, typed, acks) = receiver()
        core.handle(["text": "旧版发来的"])
        await settle()
        XCTAssertEqual(typed(), ["旧版发来的"])
        XCTAssertEqual(acks(), [])
    }

    /// 接收开关关着：不打、不回（发送端算没应答）。
    func testReceiver_off_ignoresSilently() async {
        let (core, typed, acks) = receiver(enabled: false)
        core.handle(["text": "字", "id": "a1"])
        await settle()
        XCTAssertEqual(typed(), [])
        XCTAssertEqual(acks(), [])
    }

    /// 同一编号补发多次：只打一次，之后的照第一次的结果再回。
    func testReceiver_duplicateId_typesOnce_acksAgain() async {
        let (core, typed, acks) = receiver()
        core.handle(["text": "字", "id": "dup"])
        core.handle(["text": "字", "id": "dup"])   // 还在打：不理
        await settle()
        core.handle(["text": "字", "id": "dup"])   // 打完了：再回一次
        await settle()
        XCTAssertEqual(typed(), ["字"])
        XCTAssertEqual(acks(), ["dup 1 -", "dup 1 -"])
    }

    /// 过了最晚开始时刻才轮到：不打，回 expired（发送端算没应答）。
    func testReceiver_pastDeadline_doesNotType() async {
        let now = Date()
        let (core, typed, acks) = receiver(now: now)
        core.handle(["text": "字", "id": "late", "deadline": NSNumber(value: now.timeIntervalSince1970 - 0.1)])
        await settle()
        XCTAssertEqual(typed(), [])
        XCTAssertEqual(acks(), ["late 0 expired"])
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert fail expired ms=5"), .noAnswer("expired"))
    }

    /// 收到时还在时限内，但主线程被占住、轮到真开始打时已过时限：不打，回 expired（发送端那头已经报没应答了）。
    func testReceiver_deadlinePassesWhileQueued_doesNotType() async {
        var clock = Date()
        var typed: [String] = []
        var acks: [String] = []
        let core = RemoteInsertReceiver(
            isEnabled: { true }, isTrusted: { true }, now: { clock },
            insert: { text, _ in typed.append(text); return nil },
            postAck: { id, ok, reason in acks.append("\(id) \(ok ? 1 : 0) \(reason)") })
        let deadline = clock.addingTimeInterval(1)
        core.handle(["text": "字", "id": "stall", "deadline": NSNumber(value: deadline.timeIntervalSince1970)])
        clock = deadline.addingTimeInterval(0.5)   // 排队这段主线程卡过了时限
        await settle()
        XCTAssertEqual(typed, [])
        XCTAssertEqual(acks, ["stall 0 expired"])
    }

    func testReceiver_withinDeadline_types() async {
        let now = Date()
        var handedDeadline: Date??
        let (core, typed, acks) = receiver(now: now, startBys: { handedDeadline = $0 })
        let deadline = now.addingTimeInterval(1)
        core.handle(["text": "字", "id": "ok", "deadline": NSNumber(value: deadline.timeIntervalSince1970)])
        await settle()
        XCTAssertEqual(typed(), ["字"])
        XCTAssertEqual(acks(), ["ok 1 -"])
        XCTAssertEqual(handedDeadline??.timeIntervalSince1970 ?? 0, deadline.timeIntervalSince1970, accuracy: 0.001,
                       "最晚开始时刻要交给出字流程，它等完修饰键、发按键前还要再看一次")
    }

    /// 出字流程等修饰键时过了时限（它回 expired）：回执 expired，不算打了。
    func testReceiver_insertReportsExpired_acksExpired() async {
        let (core, _, acks) = receiver(insertResult: .expired)
        core.handle(["text": "字", "id": "mw", "deadline": NSNumber(value: Date().timeIntervalSince1970 + 1)])
        await settle()
        XCTAssertEqual(acks(), ["mw 0 expired"])
    }

    /// 出字流程发按键前那一道：只管转来且带时限的字，本机听写、旧发送端的字不受影响。
    func testForwardedTooLate_onlyForForwardedWithDeadline() {
        let now = Date()
        XCTAssertTrue(TextOutputService.forwardedTooLate(.forwarded(startBy: now.addingTimeInterval(-0.01)), now: now))
        XCTAssertFalse(TextOutputService.forwardedTooLate(.forwarded(startBy: now.addingTimeInterval(0.5)), now: now))
        XCTAssertFalse(TextOutputService.forwardedTooLate(.forwarded(startBy: nil), now: now))
        XCTAssertFalse(TextOutputService.forwardedTooLate(.local, now: now))
    }

    /// 接到了但打不了（权限失效）：回失败，不回成功。
    func testReceiver_noAccessibility_acksFailure() async {
        let (core, typed, acks) = receiver(trusted: false)
        core.handle(["text": "字", "id": "ax"])
        await settle()
        XCTAssertEqual(typed(), [])
        XCTAssertEqual(acks(), ["ax 0 noAccessibility"])
    }

    func testReceiver_insertReportsNotTyped_acksFailure() async {
        let (core, _, acks) = receiver(insertResult: .notTyped)
        core.handle(["text": "字", "id": "nt"])
        await settle()
        XCTAssertEqual(acks(), ["nt 0 notTyped"])
    }

    // MARK: - 远端结论的解析

    func testParseReply() {
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert ok ms=43"), .typed(relaunched: false))
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert ok relaunched ms=871\n"), .typed(relaunched: true))
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert fail noAccessibility ms=48"), .refused("noAccessibility"))
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert noack present ms=4008"), .noAnswer("present"))
        XCTAssertEqual(RemoteInsert.parseReply("登录提示\nvowky-remote-insert noack launch-failed ms=48\n"), .noAnswer("launch-failed"))
        XCTAssertEqual(RemoteInsert.parseReply("vowky-remote-insert fail a$b;c ms=1"), .refused("abc"), "原因只留字母数字和连字符")
        XCTAssertNil(RemoteInsert.parseReply(""))
        XCTAssertNil(RemoteInsert.parseReply("something else"))
        XCTAssertNil(RemoteInsert.parseReply("vowky-remote-insert maybe ms=1"))
    }

    // MARK: - 发送端：换主机、判成败、总时长

    private final class FakeSSH {
        var now = Date(timeIntervalSince1970: 1_000)
        var calls: [(host: String, timeout: TimeInterval, script: String)] = []
        var results: [String: RemoteInsert.SSHResult] = [:]
        var cost: TimeInterval = 0.1
    }

    private func send(_ fake: FakeSSH, hosts: [String]) async -> RemoteInsert.Outcome {
        await RemoteInsert.send("字", hosts: hosts, id: "id-1", now: { fake.now }) { host, args, text, timeout in
            XCTAssertEqual(text, "字")
            XCTAssertFalse(args.contains { $0.contains("字") }, "字不能进命令行")
            fake.calls.append((host, timeout, args.last!))
            fake.now = fake.now.addingTimeInterval(min(fake.cost, timeout))
            return fake.results[host] ?? RemoteInsert.SSHResult(status: 255, stdout: "", stderr: "unreachable", timedOut: false)
        }
    }

    /// 远端脚本开头那段参数（`var C={…};`），解析出来按值比，不依赖数字的书写格式。
    private func params(_ script: String) -> [String: Any] {
        guard let start = script.range(of: "var C="), let end = script.range(of: ";\n", range: start.upperBound..<script.endIndex),
              let obj = try? JSONSerialization.jsonObject(with: Data(script[start.upperBound..<end.lowerBound].utf8)) as? [String: Any]
        else { XCTFail("脚本开头没有参数段"); return [:] }
        return obj
    }

    private func reply(_ line: String) -> RemoteInsert.SSHResult {
        .init(status: 0, stdout: "vowky-remote-insert \(line)\n", stderr: "", timedOut: false)
    }

    func testSend_firstHostUnreachable_triesNext() async {
        let fake = FakeSSH()
        fake.results["studio-ts"] = reply("ok ms=40")
        let outcome = await send(fake, hosts: ["studio", "studio-ts"])
        XCTAssertEqual(outcome, .typed(host: "studio-ts", relaunched: false))
        XCTAssertEqual(fake.calls.map(\.host), ["studio", "studio-ts"])
        XCTAssertEqual(params(fake.calls[0].script)["id"] as? String, "id-1")
        XCTAssertEqual(params(fake.calls[1].script)["id"] as? String, "id-1", "换主机也用同一编号，接收端才能去重")
    }

    func testSend_relaunchedCountsAsTyped() async {
        let fake = FakeSSH()
        fake.results["studio"] = reply("ok relaunched ms=1400")
        let outcome = await send(fake, hosts: ["studio", "studio-ts"])
        XCTAssertEqual(outcome, .typed(host: "studio", relaunched: true))
        XCTAssertEqual(fake.calls.count, 1)
    }

    /// 连上了却没确认：算失败，也不换下一个地址再发（同一台机器，可能已经打了）。
    func testSend_noAck_isFailure_doesNotTryNextHost() async {
        let fake = FakeSSH()
        fake.results["studio"] = reply("noack present ms=4000")
        fake.results["studio-ts"] = reply("ok ms=40")
        let outcome = await send(fake, hosts: ["studio", "studio-ts"])
        XCTAssertEqual(outcome, .noAnswer(host: "studio", detail: "present"))
        XCTAssertEqual(fake.calls.count, 1)
    }

    func testSend_refused_isFailure() async {
        let fake = FakeSSH()
        fake.results["studio"] = reply("fail noAccessibility ms=40")
        let outcome = await send(fake, hosts: ["studio", "studio-ts"])
        XCTAssertEqual(outcome, .refused(host: "studio", detail: "noAccessibility"))
        XCTAssertEqual(fake.calls.count, 1)
    }

    /// 远端脚本没给出结论（osascript 出错、远端不是 Mac 等）：连上了，算没应答。
    func testSend_reachedWithoutReply_isNoAnswer() async {
        let fake = FakeSSH()
        fake.results["studio"] = .init(status: 1, stdout: "", stderr: "execution error", timedOut: false)
        let outcome = await send(fake, hosts: ["studio"])
        XCTAssertEqual(outcome, .noAnswer(host: "studio", detail: "exit1"))
    }

    func testSend_allUnreachable() async {
        let fake = FakeSSH()
        let outcome = await send(fake, hosts: ["bogus-a", "bogus-b"])
        XCTAssertEqual(outcome, .unreachable)
        XCTAssertEqual(fake.calls.count, 2)
    }

    /// 一句话的全部等待不超过上限：每次 ssh 的时限 = 剩下的时间；交给远端的时限扣掉余量；剩得太少就不再试。
    func testSend_totalWaitBoundedBySentenceBudget() async {
        let fake = FakeSSH()
        fake.cost = 3.5   // 每个地址都连到超时边上才失败
        fake.results["c"] = reply("ok ms=1")
        let outcome = await send(fake, hosts: ["a", "b", "c"])
        XCTAssertEqual(outcome, .unreachable, "第三个地址已没时间试")
        XCTAssertEqual(fake.calls.map(\.host), ["a", "b"])
        XCTAssertEqual(fake.calls[0].timeout, RemoteInsert.sentenceBudget, accuracy: 0.001)
        XCTAssertEqual(fake.calls[1].timeout, RemoteInsert.sentenceBudget - 3.5, accuracy: 0.001)
        XCTAssertLessThanOrEqual(fake.calls.reduce(0) { $0 + min(fake.cost, $1.timeout) }, RemoteInsert.sentenceBudget)
        // 交给远端的时限扣掉余量；第二个地址开始时已过 3.5 秒：拉起加补发时限 = 5 - 3.5 - 余量
        let first = params(fake.calls[0].script), second = params(fake.calls[1].script)
        XCTAssertEqual(first["budget"] as? Double ?? -1, RemoteInsert.sentenceBudget - RemoteInsert.sshMargin, accuracy: 0.001)
        XCTAssertEqual(first["relaunchBudget"] as? Double ?? -1, RemoteInsert.relaunchBudget - RemoteInsert.sshMargin, accuracy: 0.001)
        XCTAssertEqual(second["budget"] as? Double ?? -1, RemoteInsert.sentenceBudget - 3.5 - RemoteInsert.sshMargin, accuracy: 0.001)
        XCTAssertEqual(second["relaunchBudget"] as? Double ?? -1, RemoteInsert.relaunchBudget - 3.5 - RemoteInsert.sshMargin, accuracy: 0.001)
    }

    /// 生产的时间窗加起来不超上限：接收端在时最多等 presentWindow + typingGrace，再加 ssh 余量。
    func testProductionWindows_fitSentenceBudget() {
        let c = RemoteInsert.ScriptConfig()
        XCTAssertLessThanOrEqual(c.presentWindow + c.typingGrace + RemoteInsert.sshMargin, RemoteInsert.sentenceBudget)
        XCTAssertLessThanOrEqual(RemoteInsert.relaunchBudget, RemoteInsert.sentenceBudget)
        XCTAssertEqual(c.executable, "/Applications/VowKy.app/Contents/MacOS/VowKy")
        XCTAssertEqual(c.launch, ["/usr/bin/open", "-g", "/Applications/VowKy.app"])
        XCTAssertEqual(c.notification, RemoteInsert.notificationName.rawValue)
        XCTAssertEqual(c.ack, RemoteInsert.ackNotificationName.rawValue)
    }

    /// 送给远端脚本的标准输入：字、NUL、建连耗时；字里万一有 NUL 先去掉，远端按最后一个 NUL 切不会切错。
    func testScriptInput_textNulStartup() {
        XCTAssertEqual(RemoteInsert.scriptInput(text: "字", startup: 0.25), Data("字".utf8) + Data([0]) + Data("0.250".utf8))
        XCTAssertEqual(RemoteInsert.scriptInput(text: "a\0b", startup: -1), Data("ab".utf8) + Data([0]) + Data("0.000".utf8))
    }

    func testFailureMessage_onlyForFailures() {
        XCTAssertNil(RemoteInsert.failureMessage(.typed(host: "studio", relaunched: false), hosts: ["studio"]))
        XCTAssertNotNil(RemoteInsert.failureMessage(.unreachable, hosts: ["a", "b"]))
        XCTAssertNotNil(RemoteInsert.failureMessage(.noAnswer(host: "studio", detail: "present"), hosts: ["studio"]))
        XCTAssertNotNil(RemoteInsert.failureMessage(.refused(host: "studio", detail: "noAccessibility"), hosts: ["studio"]))
    }
}
