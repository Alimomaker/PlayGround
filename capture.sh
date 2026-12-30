#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CAPTURE_URL="${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL to capture.}"
CAPTURE_DIR="${CAPTURE_DIR:?Set CAPTURE_DIR to the evidence output directory.}"
export CAPTURE_URL CAPTURE_DIR

/usr/bin/time -p mkdir -p "$CAPTURE_DIR"
/usr/bin/time -p node --input-type=module <<'NODE'
import { createRequire } from 'node:module';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';

const target = process.env.CAPTURE_URL;
const output = process.env.CAPTURE_DIR;
const runtime = join(process.env.HOME || '', '.local/share/omgithub-playwright');
const require = createRequire(join(runtime, 'package.json'));
let chromium;
try {
  ({ chromium } = require('playwright'));
} catch (error) {
  console.error(`Playwright is not available in ${runtime}: ${error.message}`);
  process.exitCode = 75;
}

const transientError = error => {
  const retryable = ['TimeoutError', 'ECONNRESET', 'ECONNREFUSED', 'EAI_AGAIN', 'ENETUNREACH', 'ERR_NETWORK_CHANGED'];
  return retryable.some(code => error?.name === code || error?.code === code) || /net::ERR_(?:TIMED_OUT|CONNECTION|NETWORK|NAME_NOT_RESOLVED|INTERNET_DISCONNECTED)/i.test(error?.message || '');
};
let browser;
try {
  if (!chromium) throw new Error('Browser automation dependency unavailable.');
  const configPath = join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json');
  const { readFile } = await import('node:fs/promises');
  const config = JSON.parse(await readFile(configPath, 'utf8'));
  if (process.platform === 'linux') {
    process.env.DISPLAY ||= ':' + (await readFile(join(runtime, 'display'), 'utf8')).trim();
  }
  await mkdir(output, { recursive: true });
  browser = await chromium.launch({ ...config.browser.launchOptions, timeout: 30000 });

  for (const [view, width, height] of [['desktop', 1440, 900], ['mobile', 390, 844]]) {
    const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 });
    page.setDefaultTimeout(30000);
    const defects = [];
    page.on('pageerror', error => defects.push(`Uncaught browser error: ${error.message}`));
    page.on('response', response => {
      try {
        if (response.status() >= 400 && new URL(response.url()).origin === new URL(target).origin) {
          defects.push(`HTTP ${response.status()} for ${response.url()}`);
        }
      } catch (error) {
        defects.push(`Invalid response URL: ${error.message}`);
      }
    });

    let response;
    try {
      response = await page.goto(target, { waitUntil: 'load', timeout: 45000 });
    } catch (error) {
      if (transientError(error)) {
        console.error(`Temporary browser/navigation failure at ${target}: ${error.message}`);
        process.exitCode = 75;
        break;
      }
      throw error;
    }
    if (!response) throw Object.assign(new Error(`Navigation returned no response for ${target}`), { exitCode: 75 });
    if (!response.ok()) {
      const status = response.status();
      if ([408, 425, 429, 500, 502, 503, 504].includes(status)) {
        console.error(`Temporary preview response HTTP ${status} at ${target}`);
        process.exitCode = 75;
        break;
      }
      throw new Error(`Preview returned HTTP ${status} at ${target}`);
    }

    await page.locator('body').waitFor({ state: 'visible', timeout: 15000 });
    await page.evaluate(async () => {
      if (document.fonts?.ready) await document.fonts.ready;
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    });
    await page.waitForTimeout(1200);
    const rendered = await page.evaluate(() => {
      const body = document.body;
      if (!body || !body.getClientRects().length) return false;
      const meaningfulText = (body.innerText || '').trim().length > 0;
      const renderedSurface = [...body.querySelectorAll('canvas, img, svg, video, iframe, [role="application"]')]
        .some(element => {
          const box = element.getBoundingClientRect();
          const style = getComputedStyle(element);
          return box.width > 0 && box.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
        });
      const visibleContent = [...body.querySelectorAll('body *')].some(element => {
        if (['SCRIPT', 'STYLE', 'LINK', 'META'].includes(element.tagName)) return false;
        const box = element.getBoundingClientRect();
        const style = getComputedStyle(element);
        return box.width > 0 && box.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
      });
      return meaningfulText || renderedSurface || visibleContent;
    });
    if (!rendered) throw new Error(`No rendered app content found in ${view} view at ${target}`);
    if (defects.length) throw new Error(`${view} view has browser/resource defects: ${defects.join('; ')}`);

    await page.screenshot({ path: join(output, `final-${view}.png`), fullPage: false, timeout: 30000 });
    console.log(`Captured ${view} ${width}x${height}: ${target} -> ${join(output, `final-${view}.png`)}`);
    await page.close();
  }
} catch (error) {
  console.error(error);
  process.exitCode ||= error.exitCode || (transientError(error) ? 75 : 1);
} finally {
  if (browser) {
    try { await browser.close(); }
    catch (error) { console.error(`Could not close capture browser: ${error.message}`); process.exitCode ||= 75; }
  }
}
NODE
