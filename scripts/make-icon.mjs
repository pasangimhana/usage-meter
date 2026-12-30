// Generates the app icon and the menu bar template, with no dependencies: shapes are signed distance
// functions evaluated per pixel (supersampled) and encoded as PNG. Run with `node scripts/make-icon.mjs`;
// scripts/build.sh turns Resources/AppIcon.png into the .icns.
//
//   Resources/AppIcon.png                1024x1024 app icon
//   Resources/menubarTemplate.png        16pt menu bar icon (black + alpha, macOS template), and @2x
//
// The mark: an off-white open gauge arc and needle on a black tile, the icon style of the
// personal-tools suite (Config Finder's ".env", To-Do List's circle, Background Services' power mark).

import { mkdirSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { deflateSync } from 'node:zlib'

const root = join(dirname(fileURLToPath(import.meta.url)), '..')

// ---------- PNG encoding ----------
const CRC = new Int32Array(256).map((_, n) => {
  let c = n
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1
  return c
})
const crc32 = (buf) => {
  let c = -1
  for (const b of buf) c = CRC[(c ^ b) & 0xff] ^ (c >>> 8)
  return (c ^ -1) >>> 0
}
const chunk = (type, data) => {
  const len = Buffer.alloc(4)
  len.writeUInt32BE(data.length)
  const td = Buffer.concat([Buffer.from(type), data])
  const crc = Buffer.alloc(4)
  crc.writeUInt32BE(crc32(td))
  return Buffer.concat([len, td, crc])
}
function png(w, h, rgba) {
  const ihdr = Buffer.alloc(13)
  ihdr.writeUInt32BE(w, 0)
  ihdr.writeUInt32BE(h, 4)
  ihdr[8] = 8 // bit depth
  ihdr[9] = 6 // RGBA
  const raw = Buffer.alloc((w * 4 + 1) * h)
  for (let y = 0; y < h; y++) rgba.copy(raw, y * (w * 4 + 1) + 1, y * w * 4, (y + 1) * w * 4)
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0))
  ])
}

// ---------- design (1024 units) ----------
const TILE = { c: 512, a: 412, n: 5 } // Apple's 824px icon body on a 1024 canvas, continuous corners
const FILL = '#000000'
const EDGE = { color: '#F0EDE6', opacity: 0.16, width: 6 } // inner rim, so the tile keeps its shape on a dark Dock
const INK = '#F0EDE6'
// Usage Meter symbol: a symmetric gauge arc (-135° to +135°, clockwise from 12 o'clock) broken open
// from +22° to +94°, with a round-capped needle pointing straight through the gap at +58°. Same
// structural language as Background Services' power mark, 40 px stroke at 1024, no closed shapes.
const W = 40
const DEG = Math.PI / 180
const ARC = { r: 160, start: -135 * DEG, gapStart: 22 * DEG, gapEnd: 94 * DEG, end: 135 * DEG }
const NEEDLE = { angle: 58 * DEG, len: 172 }

// Exact ink bounds relative to the arc centre (for visual centering on 1024).
const localBounds = {
  minX: -ARC.r - W / 2, // -90° lies on the left arc
  maxX: Math.max(ARC.r * Math.sin(ARC.gapEnd), NEEDLE.len * Math.sin(NEEDLE.angle)) + W / 2,
  minY: -ARC.r - W / 2, // 0° lies on the top arc
  maxY: -ARC.r * Math.cos(ARC.start) + W / 2,
}
const INK_W = localBounds.maxX - localBounds.minX
const INK_H = localBounds.maxY - localBounds.minY
const INK_MAX = Math.max(INK_W, INK_H)
const C = {
  x: 512 - (localBounds.minX + localBounds.maxX) / 2,
  y: 512 - (localBounds.minY + localBounds.maxY) / 2,
}

const hex = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16))

// Signed distance to the tile edge (negative inside), from the superellipse's gradient.
function tileDist(x, y) {
  const { c, a, n } = TILE
  const u = Math.abs(x - c) / a, v = Math.abs(y - c) / a
  const s = (u ** n + v ** n) ** (1 / n)
  if (s === 0) return -a
  const gu = s ** (1 - n) * u ** (n - 1), gv = s ** (1 - n) * v ** (n - 1)
  return ((s - 1) * a) / Math.hypot(gu, gv)
}

function segmentDist(px, py, ax, ay, bx, by) {
  const vx = bx - ax, vy = by - ay
  const wx = px - ax, wy = py - ay
  const t = Math.max(0, Math.min(1, (wx * vx + wy * vy) / (vx * vx + vy * vy)))
  return Math.hypot(wx - t * vx, wy - t * vy)
}

function arcDist(dx, dy, r, a0, a1, w) {
  const phi = Math.atan2(dx, -dy)
  if (phi >= a0 && phi <= a1) {
    return Math.abs(Math.hypot(dx, dy) - r) - w / 2
  }
  const sx = r * Math.sin(a0), sy = -r * Math.cos(a0)
  const ex = r * Math.sin(a1), ey = -r * Math.cos(a1)
  return Math.min(Math.hypot(dx - sx, dy - sy), Math.hypot(dx - ex, dy - ey)) - w / 2
}

function markDist(x, y) {
  const dx = x - C.x, dy = y - C.y
  const leftArc = arcDist(dx, dy, ARC.r, ARC.start, ARC.gapStart, W)
  const rightArc = arcDist(dx, dy, ARC.r, ARC.gapEnd, ARC.end, W)
  // Round-capped needle pointing up-right through the open sector.
  const nx = NEEDLE.len * Math.sin(NEEDLE.angle)
  const ny = -NEEDLE.len * Math.cos(NEEDLE.angle)
  const needle = segmentDist(dx, dy, 0, 0, nx, ny) - W / 2
  return Math.min(leftArc, rightArc, needle)
}

function appIcon(size = 1024, ss = 4) {
  const out = Buffer.alloc(size * size * 4)
  const k = 1024 / size
  const fill = hex(FILL), edge = hex(EDGE.color), ink = hex(INK)
  for (let py = 0; py < size; py++) {
    for (let px = 0; px < size; px++) {
      let cTile = 0, cRim = 0, cMark = 0
      for (let sy = 0; sy < ss; sy++) {
        for (let sx = 0; sx < ss; sx++) {
          const X = (px + (sx + 0.5) / ss) * k, Y = (py + (sy + 0.5) / ss) * k
          const d = tileDist(X, Y)
          if (d > 0) continue
          cTile++
          if (d > -EDGE.width) cRim++
          if (markDist(X, Y) <= 0) cMark++
        }
      }
      const n = ss * ss
      cTile /= n; cRim /= n; cMark /= n

      let r = 0, g = 0, b = 0, a = 0
      const over = (color, alpha) => {
        r = color[0] * alpha + r * (1 - alpha)
        g = color[1] * alpha + g * (1 - alpha)
        b = color[2] * alpha + b * (1 - alpha)
        a = alpha + a * (1 - alpha)
      }
      over(fill, cTile)
      over(edge, EDGE.opacity * cRim)
      over(ink, cMark)

      const i = (py * size + px) * 4
      out[i] = a ? Math.round(r / a) : 0
      out[i + 1] = a ? Math.round(g / a) : 0
      out[i + 2] = a ? Math.round(b / a) : 0
      out[i + 3] = Math.round(a * 255)
    }
  }
  return out
}

// Template image: the mark alone in black + alpha, 13pt of ink in a 16pt square.
function menubar(scale, pt = 16, inkPt = 13, ss = 8) {
  const size = pt * scale
  const out = Buffer.alloc(size * size * 4)
  const unitsPerPx = INK_MAX / (inkPt * scale)
  for (let py = 0; py < size; py++) {
    for (let px = 0; px < size; px++) {
      let cov = 0
      for (let sy = 0; sy < ss; sy++) {
        for (let sx = 0; sx < ss; sx++) {
          const X = 512 + (px + (sx + 0.5) / ss - size / 2) * unitsPerPx
          const Y = 512 + (py + (sy + 0.5) / ss - size / 2) * unitsPerPx
          if (markDist(X, Y) <= 0) cov++
        }
      }
      out[(py * size + px) * 4 + 3] = Math.round((cov / (ss * ss)) * 255)
    }
  }
  return { size, out }
}

const write = (rel, data) => {
  const file = join(root, rel)
  mkdirSync(dirname(file), { recursive: true })
  writeFileSync(file, data)
  console.log('wrote', file)
}

console.log(`ink box: ${INK_W.toFixed(1)} x ${INK_H.toFixed(1)} px (${(INK_W / 824 * 100).toFixed(1)}% x ${(INK_H / 824 * 100).toFixed(1)}% of 824 px body), centre (${C.x.toFixed(1)}, ${C.y.toFixed(1)})`)
write('Resources/AppIcon.png', png(1024, 1024, appIcon()))
for (const [scale, name] of [[1, 'menubarTemplate.png'], [2, 'menubarTemplate@2x.png']]) {
  const { size, out } = menubar(scale)
  write(`Resources/${name}`, png(size, size, out))
}
