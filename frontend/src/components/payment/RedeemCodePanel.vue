<template>
  <div class="card p-6">
    <div class="mb-5">
      <h2 class="text-lg font-semibold text-gray-900 dark:text-white">
        {{ t('payment.redeemCode') }}
      </h2>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
        {{ t('redeem.redeemCodeHint') }}
      </p>
    </div>

    <form class="space-y-4" @submit.prevent="handleRedeem">
      <div>
        <label for="payment-redeem-code" class="input-label">
          {{ t('redeem.redeemCodeLabel') }}
        </label>
        <div class="relative mt-1">
          <div class="pointer-events-none absolute inset-y-0 left-0 flex items-center pl-4">
            <Icon name="gift" size="md" class="text-gray-400 dark:text-dark-500" />
          </div>
          <input
            id="payment-redeem-code"
            v-model="redeemCode"
            type="text"
            required
            :placeholder="t('redeem.redeemCodePlaceholder')"
            :disabled="submitting"
            class="input py-3 pl-12 text-lg"
          />
        </div>
      </div>

      <a
        v-if="showRedeemShop"
        :href="redeemShopUrl"
        target="_blank"
        rel="noopener noreferrer"
        class="btn btn-secondary w-full py-3"
        data-testid="purchase-redeem-code"
      >
        {{ t('redeem.buyCodePreferred') }}
      </a>

      <button
        type="submit"
        class="btn btn-primary w-full py-3"
        :disabled="!redeemCode.trim() || submitting"
      >
        <span v-if="submitting" class="mr-2 h-4 w-4 animate-spin rounded-full border-2 border-white border-t-transparent"></span>
        <Icon v-else name="checkCircle" size="md" class="mr-2" />
        {{ submitting ? t('redeem.redeeming') : t('redeem.redeemButton') }}
      </button>
    </form>

    <div
      v-if="redeemResult"
      class="mt-5 rounded-xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-700 dark:border-emerald-800/50 dark:bg-emerald-900/20 dark:text-emerald-300"
    >
      <p class="font-medium">{{ t('redeem.redeemSuccess') }}</p>
      <p class="mt-1">{{ redeemResult.message }}</p>
      <p v-if="redeemResult.new_balance !== undefined" class="mt-1">
        {{ t('redeem.newBalance') }}: ${{ redeemResult.new_balance.toFixed(2) }}
      </p>
      <p v-if="redeemResult.new_concurrency !== undefined" class="mt-1">
        {{ t('redeem.newConcurrency') }}: {{ redeemResult.new_concurrency }} {{ t('redeem.requests') }}
      </p>
    </div>

    <div
      v-if="errorMessage"
      class="mt-5 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700 dark:border-red-800/50 dark:bg-red-900/20 dark:text-red-300"
    >
      {{ errorMessage }}
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { redeemAPI } from '@/api'
import { useAuthStore } from '@/stores/auth'
import { useAppStore } from '@/stores/app'
import { useSubscriptionStore } from '@/stores/subscriptions'
import { extractApiErrorMessage } from '@/utils/apiError'
import { sanitizeUrl } from '@/utils/url'
import Icon from '@/components/icons/Icon.vue'

const { t } = useI18n()
const authStore = useAuthStore()
const appStore = useAppStore()
const subscriptionStore = useSubscriptionStore()
const redeemShopUrl = computed(() =>
  sanitizeUrl(appStore.cachedPublicSettings?.redeem_shop_url || ''),
)
const showRedeemShop = computed(
  () => appStore.cachedPublicSettings?.redeem_shop_enabled === true && !!redeemShopUrl.value,
)

const redeemCode = ref('')
const submitting = ref(false)
const errorMessage = ref('')
const redeemResult = ref<{
  message: string
  type: string
  value: number
  new_balance?: number
  new_concurrency?: number
} | null>(null)

async function handleRedeem() {
  const code = redeemCode.value.trim()
  if (!code || submitting.value) return

  submitting.value = true
  errorMessage.value = ''
  redeemResult.value = null
  try {
    const result = await redeemAPI.redeem(code)
    redeemResult.value = result
    redeemCode.value = ''
    await authStore.refreshUser()
    if (result.type === 'subscription') {
      await subscriptionStore.fetchActiveSubscriptions(true)
    }
    appStore.showSuccess(t('redeem.codeRedeemSuccess'))
  } catch (error) {
    errorMessage.value = extractApiErrorMessage(error, t('redeem.failedToRedeem'))
    appStore.showError(t('redeem.redeemFailed'))
  } finally {
    submitting.value = false
  }
}
</script>
