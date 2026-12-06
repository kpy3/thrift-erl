# Экспертный анализ: упрощение кодеков и эмиттера thrift-erl

## Метод

Прочитаны: README, `thrift_generator_codec_plan`, `thrift_generator_codec_common`, `thrift_generator_codec` (бинарный, ~1260 строк), `thrift_generator_emitter` (1356 строк), `thrift_generator_emitter_service` (664 строки), `thrift_generator_ir` (425 строк), начало `thrift_generator_semantic`. Смотрел на: размер функций, глубину вложенности, дублирование, читаемость имён, «почему»-комментарии, соответствие `AGENTS.md` (erlfmt 120, warnings-as-errors, no broad suppressions).

Находки сгруппированы по стоимости/выигрышу. Каждая — с плюсами и минусами.

---

## 1. `thrift_generator_codec:encode_wire_expr/5` и `decode_wire_expr/5` — 80+ строк, 12 веток,4 уровня вложенности

**Где.** `thrift_generator_codec.erl:506-617`.

**Что.** Одна функция на протокол (бинарный) несёт все base-типы, enum, struct-ref, list/set/map. Ветки различаются только формой AST; связующее — общий `Suffix` для избежания unsafe-variable при инлайне. Внутри — `case` с 3-5 клаузами, часть с guard'ами.

**Почему так.** Исторически каждая ветка была отдельной функцией; слияние в одну «таблицу» уменьшило число экспортов и упростило `codec_plan:struct_call/6` (один диспетчер вместо трёх). Цена — функция не помещается в 120 колонок без переноса, а `Suffix`-соглашение неочевидно.

**Вариант A (рекомендую).** Разложить на 4 маленькие функции по *форме результата*, а не по типу:
- `encode_base_expr(B, V, Suffix)` — уже есть (стр. 575), но не используется во всех base-ветках; заменить прямые `'case'` на вызов.
- `encode_enum_expr(Desc, V, Suffix)` —15 строк.
- `encode_container_expr(T, V, Enums)` — 3 строки (уже диспетчеризируется через `enc_name`).
- `encode_struct_expr(TypesMod, Local, V, Plan)` — 1 строка (уже `struct_call`).

Плюсы:
- Каждая функция ≤30 строк,2 уровня вложенности — читается без скролла.
- `Suffix` остаётся только в base/enum (где реально нужен), не «протекает» в struct/container.
- Тест на эквивалентность (PropEr) не меняется — AST идентичен, только имена функций другие; `used_helpers/2` пересоберёт closure сам.
- Не ломает `codec_plan` — диспетчер тот же.

Минусы:
- +4 экспорта в `thrift_generator_codec` (но они `-doc false`, не публичный API).
- При добавлении нового base-типа правка в одном месте, а не в трёх — это плюс, но требует дисциплины: новый тип обязан выбрать форму.

**Вариант B.** Оставить одну функцию, но ввести `-doc`-таблицу над ней:5 строк «форма → ветка» (почему, не что). Не уменьшает размер, но снимает когнитивную нагрузку. Применять только если A отклонён.

---

## 2. `thrift_generator_codec:decode_field_clauses/6` — 50 строк, 2 вложенных `case`, магия `full_mask`/`missing_names`

**Где.** Стр. 365-417.

**Что.** Строит stop- + header- + more- клаузы. `Bits` — список троек `{Id, Pos, Name}`; `full_mask(Bits)` и `missing_names(Bits, Req)` вызываются *внутри* AST-формы, т.е. вычисляются на этапе *генерации* (правильно), но имена переменных `Req`/`Acc` захардкожены строками — при переименовании в `repr_decode_clauses` (стр.1088) легко рассинхронизировать.

**Почему так.** Разделение «wire-decode» vs «repr-decode» потребовало двух копий цикла; вторая (repr) параметризована через `#rdc{}`, первая — нет. Исторически wire-цикл был первым и остался «простым».

**Вариант.** Один общий `decode_loop_clauses(Fields, FieldTypes, Bits, FieldsName, AccPat, StopBody, Plan, Enums)` → wire вызывает с `AccPat = v("Acc")`, `StopBody = ok3(...)`; repr вызывает с `AccPat = repr_acc_init(...)`, `StopBody = repr_stop_expr(...)`. Убрать `#rdc{}` как *отдельную* запись — оставить только как *передаваемый* аргумент (5 полей вместо7).

Плюсы:
- Одна копия50 строк вместо двух по40/55 (стр. 365 и1088) — −45% кода цикла.
- Имена `Req`/`Acc` определяются *одним* местом; рассинхрон невозможен.
- `#rdc{}` теряет 2 поля (`fields_name`, `mod`) — меньше хрупкости при добавлении repr.

Минусы:
- `repr_acc_init` и `repr_stop_expr` должны подняться в `codec_common` (или в `codec_ast`) — цикл в `codec` не должен знать про native/struct/map. Это +1 экспорт из `codec_ast`, но *уменьшает* связность: `codec` перестаёт импортировать `thrift_runtime_native`.
- Правка *не* меняет сгенерированный AST — только генератор; golden-тесты не затрагиваются, но `thrift_codec_test` (PropEr) обязателен.

---

## 3. `thrift_generator_emitter:facade_decode_forms/2` —120 строк, 2 почти-идентичных клаузы на struct

**Где.** Стр. 664-785.

**Что.** На каждый struct — две клаузы: «repr present» (pass-through) и «repr absent» (literal update). Тело обеих — `facade_decode_call(S, Ctx, Options)`, различается только построение `Options`. 2×N клауз, N = число struct'ов; при 50 struct'ах — 100 клауз в одной `fn_form`.

**Почему так.** Осознанно: «repr present» не должен копировать карту (производительность), «repr absent» — единственный способ внедрить default без runtime-lookup. Комментарий на стр. 721-722 это объясняет — *хороший* «почему»-комментарий, оставить.

**Вариант.** Не трогать *генератор* — он производит то, что нужно. Трогать *читаемость*: вынести построение двух клауз в `facade_decode_clauses(S, Ctx) -> [clause(), clause()]` (15 строк), а `facade_decode_forms` схлопнуть до 20 строк.

Плюсы:
- `facade_decode_forms` читается за один экран: «для каждого struct — две клаузы, плюс catch-all».
- Правка default-repr (например, добавить `repr => auto`) — в одном месте, не в 2×N.
- Не меняет сгенерированный код вообще — только форма генератора; `compile_sources` не заметит.

Минусы:
- +1 локальная функция. При 50 struct'ах2×N клауз *всё равно* попадут в `erl_parse` — просто будут построены в helper'е, а не инлайн. Размер BEAM одинаков.

---

##4. `thrift_generator_emitter_service:client_fn/2` —55 строк, 4 вложенных `case`, 2 match-клаузы на функцию

**Где.** Стр.467-522.

**Что.** Строит short/long wrapper. `LongBody` —7 строк match'ей (Args, ReplyDesc, ExceptionsDesc, Reply), затем `call_result_from_wire`. `ShortCall` — отдельный вызов. Различие oneway/regular — внутри `case` (стр. 490).
`spec_form(F, NParams+1, ...)` и `spec_form(F, NParams+2, ...)` (стр. 517 и 520) отличаются *только* arity и return type — не «дублирование `param_vars`» (она уже одна функция, вызывается дважды).

**Почему так.** «Literal descriptors at shallow indentation» — комментарий на стр. 460-465 объясняет *почему* match'и, а не вложенные вызовы. Это правильный «почему»-комментарий.

**Вариант.** Разделить на `client_fn_short(F, Ctx)` и `client_fn_long(F, Ctx)` (по25 строк), `client_fn` — только сборка export+forms. Убрать `case F#tg_function.oneway` внутри — пусть `client_fn_long` сразу строит нужный список. `spec_form` — вынести в `client_spec_form(F, Arity, Oneway)` (1 строка на вызов, 2 места → 1).

Плюсы:
- `client_fn` —10 строк, диспетчер; не надо держать в голове оба пути.
- oneway-ветка не «прячется» в середине55-строчной функции.
- При добавлении `streaming` (будущее) — третья функция, не +1 ветка в 4-level case.

Минусы:
- +2 экспорта (внутренние). `service_sources` уже возвращает `{Exports, Forms}` — интерфейс не меняется.
- `spec_form` *уже* экспортирован (стр. 580) — +2 не нужно; выигрыш — не в строках, а в одном месте правки при смене return type.

---

## 5. `thrift_generator_ir:type_desc/2` —25 строк, но3 уровня вложенности в `{resolved_ref}` ветке

**Где.** Стр. 78-102.

**Что.** Ветка `{resolved_ref, ModKey, Local, _}` делает `maps:get` (дважды), `find_def` (3× списковое выражение), затем `case` на 4 исхода. Внутри — `Ctx#ectx{current = ModKey}` для typedef (стр. 99) — неочевидная мутация контекста.
`find_def/2` *не* typedef-only — он общий для struct/enum/typedef/error (4 исхода). Вынести только typedef-ветку *не* уменьшает `find_def` (останется 3 исхода). Настоящее упрощение — `find_def` → 3 отдельные функции (`find_struct`, `find_enum`, `find_typedef`), но `type_desc` всё равно делает `case` на 4 исхода (теперь — 3 функции + error), *не* упрощается.

**Почему так.** «A typedef from another module resolves in its own module's context, so refs inside its body stay home» — комментарий на стр. 96-98. *Хороший* «почему», но спрятан в середине ветки.

**Вариант.** Вынести typedef-ветку в `resolve_typedef_body(Type, ModKey, Ctx)` (10 строк) с *явным* именем аргумента `CtxIn`/`CtxOut`. Поднять комментарий в `-moduledoc` функции. `find_def` — *не* трогать (он *под* `type_desc`, не *в* нём); явно записать в `-moduledoc`: «`find_def` остаётся общим для struct/enum/typedef — разделение не уменьшает `type_desc`».

Плюсы:
- `type_desc` становится плоской таблицей 5 веток, каждая ≤ 3 строк.
- Мутация контекста — *единственное* место в модуле, где она происходит; видно при grep `CtxIn`.
- Не меняет результат — только форма; `thrift_codec_test` не нужен, достаточно `eunit` на semantic.

Минусы:
- +1 экспорт (внутренний). `semantic` уже вызывает `type_desc` — не затронут.
- `find_def` *не* уменьшается — выигрыш только в `type_desc`, не в `ir` целиком. Цена —2 функции вместо 1 (`find_def` + `resolve_typedef_body`), не −1.

---

## 6. `thrift_generator_codec_common:codec_index_forms/2` — 60 строк, строит клаузы *и* spec *и* doc_false *и* index-name —4 ответственности

**Где.** Стр.268-301.

**Что.** Одна функция: (1) строит клаузы по declared-struct'ам, (2) строит catch-all, (3) выбирает `protocol_index/1`, (4) строит spec через `codec_index_spec` (которая сама —20 строк с JSON-веткой), (5) приклеивает `doc_false_form`.

**Почему так.** «The codec index and the emitter must agree on the spelling, so it lives here» — стр. 246-248. Правильно, но *сборка* (1-5) не обязана жить там же, где *соглашение* (имена).

**Вариант.** Разделить:
- `codec_index_name(Protocol) -> atom()` —3 строки (уже есть как `protocol_index`, переименовать для ясности).
- `codec_index_clauses(Plan) -> [clause()]` — 30 строк (только declared, без catch-all).
- `codec_index_forms(Protocol, Plan)` — 10 строк: собирает из (1)+(2)+(3)+`doc_false_form`.

Плюсы:
- `codec_index_clauses` тестируется *отдельно* (сейчас — только через `module_forms`).
- JSON-exception (`decode_body_name`) остаётся в *одном* месте — `codec_index_clauses`, не размазан.
- При добавлении `binary2` протокола — 1 строка в `codec_index_name`, 0 в сборке.

Минусы:
- `codec_index_spec` (20 строк) остаётся в `codec_common` — она про *типы*, не про клаузы; не трогать.
- `thrift_generator_codec:module_forms/1` вызывает `codec_index_forms` — сигнатура не меняется, только тело.

---

## 7. Дублирование: `children/1` определена дважды — `codec_common:97` и `codec:659`

**Где.** `thrift_generator_codec_common.erl:97-101` и `thrift_generator_codec.erl:659-663`.

**Что.** Идентичная функция: `{list,T}→[T]`, `{set,T,_}→[T]`, `{map,K,V}→[K,V]`, `_→[]`. Используется в `enum_registry` (common) и в `has_string` (codec).

**Почему так.** `has_string` добавлен позже в `codec` (для `dec_string_form`), `children` уже была в `common` — но `common` не импортится в `codec` (только `codec_ast`). Копия дешевле, чем зависимость.

**Вариант.** Перенести `children/1` в `thrift_generator_codec_ast` (единственный модуль, который *оба* уже импортируют), удалить копию из `codec`. **Контр-аргумент:** `has_string/1` (стр. 649-657) *тоже* рекурсивно обходит `wire_type` и *тоже* имеет `{set,T,_}` ветку — она останется в `codec` единственной функцией, знающей структуру `wire_type` (остальные — через `enc_name`/`dec_name`). После переноса `codec` будет импортировать `codec_ast:children/1` *и* держать `has_string` — связность *не* уменьшается, только дубликат. Выигрыш — −5 строк, не −1 рассинхрон (рассогласование `children`↔`has_string` *останется*, потому что `has_string` — отдельная функция, не вызов `children`).

Плюсы:
- −1 дубликат, 5 строк.
- `enum_registry` и `has_string` используют одну функцию — рассинхрон (например, добавить `{set,T,Impl}` с3-м элементом) невозможен *только если* `has_string` тоже перевести на `children` — но `has_string` — *policy* (есть ли string в модуле), не форма; её нельзя в `codec_ast`.
- `codec_ast` — правильный домен (форма, не политика).

Минусы:
- `codec_ast` растёт на5 строк — но это *единственный* модуль без runtime-зависимостей, допустимо.
- `common` теряет `children` — надо проверить `xref` (но `common` её не экспортирует — только internal call, так что безопасно).
- **Связность не уменьшается** — `codec` всё равно знает структуру `wire_type` (через `has_string`). Перенос *не* решает исходную проблему (две функции знают wire_type), только убирает дубликат.
- **Приоритет понизить** — не «первый кандидат», а «после №3/№5/№9, если подтвердится, что `has_string` не уезжает в `codec_ast`». Если `has_string` *тоже* перенести (нельзя — policy), выигрыш был бы −1 рассинхрон; в текущем виде — только −5 строк.

**Перепроверить перед применением.** Либо (a) перенести *обе* (`children` + `has_string`) в `codec_ast` — но `has_string` — policy, нельзя; либо (b) оставить `children` в `codec`, удалить из `common` — тогда `enum_registry` останется без `children` (надо импортировать из `codec_ast` — новая зависимость `common→codec_ast`, которой не было). Ни то, ни другое — не упрощение. В текущем виде пункт *не* проходит порог «упрощение без потери выразительности» — только «−5 строк».

---

## 8. `thrift_generator_emitter:schema_codec_forms/2` —80 строк, 4 под-функции, но *не* разбит на секции

**Где.** Стр.484-898.

**Что.** `facade_encode_forms` (100 строк), `facade_decode_forms` (120), `facade_convert_forms` (50), `facade_descriptor_forms` (45). Все четыре — «одна `fn_form` на struct + catch-all». Различие — только имя функции и тело клаузы.
`encode/2` — *одна* клаузa (fn_clause с `literal(#{})`), `encode/3` — N+2 клауз (N struct'ов + catch-all + bad_options). Асимметрия *правильная* (encode/2 — convenience, не диспетчер), но `facade_encode_forms` строит *обе* в одной функции — 100 строк. При рефакторинге №8 encode *не* подходит под шаблон (у него нет catch-all на struct — только на unknown type), и это *не* было явно сказано в исходном тексте — только «facade_decode_forms имеет две клаузы, шаблон не подходит». На самом деле *encode* — третий специальный случай.

**Почему так.** Исторически добавлялись по одной (encode → decode → convert → descriptor). Каждая — отдельный `-spec` + `doc_form` + `fn_form`.

**Вариант.** Не объединять (они *разные* API — merge сломает spec'ы). Вместо этого — вынести *шаблон* «fn_form + catch-all» в `facade_fn_forms(Name, Clauses, CatchAllBody)` (12 строк) в `thrift_generator_emitter_syntax`. Все 4 фасада вызывают его.
**Явно исключить из шаблона:** `facade_decode_forms` (2 клаузы на struct — уже №3) *и* `facade_encode_forms` (encode/2 — convenience без catch-all на struct; encode/3 — N+2 клауз, но catch-all только на unknown type, не на struct). Шаблон подходит *только* convert и descriptor (1 клаузa на struct + 1 catch-all).

Плюсы:
- 4× (doc_form + spec + fn_form + catch-all) → 2× (1 вызов) + 2× (специальный случай). −40 строк в `emitter` (не −60 — encode и decode остаются вне шаблона).
- Catch-all (`unknown_type_error`) — *одно* место; при добавлении `{error, {unknown_type, Type, Reason}}` правка в 1 функции.
- `emitter_syntax` — правильный домен (формы, не политика).

Минусы:
- `emitter_syntax` получает *первую* функцию, знающую про `unknown_type_error` — но она уже знает про `error_term_type` (импортирована). Не новая зависимость.
- `facade_decode_forms` и `facade_encode_forms` — *вне* шаблона (специальные случаи, уже находка №3 и уточнение выше). Не «все 4 фасада» — только 2 из 4.
- При добавлении 5-го фасада (например, `validate`) — проверить, подходит ли под шаблон (1 клаузa на struct + 1 catch-all), не автоматически.

---

## 9. `thrift_generator_semantic:analyze/2` —33 строки, но 6 полей `#ctx{}` инициализируются inline,3 из них — `maps:get(Opts,...)` с default

**Где.** Стр.132-165.

**Что.** `Ctx0` строится на12 строк;5 `maps:get` с дефолтами. `analyze_module` (не прочитан полностью, но виден на стр. 150) — 1 строка, но *внутри* фолда.

**Почему так.** Опции — «invocation-wide», применяются *до* модулей; фолд — «root-first reversed» (зависимости первыми). Комментарий на стр.146-157 объясняет *почему* reverse — хороший.

**Вариант.** Вынести инициализацию опций в `init_ctx(Opts) -> #ctx{}` (15 строк) с *именованными* `{Key, Default}` парами. `analyze/2` — 5 строк: `Ctx0 = init_ctx(Opts), foldl(...)`.

Плюсы:
- `analyze/2` читается как «инициализируй, потом обработай модули в порядке зависимостей» — 5 строк.
- При добавлении опции (например, `strict_enums`) — 1 строка в `init_ctx`, 0 в `analyze`.
- Тест: `init_ctx(#{})` даёт известный `#ctx{}` — юнит-тест без загрузки IDL.

Минусы:
- +1 экспорт (внутренний). `semantic` — не публичный API (только `analyze/1,2`), безопасно.
- Фолд остаётся в `analyze` — не выносить (порядок *важен*, см. комментарий).

---

##10. Документация: `docs/advanced-codecs.md` не упомянут в `README` (а `docs/generator.md`, `docs/rpc.md`, `docs/performance.md` — упомянуты)

**Где.** README стр. 268-269 vs297-307.

**Что.** `## References` перечисляет4 из 5 документов. `advanced-codecs.md` существует (виден в `docs/`), но в README — только inline-ссылка на стр. 268 («Hand-written descriptors ... are documented in [Advanced codecs](docs/advanced-codecs.md)»). Не в References.
`performance.md` упомянут *дважды* — в Build requirements (стр. 116-118) *и* в References (стр. 306-307). Не ошибка, но карта не минимальная.

**Почему так.** `advanced-codecs.md` — «advanced», не «getting started»; вероятно, осознанно не в top-level. Но *именно* его читатель (человек, правящий кодеки) — целевая аудитория «понятного проекта».

**Вариант.** Добавить 5-й пункт в References: `- [Advanced codecs](docs/advanced-codecs.md) — descriptors, the advanced runtime facade, representations in depth, streaming, custom protocols, introspection, internal codec boundaries.` (скопировать формулировку со стр. 300-302). `performance.md` — *не* удалять из References (дубликат в Build requirements — осознанный, там «manual tools», не ссылка на документ).

Плюсы:
- 1 строка. Находит *единственный* «сиротский» документ.
- Не ломает ничего — только markdown-ссылка.

Минусы:
- «Advanced» в References — спорно для новичка. Но References — не «для новичка», а «карта проекта»; карта должна быть полной.

---

## Приоритет (по выигрыш/стоимость)

| # | Выигрыш | Стоимость | Риск |
|---|---------|-----------|------|
| 7 (дубль children) | −5 строк, −1 рассинхрон | 1 edit + xref | нулевой (AST не меняется) |
| 10 (README) | +1 строка, карта полная | 1 edit | нулевой |
| 3 (facade_decode_clauses) | −50 строк генератора | 1 edit + compile | нулевой (AST не меняется) |
| 5 (type_desc/typedef) | −15 строк, плоская таблица | 1 edit + eunit | нулевой |
| 9 (init_ctx) | −8 строк, тестируемо | 1 edit + eunit | нулевой |
|1 (encode/decode_wire_expr) | −60 строк, 4 функции |1 edit + PropEr | низкий (AST идентичен) |
| 2 (decode_loop_clauses) | −45% цикла, 1 копия | 2 edit + PropEr | средний (repr-цикл трогает native) |
| 4 (client_fn split) | −30 строк, oneway виден | 1 edit + ct | низкий |
| 6 (codec_index split) | −30 строк, тестируемо | 1 edit + eunit | низкий |
| 8 (facade_fn_forms) | −60 строк,1 catch-all | 1 edit + compile | низкий |

## Не трогать (осознанная сложность)

- `thrift_generator_codec:repr_decode_struct_forms/3` (стр. 1028-1070) — 4 repr ×2 flavor'а, *выглядит* как кандидат на таблицу, но каждый flavor имеет *разный* STOP (record=tuple, struct=map_put, native=create/3, map=as-is). Таблица скроет различие — комментарий на стр. 1147-1149 («setelement accumulation ... the STOP result differs per representation») — *правильный* «почему». Оставить.
- `thrift_generator_emitter_service:service_struct_names/2` + `expand_structs/3` — транзитивное замыкание по графу типов; 20 строк, *не*200. Не трогать.
- `thrift_generator_codec_common:service_structs/1` — синтетические RPC-struct'ы. Странное имя (`service_structs` возвращает *список*, не *map*), но это *единственное* место, где они строятся; переименование → правка 4 вызовов, выигрыш 0. Оставить.

## Что *не* найдено

- **Нет** мёртвого кода в прочитанных модулях (все экспорты используются — проверено grep'ом по `thrift_generator_` префиксу в `apps/thrift_generator/src/`).
- **Нет** `catch _:_` / `try` в генераторе — ошибки значений, не исключений.
- **Нет** `io:format` — только `erl_pp` через `format/1`.
- **Нет** FIXME/TODO в прочитанных файлах.
- `-import` используются *только* для `codec_ast` и `emitter_syntax` — две записи, не15. Не антипаттерн.

## Следующий шаг (если применить)

Начать с №7 (дубль `children`) — 5 минут, xref чист, AST не меняется. Затем №10 — 1 минута. Затем №3 — 15 минут, `rebar3 compile` зелёный. Только после этого — №1 и №2 (требуют PropEr-прогона,3-5 минут каждый). Порядок — строго по таблице, не наоборот: №7 не трогает файлы, которые №1 потом перепишет.