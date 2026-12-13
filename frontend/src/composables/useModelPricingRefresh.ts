import { onScopeDispose } from 'vue'

/**
 * Refreshes a model-pricing view when the user returns to the page and while
 * it remains visible. The API is the single source of truth, so no second
 * browser-side price cache is maintained.
 */
export function useModelPricingRefresh(refresh: () => void, intervalMs = 60_000): void {
  const onFocus = () => refresh()
  const onVisibilityChange = () => {
    if (document.visibilityState === 'visible') refresh()
  }
  const timer = window.setInterval(() => {
    if (document.visibilityState === 'visible') refresh()
  }, intervalMs)

  window.addEventListener('focus', onFocus)
  document.addEventListener('visibilitychange', onVisibilityChange)
  onScopeDispose(() => {
    window.clearInterval(timer)
    window.removeEventListener('focus', onFocus)
    document.removeEventListener('visibilitychange', onVisibilityChange)
  })
}
