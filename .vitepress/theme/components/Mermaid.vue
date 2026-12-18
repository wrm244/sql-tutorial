<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useData } from 'vitepress'

const props = defineProps<{
  graph: string
  id: string
}>()

const { isDark } = useData()
const root = ref<HTMLElement | null>(null)
const svg = ref('')
const failed = ref(false)
const source = computed(() => {
  try {
    return decodeURIComponent(props.graph)
  } catch {
    return props.graph
  }
})

let observer: IntersectionObserver | null = null
let renderCounter = 0

const draw = async (): Promise<void> => {
  try {
    const { default: mermaid } = await import('mermaid')
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: 'strict',
      theme: isDark.value ? 'dark' : 'default',
      fontFamily: 'inherit'
    })
    const result = await mermaid.render(`mermaid-${props.id}-${renderCounter++}`, source.value)
    svg.value = result.svg
    failed.value = false
  } catch (error) {
    failed.value = true
    console.error('[mermaid] 渲染失败', props.id, error)
  }
}

onMounted(() => {
  if (!root.value) return
  if (typeof IntersectionObserver === 'undefined') {
    void draw()
    return
  }
  observer = new IntersectionObserver(
    (entries) => {
      if (entries.some((entry) => entry.isIntersecting)) {
        observer?.disconnect()
        observer = null
        void draw()
      }
    },
    { rootMargin: '300px 0px' }
  )
  observer.observe(root.value)
})

onBeforeUnmount(() => {
  observer?.disconnect()
  observer = null
})

watch(isDark, () => {
  if (svg.value || failed.value) {
    void draw()
  }
})
</script>

<template>
  <div ref="root" class="mermaid-diagram" role="img" aria-label="Mermaid 图表">
    <div v-if="svg" class="mermaid-svg" v-html="svg" />
    <pre v-else-if="failed" class="mermaid-fallback">{{ source }}</pre>
    <div v-else class="mermaid-loading">图表加载中…</div>
  </div>
</template>
