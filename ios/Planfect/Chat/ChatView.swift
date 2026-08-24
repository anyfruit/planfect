import SwiftUI
import UIKit

struct QuestionAnswer { let question: PlanQuestion; let selected: [String] }

struct ChatItem: Identifiable {
    let id = UUID()
    enum Role { case user, assistant }
    enum Content {
        case text(Role, String)
        case questions([PlanQuestion])
        case receipt(Receipt)
        case divider(String)   // a context seam ("New day") — visible transcript keeps flowing
    }
    let content: Content
    var isError = false   // a failed turn — rendered with a Retry button

    static func user(_ s: String) -> ChatItem { .init(content: .text(.user, s)) }
    static func assistant(_ s: String) -> ChatItem { .init(content: .text(.assistant, s)) }
    static func error(_ s: String) -> ChatItem { .init(content: .text(.assistant, s), isError: true) }
    static func questions(_ q: [PlanQuestion]) -> ChatItem { .init(content: .questions(q)) }
    static func receipt(_ r: Receipt) -> ChatItem { .init(content: .receipt(r)) }
    static func divider(_ s: String) -> ChatItem { .init(content: .divider(s)) }
}

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var items: [ChatItem] = []
    @Published var input = ""
    @Published var sending = false
    /// The reply as it streams in, and what the turn is doing before any text exists.
    @Published var streamingText = ""
    @Published var streamingStatus = String(localized: "Planning…")
    /// A turn we sent but never saw finish (backgrounded, killed, network dropped). The server
    /// keeps running it and saves the result, so we collect it by id when we're back. The send
    /// time rides along so a turn from a previous session — long past any runtime we've measured —
    /// isn't chased with the same patience as one that may still be mid-flight.
    private static let pendingTurnKey = "planfect.pendingTurn"
    private static let pendingTurnAtKey = "planfect.pendingTurnAt"
    private var collecting = false
    @Published var showPaywall = false
    /// The id of the one question card the user can still answer. Cleared the moment they move on
    /// (send a new message, answer it, or the assistant replies again) so a stale card locks and a
    /// late tap can't post an answer to a superseded question.
    @Published var activeQuestionID: UUID? = nil

    private var supa: SupabaseManager?
    private var history: [JSONValue] = []   // full LLM thread, sent every turn so context persists
    private var lastMessageAt: Date?        // when the conversation last changed (drives the overnight reset)

    // MARK: - AI-consent gate (App Store 5.1.1(i) / 5.1.2(i))
    // Nothing is sent to the third-party AI provider until the user has agreed IN-APP. `ensureConsent`
    // gates every send/answer; the sheet (bound to `showConsent`) calls grant/decline. One-time.
    @Published var showConsent = false
    private var pendingAfterConsent: (() -> Void)?
    static let consentKey = "planfect.aiConsent.v1"
    /// Shared with the first-run flow, which asks for consent on first open rather than waiting for
    /// the first send — both write the same key, so whichever asks first settles it.
    static var hasStoredAIConsent: Bool { UserDefaults.standard.bool(forKey: consentKey) }
    static func storeAIConsent() { UserDefaults.standard.set(true, forKey: consentKey) }
    var hasAIConsent: Bool { Self.hasStoredAIConsent }

    /// True if the user has already consented; otherwise stash `proceed`, show the sheet, return false.
    private func ensureConsent(then proceed: @escaping () -> Void) -> Bool {
        if hasAIConsent { return true }
        pendingAfterConsent = proceed
        showConsent = true
        return false
    }
    /// User agreed — persist it and run whatever was waiting (the original send/answer).
    func grantAIConsent() {
        UserDefaults.standard.set(true, forKey: Self.consentKey)
        showConsent = false
        let go = pendingAfterConsent; pendingAfterConsent = nil
        go?()
    }
    /// User declined — dismiss; nothing is sent.
    func declineAIConsent() {
        showConsent = false
        pendingAfterConsent = nil
    }

    func bind(_ supa: SupabaseManager) {
        guard self.supa == nil else { return }
        self.supa = supa
        loadPersisted()
    }

    #if DEBUG
    private var seeded = false
    func seedIfRequested() {
        guard !seeded, let msg = ProcessInfo.processInfo.environment["PLANFECT_SEED_MESSAGE"] else { return }
        seeded = true
        UserDefaults.standard.set(true, forKey: Self.consentKey)   // auto-consent in seeded UI tests
        input = msg
        send()
    }
    #endif

    /// Overnight context reset: once we cross 4 AM local time after the last exchange, the LLM
    /// thread is stale — planning talk is day-scoped, and old turns (yesterday's dates, an old
    /// refusal) poison the model. Clear ONLY the model's history; the visible transcript stays,
    /// with a subtle "New day" divider marking the seam. Preferences/routine/schedule all live
    /// server-side, so nothing real is forgotten.
    private func resetContextIfStale() {
        guard !history.isEmpty else { return }
        #if DEBUG
        let force = ProcessInfo.processInfo.environment["PLANFECT_STALE_CHAT"] == "1"
        #else
        let force = false
        #endif
        if !force {
            guard let last = lastMessageAt else { return }
            let cal = Calendar.current
            var anchor = cal.date(bySettingHour: 4, minute: 0, second: 0, of: Date()) ?? Date()
            if anchor > Date() { anchor = cal.date(byAdding: .day, value: -1, to: anchor) ?? anchor }
            guard last < anchor else { return }
        }
        history = []
        activeQuestionID = nil
        items.append(.divider(String(localized: "New day")))
        persist()
    }

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        guard ensureConsent(then: { [weak self] in self?.send() }) else { return }
        resetContextIfStale()   // covers the app staying alive across the night
        input = ""
        activeQuestionID = nil   // a new message supersedes any pending question card
        items.append(.user(text))
        history.append(.object(["role": .string("user"), "content": .string(text)]))
        persist()
        Task { await run(PlanRequest(messages: history)) }
    }

    /// Reset to a clean conversation — the "start over" escape hatch when a thread feels stuck.
    func startNewChat() {
        guard !sending else { return }
        activeQuestionID = nil
        clearPersisted()
    }

    /// Re-run the last failed turn. The failed request never advanced `history` (it only updates on
    /// a successful response), so re-running it verbatim is safe — no duplicated user turn.
    func retry() {
        guard !sending else { return }
        if let i = items.lastIndex(where: { $0.isError }) { items.remove(at: i) }   // clear the error bubble
        // After an overnight reset the failed turn is no longer in history — replaying an empty
        // thread would send the model nothing. Fall back to resending the last visible user text.
        if history.isEmpty {
            let lastUserText: String? = items.reversed().compactMap {
                if case .text(.user, let t) = $0.content { return t } else { return nil }
            }.first
            persist()
            if let t = lastUserText { resend(t) }
            return
        }
        persist()
        Task { await run(PlanRequest(messages: history)) }
    }

    /// Send an earlier message again verbatim (long-press a bubble ▸ Resend).
    func resend(_ text: String) {
        guard !sending, !text.isEmpty else { return }
        guard ensureConsent(then: { [weak self] in self?.resend(text) }) else { return }
        activeQuestionID = nil
        items.append(.user(text))
        history.append(.object(["role": .string("user"), "content": .string(text)]))
        persist()
        Task { await run(PlanRequest(messages: history)) }
    }

    func answer(_ answers: [QuestionAnswer]) {
        guard !sending else { return }
        guard ensureConsent(then: { [weak self] in self?.answer(answers) }) else { return }
        activeQuestionID = nil   // answering it now — lock the card so it can't be re-submitted
        let summary = answers.flatMap(\.selected).joined(separator: ", ")
        items.append(.user(summary.isEmpty ? String(localized: "(no selection)") : summary))
        guard let askId = JSONValue.askToolCallId(in: history) else {
            items.append(.assistant(String(localized: "Sorry — I lost the thread of that question. Mind rephrasing?")))
            persist()
            return
        }
        let answerArray: [JSONValue] = answers.map { a in
            .object(["id": .string(a.question.id), "selected": .array(a.selected.map { .string($0) })])
        }
        let payload = JSONValue.object(["answers": .array(answerArray)]).jsonString()
        history.append(.object([
            "role": .string("tool"),
            "toolCallId": .string(askId),
            "content": .string(payload),
        ]))
        persist()
        Task { await run(PlanRequest(messages: history)) }
    }

    private func run(_ req: PlanRequest) async {
        guard let supa else { return }
        sending = true
        streamingText = ""
        streamingStatus = String(localized: "Planning…")
        var req = req
        req.calendar_busy = await CalendarManager.shared.upcomingBusy()   // empty unless calendar sync is on
        // Stamp the turn BEFORE sending and remember it: if we never see the response, the server
        // still finishes and saves it under this id, and we collect it on the next foreground.
        let turnId = UUID().uuidString.lowercased()
        req.turn_id = turnId
        markPendingTurn(turnId)
        do {
            let resp = try await supa.planStreaming(req) { [weak self] event in
                guard let self else { return }
                switch event {
                case .tool(let name): self.streamingStatus = Self.statusFor(name)
                case .delta(let text): self.streamingText += text
                case .result: break
                }
            }
            clearPendingTurn()
            streamingText = ""
            await apply(resp)
        } catch {
            streamingText = ""
            switch Self.classify(error) {
            case .neverSent:
                // Never left the device — nothing is running server-side, so drop the pending turn
                // and offer a plain Retry.
                clearPendingTurn()
                items.append(.error(String(localized: "No internet connection — check your network and tap Retry.")))
            case .serverFailed(let message):
                // The server ANSWERED, and the answer was a failure (HTTP 4xx/5xx, or the planner
                // threw mid-stream). That turn is over: it is never written to plan_turns, so
                // waiting to collect it would wait forever. Report it and offer Retry.
                clearPendingTurn()
                items.append(.error(message))
            case .connectionLost:
                // The request DID leave and the server never said otherwise: the turn is still
                // running and its result is being saved under our turn id. Don't ask the user to
                // resend (that would plan it twice) — say it's still coming and collect it later.
                items.append(.assistant(String(localized: "Still working on this one — I'll drop the answer in as soon as I'm back.")))
                sending = false           // the turn is no longer OURS to watch; let the collector take it
                await collectPendingTurn()
            }
        }
        persist()
        sending = false
    }

    // MARK: - Failed turn: did the server ever take it?

    /// What a thrown turn means for the SERVER — which decides whether there is anything to collect.
    private enum TurnFailure {
        case neverSent                  // never left the device: retry is safe and cannot duplicate
        case serverFailed(String)       // the server answered with a failure: this turn is over
        case connectionLost             // it left, the server never failed it: still running, collect later
    }

    /// Classify a thrown turn. The distinction that matters is NOT "was there an error" but "is a
    /// turn still running server-side under our id" — telling the user their answer is coming when
    /// the server already failed the turn leaves them waiting for a reply that will never be saved.
    private static func classify(_ error: Error) -> TurnFailure {
        // A failure the server itself reported: a non-2xx status, or an SSE `error` frame (the
        // planner threw mid-turn). Either way the turn never reaches the code that persists it.
        let ns = error as NSError
        if ns.domain == "Planfect.Plan" {
            return .serverFailed(ns.localizedDescription)
        }
        if let code = (error as? URLError)?.code {
            switch code {
            // The connection was never established, so no request was processed — safe to retry.
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .neverSent
            default:
                break
            }
        }
        // networkConnectionLost, timedOut, cancelled, a stream that ended without a result — the
        // request went out and the server never told us it failed.
        return .connectionLost
    }

    // MARK: - Pending turn bookkeeping

    private func markPendingTurn(_ id: String) {
        UserDefaults.standard.set(id, forKey: Self.pendingTurnKey)
        UserDefaults.standard.set(Date(), forKey: Self.pendingTurnAtKey)
    }

    /// Forget the pending turn. Every path that stops waiting for a turn MUST call this — a turn id
    /// left behind is chased again on every single foreground, forever.
    private func clearPendingTurn() {
        UserDefaults.standard.removeObject(forKey: Self.pendingTurnKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingTurnAtKey)
    }

    /// Render a finished turn — used both for a stream we watched to the end and for one we
    /// collected afterwards, so a reply that arrived while the app was away looks identical.
    private func apply(_ resp: PlanResponse) async {
        if let m = resp.messages { history = m }
        activeQuestionID = nil   // any reply supersedes a prior pending question card
        switch resp.type {
        case "questions":
            if let qs = resp.questions, !qs.isEmpty {
                items.append(.questions(qs))
                activeQuestionID = items.last?.id   // this card is now the answerable one
            } else { items.append(.assistant(String(localized: "I had a question but it came through empty."))) }
        case "scheduled":
            if let r = resp.receipt {
                items.append(.receipt(r))
            } else { items.append(.assistant(String(localized: "Scheduled."))) }
            await refreshMirrors()
        case "upgrade":
            items.append(.assistant(nonEmpty(resp.text) ?? String(localized: "Upgrade to Planfect Pro to keep planning.")))
            showPaywall = true
        default:
            // A blank server reply must never render as an empty bubble — fall back to a word.
            items.append(.assistant(nonEmpty(resp.text) ?? String(localized: "Done.")))
            // A plain-text turn can still have MOVED or DELETED plans (update_task edits come
            // back as type "message") — refresh mirrors here too, or Apple Calendar and the
            // reminders keep the old time until the user happens to open the Schedule tab.
            await refreshMirrors()
        }
    }

    /// Collect a turn whose stream we lost. The server finished it (or is finishing it) regardless
    /// of how long the app was away, so this is what makes "switch away mid-plan" cost nothing.
    /// Call on foreground and after an interrupted send.
    func collectPendingTurn() async {
        // Never race a live stream: if a turn is in flight we're already watching it, and applying
        // the collected copy too would render the same reply twice.
        guard !collecting, !sending,
              let supa, let turnId = UserDefaults.standard.string(forKey: Self.pendingTurnKey) else { return }
        collecting = true
        defer { collecting = false }
        // Backing-off attempts covering ~60s: measured turns run 8s at the median and 27s at the
        // longest, and the user can come back while one is still mid-flight. A turn sent more than
        // two minutes ago is far past any of that — if the result isn't there now it isn't coming,
        // so a couple of quick tries (enough to cover a flaky reconnect) is the whole budget.
        let sentAt = UserDefaults.standard.object(forKey: Self.pendingTurnAtKey) as? Date
        let longGone = sentAt.map { Date().timeIntervalSince($0) > 120 } ?? false
        let delays: [Double] = longGone ? [0.0, 2.0, 4.0] : [0.0, 1.0, 2.0, 3.0, 5.0, 8.0, 10.0, 12.0, 15.0]
        for delay in delays {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let resp = try? await supa.collectTurn(turnId) else { continue }
            clearPendingTurn()
            await apply(resp)
            persist()
            return
        }
        // Out of patience. Drop the id — keeping it makes every later foreground re-run this whole
        // loop against a turn that will never land. The schedule itself may well have been written
        // (the tools write as they run; only the REPLY is lost), so don't offer a one-tap Retry
        // that would plan it a second time — point at Schedule and let the user resend if it's
        // genuinely missing.
        clearPendingTurn()
        items.append(.assistant(String(localized: "I couldn't get that one back. It may still have landed — check Schedule; if it didn't, long-press your message to resend.")))
        persist()
    }

    /// Human wording for the tool the turn just started — this is where the seconds actually go.
    private static func statusFor(_ tool: String) -> String {
        switch tool {
        case "get_schedule":      return String(localized: "Checking your schedule…")
        case "schedule_tasks":    return String(localized: "Putting it on your calendar…")
        case "update_task":       return String(localized: "Updating your plan…")
        case "estimate_commute", "geocode_place": return String(localized: "Working out travel time…")
        case "web_search":        return String(localized: "Looking that up…")
        case "set_routine", "set_recurring":      return String(localized: "Saving that to your routine…")
        default:                  return String(localized: "Planning…")
        }
    }

    /// Trimmed text if it has visible content, else nil — guards against rendering an empty bubble.
    private func nonEmpty(_ s: String?) -> String? {
        let t = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Re-read the schedule and update everything that mirrors it (local reminders + the Planfect
    /// calendar in Apple Calendar). Cheap no-op when calendar sync is off.
    private func refreshMirrors() async {
        guard let supa, let blocks = try? await supa.fetchBlocks() else { return }
        await NotificationManager.shared.reschedule(for: blocks)
        await CalendarManager.shared.syncToCalendar(blocks)
    }

    // MARK: - Local persistence (so the transcript survives relaunch / view rebuilds)

    func clearPersisted() {
        items = []; history = []
        markdownCache.removeAll()
        if let url = storageURL() { try? FileManager.default.removeItem(at: url) }
    }

    private func loadPersisted() {
        guard let url = storageURL(), let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(PersistedChat.self, from: data) else { return }
        history = saved.history
        items = saved.items.compactMap { $0.toChatItem() }
        lastMessageAt = saved.lastMessageAt
        resetContextIfStale()   // opening the app the next morning shows the seam right away
        // A pending question card must stay answerable across relaunch: the ask tool-call is still
        // open in history, but activeQuestionID is in-memory only — restore it.
        if case .questions = items.last?.content, JSONValue.askToolCallId(in: history) != nil {
            activeQuestionID = items.last?.id
        }
    }

    private func persist() {
        guard let url = storageURL() else { return }
        lastMessageAt = Date()
        let payload = PersistedChat(history: history, items: items.map(PersistedItem.init), lastMessageAt: lastMessageAt)
        if let data = try? JSONEncoder().encode(payload) { try? data.write(to: url) }
    }

    /// Per-user file in Application Support so one account's chat never shows under another.
    private func storageURL() -> URL? {
        guard let uid = supa?.userId else { return nil }
        return Self.chatFileURL(uid)
    }

    static func chatFileURL(_ uid: UUID) -> URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return dir.appendingPathComponent("planfect-chat-\(uid.uuidString).json")
    }

    /// Seed the chat with the onboarding conversation + a short how-to, so the setup chat isn't lost
    /// and the user lands in Chat with guidance. Called once when onboarding finishes.
    static func seedFromOnboarding(_ lines: [(bot: Bool, text: String)], userId: UUID) {
        var chat = lines.map { ChatItem(content: .text($0.bot ? .assistant : .user, $0.text)) }
        let guide = [
            String(localized: "All set ✨ Here's how to use me:"),
            String(localized: "• Just tell me what you need — \"gym tomorrow afternoon\", \"dentist Friday\", \"finish the report this week\". I'll slot it into a good time and work around your routine."),
            String(localized: "• If I'm unsure, I'll ask first — just tap an option."),
            String(localized: "• See your plan in Schedule below; see where your time goes in Insights."),
            String(localized: "• Change your routine, places, and reminders anytime under the avatar ▸ Profile."),
            String(localized: "• Profile is also where you set the app language, the voice-input language, and your wake / sleep / meal times — all adjustable."),
            String(localized: "Give it a try: tell me one thing you need to do 👇"),
        ].joined(separator: "\n")
        chat.append(ChatItem(content: .text(.assistant, guide)))
        let payload = PersistedChat(history: [], items: chat.map(PersistedItem.init))
        if let url = chatFileURL(userId), let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url)
        }
    }
}

/// Codable snapshot of the chat: the LLM thread plus a flattened view of the visible transcript.
private struct PersistedChat: Codable {
    var history: [JSONValue]
    var items: [PersistedItem]
    var lastMessageAt: Date? = nil   // optional so files saved before this field decode fine
}

private struct PersistedItem: Codable {
    var kind: String        // "text" | "questions" | "receipt" | "divider"
    var role: String        // "user" | "assistant" (text only)
    var text: String?
    var questions: [PlanQuestion]?
    var receipt: Receipt?
    var isError: Bool?      // optional so transcripts saved before this field decode fine

    init(_ item: ChatItem) {
        switch item.content {
        case .text(let r, let s): kind = "text"; role = (r == .user ? "user" : "assistant"); text = s
        case .questions(let q): kind = "questions"; role = "assistant"; questions = q
        case .receipt(let r): kind = "receipt"; role = "assistant"; receipt = r
        case .divider(let s): kind = "divider"; role = "assistant"; text = s
        }
        if item.isError { isError = true }
    }

    func toChatItem() -> ChatItem? {
        switch kind {
        case "text": return ChatItem(content: .text(role == "user" ? .user : .assistant, text ?? ""), isError: isError ?? false)
        case "questions": return questions.map { ChatItem(content: .questions($0)) }
        case "receipt": return receipt.map { ChatItem(content: .receipt($0)) }
        case "divider": return ChatItem(content: .divider(text ?? ""))
        default: return nil
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var supa: SupabaseManager
    @StateObject private var vm = ChatViewModel()
    @StateObject private var speech = SpeechRecognizer()
    @FocusState private var inputFocused: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var showReset = false
    @State private var atBottom = true

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { outer in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if vm.items.isEmpty { EmptyChat() }
                            ForEach(vm.items) { item in
                                ChatRow(item: item,
                                        questionsLocked: item.id != vm.activeQuestionID || vm.sending,
                                        onAnswer: vm.answer,
                                        onResend: vm.resend,
                                        onRetry: vm.retry)
                            }
                            if vm.sending {
                                HStack(alignment: .top, spacing: 8) {
                                    BotAvatar()
                                    if vm.streamingText.isEmpty {
                                        // Still working: name what it's doing, so the wait reads as
                                        // progress instead of a blank spinner.
                                        HStack(spacing: 8) {
                                            ProgressView().controlSize(.small)
                                            Text(vm.streamingStatus).foregroundStyle(.secondary)
                                                .font(.system(.footnote, design: .rounded))
                                        }
                                        .padding(.horizontal, 14).padding(.vertical, 10)
                                        .background(Color(.secondarySystemBackground), in: Capsule())
                                    } else {
                                        // The reply as it's written.
                                        Text(vm.streamingText)
                                            .font(.system(.body, design: .rounded))
                                            .padding(.horizontal, 14).padding(.vertical, 10)
                                            .background(Color(.secondarySystemBackground),
                                                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    }
                                }
                                .id("streaming")
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding()
                        // Measure the WHOLE content, not a bottom sentinel row: in a LazyVStack the
                        // sentinel unloads once the user scrolls far up, its preference reverts to
                        // the default (true), and the jump-to-latest button vanished exactly when it
                        // was needed. The container itself is never lazily unloaded.
                        .background(GeometryReader { g in
                            Color.clear.preference(
                                key: AtBottomKey.self,
                                value: g.frame(in: .named("chatScroll")).maxY <= outer.size.height + 60)
                        })
                    }
                    .coordinateSpace(name: "chatScroll")
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: vm.items.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                    .onChange(of: vm.sending) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                    .onPreferenceChange(AtBottomKey.self) { atBottom = $0 }
                    .overlay(alignment: .bottomTrailing) {
                        if !atBottom && !vm.items.isEmpty {
                            Button {
                                inputFocused = false
                                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 36, height: 36)
                                    .background(.regularMaterial, in: Circle())
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                            }
                            .padding(.trailing, 16).padding(.bottom, 10)
                            .transition(.scale.combined(with: .opacity))
                            .accessibilityLabel(Text("Scroll to latest"))
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: atBottom)
                }
            }
            inputBar
        }
        .navigationTitle("Planfect")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles").font(.footnote.weight(.bold))
                    Text("Planfect").font(.system(.headline, design: .rounded).weight(.heavy))
                }
                .foregroundStyle(LinearGradient(colors: [.accentColor, .purple], startPoint: .leading, endPoint: .trailing))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showReset = true } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel(Text("New chat"))
                .disabled(vm.items.isEmpty || vm.sending)
            }
        }
        .confirmationDialog("Start a new chat?", isPresented: $showReset, titleVisibility: .visible) {
            Button("New chat", role: .destructive) { vm.startNewChat() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears the current conversation.")
        }
        // Coming back — foreground OR relaunch — pick up any turn whose stream we lost. The server
        // ran it to completion however long the user was away.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await vm.collectPendingTurn() } }
        }
        .onAppear {
            vm.bind(supa)
            Task { await vm.collectPendingTurn() }
            #if DEBUG
            vm.seedIfRequested()
            if ProcessInfo.processInfo.environment["PLANFECT_MIC_TEST"] == "1" {
                Task { try? await Task.sleep(nanoseconds: 1_500_000_000); speech.start() }
            }
            #endif
        }
        .onChange(of: speech.transcript) { _, t in if !t.isEmpty { vm.input = t } }
        .alert("Voice input", isPresented: Binding(
            get: { speech.errorMessage != nil },
            set: { if !$0 { speech.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { openURL(url) }
            }
        } message: {
            Text(speech.errorMessage ?? "")
        }
        .sheet(isPresented: $vm.showPaywall) { PaywallView() }
        .sheet(isPresented: $vm.showConsent) {
            AIConsentView(onAgree: { vm.grantAIConsent() }, onDecline: { vm.declineAIConsent() })
                .interactiveDismissDisabled()
        }
    }

    private var inputBar: some View {
        let canSend = !vm.input.trimmingCharacters(in: .whitespaces).isEmpty && !vm.sending
        return HStack(spacing: 9) {
            HStack(spacing: 8) {
                Button { speech.toggle() } label: {
                    Image(systemName: speech.isRecording ? "stop.circle.fill" : "mic.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(speech.isRecording ? Color.red : Color.secondary)
                        .symbolEffect(.bounce, value: speech.isRecording)
                }
                TextField("Tell me a plan…", text: $vm.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($inputFocused)
            }
            .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 9)
            .background(Color(.secondarySystemBackground), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))

            Button {
                inputFocused = false
                if speech.isRecording { speech.stop() }
                vm.send()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        canSend
                            ? AnyShapeStyle(LinearGradient(colors: [.accentColor, .purple], startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Color(.systemGray4)),
                        in: Circle()
                    )
            }
            .disabled(!canSend)
            .animation(.easeInOut(duration: 0.15), value: canSend)
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
        .background(.bar)
    }
}

private struct EmptyChat: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles").font(.largeTitle)
                .foregroundStyle(LinearGradient(colors: [.accentColor, .purple], startPoint: .top, endPoint: .bottom))
            Text("What's on your plate?").font(.system(.headline, design: .rounded).weight(.semibold))
            Text("“Dentist Friday afternoon, groceries this weekend, finish the report this week.”\nI'll fit it around your routine and travel time — and ask if I'm unsure.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 50).padding(.horizontal)
    }
}

private struct ChatRow: View {
    let item: ChatItem
    let questionsLocked: Bool   // for a .questions row: superseded / mid-request → not answerable
    let onAnswer: ([QuestionAnswer]) -> Void
    let onResend: (String) -> Void
    let onRetry: () -> Void

    var body: some View {
        switch item.content {
        case .text(.user, let s): Bubble(text: s, mine: true, onResend: onResend)
        case .text(.assistant, let s):
            withAvatar {
                VStack(alignment: .leading, spacing: 8) {
                    Bubble(text: s, mine: false)
                    if item.isError {
                        Button { onRetry() } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .font(.footnote.weight(.semibold))
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
        case .questions(let qs): withAvatar { QuestionCardView(questions: qs, locked: questionsLocked, onSubmit: onAnswer) }
        case .receipt(let r): withAvatar { ReceiptCardView(receipt: r) }
        case .divider(let s):
            HStack(spacing: 10) {
                seamLine
                Text(s).font(.caption2).foregroundStyle(.tertiary).fixedSize()
                seamLine
            }
            .padding(.vertical, 4)
        }
    }

    private var seamLine: some View {
        Rectangle().fill(Color(.separator).opacity(0.6)).frame(height: 0.5).frame(maxWidth: .infinity)
    }

    @ViewBuilder private func withAvatar<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        HStack(alignment: .top, spacing: 8) { BotAvatar(); content() }
    }
}

/// Planfect's little face — a friendly gradient mark next to everything the assistant says.
struct BotAvatar: View {
    var body: some View {
        Image(systemName: "sparkles")
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(
                LinearGradient(colors: [.accentColor, .purple],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: Circle()
            )
            .accessibilityHidden(true)
    }
}

private struct Bubble: View {
    let text: String
    let mine: Bool
    var onResend: ((String) -> Void)? = nil   // user bubbles: long-press ▸ Resend
    var body: some View {
        HStack {
            if mine { Spacer(minLength: 44) }
            Text(renderMarkdown(text))
                .font(.system(.body, design: .rounded))
                .lineSpacing(3.5)
                .tint(mine ? .white : .accentColor)   // links/inline accents legible on the gradient
                .padding(.horizontal, 15).padding(.vertical, 11)
                .foregroundStyle(mine ? .white : .primary)
                .background {
                    if mine {
                        LinearGradient(colors: [.accentColor, .purple],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else {
                        Color(.secondarySystemBackground)
                    }
                }
                .clipShape(.rect(topLeadingRadius: 20, bottomLeadingRadius: mine ? 20 : 7,
                                 bottomTrailingRadius: mine ? 7 : 20, topTrailingRadius: 20))
                // Long-press: copy any bubble; resend user ones — so a failed message never has to
                // be retyped by hand.
                .contextMenu {
                    Button { UIPasteboard.general.string = text } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    if let onResend {
                        Button { onResend(text) } label: {
                            Label("Resend", systemImage: "arrow.up.circle")
                        }
                    }
                }
            if !mine { Spacer(minLength: 44) }
        }
    }

}

// Parse each message's markdown ONCE and cache it — a runtime String shows literal `**` otherwise,
// and re-parsing on every scroll frame is a real cost for a long transcript.
@MainActor private var markdownCache: [String: AttributedString] = [:]
@MainActor private func renderMarkdown(_ s: String) -> AttributedString {
    if let cached = markdownCache[s] { return cached }
    let a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(s)
    markdownCache[s] = a
    return a
}

/// True when the chat's bottom sentinel sits within (or near) the visible viewport — drives the
/// show/hide of the floating "scroll to latest" button.
private struct AtBottomKey: PreferenceKey {
    static var defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() }
}
