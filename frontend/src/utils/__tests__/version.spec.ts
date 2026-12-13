import { describe, expect, it } from 'vitest'

import { compactVersionLabel } from '../version'

describe('compactVersionLabel', () => {
  it('removes a custom build suffix', () => {
    expect(compactVersionLabel('0.2.27-mochenke-r14-model-allowlist')).toBe('v0.2.27')
  })

  it('accepts a value that already has a v prefix', () => {
    expect(compactVersionLabel('v0.2.27-mochenke-r14-model-allowlist')).toBe('v0.2.27')
  })

  it('keeps an already compact version compact', () => {
    expect(compactVersionLabel('v0.2.27')).toBe('v0.2.27')
  })

  it('trims surrounding whitespace', () => {
    expect(compactVersionLabel('  0.2.27-custom  ')).toBe('v0.2.27')
  })

  it('returns an empty label for an empty version', () => {
    expect(compactVersionLabel('')).toBe('')
    expect(compactVersionLabel(null)).toBe('')
  })
})
