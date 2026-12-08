import AppKit

/// The three layers in one place: a watcher that spends nothing, Haiku picks what matters,
/// Opus answers the few things that earn it.
@MainActor
final class AdvisorEngine: ObservableObject {
    enum Phase: Equatable {
        case idle
        case paused
        case running
        case finished
    }

    @Published private(set) var phase: Phase = .idle
    /// While the panel is open, whatever has been on screen for a moment counts as seen.
    @Published private(set) var cards: [Card] = [] {
        didSet { if panelVisible { scheduleSeen() } }
    }
    @Published private(set) var isJudging = false
    @Published private(set) var problem: String?
    @Published private(set) var hasUnread = false
    /// Bumped on every open so the list can return to the newest card.
    @Published private(set) var openCount = 0
    /// Without the transcriber nothing ever starts, so the panel says so instead of waiting silently.
    @Published private(set) var transcriberMissing = false

    var isRequesting: Bool { cards.contains { $0.isRequested && $0.state == .running } }

    private let environment = ProcessInfo.processInfo.environment
    private lazy var home = FileManager.default.homeDirectoryForCurrentUser
    private lazy var sessionsRoot: URL = environment["LIVE_ADVISOR_SESSIONS_ROOT"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent("Library/Application Support/LiveTranslator/Sessions", isDirectory: true)

    private var policy: AdvisorPolicy = {
        var policy = AdvisorPolicy()
        if ProcessInfo.processInfo.environment["LIVE_ADVISOR_FAST"] == "1" {
            policy.pace = .init(startDelay: 10, periodic: 30, minimumGap: 15, minimumCharacters: 40)
        }
        return policy
    }()

    /// The person's own notes. An environment override lets the end-to-end test point at made-up notes.
    private lazy var contextFolders: [String] = AppConfig.existingFolders(
        environment["LIVE_ADVISOR_CONTEXT_FOLDERS"].map { $0.split(separator: ":").map(String.init) }
            ?? AppConfig.load().contextFolders,
        home: home.path
    )
    /// What the notes say about this meeting's history, handed to every later proposal.
    private var background: String?
    private var historyAttempts = 0
    private var lastHistoryAt: Date?
    private var historyRunning = false
    private var followUpUsed = 0
    private var lastFollowUpAt: Date?
    private var windowTitle: String?

    private var watcher: SessionWatcher?
    private var ticker: Timer?
    private var folder: URL?
    private var startedAt = Date()
    private var transcript: [TranscriptLine] = []
    private var judgedCount = 0
    private var memo = ""
    private var lastJudgeAt: Date?
    private var triggerPending = false
    private var panelOpenPending = false
    private var automaticUsed = 0
    private var researchUsed = 0
    /// Opens that found nothing new since the last look. Counted so a change can be measured, not guessed.
    private var panelOpens = 0
    private var emptyOpens = 0
    private var lastOpenAt: Date?
    private var queue: [String] = []
    private var jobRunning = false
    private var panelVisible = false
    private var panelOpenedAt = Date()
    #if DEBUG
    private var pressedNow = false
    #endif

    func start() {
        loadPreviousCards()
        let watcher = SessionWatcher(root: sessionsRoot)
        watcher.onStart = { [weak self] folder, startedAt in
            Task { @MainActor in self?.recordingStarted(folder: folder, startedAt: startedAt) }
        }
        watcher.onTitle = { [weak self] title in
            Task { @MainActor in self?.receivedTitle(title) }
        }
        watcher.onLines = { [weak self] lines in
            Task { @MainActor in self?.received(lines) }
        }
        watcher.onEnd = { [weak self] in
            Task { @MainActor in self?.recordingEnded() }
        }
        watcher.start()
        self.watcher = watcher
    }

    // MARK: Recording lifecycle

    private func recordingStarted(folder: URL, startedAt: Date) {
        self.folder = folder
        self.startedAt = startedAt
        transcript = []
        judgedCount = 0
        memo = ""
        lastJudgeAt = nil
        triggerPending = false
        panelOpenPending = false
        automaticUsed = 0
        researchUsed = 0
        panelOpens = 0
        emptyOpens = 0
        lastOpenAt = nil
        background = nil
        historyAttempts = 0
        lastHistoryAt = nil
        followUpUsed = 0
        lastFollowUpAt = nil
        windowTitle = nil
        queue = []
        cards = []
        problem = nil
        hasUnread = false

        phase = .running

        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
    }

    private func receivedTitle(_ title: String) {
        guard phase == .running, windowTitle != title else { return }
        windowTitle = title
        startHistoryIfDue()
    }

    private func received(_ lines: [TranscriptLine]) {
        transcript.append(contentsOf: lines)
        if phase == .running {
            if historyAttempts == 0, transcript.reduce(0, { $0 + $1.text.count }) >= AdvisorPolicy.firstHistoryCharacters {
                startHistoryIfDue()
            } else if background != nil || historyAttempts >= Self.historyAttemptLimit {
                startFollowUpHistory(in: lines)
            }
        }
        if lines.contains(where: { AdvisorPolicy.trigger(in: $0) != nil }) {
            triggerPending = true
        }
        if problem == Self.noSpeechYet { problem = nil }
        #if DEBUG
        // The end-to-end test presses the button a person would press mid-meeting.
        if environment["LIVE_ADVISOR_PRESS_NOW"] == "1", !pressedNow, transcript.count >= 8 {
            pressedNow = true
            requestNow()
        }
        #endif
        evaluate()
    }

    private func recordingEnded() {
        ticker?.invalidate()
        ticker = nil
        phase = .finished
        hasUnread = false
        save()
        writeSummary()
        UsageLog.writePanel(opens: panelOpens, empty: emptyOpens, shownCards: AdvisorPolicy.feed(cards).count)
    }

    // MARK: User actions

    func checkTranscriber() {
        var found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppConfig.transcriberBundleID) != nil
        #if DEBUG
        if environment["LIVE_ADVISOR_NO_TRANSCRIBER"] == "1" { found = false }
        #endif
        transcriberMissing = !found
    }

    func panelOpened() {
        panelVisible = true
        checkTranscriber()
        panelOpenedAt = Date()
        if phase == .running {
            let since = lastOpenAt ?? startedAt
            panelOpens += 1
            if !AdvisorPolicy.feed(cards).contains(where: { $0.updatedAt > since }) { emptyOpens += 1 }
            lastOpenAt = panelOpenedAt
        }
        openCount += 1
        hasUnread = false
        panelOpenPending = true
        evaluate()
        scheduleSeen()
    }

    private var seenCheckPending = false

    /// Marks cards read once they have stayed on the open panel for a moment, so the highlight only
    /// points at what is new and does not wait for the panel to close.
    private func scheduleSeen() {
        guard !seenCheckPending, cards.contains(where: \.isUnread) else { return }
        seenCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + AdvisorPolicy.minimumSeenSeconds + 0.1) { [weak self] in
            guard let self else { return }
            self.seenCheckPending = false
            guard self.panelVisible else { return }
            let now = Date()
            let seen = self.cards.indices.filter {
                self.cards[$0].isUnread && AdvisorPolicy.wasSeen(self.cards[$0], openedAt: self.panelOpenedAt, closedAt: now)
            }
            if seen.isEmpty {
                self.scheduleSeen()
                return
            }
            for index in seen { self.cards[index].readAt = now }
            self.save()
        }
    }

    func panelClosed() {
        panelVisible = false
        let now = Date()
        for index in cards.indices where AdvisorPolicy.wasSeen(cards[index], openedAt: panelOpenedAt, closedAt: now) {
            cards[index].readAt = now
        }
        save()
    }

    func markRead(cardID: String) {
        update(cardID) { $0.readAt = Date() }
    }

    /// The button (and its shortcut) for "look this up now": it searches what was said in the last two
    /// minutes, which is where the person's own "I should check that" comes from. When nothing there can
    /// be looked up it falls back to suggesting the next move. It skips the job queue: a person is waiting.
    func requestNow() {
        guard phase == .running, !isRequesting else { return }
        guard !transcript.isEmpty else {
            problem = Self.noSpeechYet
            return
        }
        problem = nil
        var card = Card(kind: .question, title: "直近の話を調べています", note: "", research: true, confidence: 1, createdAt: Date())
        card.requested = true
        card.state = .running
        cards.insert(card, at: 0)
        save()
        Task {
            await runLookup(card)
            save()
            if phase == .finished { writeSummary() }
        }
    }

    /// The button for "pass what I was asked to Claude": it finds requests in the last five minutes and
    /// shows each as a card. Nothing runs here; the card opens a new session in the Claude app, already typed,
    /// and the person's own Enter there is the go-ahead. That keeps this app read-only.
    func findTasks() {
        guard phase == .running, !isRequesting else { return }
        guard !transcript.isEmpty else {
            problem = Self.noSpeechYet
            return
        }
        problem = nil
        var card = Card(kind: .task, title: "依頼を探しています", note: "", research: false, confidence: 1, createdAt: Date())
        card.requested = true
        card.state = .running
        cards.insert(card, at: 0)
        save()
        Task {
            await runTasks(card)
            save()
            if phase == .finished { writeSummary() }
        }
    }

    func handOff(cardID: String) {
        guard let card = cards.first(where: { $0.id == cardID }),
              let text = card.handoffPrompt,
              let url = AdvisorPolicy.handoffURL(text) else { return }
        guard NSWorkspace.shared.open(url) else {
            problem = "Claude アプリを開けませんでした"
            return
        }
        update(cardID) {
            $0.handedOffAt = Date()
            $0.readAt = Date()
        }
        save()
    }

    private func runTasks(_ card: Card) async {
        let recent = AdvisorPolicy.taskLines(transcript, now: Date()).map(\.rendered).joined(separator: "\n")
        let call = ClaudeCall(
            job: .tasks,
            model: "sonnet",
            effort: "low",
            system: Prompts.taskSystem,
            schema: Prompts.taskSchema,
            budgetUSD: 0.10,
            timeout: 45,
            prompt: Prompts.taskPrompt(memo: memo, transcript: recent)
        )
        let result = await ClaudeRunner.run(call)
        guard let data = result.structured, let output = try? JSONDecoder().decode(TaskOutput.self, from: data) else {
            finish(card.id, failure: Self.message(for: result.failure))
            return
        }
        let found = Array(output.tasks.filter { !$0.instruction.isEmpty }.prefix(AdvisorPolicy.taskLimitPerPress))
        guard !found.isEmpty else {
            update(card.id) { $0.title = "依頼は見つかりませんでした"; $0.conclusion = "直近5分の発言に、任せられる作業はありません" }
            finish(card.id, failure: nil)
            return
        }
        cards.removeAll { $0.id == card.id }
        let now = Date()
        // Inserted oldest first so the latest request ends up on top.
        for item in found.reversed() {
            var task = Card(kind: .task, title: item.title, note: "", research: false, confidence: 1, createdAt: now)
            task.requested = true
            task.conclusion = "「\(item.quote)」"
            task.handoffPrompt = AdvisorPolicy.handoffText(
                instruction: item.instruction,
                quote: item.quote,
                meeting: windowTitle,
                folder: folder?.path
            )
            cards.insert(task, at: 0)
            finish(task.id, failure: nil)
        }
    }

    func enableForThisMeeting() {
        guard phase == .paused else { return }
        phase = .running
        evaluate()
    }

    func disableForThisMeeting() {
        guard phase == .running else { return }
        phase = .paused
    }

    func run(cardID: String) {
        guard let index = cards.firstIndex(where: { $0.id == cardID }), cards[index].state != .running else { return }
        cards[index].state = .running
        cards[index].failure = nil
        enqueue(cardID)
        save()
    }

    // MARK: Judge

    private func evaluate() {
        guard phase == .running, !isJudging else { return }
        let pending = transcript[min(judgedCount, transcript.count)...]
        let characters = pending.reduce(0) { $0 + $1.text.count }
        let reason = policy.judgeReason(
            now: Date(),
            startedAt: startedAt,
            lastJudgeAt: lastJudgeAt,
            unjudgedCharacters: characters,
            triggerPending: triggerPending,
            panelOpened: panelOpenPending
        )
        panelOpenPending = false
        guard reason != nil else { return }
        judge(
            upTo: transcript.count,
            takeawayLines: AdvisorPolicy.takeawayLines(in: pending),
            text: Self.tail(pending.map(\.rendered).joined(separator: "\n"), limit: 6000)
        )
    }

    private func judge(upTo end: Int, takeawayLines: [String], text: String) {
        isJudging = true
        triggerPending = false
        lastJudgeAt = Date()
        let seen = cards.map(\.title)
        let call = ClaudeCall(
            job: .judge,
            model: "haiku",
            effort: "low",
            system: Prompts.judgeSystem,
            schema: Prompts.judgeSchema,
            timeout: 60,
            prompt: Prompts.judgePrompt(memo: memo, seen: seen, takeawayLines: takeawayLines, transcript: text)
        )
        Task {
            let result = await ClaudeRunner.run(call)
            guard let data = result.structured,
                  var output = try? JSONDecoder().decode(JudgeOutput.self, from: data) else {
                isJudging = false
                report(result.failure)
                return
            }
            let titles = await tightened(output.cards.map { AdvisorPolicy.titleRequest($0.title, kind: $0.kind) })
            for index in output.cards.indices { output.cards[index].title = titles[index] }
            isJudging = false
            problem = nil
            judgedCount = end
            memo = output.memo
            accept(output.cards)
            if !takeawayLines.isEmpty, !output.cards.contains(where: { $0.kind == .takeaway }) {
                startLatestResearchCandidate()
            }
            startHistoryIfDue()
            save()
            // The last judge can land after the meeting ended.
            if phase == .finished { writeSummary() }
        }
    }

    private func accept(_ items: [JudgeOutput.Item]) {
        for item in items where !AdvisorPolicy.isDuplicate(item.title, of: cards.map(\.title)) {
            // A stuck discussion keeps rewording itself. Only the latest untouched suggestion stays.
            if item.kind == .direction {
                cards.removeAll { $0.kind == .direction && $0.state == .candidate }
            }
            var card = Card(
                kind: item.kind,
                title: item.title,
                note: item.note,
                research: item.research,
                confidence: item.confidence,
                searchQuestions: item.search_questions,
                createdAt: Date()
            )
            var runNow = AdvisorPolicy.shouldRunAutomatically(item, usedAutomatic: automaticUsed, usedResearch: researchUsed)
            // One discussion should not buy the same advice twice. Later rewordings wait for a press.
            if item.kind == .direction, hasRecentDirection { runNow = false }
            #if DEBUG
            // The end-to-end test presses the button a person would press on a suggestion.
            if environment["LIVE_ADVISOR_PRESS_DIRECTION"] == "1", item.kind == .direction { runNow = true }
            #endif
            if runNow {
                if item.kind == .direction { automaticUsed += 1 } else { researchUsed += 1 }
                card.startedAutomatically = true
                card.state = .running
                cards.insert(card, at: 0)
                enqueue(card.id)
            } else {
                cards.insert(card, at: 0)
            }
        }
    }

    /// A question often becomes a candidate just before the person says "I'll check". The judge then
    /// sees the same topic and stays silent, so the promise is honoured here instead of by the model.
    private func startLatestResearchCandidate() {
        guard researchUsed < AdvisorPolicy.researchLimitPerMeeting,
              let card = cards.first(where: {
                  $0.kind == .question && $0.state == .candidate && $0.research
              }) else { return }
        researchUsed += 1
        update(card.id) { $0.startedAutomatically = true }
        run(cardID: card.id)
    }

    private var hasRecentDirection: Bool {
        cards.contains {
            $0.kind == .direction && ($0.state == .running || $0.state == .done)
                && Date().timeIntervalSince($0.createdAt) < 600
        }
    }

    // MARK: Background from the person's notes

    /// As soon as the window title or the first lines give names to search for, again after the first
    /// judge, and once more five minutes later if the names were not out yet.
    /// It runs beside the job queue: it reads files, not the web, and the answer matters most early.
    private func startHistoryIfDue() {
        guard !contextFolders.isEmpty, background == nil, !historyRunning,
              historyAttempts < Self.historyAttemptLimit,
              historyAttempts < 2 || lastHistoryAt.map({ Date().timeIntervalSince($0) >= Self.historyRetryGap }) ?? true else { return }
        historyAttempts += 1
        lastHistoryAt = Date()
        runHistory(focus: nil)
    }

    /// "How much did we quote last time?" mid-meeting: the notes are searched again for that question,
    /// because the first search only covered what the opening was about.
    private func startFollowUpHistory(in lines: [TranscriptLine]) {
        guard !contextFolders.isEmpty,
              let line = AdvisorPolicy.followUpFocus(in: lines, now: Date(), lastAt: lastFollowUpAt, used: followUpUsed, running: historyRunning)
        else { return }
        followUpUsed += 1
        lastFollowUpAt = Date()
        runHistory(focus: line.rendered)
    }

    private func runHistory(focus: String?) {
        historyRunning = true
        let call = ClaudeCall(
            job: .history,
            model: "sonnet",
            effort: "medium",
            system: Prompts.historySystem,
            schema: Prompts.historySchema,
            tools: ["Read", "Grep", "Glob"],
            budgetUSD: 0.5,
            folders: contextFolders,
            timeout: 180,
            prompt: Prompts.historyPrompt(
                folders: contextFolders,
                windowTitle: windowTitle,
                focus: focus,
                memo: memo,
                transcript: Self.tail(transcript.map(\.rendered).joined(separator: "\n"), limit: 6000)
            )
        )
        Task {
            let result = await ClaudeRunner.run(call)
            historyRunning = false
            guard let data = result.structured,
                  let output = try? JSONDecoder().decode(HistoryOutput.self, from: data) else {
                report(result.failure)
                return
            }
            // Nothing found is not news. The card only appears when there is history to show.
            guard output.found, !output.conclusion.isEmpty,
                  !AdvisorPolicy.isDuplicate(output.title, of: cards.filter { $0.kind == .history }.map(\.title)) else { return }
            await addHistoryCard(output)
            save()
            if phase == .finished { writeSummary() }
        }
    }

    private func addHistoryCard(_ output: HistoryOutput) async {
        let pointCount = min(output.points.count, 3)
        let lines = await tightened(
            [TightenRequest(text: output.conclusion, limit: AdvisorPolicy.answerLimit),
             AdvisorPolicy.titleRequest(output.title, kind: .history)]
                + output.points.prefix(3).map { TightenRequest(text: $0, limit: AdvisorPolicy.pointLimit) }
        )
        let files = Array(output.files.filter { $0.hasPrefix("/") }.prefix(5))
        // A later search adds to what the proposals know rather than replacing the opening's history.
        background = [background, output.background].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        recordContext(files)
        var card = Card(kind: .history, title: lines[1], note: "", research: false, confidence: 1, createdAt: Date())
        card.conclusion = lines[0]
        card.points = Array(lines[2..<(2 + pointCount)])
        card.askNext = output.ask_next.isEmpty ? nil : output.ask_next
        card.sources = files.map { CardSource(title: Self.shortPath($0), url: URL(fileURLWithPath: $0).absoluteString) }
        card.state = .done
        card.finishedAt = Date()
        cards.insert(card, at: 0)
        if !panelVisible, phase != .finished { hasUnread = true }
    }

    private static let historyAttemptLimit = 3
    private static let historyRetryGap: TimeInterval = 300

    /// The last two parts of a path: enough to recognise the note without a long line.
    private static func shortPath(_ path: String) -> String {
        path.split(separator: "/").suffix(2).joined(separator: "/")
    }

    // MARK: Opus jobs

    private func enqueue(_ id: String) {
        queue.append(id)
        runNextJob()
    }

    /// One job at a time, so a burst of questions cannot spend the meeting's allowance at once.
    private func runNextJob() {
        guard !jobRunning, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard let card = cards.first(where: { $0.id == id }) else {
            runNextJob()
            return
        }
        jobRunning = true
        Task {
            if card.isRequested {
                await runRequest(card)
            } else if card.kind == .direction {
                await runDirection(card)
            } else {
                await runResearch(card)
            }
            jobRunning = false
            save()
            // A job can outlive the meeting, so the summary is rewritten when it lands.
            if phase == .finished { writeSummary() }
            runNextJob()
        }
    }

    private func runResearch(_ card: Card) async {
        guard let question = card.searchQuestions.first ?? (card.research ? card.title : nil) else {
            finish(card.id, failure: "調査に渡せる問いがありません")
            return
        }
        recordQuery(question)
        let result = await ClaudeRunner.run(webCall(question: question))
        guard let data = result.structured, let output = try? JSONDecoder().decode(ResearchOutput.self, from: data) else {
            finish(card.id, failure: Self.message(for: result.failure))
            return
        }
        let lines = await tightened(
            [TightenRequest(text: output.conclusion, limit: AdvisorPolicy.answerLimit)]
                + output.points.prefix(3).map { TightenRequest(text: $0, limit: AdvisorPolicy.pointLimit) }
        )
        update(card.id) {
            $0.conclusion = lines[0]
            $0.points = Array(lines.dropFirst())
            $0.sources = output.sources
        }
        finish(card.id, failure: nil)
    }

    /// Two stages so the search route never sees the meeting: the web stage gets anonymous questions
    /// only, and the reasoning stage that reads the discussion has no tools at all.
    private func runDirection(_ card: Card) async {
        // What this meeting already found counts, so the advice does not call it unknown.
        var findings = findings(excluding: card.id)
        for question in card.searchQuestions.prefix(2) {
            recordQuery(question)
            let result = await ClaudeRunner.run(webCall(question: question))
            if let data = result.structured, let output = try? JSONDecoder().decode(ResearchOutput.self, from: data) {
                findings.append("問い：\(question)\n結論：\(output.conclusion)\n補足：\(output.points.joined(separator: "、"))")
                update(card.id) { $0.sources = Array(($0.sources + output.sources.prefix(2)).prefix(4)) }
            }
        }

        let recent = Self.tail(transcript.map(\.rendered).joined(separator: "\n"), limit: 4000)
        let call = ClaudeCall(
            job: .direction,
            model: "opus",
            effort: "medium",
            system: Prompts.directionSystem,
            schema: Prompts.directionSchema,
            budgetUSD: 0.15,
            timeout: 60,
            prompt: Prompts.directionPrompt(card: card, memo: memo, transcript: recent, findings: findings, background: background)
        )
        let result = await ClaudeRunner.run(call)
        guard let data = result.structured, let output = try? JSONDecoder().decode(DirectionOutput.self, from: data) else {
            finish(card.id, failure: Self.message(for: result.failure))
            return
        }
        await apply(output, to: card.id)
    }

    /// Two stages, as everywhere else: Haiku reads the last two minutes with no tools and writes
    /// anonymous questions, and only those questions reach the web. Both searches run at once.
    private func runLookup(_ card: Card) async {
        let recent = AdvisorPolicy.lookupLines(transcript, now: Date()).map(\.rendered).joined(separator: "\n")
        let call = ClaudeCall(
            job: .lookup,
            model: "haiku",
            effort: "low",
            system: Prompts.lookupSystem,
            schema: Prompts.lookupSchema,
            timeout: 30,
            prompt: Prompts.lookupPrompt(memo: memo, transcript: recent)
        )
        let result = await ClaudeRunner.run(call)
        guard let data = result.structured, let output = try? JSONDecoder().decode(LookupOutput.self, from: data) else {
            finish(card.id, failure: Self.message(for: result.failure))
            return
        }
        let questions = Array(output.search_questions.filter { !$0.isEmpty }.prefix(2))
        guard !questions.isEmpty else {
            // Nothing public to check: the press still gets an answer, the next move to make.
            update(card.id) { $0.kind = .direction; $0.title = "今やるとよいこと" }
            await runRequest(card)
            return
        }
        questions.forEach(recordQuery)
        update(card.id) { $0.title = output.title; $0.searchQuestions = questions }
        let answers = await withTaskGroup(of: (Int, ResearchOutput?).self) { group in
            for (index, question) in questions.enumerated() {
                group.addTask {
                    let result = await ClaudeRunner.run(self.webCall(question: question))
                    return (index, result.structured.flatMap { try? JSONDecoder().decode(ResearchOutput.self, from: $0) })
                }
            }
            var answers = [ResearchOutput?](repeating: nil, count: questions.count)
            for await (index, output) in group { answers[index] = output }
            return answers
        }
        let found = answers.compactMap { $0 }
        guard let first = found.first else {
            finish(card.id, failure: "調べた範囲では答えが見つかりませんでした")
            return
        }
        // The second search answers a neighbouring question, so its conclusion leads the points.
        let extra = found.dropFirst().map(\.conclusion) + first.points
        let lines = await tightened(
            [TightenRequest(text: first.conclusion, limit: AdvisorPolicy.answerLimit),
             AdvisorPolicy.titleRequest(output.title, kind: .question)]
                + extra.prefix(3).map { TightenRequest(text: $0, limit: AdvisorPolicy.pointLimit) }
        )
        update(card.id) {
            $0.title = lines[1]
            $0.conclusion = lines[0]
            $0.points = Array(lines.dropFirst(2))
            $0.sources = Array(found.flatMap { $0.sources.prefix(2) }.prefix(4))
        }
        finish(card.id, failure: nil)
    }

    /// Reads the whole meeting so far with no tools, so the answer comes back while it still matters.
    private func runRequest(_ card: Card) async {
        let call = ClaudeCall(
            job: .direction,
            model: "opus",
            effort: "medium",
            system: Prompts.requestSystem,
            schema: Prompts.requestSchema,
            budgetUSD: 0.15,
            timeout: 60,
            prompt: Prompts.requestPrompt(
                memo: memo,
                transcript: Self.tail(transcript.map(\.rendered).joined(separator: "\n"), limit: 8000),
                findings: findings(excluding: card.id),
                background: background
            )
        )
        let result = await ClaudeRunner.run(call)
        guard let data = result.structured, let output = try? JSONDecoder().decode(DirectionOutput.self, from: data) else {
            finish(card.id, failure: Self.message(for: result.failure))
            return
        }
        await apply(output, to: card.id)
    }

    private func findings(excluding id: String) -> [String] {
        cards.compactMap { other in
            // The history card reaches proposals through `background`, with more than its short lines.
            guard other.id != id, other.kind != .history, other.state == .done, let conclusion = other.conclusion else { return nil }
            return "問い：\(other.title)\n結論：\(conclusion)"
        }
    }

    private func apply(_ output: DirectionOutput, to id: String) async {
        let title = output.title.flatMap { $0.isEmpty ? nil : $0 }
        let pointCount = min(output.points.count, 3)
        let lines = await tightened(
            [TightenRequest(text: output.recommendation, limit: AdvisorPolicy.answerLimit)]
                + output.points.prefix(3).map { TightenRequest(text: $0, limit: AdvisorPolicy.pointLimit) }
                + (title.map { [AdvisorPolicy.titleRequest($0, kind: .direction)] } ?? [])
        )
        update(id) {
            if title != nil, let last = lines.last { $0.title = last }
            $0.recommendation = lines[0]
            $0.points = Array(lines[1..<(1 + pointCount)])
            $0.options = output.options
            $0.askNext = output.ask_next
            $0.unknowns = output.unknowns.isEmpty ? nil : output.unknowns
        }
        finish(id, failure: nil)
    }

    /// Rewrites only the lines that break their limit, once, with the cheap model.
    /// If that fails the original stays, because a long answer beats no answer.
    private func tightened(_ requests: [TightenRequest]) async -> [String] {
        var lines = requests.map(\.text)
        let targets = requests.indices.filter { AdvisorPolicy.needsTightening(requests[$0]) }
        guard !targets.isEmpty else { return lines }
        let call = ClaudeCall(
            job: .tighten,
            model: "haiku",
            effort: "low",
            system: Prompts.tightenSystem,
            schema: Prompts.tightenSchema,
            timeout: 30,
            prompt: Prompts.tightenPrompt(targets.map { requests[$0] })
        )
        let result = await ClaudeRunner.run(call)
        guard let data = result.structured,
              let output = try? JSONDecoder().decode(TightenOutput.self, from: data),
              output.items.count == targets.count else { return lines }
        for (index, rewritten) in zip(targets, output.items) {
            lines[index] = AdvisorPolicy.pick(requests[index], rewritten: rewritten)
        }
        return lines
    }

    nonisolated private func webCall(question: String) -> ClaudeCall {
        ClaudeCall(
            job: .research,
            model: "opus",
            effort: "low",
            system: Prompts.researchSystem,
            schema: Prompts.researchSchema,
            tools: ["WebSearch", "WebFetch"],
            budgetUSD: 0.30,
            timeout: 90,
            prompt: question
        )
    }

    private func update(_ id: String, _ change: (inout Card) -> Void) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        change(&cards[index])
    }

    private func finish(_ id: String, failure: String?) {
        update(id) {
            $0.state = failure == nil ? .done : .failed
            $0.failure = failure
            $0.finishedAt = Date()
        }
        if failure == nil, !panelVisible, phase != .finished {
            hasUnread = true
        }
    }

    private func report(_ failure: ClaudeResult.Failure?) {
        problem = Self.message(for: failure)
    }

    private static let noSpeechYet = "まだ発言を拾えていません"

    private static func message(for failure: ClaudeResult.Failure?) -> String {
        switch failure {
        case .timeout: return "時間内に終わらなかったので打ち切りました"
        case .budget: return "上限額に達したので打ち切りました"
        case .notFound: return "claude コマンドが見つかりません"
        case .notLoggedIn: return "Claude Code にログインしてください"
        case .limitReached: return "Claude の利用上限に達した可能性があります"
        case .unavailable: return "Claude に一時的につながりません。次の判定でやり直します"
        default: return "判定を呼び出せませんでした"
        }
    }

    private static func tail(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.suffix(limit))
    }

    // MARK: Files in the meeting folder

    private func recordQuery(_ question: String) {
        guard let folder else { return }
        let record: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "question": question]
        guard var line = try? JSONSerialization.data(withJSONObject: record) else { return }
        line.append(0x0A)
        let file = folder.appendingPathComponent("advisor-queries.jsonl")
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: file)
        }
    }

    /// Which notes the background stage relied on. Paths only, beside the web questions.
    private func recordContext(_ files: [String]) {
        guard let folder, !files.isEmpty else { return }
        let record: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "files": files]
        guard var line = try? JSONSerialization.data(withJSONObject: record, options: [.withoutEscapingSlashes]) else { return }
        line.append(0x0A)
        let file = folder.appendingPathComponent("advisor-context.jsonl")
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: file)
        }
    }

    private func save() {
        guard let folder else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? encoder.encode(cards) {
            try? data.write(to: folder.appendingPathComponent("advisor-cards.json"), options: .atomic)
        }
    }

    /// A readable record beside the transcript. Marked as AI output so it never passes for a decision.
    private func writeSummary() {
        guard let folder else { return }
        guard !cards.isEmpty else { return }
        var lines = ["# 助言さんの記録", "", "会議中に AI が提案した内容で、決定事項ではない。", ""]
        if !memo.isEmpty { lines += ["## 要点メモ", "", memo, ""] }
        for card in cards {
            lines.append("## [\(card.kind.label)] \(card.title)")
            lines.append("")
            lines.append(card.note)
            if let recommendation = card.recommendation { lines.append("- 推奨：\(recommendation)") }
            if let reasoning = card.reasoning { lines.append("- 理由：\(reasoning)") }
            for point in card.points ?? [] { lines.append("- 補足：\(point)") }
            for option in card.options { lines.append("- 案「\(option.name)」：\(option.good) ／ \(option.bad)") }
            if let ask = card.askNext, !ask.isEmpty { lines.append("- 聞くとよいこと：\(ask)") }
            if let unknowns = card.unknowns { lines.append("- 未確認：\(unknowns)") }
            if let conclusion = card.conclusion { lines.append("- 結論：\(conclusion)") }
            if let detail = card.detail, !detail.isEmpty { lines.append("- 補足：\(detail)") }
            if card.handedOffAt != nil { lines.append("- Claude アプリへ渡した") }
            for source in card.sources { lines.append("- 出典：\(source.title) \(source.url)") }
            lines.append("")
        }
        try? lines.joined(separator: "\n").write(
            to: folder.appendingPathComponent("advisor.md"),
            atomically: true,
            encoding: .utf8
        )
    }

    /// After a restart, show the results from the last 12 hours until the next recording starts.
    /// Only finished results come back: the transcript behind a candidate is gone.
    private func loadPreviousCards() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: sessionsRoot.path),
              let newest = names.filter({ $0.first?.isNumber == true }).sorted(by: >).first,
              let started = SessionWatcher.startDate(fromFolderName: newest),
              Date().timeIntervalSince(started) < 12 * 3600 else { return }
        let file = sessionsRoot.appendingPathComponent(newest).appendingPathComponent("advisor-cards.json")
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var saved = ((try? decoder.decode([Card].self, from: data)) ?? []).filter { $0.state == .done }
        if !saved.isEmpty {
            // Yesterday's news is not news: restored cards never come back highlighted.
            let now = Date()
            for index in saved.indices { saved[index].readAt = now }
            cards = saved
            phase = .finished
        }
    }

    #if DEBUG
    func loadFixture() {
        phase = .running
        cards = Fixture.cards
    }

    func previewMenuBar(_ state: String) {
        phase = state == "idle" ? .idle : .running
        hasUnread = state == "insight"
    }
    #endif
}
