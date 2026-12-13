<template>
  <AppLayout>
    <div class="min-h-screen bg-gray-50 dark:bg-dark-900">
      <div class="border-b bg-white dark:bg-dark-800">
        <div class="mx-auto flex max-w-7xl gap-1 overflow-x-auto px-4 py-3">
          <button
            v-for="p in platforms"
            :key="p"
            type="button"
            :class="[
              'flex items-center gap-2 whitespace-nowrap rounded-lg px-4 py-2 text-sm font-medium transition',
              selectedPlatform === p
                ? 'bg-primary-50 text-primary-700 ring-1 ring-primary-200 dark:bg-primary-900/30 dark:text-primary-300'
                : 'text-gray-600 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-dark-700'
            ]"
            @click="selectedPlatform = p"
          >
            <div class="flex items-center gap-2">
              <ModelIcon
                v-if="getModelIconModel(platformLabel(p))"
                :model="getModelIconModel(platformLabel(p)) || ''"
                size="20px"
                class="inline-flex items-center justify-center"
              />
              <span>{{ platformLabel(p) }}</span>
            </div>
          </button>
        </div>
      </div>

      <div class="mx-auto max-w-7xl px-4 py-4">
        <div class="rounded-xl border bg-white px-5 py-3 text-sm dark:bg-dark-800">
          <span class="font-medium">计价规则</span>
          <span class="ml-2 text-gray-500">
            <template v-if="isDeepSeek">
              DeepSeek 站内实付 = 计费基准价 × 分组倍率
            </template>
            <template v-else>
              官方参考价 = 上游美元价 × 7；站内实付 = 上游美元价 × 分组倍率（余额 1 元按 1 美元计）
            </template>
          </span>
        </div>
      </div>

      <div class="mx-auto flex max-w-7xl flex-col gap-3 px-4 pb-4 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h2 class="text-lg font-semibold">价格列表</h2>
          <p class="text-sm text-gray-500">选择分组后，直接查看每个模型的人民币价格。</p>
        </div>
        <div class="flex w-fit rounded-lg border p-1">
          <button
            type="button"
            :class="['rounded-md px-4 py-1.5 text-sm', priceMode === 'group' ? 'bg-primary-600 text-white' : '']"
            @click="priceMode = 'group'"
          >
            分组价格
          </button>
          <button
            type="button"
            :class="['rounded-md px-4 py-1.5 text-sm', priceMode === 'official' ? 'bg-primary-600 text-white' : '']"
            @click="priceMode = 'official'"
          >
            {{ isDeepSeek ? '计费基准' : '官方价格' }}
          </button>
        </div>
      </div>

      <div class="mx-auto max-w-7xl px-4 pb-6">
        <div v-if="loading" class="rounded-xl border bg-white px-5 py-12 text-center text-sm text-gray-500 dark:bg-dark-800">
          正在读取模型价格…
        </div>
        <div v-else-if="loadFailed" class="rounded-xl border border-red-200 bg-red-50 px-5 py-8 text-center text-sm text-red-600 dark:border-red-500/30 dark:bg-red-500/10 dark:text-red-300">
          模型价格暂时无法读取，请稍后重试。
        </div>
        <div v-else class="grid grid-cols-1 gap-4 md:grid-cols-2 lg:grid-cols-3">
          <div
            v-for="g in filteredGroups"
            :key="g.id"
            :class="[
              'cursor-pointer rounded-2xl border p-4 transition',
              selectedGroupId === g.id
                ? 'border-primary-500 ring-2 ring-primary-200 dark:ring-primary-800'
                : 'border-gray-200 hover:border-gray-300 dark:border-dark-700'
            ]"
            @click="selectedGroupId = g.id"
          >
            <div class="flex items-start justify-between gap-3">
              <div>
                <div class="font-semibold">{{ g.name }}</div>
                <div class="mt-1 text-xs text-gray-500">
                  {{ effectiveRate(g).toFixed(2) }}x 倍率 · 约 {{ (effectiveRate(g) * 10).toFixed(1) }} 折 · 节省
                  {{ ((1 - effectiveRate(g)) * 100).toFixed(1) }}%
                </div>
              </div>
              <span class="shrink-0 rounded-full bg-orange-100 px-2 py-0.5 text-xs font-medium text-orange-700">
                {{ (effectiveRate(g) * 10).toFixed(1) }} 折
              </span>
            </div>
          </div>
        </div>
      </div>

      <div v-if="currentGroup" class="mx-auto max-w-7xl px-4 pb-4">
        <div class="rounded-xl border bg-amber-50 px-5 py-3 text-sm dark:bg-amber-900/20">
          <span class="font-medium">分组介绍：</span>
          {{ currentGroup.description || '暂无介绍' }}
        </div>
      </div>

      <div class="mx-auto max-w-7xl px-4 pb-12">
        <div class="overflow-x-auto rounded-xl border bg-white dark:bg-dark-800">
          <table class="w-full min-w-[760px] text-sm">
            <thead class="bg-gray-50 text-left text-xs text-gray-500 dark:bg-dark-700">
              <tr>
                <th class="px-4 py-3">模型 ID</th>
                <th class="px-4 py-3">输入价格</th>
                <th class="px-4 py-3">输出价格</th>
                <th class="px-4 py-3">缓存读取</th>
                <th class="px-4 py-3">节省幅度</th>
              </tr>
            </thead>
            <tbody>
              <tr v-for="m in currentModels" :key="m.name" class="border-t border-gray-100 dark:border-dark-700">
                <td class="px-4 py-3 font-medium">{{ m.name }}</td>
                <td class="px-4 py-3">
                  <div class="font-semibold text-primary-600">¥{{ formatPrice(m, 'input') }} / 1M</div>
                  <div class="text-xs text-gray-400">官方 ¥{{ formatOfficial(m, 'input') }}</div>
                </td>
                <td class="px-4 py-3">
                  <div class="font-semibold text-primary-600">¥{{ formatPrice(m, 'output') }} / 1M</div>
                  <div class="text-xs text-gray-400">官方 ¥{{ formatOfficial(m, 'output') }}</div>
                </td>
                <td class="px-4 py-3">
                  <div class="font-semibold">¥{{ formatPrice(m, 'cache') }} / 1M</div>
                  <div class="text-xs text-gray-400">官方 ¥{{ formatOfficial(m, 'cache') }}</div>
                </td>
                <td v-if="currentGroup" class="px-4 py-3">
                  <span class="rounded-full bg-green-100 px-2 py-1 text-xs text-green-700">
                    省 {{ ((1 - effectiveRate(currentGroup)) * 100).toFixed(1) }}%
                  </span>
                </td>
                <td v-else class="px-4 py-3 text-gray-400">—</td>
              </tr>
              <tr v-if="currentModels.length === 0">
                <td colspan="5" class="px-4 py-10 text-center text-gray-500">当前分组暂无可用模型</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
  </AppLayout>
</template>

<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue'
import AppLayout from '@/components/layout/AppLayout.vue'
import ModelIcon from '@/components/common/ModelIcon.vue'
import { getModelPlaza, type ModelPlazaGroup, type PlazaModel } from '@/api/modelPlaza'

const EXCHANGE = 7

const platformNameMap: Record<string, string> = {
  openai: 'ChatGPT',
  anthropic: 'Claude',
  grok: 'Grok',
  deepseek: 'DeepSeek',
  gemini: 'Gemini',
  zhipu: '智谱GLM'
}

const modelIconRules = [
  { keywords: ['chatgpt', 'openai', 'gpt'], model: 'gpt' },
  { keywords: ['claude'], model: 'claude' },
  { keywords: ['grok'], model: 'grok' },
  { keywords: ['deepseek'], model: 'deepseek' },
  { keywords: ['gemini'], model: 'gemini' },
  { keywords: ['智谱', 'glm', 'zhipu'], model: 'glm' },
  { keywords: ['千问', 'qwen', '通义'], model: 'qwen' },
  { keywords: ['kimi', 'moonshot'], model: 'moonshot' },
  { keywords: ['豆包', 'doubao'], model: 'doubao' },
  { keywords: ['香蕉', 'banana'], model: 'banana' }
]

const groups = ref<ModelPlazaGroup[]>([])
const selectedPlatform = ref('')
const selectedGroupId = ref<number | null>(null)
const priceMode = ref<'group' | 'official'>('group')
const isDeepSeek = computed(() => selectedPlatform.value === 'deepseek')
const loading = ref(true)
const loadFailed = ref(false)

function platformLabel(platform: string) {
  return platformNameMap[platform] || platform
}

function getModelIconModel(name: string) {
  const lower = name.trim().toLowerCase()
  return modelIconRules.find(rule =>
    rule.keywords.some(keyword => lower.includes(keyword))
  )?.model ?? null
}

function effectiveRate(group: ModelPlazaGroup) {
  return group.user_rate_multiplier ?? group.rate_multiplier
}

const platforms = computed(() => {
  const values = new Set(groups.value.map(group => group.platform).filter(Boolean))
  const preferred = ['openai', 'anthropic', 'grok', 'deepseek', 'gemini', 'zhipu']
  const ordered = preferred.filter(platform => values.has(platform))
  const rest = [...values].filter(platform => !preferred.includes(platform)).sort()
  return [...ordered, ...rest]
})

const filteredGroups = computed(() =>
  groups.value.filter(group => group.platform === selectedPlatform.value)
)

const currentGroup = computed(() =>
  groups.value.find(group => group.id === selectedGroupId.value) ?? filteredGroups.value[0]
)

const currentModels = computed(() => currentGroup.value?.models ?? [])

function usdToRmbPerMillion(usdPerToken: number | null | undefined) {
  if (usdPerToken == null) return '—'
  return (usdPerToken * 1_000_000 * EXCHANGE).toFixed(2)
}

function formatPrice(model: PlazaModel, kind: 'input' | 'output' | 'cache') {
  if (priceMode.value === 'official') return formatOfficial(model, kind)

  // The backend pricing endpoint returns the final quote after grouping and
  // user-specific multipliers, so applying the rate again here would be wrong.
  const pricing = model.pricing
  const value =
    kind === 'input'
      ? pricing?.input_price
      : kind === 'output'
        ? pricing?.output_price
        : pricing?.cache_read_price
  return usdToRmbPerMillion(value)
}

function formatOfficial(model: PlazaModel, kind: 'input' | 'output' | 'cache') {
  const pricing = model.official_pricing
  const value =
    kind === 'input'
      ? pricing?.input_price
      : kind === 'output'
        ? pricing?.output_price
        : pricing?.cache_read_price
  return usdToRmbPerMillion(value)
}

watch(platforms, list => {
  if (list.length > 0 && !list.includes(selectedPlatform.value)) {
    selectedPlatform.value = list[0]
  }
}, { immediate: true })

watch(filteredGroups, list => {
  if (list.length > 0 && !list.some(group => group.id === selectedGroupId.value)) {
    selectedGroupId.value = list[0].id
  }
})

onMounted(async () => {
  loading.value = true
  loadFailed.value = false
  try {
    const response = await getModelPlaza()
    groups.value = response.groups ?? []
  } catch (error) {
    console.error('Failed to load model plaza', error)
    loadFailed.value = true
  } finally {
    loading.value = false
  }
})
</script>
