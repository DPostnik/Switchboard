# Switchboard Web Redesign — «Было / Станет» (визуальные макеты до кода)

Визуальные макеты нового дизайна Switchboard Web для **телефона (`390×844`)** и **десктопа (`1280×800`)**, собранные по требованиям [USER_WORKFLOWS.md](../guides/USER_WORKFLOWS.md) (§4, §6) и аудиту `WEB_UX_INVENTORY.md` (коммит `9cd590e`).

Код продакшена в `Web/src/` не изменён. Все 25 PNG-макетов лежат в `media/web-redesign-mockups/`.

---

## Сводка изменений «Было / Станет»

| # | Область | Было (аудит `9cd590e`) | Станет (новый дизайн) |
|---|---|---|---|
| **1** | **HandoffCard** | На телефоне карточка занимает `658 px`, `.dock` раздувается до `820 / 844 px`, лента чата сжимается до `0 px` и не скроллится. | Компактная 1-строчная **пилюля** (`~56 px`) над полем ввода (`Запустить` / `Настроить` / `×`). Чат скроллится на 100%. Полное редактирование открывается в **bottom sheet** (телефон) / **модалке** (десктоп). |
| **2** | **HandoffPlanCard** | Авто-раскрывается при паузе/отсчёте в блок на `800 px` с множеством дропдаунов и чекбоксов прямо в ленте. | Компактная **пилюля плана** (`Шаг 1/3 · На паузе · [Дальше] [Шаги]`) без авто-раскрытия. Управление шагами и автопродвижением вынесено в отдельный **sheet / модалку**. |
| **3** | **ApprovalCard & QuestionCard** | Занимают 55–70% экрана телефона, нельзя свернуть, чтобы перечитать контекст чата выше; 4 кнопки подтверждения переносятся в 2–3 ряда. | Добавлена кнопка **«Свернуть»** в шапке обеих карточек (сворачивается в 1-строчную янтарную пилюлю над композером). `<pre>` команды ограничен по высоте; кнопки собраны в компактную 2-уровневую сетку. |
| **4** | **Главный экран Обзора и Решения** | Пустой экран `#/` по умолчанию; чипы проектов занимают несколько строк; плотные мини-карточки «Ждёт тебя»; нет чата Координатора Обзора. | **Обзор** открывается по умолчанию. Компактный дропдаун `Все проекты ▾`. Сверху — чистый **баннер решений** (`3 решения ждут → Начать`), открывающий **фокусную модалку «1 решение за раз»** с полем уточнения. **Координатор Обзора** доступен прямо на главном экране (вкладка + быстрая строка ввода на телефоне, правая колонка на десктопе). |
| **5** | **Мобильная навигация и Настройки** | В шторке: отдельный пункт «Найти в архиве» (тратит токены агента), `MacCard`, `VersionInfo`, нижний бар `На связи` + иконки темы/языка/пушей/выхода и лишний пустой отступ снизу. | Вверху — мгновенный **0-token поиск** по чатам и архиву (`⌘K` на десктопе), компактный фильтр проектов. Тема, Язык, Push, Хост/Версия и Выход вынесены на отдельный экран **Настройки**. Нижний бар «На связи» и пустой отступ убраны. |
| **6** | **Новый чат и чистый экран чата** | `Новый чат` не даёт выбрать проект и тихо залипает на `super-wiki`. В активном чате шумит таймер `8м 30с` в карточке прогресса и строке статуса. | В `Новый чат` добавлен явный, заметный **выбор проекта** перед отправкой. Из чата убран шумный таймер `8м 30с`; в шапке телефона второстепенные действия убраны в меню `⋯`. |

---

## Галерея новых макетов (Телефон `390×844` / Десктоп `1280×800`)

### 1. HandoffCard: компактная пилюля + sheet редактирования
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![Handoff Pill Phone](../media/web-redesign-mockups/04-handoff-pill-phone.png) | ![Handoff Pill Desktop](../media/web-redesign-mockups/04-handoff-pill-desktop.png) |
| ![Handoff Sheet Phone](../media/web-redesign-mockups/05-handoff-sheet-phone.png) | ![Handoff Sheet Desktop](../media/web-redesign-mockups/05-handoff-sheet-desktop.png) |

### 2. HandoffPlanCard: компактная пилюля + sheet шагов и автопродвижения
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![Plan Pill Phone](../media/web-redesign-mockups/06-handoff-plan-pill-phone.png) | ![Plan Pill Desktop](../media/web-redesign-mockups/06-handoff-plan-pill-desktop.png) |
| ![Plan Sheet Phone](../media/web-redesign-mockups/07-handoff-plan-sheet-phone.png) | ![Plan Sheet Desktop](../media/web-redesign-mockups/07-handoff-plan-sheet-desktop.png) |

### 3. Сворачиваемые ApprovalCard и QuestionCard в доке
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![Approval Phone](../media/web-redesign-mockups/08-dock-approval-phone.png) | ![Approval Desktop](../media/web-redesign-mockups/08-dock-approval-desktop.png) |
| ![Question Phone](../media/web-redesign-mockups/09-dock-question-phone.png) | ![Question Desktop](../media/web-redesign-mockups/09-dock-question-desktop.png) |

**Свёрнутое состояние в пилюлю (телефон):**
![Collapsed Approval Pill Phone](../media/web-redesign-mockups/09b-dock-collapsed-phone.png)

### 4. Новый главный экран Обзора, Координатор и фокусная модалка «1 решение за раз»
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![Overview Phone](../media/web-redesign-mockups/01-overview-home-phone.png) | ![Overview Desktop](../media/web-redesign-mockups/01-overview-home-desktop.png) |
| ![Decisions Modal Phone](../media/web-redesign-mockups/03-decisions-modal-phone.png) | ![Decisions Modal Desktop](../media/web-redesign-mockups/03-decisions-modal-desktop.png) |

**Вкладка «Координатор» на мобильном главном экране:**
![Overview Coordinator Phone](../media/web-redesign-mockups/02-overview-coordinator-phone.png)

### 5. Чистая мобильная навигация, 0-token поиск и экран Настроек
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![Mobile Drawer](../media/web-redesign-mockups/10-nav-drawer-search-phone.png) | ![Settings Desktop](../media/web-redesign-mockups/11-settings-desktop.png) |
| ![Settings Phone](../media/web-redesign-mockups/11-settings-phone.png) | *(Десктоп-сайдбар без «Найти в архиве» и «На связи» виден на экране Обзора выше)* |

### 6. Новый чат с явным выбором проекта и чистый чат без таймера `8м 30с`
| Телефон (`390×844`) | Десктоп (`1280×800`) |
|---|---|
| ![New Chat Phone](../media/web-redesign-mockups/12-new-chat-phone.png) | ![New Chat Desktop](../media/web-redesign-mockups/12-new-chat-desktop.png) |
| ![Clean Chat Phone](../media/web-redesign-mockups/13-chat-clean-phone.png) | ![Clean Chat Desktop](../media/web-redesign-mockups/13-chat-clean-desktop.png) |
