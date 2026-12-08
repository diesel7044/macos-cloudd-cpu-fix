# cloudd ест 100% CPU на macOS: в кэше CloudKit не хватает индекса SQLite

[English](README.md) | **Русский**

`cloudd` — демон CloudKit, через который работают iCloud Drive, Сообщения в iCloud, Фото и другие службы. Он может часами держать около 100% CPU при почти нулевой сети. Синхронизация iCloud Drive между Маками при этом растягивается с секунд до часа.

Здесь описана причина и лежит маленький LaunchAgent для каждого пользователя, который её устраняет. Без root, без сторонних программ, используется только встроенный `/usr/bin/sqlite3`.

## Симптомы

- `cloudd` часами держит около 100% CPU (Мониторинг системы или `top`), а сетевого трафика почти нет.
- Файл, сохранённый в iCloud Drive, появляется на другом Маке через десятки минут, а то и позже.
- `sample <pid cloudd>` показывает занятый поток такого вида:

  ```
  sqlite3_step
    sqlite3VdbeExec
      sqlite3BtreeNext
        moveToChild → getAndInitPage → readDbPage → unixRead → pread
  ```

  Остальные потоки ждут в `_CKSQLDBSerializerLock` (очереди `PCSSQLCache`, `CKSQLiteDatabaseManager activityQueue`, `com.apple.cloudkit.global.*`).

Проверить у себя можно одной командой: `./check.sh`. Она ничего не меняет.

## Причина

`cloudd` ведёт для каждого пользователя кэш SQLite: `~/Library/Caches/CloudKit/cloudd_db/db`. Таблицы в нём названы числами, а таблица `TOC` сопоставляет им логические имена. Таблица с логическим именем `RecordCache` объявлена так:

```sql
CREATE TABLE '27' (containerID INTEGER, ..., recordData BLOB, recordID STRING, ...,
                   FOREIGN KEY(containerID) REFERENCES '24'(containerIDKey));
CREATE INDEX '27.index_recordID'       ON '27' (recordID);
CREATE INDEX '27.index_expirationDate' ON '27' (expirationDate);
```

На колонке `containerID` есть внешний ключ, но **индекса на ней нет**. Когда в родительской таблице (контейнеров) удаляется или перезаписывается строка, SQLite должна найти ссылающиеся на неё дочерние строки. Без индекса она делает это **полным перебором всей таблицы RecordCache**. Это описано в документации SQLite: [Foreign Key Support, §3 «Required and Suggested Database Indexes»](https://www.sqlite.org/foreignkeys.html#fk_indexes). Дочерние колонки внешнего ключа нужно индексировать, иначе каждое такое изменение родителя превращается в полный перебор таблицы.

RecordCache хранит содержимое записей прямо в таблице (`recordData BLOB`), поэтому легко дорастает до десятков мегабайт. `cloudd` постоянно перезаписывает строки контейнеров, и получается бесконечное чтение этой таблицы целиком. Это и есть цикл `sqlite3BtreeNext → pread` из стека выше. Пока он идёт, держится блокировка базы, которую ждут все остальные операции CloudKit.

Вдобавок **`cloudd` удаляет и заново создаёт таблицу RecordCache при каждом запуске после загрузки**, и номер таблицы каждый раз другой (например `27`, `9`, `12` или `105` на разных учётках). Поэтому разовый `CREATE INDEX` помогает только до перезагрузки.

### Замеры (одна пострадавшая учётка)

| | До | После индекса |
|---|---|---|
| CPU `cloudd` | ~99% часами | 0–24% через 20 секунд |
| Файл iCloud Drive с Мака на Мак | ~1 час | 65 секунд |
| RecordCache | 14 000 строк, 57 МБ | те же данные, теперь с индексом |

Эффект растёт с размером iCloud Drive: чем больше записей в кэше, тем дороже каждый перебор. На учётках с парой записей разницы не видно, но и ставить туда агент ничего не стоит.

## Решение

`local.cloudd-recordcache-index.plist` — LaunchAgent для каждого пользователя. Он запускается при входе и потом раз в 120 секунд и делает следующее:

1. Находит в `TOC` текущий номер таблицы RecordCache.
2. Если индекс `<таблица>.index_containerID_recordID` уже есть, выходит. Это два крошечных запроса на чтение.
3. Иначе выполняет:

   ```sql
   CREATE INDEX IF NOT EXISTS '<таблица>.index_containerID_recordID' ON '<таблица>' (containerID, recordID);
   ```

Если базы или таблицы нет (например, Apple поменяла схему), агент ничего не делает. Вся логика — однострочник `/bin/sh -c` прямо внутри plist, так что точно видно, что он делает. Работает с фоновым приоритетом (`Nice 10`, `LowPriorityIO`).

### Установка

Запустить от **каждого пользователя, который вошёл в iCloud** на этом Маке. sudo не нужен.

```sh
git clone https://github.com/diesel7044/macos-cloudd-cpu-fix.git
cd macos-cloudd-cpu-fix
./install.sh
```

### Проверка

```sh
./check.sh
```

Пример вывода:

```
macOS 26.7.3 (25G342), user alice
cloudd pid 643, CPU 4.0%
RecordCache = table '27', 14827 rows, FOREIGN KEY(containerID) REFERENCES '24'
Index on (containerID, recordID): present
LaunchAgent: loaded ( runs = 3; last exit code = 0;)
```

### Разово, без агента

Эта команда создаёт индекс один раз. После перезагрузки он пропадёт.

```sh
db="$HOME/Library/Caches/CloudKit/cloudd_db/db"
t=$(sqlite3 -readonly "file:$db?mode=ro" "select dbTableName from TOC where logicalTableName='RecordCache'")
sqlite3 -cmd ".timeout 15000" "$db" "CREATE INDEX IF NOT EXISTS '$t.index_containerID_recordID' ON '$t' (containerID, recordID);"
```

### Удаление

```sh
./uninstall.sh
```

Индекс останется, пока `cloudd` не пересоздаст таблицу при следующей перезагрузке.

## Это безопасно?

- Меняется только **кэш** (`~/Library/Caches/...`), который `cloudd` и так восстанавливает с сервера.
- Индекс только добавляется: данные не меняются, SQLite обновляет его сама. `cloudd` лишний индекс не мешает, а при следующем запуске он всё равно удалит таблицу целиком.
- `cloudd` не останавливается, не перезапускается и не замедляется. Данные в iCloud не затрагиваются.
- Запись идёт через обычные блокировки SQLite, с ожиданием до 15 секунд.

Это всё равно **обход бага в коде Apple**. Правильное исправление — чтобы Apple объявила индекс в схеме. Если вас это задело, отправьте отчёт через [feedbackassistant.apple.com](https://feedbackassistant.apple.com) и укажите, что у внешнего ключа `RecordCache.containerID` нет индекса.

## Проверено на

- macOS 26.7.3 Tahoe (25G342), cloudd 2360.120.4
- macOS 27.0.1

## Лицензия

MIT
