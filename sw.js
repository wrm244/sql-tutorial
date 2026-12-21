/* eslint-disable no-restricted-globals */
/**
 * SQL 50 · 通关自习室 Service Worker
 * 由 scripts/build-pwa.mjs 在构建后生成 dist/sw.js（版本号由全部构建产物哈希得出）。
 *
 * 策略：
 * - 安装时预缓存核心页面、核心脚本/样式、图标与搜索索引；
 * - 页面导航：缓存优先，未命中走网络并回填缓存；断网时回退 offline.html；
 * - 同源静态资源：缓存优先，未命中走网络并回填缓存；
 * - 全站离线包：由用户在学习台主动触发，逐日下载并缓存全部 50 天内容；
 * - 新版本不自动接管页面，由页面弹出更新条，用户点击后 skipWaiting 再刷新。
 */

const VERSION = "4246d46c1e3d"
const PRECACHE = ["","404.html","access/route-map.json","assets/404.html-C5xe83ck.js","assets/access-core-tkbuVpeS.js","assets/app-D7MU4Ztv.js","assets/cheatsheet-kzU_2aLx.js","assets/D001-CRRfPa97.js","assets/D002-9YkVs06b.js","assets/D003-DeuLAsxm.js","assets/D004-crjl83LR.js","assets/D005-Cmr6CNst.js","assets/D006-Dupx8R-E.js","assets/D007-Bp0UN8h9.js","assets/D008-DcNHJKxe.js","assets/D009-DJquybYo.js","assets/D010-CsVNpluZ.js","assets/D011-DKFIkNd7.js","assets/D012-BBBamQHD.js","assets/D013-Kc3K6Uo4.js","assets/D014-C7ZKenNe.js","assets/D015-C8XfXWo0.js","assets/D016-CoPtyegg.js","assets/D017-DjMBsRGR.js","assets/D018-K8fzAy0b.js","assets/D019-Om4kr7g6.js","assets/D020-DrVniI4r.js","assets/D021-B-X6oi3R.js","assets/D022-uA9nI-Hb.js","assets/D023-CukAACEX.js","assets/D024-kn1A6-_J.js","assets/D025-JuH51txi.js","assets/D026-D9mCgaD0.js","assets/D027-C0C0nywX.js","assets/D028-CBG2cgfR.js","assets/D029-BmRjTxTM.js","assets/D030-C28RHmBX.js","assets/D031-iPgjor__.js","assets/D032-DeWrMGwU.js","assets/D033-BeS9XEIg.js","assets/D034-BJSztIdt.js","assets/D035-SOyEK_Rm.js","assets/D036-Dy6Cv0cP.js","assets/D037-s4naogNH.js","assets/D038-CfVkDYrO.js","assets/D039-Bwms6ai1.js","assets/D040-DMPpOEMj.js","assets/D041-Cc_mqNot.js","assets/D042-eQ9aDoqh.js","assets/D043-B04Mm0xo.js","assets/D044-BervMHzy.js","assets/D045-cLHrv7ih.js","assets/D046-CyXt4_VX.js","assets/D047-CRzh59nF.js","assets/D048--D9lmVda.js","assets/D049-C4jWYMSE.js","assets/D050-DYN7OsAT.js","assets/docs-DoWjH2pm.js","assets/guide-DYgWjz8W.js","assets/map-DJbMJV9l.js","assets/plan-DafUfM_A.js","assets/plugin-vue_export-helper-BDNMzG2s.js","assets/rolldown-runtime-BLXQ4ufn.js","assets/style-BCOOBZiy.css","assets/wrong-DaX1WofO.js","cheatsheet.html","favicon.svg","guide.html","index.html","manifest.webmanifest","map.html","offline.html","plan.html","pwa/apple-touch-icon.png","pwa/icon-192.png","pwa/icon-512.png","pwa/icon-maskable-512.png","search-index.json","wrong.html"]
const OFFLINE_PACK = [["404.html",13083],["access/route-map.json",1501],["assets/404.html-C5xe83ck.js",396],["assets/access-core-tkbuVpeS.js",43954],["assets/app-D7MU4Ztv.js",559299],["assets/cheatsheet-kzU_2aLx.js",86842],["assets/D001-CRRfPa97.js",63287],["assets/D002-9YkVs06b.js",96778],["assets/D003-DeuLAsxm.js",59202],["assets/D004-crjl83LR.js",49786],["assets/D005-Cmr6CNst.js",75812],["assets/D006-Dupx8R-E.js",492],["assets/D007-Bp0UN8h9.js",492],["assets/D008-DcNHJKxe.js",516],["assets/D009-DJquybYo.js",502],["assets/D010-CsVNpluZ.js",476],["assets/D011-DKFIkNd7.js",478],["assets/D012-BBBamQHD.js",486],["assets/D013-Kc3K6Uo4.js",482],["assets/D014-C7ZKenNe.js",492],["assets/D015-C8XfXWo0.js",466],["assets/D016-CoPtyegg.js",484],["assets/D017-DjMBsRGR.js",492],["assets/D018-K8fzAy0b.js",480],["assets/D019-Om4kr7g6.js",482],["assets/D020-DrVniI4r.js",486],["assets/D021-B-X6oi3R.js",494],["assets/D022-uA9nI-Hb.js",472],["assets/D023-CukAACEX.js",498],["assets/D024-kn1A6-_J.js",498],["assets/D025-JuH51txi.js",486],["assets/D026-D9mCgaD0.js",524],["assets/D027-C0C0nywX.js",492],["assets/D028-CBG2cgfR.js",498],["assets/D029-BmRjTxTM.js",488],["assets/D030-C28RHmBX.js",502],["assets/D031-iPgjor__.js",488],["assets/D032-DeWrMGwU.js",500],["assets/D033-BeS9XEIg.js",488],["assets/D034-BJSztIdt.js",504],["assets/D035-SOyEK_Rm.js",516],["assets/D036-Dy6Cv0cP.js",490],["assets/D037-s4naogNH.js",504],["assets/D038-CfVkDYrO.js",492],["assets/D039-Bwms6ai1.js",486],["assets/D040-DMPpOEMj.js",518],["assets/D041-Cc_mqNot.js",510],["assets/D042-eQ9aDoqh.js",524],["assets/D043-B04Mm0xo.js",484],["assets/D044-BervMHzy.js",502],["assets/D045-cLHrv7ih.js",504],["assets/D046-CyXt4_VX.js",492],["assets/D047-CRzh59nF.js",528],["assets/D048--D9lmVda.js",530],["assets/D049-C4jWYMSE.js",460],["assets/D050-DYN7OsAT.js",498],["assets/docs-DoWjH2pm.js",352],["assets/guide-DYgWjz8W.js",26394],["assets/map-DJbMJV9l.js",20574],["assets/plan-DafUfM_A.js",366],["assets/plugin-vue_export-helper-BDNMzG2s.js",84],["assets/rolldown-runtime-BLXQ4ufn.js",779],["assets/style-BCOOBZiy.css",133828],["assets/wrong-DaX1WofO.js",363],["cheatsheet.html",99150],["favicon.svg",883],["guide.html",38191],["index.html",12651],["manifest.webmanifest",1927],["map.html",32423],["offline.html",6655],["plan.html",109417],["pwa/apple-touch-icon.png",5427],["pwa/icon-192.png",5699],["pwa/icon-512.png",16107],["pwa/icon-maskable-512.png",12057],["search-index.json",21806],["wrong.html",12898],["days/D001.html",116666],["quiz/D001.json",2549],["days/D002.html",150718],["quiz/D002.json",2886],["days/D003.html",113201],["quiz/D003.json",2178],["days/D004.html",103748],["quiz/D004.json",2294],["days/D005.html",129756],["quiz/D005.json",2384],["days/D006.html",58673],["days/D007.html",58686],["days/D008.html",58703],["days/D009.html",58649],["days/D010.html",58691],["days/D011.html",58684],["days/D012.html",58652],["days/D013.html",58700],["days/D014.html",58656],["days/D015.html",58685],["days/D016.html",58655],["days/D017.html",58691],["days/D018.html",58645],["days/D019.html",58692],["days/D020.html",58701],["days/D021.html",58661],["days/D022.html",58703],["days/D023.html",58718],["days/D024.html",58686],["days/D025.html",58732],["days/D026.html",58761],["days/D027.html",58712],["days/D028.html",58736],["days/D029.html",58715],["days/D030.html",58717],["days/D031.html",58713],["days/D032.html",58712],["days/D033.html",58713],["days/D034.html",58729],["days/D035.html",58731],["days/D036.html",58718],["days/D037.html",58710],["days/D038.html",58702],["days/D039.html",58705],["days/D040.html",58730],["days/D041.html",58752],["days/D042.html",58742],["days/D043.html",58730],["days/D044.html",58729],["days/D045.html",58685],["days/D046.html",58692],["days/D047.html",58769],["days/D048.html",58754],["days/D049.html",58664],["days/D050.html",58731],["access/codes.json",642],["access/days/D006.json",16194],["access/days/D007.json",20110],["access/days/D008.json",18106],["access/days/D009.json",15658],["access/days/D010.json",13806],["access/days/D011.json",17178],["access/days/D012.json",24850],["access/days/D013.json",21382],["access/days/D014.json",18130],["access/days/D015.json",17334],["access/days/D016.json",14450],["access/days/D017.json",22026],["access/days/D018.json",21270],["access/days/D019.json",20106],["access/days/D020.json",23998],["access/days/D021.json",29570],["access/days/D022.json",22026],["access/days/D023.json",18102],["access/days/D024.json",35962],["access/days/D025.json",43278],["access/days/D026.json",23770],["access/days/D027.json",20490],["access/days/D028.json",32278],["access/days/D029.json",27330],["access/days/D030.json",36078],["access/days/D031.json",22986],["access/days/D032.json",25306],["access/days/D033.json",27486],["access/days/D034.json",29690],["access/days/D035.json",32662],["access/days/D036.json",27266],["access/days/D037.json",25938],["access/days/D038.json",33866],["access/days/D039.json",29442],["access/days/D040.json",34138],["access/days/D041.json",32062],["access/days/D042.json",28226],["access/days/D043.json",31350],["access/days/D044.json",51782],["access/days/D045.json",29938],["access/days/D046.json",41518],["access/days/D047.json",32878],["access/days/D048.json",35090],["access/days/D049.json",49046],["access/days/D050.json",41726],["access/search.json",56422],["assets/abnfDiagram-VCTEODGH-B0hspiOe.js",1827],["assets/architecture-7GRP2DOG-jE6ToXav.js",116],["assets/architectureDiagram-5GKGNRK7-BOZbvfWN.js",148660],["assets/blockDiagram-I7D4REHJ-CXO4DZLH.js",40423],["assets/c4Diagram-7LVT6UL2-Br5h_20M.js",64553],["assets/channel-B17oll49.js",114],["assets/chunk-2Q5K7J3B-C1jixKkw.js",191],["assets/chunk-4HAMMTFA-ClqcbxzP.js",104841],["assets/chunk-5VM5RSS4-ZNzvKenW.js",362],["assets/chunk-75Z2AOVW-_PvTuRqE.js",15370],["assets/chunk-DU6HZSFF-CdGnRGsf.js",239150],["assets/chunk-F27PBJKO-z7mctcEj.js",1981],["assets/chunk-FOHPRMQF-BugxhTSC.js",659841],["assets/chunk-GMAD6QVW-C6xBcZch.js",51180],["assets/chunk-GVQU2GXP-BRd9nIB5.js",1418],["assets/chunk-IMKFNOWR-A2OxsS6L.js",37442],["assets/chunk-JWPE2WC7-DVXcaiue.js",223],["assets/chunk-L3NEJ4N5-BvNPlJIR.js",9680],["assets/chunk-OSK3NFVY-BWL0Reh4.js",36450],["assets/chunk-P2QGCYS3-xSme8ZHl.js",1947],["assets/chunk-POPQ4Y6H-CXot0ybb.js",578],["assets/chunk-PWAF6VOD-D1-zI5Sb.js",5820],["assets/chunk-SHT3W25Y-r7t1BxIZ.js",60720],["assets/chunk-SVP7TREG-CIGqbrFv.js",15647],["assets/chunk-TICWLB2K-BJouwLgZ.js",48641],["assets/chunk-XXDRQBXY-BMXy6rCH.js",266],["assets/chunk-Y2CYZVJY-DsF7k-Jl.js",155],["assets/classDiagram-ZZMXUADV-BBBxSQIk.js",760],["assets/classDiagram-v2-VYDZK3BY-NMeZQNy2.js",760],["assets/cose-bilkent-JH36ORCC-BhwPM_Lv.js",81169],["assets/cynefin-OW5HDTMX-ClSbT-kc.js",111],["assets/cynefinDiagram-5FMLGOSQ-BEOaSG7X.js",9952],["assets/cytoscape.esm-2aGSOiny.js",440913],["assets/d3-scale-Cx7OROvj.js",40320],["assets/d3-selection-CHKBxp-a.js",20680],["assets/dagre-C9wE1Guq.js",36404],["assets/dagre-GXQ25YYZ-CEdIWZJ7.js",11011],["assets/diagram-S7CK7UJ4-DysETqN9.js",8090],["assets/diagram-UQ7AKVKN-CWLOZmw4.js",6083],["assets/diagram-VSXAHHWV-Bgr4NE2D.js",10655],["assets/diagram-VX7I27RA-Cj0Zd9-4.js",16067],["assets/diagram-Z3DM3KII-wDv5kLhx.js",4289],["assets/dist-D2jLtwDt.js",25571],["assets/ebnfDiagram-PWID7BFC-e3-T7A7F.js",2078],["assets/erDiagram-RLTQ6QDP-BpWQ1qFc.js",30508],["assets/eventmodeling-NTZA5JFV-0NlWHstN.js",117],["assets/flowDiagram-HODETNUW-HhtZTFjN.js",532],["assets/ganttDiagram-EL5Y4UJY-DgPIZ_d7.js",52211],["assets/gitGraph-4MIJSDKK-BLIsMzNZ.js",112],["assets/gitGraphDiagram-WWUBYQGX-B0nmNctf.js",28973],["assets/graphlib-Coolbgrx.js",23431],["assets/info-A6RAGUB7-Dk5tIHYe.js",108],["assets/infoDiagram-27XIBGKW-BEez-foo.js",660],["assets/ishikawaDiagram-5VMMS53U-DfrAxguh.js",17257],["assets/journeyDiagram-3NMN7TZE-392FOAtJ.js",23112],["assets/kanban-definition-UXKFOSKX-Cth3MPDp.js",19943],["assets/katex-DUVoET75.js",260381],["assets/mermaid-parser.core-DwNbFFVL.js",16554],["assets/mermaid.core-BQLvGdh4.js",94225],["assets/mindmap-definition-YA3MSWOX-B8ATgu-h.js",23092],["assets/packet-AYTQ26CC-l9uk6Pqh.js",110],["assets/pegDiagram-XKGWAZYB-zbhoTmNt.js",2025],["assets/pie-WAS4IAKB-CygdjUuP.js",107],["assets/pieDiagram-E7YTZNPT-DClGknmC.js",5004],["assets/quadrantDiagram-AXDQQJYC-D6etjXYA.js",33473],["assets/radar-RG4KPBEZ-BoXFAFKT.js",109],["assets/railroad-74A4TZTK-C5r2LCi9.js",112],["assets/railroad-abnf-HS5TGJTU-B47ucIit.js",116],["assets/railroad-ebnf-LZEXJU2U-Do_rNvRE.js",116],["assets/railroad-peg-WCYAUIDC-C9tm0DZ2.js",115],["assets/railroadDiagram-O6MQD6OU-DmbMUPiQ.js",1678],["assets/requirementDiagram-BXWQKSXE-Dl9jND4U.js",30950],["assets/rough.esm-SEV3r55Z.js",27087],["assets/sankeyDiagram-P5KCCOFB-DJt7cV-J.js",38714],["assets/sequenceDiagram-WJ2MYXX4-Bz3CihS0.js",115321],["assets/sizeCapture-INFHLROL-ujIxvcD9.js",869],["assets/stateDiagram-D77RDMKH-BXV5UJnj.js",10611],["assets/stateDiagram-v2-MP3YSRHH-CtqYJN1h.js",763],["assets/swimlanes-42K2YHIH-BGAynMtS.js",110981],["assets/swimlanesDiagram-VR7AAH4N-B0cqH0w7.js",796],["assets/timeline-definition-24CTP7MA-DaNkrA5q.js",30323],["assets/treeView-Q6P3EWNA-Dd2hV3WQ.js",112],["assets/treemap-WGGIJYW6-DFqLDlyO.js",111],["assets/vennDiagram-4TSXK5OY-CCI_B3kX.js",41086],["assets/wardley-WFR3VGLG-BFd-8qmB.js",111],["assets/wardleyDiagram-VM6X3IG4-nfLBzgOZ.js",25216],["assets/xychartDiagram-S5SC5T6Z-CKG70Wn9.js",42721]]

const CACHE_NAME = `sql50-${VERSION}`
const DAY_RE = /^days\/D\d{3}\.html$/
const ACCESS_MANIFEST_URL = abs('access/codes.json')
const scopeUrl = self.registration.scope
const abs = (p) => new URL(p, scopeUrl).href
const scopePath = new URL(scopeUrl).pathname
const swPath = new URL('sw.js', scopeUrl).pathname
const OFFLINE_URL = abs('offline.html')
const PRECACHE_URLS = PRECACHE.map(abs)
const PRECACHE_SET = new Set(PRECACHE_URLS)
const TOTAL_BYTES = OFFLINE_PACK.reduce((sum, entry) => sum + entry[1], 0)
const TOTAL_FILES = OFFLINE_PACK.length
const DAYS_TOTAL = OFFLINE_PACK.filter((entry) => DAY_RE.test(entry[0])).length

let packRunning = false
let packCancelled = false

/* ── 生命周期 ─────────────────────────────────────────────── */

self.addEventListener('install', (event) => {
  event.waitUntil(
    (async () => {
      const cache = await caches.open(CACHE_NAME)
      await cache.addAll(PRECACHE_URLS.map((url) => new Request(url, { cache: 'reload' })))
    })()
  )
})

self.addEventListener('activate', (event) => {
  event.waitUntil(
    (async () => {
      const keys = await caches.keys()
      await Promise.all(
        keys
          .filter((key) => key.startsWith('sql50-') && key !== CACHE_NAME)
          .map((key) => caches.delete(key))
      )
      await self.clients.claim()
    })()
  )
})

/* ── 请求拦截 ─────────────────────────────────────────────── */

self.addEventListener('fetch', (event) => {
  const request = event.request
  if (request.method !== 'GET') return

  const url = new URL(request.url)
  if (url.origin !== self.location.origin) return
  if (!url.pathname.startsWith(scopePath)) return
  if (url.pathname === swPath) return

  if (request.mode === 'navigate') {
    event.respondWith(handleNavigate(request))
    return
  }
  if (normalizeUrl(request.url) === ACCESS_MANIFEST_URL) {
    event.respondWith(handleAccessManifest(request))
    return
  }
  event.respondWith(handleAsset(request))
})

// 解锁清单始终网络优先：线上撤销某个解锁码后重新部署，已打开的设备也能立即感知。
async function handleAccessManifest(request) {
  const cache = await caches.open(CACHE_NAME)
  const key = normalizeUrl(request.url)
  try {
    const response = await fetch(
      new Request(key, { cache: 'no-store', credentials: 'same-origin' })
    )
    if (response && response.ok && response.status === 200 && response.type === 'basic') {
      cache.put(key, response.clone()).catch(() => {})
      return response
    }
    const cached = await cache.match(key)
    if (cached) return cached
    return response
  } catch (error) {
    const cached = await cache.match(key)
    if (cached) return cached
    return new Response('', { status: 504, statusText: 'Offline' })
  }
}

function normalizeUrl(href) {
  const url = new URL(href)
  url.hash = ''
  url.search = ''
  return url.href
}

async function handleNavigate(request) {
  const cache = await caches.open(CACHE_NAME)
  const key = normalizeUrl(request.url)
  const cached = await cache.match(key)
  if (cached) return cached

  try {
    const response = await fetch(request)
    if (response && response.ok && response.status === 200) {
      cache.put(key, response.clone()).catch(() => {})
    }
    return response
  } catch (error) {
    const fallback = await cache.match(OFFLINE_URL)
    if (fallback) return fallback
    return new Response(
      `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>离线中 · SQL 50</title><body style="margin:0;min-height:100vh;display:grid;place-items:center;background:#f1eef4;color:#211a2b;font-family:'PingFang SC','Microsoft YaHei',sans-serif"><main style="max-width:28rem;padding:2rem;background:#fdfcfe;border:1px solid #d3c9dd;border-top:3px solid #5f3b7a"><h1 style="margin:0 0 .6rem;font-size:1.4rem">这一页还没有离线保存</h1><p style="margin:0 0 1.2rem;line-height:1.8;color:#4a3e5b">当前离线，请先回到学习台阅读已缓存的内容。</p><a href="${scopeUrl}" style="color:#5f3b7a;font-weight:600">回到学习台</a></main></body></html>`,
      { status: 503, headers: { 'Content-Type': 'text/html; charset=utf-8' } }
    )
  }
}

async function handleAsset(request) {
  const cache = await caches.open(CACHE_NAME)
  const cached = await cache.match(request)
  const wantsFresh = request.cache === 'no-cache' || request.cache === 'reload'
  if (cached && !wantsFresh) return cached

  try {
    const response = await fetch(request)
    if (response && response.ok && response.status === 200 && response.type === 'basic') {
      cache.put(request, response.clone()).catch(() => {})
    }
    return response
  } catch (error) {
    if (cached) return cached
    return new Response('', { status: 504, statusText: 'Offline' })
  }
}

/* ── 状态 ─────────────────────────────────────────────────── */

async function getStatus() {
  const cache = await caches.open(CACHE_NAME)
  const keys = await cache.keys()
  const have = new Set(keys.map((request) => request.url))

  let coreReady = true
  for (const url of PRECACHE_URLS) {
    if (!have.has(url)) {
      coreReady = false
      break
    }
  }

  let filesCached = 0
  let cachedBytes = 0
  let daysCached = 0
  let coreCachedFiles = 0
  for (const entry of OFFLINE_PACK) {
    const [path, size] = entry
    if (have.has(abs(path))) {
      filesCached++
      cachedBytes += size
      if (DAY_RE.test(path)) daysCached++
      if (PRECACHE_SET.has(abs(path))) coreCachedFiles++
    }
  }

  return {
    type: 'PWA_STATUS',
    version: VERSION,
    coreReady,
    coreCount: PRECACHE.length,
    coreCachedFiles,
    totalBytes: TOTAL_BYTES,
    cachedBytes,
    filesTotal: TOTAL_FILES,
    filesCached,
    daysTotal: DAYS_TOTAL,
    daysCached,
    complete: filesCached >= TOTAL_FILES,
    packing: packRunning,
  }
}

async function broadcast(message) {
  const clients = await self.clients.matchAll({ includeUncontrolled: true, type: 'window' })
  for (const client of clients) {
    try {
      client.postMessage(message)
    } catch (error) {
      /* client may have gone away */
    }
  }
}

/* ── 全站离线包 ───────────────────────────────────────────── */

async function runOfflinePack() {
  if (packRunning) return
  packRunning = true
  packCancelled = false

  let failed = 0
  let filesCached = 0
  let cachedBytes = 0
  let daysCached = 0

  try {
    const cache = await caches.open(CACHE_NAME)
    const existing = new Set((await cache.keys()).map((request) => request.url))

    for (const entry of OFFLINE_PACK) {
      const [path, size] = entry
      if (existing.has(abs(path))) {
        filesCached++
        cachedBytes += size
        if (DAY_RE.test(path)) daysCached++
      }
    }

    let lastEmit = 0
    let emitChain = Promise.resolve()
    const emitProgress = (force = false) => {
      const now = Date.now()
      if (!force && now - lastEmit < 180) return emitChain
      lastEmit = now
      const snapshot = {
        type: 'OFFLINE_PROGRESS',
        cachedBytes,
        totalBytes: TOTAL_BYTES,
        filesCached,
        filesTotal: TOTAL_FILES,
        daysCached,
        daysTotal: DAYS_TOTAL,
        packing: true,
      }
      emitChain = emitChain.then(() => broadcast(snapshot)).catch(() => {})
      return emitChain
    }

    await emitProgress(true)

    let cursor = 0
    const worker = async () => {
      while (!packCancelled) {
        const index = cursor++
        if (index >= OFFLINE_PACK.length) return
        const [path, size] = OFFLINE_PACK[index]
        const url = abs(path)
        if (existing.has(url)) continue

        try {
          const response = await fetch(new Request(url, { cache: 'no-cache' }))
          if (response && response.ok && response.status === 200) {
            await cache.put(url, response)
            existing.add(url)
            filesCached++
            cachedBytes += size
            if (DAY_RE.test(path)) daysCached++
          } else {
            failed++
          }
        } catch (error) {
          failed++
        }
        emitProgress(false)
      }
    }

    const workerCount = Math.min(4, Math.max(1, OFFLINE_PACK.length))
    await Promise.all(Array.from({ length: workerCount }, () => worker()))
    await emitChain

    packRunning = false
    const status = await getStatus()
    await broadcast({
      type: 'OFFLINE_DONE',
      aborted: packCancelled && !status.complete,
      failed,
      status,
    })
  } catch (error) {
    packRunning = false
    failed = Math.max(1, failed)
    let status = null
    try {
      status = await getStatus()
    } catch (statusError) {
      /* ignore */
    }
    await broadcast({
      type: 'OFFLINE_DONE',
      aborted: false,
      failed,
      status,
      error: String(error),
    })
  } finally {
    packRunning = false
  }
}

async function clearOffline() {
  if (packRunning) {
    packCancelled = true
    const start = Date.now()
    while (packRunning && Date.now() - start < 15000) {
      await new Promise((resolve) => setTimeout(resolve, 100))
    }
  }

  const cache = await caches.open(CACHE_NAME)
  const keys = await cache.keys()
  let removed = 0
  for (const request of keys) {
    if (!PRECACHE_SET.has(request.url)) {
      try {
        if (await cache.delete(request)) removed++
      } catch (error) {
        /* ignore */
      }
    }
  }

  const status = await getStatus()
  await broadcast({ type: 'OFFLINE_CLEARED', removed, status })
}

/* ── 消息通道 ─────────────────────────────────────────────── */

self.addEventListener('message', (event) => {
  const data = event.data
  if (!data || typeof data !== 'object') return

  if (data.type === 'SKIP_WAITING') {
    self.skipWaiting()
    return
  }

  if (data.type === 'GET_STATUS') {
    const port = event.ports && event.ports[0]
    event.waitUntil(
      getStatus()
        .then((status) => {
          if (port) port.postMessage(status)
          else if (event.source) event.source.postMessage(status)
        })
        .catch(() => {
          if (port) {
            try {
              port.postMessage({ type: 'PWA_STATUS', error: true })
            } catch (error) {
              /* ignore */
            }
          }
        })
    )
    return
  }

  if (data.type === 'CACHE_OFFLINE_PACK') {
    event.waitUntil(runOfflinePack())
    return
  }

  if (data.type === 'CANCEL_OFFLINE_PACK') {
    if (packRunning) packCancelled = true
    return
  }

  if (data.type === 'CLEAR_OFFLINE') {
    event.waitUntil(clearOffline())
  }
})
