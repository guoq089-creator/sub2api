import { readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

import { describe, expect, it } from 'vitest'

const source = readFileSync(
  resolve(dirname(fileURLToPath(import.meta.url)), '../CommercialStorefrontHome.vue'),
  'utf8'
)

describe('CommercialStorefrontHome compact layout', () => {
  it('does not render the full current-model catalog section', () => {
    expect(source).not.toContain('当前可用模型')
    expect(source).not.toContain('id="models"')
    expect(source).not.toContain('class="model-grid"')
  })

  it('keeps the compact real-time catalog preview', () => {
    expect(source).toContain('实时模型目录')
    expect(source).toContain('modelCards.slice(0, 3)')
  })
})
