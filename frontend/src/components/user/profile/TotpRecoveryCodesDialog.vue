<template>
  <div class="fixed inset-0 z-50 overflow-y-auto">
    <div class="flex min-h-full items-center justify-center p-4">
      <div class="fixed inset-0 bg-black/50" @click="closeIfAllowed"></div>
      <div class="relative w-full max-w-lg rounded-xl bg-white p-6 shadow-xl dark:bg-dark-800">
        <h3 class="text-xl font-semibold text-gray-900 dark:text-white">
          {{ t('profile.totp.recoveryRegenerateTitle') }}
        </h3>
        <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
          {{ t('profile.totp.recoveryRegenerateHint') }}
        </p>

        <form v-if="!codes.length" class="mt-5 space-y-4" @submit.prevent="submit">
          <div v-if="verificationMethod === 'email'">
            <label class="input-label">{{ t('profile.totp.emailCode') }}</label>
            <div class="flex gap-2">
              <input v-model="form.emailCode" class="input flex-1" maxlength="6" inputmode="numeric" />
              <button type="button" class="btn btn-secondary" :disabled="sendingCode || cooldown > 0" @click="sendCode">
                {{ cooldown > 0 ? `${cooldown}s` : t('profile.totp.sendCode') }}
              </button>
            </div>
          </div>
          <div v-else>
            <label class="input-label">{{ t('profile.currentPassword') }}</label>
            <input v-model="form.password" type="password" autocomplete="current-password" class="input" />
          </div>
          <div>
            <label class="input-label">{{ t('profile.totp.currentTotpOrRecoveryCode') }}</label>
            <input
              v-model.trim="form.verificationCode"
              class="input font-mono"
              autocomplete="one-time-code"
              maxlength="32"
            />
          </div>
          <div class="flex justify-end gap-3">
            <button type="button" class="btn btn-secondary" @click="$emit('close')">{{ t('common.cancel') }}</button>
            <button type="submit" class="btn btn-primary" :disabled="submitting || !canSubmit">
              {{ submitting ? t('common.processing') : t('profile.totp.regenerateRecoveryCodes') }}
            </button>
          </div>
        </form>

        <div v-else class="mt-5 space-y-4">
          <div class="rounded-lg border border-amber-300 bg-amber-50 p-3 text-sm text-amber-800 dark:border-amber-700 dark:bg-amber-900/20 dark:text-amber-200">
            {{ t('profile.totp.recoveryWarning') }}
          </div>
          <div class="grid grid-cols-2 gap-2 rounded-lg bg-gray-50 p-4 font-mono text-sm dark:bg-dark-700">
            <code v-for="item in codes" :key="item">{{ item }}</code>
          </div>
          <div class="flex justify-center gap-2">
            <button type="button" class="btn btn-secondary" @click="copyCodes">{{ t('profile.totp.copyRecoveryCodes') }}</button>
            <button type="button" class="btn btn-secondary" @click="downloadCodes">{{ t('profile.totp.downloadRecoveryCodes') }}</button>
          </div>
          <label class="flex items-start gap-2 text-sm text-gray-600 dark:text-gray-300">
            <input v-model="acknowledged" type="checkbox" class="mt-1" />
            <span>{{ t('profile.totp.recoveryAcknowledgement') }}</span>
          </label>
          <button type="button" class="btn btn-primary w-full" :disabled="!acknowledged" @click="finish">
            {{ t('profile.totp.finishSetup') }}
          </button>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { totpAPI } from '@/api'
import { useAppStore } from '@/stores/app'
import { extractApiErrorMessage } from '@/utils/apiError'

const emit = defineEmits<{ close: []; success: [] }>()
const { t } = useI18n()
const appStore = useAppStore()
const verificationMethod = ref<'email' | 'password'>('password')
const form = ref({ emailCode: '', password: '', verificationCode: '' })
const sendingCode = ref(false)
const submitting = ref(false)
const cooldown = ref(0)
const codes = ref<string[]>([])
const acknowledged = ref(false)
let timer: ReturnType<typeof setInterval> | null = null

const canSubmit = computed(() => {
  const identityReady = verificationMethod.value === 'email'
    ? form.value.emailCode.length === 6
    : form.value.password.length > 0
  return identityReady && form.value.verificationCode.length >= 6
})

const sendCode = async () => {
  sendingCode.value = true
  try {
    await totpAPI.sendVerifyCode()
    appStore.showSuccess(t('profile.totp.codeSent'))
    cooldown.value = 60
    timer = setInterval(() => {
      cooldown.value--
      if (cooldown.value <= 0 && timer) {
        clearInterval(timer)
        timer = null
      }
    }, 1000)
  } catch (error) {
    appStore.showError(extractApiErrorMessage(error, t('profile.totp.sendCodeFailed')))
  } finally {
    sendingCode.value = false
  }
}

const submit = async () => {
  if (!canSubmit.value) return
  submitting.value = true
  try {
    const result = await totpAPI.regenerateRecoveryCodes({
      email_code: verificationMethod.value === 'email' ? form.value.emailCode : undefined,
      password: verificationMethod.value === 'password' ? form.value.password : undefined,
      totp_code: /^\d{6}$/.test(form.value.verificationCode) ? form.value.verificationCode : undefined,
      recovery_code: /^\d{6}$/.test(form.value.verificationCode) ? undefined : form.value.verificationCode
    })
    codes.value = result.recovery_codes
    form.value.password = ''
    form.value.emailCode = ''
    form.value.verificationCode = ''
    appStore.showSuccess(t('profile.totp.recoveryRegenerated'))
  } catch (error) {
    appStore.showError(extractApiErrorMessage(error, t('profile.totp.recoveryRegenerateFailed')))
  } finally {
    submitting.value = false
  }
}

const codeText = () => ['mochenke.cc two-factor recovery codes', '', ...codes.value].join('\n')
const copyCodes = async () => {
  try {
    await navigator.clipboard.writeText(codeText())
    appStore.showSuccess(t('common.copied'))
  } catch {
    appStore.showError(t('common.copyFailed'))
  }
}
const downloadCodes = () => {
  const url = URL.createObjectURL(new Blob([codeText()], { type: 'text/plain;charset=utf-8' }))
  const link = document.createElement('a')
  link.href = url
  link.download = 'mochenke-recovery-codes.txt'
  link.click()
  URL.revokeObjectURL(url)
}
const closeIfAllowed = () => {
  if (!codes.value.length) emit('close')
}
const finish = () => {
  if (!acknowledged.value) return
  codes.value = []
  emit('success')
}

onMounted(async () => {
  try {
    verificationMethod.value = (await totpAPI.getVerificationMethod()).method
  } catch (error) {
    appStore.showError(extractApiErrorMessage(error, t('common.error')))
    emit('close')
  }
})
onUnmounted(() => {
  if (timer) clearInterval(timer)
})
</script>
