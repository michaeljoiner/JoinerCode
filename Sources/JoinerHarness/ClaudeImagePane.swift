import Foundation

/// The image pane: a Claude Code mod (a plugin hooks module) that shows the newest picture of the
/// session beside the conversation. Claude Code 2.1.326 never draws pictures inline by itself, not even
/// with `CLAUDE_CODE_FORCE_TERMINAL_IMAGES`: a Read of a PNG prints its name and no graphics. A mod's
/// `Image` is the supported way; with that variable set it is drawn with the kitty graphics protocol
/// (Unicode placeholders), which Ghostty renders.
///
/// It wakes only on tool results (Read of a PNG, `sim_screenshot` and other MCP image results) and on
/// prompts (pasted images, and PNG paths inside the attachments folder): no watcher, no timer.
enum ClaudeImagePane {
    static let moduleFile = "images.tsx"

    /// `hooks/hooks.json`: the one module.
    static let hooksJSON = #"{ "modules": ["./images.tsx"] }"# + "\n"

    /// The module, with the owner's attachments folder filled in as a JavaScript string.
    static func module(attachmentsDir: String) -> String {
        let literal = (try? JSONSerialization.data(withJSONObject: attachmentsDir, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "''"
        return source.replacingOccurrences(of: "__ATTACHMENTS__", with: literal)
    }

    static let source = #"""
import type { EngineInterface, Register } from 'claude-code'

// JoinerCode: the newest picture of this session (a PNG read with Read, a simulator screenshot, a
// pasted or attached image) in a pane beside the conversation. The terminal draws it with the
// kitty graphics protocol. It only wakes on prompts and tool results.
const PANE = 'joinercode-image'
const ATTACHMENTS = __ATTACHMENTS__
const MAX_BYTES = 2 * 1024 * 1024
const MAX_ROWS = 16
const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

type Shown = { png: string; width: number; height: number; label: string }
let shown: Shown | undefined

/** The bytes of a short base64 prefix. */
function decodeHead(text: string): number[] {
  const bytes: number[] = []
  for (let i = 0; i + 3 < text.length; i += 4) {
    const n = [0, 1, 2, 3].map(k => ALPHABET.indexOf(text.charAt(i + k)))
    if (n.some(v => v < 0)) break
    const word = n.reduce((w, v) => (w << 6) | v, 0)
    bytes.push((word >> 16) & 255, (word >> 8) & 255, word & 255)
  }
  return bytes
}

/** Width and height from a base64 PNG's header; undefined when it is not a PNG. */
function pngSize(base64: string): { width: number; height: number } | undefined {
  const head = decodeHead(base64.slice(0, 32))
  const signature = [0x89, 0x50, 0x4e, 0x47]
  if (head.length < 24 || signature.some((b, i) => head[i] !== b)) return undefined
  const word = (at: number) => head.slice(at, at + 4).reduce((w, b) => w * 256 + b, 0)
  const width = word(16)
  const height = word(20)
  return width > 0 && height > 0 ? { width, height } : undefined
}

/** The first PNG in a tool's result, wherever the tool put it (Read's file, MCP image blocks). */
function findPNG(value: unknown, depth = 0): string | undefined {
  if (depth > 6 || value === null || typeof value !== 'object') return undefined
  const o = value as Record<string, unknown>
  for (const key of ['base64', 'data']) {
    const data = o[key]
    if (typeof data === 'string' && pngSize(data)) return data
  }
  for (const child of Array.isArray(value) ? value : Object.values(o)) {
    const found = findPNG(child, depth + 1)
    if (found) return found
  }
  return undefined
}

async function show($: EngineInterface, png: string | undefined, label: string): Promise<void> {
  if (!png || png.length * 0.75 > MAX_BYTES) return
  const size = pngSize(png)
  if (!size) return
  shown = { png, ...size, label }
  await $.ui.open({ id: PANE, title: 'Image', closeOnEscape: true, rows: MAX_ROWS + 1, columns: 48 })
  $.ui.invalidate('ui.render')
}

const baseName = (path: string) => path.split('/').pop() ?? path

export const register: Register = on => {
  on('tool.call', async ($, e, next) => {
    const ran = await next(e)
    if (!ran.isError && ran.result !== undefined) {
      const label = 'file_path' in e && typeof e.file_path === 'string' ? baseName(e.file_path) : e.tool
      await show($, findPNG(ran.result), label).catch(() => undefined)
    }
    return ran
  })

  on('prompt.submit', async ($, e, next) => {
    const pick = async () => {
      for (const item of e.attachments ?? []) {
        if (item.type !== 'image' || !item.id) continue
        const media = await $.prompt.media({ id: item.id })
        if (media.base64 && media.next === undefined) await show($, media.base64, item.filename ?? 'Pasted image')
      }
      const attached = (e.text.match(/\/[^\s'"`<>]+\.png/gi) ?? []).filter(p => p.startsWith(ATTACHMENTS + '/')).pop()
      if (attached) {
        const { base64 } = await $.fs.read(attached, { as: 'bytes' })
        await show($, base64, baseName(attached))
      }
    }
    await pick().catch(() => undefined)
    return next(e)
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e, next) => {
    if (e.surface !== 'terminal') return next(e)
    const { Box, Text, Image } = $.ui.resolve(e)
    if (!shown) return <Text dimColor>No image yet.</Text>
    const room = Math.max(4, Math.min(MAX_ROWS, e.props.scroll.bodyRows - 1))
    let columns = Math.max(8, Math.min(e.props.bodyColumns, 255))
    // A terminal cell is about twice as tall as it is wide.
    let rows = Math.round((columns * shown.height) / shown.width / 2)
    if (rows > room) {
      rows = room
      columns = Math.max(4, Math.round((rows * 2 * shown.width) / shown.height))
    }
    return (
      <Box flexDirection="column">
        <Image key="latest" source={{ png: shown.png }} columns={columns} rows={Math.max(1, rows)} alt={shown.label} />
        <Text dimColor>
          {shown.label} {shown.width}x{shown.height}, Esc hides
        </Text>
      </Box>
    )
  })
}
"""#
}
