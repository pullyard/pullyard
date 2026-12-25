import Foundation

enum WhatsNewPreview {
    static let version = "2.16.0"

    static let html = """
    <article class="release" id="v2.16.0">
      <div class="side">
        <time class="date" datetime="2026-12-20">December 20, 2026</time>
      </div>
      <div class="body">
        <h2>Your board, right next to your code</h2>
        <p class="lede">A Jira board inside PullYard, agents that pick up work items on their own, a calmer dark mode and a lot of small things that make the day smoother.</p>
        <div class="group g-new">
          <h3><i></i>New</h3>
          <ul>
            <li data-os="mac windows linux"><b>Jira board.</b> Your sprint lives in a new section: drag cards between columns, filter by assignee or label, and open any work item without leaving the app.</li>
            <li data-os="mac windows linux"><b>Implement with agent.</b> Hand a work item to an agent from its card. It reads the description and linked items, creates a branch and opens a pull request when it is done.</li>
            <li data-os="mac"><b>What’s new after updates.</b> After PullYard updates, this panel shows what changed. Skip it with <code>Esc</code> or open it again from Settings.</li>
            <li data-os="mac windows linux"><b>Linked work items.</b> A work item lists the items it blocks, relates to or duplicates, and each one opens with a click.</li>
            <li data-os="mac"><b>Pin filter actions.</b> Any filter action can be pinned to the toolbar, so the views you use most are one click away.</li>
            <li data-os="mac">Several Atlassian accounts can be signed in at once, and agents reach every connected Jira site.</li>
          </ul>
        </div>
        <div class="group g-improved">
          <h3><i></i>Improved</h3>
          <ul>
            <li data-os="mac"><b>Deeper dark mode.</b> System style in dark mode uses deeper neutral greys for the window, sidebar, lists, chat and bars.</li>
            <li data-os="mac"><b>Calmer working indicator.</b> The title wave of a working session is a faint grey band instead of colours.</li>
            <li data-os="mac"><b>Send now</b> on a fork only answers questions and hands anything to act on to the working agent.</li>
            <li data-os="mac"><code>⌘W</code> closes the agent session, and closing the window never quits the app.</li>
            <li data-os="mac windows linux">Links in Jira descriptions stay clickable and show a hint for Figma files.</li>
          </ul>
        </div>
        <div class="group g-fixed">
          <h3><i></i>Fixed</h3>
          <ul>
            <li data-os="mac">The chat no longer jumps when a long tool result finishes streaming.</li>
            <li data-os="mac windows linux">Review comments on renamed files land on the right line.</li>
            <li data-os="mac">The menu bar icon keeps its count after waking from sleep.</li>
            <li data-os="mac windows linux">Signing in again to an expired Jira site keeps your filters.</li>
          </ul>
        </div>
        <div class="group g-security">
          <h3><i></i>Security</h3>
          <ul>
            <li data-os="mac windows linux"><b>Tokens stay in the Keychain.</b> Atlassian sign-ins are stored in the Keychain and never written to disk in plain text.</li>
          </ul>
        </div>
      </div>
    </article>
    """

    static var release: WhatsNewRelease? { WhatsNewChangelog.parse(html, version: version) }
}
