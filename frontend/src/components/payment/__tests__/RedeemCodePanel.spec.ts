import { beforeEach, describe, expect, it, vi } from 'vitest'
import { flushPromises, mount } from '@vue/test-utils'
import RedeemCodePanel from '../RedeemCodePanel.vue'

const { redeem, refreshUser, fetchActiveSubscriptions, showError, showSuccess, appState } = vi.hoisted(() => ({
  redeem: vi.fn(),
  refreshUser: vi.fn(),
  fetchActiveSubscriptions: vi.fn(),
  showError: vi.fn(),
  showSuccess: vi.fn(),
  appState: {
    cachedPublicSettings: {
      redeem_shop_enabled: true,
      redeem_shop_url: 'https://wzyp.cn/shop/A6MJ5PA0',
    } as Record<string, unknown> | null,
  },
}))

vi.mock('@/api', () => ({
  redeemAPI: { redeem },
}))
vi.mock('@/stores/auth', () => ({
  useAuthStore: () => ({ refreshUser }),
}))
vi.mock('@/stores/app', () => ({
  useAppStore: () => ({
    showError,
    showSuccess,
    get cachedPublicSettings() {
      return appState.cachedPublicSettings
    },
  }),
}))
vi.mock('@/stores/subscriptions', () => ({
  useSubscriptionStore: () => ({ fetchActiveSubscriptions }),
}))
vi.mock('vue-i18n', async () => {
  const actual = await vi.importActual<typeof import('vue-i18n')>('vue-i18n')
  return { ...actual, useI18n: () => ({ t: (key: string) => key }) }
})

describe('RedeemCodePanel', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    redeem.mockResolvedValue({
      type: 'balance',
      value: 20,
      message: 'Code applied',
      new_balance: 30,
    })
    refreshUser.mockResolvedValue(undefined)
    fetchActiveSubscriptions.mockResolvedValue(undefined)
    appState.cachedPublicSettings = {
      redeem_shop_enabled: true,
      redeem_shop_url: 'https://wzyp.cn/shop/A6MJ5PA0',
    }
  })

  it('reuses the native redeem API and refreshes the user balance', async () => {
    const wrapper = mount(RedeemCodePanel, {
      global: { stubs: { Icon: true } },
    })

    await wrapper.get('input').setValue('  REDEEM-CODE  ')
    await wrapper.get('form').trigger('submit')
    await flushPromises()

    expect(redeem).toHaveBeenCalledWith('REDEEM-CODE')
    expect(refreshUser).toHaveBeenCalledOnce()
    expect(showSuccess).toHaveBeenCalledWith('redeem.codeRedeemSuccess')
    expect(wrapper.text()).toContain('Code applied')
  })

  it('shows one configured external code-purchase link without changing redemption', async () => {
    const wrapper = mount(RedeemCodePanel, {
      global: { stubs: { Icon: true } },
    })

    const purchaseLinks = wrapper.findAll('a[data-testid="purchase-redeem-code"]')
    expect(purchaseLinks).toHaveLength(1)
    expect(purchaseLinks[0].attributes('href')).toBe('https://wzyp.cn/shop/A6MJ5PA0')
    expect(purchaseLinks[0].attributes('target')).toBe('_blank')
    expect(purchaseLinks[0].attributes('rel')).toBe('noopener noreferrer')
    expect(purchaseLinks[0].text()).toBe('redeem.buyCodePreferred')
    expect(wrapper.find('input#payment-redeem-code').exists()).toBe(true)
    expect(wrapper.find('button[type="submit"]').exists()).toBe(true)
  })

  it('hides the purchase link when the admin switch is disabled', () => {
    appState.cachedPublicSettings = {
      redeem_shop_enabled: false,
      redeem_shop_url: 'https://wzyp.cn/shop/A6MJ5PA0',
    }

    const wrapper = mount(RedeemCodePanel, {
      global: { stubs: { Icon: true } },
    })

    expect(wrapper.find('a[data-testid="purchase-redeem-code"]').exists()).toBe(false)
  })
})
