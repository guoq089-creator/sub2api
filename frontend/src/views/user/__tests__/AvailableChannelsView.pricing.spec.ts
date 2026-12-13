import { flushPromises, mount } from '@vue/test-utils'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import AvailableChannelsView from '../AvailableChannelsView.vue'
import type { ModelPlazaResponse } from '@/api/modelPlaza'

const { getModelPlaza } = vi.hoisted(() => ({
  getModelPlaza: vi.fn(),
}))

vi.mock('@/api/modelPlaza', () => ({
  getModelPlaza,
}))

const response: ModelPlazaResponse = {
  description: '',
  groups: [
    {
      id: 1,
      name: 'OpenAI Group',
      description: 'OpenAI models',
      platform: 'openai',
      subscription_type: 'standard',
      rate_multiplier: 0.5,
      peak_rate_enabled: false,
      peak_start: '',
      peak_end: '',
      peak_rate_multiplier: 1,
      is_exclusive: false,
      image_rate_independent: false,
      image_rate_multiplier: 1,
      video_rate_independent: false,
      video_rate_multiplier: 1,
      long_context_pricing_enabled: true,
      models: [
        {
          name: 'gpt-final-price',
          platform: 'openai',
          pricing: {
            billing_mode: 'token',
            input_price: 1e-6,
            output_price: 2e-6,
            cache_write_price: null,
            cache_write_1h_price: null,
            cache_write_12h_price: null,
            cache_read_price: null,
            image_input_price: null,
            image_output_price: null,
            per_request_price: null,
            intervals: [],
            time_pricing: null,
            fast_multiplier: null,
            flex_multiplier: null,
            ultrafast_multiplier: null,
            reasoning_effort_multipliers: {},
          },
          official_pricing: {
            input_price: 2e-6,
            output_price: 4e-6,
            cache_write_price: null,
            cache_read_price: null,
          },
        },
      ],
    },
    {
      id: 2,
      name: '智谱分组',
      description: 'GLM models',
      platform: 'zhipu',
      subscription_type: 'standard',
      rate_multiplier: 0.8,
      peak_rate_enabled: false,
      peak_start: '',
      peak_end: '',
      peak_rate_multiplier: 1,
      is_exclusive: false,
      image_rate_independent: false,
      image_rate_multiplier: 1,
      video_rate_independent: false,
      video_rate_multiplier: 1,
      long_context_pricing_enabled: true,
      models: [],
    },
    {
      id: 3,
      name: 'Grok Group',
      description: 'Grok models',
      platform: 'grok',
      subscription_type: 'standard',
      rate_multiplier: 1,
      peak_rate_enabled: false,
      peak_start: '',
      peak_end: '',
      peak_rate_multiplier: 1,
      is_exclusive: false,
      image_rate_independent: false,
      image_rate_multiplier: 1,
      video_rate_independent: false,
      video_rate_multiplier: 1,
      long_context_pricing_enabled: true,
      models: [],
    },
    {
      id: 4,
      name: 'Unknown Group',
      description: 'Unknown models',
      platform: 'unknown-platform',
      subscription_type: 'standard',
      rate_multiplier: 1,
      peak_rate_enabled: false,
      peak_start: '',
      peak_end: '',
      peak_rate_multiplier: 1,
      is_exclusive: false,
      image_rate_independent: false,
      image_rate_multiplier: 1,
      video_rate_independent: false,
      video_rate_multiplier: 1,
      long_context_pricing_enabled: true,
      models: [],
    },
  ],
}

describe('AvailableChannelsView model pricing page', () => {
  beforeEach(() => {
    getModelPlaza.mockReset()
    getModelPlaza.mockResolvedValue(response)
  })

  it('builds platform tabs from backend groups without double-applying the group rate', async () => {
    const wrapper = mount(AvailableChannelsView, {
      global: {
        stubs: {
          AppLayout: { template: '<div><slot /></div>' },
        },
      },
    })

    await flushPromises()

    const text = wrapper.text()
    expect(text).toContain('ChatGPT')
    expect(text).toContain('智谱GLM')
    expect(text).toContain('OpenAI Group')
    expect(text).toContain('¥7.00 / 1M')
    expect(text).toContain('官方 ¥14.00')
    expect(text).not.toContain('¥3.50 / 1M')

    const zhipuTab = wrapper.findAll('button').find(button => button.text().includes('智谱GLM'))
    expect(zhipuTab).toBeDefined()
    expect(zhipuTab!.find('svg').exists()).toBe(true)

    const grokTab = wrapper.findAll('button').find(button => button.text().includes('Grok'))
    expect(grokTab).toBeDefined()
    expect(grokTab!.text()).not.toContain('X Grok')
    expect(grokTab!.findAll('svg')).toHaveLength(1)
    expect(grokTab!.find('svg path').attributes('d')).toContain('M9.27 15.29')

    const unknownTab = wrapper.findAll('button').find(button => button.text().includes('unknown-platform'))
    expect(unknownTab).toBeDefined()
    expect(unknownTab!.find('svg').exists()).toBe(false)

    await zhipuTab!.trigger('click')
    expect(wrapper.text()).toContain('智谱分组')
  })
})
