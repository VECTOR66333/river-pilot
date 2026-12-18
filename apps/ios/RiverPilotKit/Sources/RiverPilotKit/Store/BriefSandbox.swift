import Foundation

/// A rich HTML brief made safe to show: the page an agent wrote is wrapped so
/// it can load nothing and run no script of its own, and the only script
/// beside it is the bridge that draws a thread's open questions as decision
/// cards and hands the user's choice to the app.
public enum BriefSandbox {
    /// The script message handler the bridge posts to.
    public static let bridgeName = "briefDecisions"

    /// No network, no script, no frames, no forms: styles and images only from the page itself.
    public static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'"

    /// A content rule list that blocks every load that leaves the phone.
    public static let networkBlockRules = """
        [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},\
        {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},\
        {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]
        """

    /// The app's colours, as CSS, for the page and its decision cards.
    public struct Theme: Equatable, Sendable {
        public var dark: Bool
        public var canvas: String
        public var text: String
        public var muted: String
        public var border: String
        public var ink: String
        public var onInk: String

        public init(dark: Bool, canvas: String, text: String, muted: String, border: String, ink: String, onInk: String) {
            (self.dark, self.canvas, self.text, self.muted) = (dark, canvas, text, muted)
            (self.border, self.ink, self.onInk) = (border, ink, onInk)
        }
    }

    // MARK: - Document

    /// The page to load: the policy and the app's styles come before any byte the agent wrote.
    public static func document(html: String, theme: Theme) -> String {
        let authored = html
            .replacingOccurrences(
                of: "(?i)<meta[^>]*http-equiv\\s*=\\s*['\"]?Content-Security-Policy['\"]?[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?is)^\\s*<!doctype[^>]*>", with: "", options: .regularExpression)
        let head = """
            <meta charset="utf-8">\
            <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">\
            <meta name="viewport" content="width=device-width, initial-scale=1">\
            <style id="brief-sandbox">\(styles(theme))</style>
            """
        return "<!DOCTYPE html><html data-theme=\"\(theme.dark ? "dark" : "light")\"><head>\(head)</head>\(authored)"
    }

    static func styles(_ theme: Theme) -> String {
        """
        :root { --rp-canvas: \(css(theme.canvas)); --rp-text: \(css(theme.text)); --rp-muted: \(css(theme.muted)); \
        --rp-border: \(css(theme.border)); --rp-ink: \(css(theme.ink)); --rp-on-ink: \(css(theme.onInk)); \
        color-scheme: \(theme.dark ? "dark" : "light"); }
        html { -webkit-text-size-adjust: 100%; }
        html, body { background-color: var(--rp-canvas) !important; color: var(--rp-text); }
        :where(body) { font: -apple-system-body; margin: 16px; overflow-wrap: break-word; }
        :where(img, svg, table, pre) { max-width: 100%; }
        .rp-card { border: 1px solid var(--rp-border); border-radius: 16px; padding: 14px; margin: 14px 0; font: -apple-system-subheadline; }
        .rp-q + .rp-q { margin-top: 16px; }
        .rp-q-title { font-weight: 600; margin: 0 0 8px; }
        .rp-opt { display: block; width: 100%; box-sizing: border-box; text-align: left; font: inherit; color: inherit; \
        background: transparent; border: 1px solid var(--rp-border); border-radius: 12px; padding: 11px 12px; margin: 6px 0; min-height: 44px; }
        .rp-opt[aria-pressed="true"] { border-color: var(--rp-ink); box-shadow: inset 0 0 0 1px var(--rp-ink); font-weight: 600; }
        .rp-note { display: block; width: 100%; box-sizing: border-box; font: inherit; color: inherit; background: transparent; \
        border: 1px solid var(--rp-border); border-radius: 12px; padding: 11px 12px; margin-top: 6px; min-height: 44px; }
        .rp-actions { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 14px; }
        .rp-btn { font: inherit; font-weight: 600; color: inherit; background: transparent; border: 1px solid var(--rp-border); \
        border-radius: 999px; padding: 0 18px; min-height: 44px; }
        .rp-btn-ink { background: var(--rp-ink); color: var(--rp-on-ink); border-color: var(--rp-ink); }
        .rp-btn:disabled { opacity: 0.45; }
        .rp-status { color: var(--rp-muted); margin: 10px 0 0; font: -apple-system-footnote; }
        .rp-status:empty { display: none; }
        .rp-settled { color: var(--rp-muted); font: -apple-system-footnote; }
        """
    }

    /// A colour as the app gave it, or nothing: never markup.
    private static func css(_ value: String) -> String {
        value.range(of: "^#[0-9A-Fa-f]{3,8}$", options: .regularExpression) == nil ? "inherit" : value
    }

    // MARK: - Decisions

    /// The questions `thread` waits on, oldest first: what a brief it owns asks the user to decide.
    public static func decisions(thread: String?, in items: [Item]) -> [Item] {
        guard let thread, !thread.isEmpty else { return [] }
        return items.filter { $0.threadId == thread && $0.kind == .question && $0.state == .pending && $0.request?.questions?.isEmpty == false }
            .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
    }

    /// The call that hands the bridge the open decisions; it draws them, and settles the cards of those gone.
    public static func syncScript(_ decisions: [Item]) -> String {
        let list: [[String: Any]] = decisions.map { item in
            [
                "requestId": item.id,
                "questions": (item.request?.questions ?? []).map { question -> [String: Any] in
                    ["id": question.id, "question": question.question, "options": question.options ?? [], "multiple": question.multiple ?? false]
                },
            ]
        }
        return "window.__briefSync(\(json(list)));"
    }

    /// Tells a card its answer did not go, so it can be sent again.
    public static func failedScript(requestId: String, message: String) -> String {
        "window.__briefFailed(\(json([requestId, message])));"
    }

    /// A line under a card's buttons, as after Explain.
    public static func notedScript(requestId: String, message: String) -> String {
        "window.__briefNoted(\(json([requestId, message])));"
    }

    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value), let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    /// What the user did on a decision card.
    public enum Message: Equatable, Sendable {
        case send(requestId: String, answers: [String: Answer])
        case ignore(requestId: String)
        case explain(requestId: String, question: String)
    }

    /// Reads what the bridge posted. An answer with nothing chosen or written is no answer;
    /// a question left open beside an answered one is skipped, as the thread's own card does.
    public static func message(_ body: Any) -> Message? {
        guard let body = body as? [String: Any], let action = body["action"] as? String,
              let requestId = body["requestId"] as? String, !requestId.isEmpty
        else { return nil }
        switch action {
        case "send":
            var answers: [String: Answer] = [:]
            for entry in body["answers"] as? [[String: Any]] ?? [] {
                guard let id = entry["questionId"] as? String, !id.isEmpty else { continue }
                let answer = Answer(
                    selected: entry["selected"] as? [String] ?? [],
                    text: (entry["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                answers[id] = answer.isComplete ? answer : Answer(skipped: true)
            }
            guard answers.values.contains(where: \.isComplete) else { return nil }
            return .send(requestId: requestId, answers: answers)
        case "ignore":
            return .ignore(requestId: requestId)
        case "explain":
            return .explain(requestId: requestId, question: body["question"] as? String ?? "")
        default:
            return nil
        }
    }

    /// The message Explain sends the owning thread.
    public static func explainPrompt(_ question: String) -> String {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return "Could you briefly explain the trade-offs of the question you asked before I answer?" }
        return "Could you briefly explain the trade-offs of this question before I answer: “\(question)”?"
    }

    // MARK: - Links

    /// Where a tapped link goes. The page itself never navigates.
    public enum Link: Equatable, Sendable {
        case thread(String)
        case plan(String)
        case brief(String)
        case web(URL)
    }

    public static func link(_ url: URL) -> Link? {
        let scheme = (url.scheme ?? "").lowercased()
        switch scheme {
        case "https", "http":
            return .web(url)
        case "thread", "plan", "brief":
            let text = url.absoluteString
            var target = String(text[text.index(text.startIndex, offsetBy: scheme.count + 1)...])
            while target.hasPrefix("/") { target.removeFirst() }
            target = String(target.prefix { $0 != "#" && $0 != "?" })
            target = target.removingPercentEncoding ?? target
            guard !target.isEmpty else { return nil }
            return scheme == "thread" ? .thread(target) : scheme == "plan" ? .plan(target) : .brief(target)
        default:
            return nil
        }
    }

    /// Whether a navigation is the sandbox's own page, or a jump inside it.
    public static func isOwnPage(_ url: URL) -> Bool {
        url.absoluteString.lowercased().split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first == "about:blank"
    }

    // MARK: - Bridge

    /// Runs in the app's own script world, beside a page that runs none. It
    /// writes only text, and acts only on the user's own taps.
    public static let bridgeScript = """
        (function () {
          var live = [];
          var synced = false;
          var status = {};

          function post(message) {
            try { window.webkit.messageHandlers.\(bridgeName).postMessage(message); } catch (error) {}
          }
          function norm(text) { return String(text || '').replace(/\\s+/g, ' ').trim().toLowerCase(); }
          function make(tag, name, text) {
            var node = document.createElement(tag);
            if (name) node.className = name;
            if (text !== undefined) node.textContent = text;
            return node;
          }
          function own(section, name) {
            for (var i = 0; i < section.children.length; i++) {
              if (section.children[i].className === name) return section.children[i];
            }
            return null;
          }
          function embedded(section) {
            var script = section.querySelector('script[type="application/json"]');
            if (!script) return null;
            try {
              var parsed = JSON.parse(script.textContent || '');
              return Array.isArray(parsed) ? { questions: parsed } : parsed;
            } catch (error) { return null; }
          }
          function matches(spec, need) {
            if (!spec) return false;
            if (spec.id === need.requestId || spec.requestId === need.requestId) return true;
            var asked = (Array.isArray(spec.questions) ? spec.questions : []).map(function (q) { return norm(q && (q.question || q.prompt)); });
            return need.questions.some(function (q) { return asked.indexOf(norm(q.question)) >= 0; });
          }
          function state(id) { return status[id] || (status[id] = { busy: false, note: '' }); }

          function refresh(card, id) {
            var current = state(id);
            var complete = card.getAttribute('data-complete') === 'true';
            Array.prototype.forEach.call(card.querySelectorAll('button, input'), function (control) {
              control.disabled = current.busy || (control.getAttribute('data-needs-answer') === 'true' && !complete);
            });
            var line = card.querySelector('.rp-status');
            if (line) line.textContent = current.busy ? 'Sending…' : current.note;
          }

          function mount(section, need) {
            var signature = JSON.stringify(need);
            var card = own(section, 'rp-card');
            if (card && section.getAttribute('data-brief-sig') === signature) { refresh(card, need.requestId); return; }
            Array.prototype.forEach.call(section.children, function (child) { if (child !== card) child.hidden = true; });
            if (card) section.removeChild(card);
            var settled = own(section, 'rp-settled');
            if (settled) section.removeChild(settled);
            section.setAttribute('data-brief-request', need.requestId);
            section.setAttribute('data-brief-sig', signature);

            var id = need.requestId;
            var picks = {};
            card = make('div', 'rp-card');
            function update() {
              var complete = need.questions.some(function (q) { return picks[q.id].selected.length > 0 || picks[q.id].text.trim() !== ''; });
              card.setAttribute('data-complete', complete ? 'true' : 'false');
              refresh(card, id);
            }
            need.questions.forEach(function (q) {
              picks[q.id] = { selected: [], text: '' };
              var box = make('div', 'rp-q');
              box.appendChild(make('p', 'rp-q-title', q.question));
              var rows = [];
              (q.options || []).forEach(function (option) {
                var row = make('button', 'rp-opt', option);
                row.type = 'button';
                row.setAttribute('aria-pressed', 'false');
                rows.push(row);
                row.addEventListener('click', function (event) {
                  if (!event || event.isTrusted !== true || state(id).busy) return;
                  var pick = picks[q.id];
                  var at = pick.selected.indexOf(option);
                  if (q.multiple) {
                    if (at >= 0) pick.selected.splice(at, 1); else pick.selected.push(option);
                  } else {
                    pick.selected = at >= 0 ? [] : [option];
                  }
                  rows.forEach(function (other) {
                    other.setAttribute('aria-pressed', pick.selected.indexOf(other.textContent) >= 0 ? 'true' : 'false');
                  });
                  state(id).note = '';
                  update();
                });
                box.appendChild(row);
              });
              var note = make('input', 'rp-note');
              note.type = 'text';
              note.placeholder = 'Write an answer';
              note.setAttribute('aria-label', 'Write an answer');
              note.addEventListener('input', function (event) {
                if (!event || event.isTrusted !== true) return;
                picks[q.id].text = note.value || '';
                update();
              });
              box.appendChild(note);
              card.appendChild(box);
            });

            var actions = make('div', 'rp-actions');
            function action(label, name, ink, needsAnswer, payload) {
              var button = make('button', ink ? 'rp-btn rp-btn-ink' : 'rp-btn', label);
              button.type = 'button';
              button.id = 'brief-decision-' + name;
              if (needsAnswer) button.setAttribute('data-needs-answer', 'true');
              button.addEventListener('click', function (event) {
                if (!event || event.isTrusted !== true || state(id).busy) return;
                var message = payload();
                message.action = name;
                message.requestId = id;
                if (name !== 'explain') { state(id).busy = true; }
                state(id).note = '';
                refresh(card, id);
                post(message);
              });
              actions.appendChild(button);
            }
            action('Send', 'send', true, true, function () {
              return { answers: need.questions.map(function (q) {
                return { questionId: q.id, selected: picks[q.id].selected.slice(), text: picks[q.id].text };
              }) };
            });
            action('Ignore', 'ignore', false, false, function () { return {}; });
            action('Explain', 'explain', false, false, function () {
              return { question: (need.questions[0] || {}).question || '' };
            });
            card.appendChild(actions);
            card.appendChild(make('p', 'rp-status', ''));
            section.appendChild(card);
            update();
          }

          function settle(section) {
            var card = own(section, 'rp-card');
            if (card) section.removeChild(card);
            Array.prototype.forEach.call(section.children, function (child) { child.hidden = false; });
            delete status[section.getAttribute('data-brief-request')];
            section.removeAttribute('data-brief-request');
            section.removeAttribute('data-brief-sig');
            section.appendChild(make('p', 'rp-settled', 'This decision is settled.'));
          }

          function render() {
            if (!document.body) return;
            var used = {};
            Array.prototype.forEach.call(document.querySelectorAll('[data-rp-questions]'), function (section) {
              var bound = section.getAttribute('data-brief-request');
              var spec = bound ? null : embedded(section);
              var need = null;
              for (var i = 0; i < live.length && !need; i++) {
                if (used[live[i].requestId]) continue;
                if (bound ? bound === live[i].requestId : matches(spec, live[i])) need = live[i];
              }
              if (need) { used[need.requestId] = true; mount(section, need); }
              else if (bound && synced) settle(section);
            });
            live.forEach(function (need) {
              if (used[need.requestId]) return;
              var section = make('section', 'rp-added');
              section.setAttribute('data-rp-questions', '');
              document.body.appendChild(section);
              mount(section, need);
            });
          }

          function find(id) {
            var found = null;
            Array.prototype.forEach.call(document.querySelectorAll('[data-brief-request]'), function (section) {
              if (section.getAttribute('data-brief-request') === id) found = own(section, 'rp-card');
            });
            return found;
          }

          window.__briefSync = function (list) {
            live = (Array.isArray(list) ? list : []).filter(function (need) {
              return need && typeof need.requestId === 'string' && Array.isArray(need.questions);
            });
            synced = true;
            render();
          };
          window.__briefFailed = function (args) {
            var current = state(args[0]);
            current.busy = false;
            current.note = String(args[1] || 'That did not go through.');
            var card = find(args[0]);
            if (card) refresh(card, args[0]);
          };
          window.__briefNoted = function (args) {
            var current = state(args[0]);
            current.busy = false;
            current.note = String(args[1] || '');
            var card = find(args[0]);
            if (card) refresh(card, args[0]);
          };
        })();
        """
}
