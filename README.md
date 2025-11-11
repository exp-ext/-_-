# abx.sh

Скрипт для «умного» офлайна **revelation.direct**:  
**wget‑spider → Playwright‑crawl → merge → wget‑mirror (WARC) → ArchiveBox import → экспорт дерева по URL**.

---

## Требования

- Linux/macOS, `bash`
- `wget`, `python3`
- Docker + Docker Compose
- Интернет (опц. прокси через `HTTP_PROXY` / `HTTPS_PROXY`)

---

## Быстрый старт

```bash
# 1) Инициализируем сборку и создаем каталог
./abx.sh up

# 2) Инициализируем коллекцию ArchiveBox и профиль Chrome
./abx.sh init

# Полный ресет со сносом cookies:
ABX_KEEP_COOKIES=0 ./abx.sh init

```

### Собираем все ссылки

```bash
# 3) Собираем и зеркалим сайт  (ru|en|all)
./abx.sh full all

# 4) Импортируем все URL в ArchiveBox (ru|en|all)
./abx.sh add all

# 5) Делаем человеко-логичный экспорт архива на уровень проекта
./abx.sh export           # по умолчанию: дерево, копии в ./revelation.direct
```

### Скопируй и выполни это в корне проекта если full all выдаст ошибку

```bash
# a) Перекладываем монтирование и пути /work/abx_data -> /work
sed -i -E '
  s|COOKIES_FILE_PLAY="/work/abx_data/cookies/\$\{BASE_DOMAIN\}\.cookies\.txt"|COOKIES_FILE_PLAY="/work/cookies/${BASE_DOMAIN}.cookies.txt"|;
  s|-v "\$\{DATA_DIR\}:/work/abx_data"|-v "${DATA_DIR}:/work"|g;
  s|-w "/work/abx_data/tmp"|-w "/work/tmp"|g;
  s|NODE_OUTDIR="/work/abx_data/discover/|NODE_OUTDIR="/work/discover/|g;
  s|NODE_COOKIES="/work/abx_data/cookies/|NODE_COOKIES="/work/cookies/|g;
  s|/work/abx_data/tmp/|/work/tmp/|g
' ./abx.sh

# b) Убираем зависающие npm config set proxy/https-proxy
sed -i -E '/npm -s config set proxy/d; /npm -s config set https-proxy/d' ./abx.sh
```

---

## Команды

### 1) Базовые

- `./abx.sh up`  
  Поднимает контейнеры `archivebox` и `novnc` (тихо).

- `./abx.sh down`  
  Останавливает все контейнеры compose (тихо).

- `./abx.sh init`  
  Готовит коллекцию **ArchiveBox** в `abx_data/abx`:
  - Создаёт `ArchiveBox.conf` (HEADLESS, WARC, отключены SingleFile/Readability/Mercury).
  - Создаёт профиль Chrome: `abx_data/chrome_insecure/Default`.
  - Запускает `archivebox init` в `/data/abx`.

---

### 2) Диагностика одной страницы

- `./abx.sh probe [ru|en]`  
  Рендерит главную через **Playwright** (HTML + скриншот + список ссылок) и качает её ассеты через **wget**.  
  Вывод: `abx_data/probe_<lang>/`.

---

### 3) Поиск ссылок (список страниц)

- `./abx.sh discover [ru|en]`  
  **wget --spider** собирает внутренние ссылки на глубину `CRAWL_DEPTH`.  
  Вывод: `abx_data/discover/urls_<lang>_spider.txt` (и лог в `abx_data/tmp/`).

- `./abx.sh crawl [ru|en]`  
  Рендерный BFS‑паук на **Playwright** (JavaScript‑страницы, с учётом прокси/кук).  
  Вывод: `abx_data/discover/urls_<lang>_crawl.txt`.

---

### 4) Полный цикл зеркала

- `./abx.sh full [ru|en|all]`  
  Делает:
  1) `discover` (если нужно)  
  2) `crawl` (если нужно)  
  3) Объединяет списки в `urls_<lang>_all.txt` (чистит UTM‑параметры).  
  4) **wget‑mirror**: качает каждую страницу **с её ассетами**, складывает WARC‑файлы.  

  Вывод:  
  - списки: `abx_data/discover/urls_<lang>_all.txt`  
  - зеркало: `abx_data/mirror_<lang>/wget/`  
  - по заголовкам: `.../by-title/`  
  - WARC: `.../site_<lang>-*.warc.gz`

---

### 5) Импорт в ArchiveBox

- `./abx.sh add [ru|en|all|<путь_к_файлу>]`  
  Импортирует `urls_*_all.txt` в коллекцию `abx_data/abx`:
  - Парсер: `--parser url_list`
  - Глубина: `--depth 1` (подтянет ссылки на PDF/медиа со страницы)
  - Режим: `--update` (обновит уже импортированные)
  - Экстракторы: `--extract wget --extract warc --extract pdf --extract media`
  - Авто‑тег по языку файла (`--tag ru|en`)

> ⚠️ Параметр `--url-allowlist` **не поддерживается** в `0.7.3`. Фильтрацию доменов для **wget‑mirror** настраивайте через `ALLOW_DOMAINS` / `EXCLUDE_DOMAINS` (см. ниже).

---

### 6) Витрина «по URL»

- `./abx.sh byurl [tree|last2]`  
  Строит симлинки на **главные ресурсы снапшотов** из `abx_data/abx/archive`:

  - `tree` — дерево `host/seg1/seg2/.../leaf.ext`  
  - `last2` — файл `[последние_2_сегмента_URL].ext` (плоский каталог)

  Вывод по умолчанию: `abx_data/abx/by-url-<mode>` (если нет прав в `abx_data/abx`, то в `abx_data/by-url-<mode>`).

---

### 7) Экспорт архива на уровень проекта

- `./abx.sh export [layout] [mode] [dest]`  
  Делает человеко‑читабельную копию **в корень проекта**, папка — именем домена:

  - `layout`: сейчас поддерживается `tree` (дерево из URL‑пути)  
  - `mode`:
    - `copy` *(по умолчанию)* — **полные копии**; владелец — твой пользователь
    - `link` — симлинки
    - `hardlink` — жёсткие ссылки (экономит место, **но** должен быть тот же файловый раздел)
  - `dest`: путь назначения, по умолчанию: `./<BASE_DOMAIN>`

  Структура:  
  `./revelation.direct/<seg1>/<seg2>/.../<timestamp>/**` — полный снапшот (HTML, WARC, PNG, PDF, media и т.д.)

Примеры:

```bash
# Полные копии (рекомендуется для передачи/бэкапа)
./abx.sh export

# Симлинки (экономит место)
./abx.sh export tree link

# Жёсткие ссылки (тот же FS)
./abx.sh export tree hardlink

# В произвольную папку
./abx.sh export tree copy /mnt/archive/revelation.direct
```

---

## Переменные окружения

Можно переопределять перед вызовом скрипта:

- `CRAWL_DEPTH` — глубина паука (по умолчанию 4)  
- `CRAWL_MAX_PAGES` — лимит на пауке Playwright (по умолчанию 500)  
- `ALLOW_DOMAINS` — разрешённые домены для `wget` (зеркало/ассеты)  
- `EXCLUDE_DOMAINS` — исключённые домены  
- `REJECT_REGEX` — отбрасываемые query‑параметры (UTM/метки)  
- `USER_AGENT`, `ACCEPT_LANGUAGE`  
- Прокси: `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` (для crawl/Playwright; `wget` использует свои env)  
- Базовые URL: `BASE_URL_RU`, `BASE_URL_EN`  
- Базовый домен: `BASE_DOMAIN`

Пример:

```bash
CRAWL_DEPTH=5 CRAWL_MAX_PAGES=800 \
HTTP_PROXY=http://user:pass@host:port \
HTTPS_PROXY=http://user:pass@host:port \
./abx.sh full all
```

---

## Где что лежит

- `abx_data/abx/` — коллекция ArchiveBox (`index.sqlite3`, `archive/<timestamp>/...`)  
- `abx_data/discover/` — списки URL (`urls_*_spider.txt`, `urls_*_crawl.txt`, `urls_*_all.txt`)  
- `abx_data/mirror_<lang>/wget/` — зеркала по спискам (включая `by-title` и `*.warc.gz`)  
- `abx_data/chrome_insecure/Default` — профиль Chromium для рендеринга  
- `abx_data/tmp`, `abx_data/logs`, `abx_data/cookies`

---

## Типовые сценарии

**Полный архив RU+EN, импорт и экспорт:**

```bash
./abx.sh full all
./abx.sh add all
./abx.sh export            # ./revelation.direct/...
```

**Только «по URL» витрина симлинками:**

```bash
./abx.sh byurl tree
./abx.sh byurl last2
```

---

## Подсказки и трблшутинг

- **Права/пермишены**: если видишь `Permission denied` в `abx_data`, приведи права:

  ```bash
  sudo chown -R "$USER:$USER" abx_data
  chmod -R u+rwX,go+rwX abx_data
  ```

- **PDF/медиа не подтягиваются** при `add`: убедись, что у тебя `--depth 1` и включены экстракторы `wget/warc/pdf/media`. Если файлы на других доменах — добавь их в `ALLOW_DOMAINS` и перекачай через `full`.

- **ArchiveBox CLI ключи**: используем совместимые с 0.7.3 (например, `--url-allowlist` здесь отсутствует).

- **Прокси**: для Playwright‑crawl прокси берётся из `HTTP_PROXY/HTTPS_PROXY`.

- **Куки**: положи Netscape‑cookies в `abx_data/cookies/<BASE_DOMAIN>.cookies.txt` — их подхватят и `wget`, и Playwright.

---

## Лицензия / авторство

Скрипты и инструкции — для внутреннего использования проекта по архивации сайта revelation.direct. Допиливай под свои нужды 🙂
