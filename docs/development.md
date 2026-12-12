[← Мастерская](../README.md)　/　[Обсуждения](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-modding/discussions)

# Карта исходников

## От кнопки до профиля

1. [Main.razor](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-launcher/blob/main/src/Anthology.Launcher/Main.razor) — найдите `SelectMo2ArchiveAsync`. Здесь запускается выбор архива.
2. [Mo2ArchiveInstaller.cs](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-launcher/blob/main/src/Anthology.Mo2.Core/Mo2ArchiveInstaller.cs) — `InspectArchive` различает обычный архив и FOMOD. `CommitInstall` переносит прошедшие проверку файлы в папку мода.
3. [Mo2ProfileManager.cs](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-launcher/blob/main/src/Anthology.Mo2.Core/Mo2ProfileManager.cs) — `AddOrEnableMod` обновляет список выбранного профиля. Порядок в `modlist.txt` обратен порядку в левой панели MO2.

## От скрипта до движка

[Минимальный скрипт](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-addon-template/blob/main/gamedata/scripts/anthology_hello.script) использует точку входа `on_game_start`. Для поиска методов игрового объекта начните с [регистрации в Lua](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-engine/blob/main/src/xrGame/script_game_object_script.cpp). Найдите строковое имя метода и перейдите к указанной рядом реализации C++. Для элементов интерфейса откройте [ui_export_script.cpp](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-engine/blob/main/src/xrGame/ui_export_script.cpp).

## Сетевое поведение

У кооператива [свои скрипты](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-coop/tree/main/xrRazom/gamedata/scripts) и [код синхронизации](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-coop/tree/main/src/xrGame/xrRazom). При описании проблемы отделите событие на стороне хоста от того, что появилось у клиента. Укажите совпадение версий и активных модов.

Инструкции по сборке находятся в README каждого проекта. Для изменений используйте собственную копию. Ссылку на конкретный коммит можно приложить к [обсуждению](https://github.com/A-N-T-H-O-L-O-G-Y-Team/anthology-modding/discussions).
