import Foundation
import JoinerProtocol

enum BrowserParams {
    static let allowOrigin = str("allow_origin", "Extra origin or host to allow in this browser, for example example.com, *.example.com or https://api.example.com. Comma separate several. The user must approve each new origin. Without it only localhost, 127.0.0.1, *.local and the preview URL load.")
    static let profile = str("profile", "Name of a persistent browser profile (cookies and logins survive restarts). Only one named profile can run at a time. Omit for a clean isolated context.")
    static let tab = int("tabId", "Tab id from browser_tabs. Omit for the active tab.")
    static let target = [str("ref", "Element ref from browser_snapshot, such as e12."), str("selector", "CSS selector."), str("text", "Visible text to match.")]
}

// Browser tools added in v2: tabs, emulation, traces, cookies, PDF, hover and dev-server previews.
extension ToolCatalog {
    static let browserExtra: [ToolDefinition] = [
        makeTool("browser_tabs", "Browser tabs", .browser,
             "Lists, opens, selects and closes tabs in this agent's browser, reports Chrome's memory use, or closes the whole context.",
             [str("action", "list (default), new, select, close, memory, close_all or close_profile.",
                  oneOf: ["list", "new", "select", "close", "memory", "close_all", "close_profile"]),
              str("url", "URL for action new."), BrowserParams.tab, BrowserParams.allowOrigin, BrowserParams.profile],
             .mutating, timeout: 60),
        makeTool("browser_hover", "Hover", .browser,
             "Moves the mouse over an element to open menus or tooltips. Target by ref, selector or text.",
             BrowserParams.target + [BrowserParams.tab], .mutating, timeout: 30),
        makeTool("browser_select", "Select option", .browser,
             "Chooses an option in a select element by value or visible label.",
             BrowserParams.target + [str("value", "Option value."), str("option", "Visible option label."), BrowserParams.tab], .mutating, timeout: 30),
        makeTool("browser_upload", "Upload files", .browser,
             "Attaches local files to a file input.",
             BrowserParams.target + [strs("paths", "Absolute file paths.", req: true), BrowserParams.tab], .mutating, timeout: 30),
        makeTool("browser_reload", "Reload", .browser,
             "Reloads the page and waits for load.", [BrowserParams.tab], .mutating, timeout: 60),
        makeTool("browser_emulate", "Emulate device", .browser,
             "Emulates a device (iPhone 17, Pixel 9, iPad, Desktop 1440) with viewport, pixel ratio, touch and user agent, plus color scheme and network throttling. Applies to all tabs of this browser.",
             [str("device", "iPhone 17, Pixel 9, iPad or Desktop 1440."), int("width", "Custom viewport width."), int("height", "Custom viewport height."),
              str("colorScheme", "light, dark or no-preference.", oneOf: ["light", "dark", "no-preference"]),
              str("network", "offline, slow3g, fast3g, 4g or none.", oneOf: ["offline", "slow3g", "fast3g", "4g", "none"]),
              bool("reset", "Clear all emulation.")],
             .idempotentMutating, timeout: 30),
        makeTool("browser_trace", "Performance trace", .browser,
             "Starts or stops a performance trace and returns a summary: long tasks, LCP and CLS. Start, interact or reload the page, then stop.",
             [str("action", "start or stop.", req: true, oneOf: ["start", "stop"])], .mutating, timeout: 120),
        makeTool("browser_cookies", "Cookies", .browser,
             "Lists cookies in this browser context (values hidden unless includeValues) or clears them all.",
             [str("action", "get (default) or clear.", oneOf: ["get", "clear"]), bool("includeValues", "Show cookie values.")], .mutating, timeout: 30),
        makeTool("browser_pdf", "Save page as PDF", .browser,
             "Prints the page to a PDF file and returns its path.",
             [str("path", "Output file path. Default is a temp file."), BrowserParams.tab], .mutating, timeout: 90),
        makeTool("preview_list", "List previews", .browser,
             "Lists the project's dev servers from .claude/launch.json (or auto-detected from package.json) and whether each is running.",
             [], .readOnlyTool, timeout: 20),
        makeTool("preview_start", "Start preview", .browser,
             "Starts a dev server and waits until its port answers. Returns the URL. The daemon owns the process and stops it with the session.",
             [str("name", "Configuration name. Default is the first one.")], .mutating, timeout: 120),
        makeTool("preview_stop", "Stop preview", .browser,
             "Stops a dev server started with preview_start.", [str("name", "Configuration name.", req: true)], .mutating, timeout: 30),
        makeTool("preview_logs", "Preview logs", .browser,
             "Returns the last lines of a running dev server's output.",
             [str("name", "Configuration name.", req: true), int("tail", "Lines. Default 80.")], .readOnlyTool, timeout: 20),
        makeTool("preview_verify", "Verify preview", .browser,
             "Opens the preview in a new tab of this agent's browser, waits for network idle and returns console errors, failed requests and a small screenshot. Starts the server if needed. Use it after editing code.",
             [str("name", "Configuration name. Default is the first one.")], .mutating, timeout: 180),
    ]
}
