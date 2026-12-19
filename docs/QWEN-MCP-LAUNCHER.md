# Qwen MCP launcher: SSE retirement and STDIO boundary

## Статус

Старый опциональный SSE-лаунчер Script Catalog (`Start-Qwen-Fortis-MCP.ps1`,
`mcp-proxy`, `127.0.0.1:18765`) выведен из эксплуатации в исходниках SCC.
Файл `Start-Qwen-Fortis-MCP.ps1` теперь является fail-closed tombstone и при
запуске завершается ошибкой `FORTIS_QWEN_LEGACY_SSE_RETIRED`. Он не запускает
Python/uv, `mcp-proxy`, Docker или Desktop Commander и не открывает
TCP-listener. `TEXT-IMPORT-QWEN-MCP.txt` содержит только комментарии:
активной строки импорта больше нет.

Этот исходный этап не изменяет Windows, канонический `main` и не выполняет
публикацию или paired Windows update. Применение и приёмка выполняются
владельцем отдельно после review и merge.

## Что происходит при обновлении

`tools/Update-Windows-ControlCenter.ps1` (Preview по умолчанию) и обычный
`git pull --ff-only` Windows-клона получают fail-closed tombstone вместо
старого SSE-кода. Updater проверяет, что:

- `Start-Qwen-Fortis-MCP.ps1` — точный двухстрочный tombstone с маркером
  `FORTIS_QWEN_LEGACY_SSE_RETIRED`, а не активный launcher;
- `TEXT-IMPORT-QWEN-MCP.txt` не содержит активных строк импорта.

При нарушении update останавливается до компиляции и изменения shortcut.
Paired update сам не импортирует регистрации, не запускает и не перезапускает
скрипты. Локальный `%LOCALAPPDATA%\FortisRdgControlCenter\scripts\catalog.xml`,
`profiles.xml` и их `.bak` не переписываются автоматически: старая запись
`Qwen — Fortis MCP` может остаться видимой, но её запуск упирается в tombstone.
Владелец вручную удаляет Qwen-запись из активных `catalog.xml`/`profiles.xml`
через UI Script Catalog, проверяет, что Qwen-ссылки не остаются в активном
каталоге/профилях, и сохраняет исторические `.bak`/owner-local backup'ы
retirement; не восстанавливать старый launcher в активный клон или каталог.

## Обычный запуск Qwen и STDIO lifecycle

- Штатный запуск Qwen Desktop — обычным ярлыком/приложением без
  `--remote-debugging-*`; SCC не запускает Qwen и не добавляет CDP-флаги.
- Production MCP-транспорт — только STDIO, принадлежит `qwen-fortis/stdio`
  (`%LOCALAPPDATA%\Fortis\QwenStdioPilot`, `config\qwen-mcp-config.json`,
  `Manage-FortisQwenStdio.ps1`). Ручное `Allow in this chat` остаётся у
  владельца; автоодобрение и UI-модификации не возвращаются.
- SCC не изменяет `%LOCALAPPDATA%\Fortis\QwenStdioPilot`,
  `managed-state.json`, `tmp\runtime-lease.lock`, lifecycle mutex,
  Qwen-профиль/localStorage, approvals/logs, Guard/Tunnel или Docker. Он не
  закрывает и не перезапускает Qwen; lifecycle-мутаторы запускает только
  владелец при закрытом Qwen по правилам `qwen-fortis`.

## Проверка владельцем после отдельного обновления

1. До/после paired update — `tools\Update-Windows-ControlCenter.ps1` Preview;
   затем `-Apply` после review. Update не должен импортировать или запускать
   скрипты и не должен трогать Qwen STDIO state.
2. Проверить tombstone `Start-Qwen-Fortis-MCP.ps1` и отсутствие активных строк
   в `TEXT-IMPORT-QWEN-MCP.txt`; попытка запуска старой записи должна завершиться
   `FORTIS_QWEN_LEGACY_SSE_RETIRED` без listener `18765`/`mcp-proxy`/Docker.
3. Удалить старые Qwen-записи профилей/каталога в UI и проверить backup'ы.
4. Запустить Qwen обычным способом без CDP; `Manage-FortisQwenStdio.ps1 -Mode
   Verify` должен пройти; ручной STDIO MCP-запрос — работать; listeners
   `18765`/`19222` и CDP-флаги отсутствуют. Это Windows-проверка владельца,
   Linux static tests её не заменяют.
