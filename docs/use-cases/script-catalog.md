# Script Catalog

## UC-SCC-001

**Когда:** добавить/обновить/проверить сценарий Script Catalog.

**Цель:** запускать зарегистрированные действия через текущие source/permissions,
не создавать вторую реализацию native Tunnel worker.

**Как:** проверить [README](../../README.md), [Script Catalog source](../../ScriptCatalog.cs)
и [script runner](../../Script-Runner.ps1). Различать регистрацию, Preview и
реальный запуск. Запуск Windows/Tunnel требует отдельной owner авторизации.
Worker chain/Guards являются исходниками `tunnel`, не SCC. Не переносить
в Use Case все каталожные поля или идентификаторы зарегистрированных скриптов.

**Browser Mirror:** новый `Fortis-Mirror-Browser.ps1` — тонкий адаптер
к Windows-клону `docke-windows-mirror/main`; точная одна строка импорта —
`TEXT-IMPORT-MIRROR-BROWSER.txt`, режим `window`, чтобы видеть URL с
одноразовой сессией и ошибки запуска. Старый зарегистрированный путь
Fortis-Windows-Mirror-Status.ps1 теперь по умолчанию открывает тот же Browser.
Явные -Cli/-Notify сохраняют legacy отчёт. Ранее записанную регистрацию
владелец вручную переводит через «Изменить» в «Своё окно»; каталог сам
не мигрирует, новая регистрация не обязательна, службы не перезапускаются.
Импорт в локальный `%LOCALAPPDATA%` выполняет владелец через интерфейс, он
не происходит из Git и не запускает скрипт. `-OpenBrowser` открывает локальный
read-only UI, без fetch/pull/сервисов/активации Gateway.

**Mirror Gateway HTTPS READ:** отдельная ручная запись `window` из
`TEXT-IMPORT-MIRROR-GATEWAY-READ.txt` ведёт в тонкий
`Fortis-Mirror-Gateway-Read.ps1`. Первое нажатие сохраняет только пути к
существующим защищённым файлам, не запускает listener. Следующее нажатие
проверяет точный Mirror source/ACL и стартует штатный GET-only HTTPS/443 в
видимом окне; `-Status` не делает сетевой запрос. Это не Browser Pull,
Windows service, credential provisioning или Gateway Apply.

**Gitleaks:** отдельная ручная запись `window` из
`TEXT-IMPORT-GITLEAKS.txt` → `Start-GitleaksScanner.cmd`, не в preset.
`cmd` не ослабляет PowerShell Execution Policy. Подробности офлайн-сканирования,
приватных JSON и Windows-проверки: [Gitleaks](../GITLEAKS-SCANNER.md).

**Готово:** exact registered item и допустимый runtime/Preview подтверждены,
отсутствие выполнения не подменено успешной регистрацией.

**Qwen MCP (SSE retired):** former optional
[`Start-Qwen-Fortis-MCP.ps1`](../../Start-Qwen-Fortis-MCP.ps1) is a fail-closed
tombstone (`FORTIS_QWEN_LEGACY_SSE_RETIRED`), and
[`TEXT-IMPORT-QWEN-MCP.txt`](../../TEXT-IMPORT-QWEN-MCP.txt) has no active
import record. Existing Script Catalog entries, profile references and backups
are cleaned by the owner in UI; paired updates verify the tombstone and never
re-register or start the old SSE launcher. Production Qwen MCP is the STDIO
route owned by `qwen-fortis/stdio`: обычный запуск Qwen без CDP, ручные
разрешения, без автоодобрения/UI-модификаций; SCC не изменяет STDIO
lifecycle/state. See [Qwen retirement](../QWEN-MCP-LAUNCHER.md).

**OpenCode Lifecycle:** отдельные manual-записи `OpenCode-Status` (hidden),
`OpenCode-Start`, `OpenCode-Stop`, `OpenCode-Recover` (window) из
[`TEXT-IMPORT-OPENCODE-LIFECYCLE.txt`](../../TEXT-IMPORT-OPENCODE-LIFECYCLE.txt).
Управляют только OpenCode Server в `fortis-repo-test` и HTTPS proxy
`127.0.0.1:14096`; не создают оркестратор/профили и не меняют Docker/Repo.
Группировка подключений — только существующие **Профили** Script Catalog;
штатная остановка OpenCode — отдельная операция `OpenCode-Stop`, не generic
Stop. Границы, legacy-переход и проверки:
[`OPENCODE-LIFECYCLE.md`](../OPENCODE-LIFECYCLE.md). Live-установка и
регистрация остаются отдельным owner-controlled действием.

**Effective Work Dashboard (App):** new Dashboard app (browser-tab primary
Node 22 loopback host under `fortis-workspace\effective-work\app`) uses
separate manual `window` entry `Effective Work — Dashboard (App)` from
[`TEXT-IMPORT-EFFECTIVE-WORK-APP.txt`](../../TEXT-IMPORT-EFFECTIVE-WORK-APP.txt)
→ `Effective-Work-Dashboard-App.ps1`, which delegates to the owning
`effective-work\app\scripts\Start-DashboardApp.ps1 -Docker` in the sibling
`%USERPROFILE%\Repos\fortis-workspace` clone. Owner prerequisites: Mirror Pull
`fortis-workspace` merged `main` and Node.js 22+ (`node.exe` or `EW2_NODE_BIN`);
committed text `dist/` + Node host make normal launch work with no Electron
artifact download, SHA256 digest, npm install/build or re-import. Normal launch
opens the default browser tab and keeps host alive while console/SCC window is
active; legacy on 18760 triggers explicit coexistence/503 guard. The adapter
never pulls/builds/downloads/installs or changes Docker; optional legacy
Electron packaged fallback is explicit `-Electron` only, and `-ForceLegacy` /
the old `Effective Work — Dashboard` entry remains legacy rollback. Normal
updates are Mirror Pull + click (no artifact refresh required); no auto-update
is claimed.

**Профили:** из «Профили» выбрать набор зарегистрированных ID и сохранить
`profiles.xml`. При групповом запуске/остановке выполняется только явно
подтверждённое действие для каждого выбранного ID, без создания регистраций
и без автозапуска. Уже достигнутое состояние пропускается; недостоверный
процесс не завершается. Runtime/Windows acceptance остаётся отдельной.
