#!/usr/bin/env bash
umask 002

set -Eeuo pipefail
[[ "${ABX_DEBUG:-0}" = "1" ]] && set -x

# ---- корень/данные ----
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

# 1) Подхватить .env (если лежит рядом со скриптом)
if [[ -f "${ROOT_DIR}/.env" ]]; then
  set -a                 # auto-export
  # shellcheck disable=SC1090
  source "${ROOT_DIR}/.env"
  set +a
fi

DATA_DIR="${ROOT_DIR}/abx_data"
ABX_COLLECTION_DIR="${DATA_DIR}/abx"

# 2) Конфиг из ENV с безопасными дефолтами
BASE_DOMAIN="${BASE_DOMAIN:-revelation.direct}"
BASE_URL_RU="${BASE_URL_RU:-http://${BASE_DOMAIN}/ru/}"
BASE_URL_EN="${BASE_URL_EN:-http://${BASE_DOMAIN}/en/}"

CRAWL_DEPTH="${CRAWL_DEPTH:-4}"
CRAWL_MAX_PAGES="${CRAWL_MAX_PAGES:-500}"

ALLOW_DOMAINS="${ALLOW_DOMAINS:-${BASE_DOMAIN},www.${BASE_DOMAIN},fonts.googleapis.com,fonts.gstatic.com,cdn.jsdelivr.net,cdnjs.cloudflare.com,unpkg.com}"
EXCLUDE_DOMAINS="${EXCLUDE_DOMAINS:-google-analytics.com,www.google-analytics.com,googletagmanager.com,mc.yandex.ru,mc.yandex.com,metrika.yandex.ru,yandex.ru,connect.facebook.net,facebook.com,static.xx.fbcdn.net,doubleclick.net,googleadservices.com,stats.g.doubleclick.net,hotjar.com}"

REJECT_REGEX="${REJECT_REGEX:-([?&](utm_[^=&]*|fbclid|gclid|yclid|_openstat)=[^&]*)}"
ACCEPT_LANGUAGE="${ACCEPT_LANGUAGE:-ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7}"
USER_AGENT="${USER_AGENT:-Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36}"

COOKIES_FILE_HOST="${DATA_DIR}/cookies/${BASE_DOMAIN}.cookies.txt"
COOKIES_FILE_PLAY="/work/cookies/${BASE_DOMAIN}.cookies.txt"

# ---------------- Utils ----------------
msg(){ echo -e "\n[abx] $*\n"; }
die(){ echo "ERR: $*" >&2; exit 2; }

need_dirs(){ mkdir -p "${DATA_DIR}/"{logs,tmp,cookies,discover,chrome_insecure/Default} || true; }

ABX_COMPOSE_YML="${ROOT_DIR}/docker-compose.yml"
ABX_IMAGE="${ABX_IMAGE:-archivebox/archivebox:0.7.3}"
INIT_LOG="${DATA_DIR}/logs/init.$(date +%F_%H-%M-%S).log"
ABX_FORCE_DOCKER_RUN="${ABX_FORCE_DOCKER_RUN:-0}"

dc_run() {
  docker compose -f "${ABX_COMPOSE_YML}" run --rm -T \
    -u "$(id -u):$(id -g)" \
    -e USER="${USER:-abx}" \
    -e HOME=/data \
    -e XDG_CACHE_HOME=/data/.cache \
    -e PIP_CACHE_DIR=/data/.cache/pip \
    -e NPM_CONFIG_CACHE=/data/.npm-cache \
    -e PLAYWRIGHT_BROWSERS_PATH=/data/.cache/ms-playwright \
    -e HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}" \
    -e http_proxy="${HTTP_PROXY:-${http_proxy:-}}" \
    -e HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e https_proxy="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e NO_PROXY="${NO_PROXY:-${no_proxy:-}}" \
    -e no_proxy="${NO_PROXY:-${no_proxy:-}}" \
    "$@"
}

drun() {
  docker run --rm -t \
    --user "$(id -u):$(id -g)" \
    -e USER="${USER:-abx}" \
    -e HOME=/work \
    -e XDG_CACHE_HOME=/work/.cache \
    -e NPM_CONFIG_CACHE=/work/.npm-cache \
    -e PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    -e HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}" \
    -e http_proxy="${HTTP_PROXY:-${http_proxy:-}}" \
    -e HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e https_proxy="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e NO_PROXY="${NO_PROXY:-${no_proxy:-}}" \
    -e no_proxy="${NO_PROXY:-${no_proxy:-}}" \
    -v "${DATA_DIR}:/work" \
    -v "${DATA_DIR}/.cache/ms-playwright:/ms-playwright" \
    -v "${DATA_DIR}/.npm-cache:/work/.npm-cache" \
    "$@"
}

abx_run_sh() {
  local _cmd="$1"
  local extra_env=(
    -e USER="${USER:-abx}" -e HOME=/data
    -e XDG_CACHE_HOME=/data/.cache
    -e PIP_CACHE_DIR=/data/.cache/pip
    -e NPM_CONFIG_CACHE=/data/.npm-cache
    -e PLAYWRIGHT_BROWSERS_PATH=/data/.cache/ms-playwright
    -e YTDLP_HOME=/data/.cache/yt-dlp
    -e HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}"
    -e http_proxy="${HTTP_PROXY:-${http_proxy:-}}"
    -e HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}"
    -e https_proxy="${HTTPS_PROXY:-${https_proxy:-}}"
    -e NO_PROXY="${NO_PROXY:-${no_proxy:-}}"
    -e no_proxy="${NO_PROXY:-${no_proxy:-}}"
  )
  [[ -n "${PLAYWRIGHT_DOWNLOAD_HOST:-}" ]] && extra_env+=(-e PLAYWRIGHT_DOWNLOAD_HOST="${PLAYWRIGHT_DOWNLOAD_HOST}")

  if docker compose -f "${ABX_COMPOSE_YML}" config >/dev/null 2>&1; then
    docker compose -f "${ABX_COMPOSE_YML}" run --rm --no-deps --no-TTY \
      --entrypoint sh \
      -u "$(id -u):$(id -g)" "${extra_env[@]}" \
      -w /data -v "${DATA_DIR}:/data" \
      archivebox -lc "${_cmd}"
  else
    docker run --rm --entrypoint sh \
      -u "$(id -u):$(id -g)" "${extra_env[@]}" \
      -w /data -v "${DATA_DIR}:/data" \
      "${ABX_IMAGE}" -lc "${_cmd}"
  fi
}

ensure_writable(){
  mkdir -p "${DATA_DIR}" || true

  if ! ( [ -d "${DATA_DIR}" ] && touch "${DATA_DIR}/.__w" &>/dev/null ); then
    if command -v sudo >/dev/null 2>&1; then
      echo "[abx] Попытка починить права через sudo chown/chmod…"
      sudo chown -R "$(id -u)":"$(id -g)" "${DATA_DIR}" || true
      sudo chmod -R u+rwX,go+rX "${DATA_DIR}" || true
    fi
  fi

  mkdir -p "${DATA_DIR}"/{logs,tmp,cookies,discover,chrome_insecure/Default} || true

  for d in "${DATA_DIR}" "${DATA_DIR}/logs" "${DATA_DIR}/tmp" "${DATA_DIR}/discover"; do
    if ! ( [ -d "$d" ] && touch "$d/.write_test" &>/dev/null ); then
      die "нет прав на $d. Исправь: sudo chown -R \"$USER:$USER\" abx_data && chmod -R u+rwX,go+rX abx_data"
    fi
    rm -f "$d/.write_test"
  done
}

require_bins(){
  command -v wget   >/dev/null || die "нужен wget"
  command -v python3>/dev/null || die "нужен python3"
  command -v docker >/dev/null || die "нужен docker"
  docker compose version >/dev/null 2>&1 || die "нужен docker compose"
}

accept_regex_for(){
  local lang="$1"
  if [[ "$lang" = "ru" ]]; then
    # Русский — в корне: разрешаем «весь домен»
    printf '^https?://(www\\.)?%s/' "${BASE_DOMAIN}"
  else
    # Язык с префиксом /<lang>/ или корень
    printf '^https?://(www\\.)?%s/((%s)(/|$)|($|[?#]))' "${BASE_DOMAIN}" "${lang}"
  fi
}

compose_up(){ 
  docker compose up -d archivebox >/dev/null 2>&1 || true
  docker compose up -d novnc      >/dev/null 2>&1 || true
}

# ---------------- Playwright ----------------
run_playwright_js(){
  local js_basename="$1" url="$2" out="$3" lang="$4"
  drun \
    --user "$(id -u):$(id -g)" \
    -v "${DATA_DIR}:/work" \
    -w "/work/tmp" \
    -e USER_AGENT="${USER_AGENT}" \
    -e NODE_URL="${url}" \
    -e NODE_OUTDIR="${out}" \
    -e NODE_LANG="${lang}" \
    -e NODE_DOMAIN="${BASE_DOMAIN}" \
    -e NODE_COOKIES="${COOKIES_FILE_PLAY}" \
    -e PLAYWRIGHT_DOWNLOAD_HOST="${PLAYWRIGHT_DOWNLOAD_HOST:-}" \
    mcr.microsoft.com/playwright:v1.56.1-jammy \
    bash -lc 'set -ex
      export PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
      export npm_config_cache=/work/.npm-cache
      npm -s config set strict-ssl false || true

      if ! node -e "require(\"playwright\")" >/dev/null 2>&1; then
        cd /work
        test -f package.json || npm -s init -y
        npm -s i playwright@1.56.1 --fetch-retries=2 \
          --fetch-retry-mintimeout=10000 --fetch-retry-maxtimeout=60000
      fi

      (npx -y playwright@1.56.1 install --force chromium) || (npx -y playwright install --force chromium)
      ls -la /ms-playwright || true

      node "/work/tmp/'"${js_basename}"'" "$NODE_URL" "$NODE_OUTDIR" "$NODE_LANG" "$NODE_DOMAIN" "$NODE_COOKIES"
    '
}

write_renderer_js(){
  mkdir -p "${DATA_DIR}/tmp"
  cat > "${DATA_DIR}/tmp/render.js" <<'JS'
const fs = require('fs'); const path = require('path');
const { chromium } = require('playwright');
function readCookiesNetscape(filePath, baseDomain){
  if (!fs.existsSync(filePath)) return [];
  const cookies=[]; fs.readFileSync(filePath,'utf8').split(/\r?\n/).forEach(line=>{
    if(!line||line.startsWith('#')) return;
    const p=line.split('\t'); if(p.length<7) return;
    const [domain,includeSub,cookiePath,secure,expires,name,value]=p;
    const dom=(domain||'').trim().replace(/^\./,'')||baseDomain;
    cookies.push({name:(name||'').trim(),value:(value||'').trim(),domain:dom,path:cookiePath||'/',secure:String(secure).toUpperCase()==='TRUE',httpOnly:false,sameSite:'Lax',expires:/^\d+$/.test(expires||'')?parseInt(expires,10):undefined});
  }); return cookies;
}
(async()=>{
  const url=process.env.NODE_URL, outDir=process.env.NODE_OUTDIR;
  const lang=process.env.NODE_LANG||'ru-RU', baseDomain=process.env.NODE_DOMAIN||'revelation.direct';
  const cookiesFile=process.env.NODE_COOKIES||`/work/abx_data/cookies/${baseDomain}.cookies.txt`;
  if(!url||!outDir){ console.error('Usage: render <url> <outDir>'); process.exit(2); }
  fs.mkdirSync(outDir,{recursive:true});
  const browser=await chromium.launch({headless:true,args:['--no-sandbox','--disable-dev-shm-usage','--ignore-certificate-errors','--allow-running-insecure-content',`--lang=${lang}`]});
  const context=await browser.newContext({ignoreHTTPSErrors:true,userAgent:process.env.USER_AGENT||'Mozilla/5.0 Chrome/120 Safari/537.36',locale:lang,extraHTTPHeaders:{'Accept-Language':lang}});
  const cookies=readCookiesNetscape(cookiesFile, baseDomain); if(cookies.length) await context.addCookies(cookies);
  const page=await context.newPage(); page.setDefaultNavigationTimeout(120000);
  await page.goto(url,{waitUntil:'networkidle'}); await page.waitForTimeout(1500);
  const html=await page.content(), title=await page.title();
  fs.writeFileSync(path.join(outDir,'rendered.html'), html);
  fs.writeFileSync(path.join(outDir,'title.txt'), title);
  await page.screenshot({path:path.join(outDir,'screenshot.png'), fullPage:true});
  const links=await page.$$eval('a[href]',as=>as.map(a=>a.href)); fs.writeFileSync(path.join(outDir,'links_rendered.txt'), links.join('\n'));
  await browser.close(); console.log('[render] saved to', outDir);
})().catch(e=>{ console.error(e); process.exit(1); });
JS
}

write_crawler_js(){
  mkdir -p "${DATA_DIR}/tmp"
  cat > "${DATA_DIR}/tmp/crawl.js" <<'JS'
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const VERBOSE = String(process.env.VERBOSE||'0')==='1';
const log = (...a)=>{ if(VERBOSE) console.log('[dbg]', ...a); };

function stripTrackers(qs){
  if (!qs) return '';
  const p = new URLSearchParams(qs.startsWith('?') ? qs.slice(1) : qs);
  const bad = /^(utm_|fbclid$|gclid$|yclid$|_openstat$)/i;
  [...p.keys()].forEach(k => bad.test(k) && p.delete(k));
  // подчистим пустые значения вида a=&b=
  for (const k of [...p.keys()]) { if (p.get(k)==='') { p.delete(k); } }
  const s = p.toString();
  return s ? `?${s}` : '';
}

function norm(u, siteHost){
  try{
    const url = new URL(u);
    if (url.protocol === 'http:' && url.hostname === siteHost) url.protocol = 'https:'; // HSTS
    url.hash = '';
    url.search = stripTrackers(url.search);
    return url.toString().replace(/[?&=]$/,'');
  }catch{ return null; }
}

// --- ALLOW / EXCLUDE helpers ---
function hostsToRegex(list) {
  const esc = s => s.trim()
    .replace(/^www\./i,'')                       // нормализуем
    .replace(/[.*+?^${}()|[\]\\]/g, '\\$&');     // экранируем
  const xs = (list||[]).map(esc).filter(Boolean);
  return xs.length ? new RegExp(`^https?://(?:www\\.)?(?:${xs.join('|')})(?:/|$)`, 'i') : null;
}

function buildHostFilters(siteHost){
  const allowCSV   = (process.env.ALLOW_DOMAINS||'').split(',').map(s=>s.trim()).filter(Boolean);
  const excludeCSV = (process.env.EXCLUDE_DOMAINS||'').split(',').map(s=>s.trim()).filter(Boolean);
  // всегда разрешаем сам сайт
  const allowRe   = hostsToRegex([siteHost, `www.${siteHost}`, ...allowCSV]);
  const excludeRe = hostsToRegex(excludeCSV);
  const hostAllowed = (u) => {
    if (excludeRe && excludeRe.test(u)) return false;
    // если allowRe задан — требуем совпадение
    return !allowRe || allowRe.test(u);
  };
  return { allowRe, excludeRe, hostAllowed };
}

function readCookiesNetscape(filePath, siteHost){
  if(!fs.existsSync(filePath)) return [];
  const out=[];
  fs.readFileSync(filePath,'utf8').split(/\r?\n/).forEach(line=>{
    if(!line || line.startsWith('#')) return;
    const p=line.split('\t'); if(p.length<7) return;
    const [domain, , cookiePath, secure, expires, name, value] = p;
    const dom=(domain||'').trim().replace(/^\./,'')||siteHost;
    out.push({name:(name||'').trim(),value:(value||'').trim(),domain:dom,
      path:cookiePath||'/',secure:String(secure).toUpperCase()==='TRUE',
      httpOnly:false,sameSite:'Lax',
      expires:/^\d+$/.test(expires||'')?parseInt(expires,10):undefined});
  });
  return out;
}

(async()=>{
  const startUrl   = process.env.NODE_URL;
  const outFile    = process.env.NODE_OUTDIR;
  const langEnv    = process.env.NODE_LANG || 'ru';
  const cookiesFile= process.env.NODE_COOKIES || '/work/abx_data/cookies/_.cookies.txt';
  const maxDepth   = parseInt(process.env.MAX_DEPTH || '4',10);
  const maxPages   = parseInt(process.env.MAX_PAGES || '500',10);
  const otherLang  = process.env.OTHER_LANG_PREFIX || 'en';

  if(!startUrl || !outFile){ console.error('Usage: crawl <startUrl> <outFile>'); process.exit(2); }
  fs.mkdirSync(path.dirname(outFile), { recursive: true });

  const proxyServer =
    process.env.HTTP_PROXY || process.env.http_proxy ||
    process.env.HTTPS_PROXY || process.env.https_proxy || '';

  console.log('[crawl] start', { startUrl, lang: langEnv, maxDepth, maxPages, proxy: proxyServer ? 'on' : 'off' });

  const browser = await chromium.launch({
    headless: true,
    args: ['--no-sandbox','--disable-dev-shm-usage','--ignore-certificate-errors','--allow-running-insecure-content', `--lang=${langEnv}`],
    proxy: proxyServer ? { server: proxyServer } : undefined,
  });

  const context = await browser.newContext({
    ignoreHTTPSErrors: true,
    userAgent: process.env.USER_AGENT || 'Mozilla/5.0 Chrome/120 Safari/537.36',
    locale: langEnv,
    extraHTTPHeaders: { 'Accept-Language': langEnv },
  });

  // выясняем реальный хост и путь
  const probe = await context.newPage();
  await probe.goto(startUrl, { waitUntil: 'domcontentloaded', timeout: 120000 });
  const finalStart = probe.url();
  const siteHost = new URL(finalStart).hostname;
  const finalPath= new URL(finalStart).pathname.replace(/index\.php$/,'');
  await probe.close();

  const { hostAllowed } = buildHostFilters(siteHost);

  const rootIsRoot = (langEnv==='ru' && (finalPath==='/' || finalPath===''));
  const allowPagesRe = rootIsRoot
    ? new RegExp(`^https?://(www\\.)?${siteHost}/(?!(?:${otherLang})(?:/|$)).*`,'i') // весь сайт, кроме /en
    : new RegExp(`^https?://(www\\.)?${siteHost}/(?:${langEnv}/|$)`,'i');

  // ассеты и HTML по content-type
  const assetExtRe = /\.(?:css|js|map|woff2?|ttf|otf|eot|svg|png|jpe?g|webp|gif|ico|bmp|pdf|docx?|xlsx?|pptx?|zip|rar|7z|epub|mp3|m4a|wav|ogg|webm|mp4|avi|mov)(\?.*)?$/i;
  const ctAssetRe  = /^(?:text\/css|application\/javascript|text\/javascript|image\/|font\/|application\/font|application\/pdf|audio\/|video\/|application\/(?:zip|x-7z-compressed|x-rar-compressed|msword|vnd\.))/i;

  const cookies = readCookiesNetscape(cookiesFile, siteHost);
  if (cookies.length) await context.addCookies(cookies);

  const q   = [{ url: finalStart, depth: 0 }];
  const seen= new Set();
  const out = new Set();
  const sniffed = new Set(); // из сетевых ответов

  context.on('response', async (response) => {
    try{
      const u0 = response.url();
      const u = norm(u0, siteHost);
      if (!u || !hostAllowed(u)) return;      // ← фильтруем здесь
      const ct = (response.headers()['content-type'] || '').toLowerCase();
      if (assetExtRe.test(u) || ctAssetRe.test(ct)) sniffed.add(u);
      else if (/^text\/html\b/i.test(ct) && allowPagesRe.test(u)) sniffed.add(u);
    } catch {}
  });

  async function expandMenu(page){
    await page.evaluate(()=>{
      const click = s => { const el = document.querySelector(s); if(el) try{ el.dispatchEvent(new Event('click',{bubbles:true})); }catch(e){} };
      click('.menu-stick');
      ['#vt_main_menu','.vt_menufix','#vtemdefaultmenu','.menuvtem_nav'].forEach(sel=>{
        document.querySelectorAll(sel).forEach(el=>{
          ['mouseover','mouseenter','focus','focusin'].forEach(t=>{
            try{ el.dispatchEvent(new Event(t,{bubbles:true})); }catch(e){}
          });
        });
      });
    }).catch(()=>{});
    const total = await page.evaluate(()=>document.body.scrollHeight).catch(()=>0);
    const step = Math.max(200, Math.floor(total/4)||400);
    for (let y=0; y<=total; y+=step){ await page.mouse.wheel(0, step); await page.waitForTimeout(120); }
    await page.waitForTimeout(200);
    await page.waitForSelector('#vtemdefaultmenu a, .menuvtem_nav a, #vt_main_menu a', { timeout: 5000 }).catch(()=>{});
    const cnt = await page.$$eval('#vtemdefaultmenu a, .menuvtem_nav a, #vt_main_menu a', as=>as.length).catch(()=>0);
    log('menu anchors visible:', cnt);
  }

  async function extractAllLinks(page){
    const fromNav = await page.$$eval('#vtemdefaultmenu a, .menuvtem_nav a, #vt_main_menu a',
      as => as.map(a => a.href)).catch(()=>[]);
    const fromDom = await page.$$eval('a[href],area[href],link[href],form[action],script[src],img[src],iframe[src],video[src],audio[src],source[src],track[src]',
      els => els.map(el => el.tagName==='FORM' ? el.action : (el.href || el.src))).catch(()=>[]);
    const fromSrcset = await page.$$eval('img[srcset],source[srcset]', els => {
      const acc=[]; els.forEach(el=>{
        (el.getAttribute('srcset')||'').split(',').forEach(p=>{
          const u=(p.trim().split(/\s+/)[0]||'').trim(); if(u) acc.push(new URL(u, document.baseURI).toString());
        });
      }); return acc;
    }).catch(()=>[]);
    const html = await page.content().catch(()=> '');
    const fromHref = [];
    if (html) {
      const re = /href\s*=\s*(['"])(.*?)\1/gi; let m;
      while((m = re.exec(html)) !== null){ try{ fromHref.push(new URL(m[2], page.url()).toString()); }catch{} }
    }
    const all = [...fromNav, ...fromDom, ...fromSrcset, ...fromHref];
    log('extracted:', {fromNav: fromNav.length, fromDom: fromDom.length, fromSrcset: fromSrcset.length, fromHref: fromHref.length});
    return all;
  }

  while (q.length && out.size < maxPages) {
    const { url, depth } = q.shift();
    const nu = norm(url, siteHost);
    if (!nu || seen.has(nu)) continue;

    const isInternal = allowPagesRe.test(nu);
    if (!(isInternal || assetExtRe.test(nu))) continue;

    seen.add(nu);
    out.add(nu);

    if (!isInternal || depth >= maxDepth) continue;

    try {
      const page = await context.newPage();
      page.setDefaultNavigationTimeout(120000);

      await page.goto(nu, { waitUntil: 'domcontentloaded' });
      await page.waitForLoadState('networkidle').catch(()=>{});
      await expandMenu(page);

      const urls = await extractAllLinks(page);
      let enq=0, addOut=0;

      for (const raw of urls) {
        const nl = norm(raw, siteHost);
        if (!nl) continue;

        const internal = allowPagesRe.test(nl);
        const asset    = assetExtRe.test(nl);

        if (internal && !seen.has(nl)) { q.push({ url: nl, depth: depth + 1 }); enq++; }
        // для ассетов и любых внешних — применяем hostAllowed
        if ((internal || asset) && hostAllowed(nl) && !out.has(nl)) { out.add(nl); addOut++; }
      }
      log('page:', nu, 'depth:', depth, 'enqueued:', enq, 'addedOut:', addOut, 'queue:', q.length, 'out:', out.size);

      await page.close();
    } catch (e) {
      console.error('[crawl] fail', nu, e && e.message ? e.message : e);
    }
  }

  // финальная фильтрация на всякий случай (особенно для sniffed)
  for (const u of sniffed) {
    if (allowPagesRe.test(u) || hostAllowed(u)) out.add(u);
  }

  const finalList = Array.from(out).filter(u => allowPagesRe.test(u) || hostAllowed(u)).sort();
  fs.writeFileSync(outFile, finalList.join('\n'));
  await browser.close();
  console.log(`[crawl] wrote ${finalList.length} urls to ${outFile}`);
})().catch(e=>{ console.error('[crawl] fatal', e); process.exit(1); });
JS
}

# --- безопасное удаление внутри DATA_DIR ---
purge_path() {
  local p="$1"
  local rp rd
  rp="$(realpath -m "$p" 2>/dev/null || true)"
  rd="$(realpath -m "$DATA_DIR" 2>/dev/null || true)"
  [[ -n "$rp" && -n "$rd" && "$rp" == "$rd"* ]] || die "Refusing to purge outside DATA_DIR: $p"
  rm -rf --one-file-system -- "$rp" 2>/dev/null || true
}

cmd_clean() {
  require_bins; need_dirs; ensure_writable
  msg "Чищу старые артефакты в ${DATA_DIR}…"
  purge_path "${ABX_COLLECTION_DIR}"
  purge_path "${DATA_DIR}/mirror_ru"
  purge_path "${DATA_DIR}/mirror_en"
  purge_path "${DATA_DIR}/by-url-tree"
  purge_path "${DATA_DIR}/by-url-last2"
  purge_path "${DATA_DIR}/export-tree"
  rm -f  "${DATA_DIR}/discover"/urls_*.txt 2>/dev/null || true
  rm -rf "${DATA_DIR}/logs" "${DATA_DIR}/tmp" 2>/dev/null || true
  mkdir -p "${DATA_DIR}/logs" "${DATA_DIR}/tmp" || true
  msg "Готово: всё удалено."
}

# ---------------- WGET helpers ----------------
wget_onepage(){  # ассеты для одной страницы
  local url="$1" out="$2"
  mkdir -p "${out}"
  local cookies_opt=()
  [[ -f "${COOKIES_FILE_HOST}" ]] && cookies_opt=(--load-cookies="${COOKIES_FILE_HOST}")
  LC_ALL=C wget -e robots=off --no-check-certificate --no-verbose \
       --page-requisites --adjust-extension --convert-links \
       --span-hosts --domains="${ALLOW_DOMAINS}" --exclude-domains="${EXCLUDE_DOMAINS}" \
       --reject-regex "${REJECT_REGEX}" \
       --directory-prefix="${out}" \
       --user-agent "${USER_AGENT}" \
       --header "Accept-Language: ${ACCEPT_LANGUAGE}" \
       "${cookies_opt[@]}" \
       "${url}" || true
}

wget_spider(){  # собираем внутренние ссылки
  local start_url="$1" lang="$2"
  mkdir -p "${DATA_DIR}/tmp" "${DATA_DIR}/discover"
  local log="${DATA_DIR}/tmp/wget_spider_${lang}.log"
  local out="${DATA_DIR}/discover/urls_${lang}_spider.txt"
  : > "${log}"

  local accept_re; accept_re="$(accept_regex_for "${lang}")"

  # Базовый reject из .env
  local reject_re="${REJECT_REGEX}"

  # Если русский живет в корне, дополнительно отфильтруем /en/ простым POSIX-ERE
  if [[ "$lang" = "ru" && "$BASE_URL_RU" =~ ^https?://[^/]+/$ ]]; then
    local reject_en="^https?://(www\\.)?${BASE_DOMAIN}/en(/|$)"
    reject_re="(${reject_re})|(${reject_en})"
  fi

  local cookies_opt=()
  [[ -f "${COOKIES_FILE_HOST}" ]] && cookies_opt=(--load-cookies="${COOKIES_FILE_HOST}")

  LC_ALL=C wget --spider --recursive --level="${CRAWL_DEPTH}" --no-parent \
       --span-hosts --domains="${BASE_DOMAIN},www.${BASE_DOMAIN}" \
       --exclude-domains="${EXCLUDE_DOMAINS}" \
       --reject-regex "${reject_re}" \
       --accept-regex "${accept_re}" \
       --execute robots=off \
       --user-agent "${USER_AGENT}" \
       --header "Accept-Language: ${ACCEPT_LANGUAGE}" \
       --no-check-certificate \
       --timeout=30 --tries=2 \
       "${cookies_opt[@]}" \
       "${start_url}" -o "${log}" || true

  grep -Eo 'https?://[^ ]+' "${log}" 2>/dev/null \
    | sed 's/[",]$//' | sed 's/#.*$//' \
    | grep -E "${accept_re}" 2>/dev/null \
    | grep -Ev "${reject_re}" 2>/dev/null \
    | sort -u > "${out}"

  [[ -f "${out}" ]] || : > "${out}"
  msg "spider: $(wc -l < "${out}" | tr -d ' ') url(s) → ${out}"
  msg "лог: ${log}"
}

wget_mirror(){  # качаем страницы + ассеты + "один клик" до файлов (pdf/media) даже на внешних доменах
  local listfile="$1" dest="$2" lang="$3"
  mkdir -p "${dest}"

  local cookies_opt=()
  [[ -f "${COOKIES_FILE_HOST}" ]] && cookies_opt=(--load-cookies="${COOKIES_FILE_HOST}")

  # что считаем бинарниками
  local assets_re='\\.(pdf|doc|docx|xls|xlsx|ppt|pptx|zip|rar|7z|epub|mp3|m4a|wav|ogg|webm|mp4|avi|mov)(\\?.*)?$'
  # внутр. страницы (язык)
  local pages_re
  if [[ "$lang" = "ru" && "$BASE_URL_RU" =~ ^https?://[^/]+/$ ]]; then
    pages_re="^https?://(www\\.)?${BASE_DOMAIN}/"
  else
    pages_re="^https?://(www\\.)?${BASE_DOMAIN}/(${lang}/|$)"
  fi
  # совмещённое правило: страницы + любые бинарники
  local accept_re="(${pages_re})|(${assets_re})"

  # собираем домены из входного списка (и из возможных ассет-ссылок, если уже попали в список)
  local dyn_domains
  dyn_domains="$(
    awk -F/ '/^https?:\/\// {print $3}' "${listfile}" 2>/dev/null \
      | sed 's/:.*$//' \
      | sed 's/[[:space:]]\+$//' \
      | sort -u
  )"
  # удваиваем домены с префиксом www. чтобы wget не потерял
  local domlist
  domlist="$(
    { echo "${dyn_domains}"; echo "${dyn_domains}" | sed 's/^/www./'; } \
      | sed '/^$/d' | sort -u
  )"
  # добавим статический список (шрифты и т.п.)
  if [[ -n "${ALLOW_DOMAINS:-}" ]]; then
    domlist="$(printf "%s\n%s\n" "${domlist}" "$(echo "${ALLOW_DOMAINS}" | tr ',' '\n')")"
    domlist="$(echo "${domlist}" | sed '/^$/d' | sort -u)"
  fi
  local doms_csv; doms_csv="$(echo "${domlist}" | paste -sd',' -)"

  LC_ALL=C wget --no-verbose \
       --recursive --level=1 --no-parent \
       --page-requisites --convert-links --adjust-extension \
       --span-hosts --domains="${doms_csv}" \
       --reject-regex "${REJECT_REGEX}" \
       --accept-regex "${accept_re}" \
       --execute robots=off \
       --user-agent "${USER_AGENT}" \
       --header "Accept-Language: ${ACCEPT_LANGUAGE}" \
       --no-check-certificate \
       --timeout=60 --tries=2 \
       --warc-file="${dest}/site_${lang}" \
       --directory-prefix="${dest}" \
       --trust-server-names \
       --restrict-file-names=windows \
       --input-file="${listfile}" \
       "${cookies_opt[@]}" || true
}

# ---------------- Aliases by <title> ----------------
symlink_by_title(){
  local base="$1"
  python3 - "$base" <<'PY'
import os, re, html, unicodedata, sys
base=sys.argv[1]
out=os.path.join(base,'by-title'); os.makedirs(out, exist_ok=True)
for root,_,files in os.walk(base):
    for name in files:
        if not name.lower().endswith('.html'): continue
        f=os.path.join(root,name)
        try:
            d=open(f,'rb').read().decode('utf-8','ignore')
            m=re.search(r'(?is)<title[^>]*>\s*(.*?)\s*</title>', d)
            title=html.unescape(m.group(1).strip()) if m else os.path.splitext(name)[0]
        except Exception:
            title=os.path.splitext(name)[0]
        slug=unicodedata.normalize('NFKD', title).encode('ascii','ignore').decode('ascii')
        slug=re.sub(r'[^a-zA-Z0-9]+','-', slug).strip('-').lower() or 'page'
        link=os.path.join(out, slug + '.html')
        tgt=os.path.relpath(f, out)
        try:
            if os.path.lexists(link): os.remove(link)
        except FileNotFoundError: pass
        try:
            os.symlink(tgt, link)
        except FileExistsError: pass
print('[alias] ready:', out)
PY
}

# ---------------- Commands ----------------
cmd_up(){ docker compose up -d archivebox >/dev/null 2>&1 || true; docker compose up -d novnc >/dev/null 2>&1 || true; msg "up: ok"; }
cmd_down(){ docker compose down >/dev/null 2>&1 || true; msg "down: ok"; }

cmd_init() {
  require_bins; need_dirs; ensure_writable
  msg "Инициализирую ArchiveBox коллекцию в ${ABX_COLLECTION_DIR}… (экономим на скачиваниях)"

  # 0) гарантируем кэши на хосте (сохраняем между запусками)
  mkdir -p "${DATA_DIR}/.cache/ms-playwright" "${DATA_DIR}/.cache/pip" "${DATA_DIR}/.npm-cache"

  # 1) аккуратно очищаем только содержимое коллекции, кэши НЕ трогаем
  mkdir -p "${ABX_COLLECTION_DIR}"
  # удаляем всё внутри abx, кроме (на всякий случай) скрытых кэшей
  find "${ABX_COLLECTION_DIR}" -mindepth 1 -maxdepth 1 \
    ! -name '.cache' ! -name '.local' ! -name '.npm' ! -name '.npm-cache' \
    -exec rm -rf --one-file-system -- {} + 2>/dev/null || true

  # 2) подрежем утилитарные каталоги, кэши не трогаем
  rm -rf "${DATA_DIR}/by-url-tree" "${DATA_DIR}/by-url-last2" "${DATA_DIR}/export-tree" 2>/dev/null || true
  rm -f  "${DATA_DIR}/discover"/urls_*.txt 2>/dev/null || true
  rm -rf "${DATA_DIR}/logs" "${DATA_DIR}/tmp" 2>/dev/null || true
  mkdir -p "${DATA_DIR}/logs" "${DATA_DIR}/tmp" || true

  # 3) собственно инициализация внутри контейнера
  abx_run_sh '
    set -eux
    mkdir -p /data/abx /data/chrome_insecure/Default /data/.cache/ms-playwright /data/.cache/pip /data/.npm-cache
    cd /data/abx

    cat > ArchiveBox.conf <<EOF
[DEFAULT]
OUTPUT_DIR=/data/abx
CHROME_USER_DATA_DIR=/data/chrome_insecure
CHROME_HEADLESS=True
TIMEOUT=180
FETCH_FAVICON=True
SAVE_WARC=True
SAVE_WGET=True
SAVE_DOM=True
SAVE_PDF=True
SAVE_SCREENSHOT=True
SAVE_MEDIA=True
SAVE_SINGLEFILE=True
SAVE_READABILITY=True
SAVE_MERCURY=True
EOF

    archivebox version

    # setup может долго качать — ограничим и не падаем
    timeout 600 archivebox setup || echo "[warn] setup timed out (продолжаю)"

    # гарантированно положим браузер в кэш тома (1 раз)
    python -m playwright install chromium || true

    archivebox init
    echo "[init] Done. Contents:"; ls -la
  '

  # проверка результата
  if [[ ! -f "${ABX_COLLECTION_DIR}/index.sqlite3" ]]; then
    die "init не создал index.sqlite3 — смотри лог выше"
  fi
  msg "Готово."
}

cmd_probe(){
  require_bins; need_dirs; ensure_writable; write_renderer_js
  local lang="${1:-ru}"
  local url="$([ "$lang" = "en" ] && echo "${BASE_URL_EN}" || echo "${BASE_URL_RU}")"
  local out="${DATA_DIR}/probe_${lang}"
  mkdir -p "${out}"
  msg "Рендерю HTML (Playwright) → ${out}"
  run_playwright_js "render.js" "${url}" "${out}" "${lang}"
  msg "Ассеты одной страницы (wget) → ${out}/wget_one"
  wget_onepage "${url}" "${out}/wget_one"
  ls -lah "${out}" | sed -n '1,80p' || true
}

cmd_discover(){
  require_bins; need_dirs; ensure_writable
  local lang="${1:-ru}"
  local url="$([ "$lang" = "en" ] && echo "${BASE_URL_EN}" || echo "${BASE_URL_RU}")"
  msg "wget --spider (depth=${CRAWL_DEPTH})…"
  wget_spider "${url}" "${lang}"
  ls -lah "${DATA_DIR}/discover" | sed -n '1,80p' || true
}

cmd_crawl(){
  require_bins; need_dirs; ensure_writable; write_crawler_js
  local lang="${1:-ru}"
  local url="$([ "$lang" = "en" ] && echo "${BASE_URL_EN}" || echo "${BASE_URL_RU}")"

  # Определяем, является ли базовый язык корневым (без префикса)
  local root_is_root=0 other_prefix=""
  if [[ "$lang" = "ru" && "$BASE_URL_RU" =~ ^https?://[^/]+/$ ]]; then
    root_is_root=1
    other_prefix="$(echo "${BASE_URL_EN}" | sed -E "s#^https?://[^/]+/([^/]+)/?.*#\\1#")"
    [[ -z "$other_prefix" || "$other_prefix" = "$BASE_URL_EN" ]] && other_prefix="en"
  fi

  msg "Рендер-паук (Playwright) depth=${CRAWL_DEPTH} max=${CRAWL_MAX_PAGES}…"

  drun \
    --user "$(id -u):$(id -g)" \
    -v "${DATA_DIR}:/work" \
    -w "/work/tmp" \
    -e USER_AGENT="${USER_AGENT}" \
    -e NODE_URL="${url}" \
    -e NODE_OUTDIR="/work/discover/urls_${lang}_crawl.txt" \
    -e NODE_LANG="${lang}" \
    -e NODE_DOMAIN="${BASE_DOMAIN}" \
    -e NODE_COOKIES="/work/cookies/${BASE_DOMAIN}.cookies.txt" \
    -e MAX_DEPTH="${CRAWL_DEPTH}" \
    -e MAX_PAGES="${CRAWL_MAX_PAGES}" \
    -e ROOT_LANG_IS_ROOT="${root_is_root}" \
    -e OTHER_LANG_PREFIX="${other_prefix}" \
    -e HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}" \
    -e http_proxy="${HTTP_PROXY:-${http_proxy:-}}" \
    -e HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e https_proxy="${HTTPS_PROXY:-${https_proxy:-}}" \
    -e NO_PROXY="${NO_PROXY:-${no_proxy:-}}" \
    -e no_proxy="${NO_PROXY:-${no_proxy:-}}" \
    -e PLAYWRIGHT_DOWNLOAD_HOST="${PLAYWRIGHT_DOWNLOAD_HOST:-}" \
    -e ALLOW_DOMAINS="${ALLOW_DOMAINS}" \
    -e EXCLUDE_DOMAINS="${EXCLUDE_DOMAINS}" \
    -e VERBOSE="${VERBOSE:-0}" \
    mcr.microsoft.com/playwright:v1.56.1-jammy \
    bash -lc 'set -ex
      echo "[crawl] node & npm in $(pwd)"
      export PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
      export npm_config_cache=/work/.npm-cache
      npm -s config set strict-ssl false || true

      # Гарантируем сам пакет playwright для require("playwright")
      if ! node -e "require(\"playwright\")" >/dev/null 2>&1; then
        cd /work
        test -f package.json || npm -s init -y
        npm -s i playwright@1.56.1 --fetch-retries=2 \
          --fetch-retry-mintimeout=10000 --fetch-retry-maxtimeout=60000
        echo "[crawl] playwright package installed under /work/node_modules"
      else
        echo "[crawl] playwright package already present"
      fi

      # ВАЖНО: всегда форс-докачиваем нужную ревизию браузера в /ms-playwright
      # (чтобы не ловить mismatch вроде chromium-1187 vs chromium_headless_shell-1194)
      (npx -y playwright@1.56.1 install --force chromium) || (npx -y playwright install --force chromium)

      echo "[crawl] browsers under /ms-playwright:"; ls -la /ms-playwright || true

      node "/work/tmp/crawl.js"
    '

  if [[ -s "${DATA_DIR}/discover/urls_${lang}_crawl.txt" ]]; then
    msg "crawl: $(wc -l < "${DATA_DIR}/discover/urls_${lang}_crawl.txt" | tr -d ' ') url(s)"
    sed -n '1,50p' "${DATA_DIR}/discover/urls_${lang}_crawl.txt" || true
  else
    msg "Внимание: crawl ничего не записал. Открой ${DATA_DIR}/tmp — там должен быть вывод с [crawl] start/… Если его нет, упёрлись в прокси."
  fi
}

cmd_full(){
  require_bins; need_dirs; ensure_writable
  local scope="${1:-ru}"

  full_one(){
    local lang="$1"
    local list_sp="${DATA_DIR}/discover/urls_${lang}_spider.txt"
    local list_cr="${DATA_DIR}/discover/urls_${lang}_crawl.txt"
    local list_all="${DATA_DIR}/discover/urls_${lang}_all.txt"
    local list_pages="${DATA_DIR}/discover/urls_${lang}_pages.txt"
    local list_assets="${DATA_DIR}/discover/urls_${lang}_assets.txt"
    local outdir="${DATA_DIR}/mirror_${lang}/wget"

    # 1) SPIDER
    if [[ ! -s "${list_sp}" ]]; then
      if ! cmd_discover "${lang}"; then
        msg "discover(${lang}) FAILED — продолжу с пустым списком"
        : > "${list_sp}"
      fi
    fi

    # 2) CRAWL
    if [[ ! -s "${list_cr}" ]]; then
      if ! cmd_crawl "${lang}"; then
        msg "crawl(${lang}) FAILED — продолжу с пустым списком"
        : > "${list_cr}"
      fi
    fi

    # 3) MERGE
    { cat "${list_sp}" "${list_cr}" 2>/dev/null || true; } \
      | sed 's/#.*$//' \
      | sed 's/[?&]\(utm_[^=&]*\|fbclid\|gclid\|yclid\|_openstat\)=[^&]*//g' \
      | sed 's/[?&]$//' \
      | sort -u > "${list_all}"
    [[ -f "${list_all}" ]] || : > "${list_all}"

    # 3.0) Если базовый язык в корне — выкинем другой префикс (например, /en/) из ru-списка
    if [[ "$lang" = "ru" && "$BASE_URL_RU" =~ ^https?://[^/]+/$ ]]; then
      local en_prefix
      en_prefix="$(echo "${BASE_URL_EN}" | sed -E "s#^https?://[^/]+/([^/]+)/?.*#\\1#")"
      if [[ -n "$en_prefix" && "$en_prefix" != "$BASE_URL_EN" ]]; then
        grep -Ev "^https?://(www\\.)?${BASE_DOMAIN}/${en_prefix}/" "${list_all}" > "${list_all}.tmp" || true
        mv -f "${list_all}.tmp" "${list_all}"
      fi
    fi

    # 3.1) Разложим на pages vs assets
    local ASSETS_EXT_RE='\\.(woff2?|ttf|otf|eot|css|js|map|svg|png|jpe?g|webp|gif|ico|bmp|pdf|mp3|zip|rar|7z|docx?|xlsx?|pptx?)($|\\?)'
    grep -Ei "${ASSETS_EXT_RE}|/feed(\\?|$)|\\.feed(\\?|$)|feed\\?type=" \
      "${list_all}" > "${list_assets}" || { : > "${list_assets}"; }

    grep -Evi "${ASSETS_EXT_RE}|/feed(\\?|$)|\\.feed(\\?|$)|feed\\?type=" \
      "${list_all}" > "${list_pages}"  || { : > "${list_pages}"; }

    # 4) MIRROR
    mkdir -p "${outdir}"
    wget_mirror "${list_all}" "${outdir}" "${lang}" \
      || msg "wget_mirror(${lang}) завершился с ошибкой"

    # 5) ALIASES
    symlink_by_title "${outdir}" || true

    # 6) Отчёт
    local n_all=0 n_pages=0 n_assets=0
    [[ -f "${list_all}" ]] && n_all=$(wc -l < "${list_all}" | tr -d ' ')
    [[ -f "${list_pages}" ]] && n_pages=$(wc -l < "${list_pages}" | tr -d ' ')
    [[ -f "${list_assets}" ]] && n_assets=$(wc -l < "${list_assets}" | tr -d ' ')
    msg "Готово (${lang}): ${n_all} URL(s) = pages:${n_pages} + assets:${n_assets} → ${outdir}"
  }

  [[ "${scope}" = "ru"  || "${scope}" = "all" ]] && full_one ru
  [[ "${scope}" = "en"  || "${scope}" = "all" ]] && full_one en
}

cmd_export(){
  require_bins; need_dirs; ensure_writable
  local layout="${1:-tree}"          # пока только tree
  local mode="${2:-copy}"            # copy | link | hardlink
  local dest="${3:-${ROOT_DIR}/${BASE_DOMAIN}}"
  local include_mirror="${4:-yes}"   # yes|no

  case "$mode" in
    copy|link|hardlink)
      : ;;
    *)
      mode="copy" ;;
  esac
  mkdir -p "${dest}" || die "нет прав на ${dest}"

  local src="${ABX_COLLECTION_DIR}/archive"

  # ------------- экспорт снапшотов ArchiveBox -------------
  python3 - "$src" "$dest" "$layout" "$mode" <<'PY'
import os, re, json, shutil, unicodedata, urllib.parse, sys

src, dest, layout, mode = sys.argv[1:5]

def slug(s: str) -> str:
    s = urllib.parse.unquote(s or "")
    s = unicodedata.normalize("NFKD", s).encode("ascii","ignore").decode()
    s = re.sub(r"[^A-Za-z0-9._-]+","-", s).strip("-._")
    return s or "index"

def load_url(snap_dir: str) -> str:
    meta = os.path.join(snap_dir, "index.json")
    if os.path.exists(meta):
        try:
            with open(meta, "r", encoding="utf-8") as f:
                j = json.load(f)
                return j.get("url") or ""
        except Exception:
            return ""
    return ""

def copy_tree(src_dir: str, dst_dir: str, how: str = "copy"):
    os.makedirs(dst_dir, exist_ok=True)
    for root, dirs, files in os.walk(src_dir):
        rel = os.path.relpath(root, src_dir)
        out = os.path.join(dst_dir, rel) if rel != "." else dst_dir
        os.makedirs(out, exist_ok=True)
        for d in dirs:
            os.makedirs(os.path.join(out, d), exist_ok=True)
        for f in files:
            sp = os.path.join(root, f)
            dp = os.path.join(out, f)
            try:
                if how == "hardlink":
                    os.link(sp, dp)
                elif how == "link":
                    relp = os.path.relpath(sp, os.path.dirname(dp))
                    if os.path.lexists(dp): os.remove(dp)
                    os.symlink(relp, dp)
                else:
                    try:
                        shutil.copy2(sp, dp, follow_symlinks=False)
                    except Exception:
                        shutil.copy2(sp, dp)
            except FileExistsError:
                pass

if not os.path.isdir(src):
    print(f"[export] пусто: {src}")
    sys.exit(0)

count = 0
for ts in sorted(os.listdir(src)):
    snap = os.path.join(src, ts)
    if not os.path.isdir(snap):
        continue
    url = load_url(snap)
    u = urllib.parse.urlparse(url)
    parts = [slug(p) for p in (u.path or "").split("/") if p] or ["index"]
    dst = os.path.join(dest, *parts, ts)
    if os.path.exists(dst):
        continue
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if mode == "link":
        rel = os.path.relpath(snap, os.path.dirname(dst))
        os.symlink(rel, dst)
    elif mode == "hardlink":
        copy_tree(snap, dst, how="hardlink")
    else:
        copy_tree(snap, dst, how="copy")
    count += 1

print(f"[export] done: {count} snapshot(s) -> {dest}")
PY

  # ------------- подмешиваем wget-миррор как ассеты -------------
  copy_dir_mode(){
    local src="$1" dst="$2" how="$3"
    mkdir -p "${dst}"
    case "$how" in
      link)
        # симлинк на каталог (быстро, экономит место)
        ln -sfn "${src}" "${dst}"
        ;;
      hardlink)
        # попытка сделать каталог из hardlink'ов (на том же FS)
        if command -v cp >/dev/null 2>&1; then
          cp -al "${src}/." "${dst}/" 2>/dev/null || rsync -aH "${src}/" "${dst}/"
        else
          rsync -aH "${src}/" "${dst}/"
        fi
        ;;
      copy|*)
        if command -v cp >/dev/null 2>&1; then
          cp -a "${src}/." "${dst}/" 2>/dev/null || rsync -a "${src}/" "${dst}/"
        else
          rsync -a "${src}/" "${dst}/"
        fi
        ;;
    esac
  }

  if [[ "${include_mirror}" == "yes" ]]; then
    local mru="${DATA_DIR}/mirror_ru/wget"
    local men="${DATA_DIR}/mirror_en/wget"
    [[ -d "${mru}" ]] && copy_dir_mode "${mru}" "${dest}/_mirror/ru" "${mode}"
    [[ -d "${men}" ]] && copy_dir_mode "${men}" "${dest}/_mirror/en" "${mode}"
  fi

  msg "Экспорт готов: ${dest}
режим: ${mode}  (copy — владелец ты; link — симлинки; hardlink — экономит место, если тот же FS)
mirror: ${include_mirror} → _mirror/{ru,en}"
}

cmd_add(){
  require_bins; need_dirs; ensure_writable

  local scope="${1:-all}"
  local pattern
  case "$scope" in
    ru|en) pattern="urls_${scope}_all.txt" ;;
    all)   pattern="urls_*_all.txt" ;;
    *)     pattern="${scope}" ;;  # можно передать конкретный файл
  esac

  # Что делать с уже существующими снапшотами при add:
  #   (по умолчанию) --update   — догоним недостающие экстракторы для уже существующих ссылок
  #   ADD_OVERWRITE=1           — полностью переархивировать (--overwrite)
  #   ADD_JUST_ADD=1            — только добавить новые (без обновления существующих)
  local upd_flag="--update"
  [[ "${ADD_OVERWRITE:-0}" = "1" ]] && upd_flag="--overwrite"
  [[ "${ADD_JUST_ADD:-0}" = "1"    ]] && upd_flag=""

  local found=0
  for f in "${DATA_DIR}/discover"/${pattern}; do
    [[ -s "$f" ]] || continue
    found=1

    local base tag=""
    base="$(basename "$f")"
    if [[ "$base" =~ ^urls_(ru|en)_all\.txt$ ]]; then
      tag="${BASH_REMATCH[1]}"
    fi

    msg "Импорт в ArchiveBox: ${base} ${tag:+(tag=$tag)}"
    abx_run_sh "
      set -eu
      cd /data/abx
      test -f index.sqlite3 || archivebox init
      archivebox add --parser url_list ${upd_flag} ${tag:+--tag \"$tag\"} \
        < '/data/discover/${base}'
    "
  done

  if (( !found )); then
    msg "Нет файлов для импорта: ${DATA_DIR}/discover/${pattern}
Сначала собери списки: ./abx.sh full ru|en|all (создаст urls_<lang>_all.txt)"
    return 0
  fi

  msg "Импорт завершён."
}

cmd_update(){
  require_bins; need_dirs; ensure_writable
  local tag="${1:-}"                 # ru | en | all/пусто
  local filterOpt=""
  [[ -n "$tag" && "$tag" != "all" ]] && filterOpt="--filter-type tag ${tag}"

  msg "ArchiveBox update ${filterOpt:-[all]}… (non-interactive)"
  abx_run_sh "
    set -eu
    cd /data/abx
    test -f index.sqlite3 || archivebox init
    # отвечаем 'n' на диалог resume и архивируем только незавершённые
    yes n | archivebox update ${filterOpt} --status unarchived -v
  "
  msg "update: done ${tag:-all}"
}

# ---------------- Router ----------------
case "${1:-}" in
  up)         shift; cmd_up "$@";;
  down)       shift; cmd_down "$@";;
  init)       shift; cmd_init "$@";;
  clean)      shift; cmd_clean "$@";;
  probe)      shift; cmd_probe "${1:-ru}";;
  discover)   shift; cmd_discover "${1:-ru}";;
  crawl)      shift; cmd_crawl "${1:-ru}";;
  full)       shift; cmd_full "${1:-ru}";;
  add)        shift; cmd_add "${1:-all}";;
  update)     shift; cmd_update "${1:-all}";;
  export)     shift; cmd_export "${1:-tree}" "${2:-hardlink}" "${3:-${ROOT_DIR}/${BASE_DOMAIN}}" "${4:-yes}";;
  *) cat <<'USAGE'
Usage:
  $0 up|down|init
  $0 probe [ru|en]     — рендер одной страницы + её ассеты
  $0 discover [ru|en]  — spider (wget) → urls_<lang>_spider.txt
  $0 crawl [ru|en]     — рендерный BFS (Playwright) → urls_<lang>_crawl.txt
  $0 full [ru|en|all]  — объединение + mirror (все ассеты) + by-title
  $0 add [ru|en|all]   — импорт urls_*_all.txt в ArchiveBox коллекцию
Env:
  CRAWL_DEPTH=${CRAWL_DEPTH}  CRAWL_MAX_PAGES=${CRAWL_MAX_PAGES}
  ALLOW_DOMAINS=${ALLOW_DOMAINS}
  EXCLUDE_DOMAINS=${EXCLUDE_DOMAINS}
  REJECT_REGEX=${REJECT_REGEX}
  USER_AGENT=${USER_AGENT}
  ACCEPT_LANGUAGE=${ACCEPT_LANGUAGE}
USAGE
  ;;
esac
