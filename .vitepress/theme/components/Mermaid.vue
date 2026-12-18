<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useData } from 'vitepress'

const props = defineProps<{
  graph: string
  id: string
}>()

const { isDark } = useData()
const root = ref<HTMLElement | null>(null)
const svg = ref('')
const failed = ref(false)
const scrollable = ref(false)

const source = computed(() => {
  try {
    return decodeURIComponent(props.graph)
  } catch {
    return props.graph
  }
})

const lightThemeVariables = {
  background: '#ffffff',
  mainBkg: '#eef4fa',
  primaryColor: '#eef4fa',
  primaryTextColor: '#1f2937',
  primaryBorderColor: '#336791',
  secondaryColor: '#f8fafc',
  secondaryTextColor: '#1f2937',
  secondaryBorderColor: '#94a3b8',
  tertiaryColor: '#ffffff',
  tertiaryTextColor: '#1f2937',
  tertiaryBorderColor: '#cbd5e1',
  textColor: '#334155',
  lineColor: '#475569',
  clusterBkg: '#f8fafc',
  clusterBorder: '#cbd5e1',
  edgeLabelBackground: '#ffffff',
  actorBkg: '#eef4fa',
  actorBorder: '#336791',
  actorTextColor: '#1f2937',
  actorLineColor: '#64748b',
  signalColor: '#334155',
  signalTextColor: '#1f2937',
  labelBoxBkgColor: '#eef4fa',
  labelBoxBorderColor: '#336791',
  labelTextColor: '#1f2937',
  noteBkgColor: '#fff7d6',
  noteBorderColor: '#d4b15f',
  noteTextColor: '#4b3a12'
}

const darkThemeVariables = {
  background: '#1b1b1f',
  mainBkg: '#273244',
  primaryColor: '#273244',
  primaryTextColor: '#f5f7fa',
  primaryBorderColor: '#7fb2d6',
  secondaryColor: '#334155',
  secondaryTextColor: '#f5f7fa',
  secondaryBorderColor: '#7fb2d6',
  tertiaryColor: '#1f2937',
  tertiaryTextColor: '#e5e7eb',
  tertiaryBorderColor: '#64748b',
  textColor: '#e8edf3',
  lineColor: '#94a3b8',
  clusterBkg: '#222831',
  clusterBorder: '#64748b',
  edgeLabelBackground: '#1b1b1f',
  actorBkg: '#273244',
  actorBorder: '#7fb2d6',
  actorTextColor: '#f5f7fa',
  actorLineColor: '#94a3b8',
  signalColor: '#e2e8f0',
  signalTextColor: '#f5f7fa',
  labelBoxBkgColor: '#273244',
  labelBoxBorderColor: '#7fb2d6',
  labelTextColor: '#f5f7fa',
  noteBkgColor: '#3b3322',
  noteBorderColor: '#b08a4a',
  noteTextColor: '#f8f0d8'
}

let renderCounter = 0

const updateScrollable = (): void => {
  const el = root.value
  scrollable.value = !!el && el.scrollWidth > el.clientWidth + 8
}

const draw = async (): Promise<void> => {
  try {
    const { default: mermaid } = await import('mermaid')
    const dark = isDark.value
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: 'strict',
      theme: 'base',
      htmlLabels: false,
      darkMode: dark,
      fontFamily:
        'ui-sans-serif, system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif',
      themeVariables: {
        ...(dark ? darkThemeVariables : lightThemeVariables),
        fontSize: '15px'
      },
      flowchart: {
        useMaxWidth: false,
        curve: 'basis',
        padding: 14,
        nodeSpacing: 36,
        rankSpacing: 48
      },
      sequence: {
        useMaxWidth: false,
        actorMargin: 48,
        messageMargin: 34,
        boxMargin: 10
      },
      er: { useMaxWidth: false },
      state: { useMaxWidth: false },
      mindmap: { useMaxWidth: false, padding: 12 }
    })
    const result = await mermaid.render(`mermaid-${props.id}-${renderCounter++}`, source.value)
    svg.value = result.svg
    failed.value = false
    await nextTick()
    updateScrollable()
  } catch (error) {
    failed.value = true
    console.error('[mermaid] 渲染失败', props.id, error)
  }
}

onMounted(() => {
  void draw()
  window.addEventListener('resize', updateScrollable)
})

onBeforeUnmount(() => {
  window.removeEventListener('resize', updateScrollable)
})

watch(isDark, () => {
  if (svg.value || failed.value) {
    void draw()
  }
})
</script>

<template>
  <div class="mermaid-block">
    <div v-if="scrollable" class="mermaid-hint">← 左右滚动可查看完整图表 →</div>
    <div ref="root" class="mermaid-diagram" role="img" aria-label="Mermaid 图表">
      <div v-if="svg" class="mermaid-svg" v-html="svg" />
      <pre v-else-if="failed" class="mermaid-fallback">{{ source }}</pre>
      <div v-else class="mermaid-loading">图表加载中…</div>
    </div>
  </div>
</template>
