// From the repo root, with Chrome and ffmpeg installed:
// npm install --prefix build/walkthrough --no-save playwright-core
// node Documentation/PermissionGuide/export.mjs
import { readFile } from 'node:fs/promises'
import { chromium } from '../../build/walkthrough/node_modules/playwright-core/index.mjs'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { pipeline } from 'node:stream/promises'
import { fileURLToPath } from 'node:url'

const fps = 30
const browser = await chromium.launch({ channel: 'chrome', headless: true })
try {
  let source = await readFile(new URL('./index.html', import.meta.url), 'utf8')
  for (const [, src] of source.matchAll(/<img [^>]*src="([^"]+)"/g)) {
    const image = await readFile(new URL(src, import.meta.url))
    source = source.replace(src, 'data:image/png;base64,' + image.toString('base64'))
  }
  for (const colorScheme of ['light', 'dark']) {
    const suffix = colorScheme === 'dark' ? '-dark' : ''
    const output = fileURLToPath(new URL(`../../build/walkthrough/permission-guide${suffix}.mp4`, import.meta.url))
    const page = await browser.newPage({ colorScheme })
    await encode(page, source, output)
    await page.close()
  }
} finally {
  await browser.close()
}

async function encode(page, source, output) {
  await page.evaluate(() => { window.exportGuide = true })
  await page.setContent(source)
  await page.waitForFunction(() => window.guide)
  const duration = await page.evaluate(() => window.guide.duration)
  const encoder = spawn('ffmpeg', [
    '-v', 'error', '-y', '-f', 'image2pipe', '-framerate', String(fps), '-i', '-',
    // One short loop with long static holds. Avoid extra keyframes at each dialog.
    '-c:v', 'libx264', '-preset', 'veryslow', '-tune', 'animation', '-crf', '29',
    '-g', String(Math.ceil(duration * fps)), '-sc_threshold', '0',
    '-pix_fmt', 'yuv420p', '-movflags', '+faststart', output
  ], { stdio: ['pipe', 'inherit', 'inherit'] })
  const finished = once(encoder, 'close').then(([code, signal]) => {
    if (code !== 0) throw new Error(`ffmpeg exited with ${signal ?? 'code ' + code}`)
  })
  try {
    await Promise.all([finished, pipeline(renderFrames(page, duration), encoder.stdin)])
  } catch (error) {
    encoder.kill()
    throw error
  }
  console.log(output)
}

async function* renderFrames(page, duration) {
  for (let frame = 0; frame < duration * fps; frame++) {
    const data = await page.evaluate(t => {
      window.guide.draw(t)
      return document.querySelector('canvas').toDataURL().split(',')[1]
    }, frame / fps)
    yield Buffer.from(data, 'base64')
  }
}
