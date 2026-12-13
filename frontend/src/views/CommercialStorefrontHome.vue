<template>
  <div class="storefront">
    <header class="site-header">
      <div class="shell header-inner">
        <a class="brand" href="/home" aria-label="mochenke.cc 首页">
          <img :src="logoSrc" alt="" class="brand-mark" />
          <span>{{ siteName }}</span>
        </a>
        <nav class="desktop-nav" aria-label="主导航">
          <a href="/model-plaza">模型与价格</a>
          <a href="#how-it-works">使用流程</a>
          <a href="/docs">API 文档</a>
        </nav>
        <div class="header-actions">
          <template v-if="!isAuthenticated">
            <RouterLink v-if="registrationEnabled" to="/register" class="text-link">注册</RouterLink>
            <span v-else class="registration-state">注册暂未开放</span>
          </template>
          <RouterLink :to="authPath" class="button button-small">{{ authLabel }}</RouterLink>
        </div>
      </div>
    </header>

    <main>
      <section class="hero">
        <div class="hero-grid shell">
          <div class="hero-copy">
            <div class="eyebrow"><span class="pulse"></span>AI API 服务商城</div>
            <h1>一个平台，接入你需要的 AI 能力</h1>
            <p class="hero-lead">
              mochenke.cc 提供统一的 AI API 接入、按量计费、账户余额、用量记录和 API Key 管理。
              面向个人开发者、AI 工作室和团队，注册后即可按实际价格选择并调用已上架模型。
            </p>
            <div class="hero-actions">
              <template v-if="!isAuthenticated">
                <RouterLink
                  v-if="registrationEnabled"
                  to="/register"
                  class="button button-primary"
                >
                  立即注册
                </RouterLink>
                <button v-else type="button" class="button button-primary button-disabled" disabled>
                  注册暂未开放
                </button>
                <RouterLink to="/login" class="button button-secondary">登录</RouterLink>
              </template>
              <RouterLink v-else :to="dashboardPath" class="button button-primary">
                进入我的控制台
              </RouterLink>
              <a href="/model-plaza" class="price-link">查看模型价格 →</a>
            </div>
            <p v-if="!isAuthenticated && !registrationEnabled" class="registration-note">
              当前暂未开放新用户注册，请使用已有账户登录。
            </p>
            <div class="hero-points" aria-label="平台特点">
              <span>统一 API</span>
              <span>按量计费</span>
              <span>余额与用量可见</span>
            </div>
          </div>

          <div class="catalog-panel">
            <div class="catalog-topline">
              <div>
                <span class="catalog-label">实时模型目录</span>
                <strong>{{ loading ? '正在读取…' : `${modelCards.length} 个可选模型` }}</strong>
              </div>
              <a href="/model-plaza">查看全部</a>
            </div>
            <div v-if="loading" class="catalog-loading">
              <span></span><span></span><span></span>
            </div>
            <div v-else-if="loadError" class="catalog-empty">
              <strong>模型目录暂时无法读取</strong>
              <button type="button" @click="loadModels">重新加载</button>
            </div>
            <div v-else-if="modelCards.length === 0" class="catalog-empty">
              <strong>模型目录正在配置</strong>
              <span>请稍后刷新，或登录控制台查看账户状态。</span>
            </div>
            <div v-else class="catalog-list">
              <a
                v-for="model in modelCards.slice(0, 3)"
                :key="model.name"
                class="catalog-row"
                href="/model-plaza"
              >
                <div class="model-orb">{{ model.shortName.slice(0, 2).toUpperCase() }}</div>
                <div class="model-summary">
                  <strong>{{ model.name }}</strong>
                  <span>{{ model.platformLabel }} · {{ model.billingLabel }}</span>
                </div>
                <div class="model-price">
                  <small>输入 / 输出</small>
                  <span>{{ model.inputPrice }} / {{ model.outputPrice }}</span>
                </div>
              </a>
            </div>
            <p v-if="modelCards.length" class="catalog-footnote">
              展示当前公开最低实付价，单位为 USD / 1M Token；最终扣费以用户分组和实际用量为准。
            </p>
          </div>
        </div>
      </section>

      <section class="trust-strip">
        <div class="shell trust-grid">
          <div><strong>按量计费</strong><span>只为实际 Token 或计费单位付费</span></div>
          <div><strong>统一接入</strong><span>兼容 OpenAI 协议的客户端更容易迁移</span></div>
          <div><strong>数据隔离</strong><span>每个用户管理自己的 API Key 与记录</span></div>
          <div><strong>用量透明</strong><span>余额、调用和消费记录集中查看</span></div>
        </div>
      </section>

      <section id="how-it-works" class="section shell">
        <div class="section-heading compact">
          <div>
            <span class="section-kicker">GET STARTED</span>
            <h2>四步开始调用</h2>
          </div>
        </div>
        <div class="steps">
          <div class="step">
            <span>01</span>
            <h3>{{ registrationEnabled ? '注册账户' : '登录账户' }}</h3>
            <p>{{ registrationEnabled ? '使用邮箱创建账户并完成验证。' : '使用已有账户登录用户控制台。' }}</p>
          </div>
          <div class="step">
            <span>02</span>
            <h3>准备余额</h3>
            <p>{{ paymentEnabled ? '通过已开放支付方式充值，所有调用按量扣费。' : '充值渠道由管理员配置，当前请登录后查看账户说明。' }}</p>
          </div>
          <div class="step">
            <span>03</span>
            <h3>创建 API Key</h3>
            <p>在用户中心创建并管理自己的 API Key。</p>
          </div>
          <div class="step">
            <span>04</span>
            <h3>开始调用</h3>
            <p>选择已上架模型，通过统一 API 发起调用并查看用量。</p>
          </div>
        </div>
        <div class="guide-actions">
          <a href="/docs" class="button button-secondary">查看 API 文档</a>
        </div>
      </section>

      <section class="closing shell">
        <div>
          <span class="section-kicker">MOCHENKE.CC</span>
          <h2>用清晰的计费和稳定的接口，承载你的 AI 产品</h2>
          <p>先查看实时模型价格，再进入控制台管理账户、余额和 API Key。</p>
        </div>
        <div class="closing-actions">
          <RouterLink :to="startPath" class="button button-primary">开始使用</RouterLink>
          <a href="/model-plaza" class="button button-secondary">模型与价格</a>
        </div>
      </section>
    </main>

    <footer class="site-footer">
      <div class="shell footer-inner">
        <span>© {{ currentYear }} {{ siteName }}</span>
        <div>
          <a href="/model-plaza">模型价格</a>
          <a href="/docs">API 文档</a>
          <a href="/login">控制台</a>
          <a href="/forgot-password">找回密码</a>
        </div>
      </div>
    </footer>
  </div>
</template>

<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { RouterLink } from 'vue-router'
import { getModelPlaza, type ModelPlazaResponse } from '@/api/modelPlaza'
import { useAppStore, useAuthStore } from '@/stores'
import { useModelPricingRefresh } from '@/composables/useModelPricingRefresh'
import { sanitizeUrl } from '@/utils/url'

interface StorefrontModel {
  name: string
  shortName: string
  platformLabel: string
  billingLabel: string
  inputPrice: string
  outputPrice: string
}

const appStore = useAppStore()
const authStore = useAuthStore()
const plaza = ref<ModelPlazaResponse | null>(null)
const loading = ref(true)
const loadError = ref(false)

const siteName = computed(() => appStore.cachedPublicSettings?.site_name || 'mochenke.cc')
const siteLogo = computed(() => sanitizeUrl(appStore.cachedPublicSettings?.site_logo || '/logo.svg', {
  allowRelative: true,
  allowDataUrl: true
}))
const logoSrc = computed(() => siteLogo.value || '/logo.svg')
const isAuthenticated = computed(() => authStore.isAuthenticated)
const registrationEnabled = computed(() => appStore.cachedPublicSettings?.registration_enabled === true)
const paymentEnabled = computed(() => appStore.cachedPublicSettings?.payment_enabled === true)
const dashboardPath = computed(() => authStore.isAdmin ? '/admin/dashboard' : '/dashboard')
const authPath = computed(() => isAuthenticated.value ? dashboardPath.value : '/login')
const authLabel = computed(() => isAuthenticated.value ? '控制台' : '登录')
const startPath = computed(() => {
  if (isAuthenticated.value) return dashboardPath.value
  return registrationEnabled.value ? '/register' : '/login'
})
const currentYear = new Date().getFullYear()

const platformLabel = (platform: string) => {
  const labels: Record<string, string> = {
    openai: 'OpenAI 兼容',
    anthropic: 'Anthropic',
    gemini: 'Google Gemini',
    claude: 'Claude'
  }
  return labels[platform.toLowerCase()] || platform
}

const billingLabel = (mode?: string | null) => {
  if (mode === 'image') return '按图片计费'
  if (mode === 'per_request') return '按请求计费'
  return '按 Token 计费'
}

const formatUnitPrice = (value: number | null | undefined) => {
  if (value === null || value === undefined) return '-'
  const perMillion = value * 1_000_000
  const digits = perMillion > 0 && perMillion < 0.01 ? 4 : 2
  return `$${perMillion.toLocaleString('en-US', {
    minimumFractionDigits: digits,
    maximumFractionDigits: digits
  })}`
}

const modelCards = computed<StorefrontModel[]>(() => {
  const models = new Map<string, StorefrontModel>()
  for (const group of plaza.value?.groups || []) {
    for (const model of group.models || []) {
      if (!model.name || models.has(model.name)) continue
      const pricing = model.pricing
      const price =
        pricing?.billing_mode === 'image'
          ? formatUnitPrice(pricing.image_output_price)
          : pricing?.billing_mode === 'per_request'
            ? pricing?.per_request_price == null ? '-' : `$${pricing.per_request_price}`
            : formatUnitPrice(pricing?.input_price)
      const outputPrice =
        pricing?.billing_mode === 'image' || pricing?.billing_mode === 'per_request'
          ? '-'
          : formatUnitPrice(pricing?.output_price)
      models.set(model.name, {
        name: model.name,
        shortName: model.name.replace(/[^a-zA-Z0-9]/g, '') || 'AI',
        platformLabel: platformLabel(model.platform),
        billingLabel: billingLabel(pricing?.billing_mode),
        inputPrice: price,
        outputPrice
      })
    }
  }
  return [...models.values()]
})

const loadModels = async () => {
  loading.value = true
  loadError.value = false
  try {
    plaza.value = await getModelPlaza()
  } catch {
    plaza.value = null
    loadError.value = true
  } finally {
    loading.value = false
  }
}

onMounted(loadModels)
useModelPricingRefresh(loadModels)
</script>

<style scoped>
.storefront {
  --bg: #07111f;
  --surface: #0c1b2d;
  --surface-2: #102238;
  --line: rgba(157, 185, 218, 0.16);
  --text: #f3f8ff;
  --muted: #9eb1c8;
  --accent: #54e0bd;
  --accent-2: #76a8ff;
  min-height: 100vh;
  overflow: hidden;
  color: var(--text);
  background:
    radial-gradient(circle at 82% 7%, rgba(84, 224, 189, 0.13), transparent 30rem),
    radial-gradient(circle at 5% 24%, rgba(118, 168, 255, 0.13), transparent 28rem),
    var(--bg);
  font-family: Inter, "PingFang SC", "Microsoft YaHei", sans-serif;
}

.shell { width: min(1180px, calc(100% - 48px)); margin-inline: auto; }
.site-header { position: sticky; top: 0; z-index: 20; border-bottom: 1px solid var(--line); background: rgba(7, 17, 31, 0.86); backdrop-filter: blur(18px); }
.header-inner { height: 72px; display: flex; align-items: center; justify-content: space-between; gap: 24px; }
.brand { display: inline-flex; align-items: center; gap: 11px; color: var(--text); text-decoration: none; font-weight: 760; letter-spacing: -0.03em; }
.brand-mark { width: 34px; height: 34px; object-fit: contain; border-radius: 10px; }
.desktop-nav { display: flex; align-items: center; gap: 28px; margin-left: auto; }
.desktop-nav a, .text-link { color: var(--muted); text-decoration: none; font-size: 14px; transition: color .2s ease; }
.desktop-nav a:hover, .text-link:hover { color: var(--text); }
.header-actions { display: flex; align-items: center; gap: 16px; }
.registration-state { color: var(--muted); font-size: 13px; white-space: nowrap; }
.button { display: inline-flex; align-items: center; justify-content: center; min-height: 46px; padding: 0 20px; border: 1px solid var(--line); border-radius: 12px; color: var(--text) !important; text-decoration: none; font-weight: 650; transition: transform .2s ease, border-color .2s ease, background .2s ease; }
.button:hover { transform: translateY(-1px); border-color: rgba(84, 224, 189, .45); }
.button-small { min-height: 38px; padding: 0 16px; font-size: 14px; }
.button-primary { border: 0; color: #052018 !important; background: linear-gradient(135deg, #55e1bd, #8af0d9); box-shadow: 0 12px 35px rgba(84, 224, 189, .2); }
.button-secondary { background: rgba(255,255,255,.035); }
.button-disabled { cursor: not-allowed; color: #76899f !important; background: rgba(255,255,255,.05); box-shadow: none; }
.hero { padding: 92px 0 72px; }
.hero-grid { display: grid; grid-template-columns: minmax(0, 1.08fr) minmax(390px, .92fr); align-items: center; gap: 72px; }
.eyebrow, .section-kicker { color: #9df4df; font-size: 12px; font-weight: 750; letter-spacing: .13em; text-transform: uppercase; }
.eyebrow { display: inline-flex; align-items: center; gap: 9px; padding: 8px 12px; border: 1px solid rgba(84,224,189,.24); border-radius: 999px; background: rgba(84,224,189,.07); letter-spacing: .08em; }
.pulse { width: 7px; height: 7px; border-radius: 50%; background: var(--accent); box-shadow: 0 0 16px var(--accent); }
h1 { max-width: 760px; margin: 25px 0 22px; font-size: clamp(44px, 6.2vw, 74px); line-height: 1.03; letter-spacing: -.06em; }
.hero-lead { max-width: 680px; margin: 0; color: var(--muted); font-size: 17px; line-height: 1.85; }
.hero-actions, .guide-actions, .closing-actions { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 30px; }
.price-link { align-self: center; color: #a9bed8; font-size: 13px; text-decoration: none; }
.price-link:hover { color: var(--text); }
.registration-note { margin: 13px 0 0; color: #d7b777; font-size: 13px; }
.hero-points { display: flex; flex-wrap: wrap; gap: 18px; margin-top: 25px; color: #bccbde; font-size: 13px; }
.hero-points span::before { content: "✓"; color: var(--accent); margin-right: 6px; }
.catalog-panel { padding: 24px; border: 1px solid var(--line); border-radius: 22px; background: linear-gradient(180deg, rgba(17,39,64,.9), rgba(8,24,42,.94)); box-shadow: 0 30px 90px rgba(0,0,0,.28); }
.catalog-topline { display: flex; align-items: flex-start; justify-content: space-between; gap: 20px; padding-bottom: 20px; border-bottom: 1px solid var(--line); }
.catalog-topline div { display: grid; gap: 6px; }
.catalog-topline a { color: #9df4df; text-decoration: none; font-size: 13px; }
.catalog-label { color: var(--muted); font-size: 12px; letter-spacing: .08em; text-transform: uppercase; }
.catalog-topline strong { font-size: 20px; }
.catalog-list { display: grid; }
.catalog-row { display: grid; grid-template-columns: 44px 1fr auto; align-items: center; gap: 13px; padding: 17px 0; color: var(--text); text-decoration: none; border-bottom: 1px solid var(--line); }
.catalog-row:hover .model-summary strong { color: var(--accent); }
.model-orb { display: grid; place-items: center; width: 42px; height: 42px; border: 1px solid rgba(84,224,189,.22); border-radius: 12px; background: rgba(84,224,189,.08); color: #a8f9e7; font-size: 11px; font-weight: 800; letter-spacing: -.02em; }
.model-summary { display: grid; gap: 5px; min-width: 0; }
.model-summary strong { font-size: 14px; overflow-wrap: anywhere; }
.model-summary span, .model-price small, .catalog-footnote { color: var(--muted); font-size: 12px; }
.model-price { display: grid; gap: 5px; text-align: right; }
.model-price span { font-size: 13px; font-weight: 700; }
.catalog-footnote { margin: 16px 0 0; line-height: 1.6; }
.catalog-loading { display: grid; gap: 12px; padding-top: 18px; }
.catalog-loading span { height: 52px; border-radius: 12px; background: linear-gradient(90deg, rgba(255,255,255,.04), rgba(255,255,255,.09), rgba(255,255,255,.04)); background-size: 220% 100%; animation: shimmer 1.4s infinite; }
.catalog-empty { display: grid; gap: 8px; padding: 34px 0; color: var(--muted); text-align: center; }
.catalog-empty strong { color: var(--text); }
.catalog-empty button { border: 0; background: transparent; color: var(--accent); cursor: pointer; }
.trust-strip { border-block: 1px solid var(--line); background: rgba(255,255,255,.018); }
.trust-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 28px; padding: 28px 0; }
.trust-grid div { display: grid; gap: 7px; }
.trust-grid strong { font-size: 14px; }
.trust-grid span { color: var(--muted); font-size: 12px; line-height: 1.55; }
.section { padding: 86px 0; }
.section-heading { display: flex; align-items: flex-end; justify-content: space-between; gap: 30px; margin-bottom: 32px; }
.section-heading.compact { margin-bottom: 28px; }
.section-heading h2, .closing h2 { margin: 10px 0 0; font-size: clamp(30px, 4vw, 44px); line-height: 1.1; letter-spacing: -.045em; }
.section-heading p, .closing p { margin: 12px 0 0; color: var(--muted); line-height: 1.7; }
.steps { display: grid; grid-template-columns: repeat(4, 1fr); gap: 14px; }
.step { min-height: 190px; padding: 22px; border: 1px solid var(--line); border-radius: 16px; background: rgba(255,255,255,.025); }
.step > span { color: var(--accent); font: 700 12px/1 ui-monospace, monospace; }
.step h3 { margin: 30px 0 10px; font-size: 17px; }
.step p { margin: 0; color: var(--muted); font-size: 13px; line-height: 1.7; }
.closing { display: flex; align-items: center; justify-content: space-between; gap: 30px; margin-block: 20px 100px; padding: 38px; border: 1px solid var(--line); border-radius: 22px; background: linear-gradient(120deg, rgba(84,224,189,.11), rgba(118,168,255,.09)); }
.site-footer { border-top: 1px solid var(--line); color: #8295ad; }
.footer-inner { display: flex; align-items: center; justify-content: space-between; gap: 20px; padding: 28px 0; font-size: 12px; }
.footer-inner div { display: flex; flex-wrap: wrap; gap: 18px; }
.footer-inner a { color: #a9bed8; text-decoration: none; }
@keyframes shimmer { to { background-position: -120% 0; } }

@media (max-width: 900px) {
  .hero-grid { grid-template-columns: 1fr; gap: 42px; }
  .catalog-panel { max-width: 640px; }
  .trust-grid { grid-template-columns: repeat(2, 1fr); }
  .steps { grid-template-columns: repeat(2, 1fr); }
}

@media (max-width: 640px) {
  .shell { width: min(100% - 28px, 1180px); }
  .header-inner { height: 64px; gap: 12px; }
  .brand-mark { width: 30px; height: 30px; }
  .brand span { font-size: 16px; }
  .desktop-nav { display: none; }
  .header-actions { gap: 10px; }
  .header-actions .text-link, .registration-state { font-size: 12px; }
  .button-small { min-height: 36px; padding: 0 13px; }
  .hero { padding: 58px 0 48px; }
  h1 { margin-top: 20px; font-size: clamp(38px, 12.2vw, 56px); }
  .hero-lead { font-size: 15px; line-height: 1.78; }
  .hero-actions .button { flex: 1 1 130px; }
  .price-link { flex-basis: 100%; }
  .hero-points { gap: 10px 15px; }
  .catalog-panel { padding: 18px; border-radius: 18px; }
  .catalog-row { grid-template-columns: 40px 1fr; }
  .model-price { grid-column: 2; display: flex; justify-content: space-between; text-align: left; }
  .trust-grid { grid-template-columns: 1fr; gap: 17px; padding: 24px 0; }
  .section { padding: 62px 0; }
  .section-heading { align-items: flex-start; flex-direction: column; gap: 10px; }
  .section-heading .text-link { align-self: flex-start; }
  .steps { grid-template-columns: 1fr; }
  .step { min-height: 0; }
  .closing { align-items: flex-start; flex-direction: column; margin-bottom: 70px; padding: 24px; }
  .closing-actions, .guide-actions { width: 100%; }
  .closing-actions .button, .guide-actions .button { flex: 1 1 140px; }
  .footer-inner { align-items: flex-start; flex-direction: column; padding: 24px 0; }
}
</style>
